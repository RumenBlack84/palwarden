# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Bridge the queued admin recovery actions to the locked release controller."""

import hashlib
import os
import subprocess
from pathlib import Path

import palwarden_lifecycle as lifecycle
from palwarden_backup_lock import BackupLockError, backup_collection_lock
from palwarden_backup_pins import PinError
from palwarden_recovery_confirmations import ConfirmationError
from palwarden_release_journal import JournalError, require_clear
from palwarden_release_migration import MigrationError, verify_selected, verify_selected_saves
from palwarden_release_pointer import InvalidPointer, open_current, open_release
from palwarden_release_rollback import preview_rollback, run_rollback
from palwarden_steam_install import InstallError, positive_build


def read_recovery_status(root, journal, pins, *, discover_pairs=True):
    """Report what can be inspected now, without downloading, starting or writing saves."""
    if lifecycle.ownership_from_env()[0] != "borrowed":
        raise ConfirmationError("recovery status requires lifecycle ownership")
    active = None
    install = "unknown"
    try:
        with open_current(root) as (active, fd):
            verify_selected_saves(root, fd)
            install = "repairable"
            verify_selected(root, active, fd)
            install = "verified"
    except (InvalidPointer, InstallError, MigrationError, OSError, UnicodeError):
        pass
    try:
        if journal.read() is not None:
            fence = "journal_pending"
        elif lifecycle.read_state()['status'] == 'idle':
            fence = "clear"
        else:
            fence = "lifecycle_blocked"
    except JournalError:
        fence = "journal_unreadable"
    except lifecycle.LifecycleError:
        fence = "lifecycle_blocked"

    candidates = []
    pin_status = "unavailable"
    if not discover_pairs:
        return {"active": active, "install": install, "fence": fence,
                "candidates": candidates, "pins": pin_status}
    try:
        with backup_collection_lock(nonblocking=True):
            for release, name in pins.preview_candidates():
                if release == active:
                    continue
                try:
                    with open_release(root, release) as (_, fd):
                        verify_selected(root, release, fd)
                except (InvalidPointer, InstallError, MigrationError, OSError, UnicodeError):
                    continue
                candidates.append({"release": release, "archive": name})
            pin_status = "checked"
    except (BackupLockError, PinError):
        pass
    return {"active": active, "install": install, "fence": fence,
            "candidates": candidates, "pins": pin_status}


def _idle_generation():
    if lifecycle.ownership_from_env()[0] != "borrowed":
        raise ConfirmationError("recovery previews require lifecycle ownership")
    state = lifecycle.read_state()
    if state['status'] != 'idle' or not state['generation']:
        raise ConfirmationError("lifecycle state does not permit release recovery")
    return state['generation']


def publish_rollback_preview(root, journal, pins, store, preview_id, target):
    generation = _idle_generation()
    pair = preview_rollback(root, journal, pins, target)
    store.issue(preview_id, "rollback", generation, target, pair['confirmation'])
    # No binding (or anything taken from CLI output) in the job/API payload.
    return {"preview": preview_id, "active": pair['active'], "target": pair['target'],
            "archive": pair['archive']}


def apply_rollback_preview(root, journal, pins, store, preview_id, supervisor, restore, *, wait=300):
    target, confirmation = store.consume(preview_id, "rollback", _idle_generation())
    return run_rollback(root, journal, pins, target, confirmation, supervisor, restore,
                        wait=wait, startup_timeout=180)


def query_public_build(sbin):
    try:
        proc = subprocess.run([str(Path(sbin) / "palworld-update"), "--public-build"],
                              stdout=subprocess.PIPE, text=True, timeout=100, check=True)
        build = proc.stdout.removesuffix("\n")
    except (OSError, subprocess.SubprocessError, UnicodeError) as exc:
        raise ConfirmationError("Steam public build lookup failed") from exc
    if not positive_build(build):
        raise ConfirmationError("Steam did not report a valid public build")
    return build


def _reinstall_identity(root, journal):
    try:
        require_clear(journal)
        with open_current(root) as (active, fd):
            verify_selected_saves(root, fd)
            info = os.fstat(fd)
            return active, info.st_dev, info.st_ino
    except (JournalError, OSError, InvalidPointer, MigrationError) as exc:
        raise ConfirmationError("active release or original save mount cannot be confirmed") from exc


def _reinstall_binding(identity, build):
    if not positive_build(build):
        raise ConfirmationError("Steam did not report a valid public build")
    active, device, inode = identity
    if int(build) < int(active.split('-', 1)[0]):
        raise ConfirmationError("Steam offers an older build; use paired rollback to protect the live world")
    data = f"palwarden-reinstall-v1:{active}:{device}:{inode}:{build}"
    return f"{build}.{hashlib.sha256(data.encode('ascii')).hexdigest()}"


def publish_reinstall_preview(root, journal, store, preview_id, fetch_build):
    generation = _idle_generation()
    identity = _reinstall_identity(root, journal)
    build = fetch_build()
    store.issue(preview_id, "reinstall", generation, identity[0], _reinstall_binding(identity, build))
    return {"preview": preview_id, "active": identity[0], "target_build": build}


def apply_reinstall_preview(root, journal, store, preview_id, fetch_build, install):
    generation = _idle_generation()
    active, binding = store.consume(preview_id, "reinstall", generation)
    expected = binding.split('.', 1)[0]
    identity = _reinstall_identity(root, journal)
    if active != identity[0] or binding != _reinstall_binding(identity, expected):
        raise ConfirmationError("the selected installation changed since preview")
    if fetch_build() != expected:
        raise ConfirmationError("the Steam public build changed since preview")
    begun = False

    def begin_mutation():
        nonlocal begun
        if _idle_generation() != generation or _reinstall_identity(root, journal) != identity:
            raise ConfirmationError("the selected installation changed during staging")
        if not lifecycle.begin_transaction("update"):
            raise ConfirmationError("lifecycle state no longer permits reinstall")
        begun = True

    try:
        message = install(expected, begin_mutation)
        if not begun:
            raise ConfirmationError("reinstall did not publish a maintenance transaction")
        lifecycle.write_state("idle")
        return message
    except BaseException:
        if begun:
            lifecycle.write_state("unsafe", operation="update")
        raise
