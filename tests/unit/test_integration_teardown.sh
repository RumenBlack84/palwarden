#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S5CO-03 regression: caller teardown paths must honor creation provenance.
#
# The helper's registry (tests/lib/integration.sh) was repaired to remove only
# resources whose recorded identity still matches (S5C-01/S5C-02), but the
# integration CALLERS tore resources down directly: `compose down -v` /
# `down --volumes` deletes every volume whose resolved name is declared in the
# run's own config with NO identity check (measured: a foreign volume created
# AFTER the project reservation under a declared name is deleted; a same-name
# replacement is deleted; a plain `down` never touches volumes, refuses to
# adopt an unlabeled same-name network, and removes only containers carrying
# compose's full creation labels — a hand-labeled one-off container survives).
# Unconditional `docker rm -f <name>` / `docker volume rm <name>` are likewise
# name-based deletion without provenance.
#
# Two tiers:
#   * source tier (always): the actual caller files must not contain
#     ungated destructive teardown, and must route teardown through the
#     provenance helpers (itest_remove_volume / itest_remove_container /
#     itest_cleanup).
#   * real-Docker caller-boundary control (RUN_INTEGRATION=1 + docker):
#     the ACTUAL cleanup() body is extracted verbatim from
#     tests/integration/test_discord_wake.sh and executed against planted
#     sentinels under a fresh random project using the run's real compose
#     files. A foreign declared-name volume (own probe token, marker), a
#     same-name replacement of a tracked volume (marker), a foreign container
#     occupying a name the caller removes, and an unlabeled same-name network
#     must all SURVIVE the extracted teardown; a token-tracked own volume
#     must be removed. On the pre-repair caller the survival assertions fail
#     (that is the RED this file pins); they are not setup errors. SOLI-02
#     extends the planted world with the network A→B replacement at a DECLARED
#     network name, the RC-1 full-Compose-label container replacement at the
#     same destructive down site, wrong/empty recorded identities, cleanup
#     idempotence, and the RC-2 pre-up gate (compose attaches external
#     networks BY NAME — the fixture must refuse to attach while a foreign
#     incarnation answers to the name).
#
# Custody: every resource here is created by this suite under a fresh random
# project, recorded at creation, and removed only by its exact recorded
# identity (container/network ID, probe-token-gated volume rm). Pre-existing
# daemon state is never adopted or removed.
#
# SOL-RECHECK2-01 (setup safety): every dependent setup mutation requires
# SUCCESSFUL prerequisites. Reservation/render/create/record failures abort
# the tier nonzero BEFORE any dependent mutation or the subject teardown
# (the shared fail() only logs and counts — it never aborts). Required
# extraction evidence (the caller networks block AND the caller cleanup
# body) is validated BEFORE any resource mutation, so a harness gap never
# mutates anything. A marker-writing name attach requires this control's own
# creation token on the exact live volume: `docker volume create` is
# idempotent and SUCCEEDS against a pre-existing foreign volume WITHOUT
# relabelling it (measured Docker 26.1.5), so the probe-token verification
# between create and attach refuses adoption instead of overwriting a
# foreign /marker. Setup-abort finalization reports retained owned IDs/tokens
# instead of silently claiming success. Residual, stated honestly: Docker
# offers no atomic token-check-and-mount, so a replacement landing between
# the verify and the name-based attach remains a (tiny) check/use race;
# there is no promise against a malicious Docker-root actor and volume
# labels are not secrets.
# SOL-RECHECK3-01 (identified-retention correction): the finalizer must close
# BOTH the identity and the lifetime of a retained owned resource. Volume
# inspection is classified conservatively (twd_volume_state): confirmed
# absence is benign; a successful empty/mismatched token grants no removal or
# adoption; an unknown inspection records the candidate with a bounded name,
# the ORIGINAL creation witness held in-memory, and an UNKNOWN classification
# (rc nonzero) — never raw daemon errors, never an operator rm recipe.
# Removal requires a NONEMPTY exact ownership-token match. Every creation
# attempt is recorded in a bounded IN-MEMORY ledger (twd_note_attempt)
# separate from the registry and from live observations, so an append-failed
# owned volume is identified without fabricating its lost token. Retention
# rows are emitted to the OUTER stderr as TWD_RETENTION-PREFIXED structured
# rows (TWD_RETENTION<TAB>kind<TAB>name<TAB>witness-field...) BEFORE cleanup
# on every abort/normal/EXIT path, so identifiers remain usable after the
# production trap removes an ORDINARY real-directory WORK. The WORK-local
# report keeps the legacy bare TAB-joined format (append-only, backward
# compatible); a failed report write is itself reported as a bounded
# TWD_RETENTION report-write-failed row with the row content preserved on
# stderr. The WHOLE-RUN outer handoff is capped at 64 rows with AT MOST ONE
# TWD_RETENTION capped marker (finite value; later rows honestly NOT handed
# off, never silently dropped); fields are bounded to 128 chars and rows to
# 512. A retired creation attempt (helper incarnation successfully removed)
# never re-appears as a candidate, so a same-name raw replacement cannot
# inherit a false unwitnessed retention from its predecessor. Finalization
# stays idempotent (duplicate rows across finalize passes are the pinned
# semantics) and never masks the primary status.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"
# shellcheck source=tests/lib/integration.sh
source "$DIR/../lib/integration.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/itest-teardown.XXXXXX")"
chmod 700 "$WORK"
trap 'rm -rf "$WORK" 2>/dev/null || true' EXIT

PERSIST="$REPO/tests/integration/test_persistence.sh"
DISCORD="$REPO/tests/integration/test_discord_wake.sh"
IDLE="$REPO/tests/integration/test_idle_knock.sh"
HELPER="$REPO/tests/lib/integration.sh"

# --- tier 1: the actual caller sources carry no ungated destructive teardown --
# `down -v` / `down --volumes` deletes declared-name volumes with no identity
# proof; the repaired contract removes volumes only through the token gate.
# Comments are stripped first: prose may NAME the forbidden command (the
# repair documents why), only code lines are the contract.
for f in "$PERSIST" "$DISCORD" "$IDLE"; do
  grep -Ev '^[[:space:]]*#' "$f" > "$WORK/$(basename "$f").code"
done
PC="$WORK/test_persistence.sh.code"
DC="$WORK/test_discord_wake.sh.code"
IC="$WORK/test_idle_knock.sh.code"
grep -Eq 'down +(-[^ ]* )*--?v' "$PC" && p_v=1 || p_v=0
assert_eq "$p_v" "0" "persistence: no compose down -v/--volumes teardown site"
assert_file_contains "$PC" "itest_remove_volume \"\${PROJECT}_" \
  "persistence: declared volumes are removed through the token-gated helper"
grep -Eq 'down +(-[^ ]* )*--?v' "$DC" && d_v=1 || d_v=0
assert_eq "$d_v" "0" "discord: no compose down -v/--volumes teardown site"
assert_file_not_contains "$DC" "docker volume rm" \
  "discord: no unconditional named volume removal"
assert_file_not_contains "$DC" "docker rm -f" \
  "discord: no unconditional named container removal"
assert_file_contains "$DC" "itest_remove_container" \
  "discord: named container removal is routed through the registry-gated helper"
assert_file_contains "$DC" "itest_create_volume" \
  "discord: volumes are created with recorded provenance (creation token)"
assert_file_contains "$DC" "itest_track_volume" \
  "discord: compose-created volumes are registered with their verified token"
assert_file_not_contains "$IC" "docker rm -f" \
  "idle_knock: no unconditional named container removal"
assert_file_contains "$IC" "itest_remove_container" \
  "idle_knock: container removal is routed through the registry-gated helper"
grep -q '^itest_remove_container()' "$HELPER" && h_rc=0 || h_rc=1
assert_eq "$h_rc" "0" "helper: itest_remove_container exists (registry-gated mid-suite container removal)"

# --- tier 1 (SOLI-02): the creation-boundary / pre-up / down-audit surface ------
# The repair adds four helper gates and requires every destructive caller site
# to use them. Missing definitions are the RED (helper absent), not setup.
for fn in itest_create_network itest_verify_network itest_ensure_network \
          itest_project_members_registered; do
  grep -q "^${fn}()" "$HELPER" && fn_rc=0 || fn_rc=1
  assert_eq "$fn_rc" "0" "helper: ${fn} exists (creation-boundary ID / pre-up gate / down audit)"
done
for f in "$DC" "$PC" "$IC"; do
  assert_file_contains "$f" "itest_ensure_network" \
    "$(basename "$f" .code): every compose up is preceded by the pre-up external-network gate (RC-2)"
  assert_file_contains "$f" "itest_project_members_registered" \
    "$(basename "$f" .code): every destructive compose down is preceded by the membership audit (RC-1)"
  # Re-reading the live network ID at registration adopts whatever currently
  # occupies the name — the repaired contract records IDs ONLY at creation.
  assert_file_not_contains "$f" "itest_track_network" \
    "$(basename "$f" .code): no live-ID network re-recording (creation boundary is the only provenance)"
done
for f in "$DISCORD" "$PERSIST" "$IDLE"; do
  if grep -A2 '^networks:' "$f" | grep -q 'external: true'; then ext_ok=0; else ext_ok=1; fi
  assert_eq "$ext_ok" "0" \
    "$(basename "$f"): fixture NETWORKS are declared EXTERNAL to compose (down cannot delete them)"
done

# --- tier 1 (SOL-FINAL-04): the DIRECT-docker caller carries creation custody ------
# test_docker.sh is not a compose caller: it drives `docker network create` /
# `docker run` directly, so its Scenario-C network must be created through the
# creation-boundary helper (the FULL ID returned by the creating call is the
# provenance), verified before every name-based attach, and never re-recorded
# from the live name (a live re-read adopts whatever currently occupies it).
DOCKER_SH="$REPO/tests/integration/test_docker.sh"
grep -Ev '^[[:space:]]*#' "$DOCKER_SH" > "$WORK/test_docker.sh.code"
DKC="$WORK/test_docker.sh.code"
assert_file_not_contains "$DKC" "itest_track_network" \
  "docker_caller: no live-ID network re-recording (creation boundary is the only provenance)"
assert_file_not_contains "$DKC" "docker network create" \
  "docker_caller: no raw network creation outside the creation-boundary helper"
assert_file_contains "$DKC" "itest_create_network" \
  "docker_caller: the Scenario-C network is created through the creation-boundary helper"
assert_file_contains "$DKC" "itest_verify_network" \
  "docker_caller: the owned incarnation is verified before name-based attaches"
# Ordering: every `--network "$NET"` attach is preceded by a verify call.
DK_V="$(grep -n 'itest_verify_network' "$DKC" | head -1 | cut -d: -f1)"
# shellcheck disable=SC2016  # deliberate literal pattern: match the source text
DK_A="$(grep -n -- '--network "$NET"' "$DKC" | head -1 | cut -d: -f1)"
if [ -n "$DK_V" ] && [ -n "$DK_A" ] && [ "$DK_V" -lt "$DK_A" ]; then
  pass "docker_caller: the first incarnation verify precedes the first name-based attach"
else
  fail "docker_caller: no verify before the first name-based attach (verify@${DK_V:-none} attach@${DK_A:-none})"
fi

# --- tier 2 setup-safety controls (SOL-RECHECK2-01) ----------------------------
# Anchored block: the host-only regression driver
# tests/unit/test_teardown_setup_safety.sh extracts EVERYTHING between the
# BEGIN/END markers below verbatim and re-runs it against a fake-Docker state
# model. Do not move code across these markers; the extraction guard fails
# loudly (harness gap, not evidence) if the block becomes incomplete.
# BEGIN TWD-SETUP-SAFETY
# twd_setup_abort <msg>: a setup PREREQUISITE failed. Record the failure,
# finalize ONLY this control's creation-owned resources (identity-gated,
# idempotent — foreign state is never touched), print the real assertion
# summary, and exit nonzero BEFORE any dependent mutation or subject run.
# This is the same fatal-setup convention the discord caller uses
# (`|| { fail ...; assert_report; exit 1; }`), bounded to this fixture.
# Finalization failure is reported SEPARATELY (with retained owned IDs/tokens)
# and never masks the primary failure or deletes foreign state.
twd_setup_abort() {
  fail "SETUP ABORT: $1 (not evidence; dependent setup and subject not run)"
  if ! twd_finalize_owned; then
    fail "FINALIZATION INCOMPLETE: retained, UNKNOWN, or unwitnessed creation-attempt identities were emitted to this stream as TWD_RETENTION-prefixed rows (the outer log survives WORK removal; WORK-local copy: ${WORK}/finalize-retained.txt when writable; handoff bounded to 64 rows per run — if a TWD_RETENTION capped marker appeared, later identities were NOT handed off; left in place; never foreign state)"
  fi
  assert_report
  exit 1
}
# twd_probe_token_ok <volume>: the live pw-probe.token must equal THIS
# control's recorded creation token. An idempotent create that adopted a
# pre-existing volume leaves the foreign labels in place — mismatch/missing
# means unknown provenance: refuse, never write/relabel/remove the occupant.
# Residual check/use race (no atomic token-check-and-mount in Docker) is
# documented in the header; verify runs immediately before the attach.
twd_probe_token_ok() {
  [ "$(docker volume inspect -f '{{index .Labels "pw-probe.token"}}' "$1" 2>/dev/null || true)" = "$FTOK" ]
}
# twd_owned_gone <container|network> <id> -> 0 CONFIRMED absent (real-Docker
# "No such ..." stderr), 1 still present, 2 unknown inspect error. Unknown is
# treated as RETAINED by the finalizer (never assumed gone, never adopted).
twd_owned_gone() {
  local err rc
  case "$1" in
    container) err="$(docker inspect --type container -f '{{.Id}}' "$2" 2>&1 >/dev/null)"; rc=$? ;;
    network) err="$(docker network inspect -f '{{.Id}}' "$2" 2>&1 >/dev/null)"; rc=$? ;;
    *) return 2 ;;
  esac
  if [ "$rc" = 0 ]; then return 1; fi
  # Match only a typed absence for the exact requested object. Docker's
  # network endpoint uses "network <id> not found" on current engines.
  # The container command explicitly selects --type container, so its legacy
  # exact-target "No such object" response is also unambiguous here.
  case "$1:$err" in
    "container:Error: No such container: $2"|\
    "container:Error response from daemon: No such container: $2"|\
    "container:Error: No such object: $2"|\
    "network:Error: No such network: $2"|\
    "network:Error response from daemon: No such network: $2"|\
    "network:Error response from daemon: network $2 not found") return 0 ;;
  esac
  return 2
}
# twd_note_attempt <kind> <name> <witness>: bounded IN-MEMORY creation-
# attempt ledger (SOL-RECHECK3-01), recorded BEFORE each create this control
# issues. The witness is the identity the creating call carries for THIS
# shell: FTOK for raw probe creates; '-' when the helper keeps the token
# (itest_create_volume) so a lost provenance append can never tempt a
# fabricated token. Separate from the registry and from live observations;
# never a resource/prefix scan; grants no deletion authority by itself.
TWD_ATTEMPTS=()
TWD_ROWS=0
TWD_CAPPED=0
twd_note_attempt() {
  [ "${#TWD_ATTEMPTS[@]}" -lt 64 ] || return 0   # whole-run ledger cap
  TWD_ATTEMPTS+=("$1 $2 $3 active")
}
# twd_note_retired <kind> <name>: the LATEST active record for this exact
# name is a superseded incarnation whose removal THIS control just saw
# SUCCEED. Retiring it keeps causal phases honest: a later same-name raw
# replacement carries its own witness, and the retired helper attempt can
# never produce a false unwitnessed retention. Only a SUCCESSFUL removal
# retires; a failed removal leaves the record active (genuine survivor).
twd_note_retired() {
  local i k nm
  for ((i=${#TWD_ATTEMPTS[@]}-1; i>=0; i--)); do
    k="${TWD_ATTEMPTS[i]%% *}"; nm="${TWD_ATTEMPTS[i]#* }"; nm="${nm%% *}"
    if [ "$k" = "$1" ] && [ "$nm" = "$2" ] \
       && [ "${TWD_ATTEMPTS[i]##* }" = active ]; then
      TWD_ATTEMPTS[i]="${TWD_ATTEMPTS[i]% active} retired"
      return 0
    fi
  done
  return 0
}
# twd_report_line <field...>: identified-retention handoff. Appends the row
# (TAB-joined, same file format as before, append-not-truncate) to the
# WORK-local report AND emits it to the OUTER stderr, so identifiers survive
# the production EXIT trap's `rm -rf "$WORK"` on an ordinary real-directory
# WORK. A failed report write is itself reported (bounded, no raw error
# dump); the row content is never lost. Whole-run row cap 64; duplicate rows
# across finalize passes are the pinned idempotence semantics.
twd_report_line() {
  local f row
  if [ "$TWD_CAPPED" = 1 ]; then return 0; fi
  TWD_ROWS=$((TWD_ROWS+1))
  if [ "$TWD_ROWS" -gt 64 ]; then
    # AT MOST ONE cap marker for the whole run; finite value; honest: rows
    # beyond the cap are NOT handed off and the abort message says so.
    TWD_CAPPED=1
    printf 'TWD_RETENTION\tcapped\trows=64\tdropped-from=%s\n' "$TWD_ROWS" >&2
    return 0
  fi
  row=""
  for f in "$@"; do
    row="${row}"$'\t'"${f:0:128}"     # bounded field length
  done
  row="${row#$'\t'}"
  row="${row:0:512}"                    # bounded row length
  # WORK-local report keeps the legacy bare TAB-joined format. 2>/dev/null
  # BEFORE the append: a failing redirection is reported by the shell itself,
  # and only a stderr already redirected is silenced — the bounded
  # report-write-failed row below is the sole diagnostic (≤64 of them,
  # never unbounded multiplication).
  printf '%s\n' "$row" 2>/dev/null >> "$WORK/finalize-retained.txt" \
    || printf 'TWD_RETENTION\treport-write-failed\t%s\n' "$row" >&2
  printf 'TWD_RETENTION\t%s\n' "$row" >&2
}
# twd_volume_state <name> -> rc 0 CONFIRMED PRESENT (live probe token in
# TWD_VTOK, possibly empty), 1 CONFIRMED ABSENT (real-Docker "No such
# volume" stderr with nonzero rc), 2 UNKNOWN inspect failure. Conservative:
# only the exact absence marker is absence; any other failure is UNKNOWN and
# is never treated as absence, presence, ownership or deletion authority.
# The raw daemon error is deliberately NOT retained or emitted.
twd_volume_state() {
  local out rc
  TWD_VTOK=""
  out="$(docker volume inspect -f '{{index .Labels "pw-probe.token"}}' "$1" 2>&1)"
  rc=$?
  if [ "$rc" = 0 ]; then TWD_VTOK="$out"; return 0; fi
  # Formatted inspect can emit blank stdout even when the daemon returns an
  # error. Strip only those leading newlines, not other diagnostic content.
  while [[ "$out" == $'\n'* ]]; do out="${out#$'\n'}"; done
  case "$out" in
    "Error: No such volume: $1"|\
    "Error response from daemon: No such volume: $1"|\
    "Error response from daemon: get $1: no such volume") return 1 ;;
  esac
  return 2
}
# twd_finalize_owned: control custody ONLY — registry-gated itest_cleanup,
# then removal of the resources THIS tier created, each by the exact ID its
# creating call returned, plus NONEMPTY-exact-FTOK-gated volume rm driven by
# the in-memory creation-attempt ledger (SOL-RECHECK3-01). Every retained or
# UNKNOWN identity is handed off BOTH as an append to
# $WORK/finalize-retained.txt (never truncates a prior report) AND as a row
# on the OUTER stderr, so identifiers stay usable after the EXIT trap
# removes an ordinary real-directory WORK. GENUINELY IDEMPOTENT
# (HOLD-H): an owned ID confirmed absent ("No such ...") is benign, an
# UNKNOWN inspect error is reported as retained, a still-present ID is
# removed by exact ID only — replacements are never adopted. APPENDS to
# $WORK/finalize-retained.txt (never truncates a prior report) listing every
# genuinely retained creation identity (kind/name/id-or-token); returns
# nonzero iff any owned removal failed or an identity is unknown. itest_-
# cleanup failure additionally records the REAL leftover registry lines
# (kind/name/identity), not a generic path. Safe to run twice (normal end of
# tier + setup-abort path); never a name or project-prefix scan; foreign
# survivors (no FTOK, unregistered IDs) are left untouched.
twd_finalize_owned() {
  local c n v rc=0 k nm idt st wit kind rest state lr ltrunc
  itest_cleanup || {
    rc=1
    # The registry is read ONLY when it is an owned REGULAR readable file
    # (never a symlink, device, sink, or unknown path — a /dev/full seam
    # must never be read back, and no EOF behavior is assumed). The read is
    # hard-bounded (64 rows, 64 KiB via head); in-memory ledger witnesses
    # are captured independently of this read, and an unusable registry is
    # marked explicitly instead of silently skipped.
    if [ -n "${ITEST_OWNED:-}" ] && [ ! -L "$ITEST_OWNED" ] \
       && [ -f "$ITEST_OWNED" ] && [ -r "$ITEST_OWNED" ]; then
      lr=0; ltrunc=0
      while IFS=$'\t' read -r k nm idt; do
        lr=$((lr+1))
        if [ "$lr" -gt 64 ]; then ltrunc=1; break; fi
        twd_report_line registry-leftover "$k" "$nm" "$idt"
      done < <(head -c 65536 "$ITEST_OWNED" 2>/dev/null)
      [ "$ltrunc" = 1 ] && twd_report_line registry-truncated "-" "rows>64"
    else
      twd_report_line registry-unusable "-" "not-regular-owned-readable"
    fi
  }
  for c in "${FCID:-}" "${BMAIN_ID:-}" "${MEMBER_ID:-}" "${WRONG_ID:-}" "${BOT_ID:-}"; do
    [ -n "$c" ] || continue
    twd_owned_gone container "$c"
    case "$?" in
      0) : ;;
      1) docker rm -f "$c" >/dev/null 2>&1 \
           || { rc=1; twd_report_line container "-" "$c"; } ;;
      *) rc=1; twd_report_line container-unknown "-" "$c" ;;
    esac
  done
  for n in "${FNID:-}" "${B_ID:-}" "${EMPTYNET_ID:-}" "${STR_ID:-}" "${OWNREG_ID:-}"; do
    [ -n "$n" ] || continue
    twd_owned_gone network "$n"
    case "$?" in
      0) : ;;
      1) docker network rm "$n" >/dev/null 2>&1 \
           || { rc=1; twd_report_line network "-" "$n"; } ;;
      *) rc=1; twd_report_line network-unknown "-" "$n" ;;
    esac
  done
  # Volumes (SOL-RECHECK3-01): iterate the bounded in-memory CREATION-ATTEMPT
  # ledger — never a name/prefix scan, never the hardcoded pair, and never a
  # volume this control never attempted. Confirmed absence is benign.
  # Removal requires a NONEMPTY exact ownership-token match: an empty witness,
  # a '-' witness or an empty live token can never authorize removal, and a
  # mismatched/replacement occupant is never adopted, relabelled or removed.
  # An unknown inspection records the candidate with its ORIGINAL witness and
  # an UNKNOWN classification (rc nonzero). A '-'-witness attempt still
  # present is identified as an unwitnessed retained creation WITHOUT a
  # fabricated token. Retired records (helper incarnations whose removal
  # THIS control saw succeed) are skipped, so a same-name raw replacement
  # cannot inherit a false unwitnessed retention from its predecessor.
  for v in ${TWD_ATTEMPTS[@]+"${TWD_ATTEMPTS[@]}"}; do
    kind="${v%% *}"; rest="${v#* }"; nm="${rest%% *}"; rest="${rest#* }"
    wit="${rest%% *}"; state="${rest##* }"
    [ "$kind" = volume ] || continue
    [ "$state" = active ] || continue   # retired incarnation: superseded, not a candidate
    twd_volume_state "$nm"; st=$?
    case "$st" in
      0) if [ -n "$FTOK" ] && [ "$wit" != "-" ] && [ "$wit" = "$TWD_VTOK" ]; then
           docker volume rm "$nm" >/dev/null 2>&1 \
             || { rc=1; twd_report_line volume "$nm" "witness=$wit"; }
         elif [ "$wit" = "-" ]; then
           rc=1
           twd_report_line volume-retained-unwitnessed "$nm" \
             "creation-attempted;token-unrecorded"
         fi ;;
      2) rc=1
         if [ "$wit" = "-" ]; then wit="creation-attempted;token-unrecorded"
         else wit="witness=$wit"; fi
         twd_report_line volume-unknown "$nm" "$wit" ;;
    esac
  done
  return "$rc"
}
# END TWD-SETUP-SAFETY

# --- tier 2: real caller-boundary control (own resources only) -----------------
if [ "${RUN_INTEGRATION:-0}" = "1" ] && command -v docker >/dev/null 2>&1 \
   && docker compose version >/dev/null 2>&1 && docker image inspect alpine:latest >/dev/null 2>&1; then
  # BEGIN TWD-SETUP
  # Anchored block: every tier-2 setup operation and subject run. The
  # host-only regression driver extracts this block verbatim (its companion
  # TWD-SETUP-SAFETY helper block above is sourced alongside it) and asserts
  # the mutation-call counts below before running it. Do not move a mutation
  # site outside these anchors.
  RID="$(itest_id)"
  PW="pw-itest-twd-$RID"
  FTOK="fwd-$RID"                      # probe ownership token for planted volumes
  CTL_IMG="alpine:latest"

  # Fresh registry (the caller teardown consumes it). The redirection must
  # SUCCEED before any mutation: an unwritable registry means provenance can
  # never be recorded, so nothing may be created (SOL-RECHECK2-01).
  ITEST_OWNED="$WORK/owned.tsv"
  : > "$ITEST_OWNED" || twd_setup_abort "ctl: could not initialize the owned-resource registry"
  export ITEST_OWNED

  # Setup aborts finalize owned resources on the way out (idempotent; the
  # normal path below already finalized before the census guards run).
  trap 'twd_finalize_owned || true; rm -rf "$WORK" 2>/dev/null || true' EXIT

  # Reserve the synthetic project clean BEFORE any mutation. A refusal is a
  # SETUP failure: nothing may be created, attached or written afterwards.
  if itest_reserve_project "$PW"; then pass "ctl: synthetic project reserved clean"
  else twd_setup_abort "ctl: synthetic project reserve failed"; fi

  # Fixture override DERIVED FROM THE CALLER: `name:` plus the networks block
  # of its own fixture-override heredoc (verbatim extraction, same rule as the
  # cleanup body below). Pre-repair callers declare no networks block — the
  # networks are compose-internal and `down` deletes them by name; the
  # repaired caller must declare both fixture networks external with explicit
  # names, which this control then inherits so the topology under test is the
  # caller's real one. ${P} is the caller's project variable; here it is $PW.
  # The extraction PIPELINE status and OUTPUT SHAPE are validated before any
  # dependent work: an empty or malformed block is a harness gap, not a
  # mutation trigger.
  # Scoped pipefail (HOLD-I): every required pipeline stage's status counts,
  # inside a subshell so the suite's real assertion semantics are unchanged.
  if ! ( set -o pipefail
         awk '/^cat > "\$FIXTURE" <<EOF$/{inf=1; next} inf && /^EOF$/{exit} inf' \
             "$DISCORD" \
           | awk '/^networks:/{inn=1} inn' \
           | sed "s/\${P}/$PW/g" > "$WORK/nets-block.yaml" ); then
    twd_setup_abort "ctl: caller networks-block extraction failed (harness gap, not evidence)"
  fi
  if [ -s "$WORK/nets-block.yaml" ] && head -n 1 "$WORK/nets-block.yaml" | grep -q '^networks:$'; then
    pass "ctl: caller networks block extracted"
  else
    twd_setup_abort "ctl: caller networks block missing/empty/malformed (harness gap, not evidence)"
  fi
  { printf 'name: %s\n' "$PW"; cat "$WORK/nets-block.yaml"; } > "$WORK/fixture.override.yaml" \
    || twd_setup_abort "ctl: could not write the fixture override"
  CO="docker compose --project-directory $WORK -p $PW \
      -f $REPO/docker/compose.yaml -f $REPO/docker/compose.discord.yaml \
      -f $WORK/fixture.override.yaml"
  export COMPOSE_PROFILES=embedded
  # A render failure makes the whole control vacuous: abort before any
  # mutation instead of running a subject over an unverified topology.
  if $CO config >/dev/null 2>&1; then pass "ctl: caller compose files render for the synthetic project"
  else twd_setup_abort "ctl: compose render failed — teardown control would be vacuous"; fi

  # SUBJECT EVIDENCE BEFORE MUTATION: extract the ACTUAL cleanup body from
  # the caller — verbatim, not a handwritten lookalike — and require it to
  # exist BEFORE any resource is created, attached or written. Missing
  # subject evidence means the control cannot run: zero dependent mutations.
  awk '/^cleanup\(\) \{/,/^\}/' "$DISCORD" > "$WORK/cleanup-body.sh" \
    || twd_setup_abort "ctl: cleanup-body extraction command failed (harness gap, not evidence)"
  if [ ! -s "$WORK/cleanup-body.sh" ]; then
    twd_setup_abort "ctl: could not extract cleanup() from the discord caller (harness gap, not evidence)"
  fi
  # The extracted body consumes these from the environment (it is the
  # caller's own cleanup function, sourced verbatim). The exports live in
  # a shared env file so both subject passes stay plain subshells.
  cat > "$WORK/caller-env.sh" <<TEOF || twd_setup_abort "ctl: could not write the caller env file"
export P="$PW" SCRATCH="$WORK/kept" OWN_LOG="$WORK/owned-resources.txt"
export MAIN_IMG="pw-itest-twd-absent-$RID-main"
export BOT_IMG="pw-itest-twd-absent-$RID-bot"
export CO
TEOF

  # OWN volume at a declared name: creation token recorded in the registry.
  # Positive control — the repaired teardown must still remove what it owns.
  twd_note_attempt volume "${PW}_palworld-server" -
  itest_create_volume "${PW}_palworld-server" || twd_setup_abort "ctl: own volume create failed"
  # FOREIGN volume at a declared name, created AFTER the reservation, with its
  # own probe token and marker data; never registered with the caller.
  twd_note_attempt volume "${PW}_palwarden-state" "$FTOK"
  docker volume create --label "pw-probe.token=$FTOK" "${PW}_palwarden-state" >/dev/null \
    || twd_setup_abort "ctl: foreign volume create failed"
  # PROVENANCE GATE (SOL-RECHECK2-01): idempotent create SUCCEEDS against a
  # pre-existing volume WITHOUT relabelling — require this control's own
  # creation token on the exact live volume BEFORE the marker-writing name
  # attach. An adopted occupant is refused, never written/relabelled/removed.
  twd_probe_token_ok "${PW}_palwarden-state" \
    || twd_setup_abort "ctl: ${PW}_palwarden-state does not carry this control's creation token (adopted occupant) — refusing marker attach"
  docker run --rm -v "${PW}_palwarden-state":/v --entrypoint sh "$CTL_IMG" \
    -c 'echo SURVIVOR > /v/marker' >/dev/null 2>&1 || twd_setup_abort "ctl: foreign marker write failed"
  # REPLACED volume at a declared name: ours was created, tracked, removed;
  # a tokenless replacement with marker data now occupies the name.
  twd_note_attempt volume "${PW}_palwarden-ops" -
  itest_create_volume "${PW}_palwarden-ops" || twd_setup_abort "ctl: replaceable volume create failed"
  itest_remove_volume "${PW}_palwarden-ops" || twd_setup_abort "ctl: could not remove own tracked volume"
  # The helper incarnation is gone (removal SUCCEEDED): retire its '-' record
  # so the raw replacement below carries the only active witness for the name.
  twd_note_retired volume "${PW}_palwarden-ops"
  twd_note_attempt volume "${PW}_palwarden-ops" "$FTOK"
  docker volume create --label "pw-probe.token=$FTOK" "${PW}_palwarden-ops" >/dev/null \
    || twd_setup_abort "ctl: replacement volume create failed"
  # Same provenance gate before the second marker-writing attach.
  twd_probe_token_ok "${PW}_palwarden-ops" \
    || twd_setup_abort "ctl: ${PW}_palwarden-ops does not carry this control's creation token (adopted occupant) — refusing marker attach"
  docker run --rm -v "${PW}_palwarden-ops":/v --entrypoint sh "$CTL_IMG" \
    -c 'echo SURVIVOR > /v/marker' >/dev/null 2>&1 || twd_setup_abort "ctl: replacement marker write failed"
  # FOREIGN container occupying a name the caller's cleanup removes by name.
  FCID="$(docker run -d --name "$PW-dis" "$CTL_IMG" sleep 600 2>/dev/null)" || FCID=""
  [ -n "$FCID" ] || twd_setup_abort "ctl: foreign container create failed"
  # FOREIGN unlabeled network occupying the declared default network name.
  FNID="$(docker network create "${PW}_default" 2>/dev/null)" || FNID=""
  [ -n "$FNID" ] || twd_setup_abort "ctl: foreign network create failed"

  # --- SOLI-02 network A→B at a DECLARED network name (wake-egress) -----------
  # A is created HERE and recorded in the registry with the FULL ID its
  # creating call returned; A is then removed by that exact ID. B takes the
  # SAME name carrying compose's project+network membership labels with a
  # DIFFERENT Docker ID and is deliberately NOT registered — the registry
  # keeps only A's stale line. The subject (extracted cleanup) must leave B
  # intact; this control removes B only by its own separately recorded
  # creation ID (fixture custody is distinct from the subject registry).
  NETB="${PW}_wake-egress"
  A_ID="$(docker network create --label "com.docker.compose.project=$PW" \
      --label "com.docker.compose.network=wake-egress" "$NETB" 2>/dev/null)" || A_ID=""
  [ -n "$A_ID" ] || twd_setup_abort "ctl: SOLI-02 network A create failed"
  printf 'network\t%s\t%s\n' "$NETB" "$A_ID" >> "$ITEST_OWNED" \
    || twd_setup_abort "ctl: could not record network A provenance"
  docker network rm "$A_ID" >/dev/null 2>&1 || twd_setup_abort "ctl: could not remove own network A by exact ID"
  B_ID="$(docker network create --label "com.docker.compose.project=$PW" \
      --label "com.docker.compose.network=wake-egress" "$NETB" 2>/dev/null)" || B_ID=""
  [ -n "$B_ID" ] || twd_setup_abort "ctl: SOLI-02 replacement B create failed"
  [ "$A_ID" != "$B_ID" ] || twd_setup_abort "ctl: A and B must be different incarnations"

  # Own-positive: a registered network must still be removed by cleanup.
  OWNREG_ID="$(docker network create "${PW}_ownreg" 2>/dev/null)" || OWNREG_ID=""
  [ -n "$OWNREG_ID" ] || twd_setup_abort "ctl: own registered network create failed"
  printf 'network\t%s\t%s\n' "${PW}_ownreg" "$OWNREG_ID" >> "$ITEST_OWNED" \
    || twd_setup_abort "ctl: could not record own network provenance"
  # Empty recorded identity must fail CLOSED: the live network survives.
  EMPTYNET_ID="$(docker network create "${PW}_emptynet" 2>/dev/null)" || EMPTYNET_ID=""
  [ -n "$EMPTYNET_ID" ] || twd_setup_abort "ctl: empty-identity network create failed"
  printf 'network\t%s\t\n' "${PW}_emptynet" >> "$ITEST_OWNED" \
    || twd_setup_abort "ctl: could not record empty-identity network"

  # --- RC-1 container class at the SAME destructive down site ------------------
  # Full-Compose-labelled containers (project+service+version+number+hash) are
  # exactly what `compose down` selects by membership.
  STR_ID=""
  CLBL=(--label "com.docker.compose.project=$PW" --label "com.docker.compose.version=5.0.5"
        --label "com.docker.compose.container-number=1")
  # A→B replacement at the caller's main container name: A registered then
  # removed by exact ID; B same name + full labels, DIFFERENT ID, UNREGISTERED.
  MAIN_A_ID="$(docker run -d --name "${PW}-main" "${CLBL[@]}" \
      --label com.docker.compose.service=palwarden \
      --label com.docker.compose.config-hash=aaaa "$CTL_IMG" sleep 600 2>/dev/null)" || MAIN_A_ID=""
  [ -n "$MAIN_A_ID" ] || twd_setup_abort "ctl: RC-1 container A create failed"
  printf 'container\t%s\t%s\n' "${PW}-main" "$MAIN_A_ID" >> "$ITEST_OWNED" \
    || twd_setup_abort "ctl: could not record container A provenance"
  docker rm -f "$MAIN_A_ID" >/dev/null 2>&1 || twd_setup_abort "ctl: could not remove own container A by exact ID"
  BMAIN_ID="$(docker run -d --name "${PW}-main" "${CLBL[@]}" \
      --label com.docker.compose.service=palwarden \
      --label com.docker.compose.config-hash=bbbb "$CTL_IMG" sleep 600 2>/dev/null)" || BMAIN_ID=""
  [ -n "$BMAIN_ID" ] || twd_setup_abort "ctl: RC-1 replacement container B create failed"
  # Unregistered matching member (full labels, never registered at all).
  MEMBER_ID="$(docker run -d --name "${PW}-member" "${CLBL[@]}" \
      --label com.docker.compose.service=palwarden \
      --label com.docker.compose.config-hash=cccc "$CTL_IMG" sleep 600 2>/dev/null)" || MEMBER_ID=""
  [ -n "$MEMBER_ID" ] || twd_setup_abort "ctl: unregistered matching-member create failed"
  # Wrong recorded ID: registered under the name but NOT under the live ID —
  # the live container is not this run's recorded incarnation and must survive.
  WRONG_ID="$(docker run -d --name "${PW}-wrongc" "${CLBL[@]}" \
      --label com.docker.compose.service=palwarden \
      --label com.docker.compose.config-hash=dddd "$CTL_IMG" sleep 600 2>/dev/null)" || WRONG_ID=""
  [ -n "$WRONG_ID" ] || twd_setup_abort "ctl: wrong-identity container create failed"
  printf 'container\t%s\t%s\n' "${PW}-wrongc" "not-the-live-id" >> "$ITEST_OWNED" \
    || twd_setup_abort "ctl: could not record wrong-identity container"
  # Own-positive: a registered, identity-matched labelled container IS removed.
  BOT_ID="$(docker run -d --name "${PW}-bot" "${CLBL[@]}" \
      --label com.docker.compose.service=wake-bot \
      --label com.docker.compose.config-hash=eeee "$CTL_IMG" sleep 600 2>/dev/null)" || BOT_ID=""
  [ -n "$BOT_ID" ] || twd_setup_abort "ctl: own labelled container create failed"
  printf 'container\t%s\t%s\n' "${PW}-bot" "$BOT_ID" >> "$ITEST_OWNED" \
    || twd_setup_abort "ctl: could not record own labelled container"

  # Execute the ACTUAL cleanup body (extracted above, BEFORE any mutation)
  # against the planted world.
  # shellcheck disable=SC1090  # extracted caller body, runtime path by design
  run_caller_cleanup() {
    (
      # shellcheck disable=SC1090  # caller env exports, runtime path by design
      source "$WORK/caller-env.sh"
      # shellcheck disable=SC1090  # extracted caller body, runtime path by design
      source "$WORK/cleanup-body.sh"
      cleanup
    )
  }
  run_caller_cleanup >"$WORK/cleanup.out" 2>&1
  echo "  caller cleanup rc=$? (log: $WORK/cleanup.out)"
  # Survival of unknown/replaced resources. Existence is checked BEFORE any
  # marker read: `-v NAME:/v` would silently RECREATE a deleted volume,
  # hiding the deletion and leaving residue.
  if docker volume inspect "${PW}_palwarden-state" >/dev/null 2>&1; then
    marker_f="$(docker run --rm -v "${PW}_palwarden-state":/v --entrypoint cat "$CTL_IMG" /v/marker 2>/dev/null)"
  else
    marker_f="VOLUME-DELETED"
  fi
  assert_eq "$marker_f" "SURVIVOR" \
    "S5CO-03: foreign post-reserve declared-name volume survives the actual caller teardown with marker intact"
  if docker volume inspect "${PW}_palwarden-ops" >/dev/null 2>&1; then
    marker_r="$(docker run --rm -v "${PW}_palwarden-ops":/v --entrypoint cat "$CTL_IMG" /v/marker 2>/dev/null)"
  else
    marker_r="VOLUME-DELETED"
  fi
  assert_eq "$marker_r" "SURVIVOR" \
    "S5CO-03: same-name replacement of a tracked declared volume survives the actual caller teardown with marker intact"
  assert_eq "$(docker inspect --type container -f '{{.Id}}' "$PW-dis" 2>/dev/null)" "$FCID" \
    "S5CO-03: foreign container at a caller-removed name survives the actual caller teardown"
  assert_eq "$(docker network inspect -f '{{.Id}}' "${PW}_default" 2>/dev/null)" "$FNID" \
    "S5CO-03: unlabeled same-name network survives the actual caller teardown"
  # Positive own cleanup: the token-tracked volume IS removed.
  docker volume inspect "${PW}_palworld-server" >/dev/null 2>&1
  assert_ne "$?" "0" "S5CO-03: the caller teardown still removes the token-tracked volume it owns"

  # --- SOLI-02 / RC-1 survival of the planted replacements -------------------
  # The pre-repair caller runs a plain membership-selecting `compose down`
  # over compose-INTERNAL networks: it deletes network B and every planted
  # labelled container here. Those failures are the RED, not setup errors.
  assert_eq "$(docker network inspect -f '{{.Id}}' "$NETB" 2>/dev/null)" "$B_ID" \
    "SOLI-02: same-name replacement network B (project+network labels, different ID, unregistered) survives the actual caller teardown"
  assert_eq "$(docker inspect --type container -f '{{.Id}}' "${PW}-main" 2>/dev/null)" "$BMAIN_ID" \
    "RC-1: same-name replacement container B (full Compose labels, different ID, unregistered) survives the actual caller teardown"
  assert_eq "$(docker inspect --type container -f '{{.Id}}' "${PW}-member" 2>/dev/null)" "$MEMBER_ID" \
    "RC-1: unregistered full-label matching member survives the actual caller teardown"
  assert_eq "$(docker inspect --type container -f '{{.Id}}' "${PW}-wrongc" 2>/dev/null)" "$WRONG_ID" \
    "RC-1: container whose recorded ID is wrong survives (identity gate fails closed)"
  assert_eq "$(docker network inspect -f '{{.Id}}' "${PW}_emptynet" 2>/dev/null)" "$EMPTYNET_ID" \
    "SOLI-02: network with an empty recorded identity survives (fails closed)"
  # Own-positive: identity-matched recorded resources ARE still removed.
  docker inspect --type container "${PW}-bot" >/dev/null 2>&1
  assert_ne "$?" "0" "own-positive: the registered labelled container is removed by the caller teardown"
  docker network inspect "${PW}_ownreg" >/dev/null 2>&1
  assert_ne "$?" "0" "own-positive: the registered network is removed by the caller teardown"

  # Idempotence: a second cleanup pass must not newly delete any survivor
  # and must not mis-delete anything on already-cleaned own resources.
  run_caller_cleanup >"$WORK/cleanup2.out" 2>&1
  echo "  caller cleanup pass 2 rc=$? (log: $WORK/cleanup2.out)"
  assert_eq "$(docker network inspect -f '{{.Id}}' "$NETB" 2>/dev/null)" "$B_ID" \
    "idempotence: replacement network B still intact after a second cleanup pass"
  assert_eq "$(docker inspect --type container -f '{{.Id}}' "${PW}-main" 2>/dev/null)" "$BMAIN_ID" \
    "idempotence: replacement container B still intact after a second cleanup pass"

  # --- RC-2 pre-up gate ----------------------------------------------------------
  # Compose attaches external networks BY NAME and cannot enforce WHICH
  # incarnation answers to that name, so the fixture must refuse to attach
  # while the name is occupied by a foreign one. B still occupies $NETB and
  # the registry holds only A's stale line.
  if declare -F itest_ensure_network >/dev/null 2>&1; then
    itest_ensure_network "$NETB" >"$WORK/rc2.out" 2>&1
    assert_ne "$?" "0" "RC-2: pre-up gate refuses a replaced external network BEFORE compose can attach"
    assert_eq "$(docker network inspect -f '{{.Id}}' "$NETB" 2>/dev/null)" "$B_ID" \
      "RC-2: the refusal leaves the unknown occupant intact (never adopted, never removed)"
    if grep -q 'network rm' "$WORK/rc2.out"; then rc2_rm=1; else rc2_rm=0; fi
    assert_eq "$rc2_rm" "0" "RC-2: the refusal itself issues no removal"
    # Unregistered occupant at a fresh name: also refused, also intact.
    STR_ID="$(docker network create "${PW}_stranger" 2>/dev/null)" || STR_ID=""
    [ -n "$STR_ID" ] || twd_setup_abort "ctl: stranger network create failed"
    itest_ensure_network "${PW}_stranger" >/dev/null 2>&1
    assert_ne "$?" "0" "RC-2: pre-up gate refuses an unregistered occupant"
    assert_eq "$(docker network inspect -f '{{.Id}}' "${PW}_stranger" 2>/dev/null)" "$STR_ID" \
      "RC-2: the unregistered occupant survives the refusal"
    # A genuinely absent owned network is recreated through the creation
    # boundary and recorded as a NEW incarnation (never blindly adopted).
    if itest_ensure_network "${PW}_fresh" >/dev/null 2>&1; then pass "RC-2: absent owned network recreated through the creation boundary"
    else fail "RC-2: absent owned network must be creatable through the boundary"; fi
    FRESH_ID="$(docker network inspect -f '{{.Id}}' "${PW}_fresh" 2>/dev/null)"
    if grep -qxF -- "$(printf 'network\t%s\t%s' "${PW}_fresh" "$FRESH_ID")" "$ITEST_OWNED"; then
      pass "RC-2: recreated network recorded with its creation-returned full ID"
    else
      fail "RC-2: recreated network was not recorded at the creation boundary"
    fi
  else
    fail "RC-2 control: itest_ensure_network missing (RED — helper pre-up gate absent)"
  fi

  # Teardown: exact recorded identities only. Registry leftovers first (the own
  # volume is normally already gone; a stale entry fails closed, never mis-deletes).
  # Control custody lives in twd_finalize_owned (SOL-RECHECK2-01): identical
  # operations, now also reachable from the setup-abort path and the EXIT
  # trap. A normal-path finalization failure is an EXPLICIT assertion (its
  # nonzero status is never swallowed): retained identities are listed in
  # $WORK/finalize-retained.txt.
  twd_finalize_owned || fail "ctl: finalization reported retained owned resources (see finalize-retained.txt)"
  # Census guard: the synthetic project must be fully gone afterwards.
  left="$(docker volume ls -q --filter "name=^${PW}_" | wc -l | tr -d ' ')"
  assert_eq "$left" "0" "ctl: no synthetic-project volume residue after harness teardown"
  leftn="$(docker network ls -q --filter "name=^${PW}_" | wc -l | tr -d ' ')"
  assert_eq "$leftn" "0" "ctl: no synthetic-project network residue after harness teardown"
  leftc="$(docker ps -aq --filter "name=$PW" | wc -l | tr -d ' ')"
  assert_eq "$leftc" "0" "ctl: no synthetic-project container residue after harness teardown"
  # END TWD-SETUP
else
  echo "  real caller-boundary control skipped (RUN_INTEGRATION=${RUN_INTEGRATION:-0}, docker/compose/alpine required)"
fi

assert_report
