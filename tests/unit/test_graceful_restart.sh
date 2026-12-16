#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# palworld-graceful-restart --apply-config/--apply-engine: the apply must run in
# the window where the server is fully DOWN. The game rewrites its config files
# from memory as it exits, so an apply issued while it still runs is silently
# clobbered mid-shutdown (observed on v1.0.3: the applied values survived on
# disk for a fraction of a second before the exit write put the old ones back).
# And a failed apply must never leave the server down: start anyway, exit
# nonzero so the watching caller sees it.
#
# Drive the s6 stop → apply → start sequence with a fixture supervisor.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
TOOL="$DIR/../../sbin/palworld-graceful-restart"

WORK="$(mktemp -d)"
export PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lifecycle-state"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/svc/palworld-server"
LOG="$WORK/order.log"

export SUPERVISED_FIXTURE="$WORK" PALWORLD_SETTINGS_ENV="$WORK/missing.env"
cat > "$WORK/bin/s6-svstat" <<'EOF'
#!/usr/bin/env bash
cat "$SUPERVISED_FIXTURE/state"
EOF
cat > "$WORK/bin/s6-svwait" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == -D ]] && grep -q '^false false false ' "$SUPERVISED_FIXTURE/state"
EOF
cat > "$WORK/bin/s6-svc" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == -U ]]; then
    echo "s6 up" >> "$SUPERVISED_FIXTURE/order.log"
    rm -f "${!#}/down"
    printf 'true true true 123\n' > "$SUPERVISED_FIXTURE/state"
  fi
done
EOF
cat > "$WORK/bin/apply-ok" <<EOF
#!/usr/bin/env bash
echo "apply config" >> "$LOG"
EOF
cat > "$WORK/bin/apply-fail" <<EOF
#!/usr/bin/env bash
echo "apply config (failing)" >> "$LOG"
exit 1
EOF
cat > "$WORK/bin/engine-ok" <<EOF
#!/usr/bin/env bash
[ "\$1" = "apply" ] || { echo "engine tool called without apply: \$*" >> "$LOG"; exit 64; }
echo "apply engine" >> "$LOG"
EOF
chmod +x "$WORK/bin/"*

restart() {  # restart <extra flags...>
  if [[ -d "$WORK/svc/palworld-server" ]]; then
    touch "$WORK/svc/palworld-server/down"
    printf 'false false false -1\n' > "$WORK/state"
  fi
  PATH="$WORK/bin:$PATH" \
  PALWARDEN_S6_SVC_DIR="$WORK/svc" PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock" \
  PALWORLD_APPLY_BIN="${APPLY_BIN_OVERRIDE:-$WORK/bin/apply-ok}" \
  PALWARDEN_ENGINE_CONFIG_BIN="$WORK/bin/engine-ok" \
    bash "$TOOL" "$@" 2>&1
}

# --- no flags: a plain restart applies nothing ------------------------------
: > "$LOG"
out="$(restart)"; rc=$?
assert_eq "$rc" "0" "plain restart succeeds"
assert_contains "$out" "readiness unverified" "disabled REST does not masquerade as ready"
assert_eq "$(tr '\n' ';' < "$LOG")" "s6 up;" "plain restart of a sleeping game does not apply config or request another stop"

# --- --apply-config runs the apply strictly between down and up -------------
: > "$LOG"
out="$(restart --apply-config)"; rc=$?
assert_eq "$rc" "0" "restart with apply succeeds"
assert_eq "$(tr '\n' ';' < "$LOG")" "apply config;s6 up;" \
  "the apply runs after the server is down and before it is started"
assert_contains "$out" "applied settings while the server was stopped" "and says so"

# --- both flags: config then engine, still inside the window ----------------
: > "$LOG"
out="$(restart --apply-config --apply-engine)"; rc=$?
assert_eq "$rc" "0" "restart with both applies succeeds"
assert_eq "$(tr '\n' ';' < "$LOG")" "apply config;apply engine;s6 up;" \
  "both applies run in the stopped window, config first"

# --- a failed apply still starts the server, and the exit code says so ------
: > "$LOG"
out="$(APPLY_BIN_OVERRIDE="$WORK/bin/apply-fail" restart --apply-config)"; rc=$?
assert_eq "$rc" "1" "a failed apply is reported as a nonzero exit"
assert_eq "$(tr '\n' ';' < "$LOG")" "apply config (failing);s6 up;" \
  "the server is started again even though the apply failed"
assert_contains "$out" "config apply failed" "the failure is named in the output"

# --- an unknown flag is refused, not silently swallowed ---------------------
out="$(restart --apply-everything)" ; rc=$?
assert_eq "$rc" "64" "unknown flag exits 64"

# Refuse unavailable/remote supervision before any service mutation or apply.
: > "$LOG"
out="$(PALWARDEN_MODE=external restart --apply-config)"; rc=$?
assert_eq "$rc" "1" "external mode refuses local restart"
assert_eq "$(<"$LOG")" "" "external mode did not stop, apply, or start"
[[ -d "$WORK/svc/palworld-server" ]] && mv "$WORK/svc/palworld-server" "$WORK/hidden-svc"
out="$(restart --apply-config)"; rc=$?
assert_eq "$rc" "1" "missing s6 service refuses local restart"
assert_eq "$(<"$LOG")" "" "missing s6 service did not stop, apply, or start"

assert_report
