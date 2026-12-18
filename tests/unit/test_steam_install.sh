#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/steamapps" "$WORK/Pal/Binaries/Linux"
MANIFEST="$WORK/steamapps/appmanifest_2394010.acf"
BINARY="$WORK/Pal/Binaries/Linux/PalServer-Linux-Shipping"
touch "$WORK/PalServer.sh" "$BINARY"
chmod +x "$WORK/PalServer.sh" "$BINARY"
verify() { PYTHONPATH="$DIR/../../lib" python3 -m palwarden_steam_install "$WORK" "$@"; }
acf() { printf '"AppState" { %s }\n' "$1" > "$MANIFEST"; }
valid='"appid" "2394010" "StateFlags" "4" "buildid" "200"'
acf "$valid "'"InstalledDepots" { "42" { "buildid" "999" } } "name" "Game { // }"'
out=$(verify --expected-build 200 2>&1); rc=$?
assert_eq "$rc" 0 'verified exact, fully installed build with nested depot metadata'
assert_eq "$out" 200 'only the direct installed build ID is returned'
assert_rc 1 verify --expected-build 201
acf '"appid" "2394010" "StateFlags" "4" "InstalledDepots" { "buildid" "200" }'
assert_rc 1 verify
acf "$valid "'"buildid" "200"'
assert_rc 1 verify
acf '"appid" "9999" "StateFlags" "4" "buildid" "200"'
assert_rc 1 verify
for invalid in 0 -5 not-a-build; do
  acf "\"appid\" \"2394010\" \"StateFlags\" \"4\" \"buildid\" \"$invalid\""
  assert_rc 1 verify
 done
for flags in 2 6 1538; do
  acf "\"appid\" \"2394010\" \"StateFlags\" \"$flags\" \"buildid\" \"200\""
  assert_rc 1 verify
 done
printf '%s\n' '"AppState" { "appid" "2394010" "StateFlags" "4" "buildid" "200"' > "$MANIFEST"
assert_rc 1 verify
acf "$valid"
chmod -x "$BINARY"
assert_rc 1 verify
assert_eq "$(verify --metadata-only)" 200 'metadata-only mode does not check the executable payload'
assert_rc 1 verify --expected-build 201 --prepare-executables
assert_eq "$(stat -c %A "$BINARY" | cut -c4)" '-' 'wrong build does not change executable mode'
assert_eq "$(verify --expected-build 200 --prepare-executables)" 200 'verified install repairs owner execute permission if needed'
assert_rc 0 verify --expected-build 200
rm -f "$MANIFEST"
mkfifo "$MANIFEST"
assert_rc 1 timeout 4 env PYTHONPATH="$DIR/../../lib" python3 -m palwarden_steam_install "$WORK"
assert_report
