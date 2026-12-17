#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
export FIXTURE="$WORK" PALWORLD_INSTALL_DIR="$WORK/game"
export PALWARDEN_S6_SVC_DIR="$WORK/svc" PALWARDEN_LIFECYCLE_LOCK="$WORK/lock"
export PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lifecycle" PALWORLD_DROP_PRIV=''
export PALWORLD_STEAMCMD="$WORK/bin/steamcmd" PALWARDEN_GRACEFUL_STOP_BIN="$WORK/bin/stop"
export PATH="$WORK/bin:$PATH"
mkdir -p "$WORK/bin" "$WORK/svc/palworld-server" "$WORK/game/steamapps" "$WORK/game/Pal/Binaries/Linux"
manifest="$WORK/game/steamapps/appmanifest_2394010.acf"
printf '"AppState" { "appid" "2394010" "StateFlags" "4" "buildid" "100" }\n' > "$manifest"
for f in PalServer.sh Pal/Binaries/Linux/PalServer-Linux-Shipping; do
    printf '#!/bin/sh\nexit 0\n' > "$WORK/game/$f"
    chmod +x "$WORK/game/$f"
done
cat > "$WORK/bin/steamcmd" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *' +app_update '* ]]; then
    printf '%s\n' "$*" >> "$FIXTURE/install"
    echo 'Success! App 2394010 fully installed.'
    exit "${INSTALL_RC:-0}"
fi
printf '"branches"\n"public"\n"buildid" "200"\n'
EOF
cat > "$WORK/bin/s6-svstat" <<'EOF'
#!/usr/bin/env bash
printf 'false false false -1\n'
EOF
cat > "$WORK/bin/stop" <<'EOF'
#!/usr/bin/env bash
printf 'stop\n' >> "$FIXTURE/stops"
exit "${STOP_RC:-0}"
EOF
cat > "$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIXTURE/systemctl"
exit 1
EOF
chmod +x "$WORK/bin/"*
update() { timeout 8 bash "$DIR/../../sbin/palworld-update" --wait 0 "$@"; }

out=$(update --no-validate 2>&1); rc=$?
assert_eq "$rc" 1 "SteamCMD zero with stale build is not success ($out)"
assert_contains "$out" 'expected build 200' 'reports the mismatched build'
assert_not_contains "$out" 'Palworld update complete:' 'no success for an unverified install'
assert_file_exists "$WORK/install" 'SteamCMD did execute the install command'
assert_file_not_contains "$WORK/install" ' validate ' '--no-validate skips only SteamCMD validation'
assert_path_absent "$WORK/systemctl" 'unverified install issues no legacy start'

rm -f "$WORK/install"
out=$(STOP_RC=1 update 2>&1); rc=$?
assert_eq "$rc" 1 "unconfirmed stop aborts the updater ($out)"
assert_path_absent "$WORK/install" 'unconfirmed stop never invokes app_update'
assert_report
