# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Resolve the managed Palworld active-release pointer without following aliases."""

import os
import re
from contextlib import ExitStack, contextmanager


class InvalidPointer(ValueError):
    """The pointer does not name a release in the managed store."""


_TARGET = re.compile(r"releases/([1-9][0-9]{0,19}-[0-9a-f]{8})")


def release_id(target: str) -> str:
    """Return a canonical identifier; do not normalize an invalid target.

    This checks the symlink text only. Callers must separately verify the
    directory, its ownership and contents, and the lifecycle transaction.
    """
    match = _TARGET.fullmatch(target)
    if match is None:
        raise InvalidPointer("active pointer is not a managed release target")
    return match[1]


@contextmanager
def open_current(root):
    """Yield the selected release ID and an open directory descriptor.

    The caller supplies the trusted mount path. Neither the store nor the
    selected release can itself be a symlink. A caller that subsequently uses
    the descriptor keeps the same directory even if `current` is replaced.
    This is not lifecycle authorization or validation of the release contents.
    """
    with _open_release(root, None) as selected:
        yield selected


@contextmanager
def open_release(root, identifier):
    """Pin a named retained release without following directory aliases."""
    with _open_release(root, release_id(f"releases/{identifier}")) as selected:
        yield selected


@contextmanager
def _open_release(root, identifier):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    with ExitStack() as cleanup:
        def open_directory(name, parent=None):
            fd = os.open(name, flags, dir_fd=parent)
            cleanup.callback(os.close, fd)
            return fd

        try:
            root_fd = open_directory(root)
            if identifier is None:
                identifier = release_id(os.readlink("current", dir_fd=root_fd))
            store_fd = open_directory("releases", root_fd)
            release_fd = open_directory(identifier, store_fd)
        except OSError as exc:
            raise InvalidPointer("managed release directory could not be opened") from exc
        yield identifier, release_fd
