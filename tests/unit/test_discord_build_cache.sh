#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Source-contract checks for the opt-in Buildx GHA cache seam on the Discord
# fixture builds. No Docker needed: proves the command shape, the opt-in
# wiring, credential hygiene, and that the release and local build paths do
# not consult the GHA cache at all.
# SC2016: the single-quoted $-strings below are deliberate literal matches.
# shellcheck disable=SC2016
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"

SUITE="$REPO/tests/integration/test_discord_wake.sh"
CI="$REPO/.github/workflows/ci.yml"
REL="$REPO/.github/workflows/release.yml"
PUB="$REPO/.github/scripts/publish_images.sh"

# --- the seam: opt-in, scoped, credential-free, clean-fallback ---------------
body="$(awk '/^pw_build_fixture\(\)/,/^}$/' "$SUITE")"
if [ -n "$body" ]; then pass "pw_build_fixture exists"; else
  fail "pw_build_fixture missing"; assert_report; exit 1; fi
assert_contains "$body" '${PALWARDEN_DISCORD_CACHE:-}' "cache path is opt-in via PALWARDEN_DISCORD_CACHE"
assert_contains "$body" 'type=gha,scope=${scope},version=2' "cache scope and v2 are passed per image"
assert_contains "$body" '--cache-to "type=gha,mode=max,scope=${scope},version=2,timeout=45s,ignore-error=true"' "optional bounded cache export is mode=max per scope"
assert_contains "$body" '--platform linux/amd64' "cache path pins the platform"
assert_contains "$body" '--load' "cache path loads the image locally (fixture tag ownership)"
assert_contains "$body" '--builder "$PW_CACHE_BUILDER"' "cache path uses an explicit builder"
assert_contains "$body" 'docker buildx create --driver docker-container' "docker-container driver, created per run"
assert_contains "$body" 'falling back to CLEAN build' "cache failure falls back to a clean build"
# The function's last command is the plain local build (default path AND the
# post-cache-failure fallback): unchanged command shape from before the seam.
case "$body" in
  *'docker build -q -t "$tag" -f "$REPO/$dfile" "$REPO" > "$log" 2>&1
}') pass "default/fallback path is the plain docker build" ;;
  *) fail "plain docker build must remain the function's default/fallback" ;;
esac
# Credential hygiene: the runner token may only be tested for presence; it
# must never be echoed, printed, written, or passed as a buildx secret.
assert_not_contains "$body" '--secret' "no buildx secrets"
if printf '%s\n' "$body" | grep -E '(echo|printf|tee|>>).*ACTIONS_RUNTIME_TOKEN' >/dev/null; then
  fail "ACTIONS_RUNTIME_TOKEN must never be emitted or written"
else
  pass "ACTIONS_RUNTIME_TOKEN is only tested for presence"
fi
# Distinct scopes per image at the two call sites.
assert_file_contains "$SUITE" 'pw_build_fixture "$MAIN_IMG" docker/Dockerfile "palwarden-main"' "main image uses its own scope"
assert_file_contains "$SUITE" 'pw_build_fixture "$BOT_IMG" docker/discord-bot/Dockerfile "palwarden-discord-bot"' "bot image uses its own scope"
# Fixture custody: tags are still registered with the run's image registry.
if grep -A3 'pw_build_fixture "$MAIN_IMG"' "$SUITE" | grep -q 'itest_track_image "$MAIN_IMG"' \
   && grep -A3 'pw_build_fixture "$BOT_IMG"' "$SUITE" | grep -q 'itest_track_image "$BOT_IMG"'; then
  pass "both fixture tags remain registered for cleanup"
else
  fail "fixture tag registration must follow each build"
fi
# The ephemeral builder is owned and removed by this run's teardown.
assert_contains "$(awk '/^cleanup\(\)/,/^}$/' "$SUITE")" 'docker buildx rm "$PW_CACHE_BUILDER"' "teardown removes the ephemeral builder"

# --- workflow wiring: discord shard only, no secrets/permissions broadened ---
discord_job="$(awk '/^  integration_discord:/,/^  integration_idle:/' "$CI")"
assert_contains "$discord_job" 'PALWARDEN_DISCORD_CACHE: gha' "discord shard opts into the GHA cache"
assert_contains "$discord_job" 'crazy-max/ghaction-github-runtime@878d8b7a6623bf7103d29f99dc61bf060c1253a5' "inline Buildx has pinned cache runtime setup"
assert_not_contains "$discord_job" 'secrets.' "discord shard uses no raw secrets"
assert_not_contains "$discord_job" 'permissions:' "discord shard broadens no permissions"
for job in integration_idle integration_core; do
  job_body="$(awk -v s="^  ${job}:" -v e='^  integration:' 'BEGIN{p=0} $0 ~ s {p=1} p && $0 ~ e {exit} p' "$CI")"
  assert_not_contains "$job_body" 'PALWARDEN_DISCORD_CACHE' "$job must not consult the GHA cache"
done

# --- release and local paths never consult the GHA cache ----------------------
for f in "$REL" "$PUB" "$REPO/.github/workflows/promote-release.yml"; do
  assert_file_not_contains "$f" 'type=gha' "release path must not use the GHA cache: $f"
  assert_file_not_contains "$f" 'PALWARDEN_DISCORD_CACHE' "release path must not opt into the cache: $f"
  assert_file_not_contains "$f" 'buildx build' "release path keeps plain docker builds: $f"
done
for f in tests/integration/test_docker.sh tests/integration/test_idle_knock.sh \
         tests/integration/test_update_apply.sh; do
  assert_file_not_contains "$REPO/$f" 'PALWARDEN_DISCORD_CACHE' "local build path unchanged: $f"
done

# --- base pin: named tag AND digest, with a documented review policy ---------
assert_file_contains "$REPO/docker/Dockerfile" \
  'FROM cm2network/steamcmd:root@sha256:' "SteamCMD base is pinned by tag+digest"
assert_file_contains "$REPO/docker/Dockerfile" 'Update policy' "base pin documents an update policy"

assert_report
