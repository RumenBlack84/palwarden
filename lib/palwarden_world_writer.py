# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Trusted local evidence of the managed build that last opened a world."""

from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import stat
import uuid

from palwarden_release_pointer import release_id
from palwarden_wake import WakeFenceError, read_boot_id

_NAME = "world-writer.json"
_MAX_BYTES = 2048
_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class WorldWriterError(RuntimeError):
    """Writer evidence cannot be safely published or trusted."""


def configured_writer(root, saved=None):
    root = Path(root)
    ops = Path(os.environ.get("PALWARDEN_OPS_FILE", "/etc/palworld/palwarden.env")).parent
    return WorldWriter(ops, root / "Pal/Saved" if saved is None else saved,
                       owner_uid=os.geteuid())


def _identity(stat_info):
    return [stat_info.st_dev, stat_info.st_ino]


def _valid_identity(value):
    return (isinstance(value, list) and len(value) == 2
            and all(type(n) is int and n >= 0 for n in value) and value[1] > 0)


def _validate(record):
    keys = {"version", "state", "release", "boot_id", "pid", "started", "mount", "world"}
    if (not isinstance(record, dict) or set(record) != keys or type(record["version"]) is not int
            or record["version"] != 1 or record["state"] not in ("possible", "known")
            or not isinstance(record["release"], str) or not isinstance(record["boot_id"], str)
            or any(type(record[k]) is not int or record[k] <= 0 for k in ("pid", "started"))
            or not _valid_identity(record["mount"])
            or (record["world"] is not None if record["state"] == "possible"
                else not _valid_identity(record["world"]))):
        raise WorldWriterError("world writer record is invalid")
    release_id(f"releases/{record['release']}")
    return record


class WorldWriter:
    """Serialize durable evidence separately from save and executable data.

    The launch caller supplies the pinned release and current process identity.
    The readiness caller must first authenticate the exact supervised process.
    Every world replacement must invalidate evidence before changing saves.
    """

    def __init__(self, ops, saved, *, owner_uid=0):
        self.ops = Path(ops)
        self.saved = Path(saved)
        self.owner_uid = owner_uid

    @contextmanager
    def _locked(self):
        try:
            fd = os.open(self.ops, _DIRECTORY)
            try:
                info = os.fstat(fd)
                if info.st_uid != self.owner_uid or info.st_mode & 0o022:
                    raise WorldWriterError("world writer directory is not trusted")
                fcntl.flock(fd, fcntl.LOCK_EX)
                yield fd
            finally:
                os.close(fd)
        except (OSError, ValueError, WakeFenceError, RecursionError) as exc:
            raise WorldWriterError("world writer evidence could not be read or persisted") from exc

    def _world(self, *, read_world):
        fd = os.open(self.saved, _DIRECTORY)
        try:
            mount = _identity(os.fstat(fd))
            if not read_world:
                return mount, None
            try:
                world_fd = os.open("SaveGames", _DIRECTORY, dir_fd=fd)
            except FileNotFoundError:
                return mount, None
            try:
                return mount, _identity(os.fstat(world_fd))
            finally:
                os.close(world_fd)
        finally:
            os.close(fd)

    def _read(self, directory):
        try:
            fd = os.open(_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        except FileNotFoundError:
            return None
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.owner_uid
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
                raise WorldWriterError("world writer record is not trusted")
            raw = stream.read(_MAX_BYTES + 1)
        if len(raw) > _MAX_BYTES:
            raise WorldWriterError("world writer record is oversized")
        return _validate(json.loads(raw))

    def _write(self, directory, record):
        data = json.dumps(_validate(record), sort_keys=True).encode("ascii")
        temporary = f".world-writer-{uuid.uuid4().hex}"
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                     0o600, dir_fd=directory)
        try:
            with os.fdopen(fd, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, _NAME, src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            try:
                os.unlink(temporary, dir_fd=directory)
            except FileNotFoundError:
                pass

    def possible(self, release, *, pid, started):
        """Fence previous evidence durably before this process may open saves."""
        with self._locked() as directory:
            mount, _ = self._world(read_world=False)
            self._write(directory, {"version": 1, "state": "possible", "release": release,
                                    "boot_id": read_boot_id(), "pid": pid, "started": started,
                                    "mount": mount, "world": None})

    def ready(self, *, pid, started):
        """Confirm only the matching launch and its current mounted world."""
        with self._locked() as directory:
            record = self._read(directory)
            if (record is None or record["boot_id"] != read_boot_id()
                    or (record["pid"], record["started"]) != (pid, started)):
                return False
            mount, world = self._world(read_world=True)
            if record["mount"] != mount or world is None:
                return False
            if record["state"] == "known":
                return record["world"] == world
            self._write(directory, {**record, "state": "known", "world": world})
            return True

    def invalidate(self):
        """Durably discard local writer evidence before replacing any saves."""
        with self._locked() as directory:
            try:
                os.unlink(_NAME, dir_fd=directory)
            except FileNotFoundError:
                pass
            os.fsync(directory)

    def has_record(self):
        """Presence hint only; includes malformed/dangling entries."""
        return os.path.lexists(self.ops / _NAME)

    def known_build(self):
        evidence = self.known_evidence()
        return evidence["release"].split("-", 1)[0] if evidence is not None else None

    def known_evidence(self):
        """Return trusted local evidence only while it still names this world."""
        with self._locked() as directory:
            record = self._read(directory)
            if record is None or record["state"] != "known":
                return None
            mount, world = self._world(read_world=True)
            if (mount, world) != (record["mount"], record["world"]):
                return None
            return record
