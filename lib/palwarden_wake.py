# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Shared v2 wake-fence helpers (spec 10.2, plan C1/S1.1).

A wake fence binds a queued ``server_wake`` job to one moment in the
lifecycle's timeline. Version 2 adds host-boot and elapsed-clock identity to
the existing generation + epoch-expiry pair so a stale wake cannot execute
after a host reboot, a wall-clock rollback, or a suspend long enough to
outlast the freshness window.

The full v2 tuple (job params, server-minted only — never caller-supplied):

- ``wake_fence_version``          exactly the int 2
- ``wake_generation``             32 lowercase hex (unchanged from v1)
- ``wake_expires_at``             epoch-seconds deadline (unchanged from v1)
- ``wake_boot_id``                canonical lowercase boot UUID
- ``wake_admitted_boottime_ns``   CLOCK_BOOTTIME at admission
- ``wake_expires_boottime_ns``    admission + interval, interval <= 15s

Elapsed freshness uses ``CLOCK_BOOTTIME`` (includes suspend, immune to
wall-clock adjustment) and host identity uses
``/proc/sys/kernel/random/boot_id``. A clock jump forward may refuse early;
a rollback can never extend elapsed validity. A stale tuple is refused,
never re-deadlined: minting is a separate call that ignores any existing
fence entirely.

Contract for callers (panel admission, jobd worker, locked CLI, lifecycle
final check — wired in S1b):

- ``mint_fence(generation, ...)`` raises ``WakeFenceError`` (a ``ValueError``
  subclass) on any invalid generation, interval, clock or boot identity.
- ``validate_fence(fence, *, now_epoch, now_boottime_ns, current_boot_id,
  current_generation, lifecycle_status)`` is PURE: it takes no locks, reads
  no files or clocks, spawns nothing and performs no network or lifecycle
  access. It returns ``None`` when the fence is valid or a stable machine
  refusal code (a member of ``REFUSAL_CODES``) otherwise. It never mutates
  the fence it validates. Callers map codes to operator text; raw exception
  text must not leak into jobs, logs or receipts.
- Clock/boot readers (``read_boot_id``, ``read_boottime_ns``,
  ``read_epoch_seconds``) are the only I/O in this module; tests inject
  deterministic values instead (``None`` means "unavailable" to
  ``mint_fence``; omit the argument to read the live clock). Readers
  normalize any ordinary acquisition/conversion failure into
  ``WakeFenceError('fence_clock_unavailable')`` — no raw exception escapes
  the default reader/mint paths; ``KeyboardInterrupt``/``SystemExit`` stay
  control flow and propagate.

Legacy epoch-only (v1) and partial tuples are refused, never upgraded.
Unfenced operator CLI/UDP wakes are unaffected: they carry no tuple at all.
"""

import json
import re
import time

__all__ = [
    "WAKE_FENCE_VERSION",
    "WAKE_INTERNAL_KEYS",
    "WAKE_MAX_INTERVAL_SECONDS",
    "WAKE_MAX_INTERVAL_NS",
    "BOOT_ID_PATH",
    "BOOT_ID_RE",
    "INT64_MAX",
    "REFUSAL_CODES",
    "WakeFenceError",
    "read_boot_id",
    "read_boottime_ns",
    "read_epoch_seconds",
    "mint_fence",
    "validate_fence",
    "refusal_text",
    "RESULT_VERSION",
    "RESULT_MAX_BYTES",
    "RETRY_MAX_SECONDS",
    "RESULT_STATUSES",
    "RESULT_CODES",
    "WAKE_RESULT_STATUS_CODES",
    "RESULT_REFUSAL_CODES",
    "WakeResultError",
    "build_result",
    "validate_result",
    "result_json",
]

WAKE_FENCE_VERSION = 2
# Freshness window, not a queue allowance (same bound as the v1 epoch fence).
WAKE_MAX_INTERVAL_SECONDS = 15

_NS_PER_SECOND = 1_000_000_000
WAKE_MAX_INTERVAL_NS = WAKE_MAX_INTERVAL_SECONDS * _NS_PER_SECOND
_INT64_MAX = 2**63 - 1
INT64_MAX = _INT64_MAX  # public: jobd's structural validators share this bound
# Existing wake_expires_at syntax: plain epoch seconds in the u32 range.
_EPOCH_MAX = 4_294_967_295

BOOT_ID_PATH = "/proc/sys/kernel/random/boot_id"

_GENERATION_RE = re.compile(r"[0-9a-f]{32}")
# Canonical lowercase 8-4-4-4-12 UUID, as the kernel writes boot_id.
_BOOT_ID_RE = re.compile(
    r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
BOOT_ID_RE = _BOOT_ID_RE  # public: admission-time validators reuse this shape

_FENCE_KEYS = (
    "wake_fence_version",
    "wake_generation",
    "wake_expires_at",
    "wake_boot_id",
    "wake_admitted_boottime_ns",
    "wake_expires_boottime_ns",
)
_V2_ONLY_KEYS = ("wake_boot_id", "wake_admitted_boottime_ns",
                 "wake_expires_boottime_ns")
# Public: the six server-minted job-param names. Admission surfaces (panel,
# later the socket daemon) refuse a caller that supplies ANY of them, even
# null; execution surfaces (jobd) re-validate the full tuple under these keys.
WAKE_INTERNAL_KEYS = frozenset(_FENCE_KEYS)

# Stable, bounded machine refusal codes. Every refusal path yields exactly
# one of these tokens (never free-form text), so callers can preserve
# operator diagnostics without leaking raw exception messages.
REFUSAL_CODES = frozenset({
    "fence_malformed",           # not a dict at all
    "fence_incomplete",          # v2 claimed but a field is missing/null
    "fence_legacy",              # epoch-only v1 tuple: refuse, never upgrade
    "fence_version",             # version present but not exactly int 2
    "fence_generation_invalid",  # not 32 lowercase hex
    "fence_boot_id_invalid",     # not a canonical lowercase boot UUID
    "fence_epoch_invalid",       # bad wake_expires_at syntax
    "fence_time_invalid",        # bad boottime field syntax
    "fence_interval_invalid",    # interval not in (0, 15] seconds
    "fence_clock_unavailable",   # a required clock/boot identity is unknown
    "fence_boot_mismatch",       # fence belongs to a previous host boot
    "fence_admission_future",    # admitted after "now" (jump/forgery)
    "fence_expired",             # elapsed deadline reached (admission<=now<expiry)
    "fence_epoch_expired",       # epoch deadline reached
    "fence_state_unavailable",   # lifecycle status/generation unknown
    "fence_not_idle",            # lifecycle status is not idle
    "fence_generation_rotated",  # maintenance/runtime rotated the generation
})


class WakeFenceError(ValueError):
    """Refusal carrying one stable code from ``REFUSAL_CODES``.

    The code is the contract; the message is exactly the code so nothing
    unbounded (paths, raw values, exception text) can ride along into job
    output. An unknown code is a programming error and raises plain
    ``ValueError``.
    """

    def __init__(self, code):
        if code not in REFUSAL_CODES:
            raise ValueError(f"unknown wake-fence refusal code: {code!r}")
        self.code = code
        super().__init__(code)


def _plain_int(value, low, high):
    """True for a non-bool int within [low, high] — the shared syntax rule."""
    return (isinstance(value, int) and not isinstance(value, bool)
            and low <= value <= high)


# --- narrow, injectable I/O readers (the only I/O in this module) -----------

def read_boot_id(path=BOOT_ID_PATH):
    """Canonical boot id from ``path``; refuses when unavailable/malformed.

    Any ordinary acquisition failure — I/O error, bad path type, a source
    raising a non-OSError — becomes ``fence_clock_unavailable``; control-flow
    exceptions (``KeyboardInterrupt``/``SystemExit``) are never caught.
    """
    try:
        with open(path, "r", encoding="ascii") as fh:
            value = fh.read().strip()
    except WakeFenceError:
        raise
    except Exception as exc:  # bounded contract: no raw exception escapes
        raise WakeFenceError("fence_clock_unavailable") from exc
    if not _BOOT_ID_RE.fullmatch(value):
        raise WakeFenceError("fence_clock_unavailable")
    return value


def read_boottime_ns():
    """Elapsed nanoseconds since boot, suspend-inclusive (CLOCK_BOOTTIME).

    Any ordinary acquisition failure — OSError, a missing ``CLOCK_BOOTTIME``
    constant, or a clock source raising anything else — becomes
    ``fence_clock_unavailable``; control-flow exceptions are never caught.
    """
    try:
        return time.clock_gettime_ns(time.CLOCK_BOOTTIME)
    except Exception as exc:  # bounded contract: no raw exception escapes
        raise WakeFenceError("fence_clock_unavailable") from exc


def read_epoch_seconds():
    """Wall-clock epoch seconds for the existing expiry field only.

    Never used for elapsed freshness: wall time may be stepped or rolled
    back; BOOTTIME is the authority for that. Any ordinary acquisition or
    conversion failure becomes ``fence_clock_unavailable``; control-flow
    exceptions are never caught.
    """
    try:
        return int(time.time())
    except Exception as exc:  # bounded contract: no raw exception escapes
        raise WakeFenceError("fence_clock_unavailable") from exc


# --- pure field validation ----------------------------------------------------

def _validate_fields(fence):
    """Syntax-check the full v2 tuple; return parsed values or raise.

    Raises ``WakeFenceError`` with a code from ``REFUSAL_CODES``. Never
    mutates ``fence``.
    """
    if not isinstance(fence, dict):
        raise WakeFenceError("fence_malformed")

    version = fence.get("wake_fence_version")
    if version is None:
        # No version claimed. A complete epoch-only v1 pair is a LEGACY
        # tuple (refuse, never upgrade with a fresh deadline); anything
        # else is simply partial.
        if (fence.get("wake_generation") is not None
                and fence.get("wake_expires_at") is not None
                and not any(k in fence for k in _V2_ONLY_KEYS)):
            raise WakeFenceError("fence_legacy")
        raise WakeFenceError("fence_incomplete")
    if version != WAKE_FENCE_VERSION or not _plain_int(version,
                                                       WAKE_FENCE_VERSION,
                                                       WAKE_FENCE_VERSION):
        raise WakeFenceError("fence_version")

    values = {}
    for key in _FENCE_KEYS:
        value = fence.get(key)
        if value is None:
            raise WakeFenceError("fence_incomplete")
        values[key] = value

    if (not isinstance(values["wake_generation"], str)
            or not _GENERATION_RE.fullmatch(values["wake_generation"])):
        raise WakeFenceError("fence_generation_invalid")
    if (not isinstance(values["wake_boot_id"], str)
            or not _BOOT_ID_RE.fullmatch(values["wake_boot_id"])):
        raise WakeFenceError("fence_boot_id_invalid")
    if not _plain_int(values["wake_expires_at"], 0, _EPOCH_MAX):
        raise WakeFenceError("fence_epoch_invalid")
    for key in ("wake_admitted_boottime_ns", "wake_expires_boottime_ns"):
        if not _plain_int(values[key], 0, _INT64_MAX):
            raise WakeFenceError("fence_time_invalid")

    interval = (values["wake_expires_boottime_ns"]
                - values["wake_admitted_boottime_ns"])
    if not 0 < interval <= WAKE_MAX_INTERVAL_NS:
        raise WakeFenceError("fence_interval_invalid")
    return values


# --- minting (server-side only; clocks injectable for tests) ------------------

_UNSET = object()


def mint_fence(generation, *, interval_seconds=WAKE_MAX_INTERVAL_SECONDS,
               boot_id=_UNSET, boottime_ns=_UNSET, epoch_seconds=_UNSET):
    """Mint a complete v2 fence from the trusted generation + current clocks.

    ``generation`` must be the lifecycle's current 32-hex generation.
    ``interval_seconds`` must be a plain int in (0, 15]. The clock/boot
    arguments are test seams: omit them to read the live clocks; pass
    ``None`` to signal an unavailable source (refused). Fence fields are
    never supplied by Discord, job callers or players. Mint refuses
    (``fence_time_invalid`` / ``fence_epoch_invalid``) when an admission
    clock is too close to its range maximum for ``admitted + interval`` to
    fit: the returned tuple always passes ``_validate_fields``' range and
    interval checks.
    """
    if (not isinstance(generation, str)
            or not _GENERATION_RE.fullmatch(generation)):
        raise WakeFenceError("fence_generation_invalid")
    if not _plain_int(interval_seconds, 1, WAKE_MAX_INTERVAL_SECONDS):
        raise WakeFenceError("fence_interval_invalid")

    resolved_boot_id: str
    if boot_id is _UNSET:
        resolved_boot_id = read_boot_id()
    elif boot_id is None:
        raise WakeFenceError("fence_clock_unavailable")
    elif (not isinstance(boot_id, str)
          or not _BOOT_ID_RE.fullmatch(boot_id)):
        raise WakeFenceError("fence_boot_id_invalid")
    else:
        resolved_boot_id = boot_id

    resolved_boottime: int
    if boottime_ns is _UNSET:
        resolved_boottime = read_boottime_ns()
    elif boottime_ns is None:
        raise WakeFenceError("fence_clock_unavailable")
    elif not _plain_int(boottime_ns, 0, _INT64_MAX):
        raise WakeFenceError("fence_time_invalid")
    else:
        resolved_boottime = boottime_ns

    resolved_epoch: int
    if epoch_seconds is _UNSET:
        resolved_epoch = read_epoch_seconds()
    elif epoch_seconds is None:
        raise WakeFenceError("fence_clock_unavailable")
    elif not _plain_int(epoch_seconds, 0, _EPOCH_MAX):
        raise WakeFenceError("fence_epoch_invalid")
    else:
        resolved_epoch = epoch_seconds

    # The minted expiry sums must stay inside the ranges _validate_fields
    # accepts, so mint never emits a tuple its own validator rejects: refuse
    # here (same stable codes) instead of clamping or re-deadlining.
    if resolved_boottime > _INT64_MAX - interval_seconds * _NS_PER_SECOND:
        raise WakeFenceError("fence_time_invalid")
    if resolved_epoch > _EPOCH_MAX - interval_seconds:
        raise WakeFenceError("fence_epoch_invalid")

    return {
        "wake_fence_version": WAKE_FENCE_VERSION,
        "wake_generation": generation,
        "wake_expires_at": resolved_epoch + interval_seconds,
        "wake_boot_id": resolved_boot_id,
        "wake_admitted_boottime_ns": resolved_boottime,
        "wake_expires_boottime_ns": resolved_boottime
        + interval_seconds * _NS_PER_SECOND,
    }


# --- centralized pure validator -----------------------------------------------

def validate_fence(fence, *, now_epoch, now_boottime_ns, current_boot_id,
                   current_generation, lifecycle_status):
    """Validate a full v2 fence against the current environment.

    PURE by contract: no locks, no file/clock reads, no children, no
    network, no lifecycle access. The caller supplies the environment it
    read under its own authority:

    - ``now_epoch`` / ``now_boottime_ns``: current clocks (``None`` =
      unavailable -> refusal, never a fallback),
    - ``current_boot_id``: the host's boot id (``None`` = unavailable),
    - ``current_generation`` / ``lifecycle_status``: the lifecycle state
      the caller read (``None`` = unreadable).

    Returns ``None`` when valid, else one ``REFUSAL_CODES`` token (it
    returns refusals; only ``mint_fence`` and the readers raise). A clock
    jump forward may refuse early; a rollback cannot extend validity (the
    BOOTTIME check is unconditional). The fence dict is never mutated and
    never re-deadlined.
    """
    try:
        values = _validate_fields(fence)
    except WakeFenceError as exc:
        return exc.code

    if (not _plain_int(now_epoch, 0, _EPOCH_MAX)
            or not _plain_int(now_boottime_ns, 0, _INT64_MAX)
            or not isinstance(current_boot_id, str)):
        return "fence_clock_unavailable"

    if values["wake_boot_id"] != current_boot_id:
        return "fence_boot_mismatch"
    if now_boottime_ns < values["wake_admitted_boottime_ns"]:
        return "fence_admission_future"
    if now_boottime_ns >= values["wake_expires_boottime_ns"]:
        return "fence_expired"
    if now_epoch >= values["wake_expires_at"]:
        return "fence_epoch_expired"

    if lifecycle_status is None:
        return "fence_state_unavailable"
    if lifecycle_status != "idle":
        return "fence_not_idle"
    if current_generation is None:
        return "fence_state_unavailable"
    if values["wake_generation"] != current_generation:
        return "fence_generation_rotated"
    return None


# --- bounded operator text (shared by every execution boundary) ---------------

# One short sentence per stable code. Callers log/queue THIS text, never the
# raw code's context: no values, paths, argv or exception messages can ride
# along, because none are interpolated here. Unknown codes get a fixed line.
_REFUSAL_TEXT = {
    "fence_malformed": "wake request carries a malformed fence",
    "fence_incomplete": "wake request carries an incomplete v2 fence",
    "fence_legacy": "wake request carries a legacy (pre-v2) fence; "
                    "resubmit deliberately",
    "fence_version": "wake request claims an unsupported fence version",
    "fence_generation_invalid": "wake request carries an invalid fence "
                                "generation",
    "fence_boot_id_invalid": "wake request carries an invalid fence boot id",
    "fence_epoch_invalid": "wake request carries an invalid epoch expiry",
    "fence_time_invalid": "wake request carries an invalid boottime field",
    "fence_interval_invalid": "wake request carries an out-of-bounds fence "
                              "interval",
    "fence_clock_unavailable": "wake freshness clocks are unavailable; "
                               "refusing to wake blind",
    "fence_boot_mismatch": "wake request belongs to a previous host boot",
    "fence_admission_future": "wake request claims an admission time in the "
                              "future",
    "fence_expired": "wake request expired: its elapsed window passed while "
                     "it waited",
    "fence_epoch_expired": "wake request expired: its epoch deadline passed "
                           "while it waited",
    "fence_state_unavailable": "lifecycle state is unreadable, refusing to "
                               "wake blind",
    "fence_not_idle": "lifecycle is not idle; wake refused",
    "fence_generation_rotated": "lifecycle generation changed since this "
                                "wake was admitted (maintenance ran, or the "
                                "runtime restarted); wake refused",
}


def refusal_text(code):
    """Bounded operator sentence for one ``REFUSAL_CODES`` token."""
    return _REFUSAL_TEXT.get(code, "wake request carries an invalid fence")


# --- version-1 machine result schema (spec §5, plan C1/S1.4) -------------------
#
# One bounded machine result object: exactly ``version``, an allowlisted
# ``status`` and an allowlisted ``code``, plus ``retry_after_seconds`` ONLY
# for ``cooldown``. There is no message, output, path, argv, exception or
# traceback text, reason, player identifier or credential anywhere in this
# shape — none is interpolated, so none can ride along. The locked CLI
# (``palworld-knock wake --json``) emits exactly one such object; the S1c2
# jobd collector re-validates the parsed bytes with ``validate_result``
# before persisting anything.
#
# Signatures reusable by S1c2/S3:
#   build_result(status, code, retry_after_seconds=None) -> dict
#       raises WakeResultError(.code in RESULT_REFUSAL_CODES) on any
#       inconsistent or unbounded input;
#   validate_result(obj) -> None | RESULT_REFUSAL_CODES token   (pure);
#   result_json(result) -> single-line JSON str (<= RESULT_MAX_BYTES),
#       raising WakeResultError when ``result`` fails validation.

RESULT_VERSION = 1
# CLI-side bound for one result object; the collector enforces bytes itself.
RESULT_MAX_BYTES = 4096
# retry-after shares the ops KNOCK_COOLDOWN bound (ops.py: 1..86400 seconds).
RETRY_MAX_SECONDS = 86_400

# Spec §5 status vocabulary. ``accepted``/``processing`` are future receipt
# states (S3 admission): valid in the schema, never produced by this CLI.
RESULT_STATUSES = frozenset({
    "accepted", "processing", "starting", "already_running", "ready",
    "started_unverified", "cooldown", "refused", "failed", "unknown",
})

# Finite status -> code allowlist. Every machine outcome is one pair here;
# anything else (including a truthful pair from the wrong status) is
# rejected. Codes are stable tokens, never derived from human text.
WAKE_RESULT_STATUS_CODES = {
    "accepted": frozenset({"receipt_accepted"}),
    "processing": frozenset({"receipt_processing"}),
    "starting": frozenset({"starting"}),
    "already_running": frozenset({"already_running"}),
    "ready": frozenset({"start_ready"}),
    "started_unverified": frozenset({"start_readiness_unverified"}),
    "cooldown": frozenset({"cooldown"}),
    "refused": frozenset({
        "refused_busy",                   # lifecycle lock held; retry later
        "refused_maintenance",            # active/unsafe marker, not idle
        "refused_fence",                  # stale/partial/legacy/invalid fence
        "refused_crash_backoff",          # supervisor still trying
        "refused_stopping",               # stop in progress
        "refused_no_supervisor",          # nothing to start into
        "refused_service_state_unknown",  # state unresolvable: never blind
    }),
    "failed": frozenset({
        "failed_usage",                   # malformed invocation
        "failed_config",                  # ops config unreadable
        "failed_state_unreadable",        # lifecycle state unreadable
        "failed_cooldown_corrupt",        # cooldown marker fails closed
        "failed_start",                   # start attempt definitively failed
        "failed_readiness",               # started, readiness definitively failed
        "failed_internal",                # pre-transaction CLI fault
    }),
    "unknown": frozenset({
        "unknown_start_outcome",  # start may have occurred; never re-start
        "unknown_outcome",        # uncertain exception mid-transaction
        # canonical offline operator recovery (S2-07/S3): the outcome stays
        # unknown; an operator guarded-retired the outstanding slot
        "operator_reconciled",
    }),
}
RESULT_CODES = frozenset().union(*WAKE_RESULT_STATUS_CODES.values())

# Stable refusal tokens for schema violations (what the COLLECTOR reports
# when a child's stdout is not a valid result).
RESULT_REFUSAL_CODES = frozenset({
    "result_malformed",        # not a dict / not serializable
    "result_version_invalid",  # version not exactly the int 1
    "result_missing_field",    # a required field is absent
    "result_unknown_field",    # any field outside the exact schema
    "result_status_invalid",   # status outside the vocabulary
    "result_code_invalid",     # code outside the global allowlist
    "result_combo_invalid",    # code not allowed for that status
    "result_retry_invalid",    # retry missing/present/typed out of rule
    "result_too_large",        # serialized beyond RESULT_MAX_BYTES
})


class WakeResultError(ValueError):
    """Schema refusal carrying one stable ``RESULT_REFUSAL_CODES`` token.

    The message is exactly the code, so no unbounded context can escape
    through exception text (same discipline as ``WakeFenceError``).
    """

    def __init__(self, code):
        if code not in RESULT_REFUSAL_CODES:
            raise ValueError(f"unknown wake-result refusal code: {code!r}")
        self.code = code
        super().__init__(code)


def _dump_result(obj):
    """Canonical single-line serialization, or None if not serializable."""
    try:
        return json.dumps(obj, sort_keys=True, separators=(",", ":"),
                          ensure_ascii=True, allow_nan=False)
    except (TypeError, ValueError):
        return None


def build_result(status, code, retry_after_seconds=None):
    """Build one validated version-1 result dict.

    ``retry_after_seconds`` is REQUIRED (plain int 0..86400) exactly when
    ``status == 'cooldown'`` and forbidden otherwise; bool-as-int is
    rejected. Raises ``WakeResultError`` on any inconsistency.
    """
    if not isinstance(status, str) or status not in RESULT_STATUSES:
        raise WakeResultError("result_status_invalid")
    if not isinstance(code, str) or code not in WAKE_RESULT_STATUS_CODES[status]:
        raise WakeResultError("result_code_invalid")
    result = {"version": RESULT_VERSION, "status": status, "code": code}
    if status == "cooldown":
        if not _plain_int(retry_after_seconds, 0, RETRY_MAX_SECONDS):
            raise WakeResultError("result_retry_invalid")
        result["retry_after_seconds"] = retry_after_seconds
    elif retry_after_seconds is not None:
        raise WakeResultError("result_retry_invalid")
    dumped = _dump_result(result)
    if dumped is None or len(dumped.encode("utf-8")) > RESULT_MAX_BYTES:
        raise WakeResultError("result_too_large")
    return result


def validate_result(obj):
    """Strict pure validation of a parsed result object.

    Returns ``None`` when ``obj`` is exactly a valid version-1 result, else
    one ``RESULT_REFUSAL_CODES`` token. Rejects unknown/missing fields,
    bool-as-int version/retry, inconsistent status/code combinations and
    oversized serializations. Never mutates ``obj``; performs no I/O.
    """
    if not isinstance(obj, dict):
        return "result_malformed"
    version = obj.get("version")
    if (isinstance(version, bool) or not isinstance(version, int)
            or version != RESULT_VERSION):
        return "result_version_invalid"
    status = obj.get("status")
    if not isinstance(status, str) or status not in RESULT_STATUSES:
        return "result_status_invalid"
    code = obj.get("code")
    if not isinstance(code, str) or code not in RESULT_CODES:
        return "result_code_invalid"
    if code not in WAKE_RESULT_STATUS_CODES[status]:
        return "result_combo_invalid"
    required = {"version", "status", "code"}
    if status == "cooldown":
        required = required | {"retry_after_seconds"}
    extra = set(obj) - required - ({"retry_after_seconds"}
                                   if status == "cooldown" else set())
    if extra:
        return "result_unknown_field"
    if required - set(obj):
        return "result_missing_field"
    if status == "cooldown":
        retry = obj["retry_after_seconds"]
        if (isinstance(retry, bool) or not isinstance(retry, int)
                or not 0 <= retry <= RETRY_MAX_SECONDS):
            return "result_retry_invalid"
    dumped = _dump_result(obj)
    if dumped is None:
        return "result_malformed"
    if len(dumped.encode("utf-8")) > RESULT_MAX_BYTES:
        return "result_too_large"
    return None


def result_json(result):
    """Serialize one validated result to a single bounded JSON line."""
    refusal = validate_result(result)
    if refusal is not None:
        raise WakeResultError(refusal)
    dumped = _dump_result(result)
    if dumped is None:  # validate_result already ruled this out
        raise WakeResultError("result_malformed")
    return dumped
