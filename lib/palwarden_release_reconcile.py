# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Inspect a fenced release switch, or finalize a verified binary-only publication."""

import argparse
import json
import os
from pathlib import Path
import re
import sys

import palwarden_lifecycle as lifecycle
from palwarden_boot_maintenance import MaintenanceError, require_maintenance
from palwarden_release_journal import Journal, JournalError
from palwarden_release_migration import MigrationError, verify_selected
from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_steam_install import InstallError


class ReconcileError(RuntimeError):
    """A release journal cannot safely be finalized."""


_UNVERIFIED = (OSError, InvalidPointer, InstallError, MigrationError, UnicodeError)


def _inspect(root, pending):
    if pending.archive is not None:
        return "paired_requires_review"
    try:
        with open_current(root) as (release, fd):
            if release != pending.target:
                return "publication_not_proven"
            try:
                verify_selected(root, release, fd)
            except _UNVERIFIED:
                return "target_unverified"
    except InvalidPointer:
        return "publication_not_proven"
    return "target_verified"


def _complete(root, journal, pending):
    """Commit an already visible target; do not publish or switch a pointer."""
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    root_fd = os.open(root, flags)
    try:
        store_fd = os.open("releases", flags, dir_fd=root_fd)
        try:
            with open_current(root) as (release, selected):
                if release != pending.target:
                    raise ReconcileError("selected release changed during reconciliation")
                verify_selected(root, release, selected)
                os.fsync(selected)
                os.fsync(store_fd)
                os.fsync(root_fd)
                require_maintenance()
                with open_current(root) as (actual, observed):
                    if actual != release or not os.path.samestat(os.fstat(selected), os.fstat(observed)):
                        raise ReconcileError("selected release changed during reconciliation")
                    journal.complete(pending)
        finally:
            os.close(store_fd)
    finally:
        os.close(root_fd)


def reconcile(root, journal, *, accept=None):
    """Read pending state or accept its exact published binary target.

    Boot maintenance proves the game remains fenced. No branch switches a
    release or touches saves. Lifecycle unsafe is deliberately left to the
    independent operator acknowledgement procedure.
    """
    try:
        require_maintenance()
        lock = lifecycle.acquire(timeout=0)
        try:
            require_maintenance()
            pending = journal.read()
            if pending is None:
                if accept is not None:
                    raise ReconcileError("no pending release transaction")
                return {"status": "clear"}
            if accept is not None and pending.transaction_id != accept:
                raise ReconcileError("release transaction changed since inspection")
            status = _inspect(root, pending)
            if accept is not None:
                if status != "target_verified":
                    raise ReconcileError(f"cannot reconcile this release transaction: {status}")
                _complete(root, journal, pending)
                status = "completed"
            return {"status": status, "transaction_id": pending.transaction_id,
                    "previous": pending.previous, "target": pending.target,
                    "paired_archive": pending.archive}
        finally:
            lifecycle.release(lock)
    except (*_UNVERIFIED, JournalError, MaintenanceError, lifecycle.LifecycleError) as exc:
        raise ReconcileError(f"release reconciliation refused: {exc}") from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--inspect", action="store_true")
    mode.add_argument("--accept", metavar="TRANSACTION_ID")
    args = parser.parse_args()
    if args.accept is not None and not re.fullmatch(r"[0-9a-f]{32}", args.accept):
        parser.error("--accept requires the exact transaction ID shown by --inspect")
    if (os.geteuid() != 0 or os.environ.get("PALWARDEN_CONTAINER") != "1"
            or os.environ.get("PALWARDEN_MODE") != "embedded"):
        print("palwarden: release reconciliation requires root inside the embedded container", file=sys.stderr)
        return 65
    root = Path(os.environ.get("PALWORLD_INSTALL_DIR", "/opt/palworld/server"))
    ops = Path(os.environ.get("PALWARDEN_OPS_FILE", "/etc/palworld/palwarden.env")).parent
    try:
        result = reconcile(root, Journal(ops), accept=args.accept)
    except ReconcileError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
