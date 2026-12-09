#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# RC2 regression: an accepted-but-timed-out supervisor start must stay UNKNOWN.
#
# revision1 (coordinator findings RC2-PREP-01..06 corrected):
#   * creation safety: checked managed-TMPDIR mktemp BEFORE any trap/path/
#     mkdir effect; verified private root identity/type/owner/mode/emptiness;
#     umask 077 for every child; staging never preserves source modes;
#     cleanup only touches the creation-owned root (identity-guarded).
#   * the namespace-scoped short-timeout seam is ACTIVATED (WAKE_TEST_TIMEOUT_
#     SEAM=1) only for the intended T2/T3 producer children; controls and
#     probes run unpatched; loaded/fired/complete-effect prerequisites are
#     asserted before any RED outcome is accepted.
#   * stderr oracles inspect actual captured bytes of verified readable
#     regular files, never path strings.
#   * hard-abort setup preconditions (exit 96) precede consequential jobd
#     execution; child done/exit consistency is enforced.
#   * the effect record is validated COMPLETE (parsed JSON, exact argv,
#     pid>0, fd_ok) at the REAL TimeoutExpired boundary; per-case raw
#     stdout/stderr/effect/job/receipt/cooldown/custody records are retained
#     BEFORE reset/cleanup, optionally exported to a fresh creation-owned
#     RC2_EVIDENCE_DIR run directory (never overwritten).
#
# revision2 (finalization/evidence lifecycle correction, coordinator findings
# R1-A01/R1-A02 + T1 aggregation review):
#   * ONE exit finalizer, installed immediately after root custody is verified
#     and BEFORE dependent setup, exports available records BEFORE the
#     creation-owned cleanup on normal exit, setup refusal (96), cancellation
#     (INT=130/TERM=143) and any other trappable exit; unverified roots are
#     never removed or chmodded. Genuine limits: no trap runs under SIGKILL,
#     power loss, or a supervisor that denies Bash its EXIT trap.
#   * the root creation witness lives OUTSIDE reset data ($WORK/root) and is
#     exported with the per-case records; sealed cases are never overwritten
#     and an early exit retains the current partial case without duplicating
#     directories; a failed export retains the last owned copy with identity.
#   * primary status is never masked: export/cleanup failure after success
#     exits 98; after a primary failure secondary failures are reported
#     separately and the original code is preserved.
#   * T1 aggregation correlates the done counter with the ACTUAL set of
#     WRONG markers and fails the parent on any failing check absent from
#     its fixed field list (an unlisted child failure can never pass GREEN).
#
# repair1 (RV-FIN-A01, safety review 593d24ea): every variable the exit
#   finalizer consumes (SECONDARY_FAILS, CURRENT_CASE, ROOT_WITNESS_DIR and
#   RETAIN_FAILS) is now initialized BEFORE the EXIT trap is installed, so a
#   setup refusal inside the trap->init window exports a COMPLETE summary and
#   exactly one truthful terminal marker instead of aborting mid-export on a
#   nounset expansion; ordered cleanup/last-copy retention is reached on
#   every trappable exit and the original failure status is preserved. The
#   retention section no longer re-initializes RETAIN_FAILS (a later reset
#   could discard failures counted before it).
#
# The defect (SOL-RECHECK-02): lifecycle start_if_down catches the REAL
# subprocess.TimeoutExpired from _start_service under the generic
# (OSError, subprocess.SubprocessError, LifecycleError) handler and publishes
# a definitive `failed_start`, even though the supervisor request may already
# have been accepted and the start may have happened. The truthful outcome is
# the EXISTING sanctioned `failed_start_unconfirmed` code, which the knock
# machine adapter already maps to unknown/unknown_start_outcome.
#
# Tiers (all fixture-only; no real services, no network, no installed
# /usr/local helpers, no production 60s wait):
#   T1  in-process producer truth: REAL lc.acquire fd, REAL start_if_down,
#       REAL _start_service and REAL subprocess.run against a creation-owned
#       fake supervisor. A lifecycle-namespace-only subprocess proxy shortens
#       the timeout ONLY for the exact fake-supervisor start argv whose
#       timeout is the production default 60; everything else delegates
#       unchanged or fails closed. Proves: complete effect record committed
#       BEFORE the TimeoutExpired was accepted, owned child killed+reaped
#       within a bound, inherited lock descriptor flags restored (real
#       pass_fds/fcntl), cooldown really persisted, exactly one start, one
#       bounded notify.
#   T2  REAL `palworld-knock wake --json` machine CLI through the same seam
#       (sitecustomize injection, activated by an explicit fixture env var).
#   T3  full consumer chain: REAL WakeStore.admit -> REAL `palwarden-jobd
#       --once` -> REAL knock CLI -> persisted typed job wake_result and
#       receipt reconciliation. A terminal job state `failed` COEXISTING with
#       typed unknown_start_outcome is the established contract; no job-state
#       enum called "unknown" is invented.
#   C1  definite missing OWN executable (actual absent path; PALWARDEN_
#       SYSTEMCTL_BIN is always an absolute fixture path, so there is never a
#       fallback to a host systemctl): stays failed/failed_start.
#   C2  post-success-unconfirmed control (start exits 0, service never comes
#       up): stays unknown_start_outcome.
#   C3  ordinary ready + cooldown controls stay ready/cooldown untouched.
#
# Intended RED on current (pre-fix) source: T1 t1.code, T2 t2 typed
# status/code and the T3 typed-result/receipt checks fail with actual
# failed_start / failed+failed_start; every other check and every control
# passes. After the minimal lifecycle repair (catch subprocess.TimeoutExpired
# separately, BEFORE the generic SubprocessError catch, mapping to the
# existing failed_start_unconfirmed) the whole file is GREEN.
#
# Setup failures exit with distinct codes (96 layout/source/precondition,
# 97 watchdog) so a startup race can never masquerade as the intended RED.
# Evidence retention failures are reported separately (RETAIN-FAIL), never
# masking primary assertion failures.
set -u
umask 077
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="${RC2_SOURCE_ROOT:-$DIR/../..}"

fail_setup() { echo "SETUP-FAIL: $*" >&2; exit 96; }
require_setup() { # <actual> <expected> <label>: hard abort, distinct from
                  # assert_eq's logged (non-aborting) failure semantics
  if [ "$1" != "$2" ]; then
    echo "SETUP-FAIL: $3: expected '$2', got '$1'" >&2
    exit 96
  fi
}

# ---------------------------------------------------------------------------
# Creation safety (RC2-PREP-01): managed caller TMPDIR, fail-closed mktemp
# BEFORE any dependent path/trap/mkdir, verified private root identity,
# restrictive umask for all children, creation-owned cleanup only.
# ---------------------------------------------------------------------------
RUN_TMP="${TMPDIR:-/tmp}"
if ! { [ -d "$RUN_TMP" ] && [ -w "$RUN_TMP" ]; }; then
  fail_setup "caller TMPDIR unusable: $RUN_TMP"
fi
WORK="$(mktemp -d "$RUN_TMP/rc2-wake.XXXXXXXX" 2>/dev/null)" \
  || fail_setup "mktemp failed under $RUN_TMP (fail-closed, no fallback)"
[ -n "$WORK" ] || fail_setup "mktemp returned an empty path"
if ! { [ -d "$WORK" ] && [ ! -L "$WORK" ]; }; then
  fail_setup "WORK is not a fresh private directory"
fi
[ "$(stat -c %u "$WORK")" = "$(id -u)" ] \
  || fail_setup "WORK root not owned by the invoking uid"
chmod 700 "$WORK" || fail_setup "cannot enforce mode 0700 on own WORK root"
[ "$(stat -c %a "$WORK")" = "700" ] || fail_setup "WORK root mode is not 0700"
[ -z "$(find "$WORK" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] \
  || fail_setup "WORK root is not empty"
WORK_DEVINO="$(stat -c '%d:%i' "$WORK")"   # creation custody identity

# ---------------------------------------------------------------------------
# Single exit finalization (RC2-FIN-01): installed immediately AFTER root
# custody is verified and BEFORE any dependent setup, so every later exit —
# normal completion, fail_setup/require_setup (96), cancellation (INT=130,
# TERM=143) or any other trappable exit — exports the available records
# BEFORE the creation-owned cleanup. Handling is partial-initialization
# safe: every variable consumed below (SECONDARY_FAILS, CURRENT_CASE,
# ROOT_WITNESS_DIR and RETAIN_FAILS, consumed by rc2_export's summary and
# rc2_finalize's partial-case accounting) is initialized HERE, before the
# trap is installed, and never re-initialized later; every step tolerates
# structures that were never created. Roots whose
# custody was never verified are NEVER removed or chmodded (the trap does not
# exist yet at that point). Genuine limits: no EXIT trap runs under SIGKILL,
# power loss, or a supervisor that denies Bash its traps; nothing here
# promises a hard-kill or export guarantee, retries, or foreign cleanup.
# ---------------------------------------------------------------------------
SECONDARY_FAILS=0
# RV-FIN-A01: every finalizer-consumed variable is initialized BEFORE the
# EXIT trap is installed. RETAIN_FAILS is consumed by rc2_export's summary
# and rc2_finalize's accounting, so it must exist even when the retention
# section below was never reached (partial initialization).
RETAIN_FAILS=0
CURRENT_CASE=""
ROOT_WITNESS_DIR="$WORK/root"
rc2_case_sealed() { [ -f "$WORK/cases/$1/.sealed" ]; }
rc2_cleanup() {
  # Remove ONLY the creation-owned root, and only while its identity still
  # matches (no substitution). Cleanup failure is reported, never masks the
  # primary exit status.
  [ -n "${WORK:-}" ] || return 0
  if [ "$(stat -c '%d:%i' "$WORK" 2>/dev/null)" = "$WORK_DEVINO" ]; then
    rm -rf --one-file-system "$WORK" && return 0
    echo "CLEANUP-WARN: could not remove $WORK" >&2
    return 1
  fi
  echo "CLEANUP-WARN: $WORK identity changed; refusing to remove" >&2
  return 1
}
rc2_export() { # <primary-rc>: validate the caller-provided private owned
               # parent, create a FRESH no-overwrite run directory, copy the
               # records available at this point (sealed cases, any partial
               # case, root witness, summary).
  local primary="$1" runid dest failed=0 parent_mode
  case "$RC2_EVIDENCE_DIR" in
    /*) : ;;
    *) echo "EXPORT-FAIL: RC2_EVIDENCE_DIR must be absolute: $RC2_EVIDENCE_DIR" >&2
       return 1 ;;
  esac
  if [ -L "$RC2_EVIDENCE_DIR" ] || [ ! -d "$RC2_EVIDENCE_DIR" ]; then
    echo "EXPORT-FAIL: evidence parent missing or not a real directory: $RC2_EVIDENCE_DIR" >&2
    return 1
  fi
  if [ "$(stat -c %u "$RC2_EVIDENCE_DIR" 2>/dev/null)" != "$(id -u)" ]; then
    echo "EXPORT-FAIL: evidence parent not owned by the invoking uid: $RC2_EVIDENCE_DIR" >&2
    return 1
  fi
  parent_mode="$(stat -c %a "$RC2_EVIDENCE_DIR" 2>/dev/null)" || parent_mode=""
  case "$parent_mode" in
    ''|*[!0-7]*)
      echo "EXPORT-FAIL: cannot determine evidence parent mode: $RC2_EVIDENCE_DIR" >&2
      return 1 ;;
  esac
  if [ "$(( 8#$parent_mode & 8#022 ))" -ne 0 ]; then
    echo "EXPORT-FAIL: evidence parent is group/other-writable (not private): $RC2_EVIDENCE_DIR" >&2
    return 1
  fi
  runid="rc2-run-$(date +%s)-$$"
  dest="$RC2_EVIDENCE_DIR/$runid"
  if ! mkdir -- "$dest" 2>/dev/null; then
    echo "EXPORT-FAIL: cannot create fresh run directory (never overwrites): $dest" >&2
    return 1
  fi
  if [ -d "$ROOT_WITNESS_DIR" ]; then
    cp -r -- "$ROOT_WITNESS_DIR" "$dest/root" 2>/dev/null \
      || { echo "EXPORT-FAIL: root witness copy" >&2; failed=1; }
  fi
  if [ -d "$WORK/cases" ] \
     && [ -n "$(find "$WORK/cases" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    { mkdir -p "$dest/cases" \
      && cp -r -- "$WORK/cases/." "$dest/cases/"; } 2>/dev/null \
      || { echo "EXPORT-FAIL: case records copy" >&2; failed=1; }
  fi
  {
    echo "primary_rc=$primary"
    echo "retain_fails=$RETAIN_FAILS"
    echo "secondary_fails=$SECONDARY_FAILS"
    echo "work_root devino=$WORK_DEVINO uid=$(id -u)"
    echo "current_case=${CURRENT_CASE:-none}"
    for d in "$WORK/cases"/*; do
      [ -d "$d" ] || continue
      if rc2_case_sealed "$(basename "$d")"; then
        echo "case=$(basename "$d") state=sealed"
      else
        echo "case=$(basename "$d") state=unsealed"
      fi
    done
  } > "$dest/summary.txt" 2>/dev/null \
    || { echo "EXPORT-FAIL: summary write" >&2; failed=1; }
  if [ "$failed" -ne 0 ]; then
    echo "EXPORT-FAIL: incomplete export at $dest (owned records retained in WORK)" >&2
    return 1
  fi
  echo "EVIDENCE-EXPORTED: $dest" >&2
  return 0
}
rc2_finalize() { # <primary-rc>: export BEFORE cleanup; never convert a
                 # failure into success; secondary failures only ADD.
  local primary="$1" export_requested=0 export_failed=0 rf0
  if [ -n "${CURRENT_CASE:-}" ] && ! rc2_case_sealed "$CURRENT_CASE" \
     && declare -F retain_case >/dev/null; then
    rf0="$RETAIN_FAILS"
    retain_case "$CURRENT_CASE" "$primary" "sealed=partial"
    SECONDARY_FAILS=$((SECONDARY_FAILS + RETAIN_FAILS - rf0))
  fi
  if [ -n "${RC2_EVIDENCE_DIR:-}" ]; then
    export_requested=1
    rc2_export "$primary" || export_failed=1
  fi
  if [ "$export_requested" -eq 1 ] && [ "$export_failed" -eq 1 ]; then
    # Never erase the last owned copy after a failed export: retain it with
    # its creation identity instead.
    echo "RETAINED: $WORK (devino=$WORK_DEVINO) kept after failed export; not removed" >&2
  else
    rc2_cleanup || SECONDARY_FAILS=$((SECONDARY_FAILS + 1))
  fi
  if [ "$export_failed" -eq 1 ]; then
    SECONDARY_FAILS=$((SECONDARY_FAILS + 1))
  fi
  if [ "$primary" -ne 0 ]; then
    if [ "$SECONDARY_FAILS" -gt 0 ]; then
      echo "SECONDARY-FAIL: $SECONDARY_FAILS finalization failure(s) after primary rc=$primary (primary preserved)" >&2
    fi
    exit "$primary"
  fi
  if [ "$SECONDARY_FAILS" -gt 0 ]; then
    echo "FINALIZE-FAIL: primary succeeded but $SECONDARY_FAILS finalization failure(s)" >&2
    exit 98
  fi
  exit 0
}
trap 'rc2_finalize $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$ROOT_WITNESS_DIR" \
  || fail_setup "cannot create root witness directory"
echo "work_root devino=$WORK_DEVINO uid=$(id -u) mode=$(stat -c %a "$WORK") run_tmp=$RUN_TMP" \
  > "$ROOT_WITNESS_DIR/creation.txt" \
  || fail_setup "cannot write root witness creation.txt"

export TMPDIR="$WORK/tmp"
mkdir -p "$WORK/tmp" "$WORK/bin" "$WORK/inject" "$WORK/pycache" \
         "$WORK/stage/lib" "$WORK/stage/sbin" "$WORK/stage/bin" \
         "$WORK/jobs" "$WORK/state" "$WORK/svc/palworld-server" \
         "$WORK/wake-state" "$WORK/effect" "$WORK/logs" "$WORK/cases"
mkdir -p "$WORK/cases/t1" "$WORK/cases/t2" "$WORK/cases/t3" \
         "$WORK/cases/c1" "$WORK/cases/c2" "$WORK/cases/c3"

# ---------------------------------------------------------------------------
# Byte-verified staging of every first-party runtime import/executable.
# knock and jobd hardcode sys.path.insert(0, <their dir>/../lib), so the ONLY
# way to keep __pycache__ out of the live repo AND run the real CLIs is to
# stage the whole tree and execute the staged copies (byte-identical).
# Staged copies are created under umask 077 and chmodded EXPLICITLY: source
# modes are never preserved into the private tree (RC2-PREP-01).
# ---------------------------------------------------------------------------
STAGE="$WORK/stage"
stage_copy() { # <repo-rel-path> <stage-rel-dir>
  local src dst a b
  src="$ROOT/$1"
  dst="$STAGE/$2/$(basename "$1")"
  [ -f "$src" ] || fail_setup "first-party source missing: $1"
  cp -- "$src" "$dst" || fail_setup "staging copy failed for $1"
  chmod 600 "$dst" || fail_setup "cannot enforce mode on staged $1"
  a="$(sha256sum "$src" | cut -d' ' -f1)"
  b="$(sha256sum "$dst" | cut -d' ' -f1)"
  [ "$a" = "$b" ] || fail_setup "staged byte drift for $1"
  # durable staged/source binding witness (outside reset data, exported)
  printf '%s %s\n' "$1" "$a" >> "$ROOT_WITNESS_DIR/staging.txt" \
    || fail_setup "cannot write staging binding witness for $1"
}
: > "$ROOT_WITNESS_DIR/staging.txt" \
  || fail_setup "cannot create staging binding witness file"
for f in "$ROOT"/lib/*.py; do stage_copy "lib/$(basename "$f")" lib; done
stage_copy "sbin/palworld-knock" sbin
stage_copy "sbin/palwarden-jobd" sbin
stage_copy "sbin/palworld-engine-config" sbin
stage_copy "bin/palworld-config-parser" bin
chmod 700 "$STAGE/sbin/palworld-knock" "$STAGE/sbin/palwarden-jobd" \
          "$STAGE/bin/palworld-config-parser"
# No first-party module may resolve outside the staged tree.
shadow=0
for cand in /usr/local/lib/palwarden*; do
  [ -e "$cand" ] && shadow=$((shadow + 1))
done
[ "$shadow" -eq 0 ] || fail_setup "/usr/local/lib shadows palwarden modules"

# ---------------------------------------------------------------------------
# Owned recorder/stub boundaries. Every supervisor/REST/notify/service call
# is an explicit owned recorder under $WORK/bin; nothing falls through to a
# real installed systemctl/s6/API/helper. There is deliberately NO catch-all
# success fake: the fake supervisor rejects any argv other than its single
# start invocation, and the seam rejects disallowed subprocess argv.
# ---------------------------------------------------------------------------
cat > "$WORK/bin/fake-supervisor" <<'EOF'
#!/usr/bin/env -S python3 -S
# Creation-owned fake supervisor (no site -> no inherited sitecustomize;
# one process, time.sleep only, no shell grandchildren).
import errno
import json
import os
import sys
import time

BIN = os.path.dirname(os.path.abspath(__file__))
EFFECT = os.environ["FAKE_EFFECT_FILE"]
VIOL = os.environ["FAKE_VIOLATIONS"]
MODE = os.environ.get("FAKE_SUPERVISOR_MODE", "timeout")
SVC = os.environ.get("WAKE_TEST_SERVICE", "palworld.service")


def violate(text):
    with open(VIOL, "a") as fh:
        fh.write(text + "\n")


argv = sys.argv[1:]
if argv != ["start", SVC]:
    violate("BAD_ARGV %r" % (argv,))
    sys.stderr.write("fake-supervisor: refusing %r\n" % (argv,))
    sys.exit(127)

fd_env = os.environ.get("PALWARDEN_LIFECYCLE_LOCK_FD", "")
try:
    fd_ok = os.fstat(int(fd_env)) is not None
except (ValueError, OSError):
    fd_ok = False

record = json.dumps({"pid": os.getpid(), "argv": argv, "mode": MODE,
                     "fd_ok": bool(fd_ok), "epoch_ms": int(time.time() * 1000)})
try:
    fd = os.open(EFFECT, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write(record + "\n")
except OSError as exc:
    if exc.errno == errno.EEXIST:
        violate("SECOND_START %s" % record)
    else:
        raise

if MODE == "ready":
    svstat = os.environ["FAKE_SVSTAT_FILE"]
    down = os.environ["FAKE_SVC_DOWN"]
    with open(svstat, "w") as fh:
        fh.write("up\n")
    try:
        os.unlink(down)
    except OSError:
        pass
    sys.exit(0)
if MODE == "noop":
    sys.exit(0)
if MODE != "timeout":
    violate("BAD_MODE %r" % (MODE,))
    sys.exit(127)
# Accepted start whose completion is never observed: outlive the fixture-
# shortened wait, then be killed by the REAL subprocess.run timeout path.
time.sleep(float(os.environ.get("FAKE_SUPERVISOR_HOLD_S", "30")))
sys.exit(0)
EOF
cat > "$WORK/bin/s6-svstat" <<EOF
#!/usr/bin/env bash
sf="\$FAKE_SVSTAT_FILE"
case "\$(cat "\$sf" 2>/dev/null)" in
  up)   echo "up (pid 4242 pgid 4242) 100 seconds"; exit 0 ;;
  starting) echo "up (no pid) 0 seconds"; exit 0 ;;
  down) echo "down: status 111, 100 seconds"; exit 1 ;;
  *)    echo "s6-svstat: unable: query failure" >&2; exit 127 ;;
esac
EOF
cat > "$WORK/bin/palworld-api" <<EOF
#!/usr/bin/env bash
# Owned REST recorder: fixed exit from api.code (default 2 = unconfigured).
code=\$(cat "\$FAKE_API_CODE_FILE" 2>/dev/null || echo 2)
[ "\$code" = 0 ] && echo '{"serverfps": 50}'
exit "\$code"
EOF
cat > "$WORK/bin/palworld-notify" <<EOF
#!/usr/bin/env bash
palworld_notify() { printf '%s|%s\n' "\$1" "\$2" >> "\$FAKE_NOTIFY_LOG"; }
EOF
chmod 700 "$WORK/bin/fake-supervisor" "$WORK/bin/s6-svstat" \
          "$WORK/bin/palworld-api" "$WORK/bin/palworld-notify"

# ---------------------------------------------------------------------------
# Fixture-only seam (T2/T3): patches ONLY palwarden_lifecycle's subprocess
# namespace reference inside the loaded lifecycle module — never the global
# subprocess module — and shortens the timeout ONLY for the exact fake-
# supervisor start argv carrying the production default timeout of 60.
# Activated ONLY when WAKE_TEST_TIMEOUT_SEAM=1 is supplied by the seam_env
# wrapper (T2/T3 producer children); controls and probes never set it.
# Anything disallowed fails closed into a violations file.
# ---------------------------------------------------------------------------
cat > "$WORK/inject/sitecustomize.py" <<'EOF'
import json
import os

if os.environ.get("WAKE_TEST_TIMEOUT_SEAM") == "1":
    import palwarden_lifecycle as _lc

    _REAL = _lc.subprocess                      # original, captured pre-patch
    _FAKE = os.environ["WAKE_TEST_FAKE_SUPERVISOR"]
    _SHORT = float(os.environ["WAKE_TEST_TIMEOUT_S"])
    _BINDIR = os.path.realpath(os.environ["WAKE_TEST_BIN_DIR"])
    _SVC = os.environ.get("WAKE_TEST_SERVICE", "palworld.service")
    _LOG = os.environ["WAKE_TEST_SEAM_LOG"]
    _VIOL = os.environ["WAKE_TEST_SEAM_VIOLATIONS"]
    _EFFECT = os.environ["WAKE_TEST_EFFECT_FILE"]

    def _line(path, text):
        with open(path, "a") as fh:
            fh.write(text + "\n")

    def _effect_complete(path):
        """True only when the effect file holds a COMPLETE valid record.

        Existence alone is not proof: the file is created O_EXCL before the
        JSON is flushed, so a partial or empty file must read as incomplete.
        """
        try:
            with open(path) as fh:
                rec = json.loads(fh.read())
        except (OSError, ValueError):
            return False
        return (isinstance(rec, dict)
                and rec.get("argv") == ["start", _SVC]
                and isinstance(rec.get("pid"), int) and rec["pid"] > 0
                and rec.get("fd_ok") is True)

    class _Proxy:
        """Delegating proxy scoped to the lifecycle module namespace."""

        def run(self, argv, **kw):
            a = list(argv)
            a0 = a[0] if a else ""
            allowed = (a0 in ("bash", "s6-svstat")
                       or (os.path.isabs(a0)
                           and os.path.realpath(a0).startswith(
                               _BINDIR + os.sep)))
            if not allowed:
                _line(_VIOL, "DISALLOWED %r" % (a,))
                raise AssertionError(
                    "seam: disallowed lifecycle subprocess argv %r" % (a,))
            if a0 == _FAKE and kw.get("timeout") == 60:
                if a == [_FAKE, "start", _SVC]:
                    kw["timeout"] = _SHORT
                    _line(_LOG, "FIRED %r 60->%s" % (a, _SHORT))
                    try:
                        return _REAL.run(argv, **kw)
                    except _REAL.TimeoutExpired:
                        # The intended RED precondition: the COMPLETE start
                        # effect record must already be durably written when
                        # the REAL TimeoutExpired is raised. Without it this
                        # is a setup race, not accepted-start ambiguity.
                        _line(_LOG, "EFFECT_RECORD_COMPLETE=%d"
                              % (1 if _effect_complete(_EFFECT) else 0))
                        raise
                _line(_VIOL, "FAKE_UNEXPECTED %r timeout=%r"
                      % (a, kw.get("timeout")))
            return _REAL.run(argv, **kw)

        def __getattr__(self, name):
            return getattr(_REAL, name)

    _lc.subprocess = _Proxy()
    _line(_LOG, "LOADED pid=%d" % os.getpid())
EOF

# ---------------------------------------------------------------------------
# Clean env. env -i with NO HOME (no user config/secret reads), TMPDIR
# forwarded into every descendant, PYTHONPYCACHEPREFIX keeps bytecode out of
# both the staged tree and the live repo, PALWARDEN_SYSTEMCTL_BIN is ALWAYS
# an absolute fixture path (never a bare "systemctl" host fallback).
# wake_env NEVER activates the timeout seam: controls, probes and T1 run
# unpatched. seam_env adds WAKE_TEST_TIMEOUT_SEAM=1 and is used ONLY for the
# intended T2/T3 producer children (RC2-PREP-02).
# ---------------------------------------------------------------------------
FAKE="$WORK/bin/fake-supervisor"
TIMEOUT_S="${RC2_TIMEOUT_S:-2}"
wake_env() { # env prefix; extra KEY=VAL args prepend
  env -i PATH="$WORK/bin:/usr/bin:/bin" TMPDIR="$WORK/tmp" \
    PYTHONPYCACHEPREFIX="$WORK/pycache" \
    PYTHONPATH="$WORK/inject:$STAGE/lib" \
    PALWARDEN_CONTAINER=1 \
    PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock" \
    PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/state" \
    PALWARDEN_S6_SVC_DIR="$WORK/svc" \
    PALWARDEN_OPS_FILE="$WORK/ops.env" \
    PALWORLD_KNOCK_COOLDOWN_FILE="$WORK/knock.cooldown" \
    PALWORLD_API_BIN="$WORK/bin/palworld-api" \
    PALWARDEN_NOTIFY_HELPER="$WORK/bin/palworld-notify" \
    PALWARDEN_SYSTEMCTL_BIN="$FAKE" \
    PALWARDEN_JOBS_DIR="$WORK/jobs" \
    PALWARDEN_SBIN_DIR="$STAGE/sbin" \
    PALWARDEN_JOBD_LOCK="$WORK/jobd.lock" \
    PALWARDEN_PARSER_BIN="$STAGE/bin/palworld-config-parser" \
    PALWARDEN_WAKE_READY_TIMEOUT_S=0 \
    PALWARDEN_WAKE_START_TIMEOUT_S=0 \
    PALWARDEN_WAKE_POLL_INTERVAL_S=0.05 \
    WAKE_TEST_FAKE_SUPERVISOR="$FAKE" \
    WAKE_TEST_TIMEOUT_S="$TIMEOUT_S" \
    WAKE_TEST_BIN_DIR="$WORK/bin" \
    WAKE_TEST_SERVICE="palworld.service" \
    WAKE_TEST_SEAM_LOG="$WORK/logs/seam.log" \
    WAKE_TEST_SEAM_VIOLATIONS="$WORK/logs/seam-violations.log" \
    WAKE_TEST_EFFECT_FILE="$WORK/effect/start-effect.json" \
    FAKE_EFFECT_FILE="$WORK/effect/start-effect.json" \
    FAKE_VIOLATIONS="$WORK/logs/fake-violations.log" \
    FAKE_SVSTAT_FILE="$WORK/svc/palworld-server/svstat" \
    FAKE_SVC_DOWN="$WORK/svc/palworld-server/down" \
    FAKE_API_CODE_FILE="$WORK/api.code" \
    FAKE_NOTIFY_LOG="$WORK/notify.log" \
    FAKE_SUPERVISOR_MODE="${FAKE_SUPERVISOR_MODE:-timeout}" \
    "$@"
}
seam_env() { # seam-activated prefix: T2/T3 producer children ONLY
  wake_env WAKE_TEST_TIMEOUT_SEAM=1 "$@"
}
# lc_env runs staged first-party code WITHOUT the seam (controls, probes).
lc_env() { wake_env PYTHONPATH="$STAGE/lib" "$@"; }

lc_env timeout -k 5 30 python3 -c 'import palwarden_lifecycle as lc; lc.ensure_state()' \
  || fail_setup "lifecycle ensure_state failed"

# ops config with a fake credential that must never surface.
PYTHONPATH="$STAGE/lib" \
timeout -k 5 30 python3 -c '
import sys
import palwarden_ops as ops
sys.stdout.write(ops.render({
    "IDLE_TIMEOUT": 0, "IDLE_CHECK_INTERVAL": 60,
    "KNOCK_ENABLED": True, "KNOCK_COOLDOWN": 600,
    "KNOCK_TOKEN": "RC2-FAKE-TOKEN-DO-NOT-LEAK"}))' \
  > "$WORK/ops.env.tmp" || fail_setup "ops fixture render failed"
mv -f "$WORK/ops.env.tmp" "$WORK/ops.env"

reset_world() {
  echo down > "$WORK/svc/palworld-server/svstat"
  touch "$WORK/svc/palworld-server/down"
  rm -rf "$WORK/effect" "$WORK/logs" "$WORK/notify.log" \
         "$WORK/knock.cooldown" "$WORK/api.code"
  mkdir -p "$WORK/effect" "$WORK/logs"
  lc_env timeout -k 5 30 python3 -c 'import palwarden_lifecycle as lc
try:
    st = lc.read_state()
except lc.LifecycleError:
    st = {"status": "idle"}
if st["status"] != "idle":
    lc.write_state("idle", force=True, rotate=True)
lc.ensure_state()' >/dev/null || fail_setup "state reset failed"
}

getv() { printf '%s\n' "$1" | awk -F= -v k="$2" \
  '$1==k {print substr($0, index($0, "=")+1); exit}'; }

# ---------------------------------------------------------------------------
# Evidence retention (RC2-PREP-05 + RC2-FIN-02): every case's raw
# stdout/stderr, effect, seam/fake logs, notify, cooldown, typed job/receipt
# records and owned-child custody are copied into the creation-owned
# $WORK/cases/<case>/ BEFORE the next reset_world and before EXIT cleanup,
# then SEALED (.sealed): a sealed record is never overwritten and never
# duplicated. On early exit the finalizer retains the CURRENT partial case
# through this same function (sealed=partial), so no path writes into an
# already-sealed directory. Retention failures are counted and reported
# separately (RETAIN-FAIL); they never mask primary assertions.
# RV-FIN-A01: RETAIN_FAILS is initialized to 0 BEFORE the EXIT trap was
# installed (single exit-finalization section above) and is deliberately NOT
# re-initialized here: a reset at this point could discard retain failures
# counted by an earlier finalizer pass.
# ---------------------------------------------------------------------------
retain_case() { # <case-name> <child-rc> [key=value ...]
  local c="$1" crc="$2" dst f pid gone tries
  shift 2
  dst="$WORK/cases/$c"
  if rc2_case_sealed "$c"; then
    echo "RETAIN-SKIP: $c already sealed (no overwrite, no duplicate)" >&2
    return 0
  fi
  if ! mkdir -p "$dst" 2>/dev/null; then
    echo "RETAIN-FAIL: $c: cannot create $dst" >&2
    RETAIN_FAILS=$((RETAIN_FAILS + 1))
    return 0
  fi
  for f in "$WORK/logs"/* "$WORK/effect"/* "$WORK/notify.log" \
           "$WORK/knock.cooldown" "$WORK/api.code" "$WORK/ops.env"; do
    [ -e "$f" ] || continue
    cp -- "$f" "$dst/" 2>/dev/null \
      || { echo "RETAIN-FAIL: $c: copy $f" >&2
           RETAIN_FAILS=$((RETAIN_FAILS + 1)); }
  done
  if [ -d "$WORK/jobs" ] && [ -n "$(find "$WORK/jobs" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    cp -r -- "$WORK/jobs" "$dst/jobs" 2>/dev/null \
      || { echo "RETAIN-FAIL: $c: copy jobs" >&2
           RETAIN_FAILS=$((RETAIN_FAILS + 1)); }
  fi
  if [ -d "$WORK/wake-state" ] && [ -n "$(find "$WORK/wake-state" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    cp -r -- "$WORK/wake-state" "$dst/wake-state" 2>/dev/null \
      || { echo "RETAIN-FAIL: $c: copy wake-state" >&2
           RETAIN_FAILS=$((RETAIN_FAILS + 1)); }
  fi
  # Owned-child custody: the fake-supervisor pid recorded in the effect must
  # be gone (the REAL subprocess.run timeout path killed AND waited it).
  pid=""
  gone="no-effect"
  if [ -f "$dst/start-effect.json" ]; then
    pid="$(timeout -k 2 10 python3 -c \
      'import json,sys; print(json.load(open(sys.argv[1])).get("pid",""))' \
      "$dst/start-effect.json" 2>/dev/null)" || pid=""
  fi
  if [ -n "$pid" ]; then
    gone=0
    tries=0
    while [ "$tries" -lt 100 ]; do
      if [ ! -e "/proc/$pid" ]; then gone=1; break; fi
      sleep 0.05
      tries=$((tries + 1))
    done
    if [ "$gone" != "1" ]; then
      echo "RETAIN-FAIL: $c: owned child pid $pid still live after 5s" >&2
      RETAIN_FAILS=$((RETAIN_FAILS + 1))
    fi
  fi
  echo "case=$c effect_pid=${pid:-none} child_gone=$gone" > "$dst/custody.txt" \
    || { echo "RETAIN-FAIL: $c: custody write" >&2
         RETAIN_FAILS=$((RETAIN_FAILS + 1)); }
  # immediate child status/done values (RC2-FIN-02)
  {
    echo "case=$c child_rc=$crc"
    local kv
    for kv in "$@"; do printf '%s\n' "$kv"; done
  } > "$dst/case-status.txt" \
    || { echo "RETAIN-FAIL: $c: case-status write" >&2
         RETAIN_FAILS=$((RETAIN_FAILS + 1)); }
  : > "$dst/.sealed" \
    || { echo "RETAIN-FAIL: $c: seal marker" >&2
         RETAIN_FAILS=$((RETAIN_FAILS + 1)); }
  if [ "$c" = "${CURRENT_CASE:-}" ]; then CURRENT_CASE=""; fi
}

# ---------------------------------------------------------------------------
# T1 driver: in-process producer truth through the REAL _start_service.
# ---------------------------------------------------------------------------
cat > "$WORK/t1_driver.py" <<'EOF'
"""T1: REAL start_if_down + REAL _start_service + REAL subprocess.run.

The subprocess proxy is installed on the lifecycle MODULE NAMESPACE only
(never the global subprocess module), the original is captured BEFORE any
patch, and restoration happens in a finally that cannot mask the primary
result. Prints name=ok / name=WRONG:detail lines; exits 0 iff all ok.
"""
import fcntl
import json
import os
import signal
import subprocess
import sys
import time

import palwarden_lifecycle as lc

STAGE_LIB = os.environ["STAGE_LIB"]
FAKE = os.environ["WAKE_TEST_FAKE_SUPERVISOR"]
SHORT = float(os.environ["WAKE_TEST_TIMEOUT_S"])
BINDIR = os.path.realpath(os.environ["WAKE_TEST_BIN_DIR"])
SVC = os.environ.get("WAKE_TEST_SERVICE", "palworld.service")
LOG = os.environ["WAKE_TEST_SEAM_LOG"]
VIOL = os.environ["WAKE_TEST_SEAM_VIOLATIONS"]
EFFECT = os.environ["WAKE_TEST_EFFECT_FILE"]
COOLDOWN = os.environ["PALWORLD_KNOCK_COOLDOWN_FILE"]
NOTIFY = os.environ["FAKE_NOTIFY_LOG"]
FAKE_VIOL = os.environ["FAKE_VIOLATIONS"]

RESULTS = []


def check(name, cond, detail=""):
    RESULTS.append((name, bool(cond)))
    print("%s=%s%s" % (name, "ok" if cond else "WRONG",
                       "" if cond else ":" + str(detail)[:200]), flush=True)


def _watchdog(signum, frame):
    print("t1.watchdog=WRONG:absolute deadline exceeded", flush=True)
    os._exit(97)


signal.signal(signal.SIGALRM, _watchdog)
signal.alarm(40)

if not lc.__file__.startswith(STAGE_LIB + os.sep):
    print("t1.staged_source=WRONG:%s" % lc.__file__, flush=True)
    sys.exit(96)
print("t1.staged_source=ok", flush=True)


def _line(path, text):
    with open(path, "a") as fh:
        fh.write(text + "\n")


def _effect_complete(path):
    """True only when the effect file holds a COMPLETE valid record.

    Existence alone is not proof: the file is created O_EXCL before the JSON
    is flushed, so a partial or empty file must read as incomplete.
    """
    try:
        with open(path) as fh:
            rec = json.loads(fh.read())
    except (OSError, ValueError):
        return False
    return (isinstance(rec, dict)
            and rec.get("argv") == ["start", SVC]
            and isinstance(rec.get("pid"), int) and rec["pid"] > 0
            and rec.get("fd_ok") is True)


REAL_SUBPROCESS = lc.subprocess          # captured BEFORE any patch


class Proxy:
    def __init__(self):
        self.fired = 0
        self.effect_at_raise = None

    def run(self, argv, **kw):
        a = list(argv)
        a0 = a[0] if a else ""
        allowed = (a0 in ("bash", "s6-svstat")
                   or (os.path.isabs(a0)
                       and os.path.realpath(a0).startswith(BINDIR + os.sep)))
        if not allowed:
            _line(VIOL, "DISALLOWED %r" % (a,))
            raise AssertionError("seam: disallowed argv %r" % (a,))
        if a0 == FAKE and kw.get("timeout") == 60:
            if a == [FAKE, "start", SVC]:
                kw["timeout"] = SHORT
                self.fired += 1
                _line(LOG, "FIRED %r 60->%s" % (a, SHORT))
                try:
                    return REAL_SUBPROCESS.run(argv, **kw)
                except REAL_SUBPROCESS.TimeoutExpired:
                    self.effect_at_raise = _effect_complete(EFFECT)
                    _line(LOG, "EFFECT_RECORD_COMPLETE=%d"
                          % (1 if self.effect_at_raise else 0))
                    raise
            _line(VIOL, "FAKE_UNEXPECTED %r timeout=%r" % (a, kw.get("timeout")))
        return REAL_SUBPROCESS.run(argv, **kw)

    def __getattr__(self, name):
        return getattr(REAL_SUBPROCESS, name)


proxy = Proxy()
fd = lc.acquire(timeout=0, owner_pid=os.getpid(), owner_comm="rc2-t1")
orig_flags = fcntl.fcntl(fd, fcntl.F_GETFD)
result = None
release_err = None
try:
    lc.subprocess = proxy
    result = lc.start_if_down(fd, reason="rc2-t1",
                              config={"KNOCK_COOLDOWN": 600})
finally:
    lc.subprocess = REAL_SUBPROCESS      # restore on EVERY path
# --- primary observations while the fd is still ours -------------------------
try:
    after_flags = fcntl.fcntl(fd, fcntl.F_GETFD)
    os.fstat(fd)
    fd_ok_after = True
except OSError:
    after_flags, fd_ok_after = -1, False

if result is not None:
    check("t1.code", result.get("code") == "failed_start_unconfirmed",
          "actual code=%r (RED expectation on pre-fix source: failed_start)"
          % result.get("code"))
    check("t1.status", result.get("status") == "error", result)
    check("t1.not_ready", result.get("readiness") not in
          ("healthy", "unverified") and result.get("status") != "started",
          result)
else:
    check("t1.code", False, "start_if_down never returned (crash)")
    check("t1.status", False, "no result")
    check("t1.not_ready", False, "no result")

# COMPLETE effect record committed BEFORE the TimeoutExpired was accepted
check("t1.effect_complete_at_timeout", proxy.effect_at_raise is True,
      "effect absent/incomplete when TimeoutExpired raised: SETUP failure, "
      "not RED")
effect = None
try:
    with open(EFFECT) as fh:
        effect = json.loads(fh.read())
except (OSError, ValueError) as exc:
    check("t1.effect", False, exc)
if effect is not None:
    # effect identity is printed on SUCCESS too (RC2-PREP-05)
    print("t1.effect_identity=pid=%s argv=%s fd_ok=%s epoch_ms=%s"
          % (effect.get("pid"), effect.get("argv"), effect.get("fd_ok"),
             effect.get("epoch_ms")), flush=True)
    check("t1.effect", effect.get("argv") == ["start", SVC]
          and effect.get("fd_ok") is True and effect.get("pid", 0) > 0,
          "fd_ok proves the REAL pass_fds/CLOEXEC handoff: %r" % effect)
    # exactly one start effect, no second-start violation
    check("t1.one_start", not os.path.exists(FAKE_VIOL),
          "fake-supervisor violations present")
    # bounded child termination/reap: subprocess.run killed AND waited the
    # directly-owned child; /proc/<pid> must be gone within 5s.
    pid = effect["pid"]
    deadline = time.monotonic() + 5.0
    gone = False
    while time.monotonic() < deadline:
        if not os.path.exists("/proc/%d" % pid):
            gone = True
            break
        time.sleep(0.05)
    check("t1.child_reaped", gone, "pid %s still present after 5s" % pid)

check("t1.seam_fired_once", proxy.fired == 1, "fired=%d" % proxy.fired)
check("t1.fd_flags_restored", after_flags == orig_flags,
      "before=%r after=%r" % (orig_flags, after_flags))
check("t1.fd_valid", fd_ok_after)
# lock still genuinely held under our ownership: a separate process is busy
busy = subprocess.run(
    [sys.executable, "-c",
     "import palwarden_lifecycle as lc\n"
     "fd = lc.acquire(timeout=0)\nlc.release(fd)\n"],
    capture_output=True, timeout=15)
check("t1.lock_still_held", busy.returncode != 0, busy.returncode)
try:
    lc.release(fd, owner_pid=os.getpid(), owner_comm="rc2-t1")
except lc.LifecycleError as exc:
    release_err = exc
check("t1.release", release_err is None, release_err)

# real persisted cooldown (actual write_cooldown storage, not a stub)
cd_ok = False
try:
    raw = open(COOLDOWN).read().strip()
    cd_ok = int(raw) > 0 and (os.stat(COOLDOWN).st_mode & 0o777) == 0o640
except (OSError, ValueError) as exc:
    cd_ok = exc
check("t1.cooldown_consumed", cd_ok is True, cd_ok)

try:
    with open(NOTIFY) as fh:
        lines = [ln for ln in fh if ln.startswith("wake|")]
except OSError:
    lines = []
check("t1.notify_once", len(lines) == 1, "notify lines=%d" % len(lines))

check("t1.no_seam_violations", not os.path.exists(VIOL), "violations file")

signal.alarm(0)
bad = sum(1 for _n, ok in RESULTS if not ok)
print("t1.done=%d" % bad, flush=True)
sys.exit(0 if bad == 0 else 1)
EOF

# ---------------------------------------------------------------------------
# T3 helpers: REAL WakeStore admission + probes.
# ---------------------------------------------------------------------------
cat > "$WORK/t3_admit.py" <<'EOF'
"""Admit one REAL wake intent (real clocks/boot identity, real job file).

Also reports the durable fence expiry so the caller can assert the 15s
production fence is still valid BEFORE dispatching jobd (an expired fence is
a setup condition, never the intended RED).
"""
import json
import os
import sys
import time

import palwarden_lifecycle as lc
import palwarden_wake_store as ws

store = ws.WakeStore(os.environ["WAKE_STATE_DIR"])
lc.ensure_state()
st = lc.read_state()
if st["status"] != "idle":
    lc.write_state("idle", force=True, rotate=True)
    st = lc.read_state()
d = store.admit(bot_label="rc2-bot", interaction_id=sys.argv[1],
                guild_id="10", user_id="20",
                interaction_epoch=int(time.time()),
                generation=st["generation"], lifecycle_status="idle")
job_id = None
fence_expires_at = None
if d["outcome"] == "accepted":
    conn = store._conn()
    try:
        row = ws._intent_row(conn, d["receipt"])
        job_id = row["job_id"]
        fence_expires_at = json.loads(row["fence_json"])["wake_expires_at"]
    finally:
        conn.close()
print(json.dumps({"outcome": d["outcome"], "code": d.get("code"),
                  "receipt": d.get("receipt"), "job_id": job_id,
                  "fence_expires_at": fence_expires_at}))
sys.exit(0 if d["outcome"] == "accepted" else 1)
EOF
cat > "$WORK/t3_probe.py" <<'EOF'
"""Probe the durable job + receipt state for one receipt."""
import json
import os
import pathlib
import sys

import palwarden_jobs as jobs
import palwarden_wake_store as ws

receipt, job_id = sys.argv[1], sys.argv[2]
store = ws.WakeStore(os.environ["WAKE_STATE_DIR"])
job = jobs.read_job(job_id) or {}
st = store.status_of(receipt) or {}
pub = store.public_receipt(receipt) or {}
conn = store._conn()
try:
    row = ws._intent_row(conn, receipt) or {}
finally:
    conn.close()
print(json.dumps({
    "job_state": job.get("state"), "job_exit": job.get("exit_code"),
    "diag": job.get("wake_diagnostic"), "output": job.get("output"),
    "rs": (job.get("wake_result") or {}).get("status"),
    "rc": (job.get("wake_result") or {}).get("code"),
    "phase": st.get("phase"),
    "sr": (st.get("result") or {}).get("status"),
    "sc": (st.get("result") or {}).get("code"),
    "pub_status": pub.get("status"), "pub_code": pub.get("code"),
    "outstanding": row.get("outstanding"),
    "job_files": len(list(pathlib.Path(
        os.environ["PALWARDEN_JOBS_DIR"]).glob("*.json")))}))
EOF

# ===========================================================================
# T1 — in-process producer truth (REAL subprocess timeout path)
# ===========================================================================
reset_world
CURRENT_CASE=t1
out="$(wake_env STAGE_LIB="$STAGE/lib" timeout -k 5 45 \
  python3 "$WORK/t1_driver.py" 2>&1)"; t1rc=$?
printf '%s\n' "$out" > "$WORK/logs/t1.out"
# done/exit consistency (RC2-PREP-04) + FULL failure correlation
# (RC2-FIN-03): the done counter must equal the ACTUAL set of WRONG markers,
# and every WRONG marker must be a check the parent asserts below. A real
# child failure absent from the parent's fixed field list can never pass
# silently, and rc/done agreement alone is never treated as sufficient.
done_line="$(printf '%s\n' "$out" | sed -n 's/^t1\.done=//p')"
wrong_names="$(printf '%s\n' "$out" | sed -n 's/^\([A-Za-z0-9_.-]\{1,\}\)=WRONG.*/\1/p')"
wrong_count=0
if [ -n "$wrong_names" ]; then
  wrong_count="$(printf '%s\n' "$wrong_names" | grep -c .)"
fi
if [ -z "$done_line" ]; then
  echo "$out" >&2
  fail_setup "T1 driver did not complete (rc=$t1rc): setup failure, not RED"
fi
case "$done_line" in
  ''|*[!0-9]*) fail_setup "T1 non-numeric done=$done_line (rc=$t1rc): setup, not RED" ;;
esac
if [ "$t1rc" -eq 0 ]; then
  require_setup "$done_line" "0" \
    "T1 done/exit consistency (rc=0 but done=$done_line)"
  [ "$wrong_count" -eq 0 ] \
    || fail_setup "T1 rc=0 but $wrong_count WRONG markers: inconsistent, not RED"
elif [ "$t1rc" -eq 1 ]; then
  [ "$done_line" -ge 1 ] \
    || fail_setup "T1 rc=1 but done=$done_line (inconsistent)"
else
  echo "$out" >&2
  fail_setup "T1 driver abnormal exit rc=$t1rc (done=$done_line): setup, not RED"
fi
[ "$done_line" -eq "$wrong_count" ] \
  || fail_setup "T1 done=$done_line disagrees with actual WRONG markers=$wrong_count: inconsistent child report (setup/transport), not RED"
# effect identity must be reported whenever the effect exists
if ! printf '%s\n' "$out" | grep -q '^t1\.effect_identity='; then
  echo "$out" >&2
  fail_setup "T1 effect identity never reported: setup failure, not RED"
fi
for c in t1.staged_source t1.code t1.status t1.not_ready \
         t1.effect_complete_at_timeout t1.effect t1.one_start t1.child_reaped \
         t1.seam_fired_once t1.fd_flags_restored t1.fd_valid \
         t1.lock_still_held t1.release t1.cooldown_consumed \
         t1.notify_once t1.no_seam_violations; do
  assert_eq "$(getv "$out" "$c")" "ok" "T1 $c ($out)"
done
# RC2-FIN-03: every ACTUAL child failure must be covered by the fixed field
# list above; a WRONG marker for any other check name fails the parent here
# (marker presence alone never yields a silent GREEN). The intended RED on
# pre-fix source (t1.code=WRONG) stays observable through the loop above.
T1_KNOWN_CHECKS=" t1.staged_source t1.code t1.status t1.not_ready t1.effect_complete_at_timeout t1.effect t1.one_start t1.child_reaped t1.seam_fired_once t1.fd_flags_restored t1.fd_valid t1.lock_still_held t1.release t1.cooldown_consumed t1.notify_once t1.no_seam_violations "
while IFS= read -r w; do
  [ -n "$w" ] || continue
  case "$T1_KNOWN_CHECKS" in
    *" $w "*) : ;;
    *) assert_eq "$w" "covered-by-fixed-field-list" \
         "T1 failing check '$w' is not asserted by the parent's fixed field list" ;;
  esac
done <<EOWRONG
$wrong_names
EOWRONG
retain_case t1 "$t1rc" "t1_done=$done_line" "t1_wrong_markers=$wrong_count"

# ===========================================================================
# T2 — REAL `palworld-knock wake --json` through the seam (seam_env ONLY)
# ===========================================================================
reset_world
CURRENT_CASE=t2
m_out="$WORK/logs/t2.out"; m_err="$WORK/logs/t2.err"
seam_env timeout -k 5 45 python3 "$STAGE/sbin/palworld-knock" wake --json \
  --reason rc2-t2 > "$m_out" 2> "$m_err"; t2rc=$?
require_setup "$t2rc" "1" "T2 machine rc (unknown AND failed both map to 1; anything else is setup)"
# seam activation prerequisites (RC2-PREP-02): the seam must have LOADED in
# the producer child and fired exactly once, or nothing was actually tested.
assert_file_exists "$WORK/logs/seam.log" "T2 seam log present"
assert_file_contains "$WORK/logs/seam.log" "LOADED pid=" \
  "T2 seam actually loaded in the producer child"
assert_eq "$(grep -c 'FIRED' "$WORK/logs/seam.log")" "1" "T2 seam fired once"
assert_file_contains "$WORK/logs/seam.log" "EFFECT_RECORD_COMPLETE=1" \
  "T2 COMPLETE effect record present at the REAL TimeoutExpired boundary"
probe="$(wake_env timeout -k 5 30 python3 -c '
import json, sys
import palwarden_wake as wake
lines = open(sys.argv[1]).read().splitlines()
if len(lines) != 1:
    print(json.dumps({"one_line": False})); raise SystemExit
obj = json.loads(lines[0])
print(json.dumps({"one_line": True, "valid": wake.validate_result(obj) is None,
                  "status": obj.get("status"), "code": obj.get("code")}))' \
  "$m_out")"
require_setup "$(printf '%s' "$probe" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["one_line"])')" "True" \
  "T2 exactly one machine result line ($m_out)"
require_setup "$(printf '%s' "$probe" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["valid"])')" "True" \
  "T2 result validates against the shared schema"
assert_eq "$(printf '%s' "$probe" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["status"])')" "unknown" \
  "T2 typed status (RED expectation pre-fix: failed)"
assert_eq "$(printf '%s' "$probe" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["code"])')" \
  "unknown_start_outcome" "T2 typed code (RED expectation pre-fix: failed_start)"
assert_file_exists "$WORK/effect/start-effect.json" "T2 start effect recorded"
eff_id="$(timeout -k 2 10 python3 -c \
  'import json,sys;r=json.load(open(sys.argv[1]));print("pid=%s argv=%s fd_ok=%s"%(r.get("pid"),r.get("argv"),r.get("fd_ok")))' \
  "$WORK/effect/start-effect.json" 2>/dev/null)" || eff_id=""
assert_ne "$eff_id" "" "T2 effect identity readable"
echo "T2 effect identity: $eff_id" >&2
assert_path_absent "$WORK/logs/seam-violations.log" "T2 no seam violations"
assert_path_absent "$WORK/logs/fake-violations.log" "T2 no fake violations"
assert_file_exists "$WORK/knock.cooldown" "T2 cooldown consumed"
assert_eq "$(grep -c '^wake|' "$WORK/notify.log" 2>/dev/null || true)" "1" \
  "T2 exactly one bounded failure notification"
# stderr oracles inspect ACTUAL captured bytes of a verified readable regular
# file (RC2-PREP-03): a missing stderr file can never silently pass.
{ [ -f "$m_err" ] && [ -r "$m_err" ]; } \
  || fail_setup "T2 stderr is not a readable regular file: $m_err"
assert_not_contains "$(cat "$m_err")" "Traceback" "T2 stderr free of tracebacks"
assert_not_contains "$(cat "$m_err")" "RC2-FAKE-TOKEN" \
  "T2 stderr free of the fake token"
# lock released cleanly afterwards: a fresh acquisition succeeds
lc_env timeout -k 5 30 python3 -c 'import palwarden_lifecycle as lc
fd = lc.acquire(timeout=0); lc.release(fd)' >/dev/null 2>&1
assert_eq "$?" "0" "T2 lifecycle lock released after the timeout"
retain_case t2 "$t2rc"

# ===========================================================================
# T3 — REAL WakeStore.admit -> REAL jobd --once -> receipt reconciliation
#      (seam_env ONLY for the producer passes; probes stay unpatched)
# ===========================================================================
reset_world
CURRENT_CASE=t3
admit="$(wake_env WAKE_STATE_DIR="$WORK/wake-state" \
  timeout -k 5 30 python3 "$WORK/t3_admit.py" 9000000000000000001 2>/dev/null)"; arc=$?
printf '%s\n' "$admit" > "$WORK/logs/t3.admit.json"
# typed admission preconditions ABORT before any consequential jobd run
# (RC2-PREP-04): assert_eq's logger does not exit, so setup gates use
# require_setup/fail_setup instead.
require_setup "$arc" "0" "T3 admission exit ($admit)"
require_setup "$(printf '%s' "$admit" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["outcome"])')" "accepted" \
  "T3 admission outcome ($admit)"
receipt="$(printf '%s' "$admit" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["receipt"])')"
job_id="$(printf '%s' "$admit" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["job_id"])')"
{ [ -n "$receipt" ] && [ -n "$job_id" ]; } \
  || fail_setup "T3 missing receipt/job_id ($admit)"
fence_exp="$(printf '%s' "$admit" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["fence_expires_at"])')"
[ -n "$fence_exp" ] || fail_setup "T3 admitted fence identity missing"
now="$(date +%s)"
[ "$now" -lt "$((fence_exp - 5))" ] \
  || fail_setup "T3 15s production fence within 5s of expiry before dispatch: setup, not RED"
pre="$(wake_env WAKE_STATE_DIR="$WORK/wake-state" \
  timeout -k 5 30 python3 "$WORK/t3_probe.py" "$receipt" "$job_id")"
printf '%s\n' "$pre" > "$WORK/logs/t3.pre.json"
require_setup "$(printf '%s' "$pre" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["pub_status"])')" "processing" \
  "T3 receipt outstanding/processing before execution ($pre)"
require_setup "$(printf '%s' "$pre" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["outstanding"])')" "1" \
  "T3 intent slot held before execution ($pre)"
seam_env timeout -k 5 60 python3 "$STAGE/sbin/palwarden-jobd" --once \
  > "$WORK/logs/jobd.out" 2> "$WORK/logs/jobd.err"; jobdrc=$?
# seam activation prerequisites in the producer chain (RC2-PREP-02)
assert_file_exists "$WORK/logs/seam.log" "T3 seam log present"
assert_file_contains "$WORK/logs/seam.log" "LOADED pid=" \
  "T3 seam actually loaded in a producer child"
assert_file_exists "$WORK/effect/start-effect.json" "T3 start effect recorded"
assert_eq "$(grep -c 'FIRED' "$WORK/logs/seam.log")" "1" "T3 seam fired once"
assert_file_contains "$WORK/logs/seam.log" "EFFECT_RECORD_COMPLETE=1" \
  "T3 COMPLETE effect record present at the REAL TimeoutExpired boundary"
post="$(wake_env WAKE_STATE_DIR="$WORK/wake-state" \
  timeout -k 5 30 python3 "$WORK/t3_probe.py" "$receipt" "$job_id")"
printf '%s\n' "$post" > "$WORK/logs/t3.post.json"
fields() { printf '%s' "$post" | timeout -k 2 10 python3 -c \
  'import json,sys; d=json.load(sys.stdin); print(" ".join(str(d[k]) for k in sys.argv[1:]))' "$@"; }
# A fence refusal at start time is a setup/expiry condition, never the
# intended unknown-result RED.
require_setup "$(fields diag)" "wake_ok" \
  "T3 jobd start precondition (fence/setup refusal: $(fields diag))"
# The terminal job STATE stays the ordinary failed/1 (transport completion);
# the typed wake_result is the START outcome and must read unknown.
assert_eq "$(fields rs rc)" "unknown unknown_start_outcome" \
  "T3 persisted typed result (RED expectation pre-fix: failed failed_start)"
assert_eq "$(fields job_state job_exit diag)" "failed 1 wake_ok" \
  "T3 job transport state coexists with the unknown start outcome"
assert_eq "$(fields phase sr sc)" "resolved unknown unknown_start_outcome" \
  "T3 receipt resolves to the validated unknown evidence"
assert_eq "$(fields pub_status pub_code)" "unknown unknown_start_outcome" \
  "T3 public receipt is unknown, never ready and never a definitive failed"
assert_eq "$(fields outstanding)" "0" \
  "T3 validated terminal UNKNOWN resolves the slot like any terminal evidence"
assert_file_exists "$WORK/knock.cooldown" "T3 cooldown consumed (never refunded)"
# stderr oracle on actual bytes for the producer chain too (RC2-PREP-03)
{ [ -f "$WORK/logs/jobd.err" ] && [ -r "$WORK/logs/jobd.err" ]; } \
  || fail_setup "T3 jobd stderr is not a readable regular file"
assert_not_contains "$(cat "$WORK/logs/jobd.err")" "Traceback" \
  "T3 jobd stderr free of tracebacks"
assert_not_contains "$(cat "$WORK/logs/jobd.err")" "RC2-FAKE-TOKEN" \
  "T3 jobd stderr free of the fake token"
# no resend / recovery replacement: a second pass starts nothing and adds no job
seam_env timeout -k 5 60 python3 "$STAGE/sbin/palwarden-jobd" --once \
  > "$WORK/logs/jobd2.out" 2> "$WORK/logs/jobd2.err"; jobd2rc=$?
post2="$(wake_env WAKE_STATE_DIR="$WORK/wake-state" \
  timeout -k 5 30 python3 "$WORK/t3_probe.py" "$receipt" "$job_id")"
printf '%s\n' "$post2" > "$WORK/logs/t3.post2.json"
assert_eq "$(printf '%s' "$post2" | timeout -k 2 10 python3 -c \
  'import json,sys; print(json.load(sys.stdin)["job_files"])')" "1" \
  "T3 no replacement job was created"
assert_eq "$(fields rs rc)" "$(printf '%s' "$post2" | timeout -k 2 10 python3 -c \
  'import json,sys; d=json.load(sys.stdin); print(d["rs"], d["rc"])')" \
  "T3 second jobd pass did not alter the typed outcome"
assert_eq "$(grep -c . "$WORK/effect/start-effect.json" 2>/dev/null || true)" "1" \
  "T3 exactly one start effect total"
assert_path_absent "$WORK/logs/fake-violations.log" "T3 no second start"
retain_case t3 "$arc" "admit_rc=$arc" "jobd_rc=$jobdrc" "jobd2_rc=$jobd2rc"

# ===========================================================================
# C1 — definite missing OWN executable: pre-exec failure stays failed
#      (control: NO seam — wake_env only)
# ===========================================================================
reset_world
CURRENT_CASE=c1
c1_out="$WORK/logs/c1.out"
wake_env PALWARDEN_SYSTEMCTL_BIN="$WORK/bin/absent-supervisor" \
  timeout -k 5 30 python3 "$STAGE/sbin/palworld-knock" wake --json \
  --reason rc2-c1 > "$c1_out" 2> "$WORK/logs/c1.err"; c1rc=$?
assert_eq "$c1rc" "1" "C1 missing executable rc"
assert_eq "$(timeout -k 2 10 python3 -c \
  'import json,sys; o=json.loads(open(sys.argv[1]).read().strip()); print(o["status"], o["code"])' \
  "$c1_out")" "failed failed_start" \
  "C1 definite pre-exec failure is failed/failed_start, never unknown"
assert_path_absent "$WORK/effect/start-effect.json" "C1 no start effect"
assert_file_exists "$WORK/knock.cooldown" \
  "C1 persist-before-start cooldown still consumed (no refund)"
retain_case c1 "$c1rc"

# ===========================================================================
# C2 — post-success-unconfirmed control stays unknown (NO seam)
# ===========================================================================
reset_world
CURRENT_CASE=c2
c2_out="$WORK/logs/c2.out"
wake_env FAKE_SUPERVISOR_MODE=noop timeout -k 5 30 \
  python3 "$STAGE/sbin/palworld-knock" wake --json --reason rc2-c2 \
  > "$c2_out" 2> "$WORK/logs/c2.err"; c2rc=$?
assert_eq "$c2rc" "1" "C2 unconfirmed rc"
assert_eq "$(timeout -k 2 10 python3 -c \
  'import json,sys; o=json.loads(open(sys.argv[1]).read().strip()); print(o["status"], o["code"])' \
  "$c2_out")" "unknown unknown_start_outcome" \
  "C2 previously unconfirmed successful supervisor path stays unknown"
retain_case c2 "$c2rc"

# ===========================================================================
# C3 — ordinary ready + cooldown controls unaffected (NO seam)
# ===========================================================================
reset_world
CURRENT_CASE=c3
echo 0 > "$WORK/api.code"
c3_out="$WORK/logs/c3.out"
wake_env FAKE_SUPERVISOR_MODE=ready timeout -k 5 30 \
  python3 "$STAGE/sbin/palworld-knock" wake --json --reason rc2-c3 \
  > "$c3_out" 2> "$WORK/logs/c3.err"; c3rc=$?
assert_eq "$c3rc" "0" "C3 ready rc"
assert_eq "$(timeout -k 2 10 python3 -c \
  'import json,sys; o=json.loads(open(sys.argv[1]).read().strip()); print(o["status"], o["code"])' \
  "$c3_out")" "ready start_ready" "C3 ordinary ready path"
# Bring the observed service back down WITHOUT touching the consumed
# cooldown: otherwise the second knock would truthfully report
# already-running before it ever reaches the cooldown check.
echo down > "$WORK/svc/palworld-server/svstat"
touch "$WORK/svc/palworld-server/down"
c3b_out="$WORK/logs/c3b.out"
wake_env timeout -k 5 30 python3 "$STAGE/sbin/palworld-knock" wake --json \
  --reason rc2-c3b > "$c3b_out" 2> "$WORK/logs/c3b.err"; c3brc=$?
assert_eq "$c3brc" "0" "C3 cooldown rc"
assert_eq "$(timeout -k 2 10 python3 -c \
  'import json,sys; o=json.loads(open(sys.argv[1]).read().strip()); print(o["status"], o["code"])' \
  "$c3b_out")" "cooldown cooldown" "C3 consumed cooldown is honoured"
retain_case c3 "$c3rc" "c3b_rc=$c3brc"

# ---------------------------------------------------------------------------
# Optional durable export (RC2-PREP-05 + RC2-FIN-01) is performed by the
# single exit finalizer BEFORE cleanup, on EVERY trappable exit (normal
# completion, setup refusal, cancellation) — not only at this normal tail.
# Ordinary public-unit execution still needs no RC2_EVIDENCE_DIR or any
# .hermes/env prerequisite: records live in the temporary WORK tree.
# ---------------------------------------------------------------------------
assert_eq "$RETAIN_FAILS" "0" \
  "evidence retention complete (harness condition, not the intended RED)"

assert_report
