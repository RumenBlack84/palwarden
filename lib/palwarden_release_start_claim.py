# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""One pending start claim in trusted, boot-local runtime storage."""

from contextlib import contextmanager
from dataclasses import asdict, dataclass
import fcntl
import json
import os
from pathlib import Path
import stat
import uuid

from palwarden_wake import WakeFenceError, read_boot_id, read_boottime_ns
from palwarden_release_start_owner import ControllerLease, ControllerLeaseError

_CLAIM = "game-start-claim.json"
_MAX_BYTES = 1024
_LIFETIME_NS = 30_000_000_000


class StartClaimError(RuntimeError):
    """A controller-authorized launch could not be proven."""


@dataclass(frozen=True)
class StartIdentity:
    generation: str
    release: str
    device: int
    inode: int


class StartClaims:
    """File-backed transfer between the locked controller and s6 launcher.

    The caller must separately validate boot maintenance, the release journal
    and the pinned release descriptor. Use a root-owned runtime directory.
    """

    def __init__(self, directory):
        self.directory = Path(directory)

    @contextmanager
    def _locked_directory(self):
        try:
            fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                info = os.fstat(fd)
                if info.st_uid != os.geteuid() or info.st_mode & 0o022:
                    raise StartClaimError("start claim directory is not trusted")
                fcntl.flock(fd, fcntl.LOCK_EX)
                yield fd
            finally:
                os.close(fd)
        except (OSError, WakeFenceError) as exc:
            raise StartClaimError("start claim storage or clock is unavailable") from exc
        except ControllerLeaseError as exc:
            raise StartClaimError("issuing controller no longer holds the lifecycle lock") from exc

    def require_empty(self):
        """Keep an unclaimed controller start from becoming an ordinary start."""
        if self.pending():
            raise StartClaimError("a game start is already pending")

    def pending(self):
        with self._locked_directory() as directory:
            try:
                os.stat(_CLAIM, dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError:
                return False
            return True

    def issue(self, identity):
        """Publish a short-lived claim; never replace an existing one."""
        with self._locked_directory() as directory:
            owner = ControllerLease.capture()
            data = json.dumps({"version": 1, "identity": asdict(identity),
                               "boot_id": read_boot_id(), "issued": read_boottime_ns(),
                               "owner": asdict(owner)}).encode("ascii")
            if len(data) > _MAX_BYTES:
                raise StartClaimError("start claim identity is too large")
            temporary = f".game-start-{uuid.uuid4().hex}"
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            fd = os.open(temporary, flags, 0o600, dir_fd=directory)
            linked = False
            try:
                try:
                    with os.fdopen(fd, "wb") as stream:
                        stream.write(data)
                        stream.flush()
                        os.fsync(stream.fileno())
                    try:
                        os.link(temporary, _CLAIM, src_dir_fd=directory, dst_dir_fd=directory,
                                follow_symlinks=False)
                        linked = True
                    except FileExistsError as exc:
                        raise StartClaimError("a game start is already pending") from exc
                finally:
                    os.unlink(temporary, dir_fd=directory)
                os.fsync(directory)
                owner.require_live()
            except BaseException:
                if linked:
                    os.unlink(_CLAIM, dir_fd=directory)
                raise

    def consume(self, identity):
        """Remove a claim before returning, even if it fails identity or age checks."""
        with self._locked_directory() as directory:
            try:
                info = os.stat(_CLAIM, dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError as exc:
                raise StartClaimError("no pending game start") from exc
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
                raise StartClaimError("game start claim is not trusted")
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(_CLAIM, flags, dir_fd=directory), "rb") as stream:
                raw = stream.read(_MAX_BYTES + 1)
            os.unlink(_CLAIM, dir_fd=directory)
            os.fsync(directory)
            try:
                record = json.loads(raw) if len(raw) <= _MAX_BYTES else None
            except (ValueError, RecursionError) as exc:
                raise StartClaimError("game start claim is invalid") from exc
            if (not isinstance(record, dict) or set(record) != {"version", "identity", "boot_id", "issued", "owner"}
                    or type(record["version"]) is not int or record["version"] != 1
                    or type(record["issued"]) is not int):
                raise StartClaimError("game start claim is invalid")
            if record["identity"] != asdict(identity) or record["boot_id"] != read_boot_id():
                raise StartClaimError("game start claim no longer matches the boot, lifecycle or selected release")
            age = read_boottime_ns() - record["issued"]
            if not 0 <= age < _LIFETIME_NS:
                raise StartClaimError("game start claim expired")
            try:
                owner = ControllerLease(**record["owner"])
            except TypeError as exc:
                raise StartClaimError("game start claim owner is invalid") from exc
            owner.require_live()
            return owner
