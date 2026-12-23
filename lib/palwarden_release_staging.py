# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Install and verify an isolated Palworld payload without promoting it."""

import math
import os
import stat
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from palwarden_steam_install import APP_ID, InstallError, build_id, positive_build


class StagingError(RuntimeError):
    """SteamCMD did not leave an eligible staged release."""


@dataclass(frozen=True)
class StagedRelease:
    path: Path
    build: str


def _verify_stage_layout(directory, initial):
    current = directory.lstat()
    if not stat.S_ISDIR(current.st_mode) or not os.path.samestat(initial, current):
        raise StagingError("SteamCMD replaced its staging directory")
    for name in ("Pal", "Pal/Binaries", "Pal/Binaries/Linux", "steamapps"):
        if not stat.S_ISDIR((directory / name).lstat().st_mode):
            raise StagingError("staged install has an invalid directory layout")
    # Do not accept an existing directory, dangling link or any other entry
    # there. The activation controller, not the installer, wires the save path.
    try:
        (directory / "Pal/Saved").lstat()
    except FileNotFoundError:
        pass
    else:
        raise StagingError("SteamCMD left an entry at the reserved save path")


def stage_install(parent, steamcmd, *, expected, timeout=3600):
    """Run SteamCMD under the current identity and return the verified payload.

    The caller must provide the trusted staging parent on the gamefiles
    filesystem, drop to the game account, and enforce lifecycle and storage
    admission before calling. No pointer, active install or save path is passed
    to SteamCMD. Keep failed stages for reconciliation rather than deleting
    anything here. This is not a security sandbox for the installer process.
    """
    if not positive_build(expected):
        raise StagingError("expected build must be a positive decimal ID")
    if not math.isfinite(timeout) or timeout <= 0:
        raise StagingError("staging timeout must be positive and finite")
    if isinstance(steamcmd, (str, bytes)) or not steamcmd:
        raise StagingError("SteamCMD must be supplied as a nonempty argument list")
    parent = Path(parent).absolute()
    try:
        if not stat.S_ISDIR(parent.lstat().st_mode):
            raise StagingError("staging parent must be a real directory")
        directory = Path(tempfile.mkdtemp(prefix=".stage-", dir=parent))
        initial = directory.lstat()
        result = subprocess.run(
            [*steamcmd, "+force_install_dir", str(directory), "+login", "anonymous",
             "+app_update", APP_ID, "validate", "+quit"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=timeout, check=False,
        )
        if result.returncode != 0:
            raise StagingError(f"staged SteamCMD install failed (exit {result.returncode})")
        _verify_stage_layout(directory, initial)
        build = build_id(directory, expected=expected, prepare_executables=True)
    except subprocess.TimeoutExpired as exc:
        raise StagingError("staged SteamCMD install timed out") from exc
    except InstallError as exc:
        raise StagingError(str(exc)) from exc
    except (OSError, UnicodeError) as exc:
        raise StagingError("could not create or verify the staged install") from exc
    return StagedRelease(directory, build)
