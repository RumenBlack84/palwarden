#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# Integration test for the FULL update-apply flow (not just --check): simulates a
# new Steam build and verifies palworld-update, in-container, gracefully stops
# the server, "installs" via a fake SteamCMD, restarts it, and records event
# markers. Uses a dummy server that serves a minimal REST API on :8212 so the
# flow's readiness probes behave like a real server.
#
# Isolation (S5c): the image tag, container name and scratch all carry a fresh
# random identity; the name is collision-checked before the run (a taken name
# fails setup, it is never adopted or removed); cleanup touches only the IDs
# recorded as created by this run; the committed fixture is copied into private
# scratch, so nothing writes through a bind mount into the repository.
#
# Requires docker and an exported TMPDIR (private scratch; host /tmp is refused).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"
# shellcheck source=tests/lib/integration.sh
source "$DIR/../lib/integration.sh"

itest_scratch pw-itest-update >/dev/null \
  || { echo "setup: export TMPDIR to a private scratch first (host /tmp is not used)" >&2; exit 1; }
SCRATCH="$ITEST_SCRATCH"
RUN="$(itest_id)"
IMG="pw-itest-update-$RUN"
C="pw-itest-update-$RUN-c"
WORK="$SCRATCH/work"
trap itest_cleanup EXIT

# Pre-installed dummy server (copy so the test never mutates the committed fixture).
mkdir -p "$WORK"
itest_copy_fixture "$REPO/tests/fixtures/fake-server-rest" "$WORK/server" \
  || { fail "could not copy the fixture into scratch"; assert_report; exit 1; }
mkdir -p "$WORK/server/steamapps"
mkdir -p "$WORK/server/Pal/Saved/SaveGames"
printf '%s\n' 'fixture world before update' > "$WORK/server/Pal/Saved/SaveGames/Level.sav"
printf '"AppState"\n{\n\t"appid" "2394010"\n\t"StateFlags" "4"\n\t"buildid" "100"\n}\n' \
  > "$WORK/server/steamapps/appmanifest_2394010.acf"
cp "$REPO/tests/fixtures/fake-steamcmd" "$WORK/fake-steamcmd"; chmod +x "$WORK/fake-steamcmd"
# palworld-update drops to the container's `steam` user (uid 1000) to run SteamCMD,
# so the bind-mounted tree must be writable by it. Only guaranteed when the host
# uid happens to be 1000 — make it explicit instead (CI checks out as uid 1001).
chmod -R a+rwX "$WORK/server"

echo "  building $IMG ..."
# See test_docker.sh on PALWARDEN_DOCKER_BUILD_OPTS (word-split on purpose).
read -ra BUILD_OPTS <<< "${PALWARDEN_DOCKER_BUILD_OPTS:-}"
itest_reserve_image "$IMG" \
  || { echo "setup: image tag already exists (refusing to retag it): $IMG" >&2; exit 1; }
docker build "${BUILD_OPTS[@]}" -q -f "$REPO/docker/Dockerfile" -t "$IMG" "$REPO" >/dev/null 2>&1 \
  || { fail "build failed"; assert_report; exit 1; }
itest_track_image "$IMG"

# Reproduce a bind-mounted payload owned by a different host UID, even when
# the local test runner happens to share the image's steam UID.
foreign_payload() {
  local name="$1" server="$2" rc
  # Expand paths and identity checks inside the fixture container.
  # shellcheck disable=SC2016
  itest_run "$name" --network none --user 0:0 --entrypoint /bin/sh \
    -v "$server":/fixture "$IMG" -ec '
      test "$(id -u steam)" != 12345
      for path in /fixture/PalServer.sh /fixture/Pal/Binaries/Linux/PalServer-Linux-Shipping; do
        test -f "$path" && test ! -L "$path" || exit 1
        chown 12345 "$path"
        chmod 0755 "$path"
        test "$(stat -c "%u:%a" "$path")" = 12345:755
        s6-setuidgid steam test -x "$path"
      done' >/dev/null || return 1
  rc=$(timeout 15 docker wait "$name") && [[ "$rc" == 0 ]]
}
foreign_payload "$C-ownership" "$WORK/server" \
  || { fail 'could not establish foreign-owned executable payload'; assert_report; exit 1; }

itest_run "$C" --network none \
  -e PALWARDEN_MODE=embedded -e UPDATE_ON_START=false -e ADMIN_PASSWORD=not-a-real-admin-password \
  -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=299 -e STUB_INSTALL_MODE=fail \
  -e STUB_PAYLOAD_DIR=/fixture-payload \
  -v "$REPO/tests/fixtures/fake-server-rest":/fixture-payload:ro \
  -v "$WORK/server":/opt/palworld/server \
  -v "$WORK/fake-steamcmd":/fake-steamcmd:ro \
  "$IMG" >/dev/null \
  || { fail "could not start the fixture container (name collision or docker error)"; assert_report; exit 1; }

# Wait for the (dummy) server + its REST API to come up.
up=0
for _ in $(seq 1 40); do
  if docker exec "$C" sh -c 'sudo palworld-api info 2>/dev/null' | grep -q "servername"; then up=1; break; fi
  sleep 1
done
if [ "$up" = 1 ]; then pass; else
  docker logs "$C" >&2
  fail "server/REST did not come up"; assert_report; exit 1
fi

buildid() { docker exec "$C" python3 -m palwarden_release_launch /opt/palworld/server --build; }
runpid()  { docker exec "$C" s6-svstat /run/service/palworld-server 2>/dev/null | grep -oE 'pid [0-9]+' | grep -oE '[0-9]+'; }

assert_eq "$(buildid)" "100" "starts at buildid 100"
pid_before="$(runpid)"

# --- Simulate a new build (remote 200 > local 100) and apply it -------------
out="$(docker exec -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=200 -e STUB_INSTALL_MODE=ok "$C" palworld-update --wait 1 2>&1)"; rc=$?
assert_eq "$rc" "0" "update-apply exits 0"
assert_contains "$out" "Activated managed release 200-" "reports managed activation"
assert_eq "$(buildid)" "200" "selected release has build 200"
assert_eq "$(docker exec "$C" cat /opt/palworld/server/Pal/Saved/SaveGames/Level.sav)" \
  "fixture world before update" "managed activation preserves the original save bytes"
assert_eq "$(docker exec "$C" python3 -m palwarden_steam_install /opt/palworld/server --metadata-only)" \
  "100" "legacy manifest remains at build 100"
assert_eq "$(docker exec "$C" stat -c '%u:%a' /opt/palworld/server/PalServer.sh /opt/palworld/server/Pal/Binaries/Linux/PalServer-Linux-Shipping)" \
  $'12345:755\n12345:755' 'managed update preserves foreign ownership and mode'

# Server came back up after the restart, with a new supervised pid.
up=0
for _ in $(seq 1 20); do
  docker exec "$C" sh -c 'sudo palworld-api info 2>/dev/null' | grep -q "servername" && { up=1; break; }; sleep 1
done
if [ "$up" = 1 ]; then pass; else fail "server did not come back up after update"; fi
assert_ne "$pid_before" "$(runpid)" "server service was restarted by the update"

# Event markers recorded in the telemetry DB.
events="$(docker exec "$C" python3 -c "import sqlite3;print('|'.join(r[0] for r in sqlite3.connect('/var/lib/palworld/metrics.sqlite3').execute('select label from fps_events')))" 2>/dev/null)"
assert_contains "$events" "Palworld update detected"  "marker: update detected"
assert_contains "$events" "Palworld update completed" "marker: update completed"

# --- No-op case: already current (remote == local == 200) -> no restart ------
pid_now="$(runpid)"
noop_state=$(docker exec "$C" python3 -m palwarden_lifecycle state --json)
out="$(docker exec -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=200 "$C" palworld-update --wait 1 2>&1)"; rc=$?
assert_eq "$rc" "0" "no-op update exits 0"
assert_contains "$out" "no Palworld update available" "no-op reports current"
assert_eq "$(runpid)" "$pid_now" "no-op does not restart the server"
assert_eq "$(docker exec "$C" python3 -m palwarden_lifecycle state --json)" "$noop_state" \
  'a current build check does not publish or complete maintenance'

run_update() {
  local remote="$1" mode="$2"; shift 2
  docker exec -e PALWORLD_STEAMCMD=/fake-steamcmd -e "STUB_REMOTE_BUILDID=$remote" \
    -e "STUB_INSTALL_MODE=$mode" "$@" "$C" palworld-update --wait 0 --startup-timeout 3
}
events_summary() {
  docker exec "$C" python3 -c 'import sqlite3; print(sum(r[0] == "Palworld update completed" for r in sqlite3.connect("/var/lib/palworld/metrics.sqlite3").execute("select label from fps_events")))'
}
stopped() { docker exec "$C" s6-svstat -o up,wantedup,normallyup /run/service/palworld-server; }
lifecycle() { docker exec "$C" python3 -m palwarden_lifecycle state --json; }

# A failed stage must not stop or replace the healthy live release.
completed=$(events_summary)
pid_before="$(runpid)"
selected_before=$(docker exec "$C" readlink /opt/palworld/server/current)
state_before=$(lifecycle)

# Exercise the real s6 jobd and CLI. Target 299 uses a separate attempt record.
job_result=$(docker exec -i "$C" python3 - <<'PY'
import time
import palwarden_jobs as jobs

job_id = jobs.create_job("update_apply", {"confirm": True, "wait": 0})["id"]
deadline = time.monotonic() + 15
while time.monotonic() < deadline:
    item = jobs.read_job(job_id)
    if item["state"] in ("succeeded", "failed"):
        print(item["state"], item["exit_code"])
        print(item["output"])
        break
    time.sleep(0.2)
else:
    raise SystemExit("queued update never reached a terminal state")
PY
); rc=$?
assert_eq "$rc" 0 'real jobd worker finished the queued update'
assert_contains "$job_result" 'failed 65' 'queued update propagates the installer refusal'
assert_contains "$job_result" 'staged SteamCMD install failed (exit 42)' 'queued update reached the actual staging controller'
assert_eq "$(lifecycle)" "$state_before" 'failing queued update leaves lifecycle state unchanged'
assert_eq "$(runpid)" "$pid_before" 'failing queued update does not restart the game'
assert_eq "$(buildid)" 200 'failing queued update leaves the current build selected'
assert_eq "$(events_summary)" "$completed" 'failing queued update emits no completion marker'

out=$(run_update 300 stale 2>&1); rc=$?
assert_eq "$rc" 65 'unverified clean stage fails despite zero SteamCMD exit'
assert_contains "$out" 'could not create or verify' 'stage verification reported failure'
assert_eq "$(buildid)" 200 'the stale build is not promoted'
assert_eq "$(runpid)" "$pid_before" 'unverified stage does not restart the running game'
assert_eq "$(events_summary)" "$completed" 'stale build emitted no completion marker'

out=$(run_update 300 ok 2>&1); rc=$?
assert_eq "$rc" 65 'automatic retry of the failed target is refused'
assert_contains "$out" 'already attempted' 'automatic attempt bound is reported'
out=$(run_update 301 fail 2>&1); rc=$?
assert_eq "$rc" 65 'nonzero SteamCMD result fails staging'
assert_rc 0 docker exec "$C" test ! -e /opt/palworld/server/.fake-partial-install
assert_eq "$(docker exec "$C" readlink /opt/palworld/server/current)" "$selected_before" 'failed installer leaves current unchanged'
assert_eq "$(runpid)" "$pid_before" 'failed installer leaves the original game running'
assert_contains "$(lifecycle)" '"status": "idle"' 'a rejected stage leaves the verified live release eligible for a later wake'
assert_eq "$(lifecycle)" "$state_before" 'pre-cutover failures leave the lifecycle generation and state unchanged'
assert_eq "$(docker exec "$C" cat /opt/palworld/server/Pal/Saved/SaveGames/Level.sav)" \
  'fixture world before update' 'pre-cutover failures preserve the world bytes'
assert_eq "$(events_summary)" "$completed" 'failed SteamCMD emitted no completion marker'

assert_rc 0 docker exec "$C" palworld-graceful-stop --wait 0
out=$(run_update 350 ok 2>&1); rc=$?
assert_eq "$rc" 0 'verified update of a sleeping game succeeds'
assert_contains "$out" 'game remains asleep' 'sleeping update reports the service state'
assert_eq "$(buildid)" 350 'sleeping game files were updated'
assert_eq "$(stopped)" 'false false false' 'update did not wake the sleeping game'

if ! docker exec "$C" systemctl start palworld.service; then
  fail 'readiness control could not start the known-good fixture; post-cutover readiness not exercised'
  lifecycle >&2
  assert_report
  exit 1
fi
ready=0
for _ in $(seq 1 40); do
  if docker exec "$C" palworld-api info >/dev/null 2>&1; then ready=1; break; fi
  sleep .25
done
if [[ "$ready" != 1 || -z $(runpid) ]]; then
  fail 'readiness control requires an authenticated running baseline; post-cutover readiness not exercised'
  assert_report
  exit 1
fi
completed=$(events_summary)
out=$(run_update 400 unready 2>&1); rc=$?
assert_eq "$rc" 65 'configured REST timeout fails the update result'
assert_contains "$out" 'did not pass authenticated readiness' 'reports installed but unready'
assert_eq "$(buildid)" 400 'expected build is installed even though readiness failed'
unready_release=$(docker exec "$C" readlink /opt/palworld/server/current)
witness=$(docker logs "$C" 2>&1 | grep -F "[game] REST 503 release=${unready_release#releases/} pid=")
assert_ne "$witness" '' 'the selected candidate process executed and actually answered the readiness probe with 503'
assert_eq "$(runpid)" '' 'the game is stopped after failed authenticated readiness'
assert_contains "$(lifecycle)" '"status": "unsafe"' 'readiness failure keeps wake fenced'
assert_eq "$(events_summary)" "$completed" 'unready update emitted no completion marker'

# A generic start must not bypass the unsafe readiness fence.
docker exec "$C" systemctl start palworld.service > "$WORK/unsafe-start.log" 2>&1; rc=$?
assert_ne "$rc" 0 'normal start refuses the unsafe selected release'
assert_eq "$(runpid)" '' 'start refusal does not launch a game process'
assert_eq "$(docker logs "$C" 2>&1 | grep -F "[game] REST 503 release=${unready_release#releases/} pid=")" \
  "$witness" 'pre-dispatch refusal adds no candidate readiness witness'

# Native interruption/reaping/recreation (managed-update plan acceptance line 32).
# Incremental allocation: three containers TOTAL (stage, cutover, recreated),
# removed serially => at most ONE additional allocated/running container at once.
# No extra image, named volume, network or published port. Existing suite peak
# remains seven allocated containers (main + ownership helper + five boot cases);
# this block peaks at three, counting the stopped ownership helper. Each phase
# has six fresh bind directories under scratch, reused only for its recreation.
interruption_container() {
  local name="$1" dir="$2"
  itest_run "$name" --network none --entrypoint /bin/sh \
    -e PALWARDEN_MODE=embedded -e UPDATE_ON_START=false \
    -e ADMIN_PASSWORD=not-a-real-admin-password -e PALWORLD_FIXTURE_AUTH=1 \
    -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=500 -e STUB_INSTALL_MODE=ok \
    -e STUB_PAYLOAD_DIR=/fixture-payload -e STUB_STAGE_GATE=/interruption/stage \
    -e STUB_GAME_STOP_GATE=/interruption/stop -e STUB_GAME_LAUNCH_LOG=/interruption/launches \
    -v "$REPO/tests/fixtures/fake-server-rest":/fixture-payload:ro \
    -v "$WORK/fake-steamcmd":/fake-steamcmd:ro \
    -v "$REPO/tests/fixtures/managed-update-interruption.py":/interruption-oracle.py:ro \
    -v "$dir/server":/opt/palworld/server -v "$dir/backups":/opt/palworld/backups \
    -v "$dir/etc":/etc/palworld -v "$dir/state":/var/lib/palworld \
    -v "$dir/ops":/var/lib/palwarden-ops -v "$dir/control":/interruption "$IMG" -ec '
      # Fresh bind roots do not inherit image ownership like named volumes do.
      # Match Dockerfile mount-point metadata, never recursively chown content.
      install -d -o root -g steam -m 0750 /var/lib/palwarden-ops
      install -d -o root -g root -m 0755 /etc/palworld /opt/palworld/backups
      exec /usr/local/bin/palwarden-entrypoint'
}
interruption_case() {
  local phase="$1" dir="$WORK/interruption-$1" name="$C-interruption-$1" cid
  mkdir -p "$dir" || return 1
  itest_copy_fixture "$REPO/tests/fixtures/fake-server-rest" "$dir/server" || return 1
  mkdir -p "$dir/server/steamapps" "$dir/server/Pal/Saved/SaveGames" \
    "$dir/backups" "$dir/etc" "$dir/state" "$dir/ops" "$dir/control/stage" "$dir/control/stop" || return 1
  printf '"AppState"\n{\n"appid" "2394010"\n"StateFlags" "4"\n"buildid" "100"\n}\n' \
    > "$dir/server/steamapps/appmanifest_2394010.acf" || return 1
  printf '%s\n' 'fixture interruption world bytes' > "$dir/server/Pal/Saved/SaveGames/Level.sav" || return 1
  # Only private payload/control scratch is permissive for the steam fixture.
  # Root-trusted ops/config directories retain normal non-writable permissions.
  chmod -R a+rwX "$dir/server" "$dir/control" || return 1
  cid=$(interruption_container "$name" "$dir") || return 1
  if ! timeout 180 docker exec "$cid" python3 /interruption-oracle.py "$phase" \
      > "$dir/execution.log" 2>&1; then
    cat "$dir/execution.log" >&2
    docker logs "$cid" > "$dir/container.log" 2>&1
    return 1
  fi
  docker logs "$cid" > "$dir/container.log" 2>&1 || return 1
  # Captured creation ID is used for exec/logs; mid-suite removal independently
  # rechecks the registry's name/incarnation and removes only the recorded ID.
  itest_remove_container "$name" || return 1
  if [[ "$phase" == cutover ]]; then
    cid=$(interruption_container "$name-recreated" "$dir") || return 1
    if ! timeout 60 docker exec "$cid" python3 /interruption-oracle.py recreated \
        > "$dir/recreation.log" 2>&1; then
      cat "$dir/recreation.log" >&2
      docker logs "$cid" > "$dir/recreated-container.log" 2>&1
      return 1
    fi
    docker logs "$cid" > "$dir/recreated-container.log" 2>&1 || return 1
    itest_remove_container "$name-recreated" || return 1
  fi
  echo "  $phase interruption evidence: $dir (pidfd custody, phase/reap receipts and logs)"
}
for phase in stage cutover; do
  if interruption_case "$phase"; then pass; else
    fail "$phase interruption prerequisites/assertions failed; acceptance not established"
    assert_report
    exit 1
  fi
done

# Real entrypoint, but a fixture SteamCMD in a private volume. Neither a live
# Steam request nor an existing service is needed to hit these boot paths.
mkdir -p "$WORK/pretend-steam"
cp "$WORK/fake-steamcmd" "$WORK/pretend-steam/steamcmd.sh"
boot_case() {
  local label="$1" mode="$2" update_on_start="$3" seed="$4" dir="$WORK/boot-$1" name="$C-$1"
  mkdir -p "$dir" || return 1
  if [[ "$seed" == yes ]]; then
    itest_copy_fixture "$REPO/tests/fixtures/fake-server-rest" "$dir/server" || return 1
    if [[ "$label" == optout ]]; then
      mkdir -p "$dir/server/steamapps" || return 1
      cp "$WORK/server/steamapps/appmanifest_2394010.acf" "$dir/server/steamapps/" || return 1
    fi
  else
    mkdir "$dir/server" || return 1
  fi
  itest_run "$name" --network none -e "UPDATE_ON_START=$update_on_start" \
    -e PALWORLD_STEAMCMD=/fake-steam/steamcmd.sh -e "STUB_INSTALL_MODE=$mode" \
    -e STUB_PAYLOAD_DIR=/fixture-payload -v "$REPO/tests/fixtures/fake-server-rest":/fixture-payload:ro \
    -e STUB_INSTALL_LOG=/opt/palworld/server/.fake-attempts \
    -v "$dir/server":/opt/palworld/server -v "$WORK/pretend-steam":/fake-steam:ro "$IMG" >/dev/null
}
for label in fresh existing unverified; do
  case "$label" in
    fresh) mode=fail; seed=no ;;
    existing) mode=fail; seed=yes ;;
    unverified) mode=stale; seed=yes ;;
  esac
  if ! boot_case "$label" "$mode" true "$seed"; then fail "$label: container allocation failed"; continue; fi
  for _ in $(seq 1 40); do
    docker logs "$C-$label" 2>&1 | grep 'diagnostic' >/dev/null && break
    sleep .25
  done
  log=$(docker logs "$C-$label" 2>&1)
  assert_contains "$log" 'Steam-account release staging did not return a usable result' "$label: diagnostic identifies failure"
  assert_file_contains "$WORK/boot-$label/server/.fake-attempts" 'app_update' "$label: fake installer was exercised"
  assert_eq "$(grep -c '^app_update$' "$WORK/boot-$label/server/.fake-attempts")" 1 "$label: a single bounded clean attempt"
  assert_path_absent "$WORK/boot-$label/server/current" "$label: no release published"
  assert_path_absent "$WORK/boot-$label/server/Pal/Saved/Config/LinuxServer/PalWorldSettings.ini" "$label: no game config seeding"
  assert_ne "$(docker exec "$C-$label" s6-svstat -o up /run/service/palworld-server 2>/dev/null)" true "$label: no game process started"
done
for label in clean optout; do
  case "$label" in
    clean) mode=ok; enabled=true ;;
    optout) mode=fail; enabled=false ;;
  esac
  if ! boot_case "$label" "$mode" "$enabled" yes; then fail "$label: container allocation failed"; continue; fi
  for _ in $(seq 1 40); do
    test "$(docker exec "$C-$label" s6-svstat -o up /run/service/palworld-server 2>/dev/null)" = true && break
    sleep .25
  done
  assert_eq "$(docker exec "$C-$label" s6-svstat -o up /run/service/palworld-server)" true "$label: game comes up"
  if [[ "$enabled" == true ]]; then
    assert_eq "$(grep -c '^app_update$' "$WORK/boot-$label/server/.fake-attempts")" 1 'clean bootstrap stages exactly once'
    assert_eq "$(docker exec "$C-$label" python3 -m palwarden_release_launch /opt/palworld/server --build)" 200 'clean bootstrap publishes the verified target'
  else
    assert_path_absent "$WORK/boot-$label/server/.fake-attempts" 'opt-out never invokes SteamCMD'
  fi
done

echo "  scratch kept: $SCRATCH"
assert_report
