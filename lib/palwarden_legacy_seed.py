# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Seed a staged release from the allowlisted parts of a stopped legacy install."""

import os
import shutil
import stat
import tempfile
from contextlib import closing, contextmanager
from pathlib import Path

from palwarden_release_staging import StagedRelease, StagingError
from palwarden_steam_install import APP_ID, MANIFEST_LIMIT, InstallError, app_state, build_id, positive_build


_MANIFEST = f"steamapps/appmanifest_{APP_ID}.acf"
_REQUIRED = (_MANIFEST, "PalServer.sh", "Pal/Binaries")
_OPTIONAL = (
    "DefaultPalWorldSettings.ini", "Engine", "linux64", "libsteamwebrtc.so", "steamclient.so",
    "Manifest_DebugFiles_Linux.txt", "Manifest_NonUFSFiles_Linux.txt", "Manifest_UFSFiles_Linux.txt",
    "Pal/.sentry-native", "Pal/Content", "Pal/Intermediate", "Pal/Plugins",
)


@contextmanager
def _open(name, flags, parent=None):
    fd = os.open(name, flags | os.O_NOFOLLOW, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def _mount_id(fd):
    with open(f"/proc/self/fdinfo/{fd}", encoding="ascii") as info:
        for line in info:
            if line.startswith("mnt_id:"):
                return int(line.split(":", 1)[1])
    raise StagingError("cannot determine legacy payload mount identity")


def _kind(fd, mount):
    info = os.fstat(fd)
    if not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
        raise StagingError("legacy payload contains links or special files")
    if _mount_id(fd) != mount:
        raise StagingError("legacy payload crosses a mount boundary")
    return info


def _walk_entry(parent, parts, path, mount):
    """Yield regular files as pinned descriptors; never dereference a link."""
    with _open(parts[0], os.O_PATH, parent) as entry:
        info = _kind(entry, mount)
        if len(parts) > 1:
            if not stat.S_ISDIR(info.st_mode):
                raise StagingError("legacy payload parent is not a directory")
            yield from _walk_entry(entry, parts[1:], path / parts[0], mount)
        elif stat.S_ISREG(info.st_mode):
            yield path / parts[0], entry, info
        else:
            # Open the already checked inode, not the mutable name in the parent.
            with os.scandir(f"/proc/self/fd/{entry}") as children:
                for child in children:
                    yield from _walk_entry(entry, (child.name,), path / parts[0], mount)


def _payload(root, mount):
    for name in _REQUIRED:
        yield from _walk_entry(root, tuple(name.split("/")), Path(), mount)
    for name in _OPTIONAL:
        yield from _optional(root, name, mount)


def _optional(root, name, mount):
    entries = _walk_entry(root, tuple(name.split("/")), Path(), mount)
    try:
        first = next(entries)
    except (StopIteration, FileNotFoundError):
        return
    yield first
    yield from entries


def _installed_build(root, mount):
    with closing(_walk_entry(root, tuple(_MANIFEST.split("/")), Path(), mount)) as entries:
        # Opening the checked descriptor keeps this read on the trusted mount.
        name, fd, info = next(entries)
        if name != Path(_MANIFEST) or info.st_size > MANIFEST_LIMIT:
            raise StagingError("legacy Steam app manifest is not a bounded regular file")
        with open(f"/proc/self/fd/{fd}", "rb") as manifest:
            raw = manifest.read(MANIFEST_LIMIT + 1)
    if len(raw) > MANIFEST_LIMIT:
        raise StagingError("legacy Steam app manifest exceeds size limit")
    fields = app_state(raw.decode("utf-8-sig"))
    build = fields.get("buildid")
    if fields.get("appid") != APP_ID or fields.get("stateflags") != "4" or not positive_build(build):
        raise StagingError("legacy Steam manifest does not report a complete Palworld install")
    return build


def seed_legacy(source, stage_parent, *, reserve_bytes=0, expected=None):
    """Copy known game files into an isolated stage; leave the old tree intact.

    The stopped-game caller owns lifecycle admission and invokes this as Steam.
    The staging parent must be the real `releases` directory in the original
    gamefiles mount. The nested saves directory is not in the copy allowlist.
    """
    source = Path(source).absolute()
    stage_parent = Path(stage_parent).absolute()
    if stage_parent != source / "releases" or reserve_bytes < 0:
        raise StagingError("invalid legacy stage parent or space reserve")
    flags = os.O_RDONLY | os.O_DIRECTORY
    try:
        with _open(source, flags) as root, _open("releases", flags, root) as stage_root:
            mount = _mount_id(root)
            if _mount_id(stage_root) != mount:
                raise StagingError("staging and legacy gamefiles must use the same mount")
            build = _installed_build(root, mount)
            if expected is not None and build != expected:
                raise StagingError("legacy build does not match the requested build")
            space = os.fstatvfs(stage_root)
            block = space.f_frsize or space.f_bsize
            needed = sum(max(1, (info.st_size + block - 1) // block) * block
                         for _, _, info in _payload(root, mount))
            if space.f_bavail * block < needed + reserve_bytes:
                raise StagingError("not enough free space to stage the legacy gamefiles")
            directory = Path(tempfile.mkdtemp(prefix=".stage-", dir=stage_parent))
            for name, fd, info in _payload(root, mount):
                target = directory / name
                target.parent.mkdir(parents=True, exist_ok=True)
                with open(f"/proc/self/fd/{fd}", "rb") as src, target.open("xb") as dst:
                    shutil.copyfileobj(src, dst)
                    os.fchmod(dst.fileno(), stat.S_IMODE(info.st_mode) & 0o777)
            build_id(directory, expected=build)
    except (OSError, InstallError, UnicodeError, StopIteration) as exc:
        raise StagingError("could not safely seed the legacy gamefiles") from exc
    return StagedRelease(directory, build)
