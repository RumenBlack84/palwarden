# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Fail-closed access to the shared save-backup collection lock."""

import fcntl
import math
import os
import stat
import time
from contextlib import contextmanager
from pathlib import Path


class BackupLockError(RuntimeError):
    """Backup collection access could not be serialized."""


@contextmanager
def backup_collection_lock(*, nonblocking=False):
    path = Path(os.environ.get("PALWARDEN_BACKUP_LOCK", "/run/palworld-backups.lock"))
    try:
        timeout = float(os.environ.get("PALWARDEN_BACKUP_LOCK_WAIT", "1800"))
    except ValueError:
        timeout = 1800
    if not math.isfinite(timeout) or timeout < 0:
        timeout = 1800
    if nonblocking:
        timeout = 0
    fd = None
    try:
        parent = path.parent.lstat()
        if not stat.S_ISDIR(parent.st_mode) or parent.st_uid not in (0, os.geteuid()) or parent.st_mode & 0o022:
            raise BackupLockError("backup lock directory is not trusted")
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
            raise BackupLockError("backup lock is not a trusted regular file")
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError as exc:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise BackupLockError("another backup operation holds the backup lock") from exc
                time.sleep(min(0.1, remaining))
    except BaseException as exc:
        if fd is not None:
            os.close(fd)
        if isinstance(exc, OSError):
            raise BackupLockError("could not acquire the backup lock") from exc
        raise
    try:
        yield
    finally:
        os.close(fd)
