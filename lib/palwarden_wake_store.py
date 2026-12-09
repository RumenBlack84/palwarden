# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Durable wake admission: receipts, quotas and crash-safe publication (S2).

The wake daemon (S3) admits player-initiated ``server_wake`` requests through
this store. The store owns three things and nothing else:

1. **Idempotency** — one interaction resolves to one receipt, one job and one
   quota event, forever (within retention), even after crashes and even when
   quotas are now full. A changed identity under a known interaction id is a
   conflict, refused before any quota is touched.
2. **Quotas** — one wake per player per window, N per bot per window, rolling
   events in SQLite, same-boot accounting on CLOCK_BOOTTIME. Clock rollback
   and host reboots pause NEW admissions conservatively; they never clear
   history.
3. **Crash-safe publication** — an immutable intent (receipt, assigned job
   id, action, complete params+fence) is committed durably BEFORE the job is
   published exactly once through ``palwarden_jobs.publish_new_job`` (a
   no-overwrite primitive). Every crash window leaves a state a restarted
   daemon can reconcile conservatively: link an already-existing matching
   job, or mark the intent ``unknown`` and keep its outstanding slot. No
   recovery path ever publishes a job, regenerates a fence/deadline/job id,
   frees a slot on timeout, or deletes a worker job. An outstanding slot is
   freed ONLY by the intent's actual validated terminal job evidence (or
   S3 offline retirement): a caller-supplied result is a claim, never
   evidence, and a terminal job whose ``wake_result`` is missing or
   unvalidated is uncertainty, not resolution (S2-01).

Scope (spec 10.4): this singleton covers BOT admissions through this store
only. Panel/local/UDP jobs are never adopted or revealed here; their shared
lifecycle exclusion still applies downstream.

Locking contract (spec 10.3): admission, reconciliation and pruning share ONE
flock file beside the DB, acquired with a bounded 1-second deadline through a
FRESH descriptor per critical section (a shared open file description would
not exclude another thread). No SQLite transaction spans filesystem
publication; the mutex spans reserve -> publish -> submitted-commit so a
paused publisher cannot have its intent declared dead by a concurrent
reconciler. A live publisher holds the mutex; callers that cannot acquire it
in 1s get ``store_lock_timeout`` (fail closed, retry later) — never a
conclusion that the publisher's intent is dead. The mutex is INTERNAL:
store methods own their critical sections and ``AdmissionLock`` is
deliberately not a public context manager — wrapping store calls in
``with store.lock:`` would self-contend (S2-02).

Durability tiers, honestly labeled: SQLite runs ``synchronous=FULL`` and the
publication primitive fsyncs file and directory, so committed state survives
process death. A simulated power loss (killed process, leftover journals) is
NOT a hardware power-loss guarantee; journal-mode WAL is deliberately not
used so committed DB state is a single fsynced file plus short-lived journals
created under umask 0077.

Privacy contract (S1C2-Q01): nothing returned from ``public_receipt`` or
``admit`` exposes job ids, boot ids, BOOTTIME values, boot/generation
metadata, initiator identifiers, filesystem paths or credentials. The private
dicts (``status_of``) carry internal diagnostics for the daemon ONLY; the
allowlisted public shape is ``{status, code, retry_after_seconds?}`` built
through the accepted ``palwarden_wake.build_result`` vocabulary.

Failure model: every storage failure raises/returns a bounded ``store_*``
code from ``STORE_CODES`` and preserves the original reservation/intent.
Nothing here auto-resets, migrates or deletes history.
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import hashlib
import json
import os
import re
import secrets
import sqlite3
import stat
import time

import palwarden_wake as wake

__all__ = [
    "WakeStoreError",
    "STORE_CODES",
    "ADMISSION_CODES",
    "PHASES",
    "SCHEMA_VERSION",
    "WakeStore",
]

DEFAULT_STATE_DIR = "/var/lib/palworld/wake"
DB_NAME = "receipts.sqlite3"
LOCK_NAME = "admission.lock"

SCHEMA_VERSION = 1

# Retention / capacity (spec §6, plan C2).
RETENTION_SECONDS = 24 * 3600
MAX_RETAINED = 10000

# Interaction freshness (spec §6): checked AFTER the exact replay lookup.
MAX_INTERACTION_AGE_SECONDS = 300
MAX_FUTURE_SKEW_SECONDS = 30

# Quota configuration bounds (spec 10.4). Per-player count is FIXED at one
# per window; there is no rate-limit-disable sentinel.
WINDOW_MIN, WINDOW_MAX = 1, 3600
AGGREGATE_MIN, AGGREGATE_MAX = 1, 100
PER_PLAYER_COUNT = 1

DEFAULT_PLAYER_WINDOW_SECONDS = 60
DEFAULT_AGGREGATE_WINDOW_SECONDS = 60
DEFAULT_AGGREGATE_COUNT = 5

# Bounded busy handling: the admission mutex already serializes our daemon;
# this only covers a second process (e.g. the offline retire tool, S3).
BUSY_TIMEOUT_MS = 1000
LOCK_TIMEOUT_SECONDS = 1.0
LOCK_POLL_SECONDS = 0.02

# Identifier syntax (Discord snowflakes are decimal strings).
_DECIMAL_ID_RE = re.compile(r"^[0-9]{1,25}$")
_INTERACTION_ID_RE = re.compile(r"^[0-9]{1,25}$")
_BOT_LABEL_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
_RECEIPT_RE = re.compile(r"^[0-9a-f]{32}$")

# Intent phases. reserved = committed, publication not yet resolved;
# submitted = job durably published; resolved = validated terminal result;
# unknown = uncertain (absent/mismatched job, ambiguous failure). Unknown
# keeps its outstanding slot until validated evidence or (S3) an explicit
# offline operator retirement.
PHASES = ("reserved", "submitted", "resolved", "unknown")
_TERMINAL_PHASES = ("resolved",)

# Bounded machine codes for storage-layer failures. These are NOT player
# responses; the S3 daemon maps them to its allowlisted HTTP statuses.
STORE_CODES = frozenset({
    "store_lock_timeout",        # admission mutex busy past the 1s deadline
    "store_unavailable",         # state dir/DB cannot be opened safely
    "store_corrupt",             # DB is not a readable SQLite database
    "store_schema_unsupported",  # unknown/newer schema: refuse, never reset
    "store_io_error",            # unexpected I/O failure (intent preserved)
    "store_capacity",            # retention cap reached; refuse, never evict
    "store_publish_uncertain",   # publication ambiguity: UNKNOWN, no retry
    "store_config_invalid",      # out-of-range limits (fail startup)
})

# Admission decision codes (private; S3 maps to HTTP 202/409/429/503).
ADMISSION_CODES = frozenset({
    "receipt_accepted",       # new intent published, or joined existing
    "receipt_replayed",       # exact duplicate resolved to its receipt
    "conflict_identity",      # known interaction, changed identity
    "stale_interaction",      # older than the freshness window
    "future_interaction",     # more than the skew allowance in the future
    "quota_player",           # per-player window exhausted
    "quota_aggregate",        # bot aggregate window exhausted
    "boot_quarantine",        # host boot changed; new admissions paused
    "clock_rollback",         # epoch below the persisted high-watermark
    "store_lock_timeout",
    "store_unavailable",
    "store_corrupt",
    "store_schema_unsupported",
    "store_io_error",
    "store_capacity",
    "store_publish_uncertain",
})


class WakeStoreError(Exception):
    """Storage failure carrying exactly one ``STORE_CODES`` token.

    The message is the code, so no unbounded context (paths, SQL text,
    exception chains) can ride along into a response or a job.
    """

    def __init__(self, code):
        if code not in STORE_CODES:
            raise ValueError(f"unknown wake-store code: {code!r}")
        self.code = code
        super().__init__(code)


def _plain_int(value, low, high):
    return (isinstance(value, int) and not isinstance(value, bool)
            and low <= value <= high)


_SCHEMA = f"""
CREATE TABLE wake_intents (
  receipt           TEXT PRIMARY KEY,
  bot_label         TEXT NOT NULL,
  job_id            TEXT NOT NULL UNIQUE,
  action            TEXT NOT NULL,
  params_json       TEXT NOT NULL,
  fence_json        TEXT NOT NULL,
  phase             TEXT NOT NULL,
  result_json       TEXT,
  created_epoch     INTEGER NOT NULL,
  created_boot_id   TEXT NOT NULL,
  created_boottime_ns INTEGER NOT NULL,
  updated_epoch     INTEGER NOT NULL,
  outstanding       INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE interactions (
  bot_label        TEXT NOT NULL,
  interaction_id   TEXT NOT NULL,
  guild_id         TEXT NOT NULL,
  user_id          TEXT NOT NULL,
  identity_digest  TEXT NOT NULL,
  intent_receipt   TEXT NOT NULL
    REFERENCES wake_intents(receipt) ON DELETE CASCADE,
  created_epoch    INTEGER NOT NULL,
  PRIMARY KEY (bot_label, interaction_id)
);
CREATE TABLE quota_events (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  bot_label    TEXT NOT NULL,
  user_id      TEXT NOT NULL,
  receipt      TEXT NOT NULL,
  epoch        INTEGER NOT NULL,
  boottime_ns  INTEGER NOT NULL,
  boot_id      TEXT NOT NULL
);
CREATE INDEX idx_quota_player ON quota_events (bot_label, user_id, boot_id,
                                               boottime_ns);
CREATE INDEX idx_quota_bot ON quota_events (bot_label, boot_id, boottime_ns);
CREATE TABLE store_meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
PRAGMA user_version = {SCHEMA_VERSION};
"""


class AdmissionLock:
    """Process-shared admission mutex: fresh descriptor, bounded 1s wait.

    Every acquire() opens a NEW descriptor on the lock file and flocks it
    LOCK_EX with a deadline; two threads (or processes) therefore contend in
    the kernel instead of sharing one already-locked open file description.
    Release closes the descriptor, which is what releases the flock — so a
    killed publisher's lock disappears with the kernel's cleanup and a
    restarted daemon can reconcile, while a merely PAUSED publisher keeps
    everyone else timing out.

    Contract (S2-02): ``_acquire()`` is the ONLY acquisition interface, and
    WakeStore methods take it themselves — one bounded critical section per
    call. This object is deliberately NOT a public context manager: an
    outer ``with lock:`` around store calls would self-contend against
    every inner fresh-descriptor acquisition (a guaranteed 1s timeout) and
    one shared context object could not be held safely by concurrent
    users. Callers that need "hold the mutex and recheck" semantics (the
    S3 offline retire path) implement them INSIDE a single store method,
    never by wrapping the mutex from outside.
    """

    def __init__(self, path, *, timeout=LOCK_TIMEOUT_SECONDS,
                 poll=LOCK_POLL_SECONDS, monotonic=time.monotonic):
        self._path = path
        self._timeout = timeout
        self._poll = poll
        self._monotonic = monotonic

    @contextlib.contextmanager
    def _acquire(self):
        try:
            fd = os.open(self._path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW,
                         0o600)
        except OSError as exc:
            raise WakeStoreError("store_unavailable") from exc
        deadline = self._monotonic() + self._timeout
        try:
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except OSError as exc:
                    if exc.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
                        raise WakeStoreError("store_unavailable") from exc
                    if self._monotonic() >= deadline:
                        raise WakeStoreError("store_lock_timeout")
                    time.sleep(self._poll)
            yield
        finally:
            os.close(fd)


class WakeStore:
    """Durable receipt/quota store + ordered admission (plan C2).

    Construction is cheap and side-effect-light; ``open()`` (implicit on
    first use) creates or validates the private state directory and schema.
    All clocks and id generators are injectable seams — production passes
    nothing, tests pass deterministic sources. No real host clock work is
    ever required by the store itself.
    """

    def __init__(self, state_dir=DEFAULT_STATE_DIR, *,
                 player_window_seconds=DEFAULT_PLAYER_WINDOW_SECONDS,
                 aggregate_window_seconds=DEFAULT_AGGREGATE_WINDOW_SECONDS,
                 aggregate_count=DEFAULT_AGGREGATE_COUNT,
                 epoch_fn=None, boottime_fn=None, boot_id_fn=None,
                 job_id_fn=None, receipt_id_fn=None,
                 lock_timeout=LOCK_TIMEOUT_SECONDS, trace_fn=None):
        # Invalid limits fail startup (spec 10.4: no disable sentinel).
        if not _plain_int(player_window_seconds, WINDOW_MIN, WINDOW_MAX):
            raise WakeStoreError("store_config_invalid")
        if not _plain_int(aggregate_window_seconds, WINDOW_MIN, WINDOW_MAX):
            raise WakeStoreError("store_config_invalid")
        if not _plain_int(aggregate_count, AGGREGATE_MIN, AGGREGATE_MAX):
            raise WakeStoreError("store_config_invalid")
        self.state_dir = str(state_dir)
        self.db_path = os.path.join(self.state_dir, DB_NAME)
        self.lock_path = os.path.join(self.state_dir, LOCK_NAME)
        self.player_window = player_window_seconds
        self.aggregate_window = aggregate_window_seconds
        self.aggregate_count = aggregate_count
        self.largest_window = max(player_window_seconds,
                                  aggregate_window_seconds)
        self._epoch = epoch_fn or wake.read_epoch_seconds
        self._boottime = boottime_fn or wake.read_boottime_ns
        self._boot_id = boot_id_fn or wake.read_boot_id
        self._new_job_id = job_id_fn or _default_job_id
        self._new_receipt = receipt_id_fn or (lambda: secrets.token_hex(16))
        self.lock = AdmissionLock(self.lock_path, timeout=lock_timeout)
        # TEST-ONLY seam: called at durable boundaries
        # ("reserved_committed" after the reserve commit, "published" after
        # the publication primitive returns, "submitted_committed" after the
        # submitted update). Production passes nothing; crash-boundary tests
        # use it to kill the owned publisher process at an exact point.
        self._trace = trace_fn if trace_fn is not None else _no_trace
        self._opened = False

    # --- private state directory / DB lifecycle ----------------------------

    def _ensure_dir(self):
        """Create or validate the 0700 private state directory.

        An existing directory must be a real directory (no symlink), owned
        by us (or root), with no group/other access — the DB must not be a
        world-readable file merely hidden behind a directory.
        """
        try:
            os.mkdir(self.state_dir, mode=0o700)
        except FileExistsError:
            pass
        except OSError as exc:
            raise WakeStoreError("store_unavailable") from exc
        try:
            st = os.lstat(self.state_dir)
        except OSError as exc:
            raise WakeStoreError("store_unavailable") from exc
        if not stat.S_ISDIR(st.st_mode):
            raise WakeStoreError("store_unavailable")
        if st.st_uid not in (0, os.geteuid()):
            raise WakeStoreError("store_unavailable")
        if st.st_mode & 0o077:
            raise WakeStoreError("store_unavailable")

    def _connect(self):
        """Open one connection with the mandated durability settings.

        umask 0077 spans connect and journal creation so SQLite's rollback
        journals land 0600 like the DB itself (the journal is created with
        umask-derived permissions; this is the documented SQLite recipe).
        """
        self._ensure_dir()
        old_umask = os.umask(0o077)
        try:
            conn = sqlite3.connect(self.db_path, timeout=BUSY_TIMEOUT_MS / 1000.0)
            try:
                conn.execute("PRAGMA journal_mode=DELETE")
                conn.execute("PRAGMA synchronous=FULL")
                conn.execute("PRAGMA foreign_keys=ON")
                conn.execute(f"PRAGMA busy_timeout={BUSY_TIMEOUT_MS}")
            except Exception:
                conn.close()
                raise
        except WakeStoreError:
            raise
        except sqlite3.Error as exc:
            raise self._classify_db_error(exc) from exc
        finally:
            os.umask(old_umask)
        return conn

    @staticmethod
    def _classify_db_error(exc):
        text = str(exc).lower()
        if "not a sqlite database" in text or "file is not a database" in text:
            return WakeStoreError("store_corrupt")
        if "disk i/o error" in text or "disk full" in text:
            return WakeStoreError("store_io_error")
        return WakeStoreError("store_unavailable")

    def open(self):
        """Validate/create the schema v1 database. Idempotent.

        Rejects corrupt files, unknown schemas and newer versions without
        ever resetting or migrating them (plan C2 migration policy).
        """
        conn = self._connect()
        try:
            self._validate_or_create(conn)
        finally:
            conn.close()
        self._opened = True

    def _validate_or_create(self, conn):
        try:
            version = conn.execute("PRAGMA user_version").fetchone()[0]
            tables = {row[0] for row in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table'")}
        except sqlite3.DatabaseError as exc:
            raise self._classify_db_error(exc) from exc
        if version > SCHEMA_VERSION:
            raise WakeStoreError("store_schema_unsupported")
        if version == SCHEMA_VERSION:
            required = {"wake_intents", "interactions", "quota_events",
                        "store_meta"}
            if not required <= tables:
                raise WakeStoreError("store_schema_unsupported")
            return
        if version == 0 and tables:
            # A database that is not ours (or a half-created one): refuse
            # rather than graft our schema onto someone else's file.
            raise WakeStoreError("store_schema_unsupported")
        if version != 0:
            raise WakeStoreError("store_schema_unsupported")
        old_umask = os.umask(0o077)
        try:
            conn.executescript(_SCHEMA)
            conn.commit()
        except sqlite3.Error as exc:
            raise self._classify_db_error(exc) from exc
        finally:
            os.umask(old_umask)
        self._enforce_file_mode()

    def _enforce_file_mode(self):
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    def _conn(self):
        if not self._opened:
            self.open()
        conn = self._connect()
        try:
            self._validate_or_create(conn)
        except BaseException:
            conn.close()
            raise
        return conn

    # --- clocks / meta helpers ----------------------------------------------

    def _meta_get(self, conn, key):
        row = conn.execute(
            "SELECT value FROM store_meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else None

    def _meta_set(self, conn, key, value):
        conn.execute(
            "INSERT INTO store_meta (key, value) VALUES (?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (key, str(value)))

    def _clock_guard(self, conn, now_epoch, now_boottime, boot_id):
        """Boot-quarantine and epoch high-watermark checks (spec 10.4).

        Returns a refusal code or None. Persisted state is only ever
        ADVANCED (high-watermark) or RE-BASED on a genuine boot change
        (quarantine window); nothing here deletes history or clears quota.
        The quarantine window is wall-clock (BOOTTIME is not comparable
        across boots), starts when the store FIRST observes the new boot,
        and lasts the largest configured request window.
        """
        high = self._meta_get(conn, "epoch_high_water")
        if high is not None and now_epoch < int(high):
            # Wall-clock rollback within (or across) a boot: pause NEW
            # admissions until real time catches up. History untouched.
            return "clock_rollback"
        stored = self._meta_get(conn, "boot_id")
        if stored is None:
            self._meta_set(conn, "boot_id", boot_id)
        elif stored != boot_id:
            # Host rebooted: refuse NEW interactions for the largest
            # configured window; historical receipts stay readable.
            self._meta_set(conn, "boot_id", boot_id)
            self._meta_set(conn, "quarantine_until_epoch",
                           now_epoch + self.largest_window)
            return "boot_quarantine"
        quar = self._meta_get(conn, "quarantine_until_epoch")
        if quar is not None and now_epoch < int(quar):
            return "boot_quarantine"
        if high is None or now_epoch > int(high):
            self._meta_set(conn, "epoch_high_water", now_epoch)
        return None

    # --- quota accounting -----------------------------------------------------

    def _quota_refusal(self, conn, bot_label, user_id, now_epoch,
                       now_boottime, boot_id):
        """Rolling-window counts on same-boot BOOTTIME (spec 10.4).

        Cross-boot events are unreachable here because the boot quarantine
        blocks new admissions for the largest window after a boot change;
        by the time counting resumes, every old-boot event is older than
        any configured window.
        """
        row = conn.execute(
            "SELECT COUNT(*) FROM quota_events WHERE bot_label = ? AND "
            "user_id = ? AND boot_id = ? AND boottime_ns > ?",
            (bot_label, user_id, boot_id,
             now_boottime - self.player_window * 1_000_000_000)).fetchone()
        if row[0] >= PER_PLAYER_COUNT:
            return "quota_player"
        row = conn.execute(
            "SELECT COUNT(*) FROM quota_events WHERE bot_label = ? AND "
            "boot_id = ? AND boottime_ns > ?",
            (bot_label, boot_id,
             now_boottime - self.aggregate_window * 1_000_000_000)).fetchone()
        if row[0] >= self.aggregate_count:
            return "quota_aggregate"
        return None

    # --- identity / validation --------------------------------------------------

    @staticmethod
    def _identity_digest(bot_label, interaction_id, guild_id, user_id,
                         action):
        material = "\0".join((bot_label, interaction_id, guild_id, user_id,
                              action))
        return hashlib.sha256(material.encode("utf-8")).hexdigest()

    def _validate_identity(self, *, bot_label, interaction_id, guild_id,
                           user_id, interaction_epoch):
        if (not isinstance(bot_label, str)
                or not _BOT_LABEL_RE.fullmatch(bot_label)):
            raise WakeStoreError("store_config_invalid")
        if (not isinstance(interaction_id, str)
                or not _INTERACTION_ID_RE.fullmatch(interaction_id)):
            raise ValueError("interaction_id must be a decimal string")
        if (not isinstance(guild_id, str)
                or not _DECIMAL_ID_RE.fullmatch(guild_id)
                or not isinstance(user_id, str)
                or not _DECIMAL_ID_RE.fullmatch(user_id)):
            raise ValueError("guild_id/user_id must be decimal strings")
        if not _plain_int(interaction_epoch, 0, 4_294_967_295):
            raise ValueError("interaction_epoch must be a plain int")

    # --- the ordered admission path (spec 10.3) ---------------------------------

    def admit(self, *, bot_label, interaction_id, guild_id, user_id,
              interaction_epoch, generation, lifecycle_status,
              reason="player wake", new_admission_gate=None):
        """Admit one BOT wake request. Returns a PRIVATE decision dict:

            {"outcome": "accepted"|"replay"|"refused"|"unavailable",
             "code": <ADMISSION_CODES token>, "receipt": str|None,
             "retry_after_seconds": int|None}

        Order under the shared mutex: exact replay/conflict FIRST (a known
        interaction resolves even when quotas are full or it is now stale),
        then the optional ``new_admission_gate`` (SOL-FINAL-01: the daemon's
        mutable lifecycle/queue checks, evaluated ONLY for a genuinely NEW
        identity — see ``_gate_outcome``; ``generation``/``lifecycle_status``
        may be None placeholders ONLY alongside the gate, whose validated
        context supplies them), then freshness, then clock guards, then
        quotas, then coalesce into the bot's outstanding wake or reserve a
        new immutable intent + assigned job id, COMMIT, publish exactly once
        OUTSIDE the transaction, then mark submitted. The lock is released
        before the caller sends any response bytes. Never call this holding
        a lifecycle lock or after starting network I/O.
        """
        self._validate_identity(bot_label=bot_label,
                                interaction_id=interaction_id,
                                guild_id=guild_id, user_id=user_id,
                                interaction_epoch=interaction_epoch)
        if (not isinstance(reason, str) or not reason
                or len(reason) > 120 or reason.startswith("-")
                or any(c not in _PRINTABLE for c in reason)):
            raise ValueError("reason must be short printable text")
        if new_admission_gate is not None and not callable(new_admission_gate):
            raise ValueError("new_admission_gate must be callable or None")
        if (new_admission_gate is None
                and (generation is None or lifecycle_status is None)):
            raise ValueError("generation/lifecycle_status are required "
                             "without a new_admission_gate")
        self._ensure_dir()
        with self.lock._acquire():
            return self._admit_locked(
                bot_label=bot_label, interaction_id=interaction_id,
                guild_id=guild_id, user_id=user_id,
                interaction_epoch=interaction_epoch,
                generation=generation, lifecycle_status=lifecycle_status,
                reason=reason, new_admission_gate=new_admission_gate)

    def _admit_locked(self, *, bot_label, interaction_id, guild_id, user_id,
                      interaction_epoch, generation, lifecycle_status,
                      reason, new_admission_gate=None):
        now_epoch = self._epoch()
        now_boottime = self._boottime()
        boot_id = self._boot_id()
        digest = self._identity_digest(bot_label, interaction_id, guild_id,
                                       user_id, "server_wake")
        conn = self._conn()
        try:
            conn.execute("BEGIN IMMEDIATE")
            row = conn.execute(
                "SELECT i.identity_digest, i.intent_receipt, w.phase "
                "FROM interactions i JOIN wake_intents w "
                "ON w.receipt = i.intent_receipt "
                "WHERE i.bot_label = ? AND i.interaction_id = ?",
                (bot_label, interaction_id)).fetchone()
            if row is not None:
                stored_digest, receipt, phase = row
                if stored_digest != digest:
                    conn.rollback()
                    return _decision("refused", "conflict_identity")
                # Exact replay: one receipt, one job, one quota — resolved
                # BEFORE freshness and quota checks, even when full.
                conn.commit()
                status = self._status_of(conn, receipt, now_epoch,
                                         now_boottime, boot_id)
                conn.commit()
                return _decision("replay", "receipt_replayed",
                                 receipt=receipt, status=status)

            # SOL-FINAL-01: the daemon's mutable lifecycle/queue gate runs
            # HERE — under the receipt mutex, AFTER the durable exact
            # replay/conflict resolution above, and BEFORE freshness, clock
            # guards, quotas, coalescing, reserve and publication. Only a
            # genuinely NEW identity ever evaluates it. The callback
            # acquires no lock of its own; a raise propagates through the
            # rollback below, so control-flow exceptions are never
            # laundered and nothing is written or published.
            if new_admission_gate is not None:
                verdict = _gate_outcome(new_admission_gate())
                if verdict is None:
                    conn.rollback()
                    return _decision("refused", "state_unavailable")
                if verdict[0] == "decision":
                    conn.rollback()
                    return verdict[1]
                generation, lifecycle_status = verdict[1], verdict[2]

            # SOL-FINAL02: a stale outstanding slot must never silently
            # absorb a genuinely new interaction. BEFORE any coalesce,
            # capacity or prune decision (and before every refusal that
            # could follow), observe this bot's outstanding intent through
            # the SAME authoritative logic the status path uses:
            # ``_status_of`` re-reads the assigned job on THIS connection
            # and persists a resolution ONLY from an immutable-match job
            # carrying validated terminal evidence (S2-01). The observation
            # is committed on its own — the old intent's resolution is a
            # durable fact INDEPENDENT of whether the new request below is
            # refused — then a fresh write transaction is opened while the
            # receipt mutex is still held (every other writer takes the
            # same mutex, so nothing changes between the two transactions;
            # the capacity branch's later rollback->prune->reopen cannot
            # undo the resolution, and the just-resolved row carries
            # updated_epoch = now so the prune keeps it). Missing, pruned,
            # mismatched, unvalidated, queued, running (even past the
            # fence window) or unknown jobs persist nothing here: the
            # original receipt/job/fence stays protected and the coalesce
            # below behaves exactly as before. Nothing is re-published, no
            # quota event is added for observing, and no slot is freed on
            # elapsed time or job state alone.
            stale = conn.execute(
                "SELECT receipt FROM wake_intents WHERE bot_label = ? AND "
                "outstanding = 1 ORDER BY created_boottime_ns LIMIT 1",
                (bot_label,)).fetchone()
            if stale is not None:
                self._status_of(conn, stale[0], now_epoch, now_boottime,
                                boot_id)
                conn.commit()
                conn.execute("BEGIN IMMEDIATE")

            # Freshness (after the replay lookup, per spec 10.4).
            if now_epoch - interaction_epoch > MAX_INTERACTION_AGE_SECONDS:
                conn.rollback()
                return _decision("refused", "stale_interaction")
            if interaction_epoch - now_epoch > MAX_FUTURE_SKEW_SECONDS:
                conn.rollback()
                return _decision("refused", "future_interaction")

            guard = self._clock_guard(conn, now_epoch, now_boottime, boot_id)
            if guard is not None:
                # Commit: the guard may have re-based quarantine metadata.
                conn.commit()
                retry = (self.largest_window
                         if guard == "boot_quarantine" else None)
                return _decision("unavailable", guard,
                                 retry_after_seconds=retry)

            quota = self._quota_refusal(conn, bot_label, user_id, now_epoch,
                                        now_boottime, boot_id)
            if quota is not None:
                conn.rollback()
                # S2-05: the hint names the window that ACTUALLY gates this
                # refusal — the aggregate window for aggregate pressure,
                # never the player window for both.
                retry = (self.player_window if quota == "quota_player"
                         else self.aggregate_window)
                return _decision("refused", quota,
                                 retry_after_seconds=retry)

            # Capacity: refuse rather than evict protections (spec §6).
            # One prune of expired terminal history is attempted first;
            # pressure that survives it is a refusal, never an eviction.
            count = conn.execute(
                "SELECT COUNT(*) FROM interactions").fetchone()[0]
            if count >= MAX_RETAINED:
                conn.rollback()
                self._prune_locked()
                conn.close()
                conn = self._conn()
                conn.execute("BEGIN IMMEDIATE")
                count = conn.execute(
                    "SELECT COUNT(*) FROM interactions").fetchone()[0]
                if count >= MAX_RETAINED:
                    conn.rollback()
                    return _decision("unavailable", "store_capacity")

            # Coalesce: join the bot's outstanding wake (BOT-only; a
            # panel/local/UDP job is never adopted or revealed).
            existing = conn.execute(
                "SELECT receipt FROM wake_intents WHERE bot_label = ? AND "
                "outstanding = 1 ORDER BY created_boottime_ns LIMIT 1",
                (bot_label,)).fetchone()
            if existing is not None:
                receipt = existing[0]
                conn.execute(
                    "INSERT INTO interactions (bot_label, interaction_id, "
                    "guild_id, user_id, identity_digest, intent_receipt, "
                    "created_epoch) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (bot_label, interaction_id, guild_id, user_id, digest,
                     receipt, now_epoch))
                conn.execute(
                    "INSERT INTO quota_events (bot_label, user_id, receipt, "
                    "epoch, boottime_ns, boot_id) VALUES (?, ?, ?, ?, ?, ?)",
                    (bot_label, user_id, receipt, now_epoch, now_boottime,
                     boot_id))
                conn.commit()
                return _decision("accepted", "receipt_accepted",
                                 receipt=receipt)

            # Reserve a fresh immutable intent with its assigned job id.
            receipt = self._new_receipt()
            job_id = self._new_job_id()
            if (not isinstance(receipt, str) or len(receipt) > 64
                    or not isinstance(job_id, str)
                    or not re.fullmatch(r"[0-9a-f]{32}", job_id)):
                raise WakeStoreError("store_config_invalid")
            try:
                fence = wake.mint_fence(
                    generation, boot_id=boot_id, boottime_ns=now_boottime,
                    epoch_seconds=now_epoch)
            except wake.WakeFenceError:
                conn.rollback()
                return _decision("refused", "refused_fence")
            if lifecycle_status != "idle":
                conn.rollback()
                return _decision("refused", "refused_busy")
            params = {"reason": reason}
            params.update(fence)
            job = _intent_job(job_id, params, now_epoch)
            params_json = json.dumps(params, sort_keys=True,
                                     separators=(",", ":"))
            fence_json = json.dumps(fence, sort_keys=True,
                                    separators=(",", ":"))
            conn.execute(
                "INSERT INTO wake_intents (receipt, bot_label, job_id, "
                "action, params_json, fence_json, phase, created_epoch, "
                "created_boot_id, created_boottime_ns, updated_epoch, "
                "outstanding) VALUES (?, ?, ?, 'server_wake', ?, ?, "
                "'reserved', ?, ?, ?, ?, 1)",
                (receipt, bot_label, job_id, params_json, fence_json,
                 now_epoch, boot_id, now_boottime, now_epoch))
            conn.execute(
                "INSERT INTO interactions (bot_label, interaction_id, "
                "guild_id, user_id, identity_digest, intent_receipt, "
                "created_epoch) VALUES (?, ?, ?, ?, ?, ?, ?)",
                (bot_label, interaction_id, guild_id, user_id, digest,
                 receipt, now_epoch))
            conn.execute(
                "INSERT INTO quota_events (bot_label, user_id, receipt, "
                "epoch, boottime_ns, boot_id) VALUES (?, ?, ?, ?, ?, ?)",
                (bot_label, user_id, receipt, now_epoch, now_boottime,
                 boot_id))
            conn.commit()
            self._trace("reserved_committed")
        except WakeStoreError:
            with contextlib.suppress(Exception):
                conn.rollback()
            raise
        except sqlite3.Error as exc:
            with contextlib.suppress(Exception):
                conn.rollback()
            raise self._classify_db_error(exc) from exc
        except BaseException:
            with contextlib.suppress(Exception):
                conn.rollback()
            raise
        finally:
            conn.close()

        # --- publication, OUTSIDE any SQLite transaction, INSIDE the mutex ---
        return self._publish_intent(receipt, job_id, params, job)

    def _publish_intent(self, receipt, job_id, params, job):
        import palwarden_jobs as jobs
        try:
            outcome = jobs.publish_new_job(job)
        except ValueError:
            # Our own intent failed the publication validator: a
            # programming error, not a race. The committed intent stays
            # reserved (protected); report the failure closed.
            return _decision("unavailable", "store_publish_uncertain",
                             receipt=receipt)
        except OSError:
            # Durability ambiguity (before OR after the link — we cannot
            # always tell). Preserve the intent; NEVER retry publication and
            # never delete an observed job. Reconciliation resolves later.
            return _decision("unavailable", "store_publish_uncertain",
                             receipt=receipt)
        self._trace("published")
        conn = self._conn()
        try:
            conn.execute("BEGIN IMMEDIATE")
            if outcome == jobs.PUBLISHED:
                conn.execute(
                    "UPDATE wake_intents SET phase='submitted', "
                    "updated_epoch=? WHERE receipt=?",
                    (self._epoch(), receipt))
                conn.commit()
                self._trace("submitted_committed")
                return _decision("accepted", "receipt_accepted",
                                 receipt=receipt)
            # EXISTS: an entry already sits at the assigned id. Accept it
            # only if its immutable intent matches; never reset it.
            existing = jobs.read_job(job_id)
            if (existing is not None
                    and existing.get("id") == job_id
                    and existing.get("action") == job["action"]
                    and existing.get("params") == params):
                conn.execute(
                    "UPDATE wake_intents SET phase='submitted', "
                    "updated_epoch=? WHERE receipt=?",
                    (self._epoch(), receipt))
                conn.commit()
                return _decision("accepted", "receipt_accepted",
                                 receipt=receipt)
            conn.execute(
                "UPDATE wake_intents SET phase='unknown', updated_epoch=? "
                "WHERE receipt=?", (self._epoch(), receipt))
            conn.commit()
            return _decision("unavailable", "store_publish_uncertain",
                             receipt=receipt)
        except sqlite3.Error as exc:
            with contextlib.suppress(Exception):
                conn.rollback()
            raise self._classify_db_error(exc) from exc
        finally:
            conn.close()

    # --- reconciliation and result resolution -----------------------------------

    def reconcile(self, receipt):
        """Conservatively reconcile one non-terminal intent (restart path).

        Only an ALREADY-EXISTING job whose immutable intent matches is
        linked (phase submitted). An absent, mismatched, or terminal-but-
        unvalidated job makes the intent ``unknown`` — still outstanding,
        still protected. This never
        publishes, regenerates, frees a slot, or deletes anything. Call it
        only after acquiring the same admission mutex (a live publisher
        holds it; timing out is the correct outcome, not a death sentence).
        """
        self._ensure_dir()
        with self.lock._acquire():
            return self._reconcile_locked(receipt)

    def _reconcile_locked(self, receipt):
        import palwarden_jobs as jobs
        now_epoch = self._epoch()
        conn = self._conn()
        try:
            conn.execute("BEGIN IMMEDIATE")
            row = _intent_row(conn, receipt)
            if row is None:
                conn.rollback()
                return None
            if row["phase"] == "resolved":
                conn.commit()
                return dict(row)
            job = jobs.read_job(row["job_id"])
            if job is not None and _intent_job_matches_intent(job, row):
                # A VALIDATED terminal result on the matched job resolves.
                evidence = _validated_terminal_evidence(job)
                if evidence is not None:
                    conn.execute(
                        "UPDATE wake_intents SET phase='resolved', "
                        "result_json=?, outstanding=0, updated_epoch=? "
                        "WHERE receipt=?",
                        (evidence, now_epoch, receipt))
                    conn.commit()
                    return _intent_dict(conn, receipt)
                # A matched TERMINAL job whose wake_result is missing or
                # unvalidated is NOT evidence (S2-01): the outcome is
                # uncertain, so the intent goes unknown with its slot held
                # (retire-eligible via S3), never resolved on a synthetic
                # fallback. A live (queued/running) job links as submitted.
                phase = ("unknown"
                         if job.get("state") in ("succeeded", "failed")
                         else "submitted")
                conn.execute(
                    "UPDATE wake_intents SET phase=?, updated_epoch=? "
                    "WHERE receipt=?", (phase, now_epoch, receipt))
                conn.commit()
                return _intent_dict(conn, receipt)
            conn.execute(
                "UPDATE wake_intents SET phase='unknown', updated_epoch=? "
                "WHERE receipt=?", (now_epoch, receipt))
            conn.commit()
            return _intent_dict(conn, receipt)
        except sqlite3.Error as exc:
            with contextlib.suppress(Exception):
                conn.rollback()
            raise self._classify_db_error(exc) from exc
        finally:
            conn.close()

    def resolve_result(self, receipt, result):
        """Resolve an intent ONLY from its actual validated terminal job.

        The caller-supplied result is a CLAIM, never evidence (spec 10.3:
        an uncertain receipt is resolved only by "an underlying validated
        terminal job result"). Under the same receipt mutex this loads the
        intent's assigned job through the safe reader, requires the exact
        immutable id/action/params match, requires a
        ``palwarden_wake.validate_result``-clean TERMINAL ``wake_result``
        persisted on that job, and requires the supplied result to equal
        that actual evidence. A missing, non-terminal, mismatched or
        unvalidated job — or a stale/unrelated result — is refused with
        ``ValueError`` and ZERO mutation: receipt, outstanding slot, quota
        and queue stay exactly as they were; no raw exception detail
        escapes. An already-resolved receipt replays its exact stored
        result and never lets a different one overwrite terminal history
        (a pruned job is not demanded retroactively for that replay).
        This is the ONLY path that clears an outstanding slot besides
        offline operator retirement (S3).
        """
        if wake.validate_result(result) is not None:
            raise ValueError("result is not a valid wake result")
        if result["status"] in ("accepted", "processing"):
            raise ValueError("result is not terminal")
        supplied = json.dumps(result, sort_keys=True, separators=(",", ":"))
        import palwarden_jobs as jobs
        self._ensure_dir()
        with self.lock._acquire():
            conn = self._conn()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = _intent_row(conn, receipt)
                if row is None:
                    conn.rollback()
                    return None
                if row["phase"] == "resolved":
                    # Historical replay stays stable; a DIFFERENT result
                    # never rewrites terminal history.
                    if row["result_json"] == supplied:
                        conn.commit()
                        return _intent_dict(conn, receipt)
                    conn.rollback()
                    raise ValueError(
                        "result does not match the resolved receipt")
                job = jobs.read_job(row["job_id"])
                evidence = None
                if _intent_job_matches_intent(job, row):
                    evidence = _validated_terminal_evidence(job)
                if evidence is None or evidence != supplied:
                    # No matching validated terminal job evidence: refuse
                    # without touching receipt, slot, quota or queue.
                    conn.rollback()
                    raise ValueError(
                        "no matching validated terminal job evidence")
                conn.execute(
                    "UPDATE wake_intents SET phase='resolved', "
                    "result_json=?, outstanding=0, updated_epoch=? "
                    "WHERE receipt=?",
                    (evidence, self._epoch(), receipt))
                conn.commit()
                return _intent_dict(conn, receipt)
            except sqlite3.Error as exc:
                with contextlib.suppress(Exception):
                    conn.rollback()
                raise self._classify_db_error(exc) from exc
            finally:
                conn.close()

    def receipt_bot(self, receipt):
        """Read-only scope lookup: the bot_label owning a receipt, or None.

        Takes NO mutex and mutates nothing — the daemon checks receipt scope
        with this BEFORE any side-effectful reconciliation, so a foreign or
        non-wake id can never trigger a reconcile/persist pass.
        """
        if not isinstance(receipt, str) or not _RECEIPT_RE.match(receipt):
            return None
        conn = self._conn()
        try:
            row = conn.execute(
                "SELECT bot_label FROM wake_intents WHERE receipt=?",
                (receipt,)).fetchone()
            return row[0] if row is not None else None
        except sqlite3.Error as exc:
            raise self._classify_db_error(exc) from exc
        finally:
            conn.close()

    def intent_snapshot(self, receipt):
        """Read-only intent-row snapshot for the offline retire tool.

        Returns the raw durable identity (job_id, fence_json, phase,
        created_boot_id) or None. NO mutex, NO mutation: the authoritative
        recheck happens atomically inside :meth:`retire_unknown`.
        """
        if not isinstance(receipt, str) or not _RECEIPT_RE.match(receipt):
            return None
        conn = self._conn()
        try:
            row = _intent_row(conn, receipt)
            if row is None:
                return None
            return {"receipt": receipt, "job_id": row["job_id"],
                    "fence_json": row["fence_json"], "phase": row["phase"],
                    "created_boot_id": row["created_boot_id"]}
        except sqlite3.Error as exc:
            raise self._classify_db_error(exc) from exc
        finally:
            conn.close()

    def retire_unknown(self, receipt, *, expected_job_id, expected_fence):
        """Guarded OFFLINE operator retirement of an UNCERTAIN intent (S3).

        The ONLY non-evidence path that frees an outstanding slot, and it
        applies exclusively to ``unknown`` intents: a reserved or submitted
        intent is still live or still ambiguous about having been published,
        and resolving it here would be a lie. The retired receipt keeps a
        permanent ``unknown``/``operator_reconciled`` result (the canonical
        operator outcome, S2-07) so replays and polls stay honest about the
        uncertainty. Privilege enforcement (root-only CLI) belongs to the
        tool, never to this store; this method performs NO lifecycle,
        service, subprocess or queue action while the mutex is held.

        Every precondition is rechecked ATOMICALLY under the same receipt
        mutex the admission path uses — the caller's earlier read is only a
        hint:

        * the intent exists and is still ``unknown``;
        * the immutable identity matches what the caller verified
          (``expected_job_id`` and the canonical fence serialization);
        * the ORIGINAL execution window genuinely elapsed
          (``wake_expires_boottime_ns`` on the same boot) or the boot
          changed, making the boottime comparison meaningless;
        * clocks are readable — retirement never happens blind.

        Raises ``ValueError`` on any refused precondition (state untouched)
        and ``WakeStoreError('store_lock_timeout')`` when a live
        publisher/worker holds the mutex. Returns the retired intent dict,
        or None for an unknown receipt.
        """
        with self.lock._acquire():
            conn = self._conn()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = _intent_row(conn, receipt)
                if row is None:
                    conn.rollback()
                    return None
                if row["phase"] != "unknown":
                    conn.rollback()
                    raise ValueError(
                        "only unknown intents can be retired")
                if row["job_id"] != expected_job_id:
                    conn.rollback()
                    raise ValueError("intent identity changed")
                try:
                    fence_canonical = json.dumps(
                        expected_fence, sort_keys=True,
                        separators=(",", ":"))
                except TypeError:
                    conn.rollback()
                    raise ValueError("expected fence is not serializable")
                if fence_canonical != row["fence_json"]:
                    conn.rollback()
                    raise ValueError("intent fence changed")
                try:
                    fence = json.loads(row["fence_json"])
                except ValueError:
                    conn.rollback()
                    raise ValueError("stored fence is corrupt")
                try:
                    now_boottime = self._boottime()
                    current_boot = self._boot_id()
                except Exception:
                    conn.rollback()
                    raise ValueError("retirement clocks unavailable")
                if now_boottime is None or current_boot is None:
                    conn.rollback()
                    raise ValueError("retirement clocks unavailable")
                boot_changed = row["created_boot_id"] != current_boot
                expired = now_boottime >= fence["wake_expires_boottime_ns"]
                if not (boot_changed or expired):
                    conn.rollback()
                    raise ValueError("original execution window has not "
                                     "elapsed")
                result = wake.build_result("unknown", "operator_reconciled")
                conn.execute(
                    "UPDATE wake_intents SET phase='resolved', "
                    "result_json=?, outstanding=0, updated_epoch=? "
                    "WHERE receipt=?",
                    (json.dumps(result, sort_keys=True,
                                separators=(",", ":")),
                     self._epoch(), receipt))
                conn.commit()
                return _intent_dict(conn, receipt)
            except sqlite3.Error as exc:
                with contextlib.suppress(Exception):
                    conn.rollback()
                raise self._classify_db_error(exc) from exc
            finally:
                conn.close()

    # --- receipt status -------------------------------------------------------

    def status_of(self, receipt):
        """PRIVATE rich status for the daemon (never player-facing).

        Includes internal fields (phase, job presence, window-elapsed) so
        S3 can map to its HTTP contract; player-facing bytes MUST go
        through ``public_receipt``.
        """
        self._ensure_dir()
        with self.lock._acquire():
            conn = self._conn()
            try:
                status = self._status_of(conn, receipt, self._epoch(),
                                         self._boottime(), self._boot_id())
                conn.commit()
                return status
            finally:
                conn.close()

    def _status_of(self, conn, receipt, now_epoch, now_boottime, boot_id):
        import palwarden_jobs as jobs
        row = _intent_row(conn, receipt)
        if row is None:
            return None
        status = {"receipt": receipt, "phase": row["phase"],
                  "job_present": False, "window_elapsed": False}
        if row["phase"] == "resolved" and row["result_json"]:
            result = json.loads(row["result_json"])
            status.update(result=wake.build_result(
                result["status"], result["code"],
                result.get("retry_after_seconds")))
            return status
        job = jobs.read_job(row["job_id"])
        if job is not None:
            status["job_present"] = True
            if _intent_job_matches_intent(job, row):
                terminal_result = _validated_terminal_evidence(job)
                if terminal_result is not None:
                    # Validated terminal evidence resolves the receipt
                    # (and we persist that resolution).
                    conn.execute(
                        "UPDATE wake_intents SET phase='resolved', "
                        "result_json=?, outstanding=0, updated_epoch=? "
                        "WHERE receipt=?",
                        (terminal_result, now_epoch, receipt))
                    result = json.loads(terminal_result)
                    status["phase"] = "resolved"
                    status.update(result=wake.build_result(
                        result["status"], result["code"],
                        result.get("retry_after_seconds")))
                    return status
                if job.get("state") in ("succeeded", "failed"):
                    # Terminal WITHOUT validated evidence (S2-01): the
                    # public shape is sanitized to a fixed unknown, but
                    # that is a RENDERING, not evidence — nothing is
                    # persisted and the outstanding slot stays held.
                    status.update(result=wake.build_result(
                        "unknown", "unknown_start_outcome"))
                    return status
            if job.get("state") in ("queued", "running"):
                fence = json.loads(row["fence_json"])
                elapsed = (now_boottime >= fence["wake_expires_boottime_ns"]
                           or now_epoch >= fence["wake_expires_at"])
                if elapsed:
                    # Spec §6: the worker may already have entered the
                    # start step. Unknown, never a claim that no start
                    # happened; slot stays outstanding.
                    status["window_elapsed"] = True
                    status.update(result=wake.build_result(
                        "unknown", "unknown_start_outcome"))
                    return status
                status.update(result=wake.build_result(
                    "processing", "receipt_processing"))
                return status
        # No (usable) job yet: reserved-but-unpublished or unknown.
        if row["phase"] == "unknown":
            status.update(result=wake.build_result(
                "unknown", "unknown_outcome"))
        else:
            status.update(result=wake.build_result(
                "processing", "receipt_processing"))
        return status

    def public_receipt(self, receipt):
        """PUBLIC allowlisted receipt shape or None.

        Exactly ``{status, code, retry_after_seconds?}`` — never the job id,
        boot id, BOOTTIME/boot/generation metadata, initiator identifiers,
        paths or credentials (S1C2-Q01). Unknown/foreign receipts are None
        (S3 renders its generic 404).
        """
        status = self.status_of(receipt)
        if status is None:
            return None
        return dict(status["result"])

    # --- retention / pruning ------------------------------------------------------

    def prune(self):
        """Prune only eligible TERMINAL history (never live/uncertain).

        Removes resolved receipts older than the retention window and quota
        events older than every window on non-current boots. Outstanding,
        reserved, submitted and unknown intents are NEVER removed to make
        room — capacity pressure refuses admissions instead (spec §6).
        """
        self._ensure_dir()
        with self.lock._acquire():
            return self._prune_locked()

    def _prune_locked(self):
        now_epoch = self._epoch()
        cutoff = now_epoch - RETENTION_SECONDS
        conn = self._conn()
        try:
            conn.execute("BEGIN IMMEDIATE")
            rows = conn.execute(
                "SELECT receipt FROM wake_intents WHERE phase='resolved' "
                "AND outstanding=0 AND updated_epoch < ?",
                (cutoff,)).fetchall()
            removed = 0
            for (receipt,) in rows:
                conn.execute("DELETE FROM interactions WHERE intent_receipt = ?",
                             (receipt,))
                conn.execute("DELETE FROM quota_events WHERE receipt = ?",
                             (receipt,))
                conn.execute("DELETE FROM wake_intents WHERE receipt = ?",
                             (receipt,))
                removed += 1
            boot_id = self._meta_get(conn, "boot_id")
            conn.execute(
                "DELETE FROM quota_events WHERE epoch < ? AND boot_id IS NOT ?",
                (now_epoch - self.largest_window, boot_id))
            conn.commit()
            return removed
        except sqlite3.Error as exc:
            with contextlib.suppress(Exception):
                conn.rollback()
            raise self._classify_db_error(exc) from exc
        finally:
            conn.close()

    # --- small read helpers (daemon-side, private) --------------------------------

    def intent_for_interaction(self, bot_label, interaction_id):
        """PRIVATE: the receipt for a known interaction, or None."""
        conn = self._conn()
        try:
            row = conn.execute(
                "SELECT intent_receipt FROM interactions WHERE bot_label=? "
                "AND interaction_id=?", (bot_label, interaction_id)).fetchone()
            return row[0] if row else None
        finally:
            conn.close()

    def outstanding_intents(self, bot_label):
        """PRIVATE: receipts holding the bot's outstanding slot."""
        conn = self._conn()
        try:
            return [r[0] for r in conn.execute(
                "SELECT receipt FROM wake_intents WHERE bot_label=? AND "
                "outstanding=1", (bot_label,))]
        finally:
            conn.close()


_PRINTABLE = frozenset(
    chr(c) for c in range(0x20, 0x7F)) | frozenset(" \t")


def _default_job_id():
    import palwarden_jobs as jobs
    return jobs.new_job_id()


def _intent_job(job_id, params, now_epoch):
    """The complete bounded job record for an intent (published once)."""
    return {
        "id": job_id,
        "action": "server_wake",
        "params": dict(params),
        "state": "queued",
        "created_at": now_epoch,
        "seq": time.time_ns(),
        "started_at": None,
        "finished_at": None,
        "exit_code": None,
        "output": "",
    }


def _intent_job_matches_intent(job, row):
    """True iff the read job IS the intent's assigned job, immutably.

    Same comparison the reconciliation link uses: id, action and the
    complete params payload (reason + full fence) must match the stored
    intent. A tampered or unrelated file under the assigned name is never
    treated as this intent's job.
    """
    return (job is not None
            and job.get("id") == row["job_id"]
            and job.get("action") == row["action"]
            and job.get("params") == json.loads(row["params_json"]))


def _validated_terminal_evidence(job):
    """Canonical JSON of a genuinely validated terminal wake_result, else None.

    STRICT evidence (spec 10.3 conservative recovery): the job must be
    terminal AND carry a ``validate_result``-clean TERMINAL
    ``wake_result`` dict — a validated UNKNOWN is accepted evidence like
    any other terminal status (the accepted result vocabulary is
    preserved). A terminal job with a missing or malformed wake_result
    yields NO evidence: the fixed public UNKNOWN sanitization belongs to
    the response boundary only, it is not proof the underlying wake
    reached a validated outcome, and it must never free the
    outstanding-slot protection.
    """
    if job is None or job.get("state") not in ("succeeded", "failed"):
        return None
    raw = job.get("wake_result")
    if isinstance(raw, dict) and wake.validate_result(raw) is None \
            and raw["status"] not in ("accepted", "processing"):
        return json.dumps(raw, sort_keys=True, separators=(",", ":"))
    return None


def _intent_row(conn, receipt):
    row = conn.execute(
        "SELECT receipt, bot_label, job_id, action, params_json, "
        "fence_json, phase, result_json, created_epoch, created_boot_id, "
        "created_boottime_ns, updated_epoch, outstanding FROM wake_intents "
        "WHERE receipt = ?", (receipt,)).fetchone()
    if row is None:
        return None
    keys = ("receipt", "bot_label", "job_id", "action", "params_json",
            "fence_json", "phase", "result_json", "created_epoch",
            "created_boot_id", "created_boottime_ns", "updated_epoch",
            "outstanding")
    row_dict: dict = dict(zip(keys, row))
    return row_dict


def _intent_dict(conn, receipt):
    row = _intent_row(conn, receipt)
    if row is None:
        return None
    out = dict(row)
    out["params"] = json.loads(out.pop("params_json"))
    out["fence"] = json.loads(out.pop("fence_json"))
    out["result"] = (json.loads(out["result_json"])
                     if out["result_json"] else None)
    return out


def _no_trace(name):
    pass


def _decision(outcome, code, receipt=None, retry_after_seconds=None,
              status=None):
    decision = {"outcome": outcome, "code": code, "receipt": receipt,
                "retry_after_seconds": retry_after_seconds}
    if status is not None:
        decision["status"] = status
    return decision


# SOL-FINAL-01: the daemon's lazy NEW-admission gate (admit's optional
# ``new_admission_gate`` keyword) may return ONLY an existing private
# refusal/unavailable decision built from the daemon's CURRENT mutable-state
# codes (already in its response-mapping table; no new status vocabulary)
# or a validated {generation, lifecycle_status} context whose status is
# exactly "idle". Anything else is non-conforming and fails closed with the
# existing sanitized state_unavailable refusal. The gate is internal Python:
# never a wire/HTTP field, never persisted.
_GATE_DECISION_CODES = frozenset({"refused_busy", "refused_disruptive",
                                  "state_unavailable"})


def _gate_outcome(gate_result):
    """Classify a gate return strictly.

    Returns ("decision", rebuilt) for a conforming refusal/unavailable
    decision (rebuilt through ``_decision`` so no extra key can ride out),
    ("context", generation, "idle") for a conforming context, or None when
    non-conforming (the caller fails closed). Never raises.
    """
    if not isinstance(gate_result, dict):
        return None
    keys = set(gate_result)
    if keys == {"outcome", "code", "receipt", "retry_after_seconds"}:
        retry = gate_result["retry_after_seconds"]
        if (gate_result["outcome"] in ("refused", "unavailable")
                and gate_result["code"] in _GATE_DECISION_CODES
                and gate_result["receipt"] is None
                and (retry is None or _plain_int(retry, 0, 86400))):
            return ("decision",
                    _decision(gate_result["outcome"], gate_result["code"],
                              retry_after_seconds=retry))
        return None
    if keys == {"generation", "lifecycle_status"}:
        generation = gate_result["generation"]
        if (isinstance(generation, str) and generation
                and gate_result["lifecycle_status"] == "idle"):
            return ("context", generation, "idle")
        return None
    return None
