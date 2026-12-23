# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Prove a start controller still holds the Linux lifecycle flock."""

from dataclasses import dataclass
import os
from pathlib import Path
import stat

import palwarden_lifecycle as lifecycle


class ControllerLeaseError(RuntimeError):
    """The issuing controller's identity or lock is no longer valid."""


def _read(path, ceiling):
    with path.open("rb") as stream:
        content = stream.read(ceiling + 1)
    if len(content) > ceiling:
        raise ControllerLeaseError("controller process record is oversized")
    return content


def _started(process):
    raw = _read(process / "stat", 4096)
    # Linux stat's second field (comm) is parenthesized and can itself contain
    # spaces or parentheses. The remaining scalar fields follow the last ')'.
    _head, separator, tail = raw.rpartition(b")")
    fields = tail.split()
    if not separator or len(fields) < 20 or fields[0] in {b"Z", b"X", b"x"}:
        raise ControllerLeaseError("controller is no longer live")
    return int(fields[19])  # process starttime is stat field 22


def process_start_time(pid):
    if type(pid) is not int or pid <= 0:
        raise ControllerLeaseError("process identity is invalid")
    try:
        return _started(Path("/proc") / str(pid))
    except (OSError, ValueError) as exc:
        raise ControllerLeaseError("process start identity is unavailable") from exc


@dataclass(frozen=True)
class ControllerLease:
    pid: int
    started: int
    fd: int

    @classmethod
    def capture(cls):
        """Inspect the issuing descriptor without acquiring a lock as a side effect."""
        try:
            fd = int(os.environ[lifecycle.FD_ENV])
            pid = os.getpid()
            result = cls(pid, _started(Path("/proc/self")), fd)
        except (KeyError, ValueError, OSError) as exc:
            raise ControllerLeaseError("controller lifecycle identity is unavailable") from exc
        result.require_live()
        return result

    def require_live(self):
        if any(type(value) is not int for value in (self.pid, self.started, self.fd)):
            raise ControllerLeaseError("controller lifecycle identity is invalid")
        if self.pid <= 0 or self.started <= 0 or self.fd < 0:
            raise ControllerLeaseError("controller lifecycle identity is invalid")
        process = Path("/proc") / str(self.pid)
        lock = Path(lifecycle._lock_path())
        opened = process / "fd" / str(self.fd)
        try:
            if _started(process) != self.started:
                raise ControllerLeaseError("controller PID was replaced")
            expected = lock.lstat()
            found = opened.stat()
            if not stat.S_ISREG(expected.st_mode) or not os.path.samestat(expected, found):
                raise ControllerLeaseError("controller descriptor is not the lifecycle lock")
            record = _read(process / "fdinfo" / str(self.fd), 8192)
            # fdinfo reports flocks for this open file description, including
            # inherited descriptors. The recorded locking PID need not be the
            # issuer: nested controllers deliberately borrow that description.
            for entry in record.splitlines():
                fields = entry.split()
                if len(fields) != 9 or fields[0] != b"lock:" or fields[2:5] != [b"FLOCK", b"ADVISORY", b"WRITE"]:
                    continue
                major, minor, inode = fields[6].split(b":")
                if (int(major, 16), int(minor, 16), int(inode), *fields[7:]) == (
                        os.major(expected.st_dev), os.minor(expected.st_dev), expected.st_ino, b"0", b"EOF"):
                    break
            else:
                raise ControllerLeaseError("controller does not hold the lifecycle flock")
            if _started(process) != self.started or not os.path.samestat(expected, lock.lstat()):
                raise ControllerLeaseError("controller lifecycle identity changed")
        except (OSError, ValueError) as exc:
            raise ControllerLeaseError("controller lifecycle ownership could not be confirmed") from exc
