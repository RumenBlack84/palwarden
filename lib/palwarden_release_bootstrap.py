# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Orchestrate first release adoption before the embedded game is supervised."""

import argparse
import json
import os
import pwd
import stat
import subprocess
import sys
from pathlib import Path

import palwarden_lifecycle as lifecycle
from palwarden_release_journal import Journal, JournalError, require_clear
from palwarden_release_migration import MigrationError, migrate_staged, verify_selected
from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_release_staging import StagedRelease, StagingError
from palwarden_steam_install import InstallError


class BootstrapError(RuntimeError):
    """A verified managed release could not be selected for boot."""


def bootstrap_release(root, journal, prepare_stage, *, lock_timeout=5.0):
    """Verify the current release or migrate once with the lifecycle lock held.

    Call only before handing off to the service supervisor, with the game
    known stopped and lifecycle state initialized. The injected stage producer
    owns its game-UID and space admission policy; it is never called for an
    existing pointer or an unresolved transaction. This never starts the game.
    """
    root = Path(root).absolute()
    try:
        lock = lifecycle.acquire(timeout=lock_timeout)
        try:
            require_clear(journal)
            if lifecycle.read_state()["status"] != "idle":
                raise BootstrapError("embedded bootstrap requires an idle lifecycle state")
            if not os.path.lexists(root / "current"):
                stage = prepare_stage(root, root / "releases")
                migrate_staged(root, journal, stage)
            with open_current(root) as (release, fd):
                return verify_selected(root, release, fd)
        finally:
            lifecycle.release(lock)
    except (lifecycle.LifecycleError, JournalError, MigrationError, InvalidPointer,
            StagingError, InstallError, OSError, UnicodeError) as exc:
        raise BootstrapError(f"embedded release bootstrap refused: {exc}") from exc


def _steam_stage_worker(root, *, steamcmd, allow_download, expected, managed=False):
    argv = ["/command/s6-setuidgid", "steam", sys.executable, "-m",
            "palwarden_release_stage_worker", str(root), "--steamcmd", steamcmd]
    if allow_download:
        argv.append("--allow-download")
    if managed:
        argv.append("--managed")
    if expected is not None:
        argv.extend(("--expected", expected))
    try:
        proc = subprocess.run(argv, env={**os.environ, "HOME": "/home/steam"},
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              text=True, check=True)
        if len(proc.stdout) > 4096:
            raise ValueError("oversized worker receipt")
        record = json.loads(proc.stdout)
        if not isinstance(record, dict) or set(record) != {"path", "build"}:
            raise ValueError("invalid worker receipt")
        return StagedRelease(Path(record["path"]), record["build"])
    except (OSError, subprocess.CalledProcessError, TypeError, ValueError) as exc:
        raise StagingError("Steam-account release staging did not return a usable result") from exc


def _prepare_boot_mounts(root):
    """Prepare only the existing legacy mount points, never their descendants."""
    steam = pwd.getpwnam("steam")
    for directory in (root, root / "Pal", root / "Pal/Saved"):
        if directory != root:
            directory.mkdir(mode=0o750, exist_ok=True)
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode):
            raise BootstrapError("gamefiles or saves mount path is not a real directory")
        if (info.st_uid, info.st_gid) != (steam.pw_uid, steam.pw_gid):
            os.chown(directory, steam.pw_uid, steam.pw_gid, follow_symlinks=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--prepare", action="store_true", help="stage if no managed release exists")
    parser.add_argument("--allow-download", action="store_true")
    parser.add_argument("--steamcmd", default="/home/steam/steamcmd/steamcmd.sh")
    parser.add_argument("--expected")
    args = parser.parse_args()
    ops_file = os.environ.get("PALWARDEN_OPS_FILE", "/etc/palworld/palwarden.env")

    def stage(root, _store):
        if not args.prepare:
            raise BootstrapError("managed pointer disappeared during bootstrap")
        _prepare_boot_mounts(root)
        return _steam_stage_worker(root, steamcmd=args.steamcmd, allow_download=args.allow_download,
                                   expected=args.expected)

    try:
        print(bootstrap_release(args.root, Journal(Path(ops_file).parent), stage))
    except BootstrapError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    return 0


if __name__ == "__main__":
    sys.exit(main())
