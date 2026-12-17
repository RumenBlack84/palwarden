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
if [ "$up" = 1 ]; then pass; else fail "server/REST did not come up"; fi

buildid() { docker exec "$C" python3 -m palwarden_steam_install /opt/palworld/server --metadata-only; }
runpid()  { docker exec "$C" s6-svstat /run/service/palworld-server 2>/dev/null | grep -oE 'pid [0-9]+' | grep -oE '[0-9]+'; }

assert_eq "$(buildid)" "100" "starts at buildid 100"
pid_before="$(runpid)"

# --- Simulate a new build (remote 200 > local 100) and apply it -------------
out="$(docker exec -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=200 "$C" palworld-update --wait 1 2>&1)"; rc=$?
assert_eq "$rc" "0" "update-apply exits 0"
assert_contains "$out" "update complete" "reports update complete"
assert_eq "$(buildid)" "200" "manifest bumped to new build 200"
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
out="$(docker exec -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=200 "$C" palworld-update --wait 1 2>&1)"; rc=$?
assert_eq "$rc" "0" "no-op update exits 0"
assert_contains "$out" "no Palworld update available" "no-op reports current"
assert_eq "$(runpid)" "$pid_now" "no-op does not restart the server"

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

# Wrong result despite a zero SteamCMD return must not start the game.
completed=$(events_summary)
out=$(run_update 300 stale 2>&1); rc=$?
assert_eq "$rc" 1 'stale build after zero SteamCMD exit fails'
assert_contains "$out" 'expected build 300' 'stale result reports the target it missed'
assert_eq "$(buildid)" 200 'the stale build is not promoted'
assert_eq "$(stopped)" 'false false false' 'stale install did not start the game'
assert_contains "$(lifecycle)" '"status": "unsafe"' 'stale install fences wake'
assert_eq "$(events_summary)" "$completed" 'stale build emitted no completion marker'

out=$(run_update 300 fail 2>&1); rc=$?
assert_eq "$rc" 42 'nonzero SteamCMD result propagates'
assert_rc 0 docker exec "$C" test -f /opt/palworld/server/.fake-partial-install
assert_eq "$(stopped)" 'false false false' 'partially modified install is left down'
assert_eq "$(events_summary)" "$completed" 'failed SteamCMD emitted no completion marker'

out=$(run_update 300 ok 2>&1); rc=$?
assert_eq "$rc" 0 'verified update of a sleeping game succeeds'
assert_contains "$out" 'Game remains stopped' 'sleeping update reports the service state'
assert_eq "$(buildid)" 300 'sleeping game files were updated'
assert_eq "$(stopped)" 'false false false' 'update did not wake the sleeping game'

assert_rc 0 docker exec "$C" systemctl start palworld.service
for _ in $(seq 1 40); do
  docker exec "$C" palworld-api info >/dev/null 2>&1 && break
  sleep .25
done
assert_rc 0 docker exec "$C" palworld-api info
pid_before="$(runpid)"
completed=$(events_summary)
out=$(run_update 400 unready 2>&1); rc=$?
assert_eq "$rc" 1 'configured REST timeout fails the update result'
assert_contains "$out" 'startup/readiness was not confirmed' 'reports installed but unready'
assert_eq "$(buildid)" 400 'expected build is installed even though readiness failed'
assert_ne "$(runpid)" '' 'game process still runs after REST timeout'
assert_ne "$(runpid)" "$pid_before" 'the updated game was actually started'
assert_contains "$(lifecycle)" '"status": "unsafe"' 'readiness failure keeps wake fenced'
assert_eq "$(events_summary)" "$completed" 'unready update emitted no completion marker'

# This call intentionally disables REST only for the controller. The running
# fixture ignores that config change until its supervisor lifecycle runs.
out=$(run_update 500 ok -e PALWORLD_SETTINGS_ENV=/nonexistent-fixture-env 2>&1); rc=$?
assert_eq "$rc" 0 'explicitly unconfigured REST is a successful, unverified startup'
assert_contains "$out" 'readiness unverified' 'unconfigured REST is not reported healthy'
assert_eq "$(buildid)" 500 'unconfigured REST does not bypass install verification'

# Real entrypoint, but a fixture SteamCMD in a private volume. Neither a live
# Steam request nor an existing service is needed to hit these boot paths.
mkdir -p "$WORK/pretend-steam"
cp "$WORK/fake-steamcmd" "$WORK/pretend-steam/steamcmd.sh"
boot_case() {
  local label="$1" mode="$2" update_on_start="$3" seed="$4" dir="$WORK/boot-$1" name="$C-$1"
  mkdir -p "$dir" || return 1
  if [[ "$seed" == yes ]]; then
    itest_copy_fixture "$REPO/tests/fixtures/fake-server-rest" "$dir/server" || return 1
    if [[ "$label" == retry ]]; then
      foreign_payload "$name-ownership" "$dir/server" || return 1
    fi
  else
    mkdir "$dir/server" || return 1
  fi
  itest_run "$name" --network none -e "UPDATE_ON_START=$update_on_start" \
    -e STEAMCMDDIR=/fake-steam -e "STUB_INSTALL_MODE=$mode" \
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
  rc=$(timeout 40 docker wait "$C-$label")
  assert_eq "$rc" 1 "$label: boot fails after installer exhaustion"
  log=$(docker logs "$C-$label" 2>&1)
  assert_contains "$log" 'exhausted three attempts without a verified install' "$label: diagnostic identifies failure"
  assert_file_contains "$WORK/boot-$label/server/.fake-attempts" 'app_update' "$label: fake installer was exercised"
  assert_eq "$(wc -l < "$WORK/boot-$label/server/.fake-attempts")" 3 "$label: bounded retries"
  assert_path_absent "$WORK/boot-$label/server/Pal/Saved/Config/LinuxServer/PalWorldSettings.ini" "$label: no game config seeding"
  assert_not_contains "$log" 'service enabled: palworld-server' "$label: no game supervisor selected"
done
for label in retry optout; do
  case "$label" in
    retry) mode=fail-first; enabled=true ;;
    optout) mode=fail; enabled=false ;;
  esac
  if ! boot_case "$label" "$mode" "$enabled" yes; then fail "$label: container allocation failed"; continue; fi
  for _ in $(seq 1 40); do
    test "$(docker exec "$C-$label" s6-svstat -o up /run/service/palworld-server 2>/dev/null)" = true && break
    sleep .25
  done
  assert_eq "$(docker exec "$C-$label" s6-svstat -o up /run/service/palworld-server)" true "$label: game comes up"
  if [[ "$enabled" == true ]]; then
    assert_eq "$(wc -l < "$WORK/boot-$label/server/.fake-attempts")" 2 'retry succeeds on its verified second attempt'
    assert_eq "$(docker exec "$C-$label" stat -c '%u:%a' /opt/palworld/server/PalServer.sh /opt/palworld/server/Pal/Binaries/Linux/PalServer-Linux-Shipping)" \
      $'12345:755\n12345:755' 'boot update preserves foreign ownership and mode'
  else
    assert_path_absent "$WORK/boot-$label/server/.fake-attempts" 'opt-out never invokes SteamCMD'
  fi
done

echo "  scratch kept: $SCRATCH"
assert_report
