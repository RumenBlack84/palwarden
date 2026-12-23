# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Publish a gamefiles pointer for an already-journaled release switch."""

import os
import uuid
from contextlib import ExitStack

from palwarden_release_journal import JournalError, PendingRelease
from palwarden_release_pointer import InvalidPointer, release_id


class ActivationError(RuntimeError):
    """Publication did not complete durably; preserve the recovery fence."""


def publish_pending(root, journal, pending: PendingRelease):
    """Switch `current` inside `root` without touching saves or clearing the journal.

    Controller-only primitive: its caller must hold lifecycle ownership, confirm
    the game is stopped, and verify and durably prepare the target payload and
    any paired save operation before invoking it. All pointer writers must use
    that same lock, including bootstrap. The journal stays pending even on
    success; changing the pointer does not by itself authorize game execution.
    """
    if not isinstance(pending, PendingRelease):
        raise ActivationError("a validated pending release transaction is required")
    try:
        if journal.read() != pending:
            raise ActivationError("release journal does not match the requested switch")
    except JournalError as exc:
        raise ActivationError("release journal is unavailable") from exc

    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    with ExitStack() as cleanup:
        def open_directory(name, parent=None):
            fd = os.open(name, flags, dir_fd=parent)
            cleanup.callback(os.close, fd)
            return fd

        try:
            root_fd = open_directory(root)
            try:
                current = release_id(os.readlink("current", dir_fd=root_fd))
            except FileNotFoundError:
                current = None
            if current != pending.previous:
                raise ActivationError("active pointer does not match the journal predecessor")
            store_fd = open_directory("releases", root_fd)
            open_directory(pending.target, store_fd)
            os.fsync(store_fd)
            temporary = f".current-{uuid.uuid4().hex}"
            os.symlink(f"releases/{pending.target}", temporary, dir_fd=root_fd)
            try:
                os.replace(temporary, "current", src_dir_fd=root_fd, dst_dir_fd=root_fd)
            except OSError:
                os.unlink(temporary, dir_fd=root_fd)
                raise
            os.fsync(root_fd)
        except (OSError, InvalidPointer) as exc:
            raise ActivationError("release pointer publication could not be verified; journal retained") from exc
