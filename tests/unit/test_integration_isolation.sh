#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# Regression for tests/lib/integration.sh — the shared isolation helpers the
# integration suites use. Two tiers:
#
#   * stub tier (always): a PATH-stubbed `docker` driven by state files, so
#     reserve/track/cleanup semantics and the exact argv they emit are asserted
#     without touching any daemon.
#   * real-Docker controls (RUN_INTEGRATION=1 + docker only): positive-control
#     resources CREATED BY THIS SUITE (unique names, recorded IDs/tokens,
#     removed by exact identity at the end) prove a pre-existing sentinel
#     survives a refused collision, a refused launch and a full cleanup pass,
#     that unknown identities are never removed, and that an owned
#     success/failure setup cleans exactly its own resources. Pre-existing
#     daemon state is never adopted or removed.
#
# Ownership contract pinned here (S5C-01/S5C-02):
#   * a volume is only removable while it still carries the creation-time
#     ownership token written by its own `docker volume create` — a same-name
#     replacement (identical name-derived Mountpoint, different incarnation)
#     survives cleanup with its data intact;
#   * a compose project reservation grants NO deletion authority: a labeled
#     resource that was never individually registered survives, while the
#     registered project container/network/volume are still cleaned.
#
# The stub tier never needs docker; the real tier is skipped (not failed) when
# docker or the pinned control image is unavailable, and says so.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/itest-iso.XXXXXX")"
chmod 700 "$WORK"
cleanup_work() { rm -rf "$WORK" 2>/dev/null || true; }
trap cleanup_work EXIT

# --- RED gate: the helper must exist (missing helper is the RED, not setup) ---
HELPER="$DIR/../lib/integration.sh"
if [ -f "$HELPER" ]; then
  # shellcheck source=tests/lib/integration.sh
  source "$HELPER"
  HELPER_OK=1
else
  fail "helper missing (RED): tests/lib/integration.sh"
  HELPER_OK=0
fi

# --- docker stub (unit tier) ---------------------------------------------------
# Logs every argv line; behavior comes from state files under $STUB_STATE.
# Volume state: mp.<name> (existence + name-derived Mountpoint) and
# tok.<name> (the pw-itest.owner creation token). `create.adopt` simulates the
# idempotent-create race: create succeeds but does NOT relabel (measured on
# Docker 26.1.5), so no token file is written.
STUB_STATE="$WORK/state"
STUB_LOG="$WORK/docker.log"
export STUB_STATE STUB_LOG
mkdir -p "$STUB_STATE"
: > "$STUB_LOG"
cat > "$WORK/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
sub="$1 $2"
case "$sub" in
  "inspect -f")
    name="$4"
    if [ -f "$STUB_STATE/id.$name" ]; then cat "$STUB_STATE/id.$name"; exit 0; fi
    exit 1 ;;
  "inspect --type")
    name="$6"   # inspect --type container -f <fmt> <name>
    if [ -f "$STUB_STATE/id.$name" ]; then cat "$STUB_STATE/id.$name"; exit 0; fi
    exit 1 ;;
  "volume inspect")
    if [ "$3" = "-f" ]; then name="$5"; fmt="$4"; else name="$3"; fmt=""; fi
    [ -f "$STUB_STATE/mp.$name" ] || exit 1
    case "$fmt" in
      *Labels*)
        if [ -f "$STUB_STATE/tok.$name" ]; then cat "$STUB_STATE/tok.$name"; fi
        exit 0 ;;
      *) cat "$STUB_STATE/mp.$name"; exit 0 ;;
    esac ;;
  "volume create")
    label=""; name=""
    shift 2
    while [ $# -gt 0 ]; do
      case "$1" in
        --label) label="$2"; shift 2 ;;
        *) name="$1"; shift ;;
      esac
    done
    printf '/mnt/%s' "$name" > "$STUB_STATE/mp.$name"
    if [ ! -f "$STUB_STATE/create.adopt" ]; then
      case "$label" in pw-itest.owner=*) printf '%s' "${label#pw-itest.owner=}" > "$STUB_STATE/tok.$name" ;; esac
    fi
    printf '%s\n' "$name"
    exit 0 ;;
  "network inspect")
    name="$5"
    if [ -f "$STUB_STATE/nid.$name" ]; then cat "$STUB_STATE/nid.$name"; exit 0; fi
    exit 1 ;;
  "image inspect")
    name="$3"
    if [ -f "$STUB_STATE/img.$name" ]; then exit 0; fi
    exit 1 ;;
  "run -d")
    [ -f "$STUB_STATE/run.fail" ] && exit 1
    name=""
    while [ $# -gt 0 ]; do [ "$1" = "--name" ] && name="$2"; shift; done
    printf 'stubid-%s\n' "$name"
    exit 0 ;;
  "rm -f")
    # Removal is keyed by the RECORDED ID (the repaired helper removes by
    # exact ID); a name argument still works for the pre-repair helper.
    arg="$3"
    if [ -f "$STUB_STATE/id.$arg" ]; then rm -f "$STUB_STATE/id.$arg"; exit 0; fi
    for f in "$STUB_STATE"/id.*; do
      [ -f "$f" ] && [ "$(cat "$f")" = "$arg" ] && { rm -f "$f"; exit 0; }
    done
    exit 1 ;;
  "volume rm")
    rm -f "$STUB_STATE/mp.$3" "$STUB_STATE/tok.$3"; exit 0 ;;
  "network rm")
    # Same ID-keyed removal as containers; name-keyed for the pre-repair helper.
    arg="$3"
    if [ -f "$STUB_STATE/nid.$arg" ]; then rm -f "$STUB_STATE/nid.$arg"; exit 0; fi
    for f in "$STUB_STATE"/nid.*; do
      [ -f "$f" ] && [ "$(cat "$f")" = "$arg" ] && { rm -f "$f"; exit 0; }
    done
    exit 1 ;;
  "network create")
    # Real `network create` refuses an existing name and prints the FULL new
    # ID on stdout; labels are recorded for inspection.
    label="" name=""
    shift 2
    while [ $# -gt 0 ]; do
      case "$1" in
        --label) label="$2"; shift 2 ;;
        *) name="$1"; shift ;;
      esac
    done
    [ -f "$STUB_STATE/nid.$name" ] && exit 1
    printf 'stubnet-%s\n' "$name" > "$STUB_STATE/nid.$name"
    [ -n "$label" ] && printf '%s' "$label" > "$STUB_STATE/nlabel.$name"
    printf 'stubnet-%s\n' "$name"
    exit 0 ;;
  "rmi "*|"rmi --")
    exit 0 ;;
  "ps -aq")
    [ -f "$STUB_STATE/ps" ] && cat "$STUB_STATE/ps"
    exit 0 ;;
  "volume ls")
    [ -f "$STUB_STATE/vols" ] && cat "$STUB_STATE/vols"
    exit 0 ;;
  "network ls")
    [ -f "$STUB_STATE/nets" ] && cat "$STUB_STATE/nets"
    exit 0 ;;
esac
case "$1" in
  compose) exit 0 ;;
  rmi) exit 0 ;;
esac
exit 0
SH
chmod +x "$WORK/docker"

if [ "$HELPER_OK" = 1 ]; then
# --- scratch semantics ----------------------------------------------------------
( unset TMPDIR; itest_scratch t ) >"$WORK/e1" 2>&1
assert_ne "$?" "0" "scratch: refuses an unset TMPDIR (host /tmp is forbidden)"
assert_file_contains "$WORK/e1" "TMPDIR" "scratch: the refusal names TMPDIR"
env TMPDIR= bash -c "source '$HELPER'; itest_scratch t" >"$WORK/e2" 2>&1
assert_ne "$?" "0" "scratch: refuses an explicitly empty TMPDIR"
mkdir -p "$WORK/tmp"
TMPDIR="$WORK/tmp" itest_scratch t >"$WORK/e3" 2>&1
assert_eq "$?" "0" "scratch: honors a configured TMPDIR"
assert_contains "$(cat "$WORK/e3")" "$WORK/tmp/" "scratch: lands under the configured TMPDIR"
SP="$(cat "$WORK/e3")"
assert_eq "$(stat -c '%a' "$SP")" "700" "scratch: fresh dir is mode 0700"
if [ "${#SP}" -lt 108 ]; then pass "scratch: path stays under the 108-byte AF_UNIX budget"
else fail "scratch: path too long ($SP)"; fi
assert_file_exists "$SP/owned.tsv" "scratch: ownership registry created"
# PYTHONPYCACHEPREFIX must be exported by the helper.
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
assert_eq "${PYTHONPYCACHEPREFIX:-unset}" "$ITEST_SCRATCH/pycache" \
  "scratch: exports PYTHONPYCACHEPREFIX under scratch"

# --- identity: concurrent identities distinct ------------------------------------
A="$(itest_id)"; B="$(itest_id)"
assert_ne "$A" "$B" "id: two identities differ"

# --- reserve: collision checks (stub tier) ---------------------------------------
PATH_SAVE="$PATH"
export PATH="$WORK:$PATH_SAVE"
printf 'stubid-taken' > "$STUB_STATE/id.taken"
itest_reserve_container taken; assert_ne "$?" "0" "reserve: refuses an existing container name"
itest_reserve_container fresh; assert_eq "$?" "0" "reserve: allows a free container name"
printf '/mnt/x' > "$STUB_STATE/mp.takenvol"
itest_reserve_volume takenvol; assert_ne "$?" "0" "reserve: refuses an existing volume"
itest_reserve_volume freshvol; assert_eq "$?" "0" "reserve: allows a free volume"
printf 'nid1' > "$STUB_STATE/nid.takenet"
itest_reserve_network takenet; assert_ne "$?" "0" "reserve: refuses an existing network"
printf '' > "$STUB_STATE/img.takentag"
itest_reserve_image takentag; assert_ne "$?" "0" "reserve: refuses an existing image tag"
printf 'abc\n' > "$STUB_STATE/ps"
itest_reserve_project proj1; assert_ne "$?" "0" "reserve: refuses a project with existing containers"
rm -f "$STUB_STATE/ps"; printf 'proj1_v\n' > "$STUB_STATE/vols"
itest_reserve_project proj1; assert_ne "$?" "0" "reserve: refuses a project with existing volumes"
rm -f "$STUB_STATE/vols"
itest_reserve_project proj1; assert_eq "$?" "0" "reserve: allows a clean project"
# A compose project also OWNS its <project>_* networks (compose adopts an
# existing labeled network on up) — a pre-existing one is a collision too.
printf 'proj2_default\n' > "$STUB_STATE/nets"
itest_reserve_project proj2; assert_ne "$?" "0" "reserve: refuses a project with existing networks"
rm -f "$STUB_STATE/nets"
itest_reserve_project proj2; assert_eq "$?" "0" "reserve: allows a project once its networks are free"

# --- run: collision check BEFORE mutation, actual ID recorded --------------------
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
: > "$STUB_LOG"
itest_run taken img >/dev/null; assert_ne "$?" "0" "run: a taken name is refused"
assert_eq "$(grep -c 'run -d' "$STUB_LOG")" "0" "run: a refused name never reaches docker run"
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
: > "$STUB_LOG"
ID="$(itest_run fresh1 img)"
assert_eq "$ID" "stubid-fresh1" "run: returns the actual created ID"
assert_file_contains "$ITEST_OWNED" "container	fresh1	stubid-fresh1" "run: registry records the exact ID"
if grep -q 'inspect' "$STUB_LOG" && grep -q 'run -d' "$STUB_LOG" && \
   [ "$(grep -n 'inspect' "$STUB_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n 'run -d' "$STUB_LOG" | head -1 | cut -d: -f1)" ]; then
  pass "run: collision check precedes mutation"
else
  fail "run: collision check must precede docker run"
fi
# failed setup: nothing tracked
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
touch "$STUB_STATE/run.fail"
itest_run fresh2 img >/dev/null; assert_ne "$?" "0" "run: a failed docker run is a setup failure"
assert_eq "$(grep -c fresh2 "$ITEST_OWNED")" "0" "run: a failed run records no ownership"
rm -f "$STUB_STATE/run.fail"

# --- cleanup: identity-verified, exact IDs only ----------------------------------
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
printf 'stubid-mine' > "$STUB_STATE/id.mine"
itest_track container mine stubid-mine
printf 'stubid-other' > "$STUB_STATE/id.hijacked"
itest_track container hijacked stubid-recorded   # name now points at a DIFFERENT id
: > "$STUB_LOG"
itest_cleanup
assert_path_absent "$STUB_STATE/id.mine" "cleanup: removes the owned container (identity matched)"
assert_file_exists "$STUB_STATE/id.hijacked" "cleanup: a name whose ID no longer matches is left alone"
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
: > "$STUB_LOG"
itest_cleanup
assert_eq "$(wc -l < "$STUB_LOG")" "0" "cleanup: an empty registry issues no docker calls at all"
# images: untag only, never force
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_track image mytag:run tag
: > "$STUB_LOG"
itest_cleanup
assert_eq "$(grep -c 'rmi mytag:run' "$STUB_LOG")" "1" "cleanup: untags the owned image tag"
assert_eq "$(grep -c 'rmi -f' "$STUB_LOG")" "0" "cleanup: never force-removes images"

# --- volumes: creation-time ownership token (S5C-01) ------------------------------
# create records the token and cleanup removes the matching incarnation.
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
: > "$STUB_LOG"
itest_create_volume tokvol; assert_eq "$?" "0" "vol: create+track succeeds"
TOKVOL="$(awk -F'\t' '$1=="volume" && $2=="tokvol" {print $3}' "$ITEST_OWNED")"
assert_ne "$TOKVOL" "" "vol: registry records a creation token"
assert_file_contains "$STUB_LOG" "volume create --label pw-itest.owner=$TOKVOL tokvol" \
  "vol: the token is written by the creating docker volume create call"
itest_cleanup
assert_path_absent "$STUB_STATE/mp.tokvol" "vol: owned volume removed on token match"
# collision: a pre-existing volume is refused, never adopted or removed
printf '/mnt/adoptvol' > "$STUB_STATE/mp.adoptvol"
itest_create_volume adoptvol >/dev/null 2>&1
assert_ne "$?" "0" "vol: create refuses an existing volume name"
assert_file_exists "$STUB_STATE/mp.adoptvol" "vol: refused collision leaves the pre-existing volume in place"
assert_eq "$(grep -c 'volume	adoptvol' "$ITEST_OWNED")" "0" "vol: a refused collision records no ownership"
# race adoption (create succeeds WITHOUT relabelling): fail closed, leave it
touch "$STUB_STATE/create.adopt"
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_create_volume racevol >/dev/null 2>&1
assert_ne "$?" "0" "vol: idempotent-create adoption is refused (no token landed)"
assert_eq "$(grep -c 'volume	racevol' "$ITEST_OWNED")" "0" "vol: adoption records no ownership"
assert_file_exists "$STUB_STATE/mp.racevol" "vol: the adopted volume is left exactly where it is"
rm -f "$STUB_STATE/create.adopt"
# S5C-01 core: a same-name REPLACEMENT (new incarnation, different/absent
# token, identical name-derived Mountpoint) must survive cleanup untouched.
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_create_volume repvol >/dev/null
printf 'someone-elses-creation' > "$STUB_STATE/tok.repvol"
: > "$STUB_LOG"
itest_cleanup
assert_eq "$(grep -c 'volume rm repvol' "$STUB_LOG")" "0" "vol: cleanup never removes a replaced volume"
assert_file_exists "$STUB_STATE/mp.repvol" "S5C-01: same-name replacement volume survives tracked-volume cleanup"
# unknown provenance is never adopted: missing or mismatched token = refusal
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_track_volume novol "" >/dev/null 2>&1
assert_ne "$?" "0" "vol: tracking without a creation token is refused"
printf '/mnt/plainvol' > "$STUB_STATE/mp.plainvol"
itest_track_volume plainvol wrong-token >/dev/null 2>&1
assert_ne "$?" "0" "vol: tracking with a mismatched token is refused"
assert_file_exists "$STUB_STATE/mp.plainvol" "vol: a token-mismatch refusal leaves the volume alone"
# an empty recorded identity fails closed at cleanup
itest_track volume emptyvol ""
: > "$STUB_LOG"
itest_cleanup
assert_eq "$(grep -c 'volume rm emptyvol' "$STUB_LOG")" "0" "vol: empty recorded identity fails closed"
# mid-suite removal: tracked + identity-matched only
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_create_volume rmvol >/dev/null
itest_remove_volume rmvol; assert_eq "$?" "0" "remove: tracked identity-matched volume is removed"
assert_path_absent "$STUB_STATE/mp.rmvol" "remove: the volume is actually gone"
itest_remove_volume nevertracked >/dev/null 2>&1
assert_ne "$?" "0" "remove: an untracked volume is refused"
itest_create_volume swapvol >/dev/null
printf 'other-incarnation' > "$STUB_STATE/tok.swapvol"
itest_remove_volume swapvol >/dev/null 2>&1
assert_ne "$?" "0" "remove: a replaced volume is refused"
assert_file_exists "$STUB_STATE/mp.swapvol" "remove: the replaced volume is left intact"
# mid-suite CONTAINER removal: the same provenance gate (S5CO-03)
itest_track container gone-c stubid-gone
printf 'stubid-gone' > "$STUB_STATE/id.gone-c"
: > "$STUB_LOG"
itest_remove_container gone-c; assert_eq "$?" "0" "remove: tracked identity-matched container is removed"
# SOLI-02: removal targets the RECORDED ID, never the name — if the name were
# re-occupied between the identity check and the rm, an ID-targeted removal
# fails (leak) instead of deleting the unknown occupant.
assert_eq "$(grep -c 'rm -f stubid-gone' "$STUB_LOG")" "1" "remove: the matched container removal targets the recorded ID"
assert_eq "$(grep -c 'rm -f gone-c' "$STUB_LOG")" "0" "remove: no name-targeted container removal"
: > "$STUB_LOG"
itest_remove_container nevertracked-c >/dev/null 2>&1
assert_ne "$?" "0" "remove: an untracked container is refused"
assert_eq "$(grep -c 'rm -f nevertracked-c' "$STUB_LOG")" "0" "remove: refusal issues no docker rm"
printf 'stubid-swapc' > "$STUB_STATE/id.swapc"
itest_track container swapc stubid-orig-c
: > "$STUB_LOG"
itest_remove_container swapc >/dev/null 2>&1
assert_ne "$?" "0" "remove: a replaced container is refused"
assert_eq "$(grep -c 'rm -f swapc' "$STUB_LOG")" "0" "remove: the replaced container is left intact"
printf 'stubid-gone2' > "$STUB_STATE/id.gone2-c"
itest_track container gone2-c stubid-gone2
rm -f "$STUB_STATE/id.gone2-c"
itest_remove_container gone2-c >/dev/null 2>&1
assert_ne "$?" "0" "remove: an already-absent tracked container reports gone without issuing rm"
assert_eq "$(grep -c 'rm -f gone2-c' "$STUB_LOG")" "0" "remove: gone container issues no docker rm"

# --- project: reservation grants NO deletion authority (S5C-02) -------------------
# A file-less `docker compose -p X down` fails ("no configuration file
# provided") and LEAKS the project network — measured live — so cleanup must
# never shell out to compose; and a LIVE project-label scan must never itself
# grant deletion authority: presence after reserve + shared label is
# membership, not creation proof.
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_track_project projx
printf 'cid1\ncid2\n' > "$STUB_STATE/ps"
printf 'nid1\n' > "$STUB_STATE/nets"
printf 'vol1\n' > "$STUB_STATE/vols"
: > "$STUB_LOG"
itest_cleanup
assert_eq "$(grep -c 'rm -f cid' "$STUB_LOG")" "0" "project: cleanup removes no labeled container it never registered"
assert_eq "$(grep -c 'network rm nid1' "$STUB_LOG")" "0" "project: cleanup removes no labeled network it never registered"
assert_eq "$(grep -c 'volume rm vol1' "$STUB_LOG")" "0" "project: cleanup removes no labeled volume it never registered"
assert_eq "$(grep -c '^compose ' "$STUB_LOG")" "0" "cleanup: project pass never shells out to compose"
rm -f "$STUB_STATE/ps" "$STUB_STATE/nets" "$STUB_STATE/vols"
# Registered project resources ARE cleaned (identity-verified), while an
# unregistered post-reserve labeled victim survives in the same scan results.
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
itest_track_project projy
printf 'stubid-myc' > "$STUB_STATE/id.myc"
itest_track container myc stubid-myc
printf 'nid-mine' > "$STUB_STATE/nid.mynet"
itest_track network mynet nid-mine
itest_create_volume myvol >/dev/null
printf 'victim-nid' > "$STUB_STATE/nid.victimnet"   # same project label, never registered
printf 'cid1\n' > "$STUB_STATE/ps"
printf 'victimnet\n' > "$STUB_STATE/nets"
printf 'victimvol\n' > "$STUB_STATE/vols"
: > "$STUB_LOG"
itest_cleanup
assert_path_absent "$STUB_STATE/id.myc" "project: registered container is removed"
assert_path_absent "$STUB_STATE/nid.mynet" "project: registered network is removed"
assert_path_absent "$STUB_STATE/mp.myvol" "project: registered volume is removed"
assert_eq "$(grep -c 'rm -f stubid-myc' "$STUB_LOG")" "1" "project: registered container removal targets the recorded ID"
assert_eq "$(grep -c 'network rm nid-mine' "$STUB_LOG")" "1" "project: registered network removal targets the recorded ID"
assert_eq "$(grep -c 'network rm mynet' "$STUB_LOG")" "0" "project: no name-targeted network removal"
assert_file_exists "$STUB_STATE/nid.victimnet" "S5C-02: unregistered post-reserve labeled network survives"
assert_eq "$(grep -c 'volume rm victimvol' "$STUB_LOG")" "0" "S5C-02: unregistered post-reserve labeled volume is untouched"
rm -f "$STUB_STATE/ps" "$STUB_STATE/nets" "$STUB_STATE/vols"

# --- SOLI-02: creation-boundary network ID, pre-up gate, down audit (stub tier) --
# Missing helper functions are the RED (helper absent), matching this file's
# convention; with the repaired helper these pin the exact gate semantics.
if [ "$HELPER_OK" = 1 ]; then
  if declare -F itest_create_network >/dev/null 2>&1; then
    : > "$STUB_LOG"
    NC_ID="$(itest_create_network nc-a)"
    assert_eq "$NC_ID" "stubnet-nc-a" "create_network: prints the FULL ID the creating call returned"
    assert_file_contains "$ITEST_OWNED" "$(printf 'network\tnc-a\tstubnet-nc-a')" \
      "create_network: records the creation-returned ID in the registry"
    assert_eq "$(grep -c 'network rm' "$STUB_LOG")" "0" "create_network: issues no removals"
    # Collision: an existing name is refused, never adopted, never removed.
    printf 'nid-other\n' > "$STUB_STATE/nid.nc-b"
    : > "$STUB_LOG"
    itest_create_network nc-b >/dev/null 2>"$WORK/ncb.err"; rc=$?
    assert_ne "$rc" "0" "create_network: refuses a colliding name (never adopts the occupant)"
    assert_file_contains "$WORK/ncb.err" "refusing to adopt" "create_network: the refusal says why"
    assert_eq "$(cat "$STUB_STATE/nid.nc-b")" "nid-other" "create_network: the colliding occupant is untouched"
    assert_eq "$(grep -cE 'network (create|rm)' "$STUB_LOG")" "0" "create_network: the refusal issues no create and no removal"
    assert_eq "$(grep -c "$(printf 'network\tnc-b\t')" "$ITEST_OWNED")" "0" \
      "create_network: the refusal records nothing"
    # verify: the exact-incarnation gate.
    itest_verify_network nc-a >/dev/null 2>&1
    assert_eq "$?" "0" "verify_network: passes for the recorded incarnation"
    printf 'nid-swapped\n' > "$STUB_STATE/nid.nc-a"
    itest_verify_network nc-a >/dev/null 2>&1
    assert_ne "$?" "0" "verify_network: refuses a replaced incarnation"
    printf 'stubnet-nc-a\n' > "$STUB_STATE/nid.nc-a"
    itest_verify_network never-created >/dev/null 2>&1
    assert_ne "$?" "0" "verify_network: refuses a missing network"
    itest_verify_network nc-b >/dev/null 2>&1
    assert_ne "$?" "0" "verify_network: refuses an unregistered name (no adoption)"
    # ensure: the pre-up gate (RC-2).
    : > "$STUB_LOG"
    itest_ensure_network nc-a >/dev/null 2>&1
    assert_eq "$?" "0" "ensure_network: passes through while the recorded incarnation holds the name"
    assert_eq "$(grep -cE 'network (create|rm)' "$STUB_LOG")" "0" "ensure_network: owned-incarnation path issues no create/rm"
    printf 'nid-swapped\n' > "$STUB_STATE/nid.nc-a"
    : > "$STUB_LOG"
    itest_ensure_network nc-a >/dev/null 2>&1
    assert_ne "$?" "0" "ensure_network: refuses BEFORE attach when the name answers with a different ID"
    assert_eq "$(grep -cE 'network (create|rm)' "$STUB_LOG")" "0" "ensure_network: the refusal issues no create and no removal"
    assert_eq "$(cat "$STUB_STATE/nid.nc-a")" "nid-swapped" "ensure_network: the unknown occupant survives untouched"
    printf 'stubnet-nc-a\n' > "$STUB_STATE/nid.nc-a"
    itest_ensure_network nc-fresh >/dev/null 2>&1
    assert_eq "$?" "0" "ensure_network: creates a genuinely absent network through the boundary"
    assert_file_contains "$ITEST_OWNED" "$(printf 'network\tnc-fresh\tstubnet-nc-fresh')" \
      "ensure_network: the new incarnation is recorded at creation"
    # membership audit: the visibility gate for destructive compose down (RC-1).
    printf 'cid-1\ncid-2\n' > "$STUB_STATE/ps"
    printf 'container\tn1\tcid-1\ncontainer\tn2\tcid-2\n' >> "$ITEST_OWNED"
    itest_project_members_registered proj >/dev/null 2>&1
    assert_eq "$?" "0" "members: passes while every live member is a recorded creation"
    printf 'cid-1\ncid-2\ncid-3\n' > "$STUB_STATE/ps"
    itest_project_members_registered proj >"$WORK/memb.err" 2>&1
    assert_ne "$?" "0" "members: one unregistered member refuses the destructive down"
    assert_file_contains "$WORK/memb.err" "cid-3" "members: the refusal names the unregistered member"
    : > "$STUB_STATE/ps"
    itest_project_members_registered proj >/dev/null 2>&1
    assert_eq "$?" "0" "members: an empty membership set passes (nothing to protect)"
    rm -f "$STUB_STATE/ps"
  else
    fail "itest_create_network missing (RED — creation-boundary helper absent)"
    fail "itest_verify_network missing (RED — incarnation verification helper absent)"
    fail "itest_ensure_network missing (RED — pre-up gate absent)"
    fail "itest_project_members_registered missing (RED — down membership audit absent)"
  fi
fi

# --- SOLN-01: a refused pre-up gate must ABORT before compose (actual callers) --
# SOLN-01: `gate || fail "…"` does NOT abort — fail() only counts and prints —
# so a refused network-identity gate fell through into the following compose
# up/force-recreate, attaching to an unknown same-name occupant anyway. These
# controls extract the ACTUAL gate+up blocks from the three integration
# callers (pattern-anchored on the refusal message + end anchor, so they
# survive line shifts) and run each in a SUBSHELL against planted network
# identities, with `docker compose` a LOGGING STUB (exit 0, nothing created):
# the property under test is the caller's control flow — a refused gate must
# terminate BEFORE compose is invoked (nonzero rc, zero `up` invocations) and
# a valid owned gate must reach its up exactly once. The subshell keeps the
# fragment's own fail()/assert_report() out of this suite's tally and an
# aborting `exit` from killing the suite; per-site logs are kept under
# $WORK/soln01/log. Compose's attach behaviour itself is NOT exercised here
# (it is stubbed); real-daemon identity is exercised by the RUN_INTEGRATION
# control below and by test_integration_teardown.sh.
if [ "$HELPER_OK" = 1 ]; then
  SOLN="$WORK/soln01"
  mkdir -p "$SOLN/state" "$SOLN/frag" "$SOLN/log" "$SOLN/bin"
  SOLN_STATE="$SOLN/state" SOLN_LOG="$SOLN/log/docker.log"
  SOLN_COMPOSE_LOG="$SOLN/log/compose.log"
  export SOLN_STATE SOLN_LOG SOLN_COMPOSE_LOG
  : > "$SOLN_LOG"; : > "$SOLN_COMPOSE_LOG"
  # Dedicated docker stub on its own PATH entry with its own registry:
  # networks are state files, `compose` only logs. The suite's shared stub
  # is not modified.
  cat > "$SOLN/bin/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SOLN_LOG"
if [ "$1" = compose ]; then printf '%s\n' "$*" >> "$SOLN_COMPOSE_LOG"; exit 0; fi
case "$1 $2" in
  "network inspect")
    if [ -f "$SOLN_STATE/nid.$5" ]; then cat "$SOLN_STATE/nid.$5"; exit 0; fi
    exit 1 ;;
  "network create")
    name="${*: -1}"
    [ -f "$SOLN_STATE/nid.$name" ] && exit 1
    printf 'stubnet-%s\n' "$name" > "$SOLN_STATE/nid.$name"
    printf 'stubnet-%s\n' "$name"; exit 0 ;;
  "network rm")
    if [ -f "$SOLN_STATE/nid.$3" ]; then rm -f "$SOLN_STATE/nid.$3"; exit 0; fi
    for f in "$SOLN_STATE"/nid.*; do
      [ -f "$f" ] && [ "$(cat "$f")" = "$3" ] && { rm -f "$f"; exit 0; }
    done
    exit 1 ;;
esac
exit 0
SH
  chmod +x "$SOLN/bin/docker"
  SOLN_PATH_SAVE="$PATH" SOLN_OWNED_SAVE="$ITEST_OWNED"
  export PATH="$SOLN/bin:$PATH"
  ITEST_OWNED="$SOLN/owned.tsv"; export ITEST_OWNED; : > "$ITEST_OWNED"

  soln_extract() { # <file> <msg-anchor> <end-anchor> <out>: the ACTUAL block
    local f="$1" msg="$2" end="$3" out="$4" m s e
    m="$(grep -nF -- "$msg" "$f" | head -1 | cut -d: -f1)"
    [ -n "$m" ] || return 1
    s="$m"
    while [ "$s" -ge 1 ]; do
      case "$(sed -n "${s}p" "$f")" in
        itest_ensure_network*|pre_up_gate*) break ;;
        *) s=$((s-1)) ;;
      esac
    done
    [ "$s" -ge 1 ] || return 1
    e="$(awk -v n="$m" -v end="$end" 'NR>=n && index($0,end){print NR; exit}' "$f")"
    [ -n "$e" ] || return 1
    sed -n "${s},${e}p" "$f" > "$out" || return 1
    grep -qE 'up -d' "$out" || return 1
    grep -qE '^(itest_ensure_network|pre_up_gate)' "$out"
  }

  # The gate FUNCTIONS themselves, extracted from the callers (not rewritten).
  awk '/^pre_up_gate\(\) \{/,/^\}/' "$REPO/tests/integration/test_discord_wake.sh" \
    > "$SOLN/frag/pre_up_gate.sh"
  if [ -s "$SOLN/frag/pre_up_gate.sh" ] \
     && grep -q 'itest_ensure_network' "$SOLN/frag/pre_up_gate.sh"; then
    pass "soln01 extract: actual pre_up_gate() definition taken from the discord caller"
  else
    fail "soln01 extract: pre_up_gate() extraction failed (harness gap, not evidence)"
  fi
  awk '/^dc\(\) \{/,/^\}/' "$REPO/tests/integration/test_persistence.sh" \
    > "$SOLN/frag/dc.sh"
  if [ -s "$SOLN/frag/dc.sh" ] && grep -q 'docker compose' "$SOLN/frag/dc.sh"; then
    pass "soln01 extract: actual dc() definition taken from the persistence caller"
  else
    fail "soln01 extract: dc() extraction failed (harness gap, not evidence)"
  fi

  soln_envfile() { # <kind> <base> -> env file for the fragment subshell
    local kind="$1" base="$2" ef
    ef="$SOLN/log/env.${kind}.${base}"
    {
      printf 'SCRATCH="%s"\n' "$SOLN"
      printf 'NET_DEFAULT="%s"\nNET_EGRESS="%s"\n' "$base" "$base"
      printf 'PROJECT="%s"\n' "$base"
      printf 'COMPOSE="%s/fixture-compose.yaml"\n' "$SOLN"
      printf 'CO="docker compose --project-name %s -f %s/base.yaml -f %s/overlay.yaml"\n' \
             "$base" "$SOLN" "$SOLN"
      printf "CO2=\"\$CO -f %s/fix2.yaml\"\nCO3=\"\$CO -f %s/fix3.yaml\"\n" "$SOLN" "$SOLN"
      # dc() scaffolding: the real dc_env is `env -i PATH=…`, which would
      # strip the stub PATH and send the fragment to the real daemon. The
      # property under test is gate→up CONTROL FLOW, not env hygiene, and
      # the compose call is a logging stub either way.
      printf 'declare -a dc_env=(env)\n'
      case "$kind" in
        D) printf 'source "%s/frag/pre_up_gate.sh"\n' "$SOLN" ;;
        P) printf 'source "%s/frag/dc.sh"\n' "$SOLN" ;;
      esac
    } > "$ef"
    printf '%s\n' "$ef"
  }
  soln_plant() { # <name> <owned|replacement|unregistered|empty-record|missing>
    local n="$1" c="$2"
    case "$c" in
      owned) itest_create_network "$n" >/dev/null ;;
      replacement)
        itest_create_network "$n" >/dev/null || return 1
        # A's registry line stays (stale); the live name now answers with a
        # DIFFERENT unregistered incarnation — the SOLI-02 replacement class.
        printf 'foreign-%s\n' "$n" > "$SOLN_STATE/nid.$n" ;;
      unregistered) printf 'foreign-%s\n' "$n" > "$SOLN_STATE/nid.$n" ;;
      empty-record)
        # Unreadable/empty recorded identity against a live network: the
        # empty token fails closed, the name is refused, never adopted.
        printf 'network\t%s\t\n' "$n" >> "$ITEST_OWNED"
        printf 'foreign-%s\n' "$n" > "$SOLN_STATE/nid.$n" ;;
      missing)
        # Recorded but vanished: NOT a refusal — the boundary recreates and
        # the up legitimately runs (asserted as a positive below).
        printf 'network\t%s\tstale-id\n' "$n" >> "$ITEST_OWNED" ;;
    esac
  }
  soln_clear() { # drop this run's registry lines + stub state (own scratch)
    local n="$1"
    grep -vF -- "$(printf '\t%s\t' "$n")" "$ITEST_OWNED" > "$ITEST_OWNED.tmp" || true
    mv "$ITEST_OWNED.tmp" "$ITEST_OWNED"
    rm -f "$SOLN_STATE/nid.$n"
  }
  soln_run() { # <frag> <env> <tag> -> SOLN_RC, SOLN_UPS
    : > "$SOLN_COMPOSE_LOG"
    ( set +e; source "$2"; source "$1" ) > "$SOLN/log/$3.out" 2>&1
    SOLN_RC=$?
    SOLN_UPS="$(grep -cE '(^|[[:space:]])up([[:space:]]|$)' "$SOLN_COMPOSE_LOG" || true)"
  }

  # Every ACTUAL up/force-recreate site in the three callers: tag|kind|msg|end.
  # 4 already-aborting guards (dw3, dw10, dw14, pe1) + the 7 SOLN-01 sites,
  # incl. the CO2/CO3 variants and the persistence third up.
  for site in \
    "dw3|D|3: fixture network creation/gate failed|3: compose up failed" \
    "dw6|D|6: pre-up network gate failed|6: force-recreate failed" \
    "dw10|D|10: pre-up network gate failed|10: matrix recreate failed" \
    "dw14|D|14: pre-up network gate failed (unknown occupant preserved; refusing to attach)|14: quota recreate failed" \
    "dw14b|D|14: pre-up network gate failed before recreate-2|14: quota recreate-2 failed" \
    "ik5a|I|5: project network creation/gate failed|5: compose force-recreate failed" \
    "ik5b|I|5: pre-up network gate failed|5: fresh-volume recreate failed" \
    "pe1|P|first up: project network creation/gate failed|first compose up failed" \
    "pe2|P|second up: pre-up network gate failed|second compose up failed" \
    "pe3|P|recreate: pre-up network gate failed|compose up --force-recreate failed" \
    "pe4|P|third up: pre-up network gate failed|dc up -d"
  do
    IFS='|' read -r s_tag s_kind s_msg s_end <<< "$site"
    case "$s_kind" in
      D) s_file="$REPO/tests/integration/test_discord_wake.sh" ;;
      I) s_file="$REPO/tests/integration/test_idle_knock.sh" ;;
      P) s_file="$REPO/tests/integration/test_persistence.sh" ;;
    esac
    if soln_extract "$s_file" "$s_msg" "$s_end" "$SOLN/frag/$s_tag.sh"; then
      pass "soln01 extract $s_tag: actual gate+up block extracted from $(basename "$s_file")"
    else
      fail "soln01 extract $s_tag: could not extract the actual gate+up block (harness gap, not evidence)"
      continue
    fi
    s_base="soln01-$s_tag"
    if [ "$s_kind" = D ]; then s_net="$s_base"; else s_net="${s_base}_default"; fi
    s_env="$(soln_envfile "$s_kind" "$s_base")"
    if [ ! -f "$s_env" ]; then
      fail "soln01 $s_tag: env scaffolding was not created (harness gap, not evidence)"
      continue
    fi
    for cond in replacement unregistered empty-record; do
      soln_clear "$s_net"
      if ! soln_plant "$s_net" "$cond"; then
        fail "soln01 $s_tag/$cond: planting the $cond identity failed"
        continue
      fi
      soln_run "$SOLN/frag/$s_tag.sh" "$s_env" "$s_tag.$cond"
      assert_ne "$SOLN_RC" "0" \
        "soln01 $s_tag/$cond: refused gate ABORTS the actual caller block before compose (rc=$SOLN_RC)"
      assert_eq "$SOLN_UPS" "0" \
        "soln01 $s_tag/$cond: refused gate invokes compose ZERO times (got $SOLN_UPS)"
    done
    # Positives: an owned network passes the gate, and a recorded-but-vanished
    # network is legitimately RECREATED through the boundary — in both cases
    # the up must run exactly once (the repair must not over-abort).
    for cond in owned missing; do
      soln_clear "$s_net"
      if ! soln_plant "$s_net" "$cond"; then
        fail "soln01 $s_tag/$cond: planting the $cond identity failed"
        continue
      fi
      soln_run "$SOLN/frag/$s_tag.sh" "$s_env" "$s_tag.$cond"
      assert_eq "$SOLN_RC" "0" \
        "soln01 $s_tag/$cond: valid gate passes through (rc=$SOLN_RC)"
      assert_eq "$SOLN_UPS" "1" \
        "soln01 $s_tag/$cond: gate reaches its compose up exactly once (got $SOLN_UPS)"
    done
    soln_clear "$s_net"
  done

  itest_cleanup   # removes only registry-matched stub networks
  # Debug affordance: SOLN01_KEEP=<dir> preserves the per-site fragment logs
  # (the suite's $WORK is removed by its EXIT trap).
  if [ -n "${SOLN01_KEEP:-}" ]; then
    mkdir -p "$SOLN01_KEEP" && cp -a "$SOLN" "$SOLN01_KEEP/"
  fi
  export PATH="$SOLN_PATH_SAVE"
  ITEST_OWNED="$SOLN_OWNED_SAVE"; export ITEST_OWNED
fi

# --- SOL-FINAL-04: actual Scenario-C caller creation-custody controls (stub tier) --
# The Scenario-C block of tests/integration/test_docker.sh drove RAW
# `docker network create`, registered the network with a LIVE-name re-read
# (itest_track_network), ignored registration failure, and attached two
# containers by name with no incarnation check — registration-time adoption
# of a same-name replacement plus attach/cleanup on unverified identity.
# These controls extract the ACTUAL block (plus the actual run_c definition)
# between unique anchors and run it in a CLEAN child env against a DEDICATED
# logging docker stub (state files; unexpected argv rejected rc99; the real
# daemon is unreachable from the child PATH) with the REAL helper definitions
# sourced. The child uses the REAL sourced fail() logger (counts and prints,
# never exits): every refused gate is aborted by the CALLER's own
# assert_report;exit1 guard, so the child exits with the caller's exact rc1
# after the real phase summary. The oracle below pins that real control flow
# (rc1, actual diagnostic, exact report counts) and rejects any injected
# fail() abort marker.
# Per-case rc / attach-count / registry / stub-log assertions pin: creation-
# ID custody, fail-closed reserve/create/record/verify, the operator-facing
# creation ID on a provenance-write failure (PLAN-FR-05), the incarnation
# gate before EACH name-based attach, and identity-only cleanup survival.
if [ "$HELPER_OK" = 1 ]; then
  F04="$WORK/f04"
  mkdir -p "$F04/state" "$F04/bin" "$F04/log" "$F04/frag" "$F04/tmp"
  F04_STATE="$F04/state"
  DOCKER_SH="$REPO/tests/integration/test_docker.sh"
  F04_HELPER_ABS="$REPO/tests/lib/integration.sh"
  # Dedicated stub on its own PATH entry; never execs anything; unknown argv
  # is a loud refusal (rc99), so the child can never reach a real daemon.
  cat > "$F04/bin/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$F04_LOG"
case "$1 $2" in
  "network create")
    [ -n "${F04_CREATE_FAIL:-}" ] && exit 1
    name="${*: -1}"
    [ -f "$F04_STATE/nid.$name" ] && exit 1   # real create refuses a taken name
    printf '%s\n' "$F04_CREATE_ID"
    printf '%s\n' "${F04_CREATE_REPLACE:-$F04_CREATE_ID}" > "$F04_STATE/nid.$name"
    exit 0 ;;
  "network inspect")
    [ -f "$F04_STATE/nid.$5" ] || exit 1
    cat "$F04_STATE/nid.$5"; exit 0 ;;
  "network rm")
    if [ -f "$F04_STATE/nid.$3" ]; then rm -f "$F04_STATE/nid.$3"; exit 0; fi
    for f in "$F04_STATE"/nid.*; do
      [ -f "$f" ] && [ "$(cat "$f")" = "$3" ] && { rm -f "$f"; exit 0; }
    done
    exit 1 ;;
  "inspect --type")
    [ -f "$F04_STATE/cid.$6" ] || exit 1
    cat "$F04_STATE/cid.$6"; exit 0 ;;
  "run -d")
    name="" prev=""
    for a in "$@"; do [ "$prev" = "--name" ] && name="$a"; prev="$a"; done
    id="f04cid-$name"
    printf '%s\n' "$id" > "$F04_STATE/cid.$name"
    printf '%s\n' "$id"
    if [ -n "${F04_FLIP_NET:-}" ]; then
      n=$(cat "$F04_STATE/runs" 2>/dev/null || echo 0); n=$((n+1))
      printf '%s' "$n" > "$F04_STATE/runs"
      [ "$n" -ge "${F04_FLIP_AFTER:-999999999}" ] \
        && printf '%s\n' "$F04_FLIP_ID" > "$F04_STATE/nid.$F04_FLIP_NET"
    fi
    exit 0 ;;
  "rm -f")
    if [ -f "$F04_STATE/cid.$3" ]; then rm -f "$F04_STATE/cid.$3"; exit 0; fi
    for f in "$F04_STATE"/cid.*; do
      [ -f "$f" ] && [ "$(cat "$f")" = "$3" ] && { rm -f "$f"; exit 0; }
    done
    exit 1 ;;
  *) printf 'F04_STUB_UNEXPECTED: %s\n' "$*" >&2; exit 99 ;;
esac
SH
  chmod +x "$F04/bin/docker"

  # The ACTUAL run_c definition, extracted (not rewritten).
  grep -m1 '^run_c() {' "$DOCKER_SH" > "$F04/frag/run_c.actual.sh" || true
  if [ -s "$F04/frag/run_c.actual.sh" ]; then
    pass "f04 extract: actual run_c() definition taken from test_docker.sh"
  else
    fail "f04 extract: run_c() not found in test_docker.sh (harness gap, not evidence)"
  fi

  # Child: clean env, real helper + REAL assert.sh sourced, actual run_c, and
  # the REAL sourced fail() logger (counts and prints; never exits). Refusal
  # aborts belong to the caller's own assert_report;exit1 guards, not to a
  # substituted fail().
  cat > "$F04/child.sh" <<'CH'
#!/usr/bin/env bash
set -u
umask 077
# shellcheck disable=SC1090
source "$F04_ENVFILE"
# shellcheck disable=SC1090
source "$F04_HELPER"
# shellcheck disable=SC1090
source "$F04_ASSERT"
# shellcheck disable=SC1090
source "$F04_RUNC"
# shellcheck disable=SC1090
source "$F04_FRAG"
# Completion report: propagates the child's assertion counters on the
# successful path. Caller refusal branches exit 1 before this line, so
# their explicit assert_report;exit1 semantics are unchanged.
assert_report
CH
  cat > "$F04/cleanup-child.sh" <<'CH'
#!/usr/bin/env bash
set -u
umask 077
# shellcheck disable=SC1090
source "$F04_ENVFILE"
# shellcheck disable=SC1090
source "$F04_HELPER"
itest_cleanup
CH

  # The ACTUAL Scenario-C create/register/attach block, anchored on its
  # section header and the poll-loop comment; complete multiline coverage
  # (both attach calls, continuation lines included).
  f04_extract() { # <out>
    local out="$1" s e
    s="$(grep -nF -- '# --- Scenario C: external mode against the REST stub' "$DOCKER_SH" | head -1 | cut -d: -f1)"
    [ -n "$s" ] || return 1
    e="$(awk -v n="$s" 'NR>n && index($0,"# Poll briefly:"){print NR; exit}' "$DOCKER_SH")"
    [ -n "$e" ] || return 1
    sed -n "${s},$((e-1))p" "$DOCKER_SH" > "$out" || return 1
    [ "$(grep -c '^run_c ' "$out")" = "2" ] || return 1
    # shellcheck disable=SC2016  # deliberate literal pattern: match the source text
    grep -qF -- '--network "$NET"' "$out"
  }
  if f04_extract "$F04/frag/scenario-c.sh"; then
    pass "f04 extract: actual Scenario-C block extracted from test_docker.sh (both attaches)"
    F04_HAVE_FRAG=1
  else
    fail "f04 extract: could not extract the actual Scenario-C block (harness gap, not evidence)"
    F04_HAVE_FRAG=0
  fi

  f04_env() { # <tag> <file|dir> [logfile-suffix] -> sets F04_EF, F04_REG
    local tag="$1" mode="$2" suf="${3:-}" ef reg
    ef="$F04/log/env.${tag}${suf}"
    if [ "$mode" = dir ]; then reg="$F04/regdir.$tag"; mkdir -p "$reg"
    else reg="$F04/owned.$tag.tsv"
      # A suffixed env (e.g. the cleanup pass) REUSES the run's registry.
      [ -n "$suf" ] || : > "$reg"
    fi
    {
      printf 'export F04_STATE="%s"\n' "$F04_STATE"
      printf 'export F04_LOG="%s"\n' "$F04/log/${tag}${suf}.calls"
      printf 'export F04_ASSERT="%s"\n' "$REPO/tests/lib/assert.sh"
      printf 'export ITEST_OWNED="%s"\n' "$reg"
      printf 'export NET="f04-%s-net" STUBC="f04-%s-stub" C2="f04-%s-c"\n' "$tag" "$tag" "$tag"
      printf 'export STUB="%s/not-mounted.py" IMG="f04-not-an-image"\n' "$F04"
      printf 'export F04_CREATE_ID="f04netid-%s-A"\n' "$tag"
    } > "$ef"
    F04_EF="$ef"; F04_REG="$reg"
  }
  f04_exec() { # <child> <tag> <out> -> F04_RC; attaches in F04_ATTACHES
    env -i PATH="$F04/bin:/usr/bin:/bin" HOME="$F04/tmp" TMPDIR="$F04/tmp" \
      F04_ENVFILE="$F04_EF" F04_HELPER="$F04_HELPER_ABS" \
      F04_RUNC="$F04/frag/run_c.actual.sh" F04_FRAG="$F04/frag/scenario-c.sh" \
      /bin/bash --noprofile --norc "$1" > "$F04/log/$3.out" 2>&1
    F04_RC=$?
    F04_ATTACHES="$(grep -c '^run -d' "$F04/log/$2.calls" || true)"
  }

  if [ "$F04_HAVE_FRAG" = 1 ]; then
    # --- case own-positive: owned path reaches both attaches, rc0 --------------
    rm -f "$F04_STATE"/* 2>/dev/null || true
    f04_env own-positive file
    f04_exec "$F04/child.sh" own-positive own-positive
    assert_eq "$F04_RC" "0" "f04 own-positive: the actual caller completes its owned path (rc=$F04_RC)"
    assert_eq "$F04_ATTACHES" "2" "f04 own-positive: both name-based attaches are reached on the owned identity (got $F04_ATTACHES)"
    assert_file_contains "$F04/log/own-positive.out" "  1 passed, 0 failed" \
      "f04 own-positive: the completion assert_report summary is exactly '1 passed, 0 failed'"
    assert_file_contains "$F04_REG" "$(printf 'network\tf04-own-positive-net\tf04netid-own-positive-A')" \
      "f04 own-positive: the registry holds the FULL ID returned at creation"
    assert_eq "$(grep -c 'network rm' "$F04/log/own-positive.calls" || true)" "0" \
      "f04 own-positive: the run itself issues no network removal"

    # --- ACTUAL cleanup boundary: only recorded identities removed -------------
    # Plant a foreign network (never registered) and a same-name REPLACEMENT
    # of a tracked network (registry holds the stale ID) alongside the run's
    # own recorded network + containers, then run the real itest_cleanup.
    printf 'f04netid-foreign\n' > "$F04_STATE/nid.f04-foreign-net"
    printf 'network\tf04-foreign-net\t\n' >> "$F04_REG"   # empty identity fails closed
    printf 'network\tf04-replaced-net\tstale-id\n' >> "$F04_REG"
    printf 'f04netid-replacement-B\n' > "$F04_STATE/nid.f04-replaced-net"
    f04_env own-positive file .cleanup
    f04_exec "$F04/cleanup-child.sh" own-positive.cleanup own-positive.cleanup
    assert_eq "$F04_RC" "0" "f04 cleanup: the actual itest_cleanup pass succeeds (rc=$F04_RC)"
    assert_path_absent "$F04_STATE/nid.f04-own-positive-net" "f04 cleanup: the owned network is removed"
    assert_path_absent "$F04_STATE/cid.f04-own-positive-stub" "f04 cleanup: the owned stub container is removed"
    assert_path_absent "$F04_STATE/cid.f04-own-positive-c" "f04 cleanup: the owned main container is removed"
    assert_file_exists "$F04_STATE/nid.f04-foreign-net" "f04 cleanup: the foreign network SURVIVES"
    assert_file_exists "$F04_STATE/nid.f04-replaced-net" "f04 cleanup: the same-name replacement SURVIVES (stale recorded ID)"
    assert_eq "$(grep -c 'network rm f04netid-own-positive-A' "$F04/log/own-positive.cleanup.calls" || true)" "1" \
      "f04 cleanup: the owned network removal targets the RECORDED ID"
    assert_eq "$(grep -c 'network rm f04-own-positive-net' "$F04/log/own-positive.cleanup.calls" || true)" "0" \
      "f04 cleanup: no name-targeted network removal"
    assert_eq "$(grep -c 'f04netid-replacement-B\|network rm f04-replaced-net\|network rm f04-foreign-net' "$F04/log/own-positive.cleanup.calls" || true)" "0" \
      "f04 cleanup: neither the replacement nor the foreign network is ever targeted for removal"

    # --- case replacement: create returns A, the live name answers B -----------
    rm -f "$F04_STATE"/* 2>/dev/null || true
    f04_env replacement file
    printf 'export F04_CREATE_REPLACE="f04netid-replacement-B"\n' >> "$F04_EF"
    f04_exec "$F04/child.sh" replacement replacement
    assert_eq "$F04_RC" "1" "f04 replacement: the actual caller aborts with its OWN exit 1 (rc=$F04_RC)"
    assert_eq "$F04_ATTACHES" "0" "f04 replacement: ZERO attachments on a refused identity (got $F04_ATTACHES)"
    assert_file_contains "$F04/log/replacement.out" "  FAIL: C: network incarnation refused before stub attach" \
      "f04 replacement: the ACTUAL first-verify refusal diagnostic is reported by the real fail()"
    assert_file_contains "$F04/log/replacement.out" "  1 passed, 1 failed" \
      "f04 replacement: the assert_report phase summary is exactly '1 passed, 1 failed' (the NET_ID assert preceded the refusal)"
    assert_file_not_contains "$F04/log/replacement.out" "F04_FAIL:" \
      "f04 replacement: no injected fail() abort marker — the caller's OWN guard terminated the child"
    assert_eq "$(grep -c 'f04netid-replacement-B' "$F04_REG" || true)" "0" \
      "f04 replacement: the replacement identity is NEVER recorded (no adoption)"
    assert_eq "$(grep -c 'network rm' "$F04/log/replacement.calls" || true)" "0" \
      "f04 replacement: no deletion of the unknown occupant"
    assert_eq "$(cat "$F04_STATE/nid.f04-replacement-net")" "f04netid-replacement-B" \
      "f04 replacement: the unknown occupant survives untouched"

    # --- case provenance: registry append fails (record is a directory) --------
    rm -f "$F04_STATE"/* 2>/dev/null || true
    f04_env provenance dir
    f04_exec "$F04/child.sh" provenance provenance
    assert_eq "$F04_RC" "1" "f04 provenance: the actual caller aborts with its OWN exit 1 (rc=$F04_RC)"
    assert_eq "$F04_ATTACHES" "0" "f04 provenance: ZERO attachments after a failed record (got $F04_ATTACHES)"
    assert_file_contains "$F04/log/provenance.out" "  FAIL: C: network create/record failed" \
      "f04 provenance: the ACTUAL create/record refusal diagnostic is reported by the real fail()"
    assert_file_contains "$F04/log/provenance.out" "  0 passed, 1 failed" \
      "f04 provenance: the assert_report phase summary is exactly '0 passed, 1 failed' (the refusal precedes the NET_ID assert)"
    assert_file_not_contains "$F04/log/provenance.out" "F04_FAIL:" \
      "f04 provenance: no injected fail() abort marker — the caller's OWN guard terminated the child"
    assert_file_contains "$F04/log/provenance.out" "f04netid-provenance-A" \
      "f04 provenance: the retained creation ID is REPORTED for operator recovery (PLAN-FR-05)"
    assert_eq "$(grep -c 'network rm' "$F04/log/provenance.calls" || true)" "0" \
      "f04 provenance: no name-based cleanup of the unregistered network"

    # --- case flip: valid at first attach, replaced before the second ----------
    rm -f "$F04_STATE"/* 2>/dev/null || true
    f04_env flip file
    printf 'export F04_FLIP_NET="f04-flip-net" F04_FLIP_AFTER=1 F04_FLIP_ID="f04netid-flip-B2"\n' >> "$F04_EF"
    f04_exec "$F04/child.sh" flip flip
    assert_eq "$F04_RC" "1" "f04 flip: the actual caller aborts with its OWN exit 1 (rc=$F04_RC)"
    assert_eq "$F04_ATTACHES" "1" "f04 flip: exactly the FIRST (valid) attach runs; the second is refused (got $F04_ATTACHES)"
    assert_file_contains "$F04/log/flip.out" "  FAIL: C: network incarnation refused before container attach" \
      "f04 flip: the ACTUAL second-verify refusal diagnostic is reported by the real fail()"
    assert_file_contains "$F04/log/flip.out" "  1 passed, 1 failed" \
      "f04 flip: the assert_report phase summary is exactly '1 passed, 1 failed' (the NET_ID assert preceded the refusal)"
    assert_file_not_contains "$F04/log/flip.out" "F04_FAIL:" \
      "f04 flip: no injected fail() abort marker — the caller's OWN guard terminated the child"
    assert_eq "$(grep -c 'f04netid-flip-B2' "$F04_REG" || true)" "0" \
      "f04 flip: the replacement is never re-recorded from the live name"
    assert_eq "$(grep -c 'network rm' "$F04/log/flip.calls" || true)" "0" \
      "f04 flip: no deletion of the replacement"
    assert_eq "$(cat "$F04_STATE/nid.f04-flip-net")" "f04netid-flip-B2" \
      "f04 flip: the replacement survives untouched"

    # --- case reserve-collision: a pre-existing name is refused, never adopted -
    rm -f "$F04_STATE"/* 2>/dev/null || true
    printf 'f04netid-occupant\n' > "$F04_STATE/nid.f04-reserve-net"
    f04_env reserve file
    f04_exec "$F04/child.sh" reserve reserve
    assert_eq "$F04_RC" "1" "f04 reserve: the actual caller aborts with its OWN exit 1 (rc=$F04_RC)"
    assert_eq "$F04_ATTACHES" "0" "f04 reserve: ZERO attachments after a refused reservation (got $F04_ATTACHES)"
    assert_file_contains "$F04/log/reserve.out" "  FAIL: C: network create/record failed" \
      "f04 reserve: the ACTUAL create/record refusal diagnostic is reported by the real fail()"
    assert_file_contains "$F04/log/reserve.out" "  0 passed, 1 failed" \
      "f04 reserve: the assert_report phase summary is exactly '0 passed, 1 failed' (the refusal precedes the NET_ID assert)"
    assert_file_not_contains "$F04/log/reserve.out" "F04_FAIL:" \
      "f04 reserve: no injected fail() abort marker — the caller's OWN guard terminated the child"
    assert_eq "$(wc -l < "$F04_REG")" "0" "f04 reserve: the refusal records nothing"
    assert_eq "$(cat "$F04_STATE/nid.f04-reserve-net")" "f04netid-occupant" \
      "f04 reserve: the pre-existing occupant survives untouched"

    # --- case create-failure: the creating call itself fails -------------------
    rm -f "$F04_STATE"/* 2>/dev/null || true
    f04_env createfail file
    printf 'export F04_CREATE_FAIL=1\n' >> "$F04_EF"
    f04_exec "$F04/child.sh" createfail createfail
    assert_eq "$F04_RC" "1" "f04 createfail: the actual caller aborts with its OWN exit 1 (rc=$F04_RC)"
    assert_eq "$F04_ATTACHES" "0" "f04 createfail: ZERO attachments after a failed create (got $F04_ATTACHES)"
    assert_file_contains "$F04/log/createfail.out" "  FAIL: C: network create/record failed" \
      "f04 createfail: the ACTUAL create/record refusal diagnostic is reported by the real fail()"
    assert_file_contains "$F04/log/createfail.out" "  0 passed, 1 failed" \
      "f04 createfail: the assert_report phase summary is exactly '0 passed, 1 failed' (the refusal precedes the NET_ID assert)"
    assert_file_not_contains "$F04/log/createfail.out" "F04_FAIL:" \
      "f04 createfail: no injected fail() abort marker — the caller's OWN guard terminated the child"
    assert_eq "$(wc -l < "$F04_REG")" "0" "f04 createfail: a failed create records nothing"

    # Debug affordance (same convention as SOLN01_KEEP): F04_KEEP=<dir>
    # preserves the fragments, env files, stub logs and child outputs.
    if [ -n "${F04_KEEP:-}" ]; then
      mkdir -p "$F04_KEEP" && cp -a "$F04" "$F04_KEEP/"
    fi
  fi
fi

# --- fixture copy: committed source never changes --------------------------------
TMPDIR="$WORK/tmp" itest_scratch t >/dev/null
SRC="$REPO/tests/fixtures/fake-server/Pal/Binaries/Linux/PalServer-Linux-Shipping"
SUM_BEFORE="$(sha256sum "$SRC" | awk '{print $1}')"
itest_copy_fixture "$REPO/tests/fixtures/fake-server" "$ITEST_SCRATCH/fake" \
  || fail "copy: fixture copy into scratch failed"
printf 'MUTATED\n' >> "$ITEST_SCRATCH/fake/Pal/Binaries/Linux/PalServer-Linux-Shipping"
assert_eq "$(sha256sum "$SRC" | awk '{print $1}')" "$SUM_BEFORE" "copy: the committed fixture is byte-identical after mutating the copy"
itest_copy_fixture "$REPO/tests/fixtures/fake-server" "$WORK/outside" >/dev/null 2>&1
assert_ne "$?" "0" "copy: refuses a destination outside scratch"

# --- free port: real loopback bind -------------------------------------------------
P1="$(itest_free_port)"
case "$P1" in (*[!0-9]*|'') fail "port: not numeric ($P1)";; *)
  if [ "$P1" -ge 1024 ] && [ "$P1" -le 65535 ]; then pass "port: numeric loopback port ($P1)"
  else fail "port: out of range ($P1)"; fi;; esac
export PATH="$PATH_SAVE"
fi

# --- real-Docker controls (own resources only; skipped without RUN_INTEGRATION) ---
if [ "$HELPER_OK" = 1 ] && [ "${RUN_INTEGRATION:-0}" = "1" ] && command -v docker >/dev/null 2>&1; then
  CTL="pw-itestctl-$(itest_id)"
  CTL_IMG="alpine:latest"
  docker image inspect "$CTL_IMG" >/dev/null 2>&1 || CTL_IMG=""
  VOL="$CTL-vol"; NET="$CTL-net"; CNT="$CTL-c"
  docker volume create "$VOL" >/dev/null && VOL_MP="$(docker volume inspect -f '{{.Mountpoint}}' "$VOL")" || VOL_MP=""
  docker network create "$NET" >/dev/null && NET_ID="$(docker network inspect -f '{{.Id}}' "$NET")" || NET_ID=""
  CNT_ID=""
  if [ -n "$CTL_IMG" ]; then
    CNT_ID="$(docker run -d --name "$CNT" "$CTL_IMG" sleep 600 2>/dev/null)" || CNT_ID=""
  fi
  if [ -n "$VOL_MP" ]; then pass "ctl: sentinel volume created (own resource)"
  else fail "ctl: sentinel volume failed"; fi
  if [ -n "$NET_ID" ]; then pass "ctl: sentinel network created (own resource)"
  else fail "ctl: sentinel network failed"; fi
  if [ -z "$CTL_IMG" ]; then echo "  ctl: $CTL_IMG absent — container controls skipped"; fi

  export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"
  itest_scratch ctl || fail "ctl: scratch failed"
  itest_reserve_volume "$VOL";   assert_ne "$?" "0" "ctl: reserve refuses the pre-existing sentinel volume"
  itest_reserve_network "$NET";  assert_ne "$?" "0" "ctl: reserve refuses the pre-existing sentinel network"
  if [ -n "$CNT_ID" ]; then
    itest_reserve_container "$CNT"; assert_ne "$?" "0" "ctl: reserve refuses the pre-existing sentinel container"
    itest_run "$CNT" "$CTL_IMG" sleep 1 >/dev/null; assert_ne "$?" "0" "ctl: launch on a taken name is refused"
  fi
  # A cleanup pass with a registry that does NOT own the sentinels must not
  # touch them: a recorded identity that the live object does not carry (the
  # sentinel has no ownership token at all) fails closed.
  itest_track volume "$VOL" "wrong-ownership-token"
  itest_track_volume "$VOL" "also-wrong-token" >/dev/null 2>&1
  assert_ne "$?" "0" "ctl: verifying track refuses a volume without the token"
  if [ -n "$CNT_ID" ]; then itest_track container "$CNT" "wrong-container-identity"; fi
  itest_cleanup
  assert_eq "$(docker volume inspect -f '{{.Mountpoint}}' "$VOL" 2>/dev/null)" "$VOL_MP" \
    "ctl: sentinel volume byte-/ID-intact after a refused-identity cleanup"
  assert_eq "$(docker network inspect -f '{{.Id}}' "$NET" 2>/dev/null)" "$NET_ID" \
    "ctl: sentinel network ID-intact after cleanup that never owned it"
  if [ -n "$CNT_ID" ]; then
    assert_eq "$(docker inspect -f '{{.Id}}' "$CNT" 2>/dev/null)" "$CNT_ID" \
      "ctl: sentinel container ID-intact and still running after refused cleanup"
    # Owned success path: run + cleanup removes exactly ours.
    MINE_ID="$(itest_run "$CTL-mine" "$CTL_IMG" sleep 5)" || fail "ctl: owned run failed"
    itest_cleanup
    docker inspect "$MINE_ID" >/dev/null 2>&1
    assert_ne "$?" "0" "ctl: owned container removed by exact identity"
    assert_eq "$(docker inspect -f '{{.Id}}' "$CNT" 2>/dev/null)" "$CNT_ID" "ctl: sentinel survived the owned cleanup pass"
  fi
  # Owned volume success path (creation token recorded by create itself).
  itest_create_volume "$CTL-ownvol" || fail "ctl: owned volume create failed"
  itest_cleanup
  docker volume inspect "$CTL-ownvol" >/dev/null 2>&1
  assert_ne "$?" "0" "ctl: owned volume removed"
  assert_eq "$(docker volume inspect -f '{{.Mountpoint}}' "$VOL" 2>/dev/null)" "$VOL_MP" "ctl: sentinel volume still intact"

  # S5C-01 real control: create+track A, deliberately remove ONLY OWN A, then
  # a replacement B under the SAME name (plain create, no token — a stand-in
  # for any other creator) carrying marker data. Cleanup must leave B with its
  # data intact; independent fixture ownership removes B only AFTER the check.
  if [ -n "$CTL_IMG" ]; then
    REPV="$CTL-rep"
    itest_create_volume "$REPV" || fail "ctl: replacement-control volume create failed"
    itest_remove_volume "$REPV" || fail "ctl: could not remove own tracked volume"
    docker volume create "$REPV" >/dev/null || fail "ctl: replacement volume create failed"
    docker run --rm -v "$REPV":/v --entrypoint sh "$CTL_IMG" \
      -c 'echo SURVIVOR > /v/marker' >/dev/null 2>&1 \
      || fail "ctl: replacement marker write failed"
    itest_cleanup
    marker="$(docker run --rm -v "$REPV":/v --entrypoint cat "$CTL_IMG" /v/marker 2>/dev/null)"
    assert_eq "$marker" "SURVIVOR" \
      "S5C-01: same-name replacement volume survives cleanup with marker data intact"
    docker volume rm "$REPV" >/dev/null 2>&1   # own fixture, removed after the assertion
  fi

  # S5CO-03 real control: mid-suite container removal is registry-gated.
  # Own tracked container IS removed; a same-name replacement (unregistered)
  # and an unregistered container are both refused and survive untouched.
  if [ -n "$CTL_IMG" ]; then
    REPC="$CTL-repc"
    MINE_C="$(itest_run "$REPC" "$CTL_IMG" sleep 300)" || fail "ctl: gated-removal control container failed"
    itest_remove_container "$REPC" || fail "ctl: identity-matched container removal was refused"
    docker inspect "$MINE_C" >/dev/null 2>&1
    assert_ne "$?" "0" "S5CO-03: identity-matched container is actually removed"
    REPL_C="$(docker run -d --name "$REPC" "$CTL_IMG" sleep 300)" || fail "ctl: replacement container create failed"
    itest_remove_container "$REPC" >/dev/null 2>&1
    assert_ne "$?" "0" "S5CO-03: same-name replacement container removal is refused (stale recorded id)"
    assert_eq "$(docker inspect --type container -f '{{.Id}}' "$REPC" 2>/dev/null)" "$REPL_C" \
      "S5CO-03: the replacement container survives untouched"
    docker rm -f "$REPL_C" >/dev/null 2>&1   # own fixture, removed by exact id after the assertion
    UNK_C="$(docker run -d --name "$CTL-unkc" "$CTL_IMG" sleep 300)" || fail "ctl: unregistered container create failed"
    itest_remove_container "$CTL-unkc" >/dev/null 2>&1
    assert_ne "$?" "0" "S5CO-03: unregistered container removal is refused"
    assert_eq "$(docker inspect --type container -f '{{.Id}}' "$CTL-unkc" 2>/dev/null)" "$UNK_C" \
      "S5CO-03: the unregistered container survives"
    docker rm -f "$UNK_C" >/dev/null 2>&1
  fi

  # S5C-02 real control: the project name is reserved FIRST, so every labeled
  # object here was created by this suite — the victim is simply never
  # REGISTERED. Project tracking alone must remove nothing; individually
  # registered container/network/volume must still be cleaned; the victim and
  # the unlabeled sentinel must survive.
  PROJ="pw-itestctl-$CTL-proj"
  if itest_reserve_project "$PROJ"; then pass "ctl: synthetic project reserved clean"
  else fail "ctl: synthetic project reserve failed"; fi
  itest_track_project "$PROJ"
  docker network create --label "com.docker.compose.project=$PROJ" "$CTL-victimnet" >/dev/null \
    && VICTIM_ID="$(docker network inspect -f '{{.Id}}' "$CTL-victimnet")" || VICTIM_ID=""
  # Register with the ID the CREATING call returned (SOL-FINAL-04: never a
  # later live-name re-read; itest_track_network was removed for that reason).
  REG_ID="$(docker network create --label "com.docker.compose.project=$PROJ" "$CTL-regnet" 2>/dev/null)" || REG_ID=""
  if [ -n "$VICTIM_ID" ] && [ -n "$REG_ID" ]; then pass "ctl: labeled project networks created (own resources)"
  else fail "ctl: labeled project network create failed"; fi
  itest_cleanup
  docker network inspect "$CTL-regnet" >/dev/null 2>&1
  assert_eq "$?" "0" "S5C-02: labeled-but-unregistered network is NOT removed by project tracking"
  assert_eq "$(docker network inspect -f '{{.Id}}' "$CTL-victimnet" 2>/dev/null)" "$VICTIM_ID" \
    "S5C-02: unregistered post-reserve labeled network survives untouched"
  # Register the resources individually with verified identity, then clean.
  # The network is registered with the ID its CREATING call returned — a
  # live-name re-read at registration would adopt a replacement (SOL-FINAL-04).
  itest_track network "$CTL-regnet" "$REG_ID" || fail "ctl: regnet track failed"
  itest_create_volume "$CTL-regvol" || fail "ctl: regvol create failed"
  if [ -n "$CTL_IMG" ]; then
    itest_run "$CTL-regc" --label "com.docker.compose.project=$PROJ" "$CTL_IMG" sleep 60 >/dev/null \
      || fail "ctl: labeled container run failed"
  fi
  itest_cleanup
  docker network inspect "$CTL-regnet" >/dev/null 2>&1
  assert_ne "$?" "0" "ctl: registered project network removed by exact ID"
  docker volume inspect "$CTL-regvol" >/dev/null 2>&1
  assert_ne "$?" "0" "ctl: registered project volume removed by token"
  if [ -n "$CTL_IMG" ]; then
    docker inspect "$CTL-regc" >/dev/null 2>&1
    assert_ne "$?" "0" "ctl: registered project container removed by exact ID"
  fi
  assert_eq "$(docker network inspect -f '{{.Id}}' "$CTL-victimnet" 2>/dev/null)" "$VICTIM_ID" \
    "S5C-02: the victim network survived the registered-resource cleanup pass too"
  assert_eq "$(docker network inspect -f '{{.Id}}' "$NET" 2>/dev/null)" "$NET_ID" \
    "ctl: unlabeled sentinel network still intact after project cleanup"

  # SOLI-02 real control: the creation boundary records the FULL returned ID;
  # after own removal by exact ID, a foreign replacement taking the name is
  # refused by verify AND by the pre-up gate, and survives both itest_cleanup
  # (stale recorded ID) and the refusal itself. Fixture custody: the
  # replacement is removed only by the ID its own creating call returned.
  if declare -F itest_create_network >/dev/null 2>&1; then
    NETX="$CTL-netx"
    NX_ID="$(itest_create_network "$NETX")" || NX_ID=""
    [ -n "$NX_ID" ] || fail "ctl: itest_create_network failed"
    assert_eq "$NX_ID" "$(docker network inspect -f '{{.Id}}' "$NETX" 2>/dev/null)" \
      "ctl: the creation-returned full ID is the live ID"
    itest_verify_network "$NETX" >/dev/null 2>&1
    assert_eq "$?" "0" "ctl: verify passes for the recorded incarnation"
    docker network rm "$NX_ID" >/dev/null 2>&1 || fail "ctl: own network removal by exact ID failed"
    REPL_N="$(docker network create "$NETX" 2>/dev/null)" || REPL_N=""
    [ -n "$REPL_N" ] || fail "ctl: replacement network create failed"
    itest_verify_network "$NETX" >/dev/null 2>&1
    assert_ne "$?" "0" "ctl: verify refuses the replacement (registry holds only the stale ID)"
    itest_ensure_network "$NETX" >/dev/null 2>&1
    assert_ne "$?" "0" "ctl: the pre-up gate refuses to attach to the replacement"
    assert_eq "$(docker network inspect -f '{{.Id}}' "$NETX" 2>/dev/null)" "$REPL_N" \
      "ctl: the refusal leaves the replacement intact"
    itest_cleanup   # stale registry line must NOT delete the replacement
    assert_eq "$(docker network inspect -f '{{.Id}}' "$NETX" 2>/dev/null)" "$REPL_N" \
      "ctl: cleanup with a stale recorded ID leaves the replacement intact"
    docker network rm "$REPL_N" >/dev/null 2>&1   # own fixture custody, by its creation ID
    # Collision at the creation boundary: an unregistered occupant is refused.
    COLL_N="$(docker network create "$CTL-netcoll" 2>/dev/null)" || COLL_N=""
    [ -n "$COLL_N" ] || fail "ctl: collision occupant create failed"
    itest_create_network "$CTL-netcoll" >/dev/null 2>&1
    assert_ne "$?" "0" "ctl: itest_create_network refuses a colliding name"
    assert_eq "$(docker network inspect -f '{{.Id}}' "$CTL-netcoll" 2>/dev/null)" "$COLL_N" \
      "ctl: the collision refusal leaves the occupant intact"
    docker network rm "$COLL_N" >/dev/null 2>&1
  else
    fail "ctl: itest_create_network missing (RED — real-Docker creation-boundary control cannot run)"
  fi

  # SOLN-01 real control: the ACTUAL discord scenario-6 gate+up block
  # (pattern-extracted, byte-verbatim) executed against a REAL planted
  # replacement network. `docker compose` is intercepted by a LOGGING
  # WRAPPER (nothing is created): the property is the caller's control
  # flow — a refused gate must abort BEFORE compose can attach by name —
  # with real-daemon identity for the replacement itself. Fragments run in
  # SUBSHELLS so an aborting `exit` cannot skip this suite's cleanup
  # (reviewer-probe lesson). Custody: A removed by its creation-returned
  # ID; B removed only by the ID its own creating call returned.
  SOLN_RD="$REPO/tests/integration/test_discord_wake.sh"
  mkdir -p "$WORK/soln01-real" "$WORK/soln01-realbin"
  SOLN_RLOG="$WORK/soln01-real/compose.log"; : > "$SOLN_RLOG"
  SOLN_REAL_DOCKER="$(command -v docker)"
  cat > "$WORK/soln01-realbin/docker" <<RSH
#!/usr/bin/env bash
if [ "\$1" = compose ]; then printf '%s\n' "\$*" >> "$SOLN_RLOG"; exit 0; fi
exec "$SOLN_REAL_DOCKER" "\$@"
RSH
  chmod +x "$WORK/soln01-realbin/docker"
  if soln_extract "$SOLN_RD" "6: pre-up network gate failed" \
       "6: force-recreate failed" "$WORK/soln01-real/frag.sh" \
     && awk '/^pre_up_gate\(\) \{/,/^\}/' "$SOLN_RD" > "$WORK/soln01-real/gate.sh" \
     && [ -s "$WORK/soln01-real/gate.sh" ]; then
    SOLN_RNET="$CTL-soln01net"
    SOLN_A_ID="$(itest_create_network "$SOLN_RNET")"
    SOLN_B_ID=""
    if [ -n "$SOLN_A_ID" ]; then
      pass "soln01-real: owned network created through the boundary"
      docker network rm "$SOLN_A_ID" >/dev/null 2>&1
      SOLN_B_ID="$(docker network create "$SOLN_RNET" 2>/dev/null)"
    fi
    if [ -n "$SOLN_B_ID" ]; then
      # Env scaffolding for the fragment subshells (file-sourced so the
      # variables are consumed by the sourced fragment, not "unused" here).
      SOLN_RENV="$WORK/soln01-real/env.sh"
      {
        printf 'SCRATCH="%s"\n' "$WORK/soln01-real"
        printf 'NET_DEFAULT="%s"\nNET_EGRESS="%s"\n' "$SOLN_RNET" "$SOLN_RNET"
        printf "CO=\"docker compose --project-name %s -f %s/base.yaml\"\n" \
               "$CTL-soln01" "$WORK/soln01-real"
        printf 'source "%s/gate.sh"\n' "$WORK/soln01-real"
      } > "$SOLN_RENV"
      # The compose-logging wrapper goes on PATH for the fragment runs only;
      # non-compose calls delegate to the real docker resolved above.
      export PATH="$WORK/soln01-realbin:$PATH"
      ( set +e; source "$SOLN_RENV"; source "$WORK/soln01-real/frag.sh"
      ) > "$WORK/soln01-real/refused.out" 2>&1
      SOLN_RRC=$?
      assert_ne "$SOLN_RRC" "0" \
        "soln01-real: refused gate ABORTS the actual discord block before compose (rc=$SOLN_RRC)"
      assert_eq "$(grep -cE '(^|[[:space:]])up([[:space:]]|$)' "$SOLN_RLOG" || true)" "0" \
        "soln01-real: refused gate invokes compose ZERO times"
      assert_eq "$(docker network inspect -f '{{.Id}}' "$SOLN_RNET" 2>/dev/null)" "$SOLN_B_ID" \
        "soln01-real: the unknown occupant B survives the refused gate untouched"
      # Positive: B removed by its creation-returned ID; the gate then
      # recreates through the boundary and the up runs exactly once.
      docker network rm "$SOLN_B_ID" >/dev/null 2>&1
      : > "$SOLN_RLOG"
      ( set +e; source "$SOLN_RENV"; source "$WORK/soln01-real/frag.sh"
      ) > "$WORK/soln01-real/owned.out" 2>&1
      SOLN_RRC=$?
      export PATH="${PATH#"$WORK/soln01-realbin":}"
      assert_eq "$SOLN_RRC" "0" \
        "soln01-real: valid gate passes through (rc=$SOLN_RRC)"
      assert_eq "$(grep -cE '(^|[[:space:]])up([[:space:]]|$)' "$SOLN_RLOG" || true)" "1" \
        "soln01-real: gate reaches its compose up exactly once"
    else
      fail "soln01-real: owned/replacement network setup failed (setup, not evidence)"
    fi
    itest_cleanup   # registry-driven, identity-verified, exact recorded IDs
  else
    fail "soln01-real: could not extract the actual discord gate+up block (harness gap)"
  fi

  # Teardown: exact recorded IDs only.
  [ -n "$CNT_ID" ] && docker rm -f "$CNT_ID" >/dev/null 2>&1
  [ -n "$VICTIM_ID" ] && docker network rm "$VICTIM_ID" >/dev/null 2>&1
  [ -n "$NET_ID" ] && docker network rm "$NET_ID" >/dev/null 2>&1
  [ -n "$VOL_MP" ] && docker volume rm "$VOL" >/dev/null 2>&1
elif [ "$HELPER_OK" = 1 ]; then
  echo "  real-docker controls skipped (RUN_INTEGRATION=${RUN_INTEGRATION:-0})"
fi

assert_report
