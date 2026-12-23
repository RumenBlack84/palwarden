# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Steam-account worker for an initial managed Palworld release."""

import argparse
import json
import os
import shutil
import stat
import sys
import tempfile
from pathlib import Path

from palwarden_legacy_seed import seed_legacy
from palwarden_release_staging import StagingError, stage_install
from palwarden_steam_install import positive_build


_BOOT_RESERVE = 1024 ** 3
_MIN_DOWNLOAD_HEADROOM = 6 * 1024 ** 3


def _require_owned_store(store):
    mode = store.lstat()
    if (not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.geteuid()
            or mode.st_mode & 0o022):
        raise StagingError("initial release store must be a trusted game-owned directory")


def _require_empty_store(store):
    _require_owned_store(store)
    if next(store.iterdir(), None) is not None:
        raise StagingError("initial release store is not empty; inspect the retained attempt")


def _prepare_steamclient(directory):
    library = directory / "linux64/steamclient.so"
    parent = directory / "linux64"
    if not os.path.lexists(parent):
        return
    if not stat.S_ISDIR(parent.lstat().st_mode):
        raise StagingError("staged Steam library directory is not a real directory")
    try:
        fd = os.open(library, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return
    dest = directory / "Pal/Binaries/Linux"
    with os.fdopen(fd, "rb") as source:
        if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            raise StagingError("staged Steam library is not a regular file")
        with tempfile.NamedTemporaryFile(dir=dest, prefix=".steamclient-", delete=False) as output:
            temporary = Path(output.name)
            try:
                shutil.copyfileobj(source, output)
                output.flush()
                os.fchmod(output.fileno(), 0o644)
                temporary.replace(dest / "steamclient.so")
            finally:
                temporary.unlink(missing_ok=True)


def prepare_boot_stage(root, *, steamcmd, allow_download, expected=None, reserve_bytes=_BOOT_RESERVE):
    """Seed the legacy build or perform one bounded clean download if allowed."""
    root = Path(root).absolute()
    store = root / "releases"
    if reserve_bytes < 0 or (expected is not None and not positive_build(expected)):
        raise StagingError("invalid expected build or storage reserve")
    try:
        if not stat.S_ISDIR(root.lstat().st_mode):
            raise StagingError("legacy gamefiles must be a real directory")
        store.mkdir(mode=0o750, exist_ok=True)
        _require_empty_store(store)
        try:
            staged = seed_legacy(root, store, expected=expected if allow_download else None,
                                 reserve_bytes=reserve_bytes)
        except StagingError as exc:
            if not allow_download:
                raise StagingError("legacy install could not be staged and downloads are disabled") from exc
            if expected is None:
                raise StagingError("a verified public target build is required for a clean install") from exc
            _require_empty_store(store)
            if reserve_bytes and shutil.disk_usage(store).free < reserve_bytes + _MIN_DOWNLOAD_HEADROOM:
                raise StagingError("insufficient free space to attempt a clean install") from exc
            staged = stage_install(store, steamcmd, expected=expected)
        _prepare_steamclient(staged.path)
        return staged
    except OSError as exc:
        raise StagingError("could not prepare the initial release stage") from exc


def prepare_managed_stage(root, *, steamcmd, expected):
    store = Path(root).absolute() / "releases"
    try:
        _require_owned_store(store)
        if shutil.disk_usage(store).free < _BOOT_RESERVE + _MIN_DOWNLOAD_HEADROOM:
            raise StagingError("insufficient free space to stage the managed update")
        staged = stage_install(store, steamcmd, expected=expected)
        _prepare_steamclient(staged.path)
        return staged
    except OSError as exc:
        raise StagingError("could not prepare the managed update stage") from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--steamcmd", required=True)
    parser.add_argument("--allow-download", action="store_true")
    parser.add_argument("--managed", action="store_true")
    parser.add_argument("--expected")
    args = parser.parse_args()
    if os.geteuid() == 0:
        print("palwarden: initial release staging must run as the game account", file=sys.stderr)
        return 65
    try:
        if args.managed:
            stage = prepare_managed_stage(args.root, steamcmd=[args.steamcmd], expected=args.expected)
        else:
            stage = prepare_boot_stage(args.root, steamcmd=[args.steamcmd],
                                       allow_download=args.allow_download, expected=args.expected)
    except StagingError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    print(json.dumps({"path": str(stage.path), "build": stage.build}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
