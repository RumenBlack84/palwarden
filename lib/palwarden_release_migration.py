# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Adopt a verified stage as the initial release while preserving legacy saves."""

import os
import re
import stat
import uuid
from pathlib import Path

from palwarden_release_activation import ActivationError, publish_pending
from palwarden_release_journal import JournalError, PendingRelease, require_clear
from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_release_staging import StagedRelease
from palwarden_steam_install import InstallError, build_id, positive_build


_STAGE = re.compile(r"\.stage-[a-z0-9_]{8}")
_SAVE_LINK = "../../../Pal/Saved"


class MigrationError(RuntimeError):
    """Initial managed release migration did not complete safely."""


def _require_real_directory(path):
    if not stat.S_ISDIR(path.lstat().st_mode):
        raise MigrationError("migration requires real gamefiles and save mount directories")


def _sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _sync_stage(path):
    """Check the staged tree shape and sync it before wiring any save alias."""
    def walk_error(exc):
        raise exc

    for _, dirs, files, fd in os.fwalk(path, topdown=False, onerror=walk_error):
        for name in dirs:
            if not stat.S_ISDIR(os.stat(name, dir_fd=fd, follow_symlinks=False).st_mode):
                raise MigrationError("staged payload contains an aliased directory")
        for name in files:
            item = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            try:
                if not stat.S_ISREG(os.fstat(item).st_mode):
                    raise MigrationError("staged payload contains a non-regular file")
                os.fsync(item)
            finally:
                os.close(item)
        os.fsync(fd)


def verify_selected_saves(root, fd):
    """Require the selected release to reference the stable original save tree."""
    directory = Path(f"/proc/self/fd/{fd}")
    _require_real_directory(directory / "Pal")
    _require_real_directory(Path(root) / "Pal")
    _require_real_directory(Path(root) / "Pal/Saved")
    save_link = directory / "Pal/Saved"
    if os.readlink(save_link) != _SAVE_LINK or not save_link.samefile(Path(root) / "Pal/Saved"):
        raise MigrationError("selected release does not point at the original saves")


def verify_selected(root, release, fd):
    """Verify a selected release via its pinned directory, not `current` again."""
    verify_selected_saves(root, fd)
    directory = Path(f"/proc/self/fd/{fd}")
    for relative in ("Pal/Binaries", "Pal/Binaries/Linux", "steamapps"):
        _require_real_directory(directory / relative)
    return build_id(directory, expected=release.split("-", 1)[0])


def migrate_staged(root, journal, stage: StagedRelease):
    """Publish the first managed release; refuse to replace an existing one."""
    return activate_staged(root, journal, stage, previous=None)


def activate_staged(root, journal, stage: StagedRelease, *, previous):
    """Publish a verified stage and finalize the file switch, not game startup.

    The caller must hold the lifecycle lock, establish that no
    game is running, and provide a fresh verified stage under the game account.
    Between the durable journal and pointer publication there is no live save
    mutation. If publication is uncertain, keep the pending record fenced.
    """
    root = Path(root).absolute()
    if not isinstance(stage, StagedRelease) or not positive_build(stage.build):
        raise MigrationError("migration requires a verified stage")
    store = root / "releases"
    if stage.path.parent != store or not _STAGE.fullmatch(stage.path.name):
        raise MigrationError("staged payload is not in the managed release store")
    try:
        require_clear(journal)
        if os.path.lexists(root / "current"):
            with open_current(root) as (active, _):
                if active != previous:
                    raise MigrationError("managed pointer does not match the expected predecessor")
        elif previous is not None:
            raise MigrationError("managed predecessor is missing")
        for directory in (root, store, stage.path, root / "Pal", root / "Pal/Saved"):
            _require_real_directory(directory)
        if os.path.lexists(stage.path / "Pal/Saved"):
            raise MigrationError("staged payload already has a save entry")
        _sync_stage(stage.path)
        build_id(stage.path, expected=stage.build)
        release = f"{stage.build}-{uuid.uuid4().hex[:8]}"
        selected = store / release
        if os.path.lexists(selected):
            raise MigrationError("managed release identifier already exists")
        pending = PendingRelease(uuid.uuid4().hex, previous, release)
        journal.begin(pending)
        (stage.path / "Pal/Saved").symlink_to(_SAVE_LINK)
        _sync_dir(stage.path / "Pal")
        stage.path.rename(selected)
        publish_pending(root, journal, pending)
        with open_current(root) as (actual, fd):
            if actual != release:
                raise MigrationError("published pointer does not identify the verified release")
            verify_selected(root, actual, fd)
        journal.complete(pending)
    except (OSError, InstallError, InvalidPointer, JournalError, ActivationError) as exc:
        raise MigrationError("initial release migration did not complete; inspect the release journal") from exc
    return release
