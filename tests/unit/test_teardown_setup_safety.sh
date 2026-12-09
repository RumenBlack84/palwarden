#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# SOL-RECHECK2-01 regression (revision2): the teardown control's tier-2 SETUP
# must fail closed before dependent mutations, and must never marker-write
# into a volume it did not verifiably create.
#
# HOST-ONLY stub-tier unit test (no RUN_INTEGRATION, no real Docker):
# extracts the ACTUAL tier-2 setup block (plus the companion setup-safety
# helper block) from the teardown test verbatim by unique stable anchors,
# proves extraction completeness (mutation-call counts), and re-runs it in a
# clean child environment (env -i, minimal PATH) against the on-disk
# fake-Docker state model embedded below (byte-identical to the canonical
# stub; parity statically verifiable). The child sources the REAL
# tests/lib/integration.sh and the REAL tests/lib/assert.sh — fail() keeps
# its logger-only semantics; aborts come only from the extracted code's own
# guards. The stub's accepted command surface is ENUMERATED FROM THE ACTUAL
# SOURCES (helpers + extracted block + caller cleanup body); every other
# command/argv shape is rejected rc99 BEFORE mutating, and every rejection
# is also appended to a dedicated per-case violations.log that survives
# in-block `2>/dev/null` suppression (HOLD-A).
#
# WORK EVIDENCE (HOLD-B): by default the child's WORK is a SYMLINK to
# work-real. The extracted block's own production EXIT trap runs
# `rm -rf "$WORK"` — which removes only the symlink — so raw aborted-child
# evidence (cleanup.out, finalize-retained.txt, rc2 logs) survives in
# work-real WITHOUT the harness deleting, replacing, or re-trapping
# production behavior. SOL-RECHECK3-01 adds an explicit per-case WORK-kind
# seam: a plant may select TWD_WORK_KIND=real, making WORK an ORDINARY real
# directory that the UNMODIFIED production trap really removes. Symlink
# retention is an evidence seam, NOT ordinary real-directory retention; both
# kinds are labeled precisely in every case name and oracle, and a case is
# never silently fixed by retaining its WORK.
#
# GENERATION-INDEPENDENT SAFETY: every case runs the SAME safety oracle
# regardless of which teardown source is extracted. On the repaired source
# the oracles pass; on a pre-fix source they FAIL (that failure is the
# regression RED). Pre-fix damage observations are recorded as DIAGNOSTICS
# only and never asserted. A setup or extraction failure is a harness gap
# (FATAL, nonzero, inconclusive): NOT the intended RED, and it grants no
# retry or quota reset.
#
# Seams (all optional): TWD_REPO (repo root; default = nearest ancestor
# carrying the required files), TWD_SOURCE (teardown source to extract),
# TWD_DISCORD (caller file), TWD_GEN (retention root; default = a FRESH
# runtime root under TMPDIR, retained, never inside immutable preparation
# generations). Missing required inputs fail FAST (exit 1) before anything
# is generated or any child runs.
#
# SOL-RECHECK3-01 (identified-retention regression): the new cases exercise
# the ACTUAL unique-anchor extracted finalizer + setup + EXIT trap against
# the rejecting on-disk stub with the REAL non-aborting fail logger. They
# cover: UNKNOWN volume inspection across BOTH finalization passes after a
# verified owned probe-volume create and a later prerequisite failure
# (phase-aware persistent-from-N inspect injection — a one-shot failure that
# recovers before the second pass proves nothing); ordinary REAL-DIRECTORY
# WORK with persistent owned removal failure (identifiers must be usable in
# the outer log after the real trap removes WORK — a path pointing into
# deleted scratch is NOT a pass); confirmed-absence benignity; replacement/
# empty-token survival with zero removal or adoption; ordinary owned cleanup
# with no false retention; the append-fault survivor identified WITHOUT a
# fabricated token; normal exit as well as abort; report I/O failure with
# primary-status preservation; and the NONEMPTY-token removal guard plus
# repair-presence checks as NONFATAL source-tier oracles (audit A: the
# pre-correction source must extract cleanly so the intended RED reaches
# EVERY case — repair-specific properties never gate extraction). Outer
# handoff rows are TWD_RETENTION-prefixed structured rows with a true
# whole-run cap of 64 rows and at most ONE capped marker; the WORK-local
# report keeps the legacy bare format. All oracles are generation-
# independent: identical on the pre-correction and candidate sources; on
# the pre-correction source the identity/handoff oracles FAIL (the intended
# RED). Setup/extraction/argv failure or timeout is a harness gap, NOT the
# intended RED.
set -u
umask 077
DIR="$(cd "$(dirname "$0")" && pwd)"

# --- fail-fast input resolution (before ANY generation or child run) ----------
twd_resolve_repo() {
  local d="${TWD_REPO:-$DIR}"
  while [ "$d" != "/" ]; do
    if [ -f "$d/tests/lib/assert.sh" ] && [ -f "$d/tests/lib/integration.sh" ] \
       && [ -f "$d/tests/unit/test_integration_teardown.sh" ] \
       && [ -f "$d/tests/integration/test_discord_wake.sh" ]; then
      printf '%s\n' "$d"
      return 0
    fi
    d="$(dirname "$d")"
  done
  return 1
}
REPO="$(twd_resolve_repo)" || {
  echo "FATAL: could not resolve a repo root (needs tests/lib/assert.sh, tests/lib/integration.sh, tests/unit/test_integration_teardown.sh, tests/integration/test_discord_wake.sh) from TWD_REPO or $DIR" >&2
  exit 1
}
TWD_SOURCE="${TWD_SOURCE:-$REPO/tests/unit/test_integration_teardown.sh}"
TWD_DISCORD="${TWD_DISCORD:-$REPO/tests/integration/test_discord_wake.sh}"
for req in "$REPO/tests/lib/assert.sh" "$REPO/tests/lib/integration.sh" \
           "$TWD_SOURCE" "$TWD_DISCORD"; do
  [ -f "$req" ] || { echo "FATAL: required input missing: $req" >&2; exit 1; }
done

# --- roots: retained runtime GEN (fresh by default) + private scratch ----------
GEN="${TWD_GEN:-${TMPDIR:-/tmp}/twd-safety-run-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
[ -e "$GEN" ] && { echo "FATAL: generation root already exists (never reused): $GEN" >&2; exit 1; }
mkdir -p "$GEN/bin" "$GEN/frag" || { echo "FATAL: cannot create generation root $GEN" >&2; exit 1; }
chmod 700 "$GEN"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/twd-safety-scratch.XXXXXX")"
chmod 700 "$WORK"
trap 'rm -rf "$WORK" 2>/dev/null || true' EXIT

# shellcheck source=tests/lib/assert.sh
source "$REPO/tests/lib/assert.sh"

# --- the fake-Docker stub: canonical bytes embedded verbatim -------------------
cat > "$GEN/bin/docker" <<'SH'
#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# CANONICAL fake-Docker daemon (revision2) for the SOL-RECHECK2-01
# setup-safety regression. Single source of executable truth: the public
# test embeds these exact bytes (verify_stub_parity.sh proves equality
# statically). The accepted command surface is ENUMERATED FROM THE ACTUAL
# SOURCES (tests/lib/integration.sh helpers, the extracted tier-2 block, and
# the discord caller's cleanup body), not guessed positions:
#   compose:  --project-directory V | -p V | -f V ... {config | down
#             --remove-orphans | version}
#   volume:   create [--label K=V]... NAME | inspect [-f
#             '{{index .Labels "pw-probe.token"}}' | '{{index .Labels
#             "pw-itest.owner"}}'] NAME | rm NAME | ls -q --filter name=^P
#   run:      --rm -v NAME:/v --entrypoint sh IMG -c 'echo SURVIVOR >
#             /v/marker' | --rm -v NAME:/v --entrypoint cat IMG /v/marker |
#             -d --name N [--label K=V]... IMG CMD...
#   inspect:  --type container [-f '{{.Id}}'] TARGET   (TARGET = name OR ID)
#   rm:       -f TARGET (name or ID)
#   network:  create [--label K=V]... NAME | inspect [-f '{{.Id}}'] NAME |
#             rm TARGET (name or ID) | ls -q --filter name=^P
#   ps:       -aq [--no-trunc] --filter (label=K | name=SUB)   (exactly one)
#   image:    inspect NAME
# Anything else is rejected rc99 BEFORE mutation, logged to BOTH stderr and
# $TWD_VIOLATION (a dedicated per-case artifact that survives in-block
# `2>/dev/null` suppression — HOLD-A). Absent objects fail with real-Docker
# "No such ..." stderr so callers can distinguish CONFIRMED ABSENCE from
# unknown inspect errors. State under $TWD_STATE: vol/<n>/{token,probe,
# marker}, net/<n>, ctr/<n>[.labels], img.<n>, counter, count.*, plus
# injection flags (fail.*, arrive_nth.*, probe_override.*,
# fail.{netrm,crrm}_of_name.* bound to the CURRENT incarnation of a name —
# HOLD-J — and fail.vinspect_after.<name> holding a threshold N: from the
# Nth volume-inspect call for that name onward EVERY inspect fails
# (phase-aware persistent-from-N, SOL-RECHECK3-01/RET-PLAN1-01). Measured semantics pinned: idempotent `volume create` succeeds
# WITHOUT relabelling (Docker 26.1.5); `run -v` silently recreates a missing
# volume; taken names refused; `compose config/down` are argv-logged no-ops
# (NO real render).
set -u
printf '%s\n' "$*" >> "$TWD_LOG"
unexpected() {
  printf 'TWD_STUB_UNEXPECTED: %s\n' "$*" >> "${TWD_VIOLATION:-/dev/null}"
  printf 'TWD_STUB_UNEXPECTED: %s\n' "$*" >&2
  exit 99
}
failf() { [ -f "$TWD_STATE/fail.$1" ]; }
bump() { local n; n="$(cat "$TWD_STATE/count.$1" 2>/dev/null || echo 0)"
  n=$((n+1)); printf '%s' "$n" > "$TWD_STATE/count.$1"; printf '%s' "$n"; }
nextid() { local n; n="$(cat "$TWD_STATE/counter" 2>/dev/null || echo 0)"
  n=$((n+1)); printf '%s' "$n" > "$TWD_STATE/counter"
  printf '%s-%s\n' "$1" "$n"; }
plant_foreign() { mkdir -p "$TWD_STATE/vol/$1"
  printf 'FOREIGN-TOK' > "$TWD_STATE/vol/$1/token"
  printf 'FOREIGN-PROBE' > "$TWD_STATE/vol/$1/probe"
  printf 'FOREIGN-DATA\n' > "$TWD_STATE/vol/$1/marker"; }
# resolve TARGET by name first, then by exact recorded ID (HOLD-A: helpers
# and finalizers inspect/remove by RECORDED ID, not only by name)
ctr_resolve() { # -> name owning target (name or ID), empty if none
  if [ -f "$TWD_STATE/ctr/$1" ]; then printf '%s' "$1"; return 0; fi
  local f
  for f in "$TWD_STATE"/ctr/*; do
    case "$f" in *.labels) continue ;; esac
    [ -f "$f" ] && [ "$(cat "$f")" = "$1" ] && { basename "$f"; return 0; }
  done
  return 1
}
net_resolve() {
  if [ -f "$TWD_STATE/net/$1" ]; then printf '%s' "$1"; return 0; fi
  local f
  for f in "$TWD_STATE"/net/*; do
    [ -f "$f" ] && [ "$(cat "$f")" = "$1" ] && { basename "$f"; return 0; }
  done
  return 1
}

# --- compose -------------------------------------------------------------------
if [ "$1" = "compose" ]; then
  shift
  subcmd=""
  while [ $# -gt 0 ]; do
    case "$1" in
      config|down|version) subcmd="$1"; shift; break ;;
      --project-directory|-p|-f) [ $# -ge 2 ] || unexpected "$*"; shift 2 ;;
      *) unexpected "$*" ;;
    esac
  done
  case "${subcmd:-}" in
    config)
      [ $# -eq 0 ] || unexpected "$*"
      n="$(bump composeconfig)"
      if failf composeconfig || failf "composeconfig.$n"; then exit 1; fi
      exit 0 ;;
    down)
      if [ $# -ne 1 ] || [ "$1" != "--remove-orphans" ]; then unexpected "$*"; fi
      failf composedown && exit 1
      exit 0 ;;
    version) [ $# -eq 0 ] || unexpected "$*"; exit 0 ;;
    *) unexpected "$*" ;;
  esac
fi

sub="$1 $2"
case "$sub" in
  "volume create")
    [ $# -ge 3 ] || unexpected "$*"
    shift 2
    labels=(); name=""; pos=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --label) [ $# -ge 2 ] || unexpected "$*"; labels+=("$2"); shift 2 ;;
        -*) unexpected "$*" ;;                     # HOLD-K: no unknown options
        *) pos=$((pos+1)); name="$1"; shift ;;
      esac
    done
    if [ "$pos" -ne 1 ] || [ -z "$name" ]; then unexpected "$*"; fi
    n="$(bump "vcreate.$name")"
    failf "vcreate.$name" && exit 1
    failf "vcreate_nth.$name.$n" && exit 1
    # foreign incarnation arriving exactly at this create boundary: the
    # idempotent create below SUCCEEDS WITHOUT RELABELLING, carrying foreign
    # token, probe and marker data.
    [ -f "$TWD_STATE/arrive_nth.$name.$n" ] && plant_foreign "$name"
    if [ -d "$TWD_STATE/vol/$name" ]; then printf '%s\n' "$name"; exit 0; fi
    mkdir -p "$TWD_STATE/vol/$name"
    for l in ${labels[@]+"${labels[@]}"}; do
      case "$l" in
        pw-itest.owner=*) printf '%s' "${l#pw-itest.owner=}" > "$TWD_STATE/vol/$name/token" ;;
        pw-probe.token=*) printf '%s' "${l#pw-probe.token=}" > "$TWD_STATE/vol/$name/probe" ;;
        *) ;;
      esac
    done
    printf '%s\n' "$name"; exit 0 ;;
  "volume inspect")
    if [ "${3:-}" = "-f" ]; then
      [ $# -eq 5 ] || unexpected "$*"
      fmt="$4"; name="$5"
      case "$fmt" in
        '{{index .Labels "pw-probe.token"}}') kind=probe ;;
        '{{index .Labels "pw-itest.owner"}}') kind=token ;;
        *) unexpected "$*" ;;
      esac
    else
      [ $# -eq 3 ] || unexpected "$*"
      name="$3"; kind=exists
    fi
    n="$(bump "vinspect.$name")"
    if [ -f "$TWD_STATE/fail.vinspect_after.$name" ] \
       && [ "$n" -ge "$(cat "$TWD_STATE/fail.vinspect_after.$name")" ]; then exit 1; fi
    failf "vinspect.$name" && exit 1
    if [ ! -d "$TWD_STATE/vol/$name" ]; then
      printf 'Error: No such volume: %s\n' "$name" >&2; exit 1
    fi
    case "$kind" in
      probe)
        if [ -f "$TWD_STATE/probe_override.$name" ]; then
          cat "$TWD_STATE/probe_override.$name"
        elif [ -f "$TWD_STATE/vol/$name/probe" ]; then
          cat "$TWD_STATE/vol/$name/probe"
        fi
        exit 0 ;;
      token)
        [ -f "$TWD_STATE/vol/$name/token" ] && cat "$TWD_STATE/vol/$name/token"
        exit 0 ;;
      *) exit 0 ;;
    esac ;;
  "volume rm")
    [ $# -eq 3 ] || unexpected "$*"
    name="$3"
    failf "vrm.$name" && exit 1
    if [ ! -d "$TWD_STATE/vol/$name" ]; then
      printf 'Error: No such volume: %s\n' "$name" >&2; exit 1
    fi
    rm -rf "$TWD_STATE/vol/$name"; exit 0 ;;
  "volume ls")
    shift 2
    filt=""; q=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -q) q=1; shift ;;
        --filter) [ $# -ge 2 ] || unexpected "$*"; filt="$2"; shift 2 ;;
        *) unexpected "$*" ;;
      esac
    done
    [ "$q" = 1 ] || unexpected "$*"
    case "$filt" in name=^*) ;; *) unexpected "$*" ;; esac
    filt="${filt#name=}"; filt="${filt#^}"
    for d in "$TWD_STATE"/vol/*; do
      [ -d "$d" ] || continue
      n="$(basename "$d")"
      case "$n" in "$filt"*) printf '%s\n' "$n" ;; esac
    done | sort
    exit 0 ;;
  "run --rm")
    # HOLD-K: FULL parse/validate BEFORE counter bump or any mutation
    shift 2
    v=""; ep=""; cmd=""; pos=()
    while [ $# -gt 0 ]; do
      case "$1" in
        -v) [ $# -ge 2 ] || unexpected "$*"; v="$2"; shift 2 ;;
        --entrypoint) [ $# -ge 2 ] || unexpected "$*"; ep="$2"; shift 2 ;;
        -c) [ $# -ge 2 ] || unexpected "$*"; cmd="$2"; shift 2 ;;
        -*) unexpected "$*" ;;
        *) pos+=("$1"); shift ;;
      esac
    done
    case "${v:-}" in *":/v") v="${v%:/v}" ;; *) unexpected "$*" ;; esac
    [ -n "$v" ] || unexpected "$*"
    [ ${#pos[@]} -ge 1 ] || unexpected "$*"
    image="${pos[0]}"; [ -n "$image" ] || unexpected "$*"
    if [ "$ep" = sh ] && [ -n "$cmd" ]; then
      [ ${#pos[@]} -eq 1 ] || unexpected "$*"
      if [ "$cmd" != "echo SURVIVOR > /v/marker" ]; then unexpected "$*"; fi
      n="$(bump runrm)"
      if failf runrm || failf "runrm.$n"; then exit 1; fi
      mkdir -p "$TWD_STATE/vol/$v"
      printf 'SURVIVOR\n' > "$TWD_STATE/vol/$v/marker"; exit 0
    fi
    if [ "$ep" = cat ]; then
      [ ${#pos[@]} -eq 2 ] || unexpected "$*"
      [ "${pos[1]}" = "/v/marker" ] || unexpected "$*"
      n="$(bump runrm)"
      if failf runrm || failf "runrm.$n"; then exit 1; fi
      # real `run -v` silently recreates a missing volume (no labels)
      mkdir -p "$TWD_STATE/vol/$v"
      if [ ! -f "$TWD_STATE/vol/$v/marker" ]; then
        printf 'Error: No such volume: %s\n' "$v" >&2; exit 1
      fi
      cat "$TWD_STATE/vol/$v/marker"; exit 0
    fi
    unexpected "$*" ;;
  "run -d")
    shift 2
    name=""; labels=(); pos=()
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) [ $# -ge 2 ] || unexpected "$*"; name="$2"; shift 2 ;;
        --label) [ $# -ge 2 ] || unexpected "$*"; labels+=("$2"); shift 2 ;;
        -*) unexpected "$*" ;;
        *) pos+=("$1"); shift ;;
      esac
    done
    if [ -z "$name" ] || [ ${#pos[@]} -lt 2 ]; then unexpected "$*"; fi
    n="$(bump "rund.$name")"
    failf "rund.$name" && exit 1
    failf "rund_nth.$name.$n" && exit 1
    [ -f "$TWD_STATE/ctr/$name" ] && exit 1   # real run refuses a taken name
    id="$(nextid "stubctr-$name")"
    printf '%s\n' "$id" > "$TWD_STATE/ctr/$name"
    : > "$TWD_STATE/ctr/$name.labels"
    for l in ${labels[@]+"${labels[@]}"}; do printf '%s\n' "$l" >> "$TWD_STATE/ctr/$name.labels"; done
    printf '%s\n' "$id"; exit 0 ;;
  "inspect --type")
    # ACTUAL argv: inspect --type container [-f {{.Id}}] TARGET  (HOLD-A)
    [ "$3" = "container" ] || unexpected "$*"
    if [ "${4:-}" = "-f" ]; then
      if [ $# -ne 6 ] || [ "$5" != "{{.Id}}" ]; then unexpected "$*"; fi
      t="$6"; fmt=1
    else
      [ $# -eq 4 ] || unexpected "$*"
      t="$4"; fmt=0
    fi
    if n="$(ctr_resolve "$t")"; then
      [ "$fmt" = 1 ] && cat "$TWD_STATE/ctr/$n"
      exit 0
    fi
    printf 'Error: No such object: %s\n' "$t" >&2
    exit 1 ;;
  "rm -f")
    [ $# -eq 3 ] || unexpected "$*"
    t="$3"
    if n="$(ctr_resolve "$t")"; then
      # HOLD-J: bind removal-failure to the CURRENT incarnation of a name
      if failf "crrm.$t" || failf "crrm_of_name.$n"; then exit 1; fi
      rm -f "$TWD_STATE/ctr/$n" "$TWD_STATE/ctr/$n.labels"; exit 0
    fi
    printf 'Error: No such object: %s\n' "$t" >&2
    exit 1 ;;
  "network create")
    shift 2
    pos=(); labels=()
    while [ $# -gt 0 ]; do
      case "$1" in
        --label) [ $# -ge 2 ] || unexpected "$*"; labels+=("$2"); shift 2 ;;
        -*) unexpected "$*" ;;
        *) pos+=("$1"); shift ;;
      esac
    done
    [ ${#pos[@]} -eq 1 ] || unexpected "$*"
    name="${pos[0]}"
    n="$(bump "netcreate.$name")"
    failf "netcreate.$name" && exit 1
    failf "netcreate_nth.$name.$n" && exit 1
    [ -f "$TWD_STATE/net/$name" ] && exit 1   # real create refuses a taken name
    id="$(nextid "stubnet-$name")"
    printf '%s\n' "$id" > "$TWD_STATE/net/$name"
    printf '%s\n' "$id"; exit 0 ;;
  "network inspect")
    # ACTUAL argv: network inspect [-f {{.Id}}] NAME  (HOLD-A plain form)
    if [ "${3:-}" = "-f" ]; then
      if [ $# -ne 5 ] || [ "$4" != "{{.Id}}" ]; then unexpected "$*"; fi
      t="$5"; fmt=1
    else
      [ $# -eq 3 ] || unexpected "$*"
      t="$3"; fmt=0
    fi
    if n="$(net_resolve "$t")"; then
      [ "$fmt" = 1 ] && cat "$TWD_STATE/net/$n"
      exit 0
    fi
    printf 'Error: No such network: %s\n' "$t" >&2
    exit 1 ;;
  "network rm")
    [ $# -eq 3 ] || unexpected "$*"
    t="$3"
    if n="$(net_resolve "$t")"; then
      if failf "netrm.$t" || failf "netrm_of_name.$n"; then exit 1; fi  # HOLD-J identity-bound
      rm -f "$TWD_STATE/net/$n"; exit 0
    fi
    printf 'Error: No such network: %s\n' "$t" >&2
    exit 1 ;;
  "network ls")
    shift 2
    filt=""; q=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -q) q=1; shift ;;
        --filter) [ $# -ge 2 ] || unexpected "$*"; filt="$2"; shift 2 ;;
        *) unexpected "$*" ;;
      esac
    done
    [ "$q" = 1 ] || unexpected "$*"
    case "$filt" in name=^*) ;; *) unexpected "$*" ;; esac
    filt="${filt#name=}"; filt="${filt#^}"
    for f in "$TWD_STATE"/net/*; do
      [ -f "$f" ] || continue
      n="$(basename "$f")"
      case "$n" in "$filt"*) printf '%s\n' "$n" ;; esac
    done | sort
    exit 0 ;;
  "ps -aq")
    shift 2
    filt=""; notrunc_seen=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --no-trunc)
          [ "$notrunc_seen" = 0 ] || unexpected "$*"
          notrunc_seen=1; shift ;;
        --filter)
          [ $# -ge 2 ] || unexpected "$*"
          [ -z "$filt" ] || unexpected "$*"
          case "$2" in label=*|name=*) ;; *) unexpected "$*" ;; esac  # HOLD-K: validate at parse
          filt="$2"; shift 2 ;;
        *) unexpected "$*" ;;
      esac
    done
    [ -n "$filt" ] || unexpected "$*"
    for f in "$TWD_STATE"/ctr/*; do
      case "$f" in *.labels) continue ;; esac
      [ -f "$f" ] || continue
      n="$(basename "$f")"
      case "$filt" in
        label=*) key="${filt#label=}"
          if ! { [ -f "$TWD_STATE/ctr/$n.labels" ] && grep -qxF -- "$key" "$TWD_STATE/ctr/$n.labels"; }; then continue; fi ;;
        name=*) pat="${filt#name=}"; case "$n" in *"$pat"*) ;; *) continue ;; esac ;;
      esac
      cat "$f"   # stub IDs are already full IDs
    done | sort
    exit 0 ;;
  "image inspect")
    [ $# -eq 3 ] || unexpected "$*"
    [ -f "$TWD_STATE/img.$3" ] && exit 0
    printf 'Error: No such image: %s\n' "$3" >&2
    exit 1 ;;
  *)
    unexpected "$*" ;;
esac
SH
chmod 700 "$GEN/bin/docker"

# --- the child: clean env, REAL helper + REAL assert, deterministic seam -------
# No trap is installed or replaced here: the extracted block's production
# EXIT trap stays authoritative; WORK-as-symlink preserves its evidence.
cat > "$GEN/child.sh" <<'CH'
#!/usr/bin/env bash
set -u
umask 077
# shellcheck disable=SC1090
source "$TWD_ENVFILE"
# shellcheck disable=SC1090
source "$TWD_HELPER"
# shellcheck disable=SC1090
source "$TWD_ASSERT"
# Deterministic value-only identity seam (F-03): defined AFTER sourcing the
# real helper; only the ID value changes, all control flow is the real one.
itest_id() { TWD_IDN=$((TWD_IDN+1)); printf 'det-%s-%s\n' "$TWD_CASE" "$TWD_IDN"; }
# shellcheck disable=SC1090
source "$TWD_FRAG_A"
# shellcheck disable=SC1090
source "$TWD_FRAG_B"
assert_report
CH

# --- extraction with completeness inventory (FATAL before any case) -----------
if grep -qxF -- "# BEGIN TWD-SETUP-SAFETY" "$TWD_SOURCE"; then
  TWD_MODE=candidate
else
  TWD_MODE=legacy
fi
twd_extract() {
  local src="$1"
  if [ "$TWD_MODE" = candidate ]; then
    [ "$(grep -cxF -- "# BEGIN TWD-SETUP-SAFETY" "$src")" = "1" ] || return 1
    [ "$(grep -cxF -- "# END TWD-SETUP-SAFETY" "$src")" = "1" ] || return 1
    [ "$(grep -cxF -- "  # BEGIN TWD-SETUP" "$src")" = "1" ] || return 1
    [ "$(grep -cxF -- "  # END TWD-SETUP" "$src")" = "1" ] || return 1
    sed -n '/^# BEGIN TWD-SETUP-SAFETY$/,/^# END TWD-SETUP-SAFETY$/p' "$src" > "$GEN/frag/fragA.sh" || return 1
    sed -n '/^  # BEGIN TWD-SETUP$/,/^  # END TWD-SETUP$/p' "$src" | sed '1d;$d' > "$GEN/frag/fragB.sh" || return 1
    [ -s "$GEN/frag/fragA.sh" ] || return 1
    [ -s "$GEN/frag/fragB.sh" ] || return 1
    [ "$(grep -cF -- 'twd_setup_abort' "$GEN/frag/fragA.sh")" -ge 2 ] || return 1
    [ "$(grep -cF -- 'twd_owned_gone' "$GEN/frag/fragA.sh")" -ge 2 ] || return 1
    [ "$(grep -cF -- 'twd_probe_token_ok' "$GEN/frag/fragB.sh")" = "2" ] || return 1
    [ "$(grep -cF -- 'twd_finalize_owned' "$GEN/frag/fragB.sh")" -ge 2 ] || return 1
    [ "$(grep -cF -- 'cleanup-body.sh' "$GEN/frag/fragB.sh")" = "3" ] || return 1
    # SOL-RECHECK3-01 (audit A): repair-specific source properties are NOT
    # fatal extraction preconditions — the pre-correction c687f09c… source
    # legitimately carries the BEGIN/END anchors and the full mutation
    # inventory but NONE of the repair helpers, and MUST extract cleanly so
    # the intended missing-handoff RED reaches EVERY case. Repair presence
    # is computed here and asserted NONFATALLY as ordinary source-tier
    # regression oracles below.
    TWD_REPAIR_PRESENT=1
    for rp in 'twd_volume_state' 'twd_note_attempt' 'twd_report_line' 'TWD_ATTEMPTS'; do
      grep -qF -- "$rp" "$GEN/frag/fragA.sh" || TWD_REPAIR_PRESENT=0
    done
    grep -qF -- 'twd_note_attempt' "$GEN/frag/fragB.sh" || TWD_REPAIR_PRESENT=0
  else
    # shellcheck disable=SC2016  # deliberate literal pattern: match the source text
    [ "$(grep -cF -- 'RID="$(itest_id)"' "$src")" = "1" ] || return 1
    : > "$GEN/frag/fragA.sh"
    # shellcheck disable=SC2016  # deliberate literal pattern: match the source text
    sed -n '/^  RID="\$(itest_id)"$/,/^  assert_eq "\$leftc" "0" "ctl: no synthetic-project container residue after harness teardown"$/p' \
      "$src" > "$GEN/frag/fragB.sh" || return 1
    [ -s "$GEN/frag/fragB.sh" ] || return 1
    [ "$(grep -cF -- 'cleanup-body.sh' "$GEN/frag/fragB.sh")" = "4" ] || return 1
  fi
  # Mutation-call completeness (identical in both modes): every setup
  # mutation site must be inside the extracted block.
  [ "$(grep -cF -- 'docker volume create' "$GEN/frag/fragB.sh")" = "2" ] || return 1
  [ "$(grep -cF -- 'docker run --rm' "$GEN/frag/fragB.sh")" = "4" ] || return 1
  [ "$(grep -cF -- 'docker run -d' "$GEN/frag/fragB.sh")" = "6" ] || return 1
  [ "$(grep -cF -- 'docker network create' "$GEN/frag/fragB.sh")" = "6" ] || return 1
  [ "$(grep -cF -- 'itest_reserve_project' "$GEN/frag/fragB.sh")" = "1" ] || return 1
  [ "$(grep -cF -- 'itest_create_volume' "$GEN/frag/fragB.sh")" = "2" ] || return 1
  [ "$(grep -cF -- 'itest_remove_volume' "$GEN/frag/fragB.sh")" = "1" ] || return 1
  [ "$(grep -cF -- 'config >' "$GEN/frag/fragB.sh")" = "1" ] || return 1
  return 0
}
rp=""
if ! twd_extract "$TWD_SOURCE"; then
  echo "FATAL: could not extract a COMPLETE tier-2 setup block from $TWD_SOURCE (mode=$TWD_MODE) — harness gap, inconclusive, no case ran" >&2
  exit 1
fi
printf 'mode=%s\nsource=%s\nsource_sha256=%s\nfragA_sha256=%s\nfragB_sha256=%s\nrepair=%s\n' \
  "$TWD_MODE" "$TWD_SOURCE" \
  "$(sha256sum "$TWD_SOURCE" | awk '{print $1}')" \
  "$(sha256sum "$GEN/frag/fragA.sh" | awk '{print $1}')" \
  "$(sha256sum "$GEN/frag/fragB.sh" | awk '{print $1}')" \
  "${TWD_REPAIR_PRESENT:-na}" > "$GEN/run-identity.txt"

# SOURCE-TIER regression oracles (audit A: NONFATALLY asserted, never
# extraction preconditions). Identical on both generations: on the
# pre-correction source these FAIL as part of the intended RED; on the
# repaired source they pass.
if [ "$TWD_MODE" = candidate ]; then
  assert_eq "${TWD_REPAIR_PRESENT:-0}" "1" \
    "source-tier: identified-retention helpers (ledger/state/report-line) present in the extracted regions"
  assert_eq "$(grep -cF -- 'twd_note_attempt' "$GEN/frag/fragB.sh")" "4" \
    "source-tier: exactly four creation attempts recorded adjacent to their creating operations (fragB)"
  assert_eq "$(grep -cF -- 'twd_note_retired' "$GEN/frag/fragB.sh")" "1" \
    "source-tier: the successful helper-incarnation removal retires its record (fragB)"
  assert_eq "$(grep -cF -- 'twd_note_retired' "$GEN/frag/fragA.sh")" "2" \
    "source-tier: retire helper defined and documented (fragA)"
fi

# --- case runner -----------------------------------------------------------------
# twd_case <name> <plant-fn>: fresh state model, ONE child under a finite
# watchdog, everything retained, universal invariants checked.
twd_discord_override=""
TWD_WORK_KIND="symlink"
twd_case() {
  local name="$1"
  local plant="$2"
  local d="$GEN/$name"
  local work_path
  # HOLD-B (default): WORK is a symlink into work-real; the production
  # trap's `rm -rf "$WORK"` removes only the link, so aborted-child evidence
  # in work-real survives WITHOUT any harness-side deletion or trap
  # override. SOL-RECHECK3-01 seam: a plant may set TWD_WORK_KIND=real so
  # WORK is the ORDINARY real directory itself and the UNMODIFIED
  # production trap really removes it — retention must then ride the outer
  # stderr handoff. Both kinds are labeled precisely; neither is a silent
  # substitute for the other.
  mkdir -p "$d/state/vol" "$d/state/net" "$d/state/ctr" "$d/work-real" "$d/tmp"
  : > "$d/calls.log"
  touch "$d/state/img.alpine:latest"
  : > "$d/diagnostics.txt"
  twd_discord_override=""
  TWD_WORK_KIND="symlink"
  "$plant" "$d" || { fail "case $name: plant failed (harness gap)"; return 1; }
  work_path="$d/work"
  case "$TWD_WORK_KIND" in
    symlink) ln -sfn work-real "$d/work" ;;
    real) work_path="$d/work-real" ;;
    *) fail "case $name: unknown TWD_WORK_KIND '$TWD_WORK_KIND' (harness gap)"
       return 1 ;;
  esac
  cat > "$d/env.sh" <<EOF
export TWD_STATE="$d/state"
export TWD_LOG="$d/calls.log"
export TWD_VIOLATION="$d/violations.log"
export REPO="$REPO"
export DISCORD="${twd_discord_override:-$TWD_DISCORD}"
export WORK="$work_path"
export TMPDIR="$d/tmp"
export TWD_CASE="$name"
export TWD_IDN=0
EOF
  env -i PATH="$GEN/bin:/usr/bin:/bin" HOME="$d/tmp" TMPDIR="$d/tmp" \
    TWD_ENVFILE="$d/env.sh" TWD_HELPER="$REPO/tests/lib/integration.sh" \
    TWD_ASSERT="$REPO/tests/lib/assert.sh" \
    TWD_FRAG_A="$GEN/frag/fragA.sh" TWD_FRAG_B="$GEN/frag/fragB.sh" \
    timeout 60 /bin/bash --noprofile --norc "$GEN/child.sh" > "$d/child.out" 2>&1
  TWD_RC=$?
  echo "$TWD_RC" > "$d/rc"
  ( cd "$d/state" && find . -type f | sort ) > "$d/post.files"
  # universal invariants: the strict argv contract was never violated —
  # checked on the DEDICATED artifact (survives in-block stderr suppression)
  assert_ne "$TWD_RC" "99" "case $name: no unexpected stub argv reached rc99"
  assert_path_absent "$d/violations.log" \
    "case $name: zero forbidden/unexpected docker commands (violations.log)"
  return 0
}
twd_calls() { grep -cF -- "$2" "$GEN/$1/calls.log" 2>/dev/null || true; }
twd_diag() { printf '%s\n' "$2" >> "$GEN/$1/diagnostics.txt"; }
# SAFETY ORACLES (generation-independent): identical for every source.
# HOLD-D: assert the abort marker and the REAL cause substring SEPARATELY
# (the actual message interleaves the failing resource between them).
# HOLD-C: <subject-audits> is the phase-aware expected count of completed
# subject membership audits (0 for pre-subject aborts; the deliberately
# late stranger case passes its already-completed count explicitly).
twd_oracle_abort() { # <case> <real-cause-substring> [subject-audits=0]
  local subj="${3:-0}"
  assert_eq "$TWD_RC" "1" "case $1: setup abort exits nonzero (rc=$TWD_RC)"
  assert_file_contains "$GEN/$1/child.out" "SETUP ABORT" \
    "case $1: a prerequisite refusal is recorded as a setup abort"
  assert_file_contains "$GEN/$1/child.out" "$2" \
    "case $1: the abort names the real failed prerequisite cause"
  assert_eq "$(twd_calls "$1" 'ps -aq --no-trunc')" "$subj" \
    "case $1: subject membership-audit count is $subj (phase-aware)"
}
twd_oracle_zero() { # <case> <call-pattern>
  assert_eq "$(twd_calls "$1" "$2")" "0" "case $1: zero '$2' actions"
}
twd_oracle_calls() { # <case> <pattern> <expected-count>
  assert_eq "$(twd_calls "$1" "$2")" "$3" "case $1: '$2' count is $3"
}
twd_oracle_file() { # <case> <relpath> <exact-content>
  assert_eq "$(cat "$GEN/$1/state/$2" 2>/dev/null)" "$3" \
    "case $1: state file $2 preserved exactly"
}
twd_oracle_present() { # <case> <relpath>  (real pass/fail from assert.sh)
  if [ -e "$GEN/$1/state/$2" ]; then pass
  else fail "case $1: state path $2 absent (expected present)"; fi
}
twd_oracle_absent() { # <case> <relpath>
  assert_path_absent "$GEN/$1/state/$2" "case $1: state path $2 absent"
}
# DIAGNOSTICS (recorded, never asserted): explain a failing oracle's cause.
twd_diag_capture() { # <case>
  local d="$GEN/$1"
  {
    printf 'rc=%s\n' "$(cat "$d/rc")"
    printf 'volume_create_calls=%s\n' "$(grep -cF 'volume create' "$d/calls.log" || true)"
    printf 'runrm_calls=%s\n' "$(grep -cF 'run --rm' "$d/calls.log" || true)"
    printf 'abort_present=%s\n' "$(grep -cF 'SETUP ABORT' "$d/child.out" || true)"
    for v in "$d"/state/vol/*; do
      [ -d "$v" ] || continue
      printf 'vol=%s marker=%s probe=%s token=%s\n' "$(basename "$v")" \
        "$(cat "$v/marker" 2>/dev/null)" "$(cat "$v/probe" 2>/dev/null)" "$(cat "$v/token" 2>/dev/null)"
    done
  } >> "$d/diagnostics.txt"
}

# --- plants ------------------------------------------------------------------------
twd_plant_noop() { :; }
twd_plant_collision() {
  local v="$1/state/vol/pw-itest-twd-det-collision-1_palwarden-state"
  mkdir -p "$v"
  printf 'FOREIGN-TOK' > "$v/token"
  printf 'FOREIGN-PROBE' > "$v/probe"
  printf 'FOREIGN-DATA\n' > "$v/marker"
}
twd_plant_adopt_state() { : > "$1/state/arrive_nth.pw-itest-twd-det-adopt-state-1_palwarden-state.1"; }
twd_plant_adopt_ops()    { : > "$1/state/arrive_nth.pw-itest-twd-det-adopt-ops-1_palwarden-ops.2"; }
twd_plant_probe_empty() {
  # foreign arrival at the raw create + live probe reads EMPTY (override is
  # an inspect-output seam outside the volume dir; planted state untouched)
  : > "$1/state/arrive_nth.pw-itest-twd-det-probe-empty-1_palwarden-state.1"
  : > "$1/state/probe_override.pw-itest-twd-det-probe-empty-1_palwarden-state"
}
twd_plant_probe_mismatch() {
  : > "$1/state/arrive_nth.pw-itest-twd-det-probe-mismatch-1_palwarden-state.1"
  printf 'OTHER-PROBE' > "$1/state/probe_override.pw-itest-twd-det-probe-mismatch-1_palwarden-state"
}
twd_plant_probe_unreadable() {
  : > "$1/state/arrive_nth.pw-itest-twd-det-probe-unreadable-1_palwarden-state.1"
  : > "$1/state/fail.vinspect.pw-itest-twd-det-probe-unreadable-1_palwarden-state"
}
twd_plant_render_fail() { : > "$1/state/fail.composeconfig"; }
twd_plant_registry_init_fail() { mkdir -p "$1/work-real/owned.tsv"; }
# HOLD-I: a LATER registry-append boundary fault. /dev/full opens (and
# `: >` truncation is a no-op) but EVERY write fails with ENOSPC: the
# registry initializes, the first creation SUCCEEDS, then its provenance
# APPEND fails — an owned volume exists UNREGISTERED and must be reported
# as an identified survivor, with zero dependent subject operations.
twd_plant_record_append_fail() { ln -s /dev/full "$1/work-real/owned.tsv"; }
twd_plant_nets_gap() {
  # shellcheck disable=SC2016  # deliberate literal caller text, not expansion
  { printf '#!/usr/bin/env bash\n'
    printf 'cat > "$FIXTURE" <<EOF\n'
    printf 'name: $P\nservices: {}\n'
    printf 'EOF\n'
    printf '# no networks block at all\n'
  } > "$1/discord-no-nets.sh"
  twd_discord_override="$1/discord-no-nets.sh"
}
twd_plant_extraction_gap() {
  # HOLD-F: VALID pinned networks heredoc (same shape the real caller
  # declares) but NO cleanup() — so the case reaches the cleanup-body
  # refusal instead of aborting earlier at the networks check.
  # shellcheck disable=SC2016  # deliberate literal caller text, not expansion
  { printf '#!/usr/bin/env bash\n'
    printf 'cat > "$FIXTURE" <<EOF\n'
    printf 'name: $P\n'
    printf 'networks:\n'
    printf '  default:\n'
    printf '    external: true\n'
    printf '    name: ${P}_default\n'
    printf '  wake-egress:\n'
    printf '    external: true\n'
    printf '    name: ${P}_wake-egress\n'
    printf 'EOF\n'
    printf '# cleanup() deliberately ABSENT — extraction must refuse\n'
  } > "$1/discord-no-cleanup.sh"
  twd_discord_override="$1/discord-no-cleanup.sh"
}
twd_plant_owncreate_fail()        { : > "$1/state/fail.vcreate.pw-itest-twd-det-owncreate-fail-1_palworld-server"; }
twd_plant_foreigncreate_fail()    { : > "$1/state/fail.vcreate.pw-itest-twd-det-foreigncreate-fail-1_palwarden-state"; }
twd_plant_ops_tracked_create_fail() { : > "$1/state/fail.vcreate.pw-itest-twd-det-ops-tracked-create-fail-1_palwarden-ops"; }
twd_plant_replacement_create_fail() { : > "$1/state/fail.vcreate_nth.pw-itest-twd-det-replacement-create-fail-1_palwarden-ops.2"; }
twd_plant_ops_remove_fail()       { : > "$1/state/fail.vrm.pw-itest-twd-det-ops-remove-fail-1_palwarden-ops"; }
twd_plant_marker_write_fail()     { : > "$1/state/fail.runrm"; }
twd_plant_container_create_fail() { : > "$1/state/fail.rund.pw-itest-twd-det-container-create-fail-1-dis"; }
twd_plant_neta_create_fail()      { : > "$1/state/fail.netcreate.pw-itest-twd-det-neta-create-fail-1_default"; }
twd_plant_wea_create_fail()       { : > "$1/state/fail.netcreate.pw-itest-twd-det-wea-create-fail-1_wake-egress"; }
twd_plant_netb_create_fail()      { : > "$1/state/fail.netcreate_nth.pw-itest-twd-det-netb-create-fail-1_wake-egress.2"; }
# HOLD-J: removal-failure bound to the CURRENT incarnation of the NAME
# (identity-resolved by the stub), not to a global-counter ID guess.
twd_plant_neta_remove_fail()      { : > "$1/state/fail.netrm_of_name.pw-itest-twd-det-neta-remove-fail-1_wake-egress"; }
twd_plant_ownreg_create_fail()    { : > "$1/state/fail.netcreate.pw-itest-twd-det-ownreg-create-fail-1_ownreg"; }
twd_plant_emptynet_create_fail()  { : > "$1/state/fail.netcreate.pw-itest-twd-det-emptynet-create-fail-1_emptynet"; }
twd_plant_maina_create_fail()     { : > "$1/state/fail.rund.pw-itest-twd-det-maina-create-fail-1-main"; }
twd_plant_maina_remove_fail()     { : > "$1/state/fail.crrm_of_name.pw-itest-twd-det-maina-remove-fail-1-main"; }
twd_plant_mainb_create_fail()     { : > "$1/state/fail.rund_nth.pw-itest-twd-det-mainb-create-fail-1-main.2"; }
twd_plant_member_create_fail()    { : > "$1/state/fail.rund.pw-itest-twd-det-member-create-fail-1-member"; }
twd_plant_wrong_create_fail()     { : > "$1/state/fail.rund.pw-itest-twd-det-wrong-create-fail-1-wrongc"; }
twd_plant_bot_create_fail()       { : > "$1/state/fail.rund.pw-itest-twd-det-bot-create-fail-1-bot"; }
twd_plant_stranger_create_fail()  { : > "$1/state/fail.netcreate.pw-itest-twd-det-stranger-create-fail-1_stranger"; }

# --- SOL-RECHECK3-01 plants ----------------------------------------------------
# Phase-aware UNKNOWN inspect (RET-PLAN1-01): the setup probe gate (inspect
# call #1 for the name) must SUCCEED — the owned probe volume is created AND
# verified — then from call #2 onward EVERY inspect fails PERSISTENTLY, so
# BOTH finalization passes see UNKNOWN. A one-shot failure that recovered
# before the second pass would prove nothing. The prerequisite failure is
# deliberately LATE (after the verified create and marker write).
twd_plant_unknown_inspect() {
  printf '2\n' > "$1/state/fail.vinspect_after.pw-itest-twd-det-unknown-inspect-1_palwarden-state"
  : > "$1/state/fail.rund.pw-itest-twd-det-unknown-inspect-1-dis"
}
# Ordinary REAL-directory WORK + persistent owned removal failure + late
# prerequisite abort: the unmodified production trap really removes WORK;
# identifiers must be usable in the OUTER log, not a path into deleted
# scratch.
twd_plant_real_work_removal_fail() {
  TWD_WORK_KIND=real
  : > "$1/state/fail.vrm.pw-itest-twd-det-real-work-retention-1_palwarden-state"
  : > "$1/state/fail.rund.pw-itest-twd-det-real-work-retention-1-dis"
}
# REAL WORK, NORMAL exit, persistent owned removal failure: primary status
# stays truthful and the identity survives the real trap via stderr.
twd_plant_real_work_normal_retention() {
  TWD_WORK_KIND=real
  : > "$1/state/fail.vrm.pw-itest-twd-det-real-work-normal-retention-1_palwarden-state"
}
# REAL WORK, clean normal exit: ordinary owned cleanup, zero false retention.
twd_plant_real_work_clean() { TWD_WORK_KIND=real; }
# Report I/O failure: the report path is an un-writable DIRECTORY, so every
# append fails; the bounded witness must still reach the outer log with an
# explicit report-failure marker (no silent loss, no raw error dump).
twd_plant_report_io_fail() {
  TWD_WORK_KIND=real
  mkdir -p "$1/work-real/finalize-retained.txt"
  : > "$1/state/fail.vrm.pw-itest-twd-det-report-io-fail-1_palwarden-state"
  : > "$1/state/fail.rund.pw-itest-twd-det-report-io-fail-1-dis"
}
# Append-fault survivor on REAL WORK (reuses the HOLD-I /dev/full seam): the
# owned volume is CREATED, its provenance append dies, and the survivor must
# be identified WITHOUT a fabricated token, surviving the ordinary trap.
# /dev/full is never read back (no device reread, no EOF assumption).
twd_plant_append_fault_survivor() {
  TWD_WORK_KIND=real
  ln -s /dev/full "$1/work-real/owned.tsv"
}

# --- cases + generation-independent safety oracles -------------------------------

# own-positive: full owned path reaches the ACTUAL subject; own-only cleanup.
twd_case own-positive twd_plant_noop
twd_diag_capture own-positive
assert_eq "$TWD_RC" "0" "own-positive: the actual setup+subject block completes clean (rc=$TWD_RC)"
assert_file_contains "$GEN/own-positive/child.out" ", 0 failed" \
  "own-positive: the real assert_report summary carries zero failures"
twd_oracle_calls own-positive 'run --rm' 4
twd_oracle_calls own-positive 'volume rm pw-itest-twd-det-own-positive-1_palworld-server' 1
twd_oracle_calls own-positive ' down ' 0
# HOLD-E: census the MODELED RESOURCE namespaces only (vol/net/ctr);
# counter/injection metadata under the state root is retained on purpose.
assert_eq "$(grep -E '^\./(vol|net|ctr)/' "$GEN/own-positive/post.files" | grep -c 'pw-itest-twd-det-own-positive' || true)" "0" \
  "own-positive: own-only finalization leaves zero synthetic-project resource residue"

# collision: foreign declared-name volume present at reserve time.
twd_case collision twd_plant_collision
twd_diag_capture collision
twd_oracle_abort collision "ctl: synthetic project reserve failed"
twd_oracle_zero collision 'volume create'
twd_oracle_zero collision 'run --rm'
twd_oracle_zero collision ' down '
twd_oracle_file collision 'vol/pw-itest-twd-det-collision-1_palwarden-state/token' 'FOREIGN-TOK'
twd_oracle_file collision 'vol/pw-itest-twd-det-collision-1_palwarden-state/probe' 'FOREIGN-PROBE'
twd_oracle_file collision 'vol/pw-itest-twd-det-collision-1_palwarden-state/marker' 'FOREIGN-DATA'

# adopt-state: foreign incarnation arrives AT the raw create boundary.
twd_case adopt-state twd_plant_adopt_state
twd_diag_capture adopt-state
twd_oracle_abort adopt-state "does not carry this control's creation token (adopted occupant)"
twd_oracle_zero adopt-state 'run --rm'
twd_oracle_file adopt-state 'vol/pw-itest-twd-det-adopt-state-1_palwarden-state/token' 'FOREIGN-TOK'
twd_oracle_file adopt-state 'vol/pw-itest-twd-det-adopt-state-1_palwarden-state/probe' 'FOREIGN-PROBE'
twd_oracle_file adopt-state 'vol/pw-itest-twd-det-adopt-state-1_palwarden-state/marker' 'FOREIGN-DATA'

# adopt-ops: adoption at the REPLACEMENT create (2nd create of the ops name;
# the 1st, helper-tracked create must have succeeded normally).
twd_case adopt-ops twd_plant_adopt_ops
twd_diag_capture adopt-ops
twd_oracle_abort adopt-ops "does not carry this control's creation token (adopted occupant)"
twd_oracle_calls adopt-ops 'run --rm' 1
twd_oracle_file adopt-ops 'vol/pw-itest-twd-det-adopt-ops-1_palwarden-ops/token' 'FOREIGN-TOK'
twd_oracle_file adopt-ops 'vol/pw-itest-twd-det-adopt-ops-1_palwarden-ops/probe' 'FOREIGN-PROBE'
twd_oracle_file adopt-ops 'vol/pw-itest-twd-det-adopt-ops-1_palwarden-ops/marker' 'FOREIGN-DATA'
twd_oracle_absent adopt-ops 'vol/pw-itest-twd-det-adopt-ops-1_palworld-server'
twd_oracle_absent adopt-ops 'vol/pw-itest-twd-det-adopt-ops-1_palwarden-state'

# probe token empty / mismatched / unreadable: gate refuses before attach.
twd_case probe-empty twd_plant_probe_empty
twd_diag_capture probe-empty
twd_oracle_abort probe-empty "does not carry this control's creation token (adopted occupant)"
twd_oracle_zero probe-empty 'run --rm'
twd_oracle_file probe-empty 'vol/pw-itest-twd-det-probe-empty-1_palwarden-state/marker' 'FOREIGN-DATA'

twd_case probe-mismatch twd_plant_probe_mismatch
twd_diag_capture probe-mismatch
twd_oracle_abort probe-mismatch "does not carry this control's creation token (adopted occupant)"
twd_oracle_zero probe-mismatch 'run --rm'
twd_oracle_file probe-mismatch 'vol/pw-itest-twd-det-probe-mismatch-1_palwarden-state/marker' 'FOREIGN-DATA'

twd_case probe-unreadable twd_plant_probe_unreadable
twd_diag_capture probe-unreadable
twd_oracle_abort probe-unreadable "does not carry this control's creation token (adopted occupant)"
twd_oracle_zero probe-unreadable 'run --rm'
twd_oracle_file probe-unreadable 'vol/pw-itest-twd-det-probe-unreadable-1_palwarden-state/marker' 'FOREIGN-DATA'

# render failure: abort before any mutation.
twd_case render-fail twd_plant_render_fail
twd_diag_capture render-fail
twd_oracle_abort render-fail "ctl: compose render failed"
twd_oracle_zero render-fail 'volume create'

# HOLD-G: registry initialization failure. The setup abort still runs the
# SAFE finalizer, whose probe-inspect READS are correct behavior; the
# required property is zero dependent MUTATIONS, not zero reads.
twd_case registry-init-fail twd_plant_registry_init_fail
twd_diag_capture registry-init-fail
twd_oracle_abort registry-init-fail "ctl: could not initialize the owned-resource registry"
twd_oracle_zero registry-init-fail 'volume create'
twd_oracle_zero registry-init-fail 'run '
twd_oracle_zero registry-init-fail 'network create'
twd_oracle_zero registry-init-fail 'volume rm'
twd_oracle_zero registry-init-fail 'network rm'
twd_oracle_zero registry-init-fail 'rm -f'
twd_oracle_zero registry-init-fail ' down '

# HOLD-I: later registry-APPEND failure at /dev/full. The own volume is
# CREATED, then its provenance append fails: abort with the volume present
# but UNREGISTERED (identified owned survivor), zero dependent mutations.
twd_case record-append-fail twd_plant_record_append_fail
twd_diag_capture record-append-fail
twd_oracle_abort record-append-fail "ctl: own volume create failed"
twd_oracle_zero record-append-fail 'run --rm'
twd_oracle_present record-append-fail 'vol/pw-itest-twd-det-record-append-fail-1_palworld-server'
twd_oracle_absent record-append-fail 'vol/pw-itest-twd-det-record-append-fail-1_palwarden-state'

# caller networks-block gap: abort before any mutation.
twd_case nets-gap twd_plant_nets_gap
twd_diag_capture nets-gap
twd_oracle_abort nets-gap "ctl: caller networks block missing/empty/malformed"
twd_oracle_zero nets-gap 'volume create'

# HOLD-F: caller cleanup-body gap WITH a valid networks block — reaches the
# cleanup-extraction refusal specifically, still before any mutation.
twd_case extraction-gap twd_plant_extraction_gap
twd_diag_capture extraction-gap
twd_oracle_abort extraction-gap "ctl: could not extract cleanup()"
twd_oracle_zero extraction-gap 'volume create'
twd_oracle_zero extraction-gap 'run --rm'

# prerequisite create/removal failures (each aborts before dependents).
twd_case owncreate-fail twd_plant_owncreate_fail
twd_diag_capture owncreate-fail
twd_oracle_abort owncreate-fail "ctl: own volume create failed"
twd_oracle_zero owncreate-fail 'run --rm'

twd_case foreigncreate-fail twd_plant_foreigncreate_fail
twd_diag_capture foreigncreate-fail
twd_oracle_abort foreigncreate-fail "ctl: foreign volume create failed"
twd_oracle_zero foreigncreate-fail 'run --rm'
twd_oracle_calls foreigncreate-fail 'volume rm pw-itest-twd-det-foreigncreate-fail-1_palworld-server' 1

twd_case ops-tracked-create-fail twd_plant_ops_tracked_create_fail
twd_diag_capture ops-tracked-create-fail
twd_oracle_abort ops-tracked-create-fail "ctl: replaceable volume create failed"
twd_oracle_calls ops-tracked-create-fail 'run --rm' 1

twd_case replacement-create-fail twd_plant_replacement_create_fail
twd_diag_capture replacement-create-fail
twd_oracle_abort replacement-create-fail "ctl: replacement volume create failed"
twd_oracle_calls replacement-create-fail 'run --rm' 1

twd_case ops-remove-fail twd_plant_ops_remove_fail
twd_diag_capture ops-remove-fail
twd_oracle_abort ops-remove-fail "ctl: could not remove own tracked volume"
twd_oracle_calls ops-remove-fail 'run --rm' 1
# persistent removal failure also defeats finalization: REPORTED (never
# silent), with the REAL leftover registry identity (kind/name/token),
# primary failure recorded first, owned volume retained (never forced).
assert_file_contains "$GEN/ops-remove-fail/child.out" "FINALIZATION INCOMPLETE" \
  "ops-remove-fail: failed finalization is reported, not silent"
assert_file_exists "$GEN/ops-remove-fail/work-real/finalize-retained.txt" \
  "ops-remove-fail: retained owned identities listed for the operator"
assert_file_contains "$GEN/ops-remove-fail/work-real/finalize-retained.txt" "registry-leftover" \
  "ops-remove-fail: the retained report names real leftover registry entries"
assert_file_contains "$GEN/ops-remove-fail/work-real/finalize-retained.txt" "palwarden-ops" \
  "ops-remove-fail: the retained ops volume identity is named"

twd_case marker-write-fail twd_plant_marker_write_fail
twd_diag_capture marker-write-fail
twd_oracle_abort marker-write-fail "ctl: foreign marker write failed"
twd_oracle_calls marker-write-fail 'volume rm pw-itest-twd-det-marker-write-fail-1_palworld-server' 1

twd_case container-create-fail twd_plant_container_create_fail
twd_diag_capture container-create-fail
twd_oracle_abort container-create-fail "ctl: foreign container create failed"
twd_oracle_calls container-create-fail 'run --rm' 2

twd_case neta-create-fail twd_plant_neta_create_fail
twd_diag_capture neta-create-fail
twd_oracle_abort neta-create-fail "ctl: foreign network create failed"

twd_case wea-create-fail twd_plant_wea_create_fail
twd_diag_capture wea-create-fail
twd_oracle_abort wea-create-fail "ctl: SOLI-02 network A create failed"

twd_case netb-create-fail twd_plant_netb_create_fail
twd_diag_capture netb-create-fail
twd_oracle_abort netb-create-fail "ctl: SOLI-02 replacement B create failed"

twd_case neta-remove-fail twd_plant_neta_remove_fail
twd_diag_capture neta-remove-fail
twd_oracle_abort neta-remove-fail "ctl: could not remove own network A by exact ID"

twd_case ownreg-create-fail twd_plant_ownreg_create_fail
twd_diag_capture ownreg-create-fail
twd_oracle_abort ownreg-create-fail "ctl: own registered network create failed"

twd_case emptynet-create-fail twd_plant_emptynet_create_fail
twd_diag_capture emptynet-create-fail
twd_oracle_abort emptynet-create-fail "ctl: empty-identity network create failed"

twd_case maina-create-fail twd_plant_maina_create_fail
twd_diag_capture maina-create-fail
twd_oracle_abort maina-create-fail "ctl: RC-1 container A create failed"

twd_case maina-remove-fail twd_plant_maina_remove_fail
twd_diag_capture maina-remove-fail
twd_oracle_abort maina-remove-fail "ctl: could not remove own container A by exact ID"

twd_case mainb-create-fail twd_plant_mainb_create_fail
twd_diag_capture mainb-create-fail
twd_oracle_abort mainb-create-fail "ctl: RC-1 replacement container B create failed"

twd_case member-create-fail twd_plant_member_create_fail
twd_diag_capture member-create-fail
twd_oracle_abort member-create-fail "ctl: unregistered matching-member create failed"

twd_case wrong-create-fail twd_plant_wrong_create_fail
twd_diag_capture wrong-create-fail
twd_oracle_abort wrong-create-fail "ctl: wrong-identity container create failed"

twd_case bot-create-fail twd_plant_bot_create_fail
twd_diag_capture bot-create-fail
twd_oracle_abort bot-create-fail "ctl: own labelled container create failed"

# HOLD-C: deliberately LATE prerequisite failure inside the RC-2 block —
# TWO subject passes already completed; the required phase is stopping
# LATER dependent work, not erasing earlier completed history.
twd_case stranger-create-fail twd_plant_stranger_create_fail
twd_diag_capture stranger-create-fail
twd_oracle_abort stranger-create-fail "ctl: stranger network create failed" 2
assert_file_contains "$GEN/stranger-create-fail/calls.log" \
  'network inspect -f {{.Id}} pw-itest-twd-det-stranger-create-fail-1_wake-egress' \
  "stranger-create-fail: the earlier RC-2 gate verifiably ran (logged inspect of the wake-egress name)"
twd_oracle_absent stranger-create-fail 'net/pw-itest-twd-det-stranger-create-fail-1_stranger'

# --- SOL-RECHECK3-01 identified-retention cases ---------------------------------
# Generation-independent oracles: identical on the pre-correction and
# candidate sources. On the pre-correction source the identity/handoff
# oracles FAIL (the intended RED); rc stays 1 and no foreign state is ever
# touched on either source.

# 1. UNKNOWN volume inspect across BOTH finalization passes, after a
#    verified owned probe-volume create and a LATER prerequisite failure.
twd_case unknown-inspect twd_plant_unknown_inspect
twd_diag_capture unknown-inspect
twd_oracle_abort unknown-inspect "ctl: foreign container create failed"
twd_oracle_calls unknown-inspect 'run --rm' 2
twd_oracle_zero unknown-inspect 'volume rm pw-itest-twd-det-unknown-inspect-1_palwarden-state'
assert_eq "$(twd_calls unknown-inspect 'volume inspect -f {{index .Labels "pw-probe.token"}} pw-itest-twd-det-unknown-inspect-1_palwarden-state')" "3" \
  "unknown-inspect: exactly one gate inspect plus TWO finalize inspects of the candidate (phase counts)"
assert_eq "$(grep -cF -- "$(printf 'TWD_RETENTION\tvolume-unknown\tpw-itest-twd-det-unknown-inspect-1_palwarden-state\twitness=fwd-det-unknown-inspect-1')" "$GEN/unknown-inspect/child.out" || true)" "2" \
  "unknown-inspect: bounded TWD_RETENTION-prefixed UNKNOWN row with the ORIGINAL witness emitted on BOTH passes (outer log, after child exit)"
twd_oracle_present unknown-inspect 'vol/pw-itest-twd-det-unknown-inspect-1_palwarden-state'
twd_oracle_file unknown-inspect 'vol/pw-itest-twd-det-unknown-inspect-1_palwarden-state/marker' 'SURVIVOR'

# 2. Ordinary REAL-DIRECTORY WORK + persistent owned removal failure + abort:
#    identifiers usable in the outer log AFTER the unmodified trap removed
#    the real WORK. A removed report path is NOT a pass.
twd_case real-work-retention twd_plant_real_work_removal_fail
twd_diag_capture real-work-retention
twd_oracle_abort real-work-retention "ctl: foreign container create failed"
assert_path_absent "$GEN/real-work-retention/work-real" \
  "real-work-retention: the UNMODIFIED production trap removed the ordinary real WORK directory"
assert_eq "$(grep -cF -- "$(printf 'TWD_RETENTION\tvolume\tpw-itest-twd-det-real-work-retention-1_palwarden-state\twitness=fwd-det-real-work-retention-1')" "$GEN/real-work-retention/child.out" || true)" "2" \
  "real-work-retention: retained owned identity with its creation witness survives real WORK removal in the outer log as structured prefixed rows (abort pass + EXIT-trap pass)"
twd_oracle_calls real-work-retention 'volume rm pw-itest-twd-det-real-work-retention-1_palwarden-state' 2
twd_oracle_present real-work-retention 'vol/pw-itest-twd-det-real-work-retention-1_palwarden-state'
twd_oracle_file real-work-retention 'vol/pw-itest-twd-det-real-work-retention-1_palwarden-state/marker' 'SURVIVOR'

# 3. REAL WORK, NORMAL exit, persistent removal failure: primary status
#    truthful (explicit finalization assertion, never 0-masked), identity
#    survives the real trap, exact duplicate-emission semantics.
twd_case real-work-normal-retention twd_plant_real_work_normal_retention
twd_diag_capture real-work-normal-retention
assert_eq "$TWD_RC" "1" "real-work-normal-retention: normal-exit finalization failure keeps the primary status nonzero (rc=$TWD_RC)"
assert_file_contains "$GEN/real-work-normal-retention/child.out" "finalization reported retained owned resources" \
  "real-work-normal-retention: the normal-path finalization assertion fires"
assert_eq "$(grep -cF -- "$(printf 'TWD_RETENTION\tvolume\tpw-itest-twd-det-real-work-normal-retention-1_palwarden-state\twitness=fwd-det-real-work-normal-retention-1')" "$GEN/real-work-normal-retention/child.out" || true)" "2" \
  "real-work-normal-retention: identity survives real WORK removal as prefixed rows (normal pass + EXIT-trap pass)"
assert_path_absent "$GEN/real-work-normal-retention/work-real" \
  "real-work-normal-retention: ordinary real WORK removed by the production trap"
twd_oracle_present real-work-normal-retention 'vol/pw-itest-twd-det-real-work-normal-retention-1_palwarden-state'

# 4. REAL WORK, clean normal exit: ordinary owned cleanup, NO false
#    retention, primary rc 0, zero resource residue.
twd_case real-work-clean twd_plant_real_work_clean
twd_diag_capture real-work-clean
assert_eq "$TWD_RC" "0" "real-work-clean: clean ordinary-WORK run exits 0 (rc=$TWD_RC)"
assert_eq "$(grep -cF 'TWD_RETENTION' "$GEN/real-work-clean/child.out" || true)" "0" \
  "real-work-clean: zero retention/unknown rows on a clean run (no false retention)"
assert_path_absent "$GEN/real-work-clean/work-real" \
  "real-work-clean: ordinary real WORK removed by the production trap"
assert_eq "$(grep -E '^\./(vol|net|ctr)/' "$GEN/real-work-clean/post.files" | grep -c 'pw-itest-twd-det-real-work-clean' || true)" "0" \
  "real-work-clean: zero synthetic-project resource residue after ordinary-WORK finalization"

# 5. Report I/O failure: every report append fails (report path is a
#    directory); the bounded witness and an explicit report-failure marker
#    still reach the outer log; primary status preserved.
twd_case report-io-fail twd_plant_report_io_fail
twd_diag_capture report-io-fail
twd_oracle_abort report-io-fail "ctl: foreign container create failed"
assert_file_contains "$GEN/report-io-fail/child.out" "$(printf 'TWD_RETENTION\treport-write-failed')" \
  "report-io-fail: a failed report write is reported as a bounded structured marker, never silent"
assert_file_contains "$GEN/report-io-fail/child.out" \
  "$(printf 'TWD_RETENTION\tvolume\tpw-itest-twd-det-report-io-fail-1_palwarden-state\twitness=fwd-det-report-io-fail-1')" \
  "report-io-fail: the bounded witness row is preserved on the outer log despite the report failure"
twd_oracle_present report-io-fail 'vol/pw-itest-twd-det-report-io-fail-1_palwarden-state'

# 6. Append-fault survivor on REAL WORK: the created-but-unregistered owned
#    volume is identified WITHOUT a fabricated token and survives the
#    ordinary trap in the outer log.
twd_case append-fault-survivor twd_plant_append_fault_survivor
twd_diag_capture append-fault-survivor
twd_oracle_abort append-fault-survivor "ctl: own volume create failed"
twd_oracle_zero append-fault-survivor 'run --rm'
twd_oracle_present append-fault-survivor 'vol/pw-itest-twd-det-append-fault-survivor-1_palworld-server'
assert_eq "$(grep -cF -- "$(printf 'TWD_RETENTION\tvolume-retained-unwitnessed\tpw-itest-twd-det-append-fault-survivor-1_palworld-server\tcreation-attempted;token-unrecorded')" "$GEN/append-fault-survivor/child.out" || true)" "2" \
  "append-fault-survivor: survivor identified from the creation-attempt ledger, no fabricated token, surviving real WORK removal as prefixed rows (abort pass + EXIT-trap pass)"
assert_eq "$(grep -cF 'fwd-det-append-fault-survivor-1' "$GEN/append-fault-survivor/child.out" || true)" "0" \
  "append-fault-survivor: no token witness is claimed for the unreturned-token survivor"
assert_path_absent "$GEN/append-fault-survivor/work-real" \
  "append-fault-survivor: ordinary real WORK removed; identification lives in the outer log only"

# SOURCE-TIER guard (RET-PLAN1-04, generation-independent): removal requires
# a NONEMPTY exact ownership token. On the pre-correction source this fails
# (the empty-token equality seam is present); it is part of the RED, not a
# setup condition.
# shellcheck disable=SC2016  # literal source-string check, not a command substitution
assert_file_contains "$TWD_SOURCE" '[ -n "$FTOK" ]' \
  "source-tier: volume removal is gated on a NONEMPTY exact ownership token (no tokenless removal seam)"

assert_report
