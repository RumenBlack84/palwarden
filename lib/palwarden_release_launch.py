# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Launch the selected release under the game account after s6 admission."""

import argparse
import os
import pwd
import sys
from pathlib import Path

from palwarden_release_start_admission import AdmissionError, admit_launch, configured_authorities
from palwarden_release_migration import MigrationError, verify_selected
from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_release_start_owner import ControllerLeaseError, process_start_time
from palwarden_steam_install import InstallError, SERVER_BINARY
from palwarden_world_writer import WorldWriterError, configured_writer


_GAME_ARGS = ("Pal", "-useperfthreads", "-NoAsyncLoadingThread", "-UseMultithreadForDS")


def _exec_game(fd, *, supervised):
    os.fchdir(fd)
    directory = Path.cwd()
    env = os.environ.copy()
    env["LD_LIBRARY_PATH"] = f"{directory / 'linux64'}:{directory / 'Pal/Binaries/Linux'}"
    binary = f"./{SERVER_BINARY}"
    # Drop before executing anything with the game's library search path.
    # Exec preserves the supervised PID and never re-resolves `current`.
    if supervised:
        game = pwd.getpwnam("steam")
        os.initgroups(game.pw_name, game.pw_gid)
        os.setgid(game.pw_gid)
        os.setuid(game.pw_uid)
    os.execve(binary, (binary, *_GAME_ARGS), env)


def _require_root():
    if os.geteuid() != 0:
        raise AdmissionError("supervised launch requires the root admission process")


def _record_possible_writer(root, release):
    pid = os.getpid()
    try:
        configured_writer(root).possible(release, pid=pid, started=process_start_time(pid))
    except (ControllerLeaseError, WorldWriterError) as exc:
        raise AdmissionError("world writer evidence could not be recorded before launch") from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--build", action="store_true", help="verify and print the active build without launching")
    parser.add_argument("--supervised", action="store_true", help="require root lifecycle admission and drop to steam")
    args = parser.parse_args()
    root = args.root.absolute()
    try:
        if not args.build and (args.supervised or os.environ.get("PALWARDEN_CONTAINER") == "1"):
            _require_root()
            with admit_launch(root, *configured_authorities(),
                              before_exec=lambda release: _record_possible_writer(root, release)) as (_, fd):
                _exec_game(fd, supervised=True)
            raise AdmissionError("supervised game exec returned unexpectedly")
        with open_current(root) as (release, fd):
            build = verify_selected(root, release, fd)
            if args.build:
                print(build)
                return 0
            _exec_game(fd, supervised=False)
    except AdmissionError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    except (OSError, KeyError, InvalidPointer, MigrationError, InstallError, UnicodeError):
        print("palwarden: managed release is not safe to launch", file=sys.stderr)
        return 65


if __name__ == "__main__":
    sys.exit(main())
