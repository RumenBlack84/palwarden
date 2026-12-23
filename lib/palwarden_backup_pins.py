# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Durable pairing of a retained game release with its verified save backup."""

import hashlib
import json
import os
import re
import stat
import uuid
from contextlib import contextmanager
from pathlib import Path

import palwarden_archive as archive
from palwarden_release_pointer import InvalidPointer, release_id


_LIMIT = 128 * 1024  # includes protected history, still capped at _MAX_PINS records
_MAX_PINS = 256
_DIGEST = re.compile(r"[0-9a-f]{64}")


class PinError(RuntimeError):
    """Trusted backup pin state is unreadable or a pair is not usable."""


def _check_release(name):
    if not isinstance(name, str):
        raise PinError("invalid release identity for backup pairing")
    try:
        return release_id(f"releases/{name}")
    except InvalidPointer as exc:
        raise PinError("invalid release identity for backup pairing") from exc


def _no_duplicate_keys(items):
    value = dict(items)
    if len(value) != len(items):
        raise PinError("duplicate rollback pin field")
    return value


def _validate_archive_identity(record):
    if not isinstance(record, dict) or set(record) != {"version", "archive", "dev", "inode", "bytes", "digest"}:
        raise PinError("invalid rollback pin fields")
    if (type(record["version"]) is not int or record["version"] != 1
            or not archive.valid_archive_name(record["archive"])
            or any(type(record[key]) is not int or not 0 <= record[key] <= 2**64 - 1
                   for key in ("dev", "inode", "bytes"))
            or not isinstance(record["digest"], str) or not _DIGEST.fullmatch(record["digest"])):
        raise PinError("invalid rollback pin values")


class BackupPins:
    """Trusted records under the ops directory, separate from the backup files.

    The runtime controller must serialize registration, archive replacement,
    prune and deletion using the shared backup lock. The user-visible archive
    name remains protected even when its content no longer matches a pin.
    """

    def __init__(self, ops_dir, backup_dir, *, owner_uid=0):
        self.ops = Path(ops_dir)
        self.backups = Path(backup_dir)
        self.owner_uid = owner_uid

    def _trusted_directory(self, fd):
        info = os.fstat(fd)
        if info.st_uid != self.owner_uid or info.st_mode & 0o022:
            raise PinError("rollback pin storage is not trusted")

    @contextmanager
    def _store(self, *, create=False):
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        try:
            ops = os.open(self.ops, flags)
            try:
                self._trusted_directory(ops)
                if create:
                    try:
                        os.mkdir("rollback-pins", 0o700, dir_fd=ops)
                    except FileExistsError:
                        pass
                    os.fsync(ops)
                try:
                    fd = os.open("rollback-pins", flags, dir_fd=ops)
                except FileNotFoundError:
                    yield None
                    return
                try:
                    self._trusted_directory(fd)
                    yield fd
                finally:
                    os.close(fd)
            finally:
                os.close(ops)
        except OSError as exc:
            raise PinError("rollback pin storage is unavailable") from exc

    def _read(self, fd, name):
        release = _check_release(name.removesuffix(".json"))
        if name != f"{release}.json":
            raise PinError("unknown record in rollback pin storage")
        file_fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        with os.fdopen(file_fd, "rb") as stream:
            meta = os.fstat(stream.fileno())
            if (not stat.S_ISREG(meta.st_mode) or meta.st_uid != self.owner_uid
                    or meta.st_mode & 0o077 or meta.st_nlink != 1):
                raise PinError("rollback pin is not a trusted regular file")
            raw = stream.read(_LIMIT + 1)
        if len(raw) > _LIMIT:
            raise PinError("rollback pin exceeds size limit")
        try:
            record = json.loads(raw, object_pairs_hook=_no_duplicate_keys)
        except (ValueError, RecursionError) as exc:
            raise PinError("invalid rollback pin JSON") from exc
        if (isinstance(record, dict) and type(record.get("version")) is int and record["version"] == 2):
            if set(record) != {"version", "current", "history"} or not isinstance(record["history"], list):
                raise PinError("invalid rollback pin lineage")
            if not 1 <= len(record["history"]) < _MAX_PINS:
                raise PinError("rollback pin history count is out of bounds")
            lineage = (record["current"], *record["history"])
        else:
            lineage = (record,)  # Existing version-1 pins have no history.
        for item in lineage:
            _validate_archive_identity(item)
        if len({item["archive"] for item in lineage}) != len(lineage):
            raise PinError("duplicate rollback archive in pin history")
        return lineage

    def _lineages(self, fd):
        if fd is None:
            return {}
        result = {}
        count = 0
        with os.scandir(fd) as entries:
            for entry in entries:
                lineage = self._read(fd, entry.name)
                count += len(lineage)
                if count > _MAX_PINS:
                    raise PinError("rollback pin count exceeds its limit")
                result[entry.name.removesuffix(".json")] = lineage
        return result

    def protected_names(self):
        """Return all protected names; invalid pin state is not an empty set."""
        with self._store() as fd:
            return {record["archive"] for lineage in self._lineages(fd).values() for record in lineage}

    def preview_candidates(self):
        """List newest pairs matching name/inode/size, without hashing backups.

        This is discovery only. The preview and apply must both verify bytes;
        a modified same-size archive can never be approved by this method.
        Caller holds the collection lock for a coherent inventory.
        """
        with self._store() as fd:
            result = []
            for release, lineage in self._lineages(fd).items():
                record = lineage[0]
                name = record["archive"]
                try:
                    info = (self.backups / name).lstat()
                except FileNotFoundError:
                    continue
                if (stat.S_ISREG(info.st_mode) and (info.st_dev, info.st_ino, info.st_size)
                        == (record["dev"], record["inode"], record["bytes"])):
                    result.append((release, name))
            return sorted(result, key=lambda entry: entry[1], reverse=True)

    def _identity(self, name, *, validate):
        if not archive.valid_archive_name(name):
            raise PinError("invalid rollback archive name")
        try:
            with os.fdopen(archive.open_archive_fd(self.backups / name), "rb") as stream:
                before = os.fstat(stream.fileno())
                if validate:
                    archive.validate_archive_fileobj(stream, name, max_members=archive.MAX_MEMBERS,
                                                     max_bytes=archive.MAX_UNCOMPRESSED_BYTES)
                    stream.seek(0)
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
                if validate:
                    os.fsync(stream.fileno())
                after = os.fstat(stream.fileno())
            if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                    after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                raise PinError("rollback archive changed while being read")
        except (archive.ArchiveError, OSError) as exc:
            raise PinError("could not read a valid rollback archive") from exc
        return {"version": 1, "archive": name, "dev": before.st_dev,
                "inode": before.st_ino, "bytes": before.st_size, "digest": digest}

    def pin(self, release, name):
        """Register an initial pair; never replace an existing one."""
        self._pin(release, name, departing=False)

    def pin_departure(self, release, name):
        """Publish the newest stopped-world backup for a verified active release.

        The release controller holds lifecycle then collection ownership and
        has verified the active pointer and stop. A previous departure (e.g.
        before a rollback returned to this release) retains its protection,
        but only this newly captured world is eligible for the next rollback.
        """
        self._pin(release, name, departing=True)

    def _pin(self, release, name, *, departing):
        filename = f"{_check_release(release)}.json"
        record = self._identity(name, validate=True)
        with self._store(create=True) as directory:
            lineages = self._lineages(directory)
            if sum(map(len, lineages.values())) >= _MAX_PINS:
                raise PinError("rollback pin capacity exhausted")
            lineage = lineages.get(release, ())
            if lineage and not departing:
                raise PinError("release already has a rollback pin")
            if any(item["archive"] == name for item in lineage):
                raise PinError("departing release requires a fresh backup name")
            if lineage:
                record = {"version": 2, "current": record, "history": lineage}
            raw = json.dumps(record, sort_keys=True).encode("ascii") + b"\n"
            if len(raw) > _LIMIT:
                raise PinError("rollback pin exceeds size limit")
            archive_dir = os.open(self.backups, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                os.fsync(archive_dir)
            finally:
                os.close(archive_dir)
            temporary = f".pending-{uuid.uuid4().hex}"
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
            try:
                with os.fdopen(fd, "wb") as stream:
                    stream.write(raw)
                    stream.flush()
                    os.fsync(stream.fileno())
                if lineage:
                    # Keep old protection and the new selection in one atomic record.
                    os.replace(temporary, filename, src_dir_fd=directory, dst_dir_fd=directory)
                else:
                    os.link(temporary, filename, src_dir_fd=directory, dst_dir_fd=directory,
                            follow_symlinks=False)
            except FileExistsError as exc:
                raise PinError("release already has a rollback pin") from exc
            finally:
                try:
                    os.unlink(temporary, dir_fd=directory)
                except FileNotFoundError:
                    pass  # os.replace consumed the temporary entry.
            os.fsync(directory)

    def verify(self, release):
        """Check current eligibility and return the named archive."""
        return self.verified_pair(release)[0]

    def verified_pair(self, release):
        """Return the eligible archive and its trusted pin's digest.

        The rollback executor must revalidate the trusted copy it will restore;
        archives remain writable by the game account in the existing layout.
        """
        filename = f"{_check_release(release)}.json"
        with self._store() as directory:
            if directory is None:
                raise PinError("release has no rollback pin")
            record = self._read(directory, filename)[0]
            if self._identity(record["archive"], validate=False) != record:
                raise PinError("rollback archive no longer matches its pin")
        return self.backups / record["archive"], record["digest"]
