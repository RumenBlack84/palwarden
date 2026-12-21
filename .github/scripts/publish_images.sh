#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Run from the release checkout, after tests and after Docker logs in to GHCR.
set -euo pipefail

version="${GITHUB_REF_NAME#v}"
revision="$(git rev-parse HEAD)"
repo="${GITHUB_REPOSITORY,,}"
bot_repo="${repo}-discord-bot"
if [[ ! "${GITHUB_REF_NAME}" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ || "$revision" != "$GITHUB_SHA" ]]; then
  printf 'Refusing an invalid stable tag or checkout mismatch.\n' >&2
  exit 1
fi

manifest() {
  python3 .github/scripts/ghcr_manifest.py "$@"
}

require_missing() {
  local result
  if manifest "$1" "$version"; then
    printf 'Refusing to overwrite an existing version: %s:%s\n' "$1" "$version" >&2
    return 1
  else
    result=$?
  fi
  if [[ "$result" != 3 ]]; then
    printf 'Could not establish that %s:%s is absent from a public package.\n' "$1" "$version" >&2
    return 1
  fi
}

push_digest() {
  local output digest
  if ! output="$(docker push "$1")"; then
    printf '%s\n' "$output" >&2
    return 1
  fi
  printf '%s\n' "$output" >&2
  digest="$(printf '%s\n' "$output" | awk '$2 == "digest:" && $4 == "size:" {print $3}')"
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    printf 'Could not identify the manifest digest pushed for %s\n' "$1" >&2
    return 1
  fi
  printf '%s\n' "$digest"
}

confirm_public() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if manifest "$@"; then
      return 0
    fi
    if [[ "$attempt" != 5 ]]; then sleep 3; fi
  done
  printf 'Anonymous digest verification failed for %s:%s\n' "$1" "$2" >&2
  return 1
}

require_missing "$repo"
require_missing "$bot_repo"
main_image="ghcr.io/$repo"
bot_image="ghcr.io/$bot_repo"
docker build --platform linux/amd64 -f docker/Dockerfile -t "$main_image:$version" .
docker build --platform linux/amd64 -f docker/discord-bot/Dockerfile \
  --label "org.opencontainers.image.source=https://github.com/$GITHUB_REPOSITORY" \
  --label "org.opencontainers.image.revision=$revision" \
  --label "org.opencontainers.image.version=$version" -t "$bot_image:$version" .
# Guard again after the builds; there is no atomic check-and-put across GHCR.
require_missing "$repo"
require_missing "$bot_repo"
main_digest="$(push_digest "$main_image:$version")"
bot_digest="$(push_digest "$bot_image:$version")"
confirm_public "$repo" "$version" "$main_digest"
confirm_public "$bot_repo" "$version" "$bot_digest"

printf 'Verified version %s: main=%s bot=%s\n' "$version" "$main_digest" "$bot_digest"

# Promote by digest without rebuilding. GHCR aliases are not atomic; verify
# the bot alias before moving the main channel, then check the final pair.
if ! docker buildx imagetools create --prefer-index=false --tag "$bot_image:latest" "$bot_image@$bot_digest" ||
   ! confirm_public "$bot_repo" latest "$bot_digest" ||
   ! docker buildx imagetools create --prefer-index=false --tag "$main_image:latest" "$main_image@$main_digest" ||
   ! confirm_public "$bot_repo" latest "$bot_digest" ||
   ! confirm_public "$repo" latest "$main_digest"; then
  printf 'Stable aliases may be out of sync. Inspect both latest tags, then complete only the missing or incorrect alias by digest: main=%s@%s bot=%s@%s. Do not rebuild or overwrite :%s.\n' \
    "$main_image" "$main_digest" "$bot_image" "$bot_digest" "$version" >&2
  exit 1
fi
