#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S1a: shared v2 wake-fence helpers in lib/palwarden_wake.py (spec 10.2,
# plan C1/S1.1). Pure schema/mint/validation contracts: canonical boot UUID,
# CLOCK_BOOTTIME freshness (suspend-inclusive, wall-rollback-proof), version
# exactly 2, bounded signed-64-bit times, positive interval <=15s, stable
# machine refusal codes, and injectable clock readers. No production wiring
# here — that is S1b.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="$DIR/../.."
LIB="$ROOT/lib"

WORK="$(mktemp -d)"
export WORK   # the python driver reads its fixture directory from here
trap 'rm -rf "$WORK"' EXIT

# Keep bytecode out of the repo tree.
py() { PYTHONPYCACHEPREFIX="$WORK/pycache" PYTHONPATH="$LIB" python3 -c "$1"; }

# --- fixture driver: prints "name=result" for every deterministic case ------
cat > "$WORK/driver.py" <<'PY'
import builtins
import os
import sys
import time
from contextlib import contextmanager

import palwarden_wake as w

_WORK = os.environ["WORK"]
BOOT = "deadbeef-2222-3333-4444-555555555555"
BOOT2 = "99999999-8888-7777-6666-555555555555"
GEN = "a" * 32
E0 = 1_700_000_000
BT0 = 500 * 10**9  # 500s into this boot
S = 10**9

def fence(**over):
    f = {
        "wake_fence_version": 2,
        "wake_generation": GEN,
        "wake_expires_at": E0 + 15,
        "wake_boot_id": BOOT,
        "wake_admitted_boottime_ns": BT0,
        "wake_expires_boottime_ns": BT0 + 15 * S,
    }
    f.update(over)
    return f

def env(**over):
    e = {
        "now_epoch": E0 + 1,
        "now_boottime_ns": BT0 + 1 * S,
        "current_boot_id": BOOT,
        "current_generation": GEN,
        "lifecycle_status": "idle",
    }
    e.update(over)
    return e

def res(fn):
    try:
        r = fn()
        return "none" if r is None else str(r)
    except w.WakeFenceError as exc:
        return "raise:" + exc.code
    except Exception as exc:  # noqa: BLE001 - contract says nothing else escapes
        return "other:" + type(exc).__name__

def mint(**over):
    kw = {
        "boot_id": BOOT,
        "boottime_ns": BT0,
        "epoch_seconds": E0,
    }
    kw.update(over)
    return w.mint_fence(GEN, **kw)

def _patched_readers(fn, *, boottime, epoch):
    """Run ``fn`` with the module's DEFAULT readers patched to hand
    mint_fence boundary values (fixture patch only; real readers untouched)."""
    saved = (w.read_boottime_ns, w.read_epoch_seconds, w.read_boot_id)
    w.read_boottime_ns = lambda: boottime
    w.read_epoch_seconds = lambda: epoch
    w.read_boot_id = lambda: BOOT
    try:
        return fn()
    finally:
        (w.read_boottime_ns, w.read_epoch_seconds, w.read_boot_id) = saved

# --- S1A-02 fixtures: patch the CLOCK SOURCES (not the module readers) so the
#     default reader/mint paths themselves must normalize failures. Every
#     patch is restored in finally; real host clocks are never mutated.
def _raiser(exc_type):
    def raise_exc(*args, **kwargs):
        raise exc_type("sentinel_unbounded_text")
    return raise_exc

@contextmanager
def _patched(obj, name, value):
    saved = getattr(obj, name)
    setattr(obj, name, value)
    try:
        yield
    finally:
        setattr(obj, name, saved)

@contextmanager
def _deleted(obj, name):
    saved = getattr(obj, name)
    delattr(obj, name)
    try:
        yield
    finally:
        setattr(obj, name, saved)

def _with(cm, fn):
    with cm:
        return fn()

def _propagates(fn, exc_type):
    """Test-fixture-only catch: control-flow exceptions must ESCAPE production
    code. Anything other than the injected control-flow type reaching here
    means production swallowed or translated it (a contract violation)."""
    try:
        fn()
    except exc_type:
        return "propagated"
    except BaseException as exc:  # noqa: BLE001 - fixture asserts non-swallowing
        return "swallowed:" + type(exc).__name__
    return "no_raise"

def _msg_is_code():
    """Safe-string contract: the raised error's message is exactly the code."""
    try:
        w.read_epoch_seconds()
    except w.WakeFenceError as exc:
        return "ok" if (str(exc) == exc.code
                        and exc.code == "fence_clock_unavailable") else "bad"
    except Exception as exc:  # noqa: BLE001 - raw leak is the S1A-02 defect
        return "other:" + type(exc).__name__
    return "no_raise"

def _rejects_msg(*args, **kwargs):
    """S1A-03: WakeFenceError accepts ONLY the validated code. Any extra
    message argument must be a TypeError; 'constructed' here means the
    unbounded-message hatch survived."""
    try:
        w.WakeFenceError(*args, **kwargs)
    except TypeError:
        return "typeerror"
    except Exception as exc:  # noqa: BLE001 - wrong translation is a defect too
        return "other:" + type(exc).__name__
    return "constructed"

def _msg_is_code_everywhere():
    """For every supported refusal code: str(error)==code and args==(code,)."""
    bad = [c for c in sorted(w.REFUSAL_CODES)
           if str(w.WakeFenceError(c)) != c
           or w.WakeFenceError(c).args != (c,)]
    return "ok" if not bad else "bad:" + ",".join(bad)

cases = [
    # -- valid fresh fence ----------------------------------------------------
    ("valid", lambda: w.validate_fence(fence(), **env())),
    # -- exact expiry boundary: now == expiry refuses (admission <= now < expiry)
    ("boundary_exact_expiry", lambda: w.validate_fence(
        fence(), **env(now_boottime_ns=BT0 + 15 * S))),
    # -- BOOTTIME advanced past 15s while the wall clock rolled BACKWARD:
    #    epoch alone looks fresh; elapsed must still refuse.
    ("boottime_past_epoch_rollback", lambda: w.validate_fence(
        fence(), **env(now_epoch=E0 - 3600, now_boottime_ns=BT0 + 16 * S))),
    # -- epoch expiry reached while boottime still inside the window
    ("epoch_forward_expiry", lambda: w.validate_fence(
        fence(), **env(now_epoch=E0 + 15))),
    # -- host rebooted: different boot id
    ("boot_changed", lambda: w.validate_fence(
        fence(), **env(current_boot_id=BOOT2))),
    # -- clock/boot identity unavailable at validation time
    ("clock_boottime_unavailable", lambda: w.validate_fence(
        fence(), **env(now_boottime_ns=None))),
    ("clock_bootid_unavailable", lambda: w.validate_fence(
        fence(), **env(current_boot_id=None))),
    ("clock_epoch_unavailable", lambda: w.validate_fence(
        fence(), **env(now_epoch=None))),
    # -- admission timestamp in the future (clock jump / forged tuple)
    ("admission_future", lambda: w.validate_fence(
        fence(), **env(now_boottime_ns=BT0 - 1 * S))),
    # -- lifecycle state: non-idle, unknown, unreadable, rotated generation
    ("state_active", lambda: w.validate_fence(
        fence(), **env(lifecycle_status="active"))),
    ("state_unsafe", lambda: w.validate_fence(
        fence(), **env(lifecycle_status="unsafe"))),
    ("state_unknown", lambda: w.validate_fence(
        fence(), **env(lifecycle_status="unknown"))),
    ("state_unreadable", lambda: w.validate_fence(
        fence(), **env(lifecycle_status=None))),
    ("generation_rotated", lambda: w.validate_fence(
        fence(), **env(current_generation="b" * 32))),
    ("generation_unknown", lambda: w.validate_fence(
        fence(), **env(current_generation=None))),
    # -- interval bound on the tuple itself (expiry - admission)
    ("tuple_interval_too_long", lambda: w.validate_fence(
        fence(wake_expires_boottime_ns=BT0 + 16 * S), **env())),
    ("tuple_interval_zero", lambda: w.validate_fence(
        fence(wake_expires_boottime_ns=BT0), **env())),
    ("tuple_interval_negative", lambda: w.validate_fence(
        fence(wake_expires_boottime_ns=BT0 - S), **env())),
    # -- version field: exactly int 2
    ("version_bool", lambda: w.validate_fence(
        fence(wake_fence_version=True), **env())),
    ("version_string", lambda: w.validate_fence(
        fence(wake_fence_version="2"), **env())),
    ("version_one", lambda: w.validate_fence(
        fence(wake_fence_version=1), **env())),
    ("version_three", lambda: w.validate_fence(
        fence(wake_fence_version=3), **env())),
    ("version_none", lambda: w.validate_fence(
        fence(wake_fence_version=None), **env())),
    # -- boottime fields: plain non-bool ints, 0 <= v <= INT64_MAX
    ("boottime_bool", lambda: w.validate_fence(
        fence(wake_admitted_boottime_ns=True), **env())),
    ("boottime_string", lambda: w.validate_fence(
        fence(wake_admitted_boottime_ns=str(BT0)), **env())),
    ("boottime_negative", lambda: w.validate_fence(
        fence(wake_admitted_boottime_ns=-1), **env())),
    ("boottime_overflow", lambda: w.validate_fence(
        fence(wake_expires_boottime_ns=2**63), **env())),
    ("boottime_float", lambda: w.validate_fence(
        fence(wake_expires_boottime_ns=BT0 + 15.5 * S), **env())),
    # -- epoch expiry keeps the existing v1 syntax contract
    ("epoch_bool", lambda: w.validate_fence(
        fence(wake_expires_at=True), **env())),
    ("epoch_negative", lambda: w.validate_fence(
        fence(wake_expires_at=-1), **env())),
    ("epoch_too_large", lambda: w.validate_fence(
        fence(wake_expires_at=4_294_967_296), **env())),
    # -- generation syntax (unchanged from v1: 32 lowercase hex)
    ("generation_upper", lambda: w.validate_fence(
        fence(wake_generation="A" * 32), **env())),
    ("generation_short", lambda: w.validate_fence(
        fence(wake_generation="a" * 31), **env())),
    ("generation_none", lambda: w.validate_fence(
        fence(wake_generation=None), **env())),
    # -- boot id: canonical lowercase UUID
    ("bootid_upper", lambda: w.validate_fence(
        fence(wake_boot_id=BOOT.upper()), **env())),
    ("bootid_not_uuid", lambda: w.validate_fence(
        fence(wake_boot_id="not-a-uuid"), **env())),
    ("bootid_wrong_version", lambda: w.validate_fence(
        fence(wake_boot_id="11111111-2222-3333-4444-55555555555g"), **env())),
    # -- missing / partial / legacy tuples: refuse, never upgrade
    ("legacy_v1_only", lambda: w.validate_fence(
        {"wake_generation": GEN, "wake_expires_at": E0 + 15}, **env())),
    ("partial_missing_boot_id", lambda: w.validate_fence(
        {k: v for k, v in fence().items() if k != "wake_boot_id"}, **env())),
    ("partial_missing_admitted", lambda: w.validate_fence(
        {k: v for k, v in fence().items() if k != "wake_admitted_boottime_ns"},
        **env())),
    ("empty_tuple", lambda: w.validate_fence({}, **env())),
    ("non_dict_tuple", lambda: w.validate_fence("fence", **env())),
    # -- minting: trusted generation + injected current clocks
    ("mint_valid", lambda: (lambda f: w.validate_fence(
        f, **env(now_epoch=E0, now_boottime_ns=BT0)))(mint())),
    ("mint_fields", lambda: (
        "ok" if mint() == fence(
            wake_expires_at=E0 + 15,
            wake_admitted_boottime_ns=BT0,
            wake_expires_boottime_ns=BT0 + 15 * S) else "mismatch")),
    ("mint_interval_5s", lambda: (
        "ok" if mint(interval_seconds=5)["wake_expires_boottime_ns"]
        == BT0 + 5 * S else "mismatch")),
    ("mint_interval_zero", lambda: mint(interval_seconds=0)),
    ("mint_interval_negative", lambda: mint(interval_seconds=-1)),
    ("mint_interval_too_long", lambda: mint(interval_seconds=16)),
    ("mint_interval_bool", lambda: mint(interval_seconds=True)),
    ("mint_interval_float", lambda: mint(interval_seconds=5.0)),
    ("mint_generation_invalid", lambda: w.mint_fence("XYZ", boot_id=BOOT,
        boottime_ns=BT0, epoch_seconds=E0)),
    ("mint_bootid_unavailable", lambda: mint(boot_id=None)),
    ("mint_bootid_malformed", lambda: mint(boot_id="garbage")),
    ("mint_boottime_unavailable", lambda: mint(boottime_ns=None)),
    ("mint_epoch_unavailable", lambda: mint(epoch_seconds=None)),
    # -- S1A-01: mint must never emit a tuple its own validator rejects.
    #    Exact maximum-safe admission values mint and validate; one beyond
    #    refuses DURING mint with the matching stable code.
    ("mint_boottime_max_safe", lambda: res(lambda: w.validate_fence(
        mint(boottime_ns=w._INT64_MAX - 15 * S),
        **env(now_epoch=E0, now_boottime_ns=w._INT64_MAX - 15 * S)))),
    ("mint_boottime_max_safe_fields", lambda: (
        "ok" if mint(boottime_ns=w._INT64_MAX - 15 * S)[
            "wake_expires_boottime_ns"] == w._INT64_MAX else "mismatch")),
    ("mint_boottime_beyond_max", lambda: mint(
        boottime_ns=w._INT64_MAX - 15 * S + 1)),
    ("mint_epoch_max_safe", lambda: res(lambda: w.validate_fence(
        mint(epoch_seconds=w._EPOCH_MAX - 15),
        **env(now_epoch=w._EPOCH_MAX - 15, now_boottime_ns=BT0)))),
    ("mint_epoch_max_safe_fields", lambda: (
        "ok" if mint(epoch_seconds=w._EPOCH_MAX - 15)[
            "wake_expires_at"] == w._EPOCH_MAX else "mismatch")),
    ("mint_epoch_beyond_max", lambda: mint(
        epoch_seconds=w._EPOCH_MAX - 15 + 1)),
    #    Shorter intervals shift the boundary by their own duration.
    ("mint_boottime_max_safe_5s", lambda: res(lambda: w.validate_fence(
        mint(boottime_ns=w._INT64_MAX - 5 * S, interval_seconds=5),
        **env(now_epoch=E0, now_boottime_ns=w._INT64_MAX - 5 * S)))),
    ("mint_boottime_beyond_max_5s", lambda: mint(
        boottime_ns=w._INT64_MAX - 5 * S + 1, interval_seconds=5)),
    ("mint_epoch_max_safe_5s", lambda: res(lambda: w.validate_fence(
        mint(epoch_seconds=w._EPOCH_MAX - 5, interval_seconds=5),
        **env(now_epoch=w._EPOCH_MAX - 5, now_boottime_ns=BT0)))),
    ("mint_epoch_beyond_max_5s", lambda: mint(
        epoch_seconds=w._EPOCH_MAX - 5 + 1, interval_seconds=5)),
    #    The same bound must hold for DEFAULT-READER results, not just
    #    injected values: patch the readers to hand mint boundary clocks.
    ("mint_reader_boottime_beyond_max", lambda: res(
        lambda: _patched_readers(lambda: w.mint_fence(GEN),
                                 boottime=w._INT64_MAX - 15 * S + 1,
                                 epoch=E0))),
    ("mint_reader_epoch_beyond_max", lambda: res(
        lambda: _patched_readers(lambda: w.mint_fence(GEN),
                                 boottime=BT0,
                                 epoch=w._EPOCH_MAX - 15 + 1))),
    ("mint_reader_boundaries_safe", lambda: res(
        lambda: _patched_readers(
            lambda: w.validate_fence(
                w.mint_fence(GEN),
                **env(now_epoch=w._EPOCH_MAX - 15,
                      now_boottime_ns=w._INT64_MAX - 15 * S)),
            boottime=w._INT64_MAX - 15 * S, epoch=w._EPOCH_MAX - 15))),
    # -- readers: narrow, injectable path; refuse when unavailable
    ("reader_boot_id_ok", lambda: (
        "ok" if w.read_boot_id(path=_WORK + "/boot_id") == BOOT else "mismatch")),
    ("reader_boot_id_missing", lambda: w.read_boot_id(path=_WORK + "/absent")),
    ("reader_boot_id_malformed", lambda: w.read_boot_id(path=_WORK + "/bad_id")),
    ("reader_boottime_type", lambda: (
        "ok" if isinstance(w.read_boottime_ns(), int)
        and not isinstance(w.read_boottime_ns(), bool) else "bad")),
    # -- refusal-code contract: bounded, stable, documented
    ("codes_subset", lambda: (
        "ok" if w.REFUSAL_CODES <= w.REFUSAL_CODES
        and all(isinstance(c, str) and c and " " not in c
                for c in w.REFUSAL_CODES) else "bad")),
    ("error_carries_code", lambda: (
        "ok" if isinstance(w.WakeFenceError("fence_expired"), ValueError)
        and w.WakeFenceError("fence_expired").code == "fence_expired"
        else "bad")),
    ("error_rejects_unknown_code", lambda: res(lambda: w.WakeFenceError("boom"))),
    # -- S1A-03: the constructor takes ONLY the validated code; an arbitrary
    #    message (positional or keyword) must be a TypeError, never ride into
    #    str(error). The all-codes case pins str(error)==code, args==(code,).
    ("error_rejects_positional_message", lambda: _rejects_msg(
        "fence_expired", "sentinel_unbounded_message")),
    ("error_rejects_keyword_message", lambda: _rejects_msg(
        "fence_expired", message="sentinel_unbounded_message")),
    ("error_message_is_code_all_codes", lambda: _msg_is_code_everywhere()),
    # -- S1A-02: reader exception leak. Ordinary clock-source failures must
    #    normalize to WakeFenceError("fence_clock_unavailable"), never escape
    #    raw. Patches hit the SOURCES (time.*, builtins.open), so the default
    #    reader and default-mint paths themselves are under test.
    ("reader_boottime_valueerror", lambda: _with(
        _patched(time, "clock_gettime_ns", _raiser(ValueError)),
        lambda: w.read_boottime_ns())),
    ("reader_boottime_runtimeerror", lambda: _with(
        _patched(time, "clock_gettime_ns", _raiser(RuntimeError)),
        lambda: w.read_boottime_ns())),
    ("reader_boottime_oserror", lambda: _with(
        _patched(time, "clock_gettime_ns", _raiser(OSError)),
        lambda: w.read_boottime_ns())),
    ("reader_boottime_no_clock_const", lambda: _with(
        _deleted(time, "CLOCK_BOOTTIME"),
        lambda: w.read_boottime_ns())),
    ("reader_epoch_oserror", lambda: _with(
        _patched(time, "time", _raiser(OSError)),
        lambda: w.read_epoch_seconds())),
    ("reader_epoch_valueerror", lambda: _with(
        _patched(time, "time", _raiser(ValueError)),
        lambda: w.read_epoch_seconds())),
    ("reader_epoch_runtimeerror", lambda: _with(
        _patched(time, "time", _raiser(RuntimeError)),
        lambda: w.read_epoch_seconds())),
    ("reader_epoch_conversion_failure", lambda: _with(
        _patched(time, "time", lambda: "not-a-number"),
        lambda: w.read_epoch_seconds())),
    ("reader_boot_id_valueerror", lambda: _with(
        _patched(builtins, "open", _raiser(ValueError)),
        lambda: w.read_boot_id())),
    ("reader_boot_id_typeerror", lambda: _with(
        _patched(builtins, "open", _raiser(TypeError)),
        lambda: w.read_boot_id())),
    ("mint_default_boottime_error", lambda: _with(
        _patched(time, "clock_gettime_ns", _raiser(RuntimeError)),
        lambda: w.mint_fence(GEN, boot_id=BOOT, epoch_seconds=E0))),
    ("mint_default_epoch_error", lambda: _with(
        _patched(time, "time", _raiser(OSError)),
        lambda: w.mint_fence(GEN, boot_id=BOOT, boottime_ns=BT0))),
    ("reader_error_message_is_code", lambda: _with(
        _patched(time, "time", _raiser(RuntimeError)),
        _msg_is_code)),
    # -- control flow is NOT an ordinary failure: KeyboardInterrupt/SystemExit
    #    must propagate through readers and default mint (fixture catches only).
    ("kb_boottime_reader_propagates", lambda: _with(
        _patched(time, "clock_gettime_ns", _raiser(KeyboardInterrupt)),
        lambda: _propagates(w.read_boottime_ns, KeyboardInterrupt))),
    ("se_epoch_reader_propagates", lambda: _with(
        _patched(time, "time", _raiser(SystemExit)),
        lambda: _propagates(w.read_epoch_seconds, SystemExit))),
    ("kb_mint_default_propagates", lambda: _with(
        _patched(time, "clock_gettime_ns", _raiser(KeyboardInterrupt)),
        lambda: _propagates(
            lambda: w.mint_fence(GEN, boot_id=BOOT, epoch_seconds=E0),
            KeyboardInterrupt))),
]

for name, fn in cases:
    print(f"{name}={res(fn)}")

# -- replay validation must not mutate the original fence ---------------------
orig = fence()
snapshot = dict(orig)
w.validate_fence(orig, **env())
print("no_mutation_valid=" + ("ok" if orig == snapshot else "mutated"))
stale = fence(wake_expires_at=E0 - 5)
stale_snapshot = dict(stale)
r = w.validate_fence(stale, **env(now_boottime_ns=BT0 + 20 * S,
                                  now_epoch=E0 - 5))
print("no_mutation_stale=" + ("ok" if stale == stale_snapshot else "mutated"))
print("stale_refused=" + str(r))
# A stale tuple never gains a new deadline: minting is a separate call that
# ignores any passed-in fence entirely.
fresh = mint()
print("stale_not_upgraded=" + str(fresh["wake_expires_boottime_ns"] == BT0 + 15 * S))

# -- module purity: no lifecycle/web/network imports as a side effect ---------
bad_mods = [m for m in ("palwarden_lifecycle", "palwarden_jobs", "palwarden_ops",
                        "http", "urllib", "socket", "socketserver", "discord")
            if m in sys.modules]
print("purity=" + ("ok" if not bad_mods else "imported:" + ",".join(bad_mods)))
src = open(w.__file__).read()
bad_src = [b for b in ("import palwarden_lifecycle", "import http",
                       "import socket", "import urllib", "import discord",
                       "import subprocess") if b in src]
print("purity_source=" + ("ok" if not bad_src else "found:" + ",".join(bad_src)))
PY

# Boot-id fixture files must exist before the driver runs (literals match
# the driver's BOOT/BAD constants).
printf 'deadbeef-2222-3333-4444-555555555555\n' > "$WORK/boot_id"
printf 'not a uuid\n' > "$WORK/bad_id"

out="$(PYTHONPYCACHEPREFIX="$WORK/pycache" PYTHONPATH="$LIB" python3 "$WORK/driver.py" 2>"$WORK/driver.err")"
rc=$?
assert_eq "$rc" 0 "driver ran cleanly (stderr: $(head -c 300 "$WORK/driver.err"))"

get() { printf '%s\n' "$out" | sed -n "s/^$1=//p" | head -n1; }

# --- expected outcomes --------------------------------------------------------
assert_eq "$(get valid)" "none" "valid fresh fence passes"
assert_eq "$(get boundary_exact_expiry)" "fence_expired" "now == boottime expiry refuses"
assert_eq "$(get boottime_past_epoch_rollback)" "fence_expired" "BOOTTIME past 15s refuses despite wall-clock rollback"
assert_eq "$(get epoch_forward_expiry)" "fence_epoch_expired" "epoch expiry reached refuses"
assert_eq "$(get boot_changed)" "fence_boot_mismatch" "different boot id refuses"
assert_eq "$(get clock_boottime_unavailable)" "fence_clock_unavailable" "missing boottime clock refuses"
assert_eq "$(get clock_bootid_unavailable)" "fence_clock_unavailable" "missing boot id refuses"
assert_eq "$(get clock_epoch_unavailable)" "fence_clock_unavailable" "missing epoch clock refuses"
assert_eq "$(get admission_future)" "fence_admission_future" "admission after now refuses"
assert_eq "$(get state_active)" "fence_not_idle" "active lifecycle refuses"
assert_eq "$(get state_unsafe)" "fence_not_idle" "unsafe lifecycle refuses"
assert_eq "$(get state_unknown)" "fence_not_idle" "unknown lifecycle status refuses"
assert_eq "$(get state_unreadable)" "fence_state_unavailable" "unreadable state refuses"
assert_eq "$(get generation_rotated)" "fence_generation_rotated" "rotated generation refuses"
assert_eq "$(get generation_unknown)" "fence_state_unavailable" "unknown generation refuses"
assert_eq "$(get tuple_interval_too_long)" "fence_interval_invalid" "tuple interval >15s refuses"
assert_eq "$(get tuple_interval_zero)" "fence_interval_invalid" "zero interval refuses"
assert_eq "$(get tuple_interval_negative)" "fence_interval_invalid" "negative interval refuses"

assert_eq "$(get version_bool)" "fence_version" "bool version refuses"
assert_eq "$(get version_string)" "fence_version" "string version refuses"
assert_eq "$(get version_one)" "fence_version" "version 1 refuses"
assert_eq "$(get version_three)" "fence_version" "version 3 refuses"
assert_eq "$(get version_none)" "fence_incomplete" "missing version with v2 fields is partial"

assert_eq "$(get boottime_bool)" "fence_time_invalid" "bool boottime refuses"
assert_eq "$(get boottime_string)" "fence_time_invalid" "string boottime refuses"
assert_eq "$(get boottime_negative)" "fence_time_invalid" "negative boottime refuses"
assert_eq "$(get boottime_overflow)" "fence_time_invalid" "boottime beyond signed 64-bit refuses"
assert_eq "$(get boottime_float)" "fence_time_invalid" "float boottime refuses"
assert_eq "$(get epoch_bool)" "fence_epoch_invalid" "bool epoch expiry refuses"
assert_eq "$(get epoch_negative)" "fence_epoch_invalid" "negative epoch expiry refuses"
assert_eq "$(get epoch_too_large)" "fence_epoch_invalid" "epoch expiry beyond u32 refuses"
assert_eq "$(get generation_upper)" "fence_generation_invalid" "uppercase generation refuses"
assert_eq "$(get generation_short)" "fence_generation_invalid" "short generation refuses"
assert_eq "$(get generation_none)" "fence_incomplete" "null generation is a partial tuple"
assert_eq "$(get bootid_upper)" "fence_boot_id_invalid" "uppercase boot UUID refuses"
assert_eq "$(get bootid_not_uuid)" "fence_boot_id_invalid" "non-UUID boot id refuses"
assert_eq "$(get bootid_wrong_version)" "fence_boot_id_invalid" "non-hex boot UUID refuses"

assert_eq "$(get legacy_v1_only)" "fence_legacy" "epoch-only v1 tuple refuses"
assert_eq "$(get partial_missing_boot_id)" "fence_incomplete" "missing boot id field refuses"
assert_eq "$(get partial_missing_admitted)" "fence_incomplete" "missing admission field refuses"
assert_eq "$(get empty_tuple)" "fence_incomplete" "empty tuple refuses"
assert_eq "$(get non_dict_tuple)" "fence_malformed" "non-dict tuple refuses"

assert_eq "$(get mint_valid)" "none" "minted fence validates against its own clocks"
assert_eq "$(get mint_fields)" "ok" "mint emits the full v2 tuple at the default 15s"
assert_eq "$(get mint_interval_5s)" "ok" "mint honors a shorter interval"
assert_eq "$(get mint_interval_zero)" "raise:fence_interval_invalid" "mint refuses zero interval"
assert_eq "$(get mint_interval_negative)" "raise:fence_interval_invalid" "mint refuses negative interval"
assert_eq "$(get mint_interval_too_long)" "raise:fence_interval_invalid" "mint refuses >15s interval"
assert_eq "$(get mint_interval_bool)" "raise:fence_interval_invalid" "mint refuses bool interval"
assert_eq "$(get mint_interval_float)" "raise:fence_interval_invalid" "mint refuses non-int interval"
assert_eq "$(get mint_generation_invalid)" "raise:fence_generation_invalid" "mint refuses invalid generation"
assert_eq "$(get mint_bootid_unavailable)" "raise:fence_clock_unavailable" "mint refuses unavailable boot id"
assert_eq "$(get mint_bootid_malformed)" "raise:fence_boot_id_invalid" "mint refuses malformed boot id"
assert_eq "$(get mint_boottime_unavailable)" "raise:fence_clock_unavailable" "mint refuses unavailable boottime"
assert_eq "$(get mint_epoch_unavailable)" "raise:fence_clock_unavailable" "mint refuses unavailable epoch"

# --- S1A-01: minted expiry sums stay inside the validator's ranges -----------
assert_eq "$(get mint_boottime_max_safe)" "none" "mint at INT64_MAX-15s validates"
assert_eq "$(get mint_boottime_max_safe_fields)" "ok" "max-safe mint puts expiry exactly at INT64_MAX"
assert_eq "$(get mint_boottime_beyond_max)" "raise:fence_time_invalid" "mint refuses boottime one ns past the safe max"
assert_eq "$(get mint_epoch_max_safe)" "none" "mint at U32_MAX-15s validates"
assert_eq "$(get mint_epoch_max_safe_fields)" "ok" "max-safe mint puts epoch expiry exactly at U32_MAX"
assert_eq "$(get mint_epoch_beyond_max)" "raise:fence_epoch_invalid" "mint refuses epoch one second past the safe max"
assert_eq "$(get mint_boottime_max_safe_5s)" "none" "5s-interval mint at its own boottime boundary validates"
assert_eq "$(get mint_boottime_beyond_max_5s)" "raise:fence_time_invalid" "5s-interval mint refuses one ns past its boundary"
assert_eq "$(get mint_epoch_max_safe_5s)" "none" "5s-interval mint at its own epoch boundary validates"
assert_eq "$(get mint_epoch_beyond_max_5s)" "raise:fence_epoch_invalid" "5s-interval mint refuses one second past its boundary"
assert_eq "$(get mint_reader_boottime_beyond_max)" "raise:fence_time_invalid" "default-reader boottime past safe max refuses at mint"
assert_eq "$(get mint_reader_epoch_beyond_max)" "raise:fence_epoch_invalid" "default-reader epoch past safe max refuses at mint"
assert_eq "$(get mint_reader_boundaries_safe)" "none" "default-reader exact boundaries mint a validating fence"

assert_eq "$(get reader_boot_id_ok)" "ok" "boot id reader reads fixture path"
assert_eq "$(get reader_boot_id_missing)" "raise:fence_clock_unavailable" "missing boot id file refuses"
assert_eq "$(get reader_boot_id_malformed)" "raise:fence_clock_unavailable" "malformed boot id file refuses"
assert_eq "$(get reader_boottime_type)" "ok" "boottime reader returns a plain int"

assert_eq "$(get codes_subset)" "ok" "refusal codes are bounded non-empty tokens"
assert_eq "$(get error_carries_code)" "ok" "WakeFenceError is a ValueError carrying .code"
assert_eq "$(get error_rejects_unknown_code)" "other:ValueError" "unknown refusal code is a programming error"

# --- S1A-03: constructor accepts only the validated code ----------------------
assert_eq "$(get error_rejects_positional_message)" "typeerror" "positional message argument rejected with TypeError"
assert_eq "$(get error_rejects_keyword_message)" "typeerror" "keyword message argument rejected with TypeError"
assert_eq "$(get error_message_is_code_all_codes)" "ok" "str(error)==code and args==(code,) for every refusal code"

# --- S1A-02: ordinary clock-source failures normalize to the bounded code ----
assert_eq "$(get reader_boottime_valueerror)" "raise:fence_clock_unavailable" "elapsed reader ValueError normalized"
assert_eq "$(get reader_boottime_runtimeerror)" "raise:fence_clock_unavailable" "elapsed reader RuntimeError normalized"
assert_eq "$(get reader_boottime_oserror)" "raise:fence_clock_unavailable" "elapsed reader OSError stays normalized"
assert_eq "$(get reader_boottime_no_clock_const)" "raise:fence_clock_unavailable" "missing CLOCK_BOOTTIME constant normalized"
assert_eq "$(get reader_epoch_oserror)" "raise:fence_clock_unavailable" "epoch reader OSError normalized"
assert_eq "$(get reader_epoch_valueerror)" "raise:fence_clock_unavailable" "epoch reader ValueError normalized"
assert_eq "$(get reader_epoch_runtimeerror)" "raise:fence_clock_unavailable" "epoch reader RuntimeError normalized"
assert_eq "$(get reader_epoch_conversion_failure)" "raise:fence_clock_unavailable" "epoch conversion failure normalized"
assert_eq "$(get reader_boot_id_valueerror)" "raise:fence_clock_unavailable" "boot reader ValueError normalized"
assert_eq "$(get reader_boot_id_typeerror)" "raise:fence_clock_unavailable" "boot reader TypeError normalized"
assert_eq "$(get mint_default_boottime_error)" "raise:fence_clock_unavailable" "default-mint boottime failure normalized"
assert_eq "$(get mint_default_epoch_error)" "raise:fence_clock_unavailable" "default-mint epoch failure normalized"
assert_eq "$(get reader_error_message_is_code)" "ok" "normalized reader error message is exactly the safe code"
assert_eq "$(get kb_boottime_reader_propagates)" "propagated" "KeyboardInterrupt propagates through elapsed reader"
assert_eq "$(get se_epoch_reader_propagates)" "propagated" "SystemExit propagates through epoch reader"
assert_eq "$(get kb_mint_default_propagates)" "propagated" "KeyboardInterrupt propagates through default mint"

assert_eq "$(get no_mutation_valid)" "ok" "validation does not mutate the fence"
assert_eq "$(get no_mutation_stale)" "ok" "refusal does not mutate the fence"
assert_eq "$(get stale_refused)" "fence_expired" "stale tuple stays refused"
assert_eq "$(get stale_not_upgraded)" "True" "stale deadline is never refreshed by minting"

assert_eq "$(get purity)" "ok" "module imports no lifecycle/network modules"
assert_eq "$(get purity_source)" "ok" "module source has no lifecycle/network/subprocess imports"

assert_report
