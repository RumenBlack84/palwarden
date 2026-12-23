# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Supervisor-independent boot fence; only the root entrypoint writes it."""

import argparse
import os
from pathlib import Path
import stat
import sys

MARKER = Path("/run/palwarden-boot-maintenance")
RECOVERY_ACTIONS = frozenset({"recovery_status", "reinstall_preview", "reinstall_apply"})


def recovery_only():
    """Routing hint from the entrypoint; root must also verify the marker."""
    return bool(os.environ.get("PALWARDEN_BOOT_MAINTENANCE"))


def diagnostics_only():
    return recovery_only() and os.environ.get("PALWARDEN_BOOT_MAINTENANCE") != "1"


def allowed_action(action):
    if diagnostics_only():
        return action == "recovery_status"
    return isinstance(action, str) and action in RECOVERY_ACTIONS


class MaintenanceError(RuntimeError):
    """The runtime's boot maintenance state cannot be trusted."""


def _status(path):
    try:
        parent = path.parent.lstat()
        if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.geteuid() or parent.st_mode & 0o022:
            raise MaintenanceError("boot maintenance directory is not trusted")
        try:
            marker = path.lstat()
        except FileNotFoundError:
            return False
        if (not stat.S_ISREG(marker.st_mode) or marker.st_uid != os.geteuid()
                or stat.S_IMODE(marker.st_mode) != 0o600 or marker.st_nlink != 1 or marker.st_size):
            raise MaintenanceError("boot maintenance marker is not trusted")
        return True
    except OSError as exc:
        raise MaintenanceError("cannot inspect boot maintenance state") from exc


def require_maintenance(path=MARKER):
    if not _status(path):
        raise MaintenanceError("no boot maintenance marker")


def require_normal_boot(path=MARKER):
    if _status(path):
        raise MaintenanceError("game launch refused in read-only boot maintenance")


def mark_maintenance(path=MARKER):
    if not _status(path):
        try:
            os.close(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600))
        except OSError as exc:
            raise MaintenanceError("cannot publish boot maintenance marker") from exc
    require_maintenance(path)


def clear_maintenance(path=MARKER):
    if _status(path):
        try:
            path.unlink()
        except OSError as exc:
            raise MaintenanceError("cannot clear boot maintenance marker") from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("mark", "clear", "allow-launch"))
    args = parser.parse_args()
    if os.geteuid() != 0:
        print("palwarden: boot maintenance checks require root", file=sys.stderr)
        return 65
    try:
        {"mark": mark_maintenance, "clear": clear_maintenance,
         "allow-launch": require_normal_boot}[args.command]()
    except MaintenanceError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    return 0


if __name__ == "__main__":
    sys.exit(main())
