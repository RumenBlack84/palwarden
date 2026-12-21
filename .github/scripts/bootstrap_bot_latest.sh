#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Run only from the confirmed, release-serialized bootstrap workflow.
set -euo pipefail
main=rumenblack84/palwarden
bot=rumenblack84/palwarden-discord-bot
main_digest=sha256:fdb39b9387fa5a5ae104557a778126562cd37765ff748d005a20be9339e32426
bot_digest=sha256:1f1f3749ecd019df3ab8da6e7acb7b7f046443b889e5d13dc5bd856615f537f9
manifest() { python3 .github/scripts/ghcr_manifest.py "$@"; }
verify_pair() {
  manifest "$main" 1.0.0 "$main_digest" &&
  manifest "$main" latest "$main_digest" &&
  manifest "$bot" 1.0.0 "$bot_digest"
}
test "$(git rev-parse 'refs/tags/v1.0.0^{commit}')" = aac591da1af65700671b45780ac2f4dc84380780
verify_pair
if alias_digest=$(manifest "$bot" latest); then
  if [[ "$alias_digest" != "$bot_digest" ]]; then
    printf 'Refusing to overwrite a different bot latest digest.\n' >&2
    exit 1
  fi
  printf 'Bot latest already points at the published 1.0.0 digest.\n'
else
  status=$?
  if [[ "$status" != 3 ]]; then
    printf 'Could not establish that bot latest is missing.\n' >&2
    exit 1
  fi
  docker buildx imagetools create --prefer-index=false --tag "ghcr.io/$bot:latest" "ghcr.io/$bot@$bot_digest"
fi
for attempt in 1 2 3 4 5; do
  if manifest "$bot" latest "$bot_digest"; then
    verify_pair
    exit 0
  fi
  if [[ "$attempt" != 5 ]]; then sleep 3; fi
done
printf 'Bot latest readback failed; inspect %s:latest before any retry. Expected %s.\n' "$bot" "$bot_digest" >&2
exit 1
