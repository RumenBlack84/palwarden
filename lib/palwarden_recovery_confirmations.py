# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Private, expiring, single-use confirmations for recovery operations."""

import re
import sqlite3
import stat
from contextlib import closing, contextmanager
from pathlib import Path

import palwarden_wake as wake
from palwarden_release_pointer import InvalidPointer, release_id

_ID = re.compile(r"[0-9a-f]{32}")
_RESTORE_ID = re.compile(r"[0-9a-f]{64}")
_BUILD = re.compile(r"[1-9][0-9]{0,19}")
_BINDING = {"reinstall": re.compile(r"[1-9][0-9]{0,19}\.[0-9a-f]{64}"),
            "rollback": re.compile(r"[1-9][0-9]{0,11}\.[0-9a-f]{64}"),
            "restore": _RESTORE_ID}
_MAX_ROWS = 128
_VALID_NS = 300_000_000_000


class ConfirmationError(RuntimeError):
    """A confirmation is unavailable, expired, stale, or already consumed."""


def _validate_header(preview_id, kind, generation):
    id_pattern = _RESTORE_ID if kind == "restore" else _ID
    if (kind not in _BINDING or not isinstance(preview_id, str) or not id_pattern.fullmatch(preview_id)
            or not isinstance(generation, str) or not _ID.fullmatch(generation)):
        raise ConfirmationError("invalid recovery preview reference")


def _validate_binding(kind, release, binding):
    if kind == "restore":
        if not isinstance(release, str) or not _BUILD.fullmatch(release):
            raise ConfirmationError("invalid restore target build")
    else:
        try:
            release_id(f"releases/{release}")
        except InvalidPointer as exc:
            raise ConfirmationError("invalid recovery release") from exc
    if not isinstance(binding, str) or not _BINDING[kind].fullmatch(binding):
        raise ConfirmationError("invalid recovery preview binding")


class Confirmations:
    """Only the root worker may mint or consume receipts in the ops mount.

    The preview job ID is a selector, not an authentication credential. The
    web tier must authenticate and authorize the enqueue request independently.
    Callers must hold lifecycle ownership while reading its generation and
    revalidating the bound release and archive before starting mutation.
    """

    def __init__(self, ops, *, owner_uid=0):
        self.ops = Path(ops)
        self.owner_uid = owner_uid

    def _require_dir(self, path, reject_mode):
        info = path.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != self.owner_uid
                or info.st_mode & reject_mode):
            raise ConfirmationError("recovery preview storage is not private")

    @contextmanager
    def _transaction(self, *, create=False):
        try:
            self._require_dir(self.ops, 0o022)
            private = self.ops / "recovery-previews"
            if create:
                private.mkdir(mode=0o700, exist_ok=True)
            self._require_dir(private, 0o077)
            database = private / "previews.sqlite3"
            if not create:
                # mode=rw will never manufacture a database on a failed lookup.
                db = sqlite3.connect(database.absolute().as_uri() + "?mode=rw", uri=True, timeout=3)
            else:
                db = sqlite3.connect(database, timeout=3)
            with closing(db), db:
                db.execute("PRAGMA synchronous=FULL")
                db.execute("BEGIN IMMEDIATE")
                if create:
                    db.execute("""CREATE TABLE IF NOT EXISTS preview (
                        id TEXT PRIMARY KEY, kind TEXT NOT NULL, generation TEXT NOT NULL,
                        boot TEXT NOT NULL, issued INTEGER NOT NULL, expires INTEGER NOT NULL,
                        release TEXT NOT NULL, binding TEXT NOT NULL
                    )""")
                yield db
        except sqlite3.IntegrityError as exc:
            raise ConfirmationError("recovery preview reference is already registered") from exc
        except (OSError, sqlite3.Error, wake.WakeFenceError) as exc:
            raise ConfirmationError("recovery preview storage or clock is unavailable") from exc

    def issue(self, preview_id, kind, generation, release, binding):
        _validate_header(preview_id, kind, generation)
        _validate_binding(kind, release, binding)
        with self._transaction(create=True) as db:
            boot, now = wake.read_boot_id(), wake.read_boottime_ns()
            db.execute("DELETE FROM preview WHERE boot != ? OR expires <= ?", (boot, now))
            if db.execute("SELECT count(*) FROM preview").fetchone()[0] >= _MAX_ROWS:
                raise ConfirmationError("too many pending recovery previews")
            db.execute("INSERT INTO preview VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                       (preview_id, kind, generation, boot, now, now + _VALID_NS, release, binding))

    def consume(self, preview_id, kind, generation, *, expected=None):
        _validate_header(preview_id, kind, generation)
        with self._transaction() as db:
            boot, now = wake.read_boot_id(), wake.read_boottime_ns()
            result = db.execute("""SELECT release, binding FROM preview
                WHERE id = ? AND kind = ? AND generation = ? AND boot = ?
                AND issued <= ? AND expires > ?""", (preview_id, kind, generation, boot, now, now)).fetchone()
            if result is None:
                raise ConfirmationError("recovery preview is stale, expired, or already used")
            _validate_binding(kind, *result)
            if expected is not None and result != expected:
                raise ConfirmationError("recovery preview no longer matches")
            db.execute("DELETE FROM preview WHERE id = ?", (preview_id,))
        return result
