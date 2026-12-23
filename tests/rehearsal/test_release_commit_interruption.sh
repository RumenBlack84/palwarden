#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# SOL-RC-01: standalone serial native commit-boundary interruption/recreation.
# Run separately from CI shards: requires an already-built reviewed image
# by exact digest. Never builds/pulls.
set -euo pipefail
# Bound every Docker client request, including setup/logging/identity cleanup;
# narrower exec timeouts below remain authoritative. No daemon setting changes.
docker() { command timeout 300 docker "$@"; }
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
# shellcheck source=tests/lib/integration.sh
source "$DIR/../lib/integration.sh"
: "${PALWARDEN_TEST_IMAGE:?set an existing reviewed local image digest}"
IMG="$PALWARDEN_TEST_IMAGE"
[[ "$IMG" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo 'exact image digest required' >&2; exit 1; }
[[ "$(docker image inspect --format '{{.Id}}' "$IMG")" == "$IMG" ]] || exit 1
itest_scratch pw-commit >/dev/null
SCRATCH="$ITEST_SCRATCH"
RUN="$(itest_id)"
trap itest_cleanup EXIT

container() {
  local name="$1" dir="$2"
  itest_run "$name" --pull never --network none --entrypoint /bin/sh \
    -e PALWARDEN_MODE=embedded -e UPDATE_ON_START=false \
    -e ADMIN_PASSWORD=not-a-real-admin-password -e PALWORLD_FIXTURE_AUTH=1 \
    -e PALWORLD_STEAMCMD=/fake-steamcmd -e STUB_REMOTE_BUILDID=500 -e STUB_INSTALL_MODE=ok \
    -e STUB_PAYLOAD_DIR=/fixture-payload -e STUB_GAME_LAUNCH_LOG=/interruption/launches \
    -v "$dir/payload":/fixture-payload:ro \
    -v "$dir/fake-steamcmd":/fake-steamcmd:ro \
    -v "$REPO/tests/fixtures":/fixtures:ro \
    -v "$dir/server":/opt/palworld/server -v "$dir/saved":/opt/palworld/server/Pal/Saved \
    -v "$dir/backups":/opt/palworld/backups -v "$dir/etc":/etc/palworld \
    -v "$dir/state":/var/lib/palworld -v "$dir/ops":/var/lib/palwarden-ops \
    -v "$dir/control":/interruption "$IMG" -ec '
      install -d -o root -g steam -m 0750 /var/lib/palwarden-ops
      install -d -o root -g root -m 0755 /etc/palworld /opt/palworld/backups
      exec /usr/local/bin/palwarden-entrypoint'
}

rows=(update-pointer-before update-pointer-after
      rollback-world-before rollback-world-empty rollback-world-after
      rollback-pointer-before rollback-pointer-after)
for row in "${rows[@]}"; do
  dir="$SCRATCH/$row"
  name="pw-commit-$RUN-$row"
  mkdir -p "$dir"
  itest_copy_fixture "$REPO/tests/fixtures/fake-server-rest" "$dir/server"
  itest_copy_fixture "$REPO/tests/fixtures/fake-server-rest" "$dir/payload"
  cp "$REPO/tests/fixtures/fake-steamcmd" "$dir/fake-steamcmd"
  chmod +x "$dir/fake-steamcmd"
  mkdir -p "$dir/server/steamapps" "$dir/server/Pal/Saved" "$dir/saved/SaveGames" \
    "$dir/backups" "$dir/etc" "$dir/state" "$dir/ops" "$dir/control"
  printf '"AppState"\n{\n"appid" "2394010"\n"StateFlags" "4"\n"buildid" "100"\n}\n' \
    > "$dir/server/steamapps/appmanifest_2394010.acf"
  printf '%s\n' 'initial disposable world' > "$dir/saved/SaveGames/Level.sav"
  chmod -R a+rwX "$dir/server" "$dir/saved" "$dir/control"
  # Bind this run to the actual installed subjects, not merely a local image tag.
  for subject in "$REPO"/lib/*.py "$REPO"/lib/*bash "$REPO"/sbin/*; do
    [[ -f "$subject" ]] || continue
    digest=$(sha256sum "$subject")
    printf '%s  /usr/local/%s\n' "${digest%% *}" "${subject#"$REPO/"}" \
      >> "$dir/control/subjects.sha256"
  done
  cid=$(container "$name" "$dir")
  timeout 15 docker exec "$cid" sha256sum -c /interruption/subjects.sha256 > "$dir/subjects.log" 2>&1
  if ! timeout 240 docker exec "$cid" env PYTHONPATH=/usr/local/lib \
      python3 /fixtures/native-commit-interruption.py "$row" > "$dir/execution.log" 2>&1; then
    docker logs "$cid" > "$dir/container.log" 2>&1 || true
    echo "FAIL $row; evidence: $dir" >&2
    exit 1
  fi
  docker logs "$cid" > "$dir/container.log" 2>&1
  itest_remove_container "$name"
  cid=$(container "$name-recreated" "$dir")
  timeout 15 docker exec "$cid" sha256sum -c /interruption/subjects.sha256 > "$dir/recreated-subjects.log" 2>&1
  if ! timeout 60 docker exec "$cid" env PYTHONPATH=/usr/local/lib \
      python3 /fixtures/native-commit-interruption.py recreated > "$dir/recreation.log" 2>&1; then
    docker logs "$cid" > "$dir/recreated-container.log" 2>&1 || true
    echo "FAIL $row recreation; evidence: $dir" >&2
    exit 1
  fi
  docker logs "$cid" > "$dir/recreated-container.log" 2>&1
  itest_remove_container "$name-recreated"
  echo "PASS $row interruption + same-mount recreation; evidence: $dir"
done
printf 'PASS all %s native commit-boundary rows; scratch kept: %s\n' "${#rows[@]}" "$SCRATCH"
