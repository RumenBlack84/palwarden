#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S1c1: truthful bounded machine outcomes (spec §5, plan C1/S1.4).
# Three tiers, all fixture-only:
#   1. pure schema tests for the shared version-1 result contract in
#      lib/palwarden_wake.py (build/validate/serialize, strict rejection);
#   2. the REAL palwarden_lifecycle.start_if_down with injected
#      service/cooldown/clock/readiness/start effects, asserting the new
#      explicit outcome codes while human status/message stay unchanged;
#   3. the REAL `palworld-knock wake --json` CLI against stubbed
#      supervisor/REST/notify boundaries: exactly one bounded JSON object on
#      stdout for every path, exit-code compatibility, sentinel absence on
#      failure paths (including injected incidental diagnostics), and
#      unchanged human-mode behavior.
# No real services, no host clock changes, no network, no sleeps-as-proof.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="$DIR/../.."
KNOCK="$ROOT/sbin/palworld-knock"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/svc/palworld-server" "$WORK/state" "$WORK/inject"

# ==============================================================================
# 1. Pure result-schema contract (lib/palwarden_wake.py).
# ==============================================================================
cat > "$WORK/schema_driver.py" <<'PY'
import json
import sys

import palwarden_wake as wake

def check(name, cond, detail=""):
    print("%s=%s" % (name, "ok" if cond else "WRONG:" + str(cond) + str(detail)))

def builds(name, status, code, retry=None, expect_ok=True):
    try:
        r = wake.build_result(status, code, retry_after_seconds=retry)
        ok = expect_ok and wake.validate_result(r) is None
        check(name, ok, "" if ok else "built/validated unexpectedly" if expect_ok else "should have raised")
    except wake.WakeResultError as e:
        check(name, not expect_ok, "raised %s" % e.code if expect_ok else "")
    except Exception as e:
        check(name, False, "raw exception %r" % e)

# vocabulary matches spec §5 exactly
check("vocab", wake.RESULT_STATUSES == frozenset({
    "accepted", "processing", "starting", "already_running", "ready",
    "started_unverified", "cooldown", "refused", "failed", "unknown"}),
    sorted(wake.RESULT_STATUSES))
check("version", wake.RESULT_VERSION == 1)
check("max_bytes", wake.RESULT_MAX_BYTES == 4096)

builds("b.ready", "ready", "start_ready")
builds("b.unverified", "started_unverified", "start_readiness_unverified")
builds("b.running", "already_running", "already_running")
builds("b.starting", "starting", "starting")
builds("b.cooldown", "cooldown", "cooldown", retry=570)
builds("b.retry0", "cooldown", "cooldown", retry=0)
builds("b.retrymax", "cooldown", "cooldown", retry=86400)
builds("b.refused", "refused", "refused_fence")
builds("b.busy", "refused", "refused_busy")
builds("b.failed", "failed", "failed_start")
builds("b.unknown", "unknown", "unknown_outcome")
builds("b.accepted", "accepted", "receipt_accepted")
builds("b.processing", "processing", "receipt_processing")
# inconsistent combinations
builds("x.cooldown_noretry", "cooldown", "cooldown", expect_ok=False)
builds("x.retry_on_ready", "ready", "start_ready", retry=5, expect_ok=False)
builds("x.retry_bool", "cooldown", "cooldown", retry=True, expect_ok=False)
builds("x.retry_neg", "cooldown", "cooldown", retry=-1, expect_ok=False)
builds("x.retry_over", "cooldown", "cooldown", retry=86401, expect_ok=False)
builds("x.retry_float", "cooldown", "cooldown", retry=1.5, expect_ok=False)
builds("x.bad_status", "definitely_not_a_status", "start_ready", expect_ok=False)
builds("x.bad_code", "ready", "made_up_code", expect_ok=False)
builds("x.combo", "ready", "cooldown", expect_ok=False)
builds("x.combo2", "refused", "start_ready", expect_ok=False)

def vcheck(name, obj, expect_ok):
    got = wake.validate_result(obj)
    check(name, (got is None) == expect_ok, "validate returned %r" % (got,))

GOOD = {"version": 1, "status": "ready", "code": "start_ready"}
vcheck("v.good", dict(GOOD), True)
vcheck("v.cooldown", {"version": 1, "status": "cooldown", "code": "cooldown",
                      "retry_after_seconds": 570}, True)
vcheck("v.missing_version", {k: v for k, v in GOOD.items() if k != "version"}, False)
vcheck("v.missing_code", {k: v for k, v in GOOD.items() if k != "code"}, False)
vcheck("v.extra_message", dict(GOOD, message="woke it"), False)
vcheck("v.extra_output", dict(GOOD, output="raw"), False)
vcheck("v.version_true", dict(GOOD, version=True), False)
vcheck("v.version_str", dict(GOOD, version="1"), False)
vcheck("v.version_2", dict(GOOD, version=2), False)
vcheck("v.retry_true", {"version": 1, "status": "cooldown", "code": "cooldown",
                        "retry_after_seconds": True}, False)
vcheck("v.retry_missing", {"version": 1, "status": "cooldown", "code": "cooldown"}, False)
vcheck("v.retry_present_ready", dict(GOOD, retry_after_seconds=0), False)
vcheck("v.nondict", "ready", False)
vcheck("v.none", None, False)
vcheck("v.status_bool", dict(GOOD, status=True), False)
vcheck("v.code_int", dict(GOOD, code=7), False)
# a truncated JSON object parses only as a partial dict -> rejected
vcheck("v.truncated", {"version": 1, "status": "ready"}, False)

# serialization: single line, bounded, round-trips
line = wake.result_json({"version": 1, "status": "cooldown", "code": "cooldown",
                         "retry_after_seconds": 86400})
check("j.oneline", "\n" not in line and len(line.encode()) <= wake.RESULT_MAX_BYTES)
check("j.roundtrip", json.loads(line) == {"version": 1, "status": "cooldown",
                                          "code": "cooldown",
                                          "retry_after_seconds": 86400})
try:
    wake.result_json({"version": 1, "status": "ready", "code": "nope"})
    check("j.rejects_invalid", False)
except wake.WakeResultError:
    check("j.rejects_invalid", True)
# every allowlisted combination serializes within the bound
all_ok = True
for status, codes in wake.WAKE_RESULT_STATUS_CODES.items():
    for code in codes:
        retry = 86400 if status == "cooldown" else None
        s = wake.result_json(wake.build_result(status, code, retry_after_seconds=retry))
        if len(s.encode()) > wake.RESULT_MAX_BYTES or "\n" in s:
            all_ok = False
check("j.all_bounded", all_ok)
# refusal codes are themselves a finite allowlist of stable tokens
check("r.codes_finite", isinstance(wake.RESULT_REFUSAL_CODES, frozenset)
      and all(isinstance(c, str) for c in wake.RESULT_REFUSAL_CODES))
bad = wake.validate_result({"version": 1, "status": "ready", "code": "start_ready",
                            "extra": 1})
check("r.stable_code", bad in wake.RESULT_REFUSAL_CODES, bad)
PY
out="$(PYTHONPATH="$ROOT/lib" PYTHONPYCACHEPREFIX="$WORK/pycache" python3 "$WORK/schema_driver.py" 2>&1)"
get() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }
if ! printf '%s\n' "$out" | grep -q '^vocab='; then
  fail "schema driver crashed: $out"
else
  for c in vocab version max_bytes b.ready b.unverified b.running b.starting \
           b.cooldown b.retry0 b.retrymax b.refused b.busy b.failed b.unknown \
           b.accepted b.processing x.cooldown_noretry x.retry_on_ready \
           x.retry_bool x.retry_neg x.retry_over x.retry_float x.bad_status \
           x.bad_code x.combo x.combo2 v.good v.cooldown v.missing_version \
           v.missing_code v.extra_message v.extra_output v.version_true \
           v.version_str v.version_2 v.retry_true v.retry_missing \
           v.retry_present_ready v.nondict v.none v.status_bool v.code_int \
           v.truncated j.oneline j.roundtrip j.rejects_invalid j.all_bounded \
           r.codes_finite r.stable_code; do
    assert_eq "$(get $c)" "ok" "schema check $c ($out)"
  done
fi

# ==============================================================================
# 2. Real start_if_down outcome codes (injected final effects only).
# ==============================================================================
cat > "$WORK/lifecycle_driver.py" <<'PY'
import os
import sys

import palwarden_lifecycle as lc

CFG = {"KNOCK_COOLDOWN": 600}
TRACE = {}

def check(name, cond, detail=""):
    print("%s=%s" % (name, "ok" if cond else "WRONG:" + str(cond) + str(detail)))

def setup(state="stopped", cd=("missing", None)):
    TRACE.clear()
    TRACE.update(starts=[], cooldown_writes=[])
    lc.read_state = lambda: {"status": "idle", "generation": "a" * 32,
                             "operation": None, "updated": None}
    lc.service_state = lambda service=None: (
        "running" if TRACE["starts"] else state)
    lc.cooldown_status = lambda *a, **k: cd
    lc.write_cooldown = lambda path=None, at_ms=None: (
        TRACE["cooldown_writes"].append(1) or 0)
    lc._start_service = lambda fd, service=None: TRACE["starts"].append("start")
    lc._readiness = lambda *a, **k: "healthy"
    lc._notify = lambda *a, **k: None
    lc.ensure_state()

def run(**kw):
    fd = lc.acquire(timeout=0)
    try:
        return lc.start_if_down(fd, config=CFG, **kw)
    finally:
        lc.release(fd)

# 1. own start + healthy readiness
setup()
r = run()
check("ready.status", r["status"] == "started", r)
check("ready.code", r.get("code") == "start_ready", r)
check("ready.human", "started" in r["message"] and "healthy" in r["message"], r)

# 2. own start, REST unconfigured -> unverified (never healthy)
setup()
lc._readiness = lambda *a, **k: "unverified"
r = run()
check("unverified.status", r["status"] == "started", r)
check("unverified.code", r.get("code") == "start_readiness_unverified", r)

# 3. already running: no start, explicit code, never ready
setup(state="running")
r = run()
check("running.status", r["status"] == "already-running", r)
check("running.code", r.get("code") == "already_running", r)
check("running.obs", r.get("service_observation") == "running", r)
check("running.no_start", TRACE["starts"] == [])

# 4. starting: distinguished from running, never ready, no action
setup(state="starting")
r = run()
check("starting.status", r["status"] == "already-running", r)
check("starting.code", r.get("code") == "starting", r)
check("starting.obs", r.get("service_observation") == "starting", r)
check("starting.no_start", TRACE["starts"] == [])

# 5. cooldown: numeric retry-after from real age/config (600s - 30s = 570)
setup(cd=("active", 30_000))
r = run()
check("cooldown.status", r["status"] == "cooldown", r)
check("cooldown.code", r.get("code") == "cooldown", r)
check("cooldown.retry", r.get("retry_after_seconds") == 570, r)
check("cooldown.no_start", TRACE["starts"] == [])

# 5b. sub-second remainder rounds UP (never invites an early retry)
setup(cd=("active", 599_500))
r = run()
check("cooldown.roundup", r.get("retry_after_seconds") == 1, r)

# 6. semantic refusals carry explicit codes
for state, code in (("crash-backoff", "refused_crash_backoff"),
                    ("stopping", "refused_stopping"),
                    ("no-supervisor", "refused_no_supervisor"),
                    ("unknown", "refused_service_state_unknown")):
    setup(state=state)
    r = run()
    check("refuse.%s" % state,
          r["status"] == "refused" and r.get("code") == code, r)
    check("refuse.%s.no_start" % state, TRACE["starts"] == [])

# 7. maintenance marker (active/unsafe) refuses with one explicit code
for marker in ("active", "unsafe"):
    setup()
    lc.read_state = lambda m=marker: {"status": m, "generation": "a" * 32,
                                      "operation": "update", "updated": None}
    r = run()
    check("refuse.maintenance_%s" % marker,
          r["status"] == "refused" and r.get("code") == "refused_maintenance", r)

# 8. unreadable lifecycle state -> failed_state_unreadable
setup()
def boom_state():
    raise lc.LifecycleError("unreadable")
lc.read_state = boom_state
r = run()
check("failed.state", r["status"] == "error"
      and r.get("code") == "failed_state_unreadable", r)

# 9. corrupt cooldown -> failed_cooldown_corrupt
setup(cd=("invalid", None))
r = run()
check("failed.cooldown", r["status"] == "error"
      and r.get("code") == "failed_cooldown_corrupt", r)

# 10. start failure -> failed_start (one notify, no retry)
setup()
def fail_start(fd, service=None):
    TRACE["starts"].append("attempt")
    raise lc.LifecycleError("starter exploded")
lc._start_service = fail_start
r = run()
check("failed.start", r["status"] == "error" and r.get("code") == "failed_start", r)
check("failed.start.one_attempt", TRACE["starts"] == ["attempt"], TRACE)

# 11. start issued but never observed running -> unconfirmed (uncertain)
setup()
lc.service_state = lambda service=None: "stopped"  # never confirms
os.environ["PALWARDEN_WAKE_START_TIMEOUT_S"] = "0"
r = run()
check("failed.unconfirmed", r["status"] == "error"
      and r.get("code") == "failed_start_unconfirmed", r)
del os.environ["PALWARDEN_WAKE_START_TIMEOUT_S"]

# 12. readiness failure after a confirmed start -> failed_readiness
setup()
lc._readiness = lambda *a, **k: "failed"
r = run()
check("failed.readiness", r["status"] == "error"
      and r.get("code") == "failed_readiness"
      and r.get("readiness") == "failed", r)

# 13. unreadable ops config -> failed_config (real resolve() failure)
setup()
bad_ops = os.path.join(os.environ["WORK"], "bad-ops.env")
with open(bad_ops, "w") as fh:
    fh.write("KNOCK_COOLDOWN=not-a-number\n")
os.environ["PALWARDEN_OPS_FILE"] = bad_ops
r2 = None
fd = lc.acquire(timeout=0)
try:
    r2 = lc.start_if_down(fd)  # config=None -> real resolve()
finally:
    lc.release(fd)
del os.environ["PALWARDEN_OPS_FILE"]
check("failed.config", r2["status"] == "error"
      and r2.get("code") == "failed_config", r2)
check("failed.config.no_start", TRACE["starts"] == [])
PY
out="$(env WORK="$WORK" PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock" \
  PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/state" \
  PYTHONPATH="$ROOT/lib" PYTHONPYCACHEPREFIX="$WORK/pycache" \
  python3 "$WORK/lifecycle_driver.py" 2>&1)"
if ! printf '%s\n' "$out" | grep -q '^ready.status='; then
  fail "lifecycle driver crashed: $out"
else
  for c in ready.status ready.code ready.human unverified.status unverified.code \
           running.status running.code running.obs running.no_start \
           starting.status starting.code starting.obs starting.no_start \
           cooldown.status cooldown.code cooldown.retry cooldown.no_start \
           cooldown.roundup \
           refuse.crash-backoff refuse.crash-backoff.no_start \
           refuse.stopping refuse.stopping.no_start \
           refuse.no-supervisor refuse.no-supervisor.no_start \
           refuse.unknown refuse.unknown.no_start \
           refuse.maintenance_active refuse.maintenance_unsafe \
           failed.state failed.cooldown failed.start failed.start.one_attempt \
           failed.unconfirmed failed.readiness failed.config failed.config.no_start; do
    assert_eq "$(get $c)" "ok" "lifecycle check $c ($out)"
  done
fi

# ==============================================================================
# 3. Real `palworld-knock wake --json` machine CLI.
# ==============================================================================
# Stubs mirror test_knock.sh: s6-svstat/systemctl/palworld-api/palworld-notify
# driven by state files under $WORK.
cat > "$WORK/bin/s6-svstat" <<EOF
#!/usr/bin/env bash
sf="$WORK/svc/palworld-server/svstat"
case "\$(cat "\$sf" 2>/dev/null)" in
  up)   echo "up (pid 4242 pgid 4242) 100 seconds"; exit 0 ;;
  starting) echo "up (no pid) 0 seconds"; exit 0 ;;
  down) echo "down: status 111, 100 seconds"; exit 1 ;;
  *)    echo "s6-svstat: unable: query failure" >&2; exit 127 ;;
esac
EOF
cat > "$WORK/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$WORK/systemctl.log"
case "\$1" in
  start)
    if [ -e "$WORK/start.fail" ]; then echo "starter said: /secret/path/DO-NOT-LEAK" >&2; exit 1; fi
    if [ -e "$WORK/start.noop" ]; then exit 0; fi   # succeeds but never comes up
    rm -f "$WORK/svc/palworld-server/down"
    echo up > "$WORK/svc/palworld-server/svstat"; exit 0 ;;
  stop|restart) echo "FORBIDDEN:\$1" >> "$WORK/systemctl.log"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat > "$WORK/bin/palworld-api" <<EOF
#!/usr/bin/env bash
code=\$(cat "$WORK/api.code" 2>/dev/null || echo 0)
[ "\$code" = 0 ] && echo '{"serverfps": 50}'
exit "\$code"
EOF
cat > "$WORK/bin/palworld-notify" <<EOF
#!/usr/bin/env bash
palworld_notify() { echo "notify \$1 \$2" >> "$WORK/notify.log"; exit 0; }
EOF
chmod +x "$WORK/bin/s6-svstat" "$WORK/bin/systemctl" "$WORK/bin/palworld-api" "$WORK/bin/palworld-notify"

# Diagnostic injector: loaded via PYTHONPATH sitecustomize ONLY when
# WAKE_TEST_INJECT=1 — writes incidental diagnostics through every channel a
# child library could use, then performs the real start.
cat > "$WORK/inject/sitecustomize.py" <<'EOF'
import os
import sys
if os.environ.get("WAKE_TEST_INJECT") == "1":
    import palwarden_lifecycle as _lc
    _real_start = _lc._start_service
    def _noisy(fd, service=None):
        sys.stderr.write("SENTINEL-STDERR-LEAK\n")
        sys.stdout.write("SENTINEL-STDOUT-LEAK\n")
        os.write(2, b"SENTINEL-FD2-LEAK\n")
        os.write(1, b"SENTINEL-FD1-LEAK\n")
        return _real_start(fd, service)
    _lc._start_service = _noisy
if os.environ.get("WAKE_TEST_INTERRUPT") == "1":
    import palwarden_lifecycle as _lc
    def _interrupt(fd, service=None):
        raise KeyboardInterrupt()
    _lc._start_service = _interrupt
EOF

make_ops() {
  PYTHONPATH="$ROOT/lib" python3 -c '
import sys
import palwarden_ops as ops
sys.stdout.write(ops.render({
    "IDLE_TIMEOUT": 0, "IDLE_CHECK_INTERVAL": 60,
    "KNOCK_ENABLED": True, "KNOCK_COOLDOWN": 600,
    "KNOCK_TOKEN": sys.argv[1]}))' "$1" > "$WORK/ops.env.tmp"
  mv -f "$WORK/ops.env.tmp" "$WORK/ops.env"
}
make_ops "synthetic-token-DO-NOT-LEAK"

wake_env() { # env prefix; extra KEY=VAL args prepend
  env -i PATH="$WORK/bin:/usr/bin:/bin" HOME="$HOME" \
    PYTHONPATH="$WORK/inject:$ROOT/lib" \
    PALWARDEN_CONTAINER=1 \
    PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock" \
    PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/state" \
    PALWARDEN_S6_SVC_DIR="$WORK/svc" \
    PALWARDEN_OPS_FILE="$WORK/ops.env" \
    PALWORLD_KNOCK_COOLDOWN_FILE="$WORK/knock.cooldown" \
    PALWORLD_API_BIN="$WORK/bin/palworld-api" \
    PALWARDEN_NOTIFY_HELPER="$WORK/bin/palworld-notify" \
    PALWARDEN_WAKE_READY_TIMEOUT_S=0 \
    PALWARDEN_WAKE_START_TIMEOUT_S=0 \
    PALWARDEN_WAKE_POLL_INTERVAL_S=0.05 \
    "$@"
}
lc_env() { wake_env PYTHONPATH="$ROOT/lib" "$@"; }
lc_env python3 -c 'import palwarden_lifecycle as lc; lc.ensure_state()' >/dev/null

reset_world() {
  echo down > "$WORK/svc/palworld-server/svstat"
  touch "$WORK/svc/palworld-server/down"
  rm -f "$WORK/systemctl.log" "$WORK/notify.log" "$WORK/knock.cooldown" \
        "$WORK/api.code" "$WORK/start.fail" "$WORK/start.noop" \
        "$WORK/m.out" "$WORK/m.err"
  # ensure_state deliberately KEEPS an active/unsafe marker (sticky F2);
  # a fixture reset must explicitly force it back to idle first.
  lc_env python3 -c 'import palwarden_lifecycle as lc
try:
    st = lc.read_state()
except lc.LifecycleError:
    st = {"status": "idle"}
if st["status"] != "idle":
    lc.write_state("idle", force=True, rotate=True)
lc.ensure_state()' >/dev/null
}

# mwake runs the machine CLI; the global array ENVS (when set) carries extra
# KEY=VAL assignments (e.g. WAKE_TEST_INJECT=1) for the injector.
mwake() {
  local extra=()
  [ -n "${ENVS+x}" ] && extra=("${ENVS[@]}")
  wake_env "${extra[@]}" python3 "$KNOCK" wake --json "$@" \
    > "$WORK/m.out" 2> "$WORK/m.err"
  M_RC=$?
  M_OUT="$(cat "$WORK/m.out")"
  M_ERR="$(cat "$WORK/m.err")"
}
hwake() { wake_env python3 "$KNOCK" wake "$@"; }

# grep -c against a log that may not exist yet: reset_world rm -f's
# systemctl.log until a stub writes to it, so an empty OR absent log must
# count 0 (same as the old `cat ... 2>/dev/null | grep -c`). Never use
# `grep -c ... || echo 0` — grep -c already prints 0 and exits 1 on no
# match, which would double-print "0\n0".
count_log() { local n; n="$(grep -c "$1" "$2" 2>/dev/null || true)"; printf '%s\n' "${n:-0}"; }

# JSON probe: prints one line per requested key; MISSING/NOTINT markers.
cat > "$WORK/jget.py" <<'EOF'
import json
import sys
raw = sys.stdin.read()
try:
    d = json.loads(raw)
except Exception:
    print("PARSE_FAIL:" + repr(raw[:200]))
    sys.exit(0)
if not isinstance(d, dict):
    print("NOT_OBJECT")
    sys.exit(0)
for key in sys.argv[1:]:
    if key == "__bool__retry":
        v = d.get("retry_after_seconds")
        print("BOOL" if isinstance(v, bool) else ("INT" if isinstance(v, int) else "MISSING"))
    elif key in d:
        print(d[key])
    else:
        print("MISSING")
EOF
j() { printf '%s' "$M_OUT" | python3 "$WORK/jget.py" "$@"; }

assert_shape() { # exactly one JSON object line, nothing on stderr, bounded
  assert_eq "$(wc -l < "$WORK/m.out" | tr -d ' ')" "1" \
    "machine stdout is exactly one line (rc=$M_RC out=$M_OUT)"
  assert_eq "$M_ERR" "" "machine stderr stays silent (rc=$M_RC err=$M_ERR)"
  if [ "$(wc -c < "$WORK/m.out" | tr -d ' ')" -le 4096 ]; then pass
  else fail "machine result exceeds 4KiB: $(wc -c < "$WORK/m.out")"; fi
}
assert_no_sentinels() {
  local both="$M_OUT
$M_ERR"
  for s in "synthetic-token-DO-NOT-LEAK" "SENTINEL-STDERR-LEAK" "SENTINEL-FD2-LEAK" \
           "SENTINEL-STDOUT-LEAK" "SENTINEL-FD1-LEAK" "SENTINEL-REASON" \
           "DO-NOT-LEAK" "Traceback" "$WORK" "start_if_down" "palwarden_lifecycle"; do
    assert_not_contains "$both" "$s" "sentinel '$s' leaked into machine output"
  done
}

# --- happy path: own start + healthy readiness -> ready ------------------------
reset_world
mwake --reason "player request"
assert_eq "$M_RC" "0" "machine ready exits 0 (out=$M_OUT err=$M_ERR)"
assert_shape
assert_eq "$(j version status code)" "1
ready
start_ready" "ready result fields"
assert_eq "$(j retry_after_seconds)" "MISSING" "ready carries no retry-after"
assert_eq "$(grep -c '^start ' "$WORK/systemctl.log")" "1" "exactly one start"
assert_eq "$(count_log FORBIDDEN "$WORK/systemctl.log")" "0" "never stop/restart"
assert_no_sentinels

# --- injected incidental diagnostics stay out of machine output ---------------
reset_world
ENVS=(WAKE_TEST_INJECT=1)
mwake --reason "SENTINEL-REASON"
unset ENVS
assert_eq "$M_RC" "0" "injected-diagnostics wake still exits 0 (out=$M_OUT err=$M_ERR)"
assert_shape
assert_eq "$(j status)" "ready" "injected-diagnostics wake reports ready"
assert_no_sentinels
unset ENVS

# --- REST unconfigured -> started_unverified ----------------------------------
reset_world
echo 2 > "$WORK/api.code"
mwake
assert_eq "$M_RC" "0" "unverified exits 0 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
started_unverified
start_readiness_unverified" "unverified result"

# --- already running: no start, never ready ------------------------------------
reset_world
echo up > "$WORK/svc/palworld-server/svstat"
rm -f "$WORK/svc/palworld-server/down"
mwake
assert_eq "$M_RC" "0" "already-running exits 0 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
already_running
already_running" "already-running result is not ready"
assert_eq "$(count_log '^start ' "$WORK/systemctl.log")" "0" "no start issued"

# --- starting: distinguished, never ready, no action ---------------------------
reset_world
echo starting > "$WORK/svc/palworld-server/svstat"
rm -f "$WORK/svc/palworld-server/down"
mwake
assert_eq "$M_RC" "0" "starting exits 0 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
starting
starting" "starting result is not ready and not already_running"
assert_eq "$(count_log '^start ' "$WORK/systemctl.log")" "0" "no start issued"

# --- cooldown: exit 0, numeric retry-after, NOT ready --------------------------
reset_world
now_ms=$(( $(date +%s) * 1000 - 30000 ))
printf '%s\n' "$now_ms" > "$WORK/knock.cooldown"
before_cd="$(cat "$WORK/knock.cooldown")"
mwake
assert_eq "$M_RC" "0" "cooldown no-op exits 0 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
cooldown
cooldown" "cooldown result"
retry="$(j retry_after_seconds __bool__retry | tr '\n' ' ')"
assert_contains "$retry" "INT" "retry-after is a plain int"
case "$retry" in "570 INT"*|"569 INT"*) pass ;; *) fail "retry-after from real age: got '$retry'";; esac
assert_eq "$(cat "$WORK/knock.cooldown")" "$before_cd" "cooldown not reset"
assert_eq "$(count_log '^start ' "$WORK/systemctl.log")" "0" "cooldown issues no start"

# --- busy: refused_busy, exit 75, nothing queued --------------------------------
reset_world
flock "$WORK/lifecycle.lock" -c 'sleep 2' &
hold=$!
sleep 0.3
mwake
kill "$hold" 2>/dev/null; wait "$hold" 2>/dev/null
# The holder's child may briefly outlive it still holding the inherited fd;
# wait (bounded) until the lock is genuinely free before the next section.
for _i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  flock -n "$WORK/lifecycle.lock" -c true && break
  sleep 0.25
done
assert_eq "$M_RC" "75" "busy exits 75 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
refused
refused_busy" "busy result"

# --- maintenance marker: refused_maintenance -----------------------------------
reset_world
lc_env python3 -c 'import palwarden_lifecycle as lc; lc.write_state("unsafe", force=True)' >/dev/null
mwake
assert_eq "$M_RC" "65" "unsafe state exits 65 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
refused
refused_maintenance" "unsafe state result"

# --- semantic service-state refusals --------------------------------------------
reset_world; rm -f "$WORK/svc/palworld-server/down"
mwake
assert_eq "$M_RC" "65" "crash-backoff exits 65"
assert_eq "$(j version status code)" "1
refused
refused_crash_backoff" "crash-backoff result"
reset_world; echo up > "$WORK/svc/palworld-server/svstat"
mwake
assert_eq "$M_RC" "65" "stopping exits 65"
assert_eq "$(j code)" "refused_stopping" "stopping result"
reset_world; echo fail > "$WORK/svc/palworld-server/svstat"
mwake
assert_eq "$M_RC" "65" "unknown state exits 65"
assert_eq "$(j code)" "refused_service_state_unknown" "unknown-state result"
echo down > "$WORK/svc/palworld-server/svstat"; touch "$WORK/svc/palworld-server/down"

# --- corrupt cooldown: failed_cooldown_corrupt, no start ------------------------
reset_world
printf 'garbage\n' > "$WORK/knock.cooldown"
mwake
assert_eq "$M_RC" "1" "corrupt cooldown exits 1 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
failed
failed_cooldown_corrupt" "corrupt cooldown result"
assert_eq "$(count_log '^start ' "$WORK/systemctl.log")" "0" "corrupt cooldown issues no start"

# --- start failure: failed_start, one attempt, sentinels absent -----------------
reset_world
touch "$WORK/start.fail"
ENVS=(WAKE_TEST_INJECT=1)
mwake --reason "SENTINEL-REASON"
assert_eq "$M_RC" "1" "start failure exits 1 (out=$M_OUT err=$M_ERR)"
assert_shape
assert_eq "$(j version status code)" "1
failed
failed_start" "start failure result"
assert_eq "$(grep -c '^start ' "$WORK/systemctl.log")" "1" "no automatic retry after failure"
assert_no_sentinels
unset ENVS

# --- start issued but never observed: safe unknown ------------------------------
reset_world
touch "$WORK/start.noop"
mwake
assert_eq "$M_RC" "1" "unconfirmed start exits 1 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
unknown
unknown_start_outcome" "uncertain start is unknown, never ready/failed-lie"
assert_eq "$(grep -c '^start ' "$WORK/systemctl.log")" "1" "exactly one attempt, no retry"

# --- readiness failure after confirmed start ------------------------------------
reset_world
echo 1 > "$WORK/api.code"
mwake
assert_eq "$M_RC" "1" "readiness failure exits 1 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
failed
failed_readiness" "readiness failure result"

# --- fence paths ------------------------------------------------------------------
reset_world
gen="$(lc_env python3 -c 'import palwarden_lifecycle as lc; print(lc.read_state()["generation"])')"
boot="$(lc_env python3 -c 'import palwarden_wake as w; print(w.read_boot_id())')"
# expired epoch deadline (valid syntax, past deadline): refused_fence, exit 65
past=$(( $(date +%s) - 10 ))
bt="$(lc_env python3 -c 'import palwarden_wake as w; print(w.read_boottime_ns())')"
mwake --fence-version 2 --fence-generation "$gen" --fence-expires-at "$past" \
      --fence-boot-id "$boot" --fence-admitted-boottime-ns "$bt" \
      --fence-expires-boottime-ns $(( bt + 5000000000 ))
assert_eq "$M_RC" "65" "expired fence exits 65 (out=$M_OUT)"
assert_shape
assert_eq "$(j version status code)" "1
refused
refused_fence" "expired fence result"
# partial tuple: usage-level refusal, exit 64, still one JSON object
mwake --fence-version 2 --fence-generation "$gen"
assert_eq "$M_RC" "64" "partial fence exits 64"
assert_shape
assert_eq "$(j version status code)" "1
refused
refused_fence" "partial fence result"
# legacy epoch-only pair: refused, never downgraded
mwake --fence-generation "$gen" --fence-expires-at $(( $(date +%s) + 10 ))
assert_eq "$M_RC" "64" "legacy fence exits 64"
assert_shape
assert_eq "$(j version status code)" "1
refused
refused_fence" "legacy fence result"
assert_eq "$(count_log '^start ' "$WORK/systemctl.log")" "0" "fence refusals issue no start"

# --- usage errors stay structured -------------------------------------------------
reset_world
mwake --bogus-flag
assert_eq "$M_RC" "64" "unknown flag exits 64"
assert_shape
assert_eq "$(j version status code)" "1
failed
failed_usage" "unknown flag result"
mwake --reason
assert_eq "$M_RC" "64" "missing --reason value exits 64"
assert_eq "$(j code)" "failed_usage" "missing value result"
mwake --reason "$(printf 'bad\tcontrol')"
assert_eq "$M_RC" "64" "control-char reason exits 64"
assert_eq "$(j code)" "failed_usage" "control-char reason result"

# --- interrupt control flow: no success JSON, lock released ------------------------
reset_world
ENVS=(WAKE_TEST_INTERRUPT=1)
mwake
unset ENVS
assert_ne "$M_RC" "0" "KeyboardInterrupt never exits 0 (rc=$M_RC)"
assert_eq "$M_OUT" "" "interrupt emits no machine result"
assert_not_contains "$M_ERR" "Traceback" "interrupt leaks no traceback"
assert_not_contains "$M_ERR" "KeyboardInterrupt" "interrupt leaks no exception name"
hwake >/dev/null 2>&1; hrc=$?
assert_eq "$hrc" "0" "lifecycle lock released after interrupt (human wake works)"

# --- human mode compatibility spot checks ------------------------------------------
reset_world
out="$(hwake --reason "player request"; printf 'rc=%s' "$?")"
assert_contains "$out" "ready" "human ready text unchanged"
assert_contains "$out" "rc=0" "human ready exit 0"
echo up > "$WORK/svc/palworld-server/svstat"; rm -f "$WORK/svc/palworld-server/down"
out="$(hwake; printf 'rc=%s' "$?")"
assert_contains "$out" "already-running" "human already-running text unchanged"
reset_world
now_ms=$(( $(date +%s) * 1000 - 30000 ))
printf '%s\n' "$now_ms" > "$WORK/knock.cooldown"
out="$(hwake; printf 'rc=%s' "$?")"
assert_contains "$out" "cooldown no-op" "human cooldown text unchanged"
reset_world
rm -f "$WORK/svc/palworld-server/down"
out="$(hwake 2>&1; printf 'rc=%s' "$?")"
assert_contains "$out" "refused" "human refusal text unchanged"
assert_contains "$out" "rc=65" "human refusal exit code unchanged"

# ==============================================================================
# 4. Pure mapper strictness (S1C1-01): the ACTUAL _machine_from_lifecycle from
#    sbin/palworld-knock, imported via importlib (the script is import-safe:
#    all CLI behavior sits behind the __main__ guard). Positive branches must
#    require their exact producer code — a missing, unknown, or inconsistent
#    code is a truthful unknown, never a default positive. Valid producer
#    pairs (lib/palwarden_lifecycle.py:929-931,959-960,1039-1042) stay mapped.
# ==============================================================================
cat > "$WORK/mapper_driver.py" <<'PY'
import importlib.machinery
import importlib.util
import sys

# The script has no .py suffix, so the loader must be named explicitly.
loader = importlib.machinery.SourceFileLoader("knock_under_test", sys.argv[1])
spec = importlib.util.spec_from_loader("knock_under_test", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
mapper = mod._machine_from_lifecycle

def check(name, cond, detail=""):
    print("%s=%s" % (name, "ok" if cond else "WRONG:" + str(detail)))

def expect(name, payload, status, code, retry):
    try:
        got = mapper(payload)
    except BaseException as e:
        check(name, False, " raised %r" % (e,))
        return
    check(name, got == (status, code, retry), " got %r want %r" % (got, (status, code, retry)))

# --- valid actual producer pairs: every mapping preserved -------------------
expect("v.started_healthy",
       {"status": "started", "readiness": "healthy", "code": "start_ready",
        "message": "m"}, "ready", "start_ready", None)
expect("v.started_unverified",
       {"status": "started", "readiness": "unverified",
        "code": "start_readiness_unverified", "message": "m"},
       "started_unverified", "start_readiness_unverified", None)
expect("v.running",
       {"status": "already-running", "code": "already_running",
        "service_observation": "running", "message": "m"},
       "already_running", "already_running", None)
expect("v.starting",
       {"status": "already-running", "code": "starting",
        "service_observation": "starting", "message": "m"},
       "starting", "starting", None)
expect("v.cooldown",
       {"status": "cooldown", "code": "cooldown", "retry_after_seconds": 570,
        "message": "m"}, "cooldown", "cooldown", 570)
expect("v.cooldown0",
       {"status": "cooldown", "code": "cooldown", "retry_after_seconds": 0},
       "cooldown", "cooldown", 0)
expect("v.cooldownmax",
       {"status": "cooldown", "code": "cooldown", "retry_after_seconds": 86400},
       "cooldown", "cooldown", 86400)
# refused/error allowlists: prove unchanged
expect("v.refused_fence",
       {"status": "refused", "code": "refused_fence", "message": "m"},
       "refused", "refused_fence", None)
expect("v.err_unconfirmed",
       {"status": "error", "code": "failed_start_unconfirmed", "message": "m"},
       "unknown", "unknown_start_outcome", None)
expect("v.err_start",
       {"status": "error", "code": "failed_start", "message": "m"},
       "failed", "failed_start", None)
expect("v.err_readiness",
       {"status": "error", "readiness": "failed", "code": "failed_readiness",
        "message": "m"}, "failed", "failed_readiness", None)
expect("v.unknown_status", {"status": "definitely_not_a_status"},
       "unknown", "unknown_outcome", None)

# --- S1C1-01: started requires its exact code, paired with readiness ---------
expect("s.started_healthy_missing",
       {"status": "started", "readiness": "healthy"},
       "unknown", "unknown_outcome", None)
expect("s.started_healthy_unknown",
       {"status": "started", "readiness": "healthy", "code": "unrecognized_code"},
       "unknown", "unknown_outcome", None)
expect("s.started_healthy_swapped",
       {"status": "started", "readiness": "healthy",
        "code": "start_readiness_unverified"},
       "unknown", "unknown_outcome", None)
expect("s.started_unverified_missing",
       {"status": "started", "readiness": "unverified"},
       "unknown", "unknown_outcome", None)
expect("s.started_unverified_unknown",
       {"status": "started", "readiness": "unverified",
        "code": "unrecognized_code"},
       "unknown", "unknown_outcome", None)
expect("s.started_unverified_swapped",
       {"status": "started", "readiness": "unverified", "code": "start_ready"},
       "unknown", "unknown_outcome", None)
# already-running never defaults positive on missing/unknown/inconsistent code
expect("s.running_missing",
       {"status": "already-running", "service_observation": "running"},
       "unknown", "unknown_outcome", None)
expect("s.running_unknown",
       {"status": "already-running", "code": "unrecognized_code"},
       "unknown", "unknown_outcome", None)
expect("s.running_inconsistent",
       {"status": "already-running", "code": "start_ready"},
       "unknown", "unknown_outcome", None)
# cooldown: exact code required in addition to the strict retry check
expect("s.cooldown_missing_code",
       {"status": "cooldown", "retry_after_seconds": 570},
       "unknown", "unknown_outcome", None)
expect("s.cooldown_unknown_code",
       {"status": "cooldown", "code": "unrecognized_code",
        "retry_after_seconds": 570},
       "unknown", "unknown_outcome", None)
expect("s.cooldown_inconsistent_code",
       {"status": "cooldown", "code": "starting", "retry_after_seconds": 570},
       "unknown", "unknown_outcome", None)
expect("s.cooldown_bad_retry",
       {"status": "cooldown", "code": "cooldown", "retry_after_seconds": "soon"},
       "unknown", "unknown_outcome", None)
# non-dict payload maps to a truthful unknown, never raises out of the mapper
expect("s.nondict_str", "ready", "unknown", "unknown_outcome", None)
expect("s.nondict_none", None, "unknown", "unknown_outcome", None)
PY
out="$(PYTHONPATH="$ROOT/lib" PYTHONPYCACHEPREFIX="$WORK/pycache" python3 "$WORK/mapper_driver.py" "$KNOCK" 2>&1)"
getm() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }
if ! printf '%s\n' "$out" | grep -q '^v.started_healthy='; then
  fail "mapper driver crashed: $out"
else
  for c in v.started_healthy v.started_unverified v.running v.starting \
           v.cooldown v.cooldown0 v.cooldownmax v.refused_fence \
           v.err_unconfirmed v.err_start v.err_readiness v.unknown_status \
           s.started_healthy_missing s.started_healthy_unknown \
           s.started_healthy_swapped s.started_unverified_missing \
           s.started_unverified_unknown s.started_unverified_swapped \
           s.running_missing s.running_unknown s.running_inconsistent \
           s.cooldown_missing_code s.cooldown_unknown_code \
           s.cooldown_inconsistent_code s.cooldown_bad_retry \
           s.nondict_str s.nondict_none; do
    assert_eq "$(getm $c)" "ok" "mapper check $c ($out)"
  done
fi

assert_report
