#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Exercise the actual teardown classifiers with typed, target-bound CLI errors.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
python3 - "$DIR/test_integration_teardown.sh" "$WORK/helpers.sh" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
parts = []
for name in ("twd_owned_gone", "twd_volume_state"):
    anchor = name + "() {\n"
    assert source.count(anchor) == 1
    start = source.index(anchor)
    end = source.index("\n}\n", start) + 3
    parts.append(source[start:end])
Path(sys.argv[2]).write_text("\n".join(parts))
PY
rc=$?
if [ "$rc" -ne 0 ]; then fail "classifier extraction failed"; assert_report; exit 1; fi
source "$WORK/helpers.sh"
docker() {
  case "${1-} ${2-}" in
    'inspect --type'|'network inspect'|'volume inspect') : ;;
    *) printf 'STUB_SCOPE\n' >&2; return 99 ;;
  esac
  printf 'inspect\n' >> "$WORK/calls"
  printf '%s' "$CASE_OUT"
  printf '%s' "$CASE_ERR" >&2
  return "$CASE_RC"
}
probe() {
  local label="$1" kind="$2" expected="$3" actual
  CASE_RC="$4"; CASE_OUT="$5"; CASE_ERR="$6"
  : > "$WORK/calls"
  if [ "$kind" = volume ]; then
    twd_volume_state wanted; actual=$?
  else
    twd_owned_gone "$kind" wanted; actual=$?
  fi
  assert_eq "$actual" "$expected" "$label classification"
  assert_eq "$(wc -l < "$WORK/calls" | tr -d ' ')" 1 "$label reaches one inspection"
}
probe container-present container 1 0 'wanted' ''
probe container-legacy-absent container 0 1 '' 'Error: No such container: wanted'
probe container-daemon-absent container 0 1 '' 'Error response from daemon: No such container: wanted'
probe container-generic-object-absent container 0 1 '' 'Error: No such object: wanted'
probe container-generic-object-wrong-target container 2 1 '' 'Error: No such object: foreign'
probe container-wrong-target container 2 1 '' 'Error: No such container: foreign'
probe container-no-such-host container 2 1 '' 'dial tcp: No such host'
probe container-permission container 2 1 '' 'permission denied'
probe network-present network 1 0 'wanted' ''
probe network-legacy-absent network 0 1 '' 'Error: No such network: wanted'
probe network-current-absent network 0 1 '' 'Error response from daemon: network wanted not found'
probe network-wrong-target network 2 1 '' 'Error response from daemon: network foreign not found'
probe network-dns-failure network 2 1 '' 'network lookup: host not found'
probe network-generic-object-unknown network 2 1 '' 'Error: No such object: wanted'
probe network-timeout network 2 1 '' 'context deadline exceeded'
probe volume-present volume 0 0 'fixture-owner-token' ''
assert_eq "$TWD_VTOK" 'fixture-owner-token' 'present ownership metadata is preserved'
probe volume-legacy-absent volume 1 1 '' 'Error: No such volume: wanted'
probe volume-current-absent volume 1 1 '' 'Error response from daemon: get wanted: no such volume'
probe volume-current-blank-stdout volume 1 1 $'\n' 'Error response from daemon: get wanted: no such volume'
probe volume-wrong-target volume 2 1 '' 'Error: No such volume: foreign'
probe volume-no-such-host volume 2 1 '' 'dial tcp: No such host'
probe volume-permission volume 2 1 '' 'permission denied'
probe volume-silent-failure volume 2 1 '' ''
assert_report
