#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# POST /api/jobs is the only mutating surface of the web UI, and it runs in the
# UNPRIVILEGED process — it may only ever write a job file. So this suite is
# mostly about what must be *refused*: Basic auth alone (a browser hands it to a
# cross-origin POST for free), a cross-site Origin/Sec-Fetch-Site, an action or
# parameter the root worker would not accept, and a second disruptive job while
# one is still pending. Anything hostile must produce a status code, never a
# traceback and never a dead server.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
REPO="$DIR/../.."
WEBUI="$REPO/sbin/palwarden-webui"

WORK="$(mktemp -d)"
# One level deeper than $WORK on purpose: `../../` out of the queue directory
# then lands *inside* the temp tree, so the traversal assertions below can plant
# a real file at the exact path a working traversal would reach. With the queue
# at $WORK/jobs that target was /tmp/etc/passwd, which does not exist — so a
# traversal that genuinely worked would still have 404'd and "must not leak
# root:" could never have fired.
JOBS="$WORK/queue/jobs"
PORT=18097
PORT_RO=18096
PORT_OH=18095
PID=""
PID_RO=""
PID_OH=""
PID2=""
cleanup() {
  [ -n "$PID" ] && kill "$PID" 2>/dev/null
  [ -n "$PID_RO" ] && kill "$PID_RO" 2>/dev/null
  [ -n "$PID_OH" ] && kill "$PID_OH" 2>/dev/null
  [ -n "$PID2" ] && kill "$PID2" 2>/dev/null
  chmod u+w "$WORK/nowrite" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- fixture: same shape as test_webui_server.sh ---------------------------
mkdir -p "$WORK/webroot" "$WORK/sbin" "$WORK/cfg" "$WORK/backups"
echo '<html><body>PALWARDEN DASHBOARD</body></html>' > "$WORK/webroot/palwarden.html"

printf 'WEBUI_USER="admin"\nWEBUI_PASSWORD="pw-for-tests"\nWEBUI_TOKEN="tok-for-tests"\n' \
  > "$WORK/webui.env"

# Stubs for the read API only. The *job* actions are never executed here: this
# process must not be able to run them, which is the whole point.
cat > "$WORK/sbin/palworld-health-report" <<'EOF'
#!/usr/bin/env bash
echo '{"service":{"active_state":"active"}}'
EOF
chmod +x "$WORK/sbin/"*
# AdminPassword and ExpRate are here for the settings_save contract checks:
# the secret key must be refused *as a secret* (not merely as unresolvable),
# and a numeric key must reject a non-numeric value.
printf '[/Script/Pal.PalGameWorldSettings]\nOptionSettings=(ServerName="Ygg",AdminPassword="",ExpRate=1.000000,RESTAPIEnabled=True)\n' \
  > "$WORK/cfg/PalWorldSettings.ini"

# A real rollback source, so engine_rollback's validator has something valid to
# accept and we can prove a *forged* name is still refused.
: > "$WORK/backups/Engine.ini.20260101T000000Z"

# Traversal bait. `/api/jobs/<id>` builds "$JOBS/<id>.json", so an id of
# ../../etc/passwd would resolve to $WORK/etc/passwd.json; plant both spellings
# with a sentinel so the "leaks nothing" assertions have something to detect.
mkdir -p "$WORK/etc"
SENTINEL="root:x:0:0:PLANTED-TRAVERSAL-TARGET:/root:/bin/sh"
printf '%s\n' "$SENTINEL" > "$WORK/etc/passwd"
printf '{"leak": "%s"}\n' "$SENTINEL" > "$WORK/etc/passwd.json"

# raw request sender: the only way to exercise a missing, negative or
# non-integer Content-Length, or a duplicated header, since curl builds those
# itself. Prints the status code, or 000 if the server closed/timed out.
cat > "$WORK/raw.py" <<'EOF'
import socket
import sys

port, path = int(sys.argv[1]), sys.argv[2]
with open(path, "rb") as fh:
    request = fh.read()
data = b""
try:
    sock = socket.create_connection(("127.0.0.1", port), timeout=4)
except OSError:
    print("000")
    raise SystemExit(0)
try:
    sock.sendall(request)
    while b"\r\n" not in data:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
except OSError:
    data = b""
finally:
    sock.close()
parts = data.split(b"\r\n")[0].decode("latin-1", "replace").split(" ")
print(parts[1] if len(parts) > 1 else "000")
EOF

start_server() {  # start_server <port> <jobs-dir> <logfile>
  PALWARDEN_WEBUI_ENV="$WORK/webui.env" \
  PALWARDEN_WEBUI_ROOT="$WORK/webroot" \
  PALWARDEN_WEBUI_BIND=127.0.0.1 \
  PALWARDEN_WEBUI_PORT="$1" \
  PALWARDEN_JOBS_DIR="$2" \
  PALWARDEN_SBIN_DIR="$WORK/sbin" \
  PALWARDEN_PARSER_BIN="$REPO/bin/palworld-config-parser" \
  PALWORLD_CONFIG_FILE="$WORK/cfg/PalWorldSettings.ini" \
  PALWORLD_ENGINE_ENV="$WORK/engine.env" \
  PALWORLD_BACKUP_DIR="$WORK/backups" \
  PALWARDEN_OPS_FILE="$WORK/ops.env" \
  PALWORLD_GROUP="$(id -gn)" \
  PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lifecycle-state" \
  PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock" \
    python3 "$WEBUI" --serve >"$3" 2>&1 &
  for _ in $(seq 1 40); do
    curl -s -o /dev/null "http://127.0.0.1:$1/" && return 0
    sleep 0.25
  done
}

start_server "$PORT" "$JOBS" "$WORK/server.log"
PID=$!

U="http://127.0.0.1:$PORT"
CREDS="admin:pw-for-tests"
TOKHDR="X-Palwarden-Token: tok-for-tests"
B64="$(printf 'admin:pw-for-tests' | base64 | tr -d '\n')"

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
body() { curl -s "$@"; }
# a fully-credentialled POST; only the JSON body varies
post_json() {
  code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
    --data-binary "$1" "$U/api/jobs"
}
post_body() {
  body -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
    --data-binary "$1" "$U/api/jobs"
}
raw() { python3 "$WORK/raw.py" "$PORT" "$1"; }

# --- the CSRF defence: Basic auth alone must never mutate ------------------
assert_eq "$(code -u "$CREDS" -X POST -H 'Content-Type: application/json' \
  -d '{"action":"backup"}' "$U/api/jobs")" "403" "Basic alone cannot enqueue"
assert_eq "$(code -u "$CREDS" -H 'X-Palwarden-Token: wrong' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "403" \
  "wrong token refused"
# missing credentials is 401 (with a challenge), NOT 403: the client must be told
# to authenticate rather than that it is forbidden.
assert_eq "$(code -X POST -d '{"action":"backup"}' "$U/api/jobs")" "401" "no auth is 401"
assert_contains "$(curl -s -D - -o /dev/null -X POST -d '{"action":"backup"}' "$U/api/jobs")" \
  "WWW-Authenticate" "unauthenticated POST still gets a challenge"
# a bad password with a *good* token is still 401: the token is an extra factor,
# never a substitute for authentication.
assert_eq "$(code -u "admin:wrong-password" -H "$TOKHDR" -X POST \
  -d '{"action":"backup"}' "$U/api/jobs")" "401" "token does not replace the password"

# --- with both factors it enqueues ----------------------------------------
enq="$(post_body '{"action":"backup"}')"
assert_contains "$enq" '"id"' "token header enqueues"
BACKUP_ID="$(printf '%s' "$enq" | sed -n 's/.*"id": *"\([0-9a-f]*\)".*/\1/p')"
assert_eq "${#BACKUP_ID}" "32" "the response carries a 32-hex job id"
# the queue directory is created owner-only: job params can carry config values
assert_eq "$(stat -c %a "$JOBS")" "700" "queue directory is 0700"

# --- the round trip the browser actually performs --------------------------
# The Engine editor no longer prompts for the token: it GETs /api/token with the
# Basic session it already has, then POSTs with it. This is the end-to-end
# assertion that the two halves fit — a token fetched from the API is accepted by
# the mutation path, with nothing typed in by a human anywhere.
fetched_tok="$(body -u "$CREDS" -H 'Accept: application/json' "$U/api/token" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["token"])')"
assert_eq "$fetched_tok" "tok-for-tests" "GET /api/token yields the real token"
roundtrip="$(code -u "$CREDS" -H "X-Palwarden-Token: $fetched_tok" \
  -H 'Content-Type: application/json' -H 'Sec-Fetch-Site: same-origin' \
  -d '{"action":"backup"}' "$U/api/jobs")"
assert_eq "$roundtrip" "202" \
  "a token fetched from GET /api/token enqueues a job (fetch-then-post round trip)"

# --- cross-origin requests are refused even with both factors --------------
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Sec-Fetch-Site: cross-site' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "403" \
  "cross-site request refused"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Sec-Fetch-Site: same-site' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "403" \
  "same-site (a sibling subdomain) is refused too"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Origin: http://evil.example' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "403" \
  "foreign Origin refused"
# DNS rebinding: the attacker's name resolves to 127.0.0.1, so the browser sends
# BOTH Host and Origin as that name and the two agree — which is what makes this
# different from the plain foreign-Origin case above, and what a naive
# Origin-equals-Host check would wave straight through. (Sending
# "Host: 127.0.0.1:$PORT" here, curl's own default for this URL, tested nothing:
# it disagreed with the Origin, so the naive check would have refused it too.)
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H "Origin: http://rebind.example:$PORT" \
  -H "Host: rebind.example:$PORT" -X POST -H 'Content-Type: application/json' \
  -d '{"action":"backup"}' "$U/api/jobs")" "403" "rebound Origin refused despite a matching Host"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Origin: null' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "403" \
  "opaque (null) Origin refused"
# --- issue #19: the refusal must be actionable, not token-shaped -----------
# A routable bind: the page's own Origin equals the Host it was served from,
# so the refusal is the loopback-only *policy*. It stays a 403 (fail-closed;
# access needs the PALWARDEN_WEBUI_ORIGIN_HOSTS opt-in), but the detail names
# the knob — the operator must not be left reading it as a token bug.
routable_body="$(body -u "$CREDS" -H "$TOKHDR" -H 'Origin: http://10.0.0.5:8088' \
  -H 'Host: 10.0.0.5:8088' -X POST -H 'Content-Type: application/json' \
  -d '{"action":"backup"}' "$U/api/jobs")"
assert_contains "$routable_body" "PALWARDEN_WEBUI_ORIGIN_HOSTS" \
  "a same-origin (Origin == Host) refusal names the opt-in knob"
assert_contains "$routable_body" "same origin the page was served from" \
  "...and says the refusal is the origin policy, not the token"
# A DNS-rebinding match also gets the hint (the request stays refused; the
# hint reveals only a documented env-var name) — the status assertions above
# pin the refusal; this pins that the hint never turns into an acceptance.
# A genuinely foreign Origin must NOT advertise the knob (nothing to opt into
# from the attacker's page; the message stays the plain named refusal).
foreign_body="$(body -u "$CREDS" -H "$TOKHDR" -H 'Origin: http://evil.example' \
  -X POST -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")"
assert_contains "$foreign_body" "evil.example" "a foreign-Origin refusal names the Origin"
assert_not_contains "$foreign_body" "PALWARDEN_WEBUI_ORIGIN_HOSTS" \
  "a foreign-Origin refusal does not name the knob"
# a loopback Origin on any port is fine: an SSH tunnel remaps the port, so
# pinning it would break the documented access path.
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" \
  -H "Origin: http://localhost:9999" -H 'Sec-Fetch-Site: same-origin' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "202" \
  "loopback Origin on a tunnelled port is accepted"

# --- PALWARDEN_WEBUI_ORIGIN_HOSTS: the vetted non-loopback allowlist --------
# Opt-in, default empty (every 403 above is the default posture). Listing a
# host trusts pages served from that *name*; the token and Basic auth still
# apply, and an unlisted (rebinding) name is still refused.
PALWARDEN_WEBUI_ORIGIN_HOSTS=" Trusted.Example , vm.tailnet.test " \
  start_server "$PORT_OH" "$JOBS" "$WORK/server-oh.log"
PID_OH=$!
UOH="http://127.0.0.1:$PORT_OH"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Origin: http://trusted.example:8088' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$UOH/api/jobs")" "202" \
  "a listed Origin host is accepted (any port, case-insensitive, whitespace-tolerant)"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Origin: https://VM.Tailnet.TEST' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$UOH/api/jobs")" "202" \
  "a second listed host is accepted regardless of scheme and case"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Origin: http://evil.example' -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$UOH/api/jobs")" "403" \
  "an unlisted Origin is still refused with the knob set"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H "Origin: http://rebind.example:$PORT_OH" \
  -H "Host: rebind.example:$PORT_OH" -X POST -H 'Content-Type: application/json' \
  -d '{"action":"backup"}' "$UOH/api/jobs")" "403" \
  "a rebound unlisted name is still refused (the list does not become Origin==Host)"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Origin: http://trusted.example' \
  -H 'Sec-Fetch-Site: cross-site' -X POST -H 'Content-Type: application/json' \
  -d '{"action":"backup"}' "$UOH/api/jobs")" "403" \
  "Sec-Fetch-Site still refuses a cross-site fetch even with a listed Origin"
assert_eq "$(code -u "$CREDS" -X POST -H 'Origin: http://trusted.example' \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$UOH/api/jobs")" "403" \
  "the token is still required for a listed Origin"
kill "$PID_OH" 2>/dev/null; PID_OH=""

# --- bad requests are 400, with a reason -----------------------------------
assert_eq "$(post_json '{"action":"nope"}')" "400" "unknown action rejected"
assert_contains "$(post_body '{"action":"nope"}')" "not an allowed action" "400 says why"
assert_eq "$(post_json 'not json')" "400" "malformed body rejected"
assert_eq "$(post_json '[]')" "400" "a non-object body is rejected"
assert_eq "$(post_json '{"action":123}')" "400" "a non-string action is rejected"
assert_eq "$(post_json '{"action":"backup","params":[]}')" "400" "non-object params rejected"
assert_eq "$(post_json '{"action":"snapshot_create","params":{"label":"; rm -rf /"}}')" "400" \
  "hostile label rejected at the API"
assert_eq "$(post_json '{"action":"mark","params":{"text":"ok"},"confirm":true}')" "202" \
  "a valid non-disruptive action is accepted"
# the API uses the worker's own validators, so a forged rollback name dies here
assert_eq "$(post_json '{"action":"engine_rollback","params":{"backup":"../../etc/shadow","confirm":true}}')" \
  "400" "forged rollback source rejected at the API"
assert_eq "$(post_json '{"action":"rollback_preview","params":{"release":"../200-01234567"}}')" \
  "400" "release rollback rejects a path in place of an exact release ID"
assert_eq "$(post_json '{"action":"rollback_apply","params":{"confirm":true,"release":"200-01234567"}}')" \
  "400" "apply cannot take a raw release in place of a server preview"
assert_eq "$(post_json '{"action":"rollback_apply","params":{"confirm":true,"preview":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n"}}')" \
  "400" "preview selector rejects a trailing newline"
assert_eq "$(post_json '{"action":"rollback_apply","params":{"preview":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}')" \
  "400" "a preview selector alone cannot authorize apply"
assert_eq "$(post_json '{"action":"rollback_preview","params":{"release":"200-01234567"}}')" \
  "202" "the authenticated API queues a typed rollback preview"
assert_eq "$(post_json '{"action":"reinstall_preview","params":{"build":"200"}}')" \
  "400" "reinstall cannot supply a build in place of server-side Steam metadata"
assert_eq "$(post_json '{"action":"reinstall_apply","params":{"preview":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}')" \
  "400" "reinstall requires explicit apply confirmation"
assert_eq "$(post_json '{"action":"reinstall_preview"}')" \
  "202" "the authenticated API queues a reinstall preview without a client-selected build"
assert_eq "$(post_json '{"action":"recovery_status","params":{"path":"/opt/palworld"}}')" \
  "400" "the recovery status job accepts no path override"
assert_eq "$(post_json '{"action":"recovery_status"}')" \
  "202" "the authenticated API queues a read-only release status job"
# settings values may be str/int/float but never bool (contract settled with the worker)
assert_eq "$(post_json '{"action":"engine_save","params":{"settings":{"NET_SERVER_MAX_TICK_RATE":true}}}')" \
  "400" "a boolean setting value is rejected"
assert_eq "$(post_json '{"action":"engine_save","params":{"settings":{"NET_SERVER_MAX_TICK_RATE":60}}}')" \
  "202" "a numeric setting value is accepted"
assert_eq "$(post_json '{"action":"engine_save","params":{"settings":{"NOT_A_SETTING":60}}}')" \
  "400" "an unknown setting key is rejected"
# settings_save shares the worker's validators the same way: validated against
# the live config's own shapes, and the password keys refused outright
assert_eq "$(post_json '{"action":"settings_save","params":{"settings":{"ServerName":"Muninn"}}}')" \
  "202" "a game setting present in the live config is accepted"
assert_eq "$(post_json '{"action":"settings_save","params":{"settings":{"NotAPalworldKey":"1"}}}')" \
  "400" "a game setting key absent from the live config is rejected"
assert_eq "$(post_json '{"action":"settings_save","params":{"settings":{"AdminPassword":"hunter2"}}}')" \
  "400" "the password keys are refused at the API too"
assert_eq "$(post_json '{"action":"settings_save","params":{"settings":{"RESTAPIEnabled":"False"}}}')" \
  "400" "the REST lifeline keys are refused at the API too"
assert_eq "$(post_json '{"action":"settings_save","params":{"settings":{"ExpRate":"lots"}}}')" \
  "400" "a value that does not fit the live shape is rejected"
assert_eq "$(post_json '{"action":"settings_save_apply_restart","params":{"settings":{"ServerName":"Muninn"}}}')" \
  "400" "the disruptive settings composite requires confirm"

# --- params are a whitelist, so junk never reaches the queue ---------------
# The worker's validate_params used to return a *copy* of params, so any key the
# caller invented was stored verbatim in the job file — up to the 64 KiB body
# cap of junk on disk per authenticated request — and a typo like `waitt` was
# silently ignored instead of reported.
assert_eq "$(post_json '{"action":"backup","params":{"pad":"xxxxx"}}')" "400" \
  "an unrecognised param key is rejected"
assert_contains "$(post_body '{"action":"backup","params":{"pad":"xxxxx"}}')" "'pad'" \
  "the rejection names the offending key"
assert_eq "$(post_json '{"action":"graceful_restart","params":{"waitt":30,"confirm":true}}')" \
  "400" "a near-miss param name is rejected, not silently dropped"
# (the recognised keys are proved to round-trip in the serialisation section
# below, where the one accepted disruptive job carries all of them)

# --- disruptive actions need confirm, then serialise ----------------------
assert_eq "$(post_json '{"action":"graceful_restart","params":{"wait":30}}')" "400" \
  "disruptive action needs confirm"
assert_eq "$(post_json '{"action":"graceful_restart","params":{"wait":30,"message":"maintenance","confirm":true}}')" \
  "202" "confirmed disruptive action accepted"
assert_eq "$(post_json '{"action":"rollback_apply","params":{"confirm":true,"preview":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}')" \
  "409" "a validly typed rollback apply respects a queued disruptive job"
# every recognised key round-trips into the job file, and nothing else does: the
# queued params are exactly what the worker's validator normalised.
RESTART_ID="$(python3 -c '
import json, pathlib, sys
for p in pathlib.Path(sys.argv[1]).glob("*.json"):
    job = json.loads(p.read_text())
    if job["action"] == "graceful_restart":
        print(job["id"])
        print(json.dumps(job["params"], sort_keys=True))
        break' "$JOBS")"
assert_eq "$(printf '%s' "$RESTART_ID" | sed -n 2p)" \
  '{"confirm": true, "message": "maintenance", "wait": 30}' \
  "the queued params are exactly the recognised, normalised ones"
RESTART_ID="$(printf '%s' "$RESTART_ID" | sed -n 1p)"
assert_eq "$(post_json '{"action":"graceful_restart","params":{"wait":30,"confirm":true}}')" "409" \
  "only one pending disruptive job at a time"
# wait is optional: the invoked tool's own default applies when it is absent
assert_eq "$(post_json '{"action":"graceful_stop","params":{"confirm":true}}')" "409" \
  "any pending disruptive job blocks another disruptive action"
# ...and the 409 has to be actionable: a worker killed mid-job leaves its job
# `running` until a worker *starts* again, so "something is in the way" with no
# id would be a permanent refusal with nothing to inspect.
blocked="$(post_body '{"action":"graceful_stop","params":{"confirm":true}}')"
assert_contains "$blocked" '"blocked_by"' "the 409 identifies the blocker"
assert_contains "$blocked" '"action": "graceful_restart"' "the 409 names the blocking action"
assert_contains "$blocked" "$RESTART_ID" "the 409 names the blocking job id"
assert_contains "$(body -u "$CREDS" "$U/api/jobs/$RESTART_ID")" '"action": "graceful_restart"' \
  "the blocker named in the 409 can be fetched"
# a pending disruptive job must NOT block a harmless file-only one
assert_eq "$(post_json '{"action":"backup"}')" "202" \
  "a pending disruptive job does not block a non-disruptive one"

# --- job status is readable, and ids cannot traverse ----------------------
assert_eq "$(code -u "$CREDS" "$U/api/jobs")" "200" "job list readable"
listing="$(body -u "$CREDS" "$U/api/jobs")"
assert_contains "$listing" '"ok": true' "list uses the API envelope"
assert_contains "$listing" "$BACKUP_ID" "list contains the enqueued job"
assert_contains "$listing" '"queued"' "enqueued jobs are queued, not run by the web process"
one="$(body -u "$CREDS" "$U/api/jobs/$BACKUP_ID")"
assert_contains "$one" '"action": "backup"' "single job readable"
assert_eq "$(code "$U/api/jobs")" "401" "the job list still requires auth"
assert_eq "$(code -u "$CREDS" "$U/api/jobs/$(printf '0%.0s' $(seq 32))")" "404" "unknown job is 404"
assert_eq "$(code -u "$CREDS" "$U/api/jobs/..%2f..%2fetc%2fpasswd")" "404" "crafted job id refused"
# The bait planted at the top of this file is what makes these load-bearing: the
# target of this traversal exists and is readable, so a working traversal would
# return its contents instead of a 404.
assert_not_contains "$(body -u "$CREDS" "$U/api/jobs/..%2f..%2fetc%2fpasswd")" \
  "PLANTED-TRAVERSAL-TARGET" "the planted traversal target is never served"
assert_not_contains "$(body -u "$CREDS" "$U/api/jobs/..%2f..%2fetc%2fpasswd")" "root:" "traversal leaks nothing"
assert_eq "$(code --path-as-is -u "$CREDS" "$U/api/jobs/../../etc/passwd")" "404" "raw traversal refused"
assert_not_contains "$(body --path-as-is -u "$CREDS" "$U/api/jobs/../../etc/passwd")" \
  "PLANTED-TRAVERSAL-TARGET" "nor by the un-encoded spelling"
assert_eq "$(code -u "$CREDS" "$U/api/jobs/x%00")" "404" "a NUL in the id is refused"

# --- adversarial: none of these may raise or kill the server --------------
# a non-ASCII token header must be a refusal, not a UnicodeError/TypeError
nonascii="$(printf 'X-Palwarden-Token: t\303\251k-\377')"
assert_eq "$(code -u "$CREDS" -H "$nonascii" -X POST \
  -H 'Content-Type: application/json' -d '{"action":"backup"}' "$U/api/jobs")" "403" \
  "non-ASCII token is refused without raising"

# a duplicated token header must not let a good value smuggle past a bad one,
# in either order
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: wrong\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{"action":"backup"}\n' \
  "$PORT" "$B64" > "$WORK/dup1.req"
assert_eq "$(raw "$WORK/dup1.req")" "403" "duplicate token header (bad first) refused"
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nX-Palwarden-Token: wrong\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{"action":"backup"}\n' \
  "$PORT" "$B64" > "$WORK/dup2.req"
assert_eq "$(raw "$WORK/dup2.req")" "403" "duplicate token header (good first) refused"

# a missing, negative or non-numeric Content-Length is a 400, never a hang
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nConnection: close\r\n\r\n' \
  "$PORT" "$B64" > "$WORK/nolen.req"
assert_eq "$(raw "$WORK/nolen.req")" "400" "missing Content-Length is 400"
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: -5\r\nConnection: close\r\n\r\n' \
  "$PORT" "$B64" > "$WORK/neglen.req"
assert_eq "$(raw "$WORK/neglen.req")" "400" "negative Content-Length is 400"
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: abc\r\nConnection: close\r\n\r\n' \
  "$PORT" "$B64" > "$WORK/badlen.req"
assert_eq "$(raw "$WORK/badlen.req")" "400" "non-integer Content-Length is 400"
# int() accepts PEP 515 underscores and a leading sign, so "1_0" would have been
# read as a length of 10 and "+19" as 19 — a framing a proxy would not agree
# with. Only ASCII digits count.
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: 1_0\r\nConnection: close\r\n\r\n{"action":"backup"}\n' \
  "$PORT" "$B64" > "$WORK/uslen.req"
assert_eq "$(raw "$WORK/uslen.req")" "400" "an underscored Content-Length is 400"
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: +19\r\nConnection: close\r\n\r\n{"action":"backup"}' \
  "$PORT" "$B64" > "$WORK/pluslen.req"
assert_eq "$(raw "$WORK/pluslen.req")" "400" "a signed Content-Length is 400"
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: 99999999\r\nConnection: close\r\n\r\n{}\n' \
  "$PORT" "$B64" > "$WORK/hugelen.req"
assert_eq "$(raw "$WORK/hugelen.req")" "400" "oversized Content-Length is refused before reading"

# a Content-Length that overstates the body must not wedge the connection
# forever; we do not care what it answers, only that the server survives.
printf 'POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nAuthorization: Basic %s\r\nX-Palwarden-Token: tok-for-tests\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{"action":"backup"}' \
  "$PORT" "$B64" > "$WORK/short.req"
short_code="$(raw "$WORK/short.req")"
assert_ne "$short_code" "202" "a truncated body is never enqueued"

# the cap boundary: exactly 64 KiB is accepted, one byte more is refused.
# Padded with insignificant JSON whitespace rather than a junk param: params are
# a whitelist now, and padding with an unrecognised key would make the at-cap
# case a 400 for the wrong reason (and would be exactly the "64 KiB of junk on
# disk" the whitelist exists to prevent).
python3 - "$WORK" <<'EOF'
import json
import sys
work = sys.argv[1]
for name, size in (("atcap", 65536), ("overcap", 65537)):
    head = '{"action":"backup","params":{}'
    doc = head + " " * (size - len(head) - 1) + "}"
    assert len(doc) == size, (len(doc), size)
    assert json.loads(doc)["action"] == "backup"
    with open(f"{work}/{name}.json", "w") as fh:
        fh.write(doc)
EOF
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
  --data-binary "@$WORK/atcap.json" "$U/api/jobs")" "202" "a body of exactly 64 KiB is accepted"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
  --data-binary "@$WORK/overcap.json" "$U/api/jobs")" "400" "one byte over the cap is refused"
assert_contains "$(body -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
  --data-binary "@$WORK/overcap.json" "$U/api/jobs")" "at most 65536 bytes" \
  "the over-cap 400 is about the size, not the content"

# POST to an unknown API path is a 404, not a 501 or a stray enqueue
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -X POST -d '{}' "$U/api/nope")" "404" \
  "POST to an unknown endpoint is 404"

# --- after every rejection above, the server is STILL SERVING -------------
assert_eq "$(code -u "$CREDS" "$U/api/jobs")" "200" "server still serving after hostile input"
assert_eq "$(code -u "$CREDS" "$U/")" "200" "static serving still works too"
assert_eq "$(code -u "$CREDS" "$U/api/health")" "200" "the read API still works too"

# --- an unwritable queue directory is a clear 500, not a traceback --------
if [ "$(id -u)" != "0" ]; then
  mkdir -p "$WORK/nowrite"
  chmod 0500 "$WORK/nowrite"
  start_server "$PORT_RO" "$WORK/nowrite/jobs" "$WORK/server-ro.log"
  PID_RO=$!
  ro_code="$(code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
    -d '{"action":"backup"}' "http://127.0.0.1:$PORT_RO/api/jobs")"
  assert_eq "$ro_code" "500" "an unwritable queue directory is a 500"
  ro_body="$(body -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
    -d '{"action":"backup"}' "http://127.0.0.1:$PORT_RO/api/jobs")"
  assert_contains "$ro_body" "job queue directory" "the 500 names the problem"
  assert_contains "$ro_body" "owned by the web UI user" "the 500 says how to fix it"
  assert_eq "$(code -u "$CREDS" "http://127.0.0.1:$PORT_RO/api/jobs")" "200" \
    "reads still work with an unwritable queue"
  assert_not_contains "$(cat "$WORK/server-ro.log")" "Traceback" "no traceback on the unwritable path"
  chmod u+w "$WORK/nowrite"
else
  echo "  (skipping the unwritable-queue check: running as root)" >&2
fi

# --- nothing sensitive in the log ----------------------------------------
assert_not_contains "$(cat "$WORK/server.log")" "tok-for-tests" "token never logged"
assert_not_contains "$(cat "$WORK/server.log")" "pw-for-tests" "password never logged"
assert_not_contains "$(cat "$WORK/server.log")" "Traceback" "no traceback reached the log"

# --- the web process never executed anything -----------------------------
# Every accepted job is still queued: the unprivileged HTTP handler writes job
# files and nothing else. If it had run one, the state would have moved on.
states="$(python3 -c '
import json, pathlib, sys
seen = set()
for p in pathlib.Path(sys.argv[1]).glob("*.json"):
    seen.add(json.loads(p.read_text())["state"])
print(",".join(sorted(seen)))' "$JOBS")"
assert_eq "$states" "queued" "the web process only ever queued jobs, never ran one"

# --- the Engine.ini editor is the first browser-side consumer of this API ----
# Everything above proves the server's half of the contract. This section proves
# the page actually speaks it: the right two actions, the token header, the
# confirm gate on the disruptive one, and a payload the validators above accept.
EDITOR="$REPO/webui/EngineIniPerformanceEditor.html"
SETTINGS="$REPO/webui/PalWorldSettingsEditor.html"

# provenance: first-party headers on the Engine editor; the settings editor is
# a FORK of the MIT upstream (no longer byte-identical, by decision): its
# header keeps the MIT attribution and marks only the palwarden additions as
# first-party AGPL. CREDITS.md records the derivation.
assert_file_contains "$EDITOR" "SPDX-License-Identifier: AGPL-3.0-or-later" \
  "the Engine editor carries the AGPL identifier"
assert_file_contains "$EDITOR" "SPDX-FileCopyrightText: 2026 Brian Grant" \
  "the Engine editor carries our copyright"
assert_file_contains "$EDITOR" "CREDITS.md" "the Engine editor notes its MIT derivation"
assert_file_contains "$SETTINGS" "LICENSE.upstream-mit" \
  "the settings editor keeps the upstream MIT attribution"
assert_file_contains "$SETTINGS" "CREDITS.md" "the settings editor points at the provenance record"

# the settings editor's live controls: one load control, two mutating ones
assert_file_contains "$SETTINGS" 'id="btn-live-load"' "the settings editor has a Load Live Config control"
assert_file_contains "$SETTINGS" 'id="btn-live-save"' "the settings editor has a Save to Server control"
assert_file_contains "$SETTINGS" 'id="btn-live-apply"' "the settings editor has a Save, Apply and Restart control"
assert_file_contains "$SETTINGS" "'settings_save'" "Save enqueues settings_save"
assert_file_contains "$SETTINGS" "'settings_save_apply_restart'" \
  "Save and apply enqueues settings_save_apply_restart"
assert_file_contains "$SETTINGS" "X-Palwarden-Token" "the settings editor sends the token header"
assert_file_contains "$SETTINGS" "sessionStorage.getItem" "the token is read from sessionStorage"
# the upstream theme toggle legitimately uses localStorage; the token must not.
if grep 'localStorage' "$SETTINGS" | grep -qiv theme; then
  fail "the settings editor uses localStorage for something other than the theme (the token must stay in sessionStorage)"
else
  pass
fi
assert_file_contains "$SETTINGS" 'class="pw-confirm"' "the disruptive path has a pw-confirm dialog"
assert_file_contains "$SETTINGS" "confirm: true" "the disruptive body carries confirm: true"
# no HTML-parsing sink: the page renders server-supplied error/output text.
# (It keeps upstream styling, so it is deliberately NOT in the design-token
# structural check below — but the injection-sink rule applies in full.)
if grep -qE 'innerHTML|insertAdjacentHTML|document\.write' "$SETTINGS"; then
  fail "the settings editor grew an HTML-parsing sink; server-influenced text must go through textContent"
else
  pass
fi
# the excluded keys are named (refused server-side, skipped and hidden client-side)
assert_file_contains "$SETTINGS" "AdminPassword" "the settings editor knows the excluded password keys"
assert_file_contains "$SETTINGS" "RESTAPIEnabled" "and the REST lifeline keys"
assert_file_contains "$SETTINGS" "CrossplayPlatforms" "and the unsupported tuple key"
assert_file_contains "$SETTINGS" "pw-live-hidden" \
  "live mode hides the unsaveable fields instead of offering dead controls"
# upstream bug, fixed in the fork: a later layout rule set `display: flex` on
# the success/error banners, overriding their default `display: none` and
# rendering both permanently as empty green/red bars. The layout rule must
# never set display — showMessage() owns that via inline style.
if awk '/\.success-message, \.error-message \{/,/\}/' "$SETTINGS" | grep -q 'display:'; then
  fail "the shared banner layout rule sets display, resurfacing the empty-banner bug"
else
  pass
fi

# the two controls, and only those two: apply-without-restart is deliberately absent
assert_file_contains "$EDITOR" 'id="btn-save"' "the editor has a Save control"
assert_file_contains "$EDITOR" 'id="btn-save-apply"' "the editor has a Save and apply control"
assert_file_contains "$EDITOR" "'engine_save'" "Save enqueues engine_save"
assert_file_contains "$EDITOR" "'engine_save_apply_restart'" \
  "Save and apply enqueues engine_save_apply_restart"
assert_file_not_contains "$EDITOR" "'engine_apply'" \
  "apply-without-restart is not offered (Engine.ini only takes effect on restart)"

# mutations carry the token header, from sessionStorage and nowhere else
assert_file_contains "$EDITOR" "X-Palwarden-Token" "the editor sends the token header"
assert_file_contains "$EDITOR" "sessionStorage.getItem" "the token is read from sessionStorage"
assert_file_not_contains "$EDITOR" "localStorage" "the token never lands in localStorage"
# the token comes from the API, with the operator prompt kept only as a fallback
assert_file_contains "$EDITOR" "'/api/token'" "the editor fetches the token from /api/token"
assert_file_contains "$EDITOR" "window.prompt" \
  "the prompt fallback survives, for a server without /api/token"
assert_file_not_contains "$EDITOR" "document.cookie" "the token is never put in a cookie"
assert_file_not_contains "$EDITOR" "Authorization: Bearer" \
  "the token does not try to share the Basic auth header"

# the disruptive path goes through pw-confirm, with confirm: true in the body
assert_file_contains "$EDITOR" 'class="pw-confirm"' "the disruptive path has a pw-confirm dialog"
assert_file_contains "$EDITOR" "showModal" "the confirm dialog is modal (focus-trapped, Esc cancels)"
assert_file_contains "$EDITOR" "confirm: true" "the disruptive body carries confirm: true"
assert_file_contains "$EDITOR" 'aria-live="polite"' "the job log is announced politely"
assert_file_contains "$EDITOR" 'class="pw-log' "job progress goes in a pw-log region"
assert_file_contains "$EDITOR" 'id="toast"' "outcomes go in a pw-toast"

# structural checks a grep cannot express: no HTML-parsing sink on a page that
# renders server-supplied error/blocked_by/Origin text, only vocabulary tokens,
# and the two request bodies carrying no param key besides settings/confirm.
#
# Checks 1-3 run over EVERY first-party page. The dashboard renders the same
# API's strings and the Backups page renders archive names and job output too, so
# the reasoning is identical; checking only the editor would let the guard pass
# while a sibling page grew the exact hole it exists to prevent.
structural="$(python3 - "$EDITOR" "$REPO/webui/palwarden.html" "$REPO/webui/backups.html" "$REPO/webui/players.html" "$REPO/webui/palwarden-ui.css" <<'PY'
import re, sys

# Every way a string can become markup instead of text. The 403 reflects the
# request's Origin back and error/blocked_by are attacker-influenceable, so any
# one of these turns a hostile server string into script that can read the
# mutation token out of sessionStorage. innerHTML is listed here too: the ""
# clearing idiom is allowed below, nothing else is.
#
# Each pattern is written against the spellings that reach the same sink, because
# an earlier version of this guard required `=` immediately after the property and
# was therefore blind to `innerHTML +=` — the append form, which is exactly how the
# job log would grow a hole (`pre.innerHTML += line`). Eight bypasses passed it.
SINKS = (
    # `+=` as well as `=`. The `= ""` clearing idiom is exempted below; `+= ""` is
    # not, because it is not a clear.
    (r"\.innerHTML\s*(?:\+?=)\s*([^;\n]*)", "innerHTML"),
    (r"\.outerHTML\s*(?:\+?=)\s*([^;\n]*)", "outerHTML"),
    # The bracketed spelling reaches the same setter without a dotted access.
    (r"\[\s*['\"](?:inner|outer)HTML['\"]\s*\]\s*\+?=", "bracketed HTML property"),
    # Bare names, not dotted calls: a bound alias
    # (`const ins = node.insertAdjacentHTML.bind(node)`) hides the dot.
    (r"\binsertAdjacentHTML\b", "insertAdjacentHTML"),
    (r"\bdocument\.write(?:ln)?\s*\(([^;\n]*)", "document.write"),
    (r"\.setHTMLUnsafe\s*\(([^;\n]*)", "setHTMLUnsafe"),
    # Range.createContextualFragment and DOMParser both parse a string into nodes
    # that are then inserted with append() — no HTML property is ever assigned.
    (r"\bcreateContextualFragment\s*\(", "createContextualFragment"),
    (r"\bDOMParser\b", "DOMParser"),
    # An <iframe srcdoc="…"> is a document built from a string, attribute or
    # property.
    (r"\bsrcdoc\b", "srcdoc"),
    # A <template> is only useful once its content is cloned into the document,
    # and its content is markup by construction. No page has one; if one is
    # ever wanted, revisit this guard rather than deleting it.
    (r"<template\b", "template element"),
)
# Raw colour in any notation, not just hex: rgba() slipped past the hex-only
# version of this check twice in this very file.
COLOR_PATTERNS = (
    r"#[0-9a-fA-F]{3,8}\b",
    # Every CSS colour function, not just the ones in use today: the point is
    # that a future edit cannot slip a literal colour past the token discipline.
    r"\b(?:rgb|rgba|hsl|hsla|hwb|lab|lch|oklab|oklch|color|color-mix)\s*\(",
)

bad = []
for path in sys.argv[1:]:
    if path.endswith(".css"):
        continue  # the shared stylesheet gets its own check below (2b)
    name = path.rsplit("/", 1)[-1]
    src = open(path, encoding="utf-8").read()

    # 1. No HTML-parsing sink. The one exception is clearing a node with "", and it
    #    is keyed to the `=` form: `innerHTML += ""` is an append, not a clear, and
    #    a guard that exempted it would exempt the append spelling entirely.
    for pattern, label in SINKS:
        for m in re.finditer(pattern, src):
            arg = (m.group(1).strip() if m.groups() else "")
            if (label == "innerHTML" and "+=" not in m.group(0)
                    and arg in ('""', "''")):
                continue
            bad.append("%s: %s used (%r)" % (name, label, arg or m.group(0)))

    # 2. Raw colours only inside token blocks. The tokens live in the shared
    #    stylesheet (palwarden-ui.css, checked below); a page's own <style>
    #    must be colourless outside a :root block, and a page with no :root at
    #    all must link the shared stylesheet.
    style = re.search(r"<style>(.*?)</style>", src, re.S)
    if not style:
        bad.append("%s: no <style> block" % name)
    else:
        css = style.group(1)
        root = re.search(r":root\s*\{.*?\}", css, re.S)
        if not root and 'palwarden-ui.css' not in src:
            bad.append("%s: no :root token block and no shared stylesheet" % name)
        outside = css.replace(root.group(0), "") if root else css
        for pattern in COLOR_PATTERNS:
            for m in re.finditer(pattern, outside):
                bad.append("%s: raw colour outside :root: %s" % (name, m.group(0)))

    # 3. No inline style attributes.
    if re.search(r"\sstyle=", src):
        bad.append("%s: inline style attribute" % name)

# 2b. The shared stylesheet: raw colours only inside the token blocks
#     (:root and the [data-theme] theme override).
shared = open(sys.argv[len(sys.argv) - 1], encoding="utf-8").read()
tokens = re.compile(r"(?::root|\[data-theme=[^\]]*\])[^{]*\{[^}]*\}")
outside = tokens.sub("", shared)
for pattern in COLOR_PATTERNS:
    for m in re.finditer(pattern, outside):
        bad.append("palwarden-ui.css: raw colour outside the token blocks: %s" % m.group(0))

# 4. The POSTed params objects mention no key other than settings/confirm, and
#    no JSON boolean inside settings. Editor only (argv[1]).
src = open(sys.argv[1], encoding="utf-8").read()
calls = re.findall(r"runJob\(\s*'([a-z_]+)'\s*,\s*\{([^}]*)\}", src)
if len(calls) != 2:
    bad.append("expected exactly 2 runJob call sites, found %d" % len(calls))
for action, params in calls:
    keys = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*:", params)
    for key in keys:
        if key not in ("settings", "confirm"):
            bad.append("%s passes an unrecognised param key: %s" % (action, key))
    if action == "engine_save_apply_restart" and "confirm: true" not in params:
        bad.append("engine_save_apply_restart is missing confirm: true")
    if action == "engine_save" and "confirm" in keys:
        bad.append("engine_save should not send confirm")
    if re.search(r"settings\s*:\s*(true|false)", params):
        bad.append("%s sends a boolean for settings" % action)

print("OK" if not bad else "; ".join(bad))
PY
)"
assert_eq "$structural" "OK" "the editor's DOM/CSS/payload invariants hold"

# --- exercise the real collectSettings() under node -------------------------
# A grep proving a button exists is weak; this runs the page's own payload
# builder against a stubbed form and checks the object the API would receive.
if command -v node >/dev/null 2>&1; then
  CS_JS="$WORK/collectSettings.js"
  awk '/^const SETTINGS = \[/{f=1} f{print} f && /^\];/{exit}' "$EDITOR" > "$CS_JS"
  awk '/^function collectSettings\(\)\{/{f=1} f{print} f && /^}/{exit}' "$EDITOR" >> "$CS_JS"
  cat >> "$CS_JS" <<'EOF'

// Stub form state: el(id) returns the input nodes collectSettings reads.
let STATE = {};
function el(id){ return STATE[id]; }
function form(rows){
  STATE = {};
  for (const s of SETTINGS) {
    STATE[s.env + "_enable"] = { checked: false };
    STATE[s.env] = s.type === "bool" ? { checked: false } : { value: "" };
  }
  for (const [env, spec] of Object.entries(rows)) {
    STATE[env + "_enable"].checked = spec.managed !== false;
    if ("checked" in spec) STATE[env].checked = spec.checked;
    if ("value" in spec) STATE[env].value = spec.value;
  }
}
const KNOWN = new Set(SETTINGS.map(s => s.env));
let failures = 0;
function check(desc, cond) { if (!cond) { failures++; console.log("FAIL: " + desc); } }

// nothing managed -> empty object (the API refuses an empty settings map, so the
// page must not post one)
form({});
check("no managed rows yields no settings", Object.keys(collectSettings()).length === 0);

// a managed row with a blank value is not sent (it would fail normalize_value)
form({ NET_SERVER_MAX_TICK_RATE: { value: "" } });
check("a blank managed number is omitted", Object.keys(collectSettings()).length === 0);

// an unmanaged row is never sent even with a value: engine_save merges, so an
// untouched key must stay whatever engine.env already says
form({ NET_SERVER_MAX_TICK_RATE: { managed: false, value: "60" } });
check("an unmanaged row is omitted", Object.keys(collectSettings()).length === 0);

form({
  NET_SERVER_MAX_TICK_RATE: { value: " 60 " },
  LEVEL_STREAMING_ACTORS_UPDATE_TIME_LIMIT: { value: "5.5" },
  ASYNC_LOADING_THREAD_ENABLED: { checked: true },
  EVENT_DRIVEN_LOADER_ENABLED: { checked: false },
});
const got = collectSettings();
check("only the managed rows are sent", Object.keys(got).length === 4);
check("every key is one the worker knows", Object.keys(got).every(k => KNOWN.has(k)));
check("every value is a string", Object.values(got).every(v => typeof v === "string"));
check("whitespace is trimmed", got.NET_SERVER_MAX_TICK_RATE === "60");
check("floats survive", got.LEVEL_STREAMING_ACTORS_UPDATE_TIME_LIMIT === "5.5");
check("a true bool is 1, not true", got.ASYNC_LOADING_THREAD_ENABLED === "1");
check("a false bool is 0, not false", got.EVENT_DRIVEN_LOADER_ENABLED === "0");

// the wire form: no JSON booleans anywhere inside settings, and the two bodies
// carry no param key the worker's whitelist would reject
const save = JSON.stringify({ action: "engine_save", params: { settings: got } });
const apply = JSON.stringify({ action: "engine_save_apply_restart", params: { settings: got, confirm: true } });
check("engine_save body has no boolean setting", !/:(true|false)/.test(JSON.stringify(got)));
check("engine_save sends only settings",
      JSON.stringify(Object.keys(JSON.parse(save).params).sort()) === '["settings"]');
check("engine_save_apply_restart sends only settings and confirm",
      JSON.stringify(Object.keys(JSON.parse(apply).params).sort()) === '["confirm","settings"]');
check("confirm is the only boolean in the disruptive body",
      JSON.parse(apply).params.confirm === true);
console.log(failures === 0 ? "OK" : "FAIL");
EOF
  cs_out="$(node "$CS_JS" 2>&1)"
  assert_eq "$cs_out" "OK" "collectSettings() extracted from the editor builds an acceptable payload"

elif [ -n "${CI:-}" ]; then
  # This is the only test that executes the page's own code. Silently skipping it
  # when a runner image changes would delete the page's behavioural coverage
  # without anyone noticing, so in CI a missing node is a failure, not a skip.
  # (.github/workflows/ci.yml installs node explicitly for exactly this.)
  fail "node is required in CI to execute the editor's collectSettings()"
else
  echo "  (skipping the node checks of collectSettings(): node not found)" >&2
fi

# --- exercise the real token() under node ------------------------------------
# The greps above prove /api/token and window.prompt both appear in the file; they
# cannot prove which one runs when. Run the page's own token() against a stubbed
# fetch and assert the happy path never prompts, the fallback still does, and a
# 401 refuses to prompt for a token that could not help.
if command -v node >/dev/null 2>&1; then
  TOK_JS="$WORK/token.js"
  {
    grep '^const TOKEN_KEY' "$EDITOR"
    grep '^function errText' "$EDITOR"
    awk '/^async function token\(\)\{/{f=1} f{print} f && /^}/{exit}' "$EDITOR"
  } > "$TOK_JS"
  cat >> "$TOK_JS" <<'EOF'

let failures = 0;
function check(desc, cond) { if (!cond) { failures++; console.log("FAIL: " + desc); } }

// Stubs. `log` is the page's job-log writer; we only need it not to throw.
const logged = [];
function log(line) { logged.push(line); }
let store = {};
global.sessionStorage = {
  getItem(k) { return Object.prototype.hasOwnProperty.call(store, k) ? store[k] : null; },
  setItem(k, v) { store[k] = String(v); },
  removeItem(k) { delete store[k]; },
};
let fetches = 0, prompts = 0, promptAnswer = null, responder = null;
global.fetch = async (url, opts) => { fetches++; return responder(url, opts); };
global.window = { prompt: () => { prompts++; return promptAnswer; } };
function reset(r) { store = {}; fetches = 0; prompts = 0; promptAnswer = null; responder = r; }
function json(status, body) {
  return { status: status, ok: status >= 200 && status < 300, json: async () => body };
}

(async () => {
  // 1. happy path: fetched, cached, and NOT prompted for
  reset((url) => { check("fetches /api/token", url === "/api/token"); return json(200, {ok: true, data: {token: "T-from-api"}}); });
  check("returns the fetched token", (await token()) === "T-from-api");
  check("the happy path never prompts", prompts === 0);
  check("the fetched token is cached in sessionStorage", store[TOKEN_KEY] === "T-from-api");

  // 2. a cached token costs no request
  reset(() => { throw new Error("must not fetch"); });
  store[TOKEN_KEY] = "T-cached";
  check("a cached token is reused", (await token()) === "T-cached");
  check("a cached token issues no request", fetches === 0);

  // 3. fallback: the endpoint is missing (an older server) -> prompt
  reset(() => json(404, {ok: false, error: "unknown endpoint"}));
  promptAnswer = "T-typed";
  check("a 404 falls back to the prompt", (await token()) === "T-typed");
  check("the fallback prompted exactly once", prompts === 1);
  check("the typed token is cached too", store[TOKEN_KEY] === "T-typed");

  // 3b. and for a hard network failure as well
  reset(() => { throw new Error("network down"); });
  promptAnswer = "T-typed-2";
  check("a network failure falls back to the prompt", (await token()) === "T-typed-2");

  // 3c. a cancelled prompt is an error, not an empty token on the wire
  reset(() => json(404, {ok: false}));
  promptAnswer = null;
  let cancelled = null;
  try { await token(); } catch (e) { cancelled = e; }
  check("a cancelled prompt throws", cancelled !== null);
  check("no token is cached after a cancelled prompt", !(TOKEN_KEY in store));

  // 4. a 401 is the Basic session, not the token: refuse, do not prompt
  reset(() => json(401, {ok: false, error: "authentication required"}));
  promptAnswer = "T-would-not-help";
  let err = null;
  try { await token(); } catch (e) { err = e; }
  check("a 401 throws", err !== null);
  check("a 401 does NOT prompt for a token", prompts === 0);
  check("the 401 message says to sign in again", /reload/i.test(String(err && err.message)));
  check("nothing is cached after a 401", !(TOKEN_KEY in store));

  console.log(failures === 0 ? "OK" : "FAIL");
})();
EOF
  tok_out="$(node "$TOK_JS" 2>&1)"
  assert_eq "$tok_out" "OK" "token() extracted from the editor fetches, caches, and only prompts as a fallback"
elif [ -n "${CI:-}" ]; then
  fail "node is required in CI to execute the editor's token()"
else
  echo "  (skipping the node checks of token(): node not found)" >&2
fi

# ...and the exact wire shape the page builds is accepted by the real validators,
# strings for bools included (a shape check alone would not prove that).
assert_eq "$(post_json '{"action":"engine_save","params":{"settings":{"NET_SERVER_MAX_TICK_RATE":"60","ASYNC_LOADING_THREAD_ENABLED":"1","LEVEL_STREAMING_ACTORS_UPDATE_TIME_LIMIT":"5.5"}}}')" \
  "202" "the string-valued payload the page posts is accepted by the API"
assert_eq "$(post_json '{"action":"engine_save_apply_restart","params":{"settings":{"NET_SERVER_MAX_TICK_RATE":"60"},"confirm":true}}')" \
  "409" "the disruptive payload the page posts validates (and serialises behind the pending restart)"

# ===========================================================================
# Task 8: /api/palwarden-config (GET/PUT), server_wake admission, and the
# token lifecycle across the public API (spec §7.2, §7.3, §4.4).
# A dedicated server on a fresh queue: wake admission must see a queue with
# no leftovers from the tests above.
# ===========================================================================
PORT2=$((PORT + 1))
JOBS2="$WORK/jobs-t8"
LCS2="$WORK/lifecycle-state"
start_server "$PORT2" "$JOBS2" "$WORK/server-t8.log"
PID2=$!   # cleanup must reap this one too: a leaked server squats the port
          # and every later run silently tests the stale process instead
U2="http://127.0.0.1:$PORT2"

WTOK="WEBUI-TOKEN-MARKER-9d41"
ops_write() {  # ops_write '<json partial over the defaults>'
  PYTHONPATH="$REPO/lib" PALWARDEN_OPS_FILE="$WORK/ops.env" \
  PALWORLD_GROUP="$(id -gn)" python3 -c '
import json, sys
import palwarden_ops as ops
cfg = dict(ops.DEFAULTS)
cfg.update(json.loads(sys.argv[1]))
ops.write_config(ops.OPS_FILE, cfg)' "$1"
}
lc2() { PALWARDEN_LIFECYCLE_STATE_DIR="$LCS2" PYTHONPATH="$REPO/lib" python3 -c "$1"; }
get_cfg()  { body -u "$CREDS" "$U2/api/palwarden-config"; }
put_code() { code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
               -X PUT --data-binary "$1" "$U2/api/palwarden-config"; }
put_body() { body -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
               -X PUT --data-binary "$1" "$U2/api/palwarden-config"; }
wake_code() { code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
               -X POST -d "{\"action\":\"server_wake\",\"params\":$1}" "$U2/api/jobs"; }
wake_body() { body -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
               -X POST -d "{\"action\":\"server_wake\",\"params\":$1}" "$U2/api/jobs"; }
job_raw()   { cat "$JOBS2/$1.json"; }

# --- GET /api/palwarden-config ----------------------------------------------
assert_eq "$(code "$U2/api/palwarden-config")" "401" "config GET needs the Basic session"
rm -f "$WORK/ops.env"
cfg="$(get_cfg)"
assert_contains "$cfg" '"IDLE_TIMEOUT": 0' "GET yields the effective defaults (idle starts disabled)"
assert_contains "$cfg" '"IDLE_CHECK_INTERVAL": 60' "...including the check interval"
assert_contains "$cfg" '"token_configured": false' "no token stored reads as false"
if grep -q "KNOCK_TOKEN" <<<"$cfg"; then fail "GET must not carry a KNOCK_TOKEN field at all"; else pass "GET carries no KNOCK_TOKEN field"; fi
ops_write "{\"KNOCK_TOKEN\": \"$WTOK\"}"
cfg="$(get_cfg)"
assert_contains "$cfg" '"token_configured": true' "a stored token reads as true"
if grep -q "$WTOK" <<<"$cfg"; then fail "GET leaked the stored token"; else pass "GET never carries the stored token"; fi
if grep -q "redacted" <<<"$cfg"; then fail "config GET must not use a redaction sentinel"; else pass "no magic sentinel in the config view"; fi
# a malformed file fails closed (500), not defaults-as-truth
printf 'IDLE_TIMEOUT=30\n' > "$WORK/ops.env"
assert_eq "$(code -u "$CREDS" "$U2/api/palwarden-config")" "500" "a malformed ops file answers 500, not defaults"

# --- PUT /api/palwarden-config: the mutation gauntlet ------------------------
assert_eq "$(code -u "$CREDS" -X PUT -H 'Content-Type: application/json' \
  -d '{"IDLE_TIMEOUT":"30"}' "$U2/api/palwarden-config")" "403" "PUT needs the token header"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Sec-Fetch-Site: cross-site' -X PUT \
  -H 'Content-Type: application/json' -d '{"IDLE_TIMEOUT":"30"}' "$U2/api/palwarden-config")" \
  "403" "cross-origin PUT refused"
assert_eq "$(code -X PUT "$U2/api/palwarden-config")" "401" "unauthenticated PUT is 401"
assert_eq "$(put_code 'not json')" "400" "PUT refuses non-JSON"
assert_eq "$(put_code '["IDLE_TIMEOUT"]')" "400" "PUT refuses a non-object body"
assert_eq "$(put_code '{}')" "400" "PUT refuses an empty object (nothing to save)"
assert_eq "$(put_code '{"NOPE":"1"}')" "400" "PUT refuses an unknown key"
assert_eq "$(put_code '{"IDLE_TIMEOUT":"99999"}')" "400" "PUT refuses an out-of-range value"
assert_eq "$(put_code '{"KNOCK_TOKEN":"'"$(python3 -c 'print("x"*513)')"'"}')" "400" "PUT refuses an oversized token"
leak="$(put_body '{"KNOCK_TOKEN":"a\u0007'"$WTOK"'"}')"
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' -X PUT \
  -d '{"KNOCK_TOKEN":"a\u0007'"$WTOK"'"}' "$U2/api/palwarden-config")" "400" "PUT refuses a control-character token"
if grep -q "$WTOK" <<<"$leak"; then fail "the 400 error echoes the submitted token"; else pass "the 400 error never echoes the submitted token"; fi

# --- PUT success: job handle back, token only in the private queue -----------
enq="$(put_body '{"IDLE_TIMEOUT":"30"}')"
assert_contains "$enq" '"id"' "PUT returns a job handle"
CID="$(printf '%s' "$enq" | sed -n 's/.*"id": *"\([0-9a-f]*\)".*/\1/p')"
assert_eq "$(python3 -c "
import json, sys
job = json.load(open(sys.argv[1]))
print(job['action'], job['state'], job['params']['settings']['IDLE_TIMEOUT'])" \
  "$JOBS2/$CID.json")" "palwarden_config_save queued 30" \
  "the queued job carries the normalised partial"
assert_eq "$(stat -c %a "$JOBS2/$CID.json")" "600" "the queued job file is 0600"
enq="$(put_body "{\"KNOCK_TOKEN\": \"$WTOK\", \"IDLE_TIMEOUT\": \"45\"}")"
CID2="$(printf '%s' "$enq" | sed -n 's/.*"id": *"\([0-9a-f]*\)".*/\1/p')"
if grep -q "$WTOK" <<<"$enq"; then fail "the 202 response echoes the submitted token"; else pass "the 202 response carries only the job id"; fi
if grep -q "$WTOK" "$JOBS2/$CID2.json"; then pass "the private queue keeps the token for the worker"; else fail "the queued job lost its token before the worker ran"; fi
detail="$(body -u "$CREDS" "$U2/api/jobs/$CID2")"
if grep -q "$WTOK" <<<"$detail"; then fail "job detail leaks the queued token"; else pass "job detail redacts the queued token"; fi
assert_contains "$detail" '"KNOCK_TOKEN": "<redacted>"' "job detail shows the redaction marker"
assert_contains "$detail" '"IDLE_TIMEOUT": "45"' "job detail keeps the non-secret fields"
listing="$(body -u "$CREDS" "$U2/api/jobs")"
if grep -q "$WTOK" <<<"$listing"; then fail "the job list leaks the queued token"; else pass "the job list redacts the queued token"; fi

# --- server_wake admission ----------------------------------------------------
assert_eq "$(wake_code '{"wake_generation":"'"$(python3 -c 'print("0"*32)')"'","wake_expires_at":4000000000}')" \
  "400" "a caller-supplied wake_generation is refused"
assert_eq "$(wake_code '{"wake_expires_at":4000000000}')" \
  "400" "a caller-supplied wake_expires_at is refused"
# v2 (spec 10.2): every internal key is caller-forbidden, even as null —
# "present but empty" is still a caller claiming the server's minting role.
for forged in wake_fence_version wake_generation wake_expires_at wake_boot_id \
              wake_admitted_boottime_ns wake_expires_boottime_ns; do
  assert_eq "$(wake_code "{\"$forged\":null}")" "400" \
    "a caller-supplied $forged (even null) is refused"
done
assert_eq "$(wake_code '{"reason":"'"$(python3 -c 'print("r"*201)')"'"}')" \
  "400" "an over-long reason is refused"
rm -rf "$LCS2"
assert_eq "$(wake_code '{}')" "409" "no state file means unknown: wake not admitted"
lc2 'import palwarden_lifecycle as lc; lc.ensure_state(); lc.write_state("active", "update", rotate=True, force=True)'
assert_eq "$(wake_code '{}')" "409" "active maintenance: wake not admitted"
lc2 'import palwarden_lifecycle as lc; lc.write_state("unsafe", "restore")'
assert_eq "$(wake_code '{}')" "409" "an unsafe marker: wake not admitted"
lc2 'import palwarden_lifecycle as lc; lc.write_state("idle", rotate=True, force=True)'
GEN2="$(lc2 'import palwarden_lifecycle as lc; print(lc.read_state()["generation"])')"
NOW2="$(date +%s)"
assert_eq "$(wake_code '{"reason":"player at the gate"}')" "202" "an idle lifecycle admits the wake"
wid="$(printf '%s' "$(wake_body '{"reason":"player at the gate"}')" | sed -n 's/.*"id": *"\([0-9a-f]*\)".*/\1/p')"
out="$(python3 -c "
import json, sys, time
job = json.load(open(sys.argv[1]))
p = job['params']
now = int(sys.argv[3])
now_bt = time.clock_gettime_ns(time.CLOCK_BOOTTIME)
boot = open('/proc/sys/kernel/random/boot_id').read().strip()
gen_ok = p['wake_generation'] == sys.argv[2]
exp = p['wake_expires_at']
admitted = p.get('wake_admitted_boottime_ns')
expires_bt = p.get('wake_expires_boottime_ns')
v2_ok = (p.get('wake_fence_version') == 2
         and p.get('wake_boot_id') == boot
         and isinstance(admitted, int) and not isinstance(admitted, bool)
         and isinstance(expires_bt, int) and not isinstance(expires_bt, bool)
         and expires_bt - admitted == 15_000_000_000
         and admitted <= now_bt < expires_bt)
print('gen' if gen_ok else 'BADGEN',
      'exp' if now + 12 <= exp <= now + 16 else 'BADEXP %d' % exp,
      'v2' if v2_ok else 'BADV2',
      p.get('reason'))" "$JOBS2/$wid.json" "$GEN2" "$NOW2")"
assert_eq "$out" "gen exp v2 player at the gate" \
  "the server mints the full v2 fence itself (generation, ~15s expiry, boot id, BOOTTIME pair)"
# a queued disruptive job fences admission (posted to THIS server's fresh
# queue — the main server's queue carries leftovers from the tests above)
assert_eq "$(code -u "$CREDS" -H "$TOKHDR" -H 'Content-Type: application/json' \
  -d '{"action":"graceful_stop","params":{"confirm":true}}' "$U2/api/jobs")" "202" \
  "a disruptive job queues behind nothing"
assert_eq "$(wake_code '{}')" "409" "a queued disruptive job blocks wake admission"
rm -f "$JOBS2"/*.json   # clear the blocker for anything below

# --- exercise the real collectOpsSettings()/wakeParams() under node ----------
# Task 9: the panel's payload builder decides what the PUT body carries —
# only changed keys, typed values, and the token only when the operator
# actually typed one. Extract the two pure functions from the dashboard and
# run them against a stubbed form and baseline (same tier style as the
# editor's collectSettings() checks above).
if command -v node >/dev/null 2>&1; then
  OPS_JS="$WORK/ops_panel.js"
  {
    awk '/^function collectOpsSettings\(form, baseline\)/{f=1} f{print} f && /^}/{exit}' "$REPO/webui/palwarden.html"
    awk '/^function wakeParams\(reason\)/{f=1} f{print} f && /^}/{exit}' "$REPO/webui/palwarden.html"
  } > "$OPS_JS"
  cat >> "$OPS_JS" <<'EOF'

let failures = 0;
function check(desc, cond) { if (!cond) { failures++; console.log("FAIL: " + desc); } }

const BASE = { IDLE_TIMEOUT: 0, IDLE_CHECK_INTERVAL: 60, KNOCK_ENABLED: true,
               KNOCK_COOLDOWN: 600, token_configured: false };
const FORM = { idleTimeout: "0", idleInterval: "60", knockEnabled: true,
               cooldown: "600", token: "" };
function form(over) { return Object.assign({}, FORM, over); }

// unchanged form -> nothing to save
let r = collectOpsSettings(form(), BASE);
check("unchanged form yields no error", !r.error);
check("unchanged form yields no keys", Object.keys(r.settings).length === 0);

// one changed number -> exactly that key, typed as a number
r = collectOpsSettings(form({ idleTimeout: "300" }), BASE);
check("one changed key", JSON.stringify(r.settings) === '{"IDLE_TIMEOUT":300}');

// whitespace survives typing but not the wire
r = collectOpsSettings(form({ idleInterval: " 45 " }), BASE);
check("whitespace trimmed to a number", JSON.stringify(r.settings) === '{"IDLE_CHECK_INTERVAL":45}');

// a non-integer is an operator error, not a silent drop
r = collectOpsSettings(form({ cooldown: "abc" }), BASE);
check("non-integer reports an error", !!r.error && !r.settings);

// the toggle sends a JSON boolean
r = collectOpsSettings(form({ knockEnabled: false }), BASE);
check("knock toggle is a boolean", r.settings.KNOCK_ENABLED === false);

// token: blank means keep — the placeholder is an attribute, never a value
r = collectOpsSettings(form({ token: "" }), BASE);
check("blank token is omitted", !("KNOCK_TOKEN" in r.settings));

// typed token rides alone when nothing else changed
r = collectOpsSettings(form({ token: "s3cr3t" }), BASE);
check("typed token is sent verbatim", r.settings.KNOCK_TOKEN === "s3cr3t");
check("typed token rides alone", Object.keys(r.settings).length === 1);

// mixed edit: numbers + toggle + token together
r = collectOpsSettings(form({ idleTimeout: "120", knockEnabled: false, token: "t0" }), BASE);
check("mixed edit carries three keys",
      Object.keys(r.settings).sort().join(",") === "IDLE_TIMEOUT,KNOCK_ENABLED,KNOCK_TOKEN");

// a blank field must never serialise as an empty-string clear (the clear is
// its own button, never a side effect of Save)
check("blank never serialises as empty-string clear",
      !("KNOCK_TOKEN" in collectOpsSettings(form(), BASE).settings));

// wake params: blank/whitespace reason is omitted entirely (the worker
// refuses an empty reason), text is trimmed, and no fence field appears
check("blank reason omitted", JSON.stringify(wakeParams("")) === "{}");
check("whitespace reason omitted", JSON.stringify(wakeParams("   ")) === "{}");
check("reason trimmed",
      JSON.stringify(wakeParams("  player at the gate ")) === '{"reason":"player at the gate"}');
check("wake params never carry fence fields",
      !("wake_generation" in wakeParams("x")) && !("wake_expires_at" in wakeParams("x")));

console.log(failures === 0 ? "OK" : "FAIL");
EOF
  ops_out="$(node "$OPS_JS" 2>&1)"
  assert_eq "$ops_out" "OK" "collectOpsSettings()/wakeParams() extracted from the dashboard build acceptable payloads"
elif [ -n "${CI:-}" ]; then
  fail "node is required in CI to execute the dashboard's ops-panel builders"
else
  echo "  (skipping the node checks of the ops panel: node not found)" >&2
fi

# The panel must never preload or echo the secret: the token field is a
# password input with no value attribute, and the page never names the
# server-minted fence fields (a caller that supplies them is refused 400).
DASH="$REPO/webui/palwarden.html"
assert_file_contains "$DASH" 'type="password"' "the token field is a password input"
if grep -q 'ops-knock-token[^>]*value=' "$DASH"; then
  fail "the token input carries a value attribute (secret preloaded)"
else
  pass "the token input carries no value attribute"
fi
if grep -q 'wake_generation\|wake_expires_at' "$DASH"; then
  fail "the dashboard names the server-minted wake fence fields"
else
  pass "the dashboard never names the wake fence fields"
fi

assert_report
