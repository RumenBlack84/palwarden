# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Durable pending release record stored on Palwarden's trusted ops mount."""

import json
import os
import re
import stat
import sys
import uuid
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from pathlib import Path

from palwarden_archive import ARCHIVE_RE
from palwarden_release_pointer import InvalidPointer, release_id


_NAME = "release-transaction.json"
_LIMIT = 4096
_TXN_ID = re.compile(r"[0-9a-f]{32}")


class JournalError(RuntimeError):
    """The recovery record cannot safely be read or persisted."""


@dataclass(frozen=True)
class PendingRelease:
    transaction_id: str
    previous: str | None
    target: str
    archive: str | None = None
    archive_digest: str | None = None

    def __post_init__(self):
        if not isinstance(self.transaction_id, str) or not _TXN_ID.fullmatch(self.transaction_id):
            raise JournalError("invalid release transaction identity")
        for value in (self.target,) if self.previous is None else (self.previous, self.target):
            if not isinstance(value, str):
                raise JournalError("invalid release identity in journal")
            try:
                release_id(f"releases/{value}")
            except InvalidPointer as exc:
                raise JournalError("invalid release identity in journal") from exc
        if self.target == self.previous:
            raise JournalError("release transaction cannot select the current release")
        if self.archive is not None or self.archive_digest is not None:
            if (self.previous is None or not isinstance(self.archive, str)
                    or not ARCHIVE_RE.fullmatch(self.archive)
                    or not isinstance(self.archive_digest, str)
                    or not re.fullmatch(r"[0-9a-f]{64}", self.archive_digest)):
                raise JournalError("invalid rollback archive identity in release journal")


def _unique_object(items):
    result = {}
    for key, value in items:
        if key in result:
            raise JournalError("duplicate release journal field")
        result[key] = value
    return result


def _decode(raw):
    if len(raw) > _LIMIT:
        raise JournalError("release journal exceeds size limit")
    data = json.loads(raw, object_pairs_hook=_unique_object)
    if not isinstance(data, dict):
        raise JournalError("invalid release journal shape")
    version = data.pop("version", None)
    fields = {"transaction_id", "previous", "target"}
    if type(version) is not int or version not in (1, 2):
        raise JournalError("unknown release journal version")
    if version == 2:
        fields |= {"archive", "archive_digest"}
        if data.get("archive") is None or data.get("archive_digest") is None:
            raise JournalError("paired release journal requires archive identity")
    if set(data) != fields:
        raise JournalError("invalid release journal shape")
    return PendingRelease(**data)


class Journal:
    """Own a single pending record. The lifecycle controller owns transitions.

    The ops directory and its ancestors are trusted container configuration.
    `owner_uid` defaults to root; ordinary Steam processes cannot modify it.
    """

    def __init__(self, ops_dir, *, owner_uid=0):
        self.ops_dir = ops_dir
        self.owner_uid = owner_uid

    @contextmanager
    def _directory(self):
        fd = os.open(self.ops_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            info = os.fstat(fd)
            if info.st_uid != self.owner_uid or info.st_mode & 0o022:
                raise JournalError("release journal directory is not trusted")
            yield fd
        finally:
            os.close(fd)

    def read(self):
        """Return None only when the record is genuinely absent."""
        try:
            with self._directory() as directory:
                try:
                    fd = os.open(_NAME, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=directory)
                except FileNotFoundError:
                    return None
                with os.fdopen(fd, "rb") as stream:
                    info = os.fstat(stream.fileno())
                    if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.owner_uid
                            or info.st_mode & 0o077 or info.st_nlink != 1):
                        raise JournalError("release journal file is not trusted")
                    return _decode(stream.read(_LIMIT + 1))
        except (OSError, ValueError, RecursionError) as exc:
            raise JournalError("could not read release journal") from exc

    def begin(self, pending: PendingRelease):
        """Persist a pending record without overwriting an existing one.

        The caller must not begin the switch until this returns successfully.
        If directory sync fails after publication, the record stays put; a
        later reader may fence startup rather than assume no work was begun.
        """
        if not isinstance(pending, PendingRelease):
            raise JournalError("expected a verified pending release record")
        fields = asdict(pending)
        if pending.archive is None:
            del fields["archive"], fields["archive_digest"]
        raw = json.dumps({"version": 1 if pending.archive is None else 2, **fields},
                         sort_keys=True).encode("ascii") + b"\n"
        temp = f".{_NAME}.{uuid.uuid4().hex}"
        try:
            with self._directory() as directory:
                fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
                try:
                    with os.fdopen(fd, "wb") as stream:
                        stream.write(raw)
                        stream.flush()
                        os.fsync(stream.fileno())
                    os.link(temp, _NAME, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
                finally:
                    os.unlink(temp, dir_fd=directory)
                os.fsync(directory)
        except FileExistsError as exc:
            raise JournalError("a release transaction is already pending") from exc
        except OSError as exc:
            raise JournalError("could not persist release journal") from exc

    def complete(self, pending: PendingRelease):
        """Clear only the matching record after the controller verifies completion.

        Requires exclusive lifecycle ownership; this does not verify binaries,
        saves, or readiness on the controller's behalf.
        """
        if not isinstance(pending, PendingRelease) or self.read() != pending:
            raise JournalError("release journal does not match the completed transaction")
        try:
            with self._directory() as directory:
                os.unlink(_NAME, dir_fd=directory)
                os.fsync(directory)
        except OSError as exc:
            raise JournalError("could not durably complete release journal") from exc


def require_clear(journal):
    """Refuse ordinary boot/launch rather than guess at an unfinished switch."""
    if journal.read() is not None:
        raise JournalError("a release transaction is pending; reconcile it before starting Palworld")


def main():
    ops_file = os.environ.get("PALWARDEN_OPS_FILE", "/etc/palworld/palwarden.env")
    try:
        require_clear(Journal(Path(ops_file).parent))
    except JournalError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    return 0


if __name__ == "__main__":
    sys.exit(main())
