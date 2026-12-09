#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S1C2-02 regression: jobd's _parse_wake_result against the ACTUAL shared
# validator contract. wake.validate_result(obj) is pure: it returns None when
# obj is a valid version-1 result and one bounded RESULT_REFUSAL_CODES token
# when it is not — it never raises. The parser must honour that: valid bytes
# round-trip to the validated dict, every violation raises the fixed
# ValueError (never a refusal token, never None), and no raw object, token or
# body fragment escapes in the exception text.
#
# Pure calls only: the REAL jobd module is imported (SourceFileLoader, main
# guard keeps the daemon off) and _parse_wake_result is called directly. No
# child processes, no REST, no service. Fixture paths are exported BEFORE the
# import, and the imported wake module must be this checkout's lib (no
# installed-helper fallback).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
JOBD="$DIR/../../sbin/palwarden-jobd"
LIB="$DIR/../../lib"
ROOT="$DIR/../.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/jobs" "$WORK/bin"

# Everything jobd resolves at import time, pinned under $WORK (same shape as
# test_jobd.sh's inline imports). The parser is a real module load at import,
# so PALWARDEN_PARSER_BIN must point at the dev checkout.
export PALWARDEN_PARSER_BIN="$ROOT/bin/palworld-config-parser"
export PYTHONPATH="$LIB"
export PALWARDEN_JOBS_DIR="$WORK/jobs" PALWARDEN_SBIN_DIR="$WORK/bin"
export PALWORLD_ENGINE_ENV="$WORK/engine.env" PALWORLD_BACKUP_DIR="$WORK/backups"
export PALWARDEN_JOBD_LOCK="$WORK/jobd.lock" PALWARDEN_BACKUP_LOCK="$WORK/backup.lock"
export PALWARDEN_UPLOAD_DIR="$WORK/uploads" PALWARDEN_SAVE_BACKUP_DIR="$WORK/savebackups"
export PALWORLD_BACKUP_SCHEDULE="$WORK/backup.env"
export PALWORLD_SETTINGS_OVERRIDES="$WORK/settings-overrides.env"
export PALWORLD_CONFIG_FILE="$WORK/PalWorldSettings.ini"
export PALWARDEN_OPS_FILE="$WORK/ops.env"
export PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lifecycle-state"
export PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock"

out="$(python3 - "$JOBD" "$LIB" <<'PY'
import importlib.machinery, importlib.util, json, os, sys

jobd_path, lib_path = sys.argv[1], os.path.realpath(sys.argv[2])
loader = importlib.machinery.SourceFileLoader("jobd_wake_parser_probe", jobd_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
sys.modules[loader.name] = mod
loader.exec_module(mod)

wake = mod.wake
parse = mod._parse_wake_result

def ok(name):
    print(f"OK {name}")

def bad(name, detail):
    print(f"FAIL {name}: {detail}")

# --- environment integrity: real checkout module, real contract -------------
if str(wake.__file__).startswith(lib_path):
    ok("imports checkout lib/palwarden_wake (no installed-helper fallback)")
else:
    bad("imports checkout lib/palwarden_wake", f"loaded {wake.__file__}")

# The contract this whole file pins, stated directly against the helper:
# None when valid, bounded token when invalid; it never raises here.
good = wake.build_result("ready", "start_ready")
if wake.validate_result(dict(good)) is None:
    ok("validate_result: valid object -> None")
else:
    bad("validate_result: valid object -> None", "did not return None")
bad_obj = {"version": 1, "status": "ready", "code": "nope"}
if wake.validate_result(bad_obj) == "result_code_invalid":
    ok("validate_result: invalid code -> bounded token")
else:
    bad("validate_result: invalid code -> bounded token",
        f"got {wake.validate_result(bad_obj)!r}")

def expect_dict(name, status, code, retry=None):
    """Actual builder -> actual result_json bytes -> parser -> same dict."""
    built = wake.build_result(status, code, retry)
    payload = wake.result_json(built).encode("utf-8")
    try:
        got = parse(payload)
    except BaseException as exc:  # noqa: BLE001 - report, never mask
        bad(name, f"raised {type(exc).__name__}: {exc}")
        return
    if isinstance(got, dict) and got == built:
        ok(name)
    else:
        bad(name, f"returned {got!r}, expected the validated dict {built!r}")

def expect_raise(name, payload):
    """Payload must raise ValueError with the fixed message only."""
    try:
        got = parse(payload)
    except ValueError as exc:
        msg = str(exc)
        leaked = [t for t in sorted(wake.RESULT_REFUSAL_CODES) if t in msg]
        if leaked or '{"' in msg or "version" in msg:
            bad(name, f"ValueError leaked raw detail: {msg!r}")
        else:
            ok(name)
    except BaseException as exc:  # noqa: BLE001 - wrong exception type is a fail
        bad(name, f"raised {type(exc).__name__}: {exc}, expected ValueError")
        return
    else:
        bad(name, f"returned {got!r}, expected ValueError")

# --- valid outcome families round-trip through the real parser -------------
expect_dict("valid ready/start_ready round-trip", "ready", "start_ready")
expect_dict("valid started_unverified round-trip", "started_unverified",
            "start_readiness_unverified")
expect_dict("valid starting round-trip", "starting", "starting")
expect_dict("valid already_running round-trip", "already_running",
            "already_running")
expect_dict("valid cooldown retry 0 round-trip", "cooldown", "cooldown", 0)
expect_dict("valid cooldown retry max round-trip", "cooldown", "cooldown",
            wake.RETRY_MAX_SECONDS)
expect_dict("valid refused_busy round-trip", "refused", "refused_busy")
expect_dict("valid refused_fence round-trip", "refused", "refused_fence")
expect_dict("valid failed_start round-trip", "failed", "failed_start")
expect_dict("valid failed_usage round-trip", "failed", "failed_usage")
expect_dict("valid unknown_outcome round-trip", "unknown", "unknown_outcome")
expect_dict("valid unknown_start_outcome round-trip", "unknown",
            "unknown_start_outcome")

# --- receipt states are queue protocol, never CLI outcomes ------------------
expect_raise("accepted receipt state rejected",
             wake.result_json({"version": 1, "status": "accepted",
                               "code": "receipt_accepted"}).encode())
expect_raise("processing receipt state rejected",
             wake.result_json({"version": 1, "status": "processing",
                               "code": "receipt_processing"}).encode())

# --- schema violations raise the fixed ValueError (never token/None) --------
def payload(**over):
    obj = {"version": 1, "status": "ready", "code": "start_ready"}
    obj.update(over)
    return json.dumps(obj).encode()

expect_raise("unknown status raises", payload(status="banana"))
expect_raise("code outside allowlist raises", payload(code="nope"))
expect_raise("wrong-status combo raises", payload(code="cooldown",
                                                  retry_after_seconds=0))
expect_raise("extra field raises", payload(extra=1))
expect_raise("missing code raises",
             json.dumps({"version": 1, "status": "ready"}).encode())
expect_raise("missing version raises",
             json.dumps({"status": "ready", "code": "start_ready"}).encode())
expect_raise("bool version raises", payload(version=True))
expect_raise("version 2 raises", payload(version=2))
expect_raise("string version raises", payload(version="1"))
expect_raise("retry on non-cooldown raises", payload(retry_after_seconds=5))
expect_raise("cooldown missing retry raises",
             json.dumps({"version": 1, "status": "cooldown",
                         "code": "cooldown"}).encode())
expect_raise("cooldown bool retry raises",
             json.dumps({"version": 1, "status": "cooldown", "code": "cooldown",
                         "retry_after_seconds": True}).encode())
expect_raise("cooldown retry above max raises",
             json.dumps({"version": 1, "status": "cooldown", "code": "cooldown",
                         "retry_after_seconds": wake.RETRY_MAX_SECONDS + 1}).encode())
expect_raise("cooldown negative retry raises",
             json.dumps({"version": 1, "status": "cooldown", "code": "cooldown",
                         "retry_after_seconds": -1}).encode())
expect_raise("JSON array rejected", b'[{"version": 1}]')
expect_raise("JSON scalar rejected", b"42")
expect_raise("JSON string rejected", b'"ready"')
expect_raise("JSON null rejected", b"null")

# --- strict transport rejections preserved ---------------------------------
expect_raise("empty buffer rejected", b"")
expect_raise("whitespace-only buffer rejected", b"   \n ")
expect_raise("truncated JSON rejected",
             wake.result_json(good)[:-3].encode())
expect_raise("concatenated objects rejected",
             (wake.result_json(good) + wake.result_json(good)).encode())
expect_raise("invalid UTF-8 rejected", b'{"status": "\xff\xfe"}')
expect_raise("duplicate keys rejected",
             b'{"version": 1, "version": 1, "status": "ready",'
             b' "code": "start_ready"}')
expect_raise("NaN constant rejected",
             b'{"version": 1, "status": "ready", "code": "start_ready",'
             b' "x": NaN}')
expect_raise("Infinity constant rejected",
             b'{"version": 1, "status": "ready", "code": "start_ready",'
             b' "x": Infinity}')

# Deep nesting that stays WITHIN the collector's retention bound
# (wake.RESULT_MAX_BYTES + 64): the ordinary decoder handles it, and the
# parser must reject it as a plain ValueError, not let any other exception
# class escape. (Measured: RecursionError only escapes far past the bound,
# which the collector never forwards; no normalization is claimed here.)
deep = ("[" * 2079 + "]" * 2079).encode()
assert len(deep) <= wake.RESULT_MAX_BYTES + 64
expect_raise("in-bound deep nesting rejected", deep)
PY
)"

# Each case prints one line; feed them through the shared assert counters so
# the canonical assert_report totals reflect the real parser behavior.
cases=0
while IFS= read -r line; do
  case "$line" in
    OK\ *) pass ;;
    FAIL\ *) fail "${line#FAIL }" ;;
    *) [ -z "$line" ] || fail "unexpected probe output: $line" ;;
  esac
  cases=$((cases + 1))
done <<< "$out"
assert_ne "$cases" "0" "the probe produced case lines"

assert_report
