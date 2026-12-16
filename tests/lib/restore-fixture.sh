#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant

# Restore checks the entire scratch ancestry, not just the private mktemp leaf.
# Diagnose a bad testbed before creating fixtures or waiting for stub children.
restore_fixture_work() {
  local parent path uid mode me
  parent=$(realpath -e -- "${PALWARDEN_RESTORE_TEST_TMPDIR:-${TMPDIR:-/tmp}}") || return 1
  me=$(id -u) || return 1
  path=$parent
  while :; do
    read -r uid mode < <(stat -Lc '%u %a' -- "$path") || return 1
    if [[ ! -d "$path" || ( "$uid" != "$me" && "$uid" != 0 ) ]] ||
       (( !(8#$mode & 01000) && (8#$mode & 0022) )); then
      printf 'restore fixture setup: unsafe ancestor %s (uid %s, mode %s); set PALWARDEN_RESTORE_TEST_TMPDIR to a trusted scratch root\n' \
        "$path" "$uid" "$mode" >&2
      return 1
    fi
    [[ "$path" != / ]] || break
    path=$(dirname -- "$path") || return 1
  done
  mktemp -d -- "$parent/pw-restore.XXXXXX"
}
