#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# Volume persistence: `docker compose down` followed by `up` must preserve the
# world and the config. Exercises the real docker/compose.yaml, including the
# nested submount (palworld-saved mounted *inside* palworld-server).
#
# Isolation (S5c): the compose file is COPIED into private scratch (so the
# project directory can never pick up a host/repo .env for interpolation or
# the service-level env_file), and the override pins a fresh random project,
# image tag, container name and loopback-only published ports — all
# collision-checked before any mutation. The merged render is audited before
# `up`. Cleanup removes only the project/volumes this run created; a
# pre-existing stack is never adopted or torn down.
#
# Requires docker + docker compose and an exported TMPDIR (private scratch).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"
# shellcheck source=tests/lib/integration.sh
source "$DIR/../lib/integration.sh"

itest_scratch pw-itest-persist >/dev/null \
  || { echo "setup: export TMPDIR to a private scratch first (host /tmp is not used)" >&2; exit 1; }
SCRATCH="$ITEST_SCRATCH"
RUN="$(itest_id)"
PROJECT="pw-itest-persist-$RUN"
IMG="pw-itest-persist-$RUN:img"
C="pw-itest-persist-$RUN"
FAKE="$REPO/tests/fixtures/fake-server"
trap itest_cleanup EXIT

if ! docker compose version >/dev/null 2>&1; then
  echo "  docker compose unavailable — skipping"; assert_report; exit 0
fi

# Collision checks BEFORE any mutation: a taken project/image/container name is
# a setup failure, never an adoption or removal of what is already there.
itest_reserve_project  "$PROJECT" || { echo "setup: compose project already exists: $PROJECT" >&2; exit 1; }
itest_reserve_image    "$IMG"     || { echo "setup: image tag already exists: $IMG" >&2; exit 1; }
itest_reserve_container "$C"      || { echo "setup: container name already exists: $C" >&2; exit 1; }
itest_track_project "$PROJECT"    # reservation bookkeeping ONLY — every compose
                                  # resource is registered individually with a
                                  # verified identity; a live label scan grants
                                  # no deletion authority (S5C-02)

# Per-volume CREATION-TIME ownership tokens (S5C-01). Each token is declared
# in the scratch override so compose writes it into the volume label at
# creation, and the game volume is pre-created with its token explicitly.
# Cleanup (and re-tracking) only ever trusts a volume that still carries the
# token recorded for it — a same-name replacement cannot.
declare -A VTOK
for v in palworld-server palworld-saved palwarden-state palwarden-backups \
         palwarden-config-snapshots palwarden-config-backups palwarden-ops; do
  VTOK[$v]="$(itest_id)"
done

# Random free loopback ports (a bind race is a setup failure, not a pass).
GAME_PORT="$(itest_free_port)" || { echo "setup: no free loopback port" >&2; exit 1; }
WEBUI_PORT="$(itest_free_port)" || { echo "setup: no free loopback port" >&2; exit 1; }

export COMPOSE_PROFILES=embedded
export UPDATE_ON_START=false
export ADMIN_PASSWORD=not-a-real-admin-password
export PALWORLD_GAME_PORT="$GAME_PORT"
export WEBUI_PORT="$WEBUI_PORT"
# A non-default seed for the backup schedule, so the seeding path is actually armed
# when the panel-saved-schedule assertions below run. Without it, "the recreate did
# not re-render the schedule" would pass for the wrong reason: there would be
# nothing to render from.
export BACKUP_RETENTION_DAYS=7
# Keep the initial scheduled tick from racing the explicit backup below.
export BACKUP_ENABLED=false

# Server settings go through an env file, the documented mechanism (compose
# forwards .env into the container so open-ended PALWORLD_CFG_* keys work).
set_server_name() { printf 'PALWORLD_CFG_SERVER_NAME=%s\n' "$1" > "$SCRATCH/test.env"; }
set_server_name "persistence probe"

# The compose inputs are copied into scratch: the project directory is then
# ours, so neither the service-level `env_file: .env` nor project-directory
# interpolation can ever see a real .env. The override re-pins everything that
# must be unique, with an absolute build context (the copy is not next to the
# repo) and loopback-only published ports. `!override` REPLACES the base ports
# list (compose otherwise MERGES port entries keyed by their full mapping, so
# an added loopback entry would coexist with the base wildcard entry and the
# duplicate bind fails `up`).
cp "$REPO/docker/compose.yaml" "$SCRATCH/compose.yaml"
vol_labels=""
for v in palworld-server palworld-saved palwarden-state palwarden-backups \
         palwarden-config-snapshots palwarden-config-backups palwarden-ops; do
  vol_labels+="  $v:"$'\n'"    labels:"$'\n'"      pw-itest.owner: \"${VTOK[$v]}\""$'\n'
done
cat > "$SCRATCH/override.yml" <<EOF
services:
  palwarden:
    image: $IMG
    build:
      context: $REPO
      dockerfile: docker/Dockerfile
    container_name: $C
    env_file:
      - path: $SCRATCH/test.env
        required: true
    ports: !override
      - "127.0.0.1:$GAME_PORT:8211/udp"
      - "127.0.0.1:$WEBUI_PORT:8088"
volumes:
$vol_labels
# SOLI-02: the project network is EXTERNAL with an explicit random name,
# created through the registry boundary (the FULL ID returned by the creating
# call is recorded) and verified before every up. down cannot delete
# external networks, and the registry removes the recorded ID at teardown —
# a same-name replacement can never be adopted or removed by this suite.
# The persistence semantics this scenario promises are unchanged: volumes
# survive down (no -v), containers are destroyed and recreated.
networks:
  default:
    external: true
    name: ${PROJECT}_default
EOF

# Clean allowlisted environment for compose: only the documented PUBLIC inputs
# this suite sets, plus what the docker CLI itself needs. Inherited variables
# (PALWARDEN_*, DISCORD_*, credentials, ...) can never widen the render.
dc_env=(env -i PATH="$PATH" HOME="$HOME"
  PYTHONPYCACHEPREFIX="$PYTHONPYCACHEPREFIX"
  COMPOSE_PROFILES="$COMPOSE_PROFILES"
  UPDATE_ON_START="$UPDATE_ON_START"
  ADMIN_PASSWORD="$ADMIN_PASSWORD"
  PALWORLD_GAME_PORT="$PALWORLD_GAME_PORT"
  WEBUI_PORT="$WEBUI_PORT"
  BACKUP_ENABLED="$BACKUP_ENABLED"
  BACKUP_RETENTION_DAYS="$BACKUP_RETENTION_DAYS")
[ -n "${DOCKER_HOST:-}" ]    && dc_env+=("DOCKER_HOST=$DOCKER_HOST")
[ -n "${DOCKER_CONTEXT:-}" ] && dc_env+=("DOCKER_CONTEXT=$DOCKER_CONTEXT")
[ -n "${DOCKER_CONFIG:-}" ]  && dc_env+=("DOCKER_CONFIG=$DOCKER_CONFIG")
[ -n "${XDG_RUNTIME_DIR:-}" ] && dc_env+=("XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR")
dc() {
  "${dc_env[@]}" docker compose --project-directory "$SCRATCH" -p "$PROJECT" \
    -f "$SCRATCH/compose.yaml" -f "$SCRATCH/override.yml" "$@"
}

SAVED_MARKER=/opt/palworld/server/Pal/Saved/SaveGames/world-marker.txt
CFG=/opt/palworld/server/Pal/Saved/Config/LinuxServer/PalWorldSettings.ini

# No destructive pre-clean here (S5CO-03). The project was reserved clean
# above — no labeled containers, no `<project>_*` volumes or networks existed
# at setup — so a `down` with the volumes flag could only ever delete a
# resource created AFTER the reservation by someone else: name membership in
# this config is not creation proof. Compose creates everything it needs for
# the fresh project on `up`/`build` below.
echo "  building + seeding ..."
dc build >/dev/null 2>&1 || { fail "compose build failed"; assert_report; exit 1; }
itest_track_image "$IMG"

# Audit the ACTUAL merged render before `up`: our names/ports, no shared
# palwarden:latest anywhere in what compose will create, and every published
# port loopback-bound (compose renders ports in long form: host_ip + published).
dc config > "$SCRATCH/render.yaml" 2>"$SCRATCH/render.err" \
  || { fail "compose config (render) failed: $(cat "$SCRATCH/render.err")"; assert_report; exit 1; }
assert_file_contains "$SCRATCH/render.yaml" "container_name: $C" "render: our container name"
assert_file_contains "$SCRATCH/render.yaml" "image: $IMG" "render: our private image tag"
assert_not_contains "$SCRATCH/render.yaml" "palwarden:latest" "render: no shared image tag"
assert_file_contains "$SCRATCH/render.yaml" "published: \"$WEBUI_PORT\"" "render: our webui port published"
assert_file_contains "$SCRATCH/render.yaml" "published: \"$GAME_PORT\"" "render: our game port published"
n_ports="$(grep -c 'mode: ingress' "$SCRATCH/render.yaml")"
n_loop="$(grep -c 'host_ip: 127.0.0.1' "$SCRATCH/render.yaml")"
assert_eq "$n_ports" "$n_loop" "render: every published port is loopback-bound ($n_loop/$n_ports)"
assert_eq "$n_ports" "2" "render: exactly the two intended port mappings (no base-list merge leftovers)"

# Pre-create the game volume WITH its ownership token (the seed run below
# would otherwise create it implicitly, unlabeled — indistinguishable from a
# stranger's volume at cleanup time). Compose then adopts the existing volume
# and never relabels it (measured on Docker 26.1.5).
docker volume create --label "pw-itest.owner=${VTOK[palworld-server]}" \
  "${PROJECT}_palworld-server" >/dev/null \
  || { fail "seeding: could not pre-create the game volume"; assert_report; exit 1; }
itest_track_volume "${PROJECT}_palworld-server" "${VTOK[palworld-server]}" \
  || { fail "seeding: game volume does not carry its creation token"; assert_report; exit 1; }
docker run --rm -v "${PROJECT}_palworld-server":/dst -v "$FAKE":/src:ro \
  --entrypoint sh "$IMG" -ec '
    cp -a /src/. /dst/
    mkdir -p /dst/steamapps
    printf "%s\n" "\"AppState\" { \"appid\" \"2394010\" \"StateFlags\" \"4\" \"buildid\" \"100\" }" \
      > /dst/steamapps/appmanifest_2394010.acf
    chown -R steam:steam /dst' >/dev/null 2>&1 \
  || { fail "seeding the game volume failed"; assert_report; exit 1; }

wait_ready() {
  docker exec "$1" sh -c 'i=0; until s6-svstat /run/service/palworld-server 2>/dev/null | grep -q "^up"; do
    i=$((i+1)); [ $i -gt 30 ] && exit 1; sleep 1; done'
}

# Record the compose-managed resources once they exist, each with a VERIFIED
# identity: a volume must carry the creation token this run declared in the
# override (S5C-01 — a same-name replacement cannot, and is left unowned with
# a loud failure so any leak stays visible); the container is tracked by its
# LIVE ID because --force-recreate replaces the incarnation, so a name-only
# marker would pin a stale ID forever. An interrupted run's trap then cleans
# exactly this project's resources and nothing else.
track_project_volumes() {
  local v line cid
  for v in palworld-server palworld-saved palwarden-state palwarden-backups \
           palwarden-config-snapshots palwarden-config-backups palwarden-ops; do
    docker volume inspect "${PROJECT}_${v}" >/dev/null 2>&1 || continue
    line="$(printf 'volume	%s	%s' "${PROJECT}_${v}" "${VTOK[$v]}")"
    grep -qxF -- "$line" "$ITEST_OWNED" && continue
    itest_track_volume "${PROJECT}_${v}" "${VTOK[$v]}" \
      || fail "ownership: ${PROJECT}_${v} does not carry this run's creation token (left unowned)"
  done
  cid="$(docker inspect --type container -f '{{.Id}}' "$C" 2>/dev/null)" || return 0
  grep -qxF -- "$(printf 'container	%s	%s' "$C" "$cid")" "$ITEST_OWNED" && return 0
  itest_track container "$C" "$cid"
}
# The project network is EXTERNAL to compose (override above): this run
# creates it at its own registry boundary and records the FULL ID its creating
# call returned. Compose attaches external networks BY NAME and cannot enforce
# WHICH incarnation answers, so every up is preceded by the pre-up gate
# (itest_ensure_network: verify the recorded incarnation; recreate+record only
# when genuinely absent). `down` cannot delete external networks; the registry
# removes the recorded ID at final teardown. The live ID is NEVER re-read to
# "register" the network — that would adopt whatever currently occupies the
# name (SOLI-02 RC-2).

# ---------------------------------------------------------------- first boot --
itest_ensure_network "${PROJECT}_default" \
  || { fail "first up: project network creation/gate failed (unknown occupant never adopted)"; assert_report; exit 1; }
dc up -d >/dev/null 2>&1 || { fail "first compose up failed" ; assert_report; exit 1; }
track_project_volumes
wait_ready "$C" || fail "server did not come up on first boot"

# config from the environment was applied
assert_rc 0 docker exec "$C" grep -qF 'ServerName="persistence probe"' "$CFG"
# write world data, as the server would
docker exec --user root "$C" sh -c "mkdir -p \$(dirname $SAVED_MARKER) && \
  echo 'world-data-v1' > $SAVED_MARKER && chown -R steam:steam /opt/palworld/server/Pal/Saved/SaveGames" >/dev/null 2>&1
assert_rc 0 docker exec "$C" grep -qx 'world-data-v1' "$SAVED_MARKER"

# the save must live in the palworld-saved volume, not the parent server volume
saved_in_saved="$(docker run --rm -v "${PROJECT}_palworld-saved":/v --entrypoint sh "$IMG" \
  -c 'cat /v/SaveGames/world-marker.txt 2>/dev/null' 2>/dev/null || true)"
assert_eq "$saved_in_saved" "world-data-v1" "save data lands in the palworld-saved volume"

# --------------------------------------------------------------- down and up --
# `down` is destructive by design here, and it is GATED (SOLI-02 RC-1):
# compose selects by membership labels, so the audit must first prove every
# live project member is a recorded creation of this run. An unregistered
# same-name replacement carrying full Compose labels refuses the down and
# SURVIVES; own resources still go through the registry. The fixture network
# is EXTERNAL, so `down` cannot delete it at all — the SAME verified
# incarnation is re-attached by the next `up` after the pre-up gate.
if itest_project_members_registered "$PROJECT"; then
  dc down >/dev/null 2>&1 || fail "compose down failed"
else
  fail "down refused: unregistered container carries this project's labels (unknown preserved; own resources go through the registry)"
fi
# `down` without -v must keep the volumes
assert_rc 0 docker volume inspect "${PROJECT}_palworld-saved"
assert_rc 0 docker volume inspect "${PROJECT}_palworld-server"
# and the container really is gone
out="$(docker ps -a --filter "name=^${C}$" --format '{{.Names}}')"
assert_eq "$out" "" "container removed by down"

itest_ensure_network "${PROJECT}_default" \
  || { fail "second up: pre-up network gate failed (unknown occupant preserved)"; assert_report; exit 1; }
dc up -d >/dev/null 2>&1 || { fail "second compose up failed"; assert_report; exit 1; }
track_project_volumes
wait_ready "$C" || fail "server did not come up on second boot"

# ------------------------------------------------------------ what persisted --
assert_rc 0 docker exec "$C" grep -qx 'world-data-v1' "$SAVED_MARKER"
assert_rc 0 docker exec "$C" grep -qF 'ServerName="persistence probe"' "$CFG"
# the game install itself persisted too (no re-download needed)
assert_rc 0 docker exec "$C" test -x /opt/palworld/server/PalServer.sh

# second boot re-applied config cleanly
logs="$(docker logs "$C" 2>&1)"
assert_not_contains "$logs" "Operation not permitted" "no permission error on re-apply"
assert_not_contains "$logs" "Traceback" "no traceback on the second boot"

# ------------------------------------------- backups survive --force-recreate --
# The bug the palwarden-backups volume exists to fix, pinned. /opt/palworld/backups
# used to live in the container's writable layer, so `docker compose up
# --force-recreate` — an ordinary upgrade — destroyed every archive. A scheduled
# backup that cannot survive a recreate is not a backup.
#
# A REAL archive, written by the real tool as root, not a file dropped in with
# `docker exec`: the ownership split is part of what has to survive.
if ! bk_out="$(docker exec --user root "$C" palworld-backup 2>&1)"; then
  fail "explicit backup failed before recreate: $bk_out"; assert_report; exit 1
fi
bk_path="$(printf '%s\n' "$bk_out" | tail -1)"
if [[ ! "$bk_path" =~ ^/opt/palworld/backups/palworld-save-[0-9]{8}T[0-9]{6}Z\.tar\.gz$ ]]; then
  fail "explicit backup returned no valid archive path: $bk_out"; assert_report; exit 1
fi
bk_name="${bk_path##*/}"
pass "an archive was created before the recreate"
bk_sum="$(docker exec "$C" sha256sum -- "$bk_path" | awk '{print $1}')"
if [ "${#bk_sum}" -eq 64 ]; then pass; else fail "could not hash the archive before the recreate"; fi

# --- the schedule the panel saved has to survive the same recreate -----------
# Same bug, one file over, and the consequence is worse than losing the file: the
# schedule used to be written to /etc/palworld/backup.env, and /etc is the
# container's writable layer. A `docker compose up --force-recreate` therefore
# reverted an operator's saved retention to the 14-day default, and the next
# --prune tick then deleted the history they had raised retention specifically to
# keep. So it goes on the palwarden-state volume, next to the job queue.
#
# Written by the real writer — palwarden-jobd's write_backup_schedule, the function
# the panel's backup_schedule_save action calls, running as root inside the
# container — and read back through `palworld-backups --show-schedule`, which is
# the schedule as the tools actually see it. Neither side names the path, so this
# asserts the property and not the plumbing.
# The entrypoint's seed first: BACKUP_RETENTION_DAYS=7 is exported above, so the
# schedule the tools read must be 7 and not the tool default of 14 — which is what
# says the seeding wrote to the path compose points the tools at, rather than to a
# path only the entrypoint believes in.
sched_seed="$(docker exec "$C" palworld-backups --show-schedule 2>/dev/null)"
assert_contains "$sched_seed" '"BACKUP_RETENTION_DAYS": 7' \
  "the entrypoint seeded the schedule where the tools read it ($sched_seed)"

# `python3 -c`, not a heredoc into `python3 -`: `docker exec` without -i attaches no
# stdin, so a heredoc silently runs an EMPTY program and exits 0 — which looked like
# a passing write and left the assertions below reading the seeded file instead.
sched_path="$(docker exec --user root "$C" python3 -c '
import importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("jobd", "/usr/local/sbin/palwarden-jobd")
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
mod.write_backup_schedule({"BACKUP_ENABLED": "true", "BACKUP_INTERVAL_HOURS": "6",
                          "BACKUP_RETENTION_DAYS": "90", "BACKUP_KEEP_MIN": "25"})
print(mod.SCHEDULE_ENV)
' 2>&1)"
assert_contains "$sched_path" "/var/lib/palworld/" \
  "the saved schedule lives on the state volume, not in the writable layer ($sched_path)"
sched_before="$(docker exec "$C" palworld-backups --show-schedule 2>/dev/null)"
assert_contains "$sched_before" '"BACKUP_RETENTION_DAYS": 90' \
  "the non-default retention was saved ($sched_before)"
assert_contains "$sched_before" '"BACKUP_KEEP_MIN": 25' "...and the non-default floor"
assert_contains "$sched_before" '"BACKUP_INTERVAL_HOURS": 6' "...and the non-default interval"

# --force-recreate replaces the container (and its writable layer) while keeping
# the named volumes — exactly what `git pull && docker compose up -d` does.
itest_ensure_network "${PROJECT}_default" \
  || { fail "recreate: pre-up network gate failed (unknown occupant preserved)"; assert_report; exit 1; }
dc up -d --force-recreate >/dev/null 2>&1 || fail "compose up --force-recreate failed"
# The recreate replaced the container's incarnation; record the LIVE id (the
# stale registry line can never match at cleanup). The EXTERNAL network is
# NOT re-created by up: the gate above verified the SAME recorded incarnation
# still answers the name (a verified-owned network survives force-recreate).
track_project_volumes
wait_ready "$C" || fail "server did not come up after --force-recreate"
assert_rc 0 docker exec "$C" test -f "/opt/palworld/backups/$bk_name"
after_sum="$(docker exec "$C" sha256sum -- "$bk_path" | awk '{print $1}')"
assert_eq "$after_sum" "$bk_sum" "the archive survived --force-recreate byte for byte"
# The directory's ownership is the other half: palworld-backup writes into it as
# root and palworld-restore refuses to work from a directory (or parent) any lesser
# account can write. A volume seeded with the wrong ownership would break both
# while the archive itself still sat there.
assert_eq "$(docker exec "$C" stat -c '%U %a' /opt/palworld/backups)" "root 755" \
  "...and the backups directory is still root-owned 0755"
assert_eq "$(docker exec "$C" stat -c '%U' /opt/palworld)" "root" \
  "...and so is its parent, which is what palworld-restore checks"
# The archive itself belongs to the service account, as palworld-backup left it.
assert_eq "$(docker exec "$C" stat -c '%U' "/opt/palworld/backups/$bk_name")" "steam" \
  "...and the archive still belongs to the service account"
# The schedule, read back from the new container: byte-identical, because a
# retention policy that silently resets on an upgrade is how a --prune deletes a
# history the operator was keeping on purpose.
sched_after="$(docker exec "$C" palworld-backups --show-schedule 2>/dev/null)"
assert_eq "$sched_after" "$sched_before" \
  "the schedule saved from the panel survived --force-recreate"
assert_not_contains "$sched_after" '"BACKUP_RETENTION_DAYS": 7' \
  "...and was not overwritten by the BACKUP_* seed in the environment"
assert_eq "$(docker exec "$C" stat -c '%U %a' "$sched_path")" "root 644" \
  "...and the schedule file is still root-owned 0644"
# The seeding is what must not fight it: the entrypoint may only *seed* an absent
# file, so a fresh container with BACKUP_* unset re-rendering it would look exactly
# like this assertion passing while the values came from the environment.
logs_after="$(docker logs "$C" 2>&1)"
assert_not_contains "$logs_after" "rendered $sched_path from BACKUP_* env" \
  "the recreate did not re-render the schedule over the saved one"

# The backups volume's two siblings are volumes for the same reason.
assert_rc 0 docker volume inspect "${PROJECT}_palwarden-config-snapshots"
assert_rc 0 docker volume inspect "${PROJECT}_palwarden-config-backups"

# a changed setting is picked up on reboot even though the file was locked
# (gated down: same membership audit as the first down site above)
if itest_project_members_registered "$PROJECT"; then
  dc down >/dev/null 2>&1
else
  fail "third down refused: unregistered container carries this project's labels (unknown preserved)"
fi
set_server_name "renamed after restart"
itest_ensure_network "${PROJECT}_default" \
  || { fail "third up: pre-up network gate failed (unknown occupant preserved)"; assert_report; exit 1; }
dc up -d >/dev/null 2>&1
track_project_volumes
wait_ready "$C" || fail "server did not come up on third boot"
assert_rc 0 docker exec "$C" grep -qF 'ServerName="renamed after restart"' "$CFG"
assert_rc 0 docker exec "$C" grep -qx 'world-data-v1' "$SAVED_MARKER"

# --- tearing the stack down for real ----------------------------------------
# Volumes go through the token gate, not through compose: the gated `down`
# removes this run's containers only, and each declared volume is then
# removed only while its live creation token still matches the token recorded
# at creation. The EXTERNAL project network survives `down` by design and is
# removed by the EXIT trap's registry pass, targeting its creation-recorded
# ID. An unknown or replaced resource therefore SURVIVES this teardown and
# the census guard fails loudly instead of silently destroying it (S5CO-03 /
# SOLI-02).
if itest_project_members_registered "$PROJECT"; then
  dc down >/dev/null 2>&1
else
  fail "final down refused: unregistered container carries this project's labels (unknown preserved)"
fi
for v in palworld-server palworld-saved palwarden-state palwarden-backups \
         palwarden-config-snapshots palwarden-config-backups palwarden-ops; do
  itest_remove_volume "${PROJECT}_$v" \
    || fail "teardown: refused to remove ${PROJECT}_$v (ownership uncertain — it is LEAKED, not deleted)"
done
assert_rc 1 docker volume inspect "${PROJECT}_palworld-saved"

echo "  scratch kept: $SCRATCH"
assert_report
