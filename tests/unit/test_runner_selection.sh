#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Exercise a private test tree; never invoke the real Docker/live suites.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/tests/lib/assert.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tests/"{unit,integration,live/lib} "$T/bin" "$T/no-docker"
cp "$ROOT/tests/run.sh" "$T/tests/run.sh"
for bin in bash dirname; do
  ln -s "$(command -v "$bin")" "$T/bin/$bin"
  ln -s "$(command -v "$bin")" "$T/no-docker/$bin"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/docker"
chmod +x "$T/bin/docker"
# Stub source intentionally preserves variables for expansion by the child.
# shellcheck disable=SC2016
printf 'printf "unit\\n" >> "$TRACE"\nexit "${UNIT_RC:-0}"\n' > "$T/tests/unit/test_dummy.sh"
# shellcheck disable=SC2016
printf 'printf "live\\n" >> "$TRACE"\n' > "$T/tests/live/test_dummy.sh"
# shellcheck disable=SC2016
printf 'live_require_testbed() { printf "guard\\n" >> "$TRACE"; }\nlive_reset_world() { printf "reset\\n" >> "$TRACE"; }\n' > "$T/tests/live/lib/testbed.sh"
for f in "$ROOT"/tests/integration/test_*.sh; do
  name="${f##*/}"
  printf '%s\n' "$name" >> "$T/inventory"
  # shellcheck disable=SC2016
  printf 'printf "%%s\\n" "%s" >> "$TRACE"\nexit "${INTEGRATION_RC:-0}"\n' "$name" > "$T/tests/integration/$name"
done
run() {
  : > "$T/trace"
  TRACE="$T/trace" RUN_INTEGRATION="${INTEGRATION:-0}" RUN_LIVE=0 PATH="$T/${BIN:-bin}" \
    bash "$T/tests/run.sh" "$@" > "$T/output" 2>&1
  RC=$?
  TRACE_TEXT="$(<"$T/trace")"
}
run
assert_eq "$RC" 0
assert_eq "$TRACE_TEXT" unit 'default runs units only'
run --integration
assert_eq "$RC" 0
assert_contains "$TRACE_TEXT" unit 'legacy combined includes units'
assert_contains "$TRACE_TEXT" test_update_apply.sh 'legacy combined includes integration'
INTEGRATION=1 run
assert_contains "$TRACE_TEXT" test_docker.sh 'environment combined mode'
for shard in discord idle core; do
  run --integration-only "$shard"
  assert_eq "$RC" 0 "$shard selection succeeds"
  assert_not_contains "$TRACE_TEXT" unit 'integration-only excludes units'
  printf '%s\n' "$TRACE_TEXT" >> "$T/shard-traces"
  case "$shard" in
    discord) assert_eq "$TRACE_TEXT" test_discord_wake.sh ;;
    idle) assert_eq "$TRACE_TEXT" test_idle_knock.sh ;;
    core) assert_eq "$TRACE_TEXT" $'test_docker.sh\ntest_persistence.sh\ntest_update_apply.sh' ;;
  esac
done
assert_eq "$(sort "$T/shard-traces")" "$(sort "$T/inventory")" 'every discovered suite executes exactly once across shards'
INTEGRATION=1 run --integration-only core
assert_ne "$RC" 0 'integration-only rejects combined environment mode'
assert_eq "$TRACE_TEXT" ''
for args in '--integration-only' '--integration-only bogus' '--integration-only core --integration' '--integration-only core --live' '--integration-only core --reset-world' '--integration-only core --integration-only idle'; do
  # Intentional word splitting: these are fixed argument vectors, not user input.
  # shellcheck disable=SC2086
  run $args
  assert_ne "$RC" 0 "reject incompatible/invalid options: $args"
  assert_eq "$TRACE_TEXT" '' 'reject before executing suites/reset'
done
BIN=no-docker run --integration-only core
assert_ne "$RC" 0 'explicit shard cannot skip without Docker'
assert_eq "$TRACE_TEXT" '' 'missing Docker executes no tests'
BIN=no-docker run --integration
assert_eq "$RC" 0 'legacy missing-Docker skip preserved'
assert_eq "$TRACE_TEXT" unit
UNIT_RC=7 run
assert_ne "$RC" 0 'unit failure propagates'
INTEGRATION_RC=9 run --integration-only core
assert_ne "$RC" 0 'integration failure propagates'
assert_contains "$TRACE_TEXT" test_update_apply.sh 'failure does not suppress remaining suites'
printf ':\n' > "$T/tests/integration/test_new_unassigned.sh"
run --integration-only core
assert_ne "$RC" 0 'unassigned discovery fails closed'
assert_eq "$TRACE_TEXT" '' 'inventory rejected before selected suite runs'
rm "$T/tests/integration/test_new_unassigned.sh"
rm "$T/tests/integration/test_docker.sh"
run --integration-only discord
assert_ne "$RC" 0 'missing assigned suite fails closed'
run --live
assert_contains "$TRACE_TEXT" unit
assert_contains "$TRACE_TEXT" live
run --reset-world
assert_eq "$RC" 0
assert_eq "$TRACE_TEXT" $'guard\nreset' 'reset remains guarded and exclusive'
assert_report
