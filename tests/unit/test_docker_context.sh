#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Source-policy guard: private agent state and env files must not enter build contexts.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"
for pattern in '.hermes/' '.superpowers/' 'graphify-out/' '.env' '**/.env'; do
  if grep -Fxq -- "$pattern" "$REPO/.dockerignore"; then
    pass
  else
    fail "Docker context must exclude $pattern"
  fi
done
assert_file_exists "$REPO/docker/discord-bot/COPYING" "the sidecar's explicit license artifact remains available"
assert_file_exists "$REPO/docker/discord-bot/NOTICE" "the sidecar's dependency notice remains available"
assert_report
