#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# RC3 proposed regression (revision1): the wake-api service run guard must
# accept the EXACT true spellings the container entrypoint already accepts
# (1|true|yes|on), not only the literal "true".
#
# revision1 (coordinator audit RC3-PREP-01/02/03):
#   * cleanup custody is the saved creation identity (dev/inode/owner/type/
#     mode), re-checked before removal; an identity mismatch refuses cleanup
#     and preserves the path (never chmod/delete a substituted path). ONE
#     EXIT finalizer; INT/TERM exit explicitly 130/143; a secondary
#     export/cleanup failure after primary 0 exits 98, never success.
#   * the optional durable export runs INSIDE the EXIT finalizer BEFORE
#     creation-owned cleanup, so setup failures and set-e exits after cases
#     begin still retain raw records; the evidence parent is validated
#     (absolute, non-symlink, owner, private 0700, distinct from WORK) and a
#     fresh no-overwrite run dir is created before any case effect; a failed
#     export retains WORK as the last owned copy with its identity reported.
#     Genuine limits: no trap runs under SIGKILL/power loss.
#   * matrix completed: external mode for every accepted false spelling and
#     unset; MODE-unset default controls (actual assignment defaults to
#     embedded); direct-service bypass for every false spelling, empty,
#     unset and representative invalids; zero REJECT asserted across ALL
#     cases; recorder files validated regular/readable/non-symlink against
#     exact per-recorder line grammar in the parent (not in a command
#     substitution).
#
# Method (HOST/STUB boundary proof only — no s6, no Docker, no privileges,
# no daemon, no listeners, no network):
#   * extract the ACTUAL entrypoint MODE assignment, log function,
#     mode-validation case and wake-boolean + embedded-guard block by unique
#     complete-line anchors; refuse (96) on missing/ambiguous/unbounded
#     extraction; bash -n the generated driver BEFORE any execution;
#   * run that actual parser in clean /bin/bash --noprofile --norc with the
#     RAW PALWARDEN_WAKE_ENABLED value/unsetness preserved (never canonical-
#     ized), and only on an embedded+enabled parser decision exec the ACTUAL
#     docker/s6-rc.d/wake-api/run;
#   * dedicated creation-owned PATH stubs: setpriv validates the EXACT fixed
#     argv (--reuid steam --regid steam --init-groups env HOME=/home/steam
#     /usr/local/sbin/palwarden-waked) plus PALWORLD_GROUP=wake-connect,
#     records intent and exits 0 WITHOUT execing anything or changing
#     privileges; sleep accepts only "infinity", records idle, returns.
#     Children see PATH=$WORK/bin only, so stubs cannot fall through.
#
# Intended RED on current (pre-fix) source: embedded + 1/yes/on — accepted
# by the actual entrypoint parser — idles in the run script instead of
# launching the daemon (effects=0, idles=1): exactly 6 failing assertions.
# Literal "true" and every disabled/external/invalid/default-mode/
# direct-bypass control pass before and after the fix.
#
# Optional env: WAKE_ALIAS_SOURCE_ROOT (archive execution; source hashes are
# recorded in $WORK/source-witness.txt), WAKE_ALIAS_EVIDENCE_DIR (caller-
# owned durable parent; raw records exported by the EXIT finalizer).
set -euo pipefail
umask 077

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${WAKE_ALIAS_SOURCE_ROOT:-$DIR/../..}"
EP="$ROOT/docker/entrypoint.sh"
RUN="$ROOT/docker/s6-rc.d/wake-api/run"
TIMEOUT="/usr/bin/timeout"
DIRECT_RUN=0

# Outer watchdog: re-exec once under a hard bound; every child is also
# individually bounded, so no descendant can outlive the run.
if [ -z "${WAKE_ALIAS_WATCHDOG:-}" ]; then
  [ -x "$TIMEOUT" ] || { echo "missing $TIMEOUT" >&2; exit 96; }
  exec "$TIMEOUT" 120 env WAKE_ALIAS_WATCHDOG=1 /bin/bash --noprofile --norc "$0" "$@"
fi

# Every finalizer-consumed variable is initialized BEFORE the trap is
# installed; custody is the saved creation identity, not a boolean.
WORK=""
WORK_DEV=""
WORK_INODE=""
WORK_UID=""
WORK_TYPE=""
WORK_MODE=""
EVID_DEST=""
root_identity_ok() {
  local dev inode uid type mode
  [ -n "$WORK" ] && [ -n "$WORK_INODE" ] || return 1
  { dev="$(stat -c %d "$WORK" 2>/dev/null)" && inode="$(stat -c %i "$WORK" 2>/dev/null)" \
    && uid="$(stat -c %u "$WORK" 2>/dev/null)" && type="$(stat -c %F "$WORK" 2>/dev/null)" \
    && mode="$(stat -c %a "$WORK" 2>/dev/null)"; } || return 1
  [ "$dev" = "$WORK_DEV" ] && [ "$inode" = "$WORK_INODE" ] && [ "$uid" = "$WORK_UID" ] \
    && [ "$type" = "$WORK_TYPE" ] && [ "$mode" = "$WORK_MODE" ]
}
finalize() {
  local rc=$? secondary=0 export_failed=0
  if [ -n "$EVID_DEST" ] && [ -n "$WORK" ] && [ -d "$WORK" ]; then
    if ! cp -a "$WORK"/. "$EVID_DEST"/; then
      secondary=1
      export_failed=1
      printf 'EXPORT FAILED; last owned copy retained: %s (dev=%s inode=%s uid=%s)\n' \
        "$WORK" "$WORK_DEV" "$WORK_INODE" "$WORK_UID" >&2
    fi
  fi
  if [ -n "$WORK" ] && [ "$export_failed" -eq 0 ]; then
    if root_identity_ok; then
      rm -rf -- "$WORK" || { secondary=1; printf 'CLEANUP FAILED: %s\n' "$WORK" >&2; }
    else
      secondary=1
      printf 'CLEANUP REFUSED (identity unverified/mismatch); path preserved: %s\n' "$WORK" >&2
    fi
  fi
  if [ "$rc" -eq 0 ] && [ "$secondary" -ne 0 ]; then rc=98; fi
  exit "$rc"
}
trap finalize EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
fail_setup() { printf 'SETUP FAILURE: %s\n' "$*" >&2; exit 96; }

[ -f "$ROOT/tests/lib/assert.sh" ] || fail_setup "missing $ROOT/tests/lib/assert.sh"
# shellcheck source=/dev/null
source "$ROOT/tests/lib/assert.sh"
{ [ -f "$EP" ] && [ -f "$RUN" ]; } || fail_setup "missing source: $EP or $RUN"

# Creation safety: managed caller TMPDIR, fresh private 0700 root, verified
# identity captured for the finalizer; cleanup only ever removes a root whose
# live identity still matches this creation witness.
RUN_TMP="${TMPDIR:-/tmp}"
{ [ -d "$RUN_TMP" ] && [ ! -L "$RUN_TMP" ] && [ -w "$RUN_TMP" ] && [ -x "$RUN_TMP" ]; } \
  || fail_setup "caller TMPDIR unusable: $RUN_TMP"
WORK="$(mktemp -d "$RUN_TMP/wake-alias.XXXXXXXX")" || fail_setup "mktemp failed"
{ [ -d "$WORK" ] && [ ! -L "$WORK" ] && [ "$(stat -c %u "$WORK")" = "$(id -u)" ] \
  && [ "$(stat -c %F "$WORK")" = directory ] && [ "$(stat -c %a "$WORK")" = 700 ]; } \
  || fail_setup "root identity/mode unverified: $WORK"
WORK_DEV="$(stat -c %d "$WORK")"
WORK_INODE="$(stat -c %i "$WORK")"
WORK_UID="$(stat -c %u "$WORK")"
WORK_TYPE="$(stat -c %F "$WORK")"
WORK_MODE="$(stat -c %a "$WORK")"
mkdir "$WORK/bin"
sha256sum "$EP" "$RUN" > "$WORK/source-witness.txt" || fail_setup "witness failed"

# Optional durable evidence: parent validated BEFORE any case effect and a
# fresh no-overwrite run dir created now; the EXIT finalizer does the export.
if [ -n "${WAKE_ALIAS_EVIDENCE_DIR:-}" ]; then
  case "$WAKE_ALIAS_EVIDENCE_DIR" in
    /*) ;; *) fail_setup "evidence parent must be absolute: $WAKE_ALIAS_EVIDENCE_DIR" ;;
  esac
  { [ -d "$WAKE_ALIAS_EVIDENCE_DIR" ] && [ ! -L "$WAKE_ALIAS_EVIDENCE_DIR" ] \
    && [ "$(stat -c %u "$WAKE_ALIAS_EVIDENCE_DIR")" = "$(id -u)" ] \
    && [ "$(stat -c %a "$WAKE_ALIAS_EVIDENCE_DIR")" = 700 ]; } \
    || fail_setup "evidence parent not a private 0700 owner dir: $WAKE_ALIAS_EVIDENCE_DIR"
  EVID_PARENT="$(cd "$WAKE_ALIAS_EVIDENCE_DIR" && pwd -P)"
  [ "$EVID_PARENT" != "$(cd "$WORK" && pwd -P)" ] || fail_setup "evidence parent is the scratch root"
  EVID_DEST="$EVID_PARENT/run-$$-$(date +%s)"
  [ ! -e "$EVID_DEST" ] || fail_setup "evidence run dir exists: $EVID_DEST"
  mkdir "$EVID_DEST" || fail_setup "evidence run dir create failed"
fi

# --- extraction of the ACTUAL entrypoint blocks (no hand-written parser) ---
# Anchors are literal source lines, never expanded here (SC2016 intentional).
# shellcheck disable=SC2016
A_MODE='MODE="${PALWARDEN_MODE:-embedded}"'
A_LOG="log() { printf '[palwarden] %s\\n' \"\$*\"; }"
# shellcheck disable=SC2016
A_MCASE='case "$MODE" in'
A_WAKE='WAKE_ENABLED=false'
for a in "$A_MODE" "$A_LOG" "$A_MCASE" "$A_WAKE"; do
  [ "$(grep -cF -x -- "$a" "$EP")" = 1 ] || fail_setup "anchor not unique: $a"
done
extract() { # <start-line> <end-regex> -> stdout; first end after start
  awk -v s="$1" -v e="$2" '$0==s{f=1} f{print} f&&$0~e{exit}' "$EP"
}
M_BLOCK="$(extract "$A_MCASE" '^esac$')"
W_BLOCK="$(extract "$A_WAKE" '^fi$')"
{ [ -n "$M_BLOCK" ] && [ -n "$W_BLOCK" ]; } || fail_setup "empty extraction"
M_LINES="$(printf '%s\n' "$M_BLOCK" | wc -l)"
W_LINES="$(printf '%s\n' "$W_BLOCK" | wc -l)"
{ [ "$M_LINES" -ge 3 ] && [ "$M_LINES" -le 12 ]; } || fail_setup "mode block unbounded"
{ [ "$W_LINES" -ge 6 ] && [ "$W_LINES" -le 20 ]; } || fail_setup "wake block unbounded"
case "$M_BLOCK" in *'embedded|external)'*'exit 64'*) ;; *) fail_setup "mode block truncated" ;; esac
case "$W_BLOCK" in *'1|true|yes|on)'*'requires PALWARDEN_MODE=embedded'*) ;; *) fail_setup "wake block truncated" ;; esac
printf '%s\n' "$W_BLOCK" | tail -n 1 | grep -qx 'fi' || fail_setup "wake block end"

DRIVER="$WORK/driver.sh"
{
  printf 'set -u\n'
  printf '%s\n' "$A_MODE" "$A_LOG"
  printf '%s\n' "$M_BLOCK" "$W_BLOCK"
  # shellcheck disable=SC2016  # emitted driver code, expanded when driver runs
  printf '%s\n' 'printf "PARSER mode=%s wake=%s\n" "$MODE" "$WAKE_ENABLED"'
  # shellcheck disable=SC2016
  printf '%s\n' 'if [ "$WAKE_ENABLED" = true ] && [ "$MODE" = embedded ]; then'
  printf '  exec /bin/bash --noprofile --norc "%s"\n' "$RUN"
  printf 'fi\n'
} > "$DRIVER"
bash -n "$DRIVER" || fail_setup "driver syntax"

# --- dedicated rejecting recorders (never exec argv, never change privilege) ---
cat > "$WORK/bin/setpriv" <<'STUB'
#!/bin/bash
if [ $# -eq 8 ] && [ "$1" = "--reuid" ] && [ "$2" = "steam" ] && [ "$3" = "--regid" ] \
   && [ "$4" = "steam" ] && [ "$5" = "--init-groups" ] && [ "$6" = "env" ] \
   && [ "$7" = "HOME=/home/steam" ] && [ "$8" = "/usr/local/sbin/palwarden-waked" ] \
   && [ "${PALWORLD_GROUP:-}" = "wake-connect" ]; then
  printf 'EFFECT %s\n' "$*" >> "$WAKE_ALIAS_EFFECTS"
  exit 0
fi
printf 'REJECT setpriv %s\n' "$*" >> "$WAKE_ALIAS_EFFECTS"
exit 97
STUB
cat > "$WORK/bin/sleep" <<'STUB'
#!/bin/bash
if [ $# -eq 1 ] && [ "$1" = "infinity" ]; then
  printf 'IDLE\n' >> "$WAKE_ALIAS_IDLES"
  exit 0
fi
printf 'REJECT sleep %s\n' "$*" >> "$WAKE_ALIAS_IDLES"
exit 97
STUB
chmod 700 "$WORK/bin/setpriv" "$WORK/bin/sleep"

# Exact per-recorder line grammar (validated in the PARENT, not in a
# command substitution; arbitrary prefix text is refused as malformed).
RE_EFFECT='^(EFFECT --reuid steam --regid steam --init-groups env HOME=/home/steam /usr/local/sbin/palwarden-waked|REJECT setpriv.*)$'
RE_IDLE='^(IDLE|REJECT sleep.*)$'
validate_recorder() { # <file> <grammar-regex>
  { [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ]; } || fail_setup "recorder not regular/readable: $1"
  if grep -qvE "$2" "$1"; then fail_setup "recorder line grammar violated: $1"; fi
}

# --- per-case child: clean env, raw value/unsetness preserved, bounded ---
run_case() { # <name> <mode-spec|__UNSET__> <wake-spec|__UNSET__>
  local name="$1" mode="$2" wake="$3" rc=0
  { : > "$WORK/$name.effects" && : > "$WORK/$name.idles"; } || fail_setup "recorder init $name"
  local -a E=(env -i "TMPDIR=$RUN_TMP" "PATH=$WORK/bin" \
    "WAKE_ALIAS_EFFECTS=$WORK/$name.effects" "WAKE_ALIAS_IDLES=$WORK/$name.idles")
  [ "$mode" = "__UNSET__" ] || E+=("PALWARDEN_MODE=$mode")
  [ "$wake" = "__UNSET__" ] || E+=("PALWARDEN_WAKE_ENABLED=$wake")
  if [ "$DIRECT_RUN" = 1 ]; then
    E+=("$TIMEOUT" 10 /bin/bash --noprofile --norc "$RUN")
  else
    E+=("$TIMEOUT" 10 /bin/bash --noprofile --norc "$DRIVER")
  fi
  "${E[@]}" > "$WORK/$name.out" 2> "$WORK/$name.err" || rc=$?
  printf '%s\n' "$rc" > "$WORK/$name.rc"
  validate_recorder "$WORK/$name.effects" "$RE_EFFECT"
  validate_recorder "$WORK/$name.idles" "$RE_IDLE"
}
rec_count() { # <name> <EFFECT|IDLE|REJECT> — exact sum over both recorders
  grep -c "^$2" "$WORK/$1.effects" "$WORK/$1.idles" \
    | awk -F: '{s+=$2} END {print s+0}'
}
case_rc() { cat "$WORK/$1.rc"; }
case_out() { cat "$WORK/$1.out"; }
case_err() { cat "$WORK/$1.err"; }

# --- embedded + every actual true spelling: exactly one launch, zero idle ---
for v in 1 true yes on; do
  run_case "t_$v" embedded "$v"
  assert_eq "$(case_rc "t_$v")" 0 "parser rc for true alias '$v'"
  assert_contains "$(case_out "t_$v")" "wake=true" "parser decision for '$v'"
  assert_eq "$(rec_count "t_$v" REJECT)" 0 "no rejected argv for '$v'"
  assert_eq "$(rec_count "t_$v" EFFECT)" 1 "launch count for '$v'"
  assert_eq "$(rec_count "t_$v" IDLE)" 0 "idle count for '$v'"
done
# --- embedded + every actual false spelling / empty / unset: zero launch ---
for v in 0 false no off ""; do
  run_case "f_$v" embedded "$v"
  assert_eq "$(case_rc "f_$v")" 0 "parser rc for false value '$v'"
  assert_contains "$(case_out "f_$v")" "wake=false" "parser decision for '$v'"
  assert_eq "$(rec_count "f_$v" EFFECT)" 0 "launch count for '$v'"
  assert_eq "$(rec_count "f_$v" IDLE)" 0 "idle count for '$v'"
done
run_case f_unset embedded __UNSET__
assert_eq "$(case_rc f_unset)" 0 "parser rc unset"
assert_eq "$(rec_count f_unset EFFECT)" 0 "launch count unset"
assert_eq "$(rec_count f_unset IDLE)" 0 "idle count unset"
# --- external + every accepted false spelling / empty / unset: accepted,
# zero launch AND zero idle (service not enabled; parser-only flow) ---
for v in 0 false no off ""; do
  run_case "xf_$v" external "$v"
  assert_eq "$(case_rc "xf_$v")" 0 "external false rc '$v'"
  assert_contains "$(case_out "xf_$v")" "wake=false" "external decision '$v'"
  assert_eq "$(rec_count "xf_$v" EFFECT)" 0 "external false no launch '$v'"
  assert_eq "$(rec_count "xf_$v" IDLE)" 0 "external false no idle '$v'"
done
run_case xf_unset external __UNSET__
assert_eq "$(case_rc xf_unset)" 0 "external unset rc"
assert_eq "$(rec_count xf_unset EFFECT)" 0 "external unset no launch"
assert_eq "$(rec_count xf_unset IDLE)" 0 "external unset no idle"
# --- MODE unset: the actual assignment defaults to embedded (enabled
# literal-true launches through the default; disabled never launches) ---
run_case def_on __UNSET__ true
assert_eq "$(case_rc def_on)" 0 "default-mode enabled rc"
assert_contains "$(case_out def_on)" "mode=embedded" "MODE assignment defaults to embedded"
assert_eq "$(rec_count def_on EFFECT)" 1 "default-mode enabled launches"
assert_eq "$(rec_count def_on IDLE)" 0 "default-mode enabled no idle"
run_case def_off __UNSET__ false
assert_eq "$(case_rc def_off)" 0 "default-mode disabled rc"
assert_contains "$(case_out def_off)" "mode=embedded" "default-mode decision line"
assert_eq "$(rec_count def_off EFFECT)" 0 "default-mode disabled no launch"
assert_eq "$(rec_count def_off IDLE)" 0 "default-mode disabled no idle"
# --- case-sensitive invalids (uppercase/whitespace/junk): refuse 64, no effect ---
for v in True TRUE Yes ON " true" "true " "1 " "1x" "01" "ye s"; do
  run_case "i_$v" embedded "$v"
  assert_eq "$(case_rc "i_$v")" 64 "refusal rc for invalid '$v'"
  assert_contains "$(case_err "i_$v")" "must be a boolean" "refusal msg for '$v'"
  assert_eq "$(rec_count "i_$v" EFFECT)" 0 "no launch for invalid '$v'"
  assert_eq "$(rec_count "i_$v" IDLE)" 0 "no idle for invalid '$v'"
done
# --- external + enabled: parser refuses 64 before any service effect ---
for v in true 1 yes on; do
  run_case "x_$v" external "$v"
  assert_eq "$(case_rc "x_$v")" 64 "external refusal rc for '$v'"
  assert_contains "$(case_err "x_$v")" "requires PALWARDEN_MODE=embedded" "external refusal msg '$v'"
  assert_eq "$(rec_count "x_$v" EFFECT)" 0 "external no launch '$v'"
done
run_case x_bad external True
assert_eq "$(case_rc x_bad)" 64 "external invalid wake refuses"
assert_contains "$(case_err x_bad)" "must be a boolean" "external invalid wake msg"
run_case x_false external false
assert_eq "$(case_rc x_false)" 0 "external false accepted"
assert_eq "$(rec_count x_false EFFECT)" 0 "external false no launch"
# --- invalid MODE refuses 64 at the mode case, before wake parsing ---
for v in Embedded both " external"; do
  run_case "m_$v" "$v" true
  assert_eq "$(case_rc "m_$v")" 64 "mode refusal rc '$v'"
  assert_contains "$(case_err "m_$v")" "Unknown PALWARDEN_MODE" "mode refusal msg '$v'"
  assert_eq "$(rec_count "m_$v" EFFECT)" 0 "mode refusal no launch '$v'"
done
run_case m_badwake both True
assert_eq "$(case_rc m_badwake)" 64 "mode checked before wake value"
assert_contains "$(case_err m_badwake)" "Unknown PALWARDEN_MODE" "mode error precedence"
# --- direct service bypass (run script alone): every false spelling, empty,
# unset and representative invalids idle with zero launch and zero REJECT;
# this does NOT claim the run script validates MODE ---
DIRECT_RUN=1
for v in 0 false no off ""; do
  run_case "db_$v" __UNSET__ "$v"
  assert_eq "$(case_rc "db_$v")" 0 "direct bypass rc '$v'"
  assert_eq "$(rec_count "db_$v" EFFECT)" 0 "direct bypass no launch '$v'"
  assert_eq "$(rec_count "db_$v" IDLE)" 1 "direct bypass idles '$v'"
done
run_case db_unset __UNSET__ __UNSET__
assert_eq "$(case_rc db_unset)" 0 "direct unset rc"
assert_eq "$(rec_count db_unset EFFECT)" 0 "direct unset no launch"
assert_eq "$(rec_count db_unset IDLE)" 1 "direct unset idles"
for v in True " true" "1 " junk; do
  run_case "di_$v" __UNSET__ "$v"
  assert_eq "$(case_rc "di_$v")" 0 "direct invalid rc '$v'"
  assert_eq "$(rec_count "di_$v" EFFECT)" 0 "direct invalid no launch '$v'"
  assert_eq "$(rec_count "di_$v" IDLE)" 1 "direct invalid idles '$v'"
done
DIRECT_RUN=0

# Zero REJECT across EVERY case (grammar-validated recorders).
TOTAL_REJECT="$(cat "$WORK"/*.effects "$WORK"/*.idles | grep -c '^REJECT' || true)"
assert_eq "$TOTAL_REJECT" 0 "zero REJECT across every case"
assert_report
