#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# SOLI-01 Segment2: scenario-13 precondition-guard controls (unit tier).
#
# Three evidence tiers, all exercising the ACTUAL shipped artifacts, never a
# handwritten parallel copy:
#
#  T1  The REAL scenario-13 busy-refusal block is extracted from
#      tests/integration/test_discord_wake.sh by stable pattern anchors
#      (plus the real wait_svc/svc_state/db_hash/precond_evidence
#      definitions) and executed in a subshell against a logging docker stub
#      with a no-op sleep. Properties pinned: a failed/uncertain wake aborts
#      BEFORE any root retire (zero retire invocations), the panel evidence
#      is captured to a file instead of /dev/null, the abort exits nonzero,
#      EXIT cleanup still runs, and the healthy path still retires exactly
#      once.
#  T2  The REAL tests/fixtures/discord-wake/panel_job.py runs against a
#      stub webui implementing the actual job API schema (POST /api/jobs
#      202/409, GET /api/jobs/<id> job dicts) with SYNTHETIC credentials
#      through the fixture's own isolation seam. Properties pinned:
#      sanitized allowlisted evidence (http status, job id, terminal job
#      state/exit code, wake status/code), truthful exit codes (cooldown and
#      refusals are precondition FAILURES, ready/already_running are
#      successes), and zero credential/raw-body leakage.
#  T3  SOLP-01: the REAL cooldown diagnostic embedded in precond_evidence()
#      is extracted verbatim and executed with stub palwarden modules
#      injected into sys.modules, pinning that the producer's MILLISECOND
#      age is converted to the seconds the evidence line labels.
#  T4  SOLP-02: the REAL sanitize() is lifted from the fixture by AST (the
#      module is parsed, never imported or executed, so no credential file
#      is opened) and exec'd with synthetic CREDS injected. Properties
#      pinned: complete credential values are redacted BEFORE the lossy
#      whitespace-collapse/200-char truncation (a credential straddling the
#      cutoff leaves no fragment), containment and overlap redaction, the
#      collapse/bound/single-line behavior itself, and non-string empties.
#      Leak checks are boolean and never print the synthetic value.
#  T5  SOLP-03: the ACTUAL fixture runs against a raw loopback socket stub
#      of the real token/job schema whose controls ABORT connections without
#      responding. Properties pinned: token- and poll-stage transport
#      failures produce the documented bounded rc 4 with a stage-identifiable
#      transport line (no traceback, no credential/raw-body leakage); a
#      token-stage failure sends zero wake POSTs; a poll-stage failure after
#      an admitted wake keeps exactly one POST (never re-dispatches) and
#      claims no wake outcome; the scenario-13 guard still aborts with zero
#      root retires on rc 4.
#
# The stub webui is a schema-faithful MOCK: it proves the fixture's
# capture/exit conventions, not the runtime's behavior (that is the Docker
# tier's job, see .hermes/plans/discord-wake-soli-preconditions-result.md).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"

CALLER="$REPO/tests/integration/test_discord_wake.sh"
FIXTURE="$REPO/tests/fixtures/discord-wake/panel_job.py"
if [ ! -f "$CALLER" ] || [ ! -f "$FIXTURE" ]; then
  fail "subject files missing"
  assert_report
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pwsoli2unit.XXXXXX")" || { fail "scratch"; assert_report; }
cleanup() {
  [ -n "${STUB_PID:-}" ] && kill "$STUB_PID" 2>/dev/null
  [ -n "${T5_PID:-}" ] && kill "$T5_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

# =============================================================================
# T1 — the ACTUAL scenario-13 block, extracted by anchors (not line numbers)
# =============================================================================
BLOCK="$WORK/13-block.sh"
sed -n '/^# Root while the service is RUNNING must refuse/,/13: the refused retire did not stop the service/p' \
  "$CALLER" > "$BLOCK"
# Non-vacuity: the extraction must be the busy-refusal subcase, not empty and
# not a runaway range.
if [ ! -s "$BLOCK" ] \
   || ! grep -q 'panel_job.py wake retire-precheck' "$BLOCK" \
   || ! grep -q 'palwarden-waked retire' "$BLOCK" \
   || ! grep -q 'wait_svc' "$BLOCK" \
   || [ "$(wc -l < "$BLOCK")" -gt 120 ]; then
  fail "T1 harness gap: could not extract the scenario-13 busy-refusal block (harness gap, not evidence)"
  assert_report
  exit 1
fi
DEFS="$WORK/defs.sh"
{
  sed -n '/^wait_svc() {/,/done; }/p' "$CALLER"
  sed -n '/^svc_state() {/p' "$CALLER"
  sed -n '/^db_hash() {/p' "$CALLER"
  sed -n '/^game_starts() {/p' "$CALLER"
  sed -n '/^precond_evidence() {/,/^}/p' "$CALLER"
  sed -n '/^cooldown_settle() {/,/^}/p' "$CALLER"
} > "$DEFS"
grep -q '^wait_svc() {' "$DEFS" || { fail "T1 harness gap: wait_svc definition not found"; assert_report; exit 1; }
grep -q '^svc_state() {' "$DEFS" || { fail "T1 harness gap: svc_state definition not found"; assert_report; exit 1; }
grep -q '^db_hash() {' "$DEFS" || { fail "T1 harness gap: db_hash definition not found"; assert_report; exit 1; }
# The block may reference the precondition-evidence helper; if it does, its
# REAL definition must be extractable too (harness gap otherwise).
if grep -q 'precond_evidence' "$BLOCK" && ! grep -q '^precond_evidence() {' "$DEFS"; then
  fail "T1 harness gap: block uses precond_evidence but its definition was not extractable"
fi
# VR2: same rule for the bounded cooldown settle — if the block uses it, the
# REAL top-level definition must be extractable, or the regression is vacuous.
if grep -q 'cooldown_settle' "$BLOCK" && ! grep -q '^cooldown_settle() {' "$DEFS"; then
  fail "T1 harness gap: block uses cooldown_settle but its definition was not extractable"
  assert_report
  exit 1
fi

STUBS="$WORK/stubs.sh"
cat > "$STUBS" <<'EOF'
# docker stub: logs every invocation; controlled outcomes via env.
docker() {
  printf '%s\n' "$*" >> "$CALLS"
  case "$*" in
    *panel_job.py*wake*)
      printf 'STUB-PANEL-MARKER http=409 post_error=stub-refusal\n'
      return "${STUB_PANEL_RC:-0}" ;;
    *s6-svstat*)
      printf '%s (pid 42)\n' "${STUB_SVC_STATE:-down}" ;;
    *palwarden-waked*retire*)
      printf 'retire refused: service_not_stopped\n'
      return "${STUB_RETIRE_RC:-73}" ;;
    *sha256sum*)
      printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef  /var/lib/palworld/wake/receipts.sqlite3\n' ;;
    *vr2-cooldown-query*)
      # VR2 controlled cooldown state for the settle helper's query.
      # Default expired so every pre-existing case reaches its intended
      # panel outcome unchanged. A sequence file replays one state per
      # query (last line repeats), enabling active->expired ordering.
      if [ -n "${STUB_CD_SEQ_FILE:-}" ] && [ -s "${STUB_CD_SEQ_FILE:-}" ]; then
        local _n _t _l
        _n=$(grep -c 'vr2-cooldown-query' "$CALLS")
        _t=$(wc -l < "$STUB_CD_SEQ_FILE")
        _l=$_n; [ "$_l" -gt "$_t" ] && _l=$_t
        sed -n "${_l}p" "$STUB_CD_SEQ_FILE"
        return "${STUB_CD_RC:-0}"
      fi
      printf '%s\n' "${STUB_CD_STATE-expired}"
      return "${STUB_CD_RC-0}" ;;
    *) : ;;
  esac
  return 0
}
sleep() { :; }   # wait_svc's 1s poll steps become instant (bounded loop count)
EOF

run_block() { # -> prints subshell rc; sets CLEANUP_RAN via file
  ( set +e
    # Exported because the extracted block and the sourced stub consume them.
    export MAIN=fake-main CALLS="$WORK/calls.txt" DB=/var/lib/palworld/wake/receipts.sqlite3
    export SCRATCH="$WORK"
    export R12E=stubreceipt0000000000000000000000000f
    export h0=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef
    source "$DIR/../lib/assert.sh"
    source "$STUBS"
    source "$DEFS"
    trap 'printf 1 > "$WORK/cleanup.flag"' EXIT
    source "$BLOCK"
  ) > "$WORK/block.log" 2>&1
  printf '%s' "$?"
}

t1_reset() { rm -f "$WORK/calls.txt" "$WORK/cleanup.flag" "$WORK/13-precheck.out"; : > "$WORK/calls.txt"; }
retire_calls() { grep -c 'palwarden-waked.*retire' "$WORK/calls.txt" 2>/dev/null || true; }
cooldown_reads() { grep -c 'vr2-cooldown-query' "$WORK/calls.txt" 2>/dev/null || true; }
panel_wake_calls() { grep -c 'panel_job.py.*wake' "$WORK/calls.txt" 2>/dev/null || true; }
first_line_of() { grep -n "$1" "$WORK/calls.txt" | head -1 | cut -d: -f1; }

# --- control A: wake FAILED (fixture rc!=0) and the game never came up -------
# Desired (SOLI-01 guard): informative abort BEFORE any root retire.
# NOTE: set the stub controls on their own statements — a `VAR=x rc="$(...)"`
# prefix would apply only AFTER the command substitution already ran.
t1_reset
export STUB_PANEL_RC=4 STUB_SVC_STATE=down   # read by the sourced docker stub
rc_A="$(run_block)"
assert_ne "$rc_A" "0" "T1-A: failed precondition wake aborts the block nonzero (no fallthrough)"
assert_eq "$(retire_calls)" "0" "T1-A: ZERO root-retire invocations after a failed wake precondition"
assert_file_exists "$WORK/13-precheck.out" "T1-A: panel wake evidence captured to a file (not discarded to /dev/null)"
assert_file_contains "$WORK/13-precheck.out" "STUB-PANEL-MARKER" "T1-A: captured evidence contains the panel response evidence"
assert_file_contains "$WORK/block.log" "FAIL" "T1-A: the precondition failure is recorded as FAIL (not skip/pass)"
assert_file_not_contains "$WORK/block.log" "FAIL: 13: root retire refuses" \
  "T1-A: no busy-retire assertion is even attempted after the guard aborts"
assert_eq "$(cat "$WORK/cleanup.flag" 2>/dev/null)" "1" "T1-A: EXIT cleanup still runs when the guard aborts"

# --- control B: wake accepted (rc=0) but the game never reached up -----------
t1_reset
export STUB_PANEL_RC=0 STUB_SVC_STATE=down   # read by the sourced docker stub
rc_B="$(run_block)"
assert_ne "$rc_B" "0" "T1-B: accepted-but-never-running wake aborts the block nonzero"
assert_eq "$(retire_calls)" "0" "T1-B: ZERO root-retire invocations when the game never reached up"

# --- control C: healthy precondition (game up) — behavior preserved ---------
t1_reset
export STUB_PANEL_RC=0 STUB_SVC_STATE=up     # read by the sourced docker stub
rc_C="$(run_block)"
assert_eq "$(retire_calls)" "1" "T1-C: healthy precondition still executes exactly one busy retire"
assert_eq "$rc_C" "0" "T1-C: healthy precondition block completes without abort"
assert_file_not_contains "$WORK/block.log" "FAIL:" "T1-C: healthy precondition produced zero assertion failures"

# --- VR2 controls: the REAL extracted block + REAL cooldown_settle against ---
# --- a controlled cooldown state. Every abort must happen BEFORE the sole   ---
# --- panel submit: zero wake calls, zero retires, no 13-precheck.out.       ---

# --- control D: active -> expired settles with >=2 reads BEFORE one submit --
t1_reset
printf 'active\nexpired\n' > "$WORK/cd-seq.txt"
export STUB_CD_SEQ_FILE="$WORK/cd-seq.txt"
unset STUB_CD_STATE STUB_CD_RC
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_D="$(run_block)"
assert_eq "$rc_D" "0" "T1-D: active->expired cooldown settles and the block completes"
assert_eq "$(cooldown_reads)" "2" "T1-D: exactly two cooldown reads (active poll, then expired)"
assert_eq "$(panel_wake_calls)" "1" "T1-D: exactly ONE panel submit after settlement"
_cd="$(first_line_of 'vr2-cooldown-query')"; _wk="$(first_line_of 'panel_job.py')"
if [ -n "$_cd" ] && [ -n "$_wk" ] && [ "$_cd" -lt "$_wk" ]; then
  pass "T1-D: first cooldown read is ordered BEFORE the panel submit (calls.txt line $_cd < $_wk)"
else
  fail "T1-D: cooldown read was not ordered before the panel submit (cd='$_cd' wake='$_wk')"
fi
assert_eq "$(retire_calls)" "1" "T1-D: settled healthy path still retires exactly once"
unset STUB_CD_SEQ_FILE

# --- control E: cooldown stays active -> bounded poll timeout, fail closed --
t1_reset
export STUB_CD_STATE=active STUB_CD_RC=0
unset STUB_CD_SEQ_FILE
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_E="$(run_block)"
assert_ne "$rc_E" "0" "T1-E: always-active cooldown aborts the block nonzero (bounded poll, fail closed)"
assert_eq "$(cooldown_reads)" "30" "T1-E: settle is bounded by POLL COUNT (30 polls, sleep-stub safe)"
assert_eq "$(panel_wake_calls)" "0" "T1-E: ZERO panel submits while the cooldown stays active"
assert_eq "$(retire_calls)" "0" "T1-E: ZERO root-retire invocations while the cooldown stays active"
assert_path_absent "$WORK/13-precheck.out" "T1-E: no panel evidence file — the submit was never attempted"

# --- control F: invalid marker -> immediate fail closed (producer refuses) --
t1_reset
export STUB_CD_STATE=invalid STUB_CD_RC=0
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_F="$(run_block)"
assert_ne "$rc_F" "0" "T1-F: invalid cooldown marker aborts the block nonzero"
assert_eq "$(cooldown_reads)" "1" "T1-F: invalid fails closed on the FIRST read (no spin)"
assert_eq "$(panel_wake_calls)" "0" "T1-F: ZERO panel submits on an invalid cooldown marker"
assert_eq "$(retire_calls)" "0" "T1-F: ZERO root-retire invocations on an invalid cooldown marker"
assert_path_absent "$WORK/13-precheck.out" "T1-F: no panel evidence file — the submit was never attempted"

# --- control G: docker exec failure -> fail closed ---------------------------
t1_reset
export STUB_CD_STATE=expired STUB_CD_RC=1
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_G="$(run_block)"
assert_ne "$rc_G" "0" "T1-G: a failing cooldown query (docker rc=1) aborts the block nonzero"
assert_eq "$(panel_wake_calls)" "0" "T1-G: ZERO panel submits when the cooldown query errors"
assert_eq "$(retire_calls)" "0" "T1-G: ZERO root-retire invocations when the cooldown query errors"
assert_path_absent "$WORK/13-precheck.out" "T1-G: no panel evidence file — the submit was never attempted"

# --- control H: unparseable garbage -> fail closed ---------------------------
t1_reset
export STUB_CD_STATE='garbage-not-a-state' STUB_CD_RC=0
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_H="$(run_block)"
assert_ne "$rc_H" "0" "T1-H: unparseable cooldown output aborts the block nonzero"
assert_eq "$(panel_wake_calls)" "0" "T1-H: ZERO panel submits on unparseable cooldown output"
assert_path_absent "$WORK/13-precheck.out" "T1-H: no panel evidence file — the submit was never attempted"

# --- control I: EMPTY output with rc 0 must never read as settled -----------
t1_reset
export STUB_CD_STATE='' STUB_CD_RC=0
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_I="$(run_block)"
assert_ne "$rc_I" "0" "T1-I: empty cooldown output (rc 0) fails closed (no false green)"
assert_eq "$(panel_wake_calls)" "0" "T1-I: ZERO panel submits on empty cooldown output"
assert_path_absent "$WORK/13-precheck.out" "T1-I: no panel evidence file — the submit was never attempted"

# --- control J: missing marker proceeds (producer semantics) ----------------
t1_reset
export STUB_CD_STATE=missing STUB_CD_RC=0
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_J="$(run_block)"
assert_eq "$rc_J" "0" "T1-J: missing cooldown marker proceeds (matches start_if_down)"
assert_eq "$(panel_wake_calls)" "1" "T1-J: missing marker submits exactly once"
assert_eq "$(retire_calls)" "1" "T1-J: missing-marker healthy path retires exactly once"

# --- control K: expired marker proceeds --------------------------------------
t1_reset
export STUB_CD_STATE=expired STUB_CD_RC=0
unset STUB_CD_SEQ_FILE
export STUB_PANEL_RC=0 STUB_SVC_STATE=up
rc_K="$(run_block)"
assert_eq "$rc_K" "0" "T1-K: expired cooldown marker proceeds (matches start_if_down)"
assert_eq "$(panel_wake_calls)" "1" "T1-K: expired marker submits exactly once"
assert_eq "$(retire_calls)" "1" "T1-K: expired-marker healthy path retires exactly once"

# =============================================================================
# T2 — the ACTUAL fixture against a schema-faithful stub webui
# =============================================================================
STUB_PY="$WORK/stub_webui.py"
cat > "$STUB_PY" <<'PYEOF'
"""Stub webui job API: the REAL response schema, controlled outcomes.

The scenario file is RE-READ on every request and the job-poll cursor
resets whenever the scenario content changes, so one server instance
serves every control.
"""
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

LOCK = threading.Lock()
STATE = {"signature": None, "polls": 0}


def scenario():
    with open(os.environ["STUB_SCENARIO"]) as fh:
        raw = fh.read()
    with LOCK:
        if STATE["signature"] != raw:
            STATE["signature"] = raw
            STATE["polls"] = 0
    return json.loads(raw)


class H(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/token":
            self._send(200, {"ok": True, "data": {"token": "stub-token"}})
        elif self.path.startswith("/api/jobs/"):
            sc = scenario()
            with LOCK:
                seq = sc["job_seq"]
                job = dict(seq[min(STATE["polls"], len(seq) - 1)])
                STATE["polls"] += 1
            self._send(200, {"ok": True, "data": job})
        else:
            self._send(404, {"ok": False, "error": "unknown endpoint"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        self.rfile.read(length)
        sc = scenario()
        self._send(sc["post_status"], sc["post_body"])

    def log_message(self, *args):
        pass


server = HTTPServer(("127.0.0.1", 0), H)
print(server.server_address[1], flush=True)
server.serve_forever()
PYEOF

CREDS="$WORK/webui.env"
FAKE_PW="synthetic-panel-pw-$$-$RANDOM"
printf 'WEBUI_USER=synthetic-user\nWEBUI_PASSWORD=%s\n' "$FAKE_PW" > "$CREDS"
chmod 600 "$CREDS"

# Initial (throwaway) scenario so the stub can boot; every control rewrites it.
printf '{"post_status": 404, "post_body": {"ok": false, "error": "boot"}, "job_seq": []}\n' > "$WORK/scenario.json"
STUB_SCENARIO="$WORK/scenario.json" python3 "$STUB_PY" > "$WORK/port.txt" 2> "$WORK/stub.err" &
STUB_PID=$!
_i=0
until [ -s "$WORK/port.txt" ]; do
  _i=$((_i + 1)); [ "$_i" -gt 50 ] && break; sleep 0.1
done
if [ ! -s "$WORK/port.txt" ]; then
  fail "T2 harness gap: stub webui never started (harness gap, not evidence)"
  assert_report
fi
PORT="$(head -1 "$WORK/port.txt")"

wake_scenario() { # post_status post_body_json job_seq_json -> writes scenario.json
  printf '{"post_status": %s, "post_body": %s, "job_seq": %s}\n' "$1" "$2" "$3" > "$WORK/scenario.json"
}
run_fixture() { # -> rc; output in $WORK/fixture.out
  env PALWARDEN_WEBUI_ENV_FILE="$CREDS" PALWARDEN_WEBUI_PORT="$PORT" \
      PALWARDEN_PANEL_JOB_POLL_S=2 PALWARDEN_PANEL_JOB_POLL_INTERVAL_S=0.1 \
      python3 "$FIXTURE" wake unit-precondition-test > "$WORK/fixture.out" 2>&1
  printf '%s' "$?"
}
leak_scan() { # <tag>
  local out; out="$(cat "$WORK/fixture.out")"
  assert_not_contains "$out" "$FAKE_PW" "T2-$1: fixture output never contains the credential value"
  assert_not_contains "$out" "Basic " "T2-$1: fixture output never contains the Authorization header"
  assert_not_contains "$out" '"seq"' "T2-$1: fixture output never dumps raw job internals"
  assert_not_contains "$out" '"params"' "T2-$1: fixture output never dumps raw job internals"
}

# --- T2-a: admission REFUSED (HTTP 409) -> informative failure, no job ------
wake_scenario 409 '{"ok": false, "error": "lifecycle status is maintenance, not idle; wake not admitted"}' '[]'
rc_a="$(run_fixture)"
out_a="$(cat "$WORK/fixture.out")"
assert_ne "$rc_a" "0" "T2-a: HTTP 409 wake exits nonzero (precondition failure, not silent success)"
assert_contains "$out_a" "http=409" "T2-a: HTTP status captured in evidence"
assert_contains "$out_a" "not admitted" "T2-a: bounded refusal reason captured (sanitized error field)"
assert_not_contains "$out_a" "job_id=" "T2-a: no job id claimed when the POST was refused"
leak_scan a

# --- T2-b: accepted -> terminal succeeded ready/start_ready -> success ------
python3 - "$WORK/scenario.json" <<'PY'
import json, sys
base = {"id": "04faa6ea51355c8f3fd623c673ae8b7c", "action": "server_wake",
        "params": {"reason": "unit", "wake_fence_version": 2}, "seq": 7}
running = dict(base, state="running", exit_code=None, output=None)
terminal = dict(base, state="succeeded", exit_code=0,
                output="wake: ready start_ready\n")
json.dump({"post_status": 202,
           "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [running, terminal]}, open(sys.argv[1], "w"))
PY
rc_b="$(run_fixture)"
out_b="$(cat "$WORK/fixture.out")"
assert_eq "$rc_b" "0" "T2-b: terminal ready/start_ready wake exits 0"
assert_contains "$out_b" "http=20" "T2-b: 'http=20' substring preserved for the scenario-11a consumer"
assert_contains "$out_b" "job_id=04faa6ea51355c8f3fd623c673ae8b7c" "T2-b: returned job id captured"
assert_contains "$out_b" "job_state=succeeded" "T2-b: terminal job state captured"
assert_contains "$out_b" "wake_status=ready" "T2-b: wake result status captured from the job result"
assert_contains "$out_b" "wake_code=start_ready" "T2-b: wake result code captured"
leak_scan b

# --- T2-c: accepted -> job FAILED with refused_fence -> failure -------------
python3 - "$WORK/scenario.json" <<'PY'
import json, sys
base = {"id": "f2afed19be7904cb66fe08ff2063b742", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 8}
terminal = dict(base, state="failed", exit_code=65,
                output="refused: wake request expired: its elapsed window "
                       "passed while it waited\n")
json.dump({"post_status": 202, "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [terminal]}, open(sys.argv[1], "w"))
PY
rc_c="$(run_fixture)"
out_c="$(cat "$WORK/fixture.out")"
assert_ne "$rc_c" "0" "T2-c: terminal refused_fence exits nonzero (stale fence is a precondition failure)"
assert_contains "$out_c" "wake_status=refused" "T2-c: refusal status captured"
assert_contains "$out_c" "wake_detail=wake request expired" "T2-c: bounded fence refusal text captured"
leak_scan c

# --- T2-d: accepted -> succeeded COOLDOWN (CLI rc 0, no start) -> FAILURE ---
# The knock CLI treats cooldown as rc 0; the scenario precondition still
# failed (the game was never started), so the fixture must NOT exit 0.
python3 - "$WORK/scenario.json" <<'PY'
import json, sys
base = {"id": "232b3eef731610ca550f15a66805c6b2", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 9}
terminal = dict(base, state="succeeded", exit_code=0,
                output="wake: cooldown cooldown (4)\n")
json.dump({"post_status": 202, "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [terminal]}, open(sys.argv[1], "w"))
PY
rc_d="$(run_fixture)"
out_d="$(cat "$WORK/fixture.out")"
assert_ne "$rc_d" "0" "T2-d: terminal cooldown exits nonzero despite job 'succeeded' (no start happened)"
assert_contains "$out_d" "wake_status=cooldown" "T2-d: cooldown outcome captured"
leak_scan d

# --- T2-e: already_running -> success (game is up; busy-retire valid) -------
python3 - "$WORK/scenario.json" <<'PY'
import json, sys
base = {"id": "a1b2c3d4e5f60718293a4b5c6d7e8f90", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 10}
terminal = dict(base, state="succeeded", exit_code=0,
                output="wake: already_running already_running\n")
json.dump({"post_status": 202, "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [terminal]}, open(sys.argv[1], "w"))
PY
rc_e="$(run_fixture)"
assert_eq "$rc_e" "0" "T2-e: already_running exits 0 (running service is a satisfied precondition)"

# --- T2-f: job never terminal -> bounded poll, uncertain failure ------------
python3 - "$WORK/scenario.json" <<'PY'
import json, sys
base = {"id": "0f1e2d3c4b5a69788796a5b4c3d2e1f0", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 11}
running = dict(base, state="running", exit_code=None, output=None)
json.dump({"post_status": 202, "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [running]}, open(sys.argv[1], "w"))
PY
rc_f="$(run_fixture)"
out_f="$(cat "$WORK/fixture.out")"
assert_ne "$rc_f" "0" "T2-f: a never-terminal job exits nonzero after the bounded poll (uncertain != success)"
assert_contains "$out_f" "job_id=0f1e2d3c4b5a69788796a5b4c3d2e1f0" "T2-f: job id still captured when the poll times out"
leak_scan f

# --- T2-g: raw JSON result line (defensive fallback parser) ------------------
python3 - "$WORK/scenario.json" <<'PY'
import json, sys
base = {"id": "9f8e7d6c5b4a39281706f5e4d3c2b1a0", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 12}
terminal = dict(base, state="succeeded", exit_code=0,
                output='{"version": 1, "status": "ready", "code": "start_ready"}\n')
json.dump({"post_status": 202, "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [terminal]}, open(sys.argv[1], "w"))
PY
rc_g="$(run_fixture)"
out_g="$(cat "$WORK/fixture.out")"
assert_eq "$rc_g" "0" "T2-g: JSON result line still parses (fallback path)"
assert_contains "$out_g" "wake_status=ready" "T2-g: fallback status captured"
leak_scan g

# --- T2-h: SOLP-02 — credential straddling the 200-char cutoff in a refusal -
# The refusal text embeds the live synthetic password so it crosses the
# sanitize() cutoff. The leak_scan full-value check alone cannot see the
# surviving prefix, so the boolean fragment checks below are the regression;
# they never print the synthetic value.
python3 - "$WORK/scenario.json" "$FAKE_PW" <<'PY'
import json, sys
err = "f" * 191 + sys.argv[2] + " tail"
json.dump({"post_status": 409,
           "post_body": {"ok": False, "error": err},
           "job_seq": []}, open(sys.argv[1], "w"))
PY
rc_h="$(run_fixture)"
out_h="$(cat "$WORK/fixture.out")"
assert_ne "$rc_h" "0" "T2-h: boundary-straddling refusal still exits nonzero (semantics preserved)"
assert_contains "$out_h" "http=409" "T2-h: HTTP status captured for the boundary case"
t4h_leak="$(python3 -B -c 'import sys
pw = sys.argv[1]
out = open(sys.argv[2]).read()
frags = [pw[:n] for n in (4, 8, 16, 32, 64) if n < len(pw)] + [pw]
print("leaked=%s" % ("yes" if any(f in out for f in frags) else "no"))' \
  "$FAKE_PW" "$WORK/fixture.out")"
assert_eq "$t4h_leak" "leaked=no" \
  "T2-h: fixture output carries no credential prefix/fragment across the cutoff"
t4h_val="$(printf '%s\n' "$out_h" | sed -n 's/^post_error=//p')"
assert_eq "$(printf '%s' "$t4h_val" | wc -c)" "200" "T2-h: post_error value stays bounded at 200 chars"
assert_eq "$(printf '%s\n' "$out_h" | grep -c '^post_error=')" "1" "T2-h: post_error stays a single line"
leak_scan h

# =============================================================================
# T3 — SOLP-01: the ACTUAL precond_evidence cooldown diagnostic, extracted
# verbatim from the shipped caller and executed with controlled
# cooldown_status outcomes. The real producer (lib/palwarden_lifecycle.py
# cooldown_status) reports age in MILLISECONDS; the evidence line is labelled
# age_s/remaining_s, so the diagnostic must convert. Stubs are injected into
# sys.modules BEFORE the snippet runs, so the snippet's own imports resolve
# to them and the snippet itself is never modified.
# =============================================================================
EVFN="$WORK/t3-precond-fn.sh"
sed -n '/^precond_evidence() {/,/^}/p' "$CALLER" > "$EVFN"
SNIP="$WORK/t3-cooldown-snip.py"
sed -n "/python3 -c '/,/' 2>&1/p" "$EVFN" | sed '1d;$d' > "$SNIP"
# Non-vacuity: the extraction must be the cooldown diagnostic snippet itself.
if [ ! -s "$SNIP" ] \
   || ! grep -q 'cooldown: configured_s' "$SNIP" \
   || ! grep -q 'lc.cooldown_status' "$SNIP" \
   || [ "$(wc -l < "$SNIP")" -gt 40 ]; then
  fail "T3 harness gap: could not extract the precond_evidence cooldown snippet (harness gap, not evidence)"
  assert_report
  exit 1
fi

RUNNER="$WORK/t3-runner.py"
cat > "$RUNNER" <<'PYEOF'
"""Execute the extracted precond_evidence cooldown snippet verbatim.

Stub palwarden_lifecycle / palwarden_ops are pre-injected into sys.modules
so the snippet's own imports resolve to controlled outcomes via
T3_STATE / T3_AGE_MS / T3_CD_S. The snippet is compiled and exec'd as-is.
"""
import os
import sys
import types

lc = types.ModuleType("palwarden_lifecycle")
lc.read_state = lambda: "stub-state"
lc._lock_path = lambda: "/stub/lock"
lc._holder_summary = lambda path: "stub-holder"
lc.cooldown_path = lambda: "/stub/cooldown"


def cooldown_status(path=None, cooldown_s=600, now_ms=None):
    age = os.environ["T3_AGE_MS"]
    return (os.environ["T3_STATE"], None if age == "None" else int(age))


lc.cooldown_status = cooldown_status
ops = types.ModuleType("palwarden_ops")
ops.resolve = lambda path=None, env=None: {"KNOCK_COOLDOWN": os.environ["T3_CD_S"]}
sys.modules["palwarden_lifecycle"] = lc
sys.modules["palwarden_ops"] = ops
src = open(sys.argv[1]).read()
exec(compile(src, sys.argv[1], "exec"), {"__name__": "__main__"})
PYEOF

t3_run() { # state age_ms -> sets T3_OUT / T3_RC (configured cooldown 600s)
  T3_STATE="$1" T3_AGE_MS="$2" T3_CD_S=600 \
    python3 -B "$RUNNER" "$SNIP" > "$WORK/t3.out" 2>&1
  T3_RC=$?
  T3_OUT="$(cat "$WORK/t3.out")"
}

# --- T3-a: the REAL producer's unit contract (ms, not s) --------------------
producer_age="$(python3 -B - "$REPO/lib" "$WORK/t3-marker" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import palwarden_lifecycle as lc
now = 1_700_000_000_000
lc.write_cooldown(sys.argv[2], at_ms=now - 5000)
state, age = lc.cooldown_status(sys.argv[2], 600, now_ms=now)
print(state, age)
PY
)"
assert_eq "$producer_age" "active 5000" \
  "T3-a: real cooldown_status returns age in MILLISECONDS (5000ms-old marker -> 5000)"

# --- T3-b: active well inside the cooldown ----------------------------------
t3_run active 5000
assert_eq "$T3_RC" "0" "T3-b: diagnostic exits 0 on an active cooldown"
assert_contains "$T3_OUT" "cooldown: configured_s=600 state=active" "T3-b: configured seconds and state captured"
assert_contains "$T3_OUT" "age_s=5.0" "T3-b: 5000ms age reported as 5.0 SECONDS, not raw ms"
assert_contains "$T3_OUT" "remaining_s=595.0" "T3-b: remaining computed in seconds (600-5.0)"

# --- T3-c: active just before expiry (fractional seconds) -------------------
t3_run active 599500
assert_contains "$T3_OUT" "age_s=599.5" "T3-c: 599500ms age reported as 599.5 seconds"
assert_contains "$T3_OUT" "remaining_s=0.5" "T3-c: sub-second remaining preserved (not floored to 0 by ms/s mixup)"

# --- T3-d: small fractional age ---------------------------------------------
t3_run active 1500
assert_contains "$T3_OUT" "age_s=1.5" "T3-d: 1500ms age reported as 1.5 seconds"
assert_contains "$T3_OUT" "remaining_s=598.5" "T3-d: remaining in matching seconds"

# --- T3-e: expired (outside the cooldown) -----------------------------------
t3_run expired 700000
assert_contains "$T3_OUT" "state=expired" "T3-e: expired state passed through"
assert_contains "$T3_OUT" "age_s=700.0" "T3-e: 700000ms age reported as 700.0 seconds"
assert_contains "$T3_OUT" "remaining_s=0" "T3-e: non-active cooldown reports zero remaining"

# --- T3-f: missing marker (age None) ----------------------------------------
t3_run missing None
assert_eq "$T3_RC" "0" "T3-f: diagnostic exits 0 when the marker is missing"
assert_contains "$T3_OUT" "state=missing age_s=None" "T3-f: missing marker yields age_s=None without crashing"
assert_contains "$T3_OUT" "remaining_s=0" "T3-f: missing marker reports zero remaining"

# --- T3-g: invalid marker (age None) ----------------------------------------
t3_run invalid None
assert_contains "$T3_OUT" "state=invalid age_s=None" "T3-g: invalid marker yields age_s=None without crashing"
assert_contains "$T3_OUT" "remaining_s=0" "T3-g: invalid marker reports zero remaining"

# =============================================================================
# T4 — SOLP-02: the ACTUAL sanitize() lifted from the fixture by AST. The
# fixture module is parsed, never imported or executed, so the credential
# file is never opened; the FunctionDef source is exec'd verbatim with
# SYNTHETIC CREDS injected. Leak checks are boolean — the synthetic value is
# never printed in any assertion message.
# =============================================================================
T4RUN="$WORK/t4-sanitize-runner.py"
cat > "$T4RUN" <<'PYEOF'
"""Execute the ACTUAL sanitize() extracted from the fixture by AST.

The fixture is parsed, never imported: the sanitize FunctionDef is lifted
verbatim via ast.get_source_segment and exec'd with synthetic CREDS, so the
real host credential path is never opened. Control JSON on argv[2]:
  {"mode": "case", "cred": str, "user"?: str, "text": str}
      -> prints sanitize(text) exactly as the fixture's function produces it
  {"mode": "leak", "cred": str, "user"?: str, "text": str, "lens": [int]}
      -> prints leaked=yes iff the full value or any listed prefix of it
         survives in sanitize(text); never prints the value
  {"mode": "nonstring"} -> prints empty=<bool> lines=<int> for sanitize(None)
"""
import ast
import json
import sys

fixture_src = open(sys.argv[1]).read()
node = next(
    n for n in ast.parse(fixture_src).body
    if isinstance(n, ast.FunctionDef) and n.name == "sanitize")
segment = ast.get_source_segment(fixture_src, node)
if not segment or "CREDS" not in segment:
    print("harness-gap")
    sys.exit(2)

ctl = json.loads(sys.argv[2])
if ctl["mode"] == "nonstring":
    ns = {"CREDS": {}}
    exec(compile(segment, "sanitize-ast", "exec"), ns)
    out = ns["sanitize"](None)
    print("empty=%s lines=%d" % (out == "", len(out.splitlines())))
    sys.exit(0)

ns = {"CREDS": {"WEBUI_USER": ctl.get("user", "synthetic-user"),
                "WEBUI_PASSWORD": ctl["cred"]}}
exec(compile(segment, "sanitize-ast", "exec"), ns)
out = ns["sanitize"](ctl["text"])
if ctl["mode"] == "case":
    sys.stdout.write(out)
else:
    leaked = ctl["cred"] in out
    for ln in ctl["lens"]:
        if ln < len(ctl["cred"]) and ctl["cred"][:ln] in out:
            leaked = True
    print("leaked=%s" % ("yes" if leaked else "no"))
PYEOF

# Non-vacuity: the runner must genuinely lift the fixture's own function.
grep -q 'ast.get_source_segment(fixture_src, node)' "$T4RUN" \
  || fail "T4 harness gap: runner does not extract the fixture's sanitize by AST"
grep -q 'n.name == "sanitize"' "$T4RUN" \
  || fail "T4 harness gap: runner does not target the sanitize definition"

t4_ctl() { # mode cred text [user] -> control JSON on stdout
  python3 -B -c 'import json,sys
ctl = {"mode": sys.argv[1], "cred": sys.argv[2], "text": sys.argv[3]}
if len(sys.argv) > 4:
    ctl["user"] = sys.argv[4]
if sys.argv[1] == "leak":
    ctl["lens"] = [4, 8, 16, 32, 64]
print(json.dumps(ctl))' "$@"
}
t4_case() { # cred text [user] -> stdout = actual sanitize(text)
  python3 -B "$T4RUN" "$FIXTURE" "$(t4_ctl case "$1" "$2" ${3+"$3"})"
}
t4_leak() { # cred text [user] -> stdout = leaked=yes|no
  python3 -B "$T4RUN" "$FIXTURE" "$(t4_ctl leak "$1" "$2" ${3+"$3"})"
}

# --- T4-a: credential straddling the 200-char cutoff ------------------------
# 191 filler chars, then the credential crosses offset 200, then a tail — the
# FULL value is present in the input, so a truncate-first sanitizer cuts it
# into an unmatched prefix that the full-string replace never sees.
T4_K="t4unit-$$-$RANDOM"
t4a_text="$(python3 -B -c 'import sys; print("f" * 191 + sys.argv[1] + " tail", end="")' "$T4_K")"
assert_eq "$(t4_leak "$T4_K" "$t4a_text")" "leaked=no" \
  "T4-a: no credential prefix/fragment survives the 200-char cutoff (SOLP-02)"
t4a_out="$(t4_case "$T4_K" "$t4a_text")"
assert_eq "${#t4a_out}" "200" "T4-a: straddling output stays bounded at 200 chars"
assert_eq "$(printf '%s' "$t4a_out" | wc -l)" "0" "T4-a: straddling output stays single-line"
assert_eq "$(printf '%s' "$t4a_out" | grep -cF -- "$T4_K")" "0" \
  "T4-a: independent grep confirms zero credential fragments in output"

# --- T4-b: fully-contained credential still redacted (control) --------------
t4b_text="wake refused because $T4_K leaked into params"
t4b_out="$(t4_case "$T4_K" "$t4b_text")"
assert_contains "$t4b_out" "[redacted]" "T4-b: contained credential replaced by the redaction marker"
assert_eq "$(t4_leak "$T4_K" "$t4b_text")" "leaked=no" \
  "T4-b: no prefix/fragment of a contained credential survives"

# --- T4-c: lossy whitespace collapse preserved (control) --------------------
t4c_out="$(t4_case "$T4_K" "line one"$'  \n'"line   two $T4_K tail")"
assert_eq "$(printf '%s' "$t4c_out" | wc -l)" "0" "T4-c: newline runs collapse to a single line"
assert_not_contains "$t4c_out" "  " "T4-c: multi-space runs collapse to single spaces"
assert_contains "$t4c_out" "line one line two" "T4-c: collapsed text content preserved"

# --- T4-d: non-string input stays empty (control) ---------------------------
t4d_out="$(python3 -B "$T4RUN" "$FIXTURE" '{"mode":"nonstring"}')"
assert_eq "$t4d_out" "empty=True lines=0" "T4-d: non-string sanitize() returns empty string"

# --- T4-e: overlapping credential values ------------------------------------
# The user value is a prefix of the password value: redaction must remove the
# LONGER value too, never leave its tail behind.
T4_USER="synthetic-overlap-$$-$RANDOM"
T4_LONG="${T4_USER}tail-$RANDOM"
t4e_text="refused: $T4_LONG rejected"
assert_eq "$(t4_case "$T4_LONG" "$t4e_text" "$T4_USER")" "refused: [redacted] rejected" \
  "T4-e: overlapping credentials redact the longer value with no leftover tail"
assert_eq "$(t4_leak "$T4_LONG" "$t4e_text" "$T4_USER")" "leaked=no" \
  "T4-e: no fragment of the longer overlapping credential survives"

# =============================================================================
# T5 — SOLP-03: token- and poll-stage TRANSPORT failures, through the ACTUAL
# fixture and its ACTUAL seams. The T5 stub is a raw loopback socket server
# implementing the real token/job schema, with controls that ABORT
# connections without responding — the exact URLError class the defect is
# about. Properties pinned: bounded stage-identifiable transport evidence and
# rc 4 (the fixture's documented transport convention) instead of an uncaught
# traceback/rc 1; a token-stage failure sends ZERO wake POSTs; a poll-stage
# failure after an admitted wake NEVER re-dispatches (exactly one POST) and
# claims no wake outcome; no traceback/credential/raw-body leakage; and the
# scenario-13 guard still aborts with ZERO root retires on rc 4 even when the
# service is up.
# =============================================================================
T5PY="$WORK/t5_stub_webui.py"
cat > "$T5PY" <<'PYEOF'
"""T5 stub webui: REAL token/job schema with controlled transport failures.

A raw loopback socket server (no HTTP framework) so a control can abort a
connection WITHOUT RESPONDING — the transport failure class SOLP-03 is
about. Every request line is appended to the file named by STUB_LOG before
the response decision, so tests can count what the fixture actually sent.

Scenario JSON (STUB_SCENARIO):
  {"token_fail": bool, "poll_fail_after": int|null,
   "post_body": {...}, "job_seq": [...]}
  - GET /api/token      -> token_fail: close without responding; else 200
  - POST /api/jobs      -> always 202 + post_body
  - GET /api/jobs/<id>  -> once poll_fail_after successful poll responses
                           were served: close without responding; else the
                           next job_seq entry (last entry repeats)
"""
import json
import os
import socket
import threading

LOCK = threading.Lock()
STATE = {"signature": None, "polls": 0}


def scenario():
    with open(os.environ["STUB_SCENARIO"]) as fh:
        raw = fh.read()
    with LOCK:
        if STATE["signature"] != raw:
            STATE["signature"] = raw
            STATE["polls"] = 0
    return json.loads(raw)


def read_request(conn):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            return None
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    method, path = lines[0].split(" ")[0], lines[0].split(" ")[1]
    length = 0
    for line in lines[1:]:
        if line.lower().startswith("content-length:"):
            length = int(line.split(":", 1)[1])
    body = rest
    while len(body) < length:
        chunk = conn.recv(4096)
        if not chunk:
            break
        body += chunk
    return method, path


def send(conn, code, obj):
    payload = json.dumps(obj).encode()
    conn.sendall((("HTTP/1.1 %d OK\r\nContent-Type: application/json\r\n"
                   "Content-Length: %d\r\nConnection: close\r\n\r\n")
                  % (code, len(payload))).encode() + payload)


def handle(conn):
    try:
        reqline = read_request(conn)
        if reqline is None:
            return
        method, path = reqline
        with open(os.environ["STUB_LOG"], "a") as fh:
            fh.write("%s %s\n" % (method, path))
        sc = scenario()
        if method == "GET" and path == "/api/token":
            if sc.get("token_fail"):
                return  # abort without responding: transport failure
            send(conn, 200, {"ok": True, "data": {"token": "stub-token"}})
        elif method == "POST" and path == "/api/jobs":
            send(conn, 202, sc["post_body"])
        elif method == "GET" and path.startswith("/api/jobs/"):
            cutoff = sc.get("poll_fail_after")
            with LOCK:
                n = STATE["polls"]
                STATE["polls"] += 1
            if cutoff is not None and n >= int(cutoff):
                return  # abort mid-polling: transport failure
            seq = sc["job_seq"]
            job = dict(seq[min(n, len(seq) - 1)])
            send(conn, 200, {"ok": True, "data": job})
        else:
            send(conn, 404, {"ok": False, "error": "unknown endpoint"})
    finally:
        try:
            conn.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        conn.close()


server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(16)
print(server.getsockname()[1], flush=True)
while True:
    client, _addr = server.accept()
    threading.Thread(target=handle, args=(client,), daemon=True).start()
PYEOF

T5LOG="$WORK/t5-requests.log"
: > "$T5LOG"
printf '{"token_fail": false, "poll_fail_after": null, "post_body": {"ok": false, "error": "boot"}, "job_seq": []}\n' > "$WORK/t5-scenario.json"
STUB_SCENARIO="$WORK/t5-scenario.json" STUB_LOG="$T5LOG" \
  python3 "$T5PY" > "$WORK/t5-port.txt" 2> "$WORK/t5-stub.err" &
T5_PID=$!
_i=0
until [ -s "$WORK/t5-port.txt" ]; do
  _i=$((_i + 1)); [ "$_i" -gt 50 ] && break; sleep 0.1
done
if [ ! -s "$WORK/t5-port.txt" ]; then
  fail "T5 harness gap: transport-failure stub webui never started (harness gap, not evidence)"
  assert_report
fi
T5_PORT="$(head -1 "$WORK/t5-port.txt")"

t5_scenario() { printf '%s\n' "$1" > "$WORK/t5-scenario.json"; }
t5_run_fixture() { # -> rc; output in $WORK/t5-fixture.out
  env PALWARDEN_WEBUI_ENV_FILE="$CREDS" PALWARDEN_WEBUI_PORT="$T5_PORT" \
      PALWARDEN_PANEL_JOB_POLL_S=2 PALWARDEN_PANEL_JOB_POLL_INTERVAL_S=0.1 \
      python3 "$FIXTURE" wake unit-transport-test > "$WORK/t5-fixture.out" 2>&1
  printf '%s' "$?"
}
t5_frag_scan() { # <tag> — boolean, never prints the synthetic value
  local fragscan
  fragscan="$(python3 -B -c 'import sys
pw = sys.argv[1]
out = open(sys.argv[2]).read()
frags = [pw[:n] for n in (4, 8, 16, 32, 64) if n < len(pw)] + [pw]
print("leaked=%s" % ("yes" if any(f in out for f in frags) else "no"))' \
    "$FAKE_PW" "$WORK/t5-fixture.out")"
  assert_eq "$fragscan" "leaked=no" \
    "T5-$1: fixture output carries no credential prefix/fragment"
}

# --- T5-token: token GET aborts the connection -> bounded rc 4, zero POSTs --
t5_scenario '{"token_fail": true, "poll_fail_after": null, "post_body": {"ok": true, "id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}, "job_seq": []}'
: > "$T5LOG"
rc_t5tok="$(t5_run_fixture)"
out_t5tok="$(cat "$WORK/t5-fixture.out")"
assert_eq "$rc_t5tok" "4" "T5-token-a: token-stage connection failure exits 4 (documented transport convention, not rc 1)"
assert_contains "$out_t5tok" "token_error=transport:" "T5-token-b: bounded stage-identifiable transport diagnostic printed"
assert_not_contains "$out_t5tok" "Traceback" "T5-token-c: no Python traceback in the evidence"
assert_eq "$(grep -c '^token_error=' "$WORK/t5-fixture.out")" "1" "T5-token-d: transport diagnostic stays a single line"
assert_eq "$(grep -c 'POST /api/jobs' "$T5LOG")" "0" "T5-token-e: token-stage failure sent ZERO wake POSTs"
assert_eq "$(grep -c '^GET /api/jobs/' "$T5LOG")" "0" "T5-token-f: the failed token GET went no further — zero job-endpoint requests"
leak_scan tok
t5_frag_scan tok

# --- T5-poll: admitted wake, then the poll GET aborts -> rc 4, ONE POST -----
python3 - "$WORK/t5-scenario.json" <<'PY'
import json, sys
base = {"id": "5b7c9d1e3f5a7b9c1d3e5f7a9b1c3d5e", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 21}
running = dict(base, state="running", exit_code=None, output=None)
json.dump({"token_fail": False, "poll_fail_after": 1,
           "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [running]}, open(sys.argv[1], "w"))
PY
: > "$T5LOG"
rc_t5poll="$(t5_run_fixture)"
out_t5poll="$(cat "$WORK/t5-fixture.out")"
assert_eq "$rc_t5poll" "4" "T5-poll-a: poll-stage connection failure exits 4 (documented transport convention, not rc 1)"
assert_contains "$out_t5poll" "poll_error=transport:" "T5-poll-b: bounded stage-identifiable poll transport diagnostic printed"
assert_contains "$out_t5poll" "job_id=5b7c9d1e3f5a7b9c1d3e5f7a9b1c3d5e" "T5-poll-c: the admitted job id stays in the evidence"
assert_not_contains "$out_t5poll" "Traceback" "T5-poll-d: no Python traceback in the evidence"
assert_not_contains "$out_t5poll" "wake_status=" "T5-poll-e: no wake outcome claimed when the poll transport failed (dispatch outcome unknown)"
assert_eq "$(grep -c '^POST /api/jobs$' "$T5LOG")" "1" "T5-poll-f: EXACTLY ONE wake POST — a poll transport failure never re-dispatches"
assert_eq "$(grep -c '^GET /api/token$' "$T5LOG")" "1" "T5-poll-g: no token re-acquisition after the poll failure"
assert_eq "$(grep -c '^GET /api/jobs/' "$T5LOG")" "2" "T5-poll-h: fixture stopped at the first transport failure (one served poll + one aborted poll; no transport retry loop)"
leak_scan poll
t5_frag_scan poll

# --- T5-poll0: poll GET aborts on the FIRST poll -> same bounded rc 4 --------
python3 - "$WORK/t5-scenario.json" <<'PY'
import json, sys
base = {"id": "7d9e1f3a5b7c9d1e3f5a7b9c1d3e5f71", "action": "server_wake",
        "params": {"reason": "unit"}, "seq": 22}
running = dict(base, state="running", exit_code=None, output=None)
json.dump({"token_fail": False, "poll_fail_after": 0,
           "post_body": {"ok": True, "id": base["id"]},
           "job_seq": [running]}, open(sys.argv[1], "w"))
PY
: > "$T5LOG"
rc_t5poll0="$(t5_run_fixture)"
out_t5poll0="$(cat "$WORK/t5-fixture.out")"
assert_eq "$rc_t5poll0" "4" "T5-poll0-a: poll transport failure on the FIRST poll also exits 4"
assert_contains "$out_t5poll0" "poll_error=transport:" "T5-poll0-b: stage-identifiable transport diagnostic on first-poll failure"
assert_eq "$(grep -c '^POST /api/jobs$' "$T5LOG")" "1" "T5-poll0-c: still exactly one POST when the first poll aborts"
assert_not_contains "$out_t5poll0" "Traceback" "T5-poll0-d: no traceback on first-poll failure"
leak_scan poll0
t5_frag_scan poll0

# --- T5-guard: the ACTUAL scenario-13 block on a transport-style rc 4 --------
# Even with the service UP, a nonzero precondition wake (rc 4 transport
# evidence) must abort BEFORE any root retire — the guard treats any nonzero
# as failure, so the corrected exit code keeps the abort semantics.
t1_reset
export STUB_PANEL_RC=4 STUB_SVC_STATE=up
rc_t5g="$(run_block)"
assert_ne "$rc_t5g" "0" "T5-guard-a: transport-style rc 4 precondition wake aborts the ACTUAL scenario-13 block"
assert_eq "$(retire_calls)" "0" "T5-guard-b: ZERO root-retire invocations after a transport-failure wake, even with the service up"
assert_file_contains "$WORK/13-precheck.out" "STUB-PANEL-MARKER" "T5-guard-c: transport-failure evidence captured to a file"
assert_file_contains "$WORK/block.log" "FAIL" "T5-guard-d: the transport-failure precondition is recorded as FAIL"

assert_report
