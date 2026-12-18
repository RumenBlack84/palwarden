#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# palworld-api's *exit codes*, which nothing asserted until now — and that is why a
# wrong one survived to a review.
#
# Two callers read the code and not just "did it work":
#
#   * palworld-graceful-restart's readiness loops (both branches) stop on 2 rather
#     than polling to the startup deadline;
#   * palworld-restore's _confirm_startup maps 2 to "readiness unverifiable" (the
#     world was still restored) and anything else to "keep retrying until the
#     deadline, then fail the restore".
#
# So the contract is: **2 means not configured** — no settings.env, REST disabled,
# or no ADMIN_PASSWORD — and waiting cannot change the answer. **1 means something
# went wrong that might not be permanent** (a transport failure) or is fixable (a
# settings.env that exists but cannot be read). Getting the missing-file case wrong
# cost a restore on a rebuilt host 180s of polling and then a false failure report,
# in the one scenario the feature exists for.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
API="$DIR/../../sbin/palworld-api"

WORK="$(mktemp -d)"
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

CFG="$WORK/settings.env"
api() { env PALWORLD_SETTINGS_ENV="$CFG" bash "$API" "$@"; }

# --- not configured: exit 2, in all three shapes ------------------------------
# Absent. This is the rebuilt-host case: the world is being restored precisely
# because nothing local has been set up yet.
rm -f "$CFG"
out="$(api info 2>&1)"; rc=$?
assert_eq "$rc" "2" "a missing settings.env exits 2 (not configured), not 1 (output: $out)"
assert_contains "$out" "does not exist" "the message says the file is not there"

# Present, but REST is switched off.
printf 'REST_API_ENABLED=False\nADMIN_PASSWORD=x\n' > "$CFG"
out="$(api info 2>&1)"; rc=$?
assert_eq "$rc" "2" "REST_API_ENABLED=False exits 2 (output: $out)"
assert_contains "$out" "REST API is not enabled" "the message names the disabled API"

# Present and enabled, but no password to authenticate with.
printf 'REST_API_ENABLED=True\nADMIN_PASSWORD=\n' > "$CFG"
out="$(api info 2>&1)"; rc=$?
assert_eq "$rc" "2" "an empty ADMIN_PASSWORD exits 2 (output: $out)"
assert_contains "$out" "ADMIN_PASSWORD is not set" "the message names the missing password"

# --- present but unreadable: exit 1, deliberately NOT 2 -----------------------
# A permission problem on a file that IS configured is fixable and must surface as
# an error, rather than being reported as "the REST API isn't set up" and skipped.
if [ "$(id -u)" = "0" ]; then
  echo "  (note: running as root; skipping the unreadable-settings case)"
else
  printf 'REST_API_ENABLED=True\nADMIN_PASSWORD=x\n' > "$CFG"
  chmod 000 "$CFG"
  out="$(api info 2>&1)"; rc=$?
  chmod 600 "$CFG"
  assert_eq "$rc" "1" "an unreadable settings.env exits 1, not 2 (output: $out)"
  assert_contains "$out" "Cannot read" "the message distinguishes unreadable from absent"
fi

# --- a transport failure: exit 1, so callers keep retrying --------------------
# Fully configured and pointed at a port with nothing on it: this is the shape that
# must NOT be 2, because a server still starting up looks exactly like this and the
# retry loop is what waits for it.
printf 'REST_API_ENABLED=True\nADMIN_PASSWORD=x\nREST_API_PORT=1\nREST_API_HOST=127.0.0.1\n' > "$CFG"
out="$(api info 2>&1)"; rc=$?
assert_eq "$rc" "1" "an unreachable REST API exits 1 so the caller retries (output: $out)"

# --- usage: 64, and distinct from both -----------------------------------------
printf 'REST_API_ENABLED=True\nADMIN_PASSWORD=x\n' > "$CFG"
out="$(api not-an-action 2>&1)"; rc=$?
assert_eq "$rc" "64" "an unknown action exits 64 (output: $out)"
assert_contains "$out" "players" "the usage line names the players action"

# --- players: a real action hitting the real path ------------------------------
# A one-shot recording server, so the assertion is on the request that actually
# went out — not on the case statement's spelling.
start_players_fixture() {
    rm -f "$WORK/ready-port"
    python3 - "$WORK" <<'PY' &
import http.server, sys
from pathlib import Path
work = Path(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        (work / "request.log").write_text(f"{self.command} {self.path}\n")
        body = b'{"players": []}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
with http.server.HTTPServer(("127.0.0.1", 0), H) as s:
    # One request or ten seconds, whichever first — an action that never
    # connects (the failing-test state) must not hang the suite.
    s.timeout = 10
    (work / "port.tmp").write_text(str(s.server_port))
    (work / "port.tmp").replace(work / "ready-port")
    s.handle_request()
PY
    fixture_pid=$!
    # The fixture publishes its ephemeral port only after it is listening.
    for ((i=0; i<200; i++)); do
        if [[ -s "$WORK/ready-port" ]]; then
            printf 'REST_API_ENABLED=True\nADMIN_PASSWORD=x\nREST_API_PORT=%s\nREST_API_HOST=127.0.0.1\n' \
                "$(<"$WORK/ready-port")" > "$CFG"
            return 0
        fi
        kill -0 "$fixture_pid" 2>/dev/null || break
        sleep .05
    done
    kill "$fixture_pid" 2>/dev/null || true
    wait "$fixture_pid" 2>/dev/null || true
    fail 'players HTTP fixture did not start listening'
    assert_report
    exit 1
}

start_players_fixture
out="$(api players 2>&1)"; rc=$?
assert_rc 0 wait "$fixture_pid"
assert_eq "$rc" "0" "players succeeds against a live API (output: $out)"
assert_contains "$out" '"players"' "players prints the API's JSON"
assert_file_contains "$WORK/request.log" "GET /v1/api/players" \
  "players issues GET /v1/api/players on the wire"

# --- stdout purity on success (Docker acceptance, 2026-10-26) ---------------
# The presence sampler and idle watcher parse the helper's WHOLE stdout as one
# JSON object (spec §5.1, F3). The success status line therefore belongs on
# STDERR: with "HTTP 200 OK" on stdout, every real in-container sample died
# with "API output is not one JSON object" and idle stop never armed. The
# contract the F3 parser documents: raw REST body on stdout, errors on stderr.
start_players_fixture
out="$(api players 2>/dev/null)"; rc=$?
assert_rc 0 wait "$fixture_pid"
assert_eq "$rc" "0" "players succeeds (output: $out)"
assert_eq "$out" '{"players": []}' \
  "success stdout is the raw JSON body ONLY (status line must go to stderr)"
if printf '%s' "$out" | python3 -c 'import json,sys; json.load(sys.stdin)'; then
  pass "stdout parses as one JSON object (the sampler's contract)"
else
  fail "stdout is NOT pure JSON — the strict §5.1 parser would reject it: $out"
fi

# Restart's handling of exit 2 is exercised with the s6 fixture in
# test_memory_watch.sh (including a bound on the elapsed time).
assert_report
