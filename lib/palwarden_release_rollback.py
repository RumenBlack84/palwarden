# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Apply a retained release and its exact pinned world as a stopped-game pair."""

import hashlib
import json
import os
import re
import subprocess
import uuid
from contextlib import contextmanager
from pathlib import Path

import palwarden_lifecycle as lifecycle
import palwarden_wake as wake
from palwarden_backup_lock import BackupLockError, backup_collection_lock
from palwarden_backup_pins import PinError
from palwarden_release_activation import ActivationError, publish_pending
from palwarden_release_journal import JournalError, PendingRelease, require_clear
from palwarden_release_migration import MigrationError, verify_selected, verify_selected_saves
from palwarden_release_pointer import InvalidPointer, open_current, open_release
from palwarden_steam_install import InstallError
from palwarden_supervised import Refused, start, stop

_CONFIRM_WINDOW = 300
_CONFIRM = re.compile(r"([1-9][0-9]{0,11})\.([a-f0-9]{64})")
_NOTICE = "Palworld is rolling back to an earlier release and its matching save."
_PAIR_ERRORS = (BackupLockError, JournalError, InvalidPointer, PinError, InstallError, MigrationError,
                Refused, ActivationError, OSError, subprocess.SubprocessError,
                lifecycle.LifecycleError, wake.WakeFenceError)


class RollbackError(RuntimeError):
    """The paired operation could not safely complete."""


def restore_pair(root, sbin, archive, digest):
    """Run the stopped-only restore worker under the caller's lifecycle lock.

    Called with the collection lock held. The child has no authority to
    change the active pointer or start the game.
    """
    kind, fd = lifecycle.ownership_from_env()
    if kind != "borrowed":
        raise RollbackError("paired restore requires an owned lifecycle lock")
    saved = Path(root) / "Pal/Saved"
    subprocess.run([str(Path(sbin) / "palworld-restore"), "--restore", archive.name,
                    "--paired-digest", digest], check=True, timeout=1800, pass_fds=(fd,),
                   env={**os.environ, **lifecycle.ownership_env(fd),
                        "PALWORLD_INSTALL_DIR": str(root), "PALWORLD_SAVED_DIR": str(saved),
                        "PALWARDEN_SBIN_DIR": str(sbin),
                        "PALWARDEN_SAVE_BACKUP_DIR": str(archive.parent)})
    # Saved can be a separate filesystem. Cross-mount restore may also have
    # put recovery copies beside it, on the gamefiles filesystem.
    subprocess.run(["sync", "-f", "--", str(saved), str(saved.parent)], check=True, timeout=1800)


@contextmanager
def _selected_pair(root, pins, target, previous=None):
    with open_current(root) as (active, active_fd):
        if (previous is not None and active != previous) or active == target:
            raise RollbackError("rollback predecessor changed or already matches target")
        verify_selected_saves(root, active_fd)
        with open_release(root, target) as (_, target_fd):
            verify_selected(root, target, target_fd)
            archive, digest = pins.verified_pair(target)
            yield active, active_fd, target_fd, archive, digest


def _rollback(root, journal, pins, previous, target, is_stopped, restore_world, *, before=None):
    """Commit only a verified release/save pair; never start the server here.

    The caller owns lifecycle admission and supervised stop/readiness. The
    collection lock stays held from pin validation through the durable commit.
    If either half becomes uncertain, the persistent journal fences launch.
    """
    if lifecycle.ownership_from_env()[0] != "borrowed":
        raise RollbackError("rollback requires an owned lifecycle lock")
    root = Path(root).absolute()
    try:
        with backup_collection_lock():
            require_clear(journal)
            if before is None and not is_stopped():
                raise RollbackError("rollback requires a confirmed stopped game")
            with _selected_pair(root, pins, target, previous) as pair:
                active, active_fd, target_fd, archive, digest = pair
                if before is not None:
                    before(pair)
                    if not is_stopped():
                        raise RollbackError("rollback requires a confirmed stopped game")
                    with open_current(root) as (actual, candidate_fd):
                        if actual != active or not os.path.samestat(os.fstat(active_fd), os.fstat(candidate_fd)):
                            raise RollbackError("rollback predecessor changed during shutdown")
                        verify_selected_saves(root, candidate_fd)
                    with open_release(root, target) as (_, candidate_fd):
                        if not os.path.samestat(os.fstat(target_fd), os.fstat(candidate_fd)):
                            raise RollbackError("rollback target changed during shutdown")
                        verify_selected(root, target, candidate_fd)
                pending = PendingRelease(uuid.uuid4().hex, active, target, archive.name, digest)
                journal.begin(pending)
                restore_world(archive, digest)
                if not is_stopped():
                    raise RollbackError("game is no longer confirmed stopped; release journal retained")
                with open_release(root, target) as (_, candidate_fd):
                    if not os.path.samestat(os.fstat(target_fd), os.fstat(candidate_fd)):
                        raise RollbackError("rollback target was replaced; release journal retained")
                    verify_selected(root, target, candidate_fd)
                publish_pending(root, journal, pending)
                with open_current(root) as (actual, selected_fd):
                    if actual != target or not os.path.samestat(os.fstat(target_fd), os.fstat(selected_fd)):
                        raise RollbackError("rollback did not select the verified target; release journal retained")
                    verify_selected(root, actual, selected_fd)
                journal.complete(pending)
    except _PAIR_ERRORS as exc:
        raise RollbackError(f"paired rollback refused: {exc}") from exc
    return target


def rollback_stopped(root, journal, pins, previous, target, is_stopped, restore_world):
    return _rollback(root, journal, pins, previous, target, is_stopped, restore_world)


def _idle_generation():
    state = lifecycle.read_state()
    if state['status'] != 'idle' or not state['generation']:
        raise RollbackError("rollback requires an idle lifecycle; inspect pending maintenance")
    return state['generation']


def _pair_confirmation(pair, target, generation, deadline):
    """Root CLI stale-preview guard, not a credential or WebUI token."""
    active, active_fd, target_fd, archive, digest = pair
    inodes = [(st.st_dev, st.st_ino) for st in map(os.fstat, (active_fd, target_fd))]
    binding = ["palwarden-cli-rollback-v1", wake.read_boot_id(), generation, deadline,
               active, target, inodes, archive.name, digest]
    return f"{deadline}.{hashlib.sha256(json.dumps(binding).encode()).hexdigest()}"


def preview_rollback(root, journal, pins, target):
    """Return the pair and short-lived root CLI confirmation under ownership."""
    if lifecycle.ownership_from_env()[0] != "borrowed":
        raise RollbackError("rollback preview requires an owned lifecycle lock")
    try:
        with backup_collection_lock():
            require_clear(journal)
            generation = _idle_generation()
            with _selected_pair(Path(root).absolute(), pins, target) as pair:
                active, _, _, archive, _ = pair
                deadline = wake.read_boottime_ns() // 1_000_000_000 + _CONFIRM_WINDOW
                return {"active": active, "target": target, "archive": archive.name,
                        "confirmation": _pair_confirmation(pair, target, generation, deadline)}
    except _PAIR_ERRORS as exc:
        raise RollbackError(f"rollback preview refused: {exc}") from exc


def run_rollback(root, journal, pins, target, confirmation, supervisor, restore_world, *,
                 wait, startup_timeout):
    """Own lifecycle state under the caller's lock through rollback readiness."""
    match = _CONFIRM.fullmatch(confirmation) if isinstance(confirmation, str) else None
    if match is None:
        raise RollbackError("rollback requires a confirmation from a fresh preview")
    deadline = int(match[1])
    begun = False
    was_running = False

    def authorize_then_stop(pair):
        nonlocal begun, was_running
        generation = _idle_generation()
        now = wake.read_boottime_ns() // 1_000_000_000
        if not now < deadline <= now + _CONFIRM_WINDOW:
            raise RollbackError("rollback confirmation expired; run a fresh preview")
        if confirmation != _pair_confirmation(pair, target, generation, deadline):
            raise RollbackError("rollback confirmation is stale; run a fresh preview")
        state = supervisor.state()
        was_running = state.up and state.wanted and state.normally and not state.marked
        if not was_running and not supervisor.finished():
            raise RollbackError("game is neither normally running nor confirmed asleep")
        if not lifecycle.begin_transaction("restore"):
            raise RollbackError("lifecycle state no longer permits rollback")
        begun = True
        if was_running:
            stop(supervisor, max(1, wait), _NOTICE, 120)

    try:
        _rollback(root, journal, pins, None, target, supervisor.finished, restore_world,
                  before=authorize_then_stop)
        if was_running:
            try:
                readiness = start(supervisor, startup_timeout, root=root)
                if "REST API healthy" not in readiness:
                    raise Refused("authenticated REST readiness was not confirmed")
            except Refused as exc:
                try:
                    stop(supervisor, 1, "Stopping after an unverified Palworld rollback.", 120)
                except Refused as stop_error:
                    raise RollbackError("rollback readiness failed and stop was not confirmed") from stop_error
                raise RollbackError("rollback did not pass authenticated readiness and was stopped") from exc
            result = f"Rolled back to {target}; {readiness}"
        else:
            result = f"Rolled back to {target}; game remains asleep."
        lifecycle.write_state("idle")
        return result
    except BaseException:
        if begun:
            lifecycle.write_state("unsafe", operation="restore")
        raise
