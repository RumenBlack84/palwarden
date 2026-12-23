# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Promote a verified update while Palworld is stopped and preserve rollback data."""

import argparse
import os
import stat
import subprocess
import sys
from pathlib import Path

import palwarden_lifecycle as lifecycle
from palwarden_backup_lock import BackupLockError, backup_collection_lock
from palwarden_backup_pins import BackupPins, PinError
from palwarden_boot_maintenance import MaintenanceError, require_maintenance
from palwarden_release_bootstrap import _steam_stage_worker
from palwarden_release_journal import Journal, JournalError, require_clear
from palwarden_release_migration import MigrationError, activate_staged, verify_selected, verify_selected_saves
from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_release_staging import StagedRelease, StagingError
from palwarden_steam_install import InstallError, positive_build
from palwarden_supervised import Refused, Supervisor, seconds, start, stop


class ReleaseUpdateError(RuntimeError):
    """The stopped-game update could not safely publish the candidate."""


def update_stopped(root, journal, pins, previous, stage: StagedRelease, is_stopped,
                   create_backup, *, reinstall=False):
    """Take a safety backup, pin it to the previous build, and switch binaries.

    The service controller owns stop, restart, and readiness. `is_stopped`
    must prove the supervisor is wanted-down and its finish step completed.
    `create_backup` returns the local archive made from the stopped world by
    the backup command. It must not independently acquire the backup lock.
    """
    owner, _ = lifecycle.ownership_from_env()
    if owner != "borrowed":
        raise ReleaseUpdateError("managed update requires an owned lifecycle lock")
    root = Path(root).absolute()
    try:
        with backup_collection_lock():
            require_clear(journal)
            if not is_stopped():
                raise ReleaseUpdateError("managed update requires a confirmed stopped game")
            with open_current(root) as (release, fd):
                if release != previous:
                    raise ReleaseUpdateError("managed update predecessor changed")
                if reinstall:
                    verify_selected_saves(root, fd)
                else:
                    verify_selected(root, release, fd)
            backup = Path(create_backup()).absolute()
            if backup.parent != Path(pins.backups).absolute():
                raise ReleaseUpdateError("safety backup is outside the configured collection")
            if not is_stopped():
                raise ReleaseUpdateError("game is no longer confirmed stopped after backup")
            pins.pin_departure(previous, backup.name)
            return activate_staged(root, journal, stage, previous=previous)
    except (BackupLockError, JournalError, InvalidPointer, PinError,
            MigrationError, InstallError, OSError) as exc:
        raise ReleaseUpdateError(f"managed update publication refused: {exc}") from exc


def _claim_attempt(ops, previous, expected):
    """One durable automatic staging allocation per active-release/build pair."""
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    device = os.open(ops, flags)
    try:
        info = os.fstat(device)
        if info.st_uid != os.geteuid() or info.st_mode & 0o022:
            raise ReleaseUpdateError("update attempt storage is not trusted")
        try:
            os.mkdir("update-attempts", 0o700, dir_fd=device)
        except FileExistsError:
            pass
        os.fsync(device)
        claims = os.open("update-attempts", flags, dir_fd=device)
        try:
            info = os.fstat(claims)
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
                raise ReleaseUpdateError("update attempt directory is not trusted")
            with os.scandir(claims) as entries:
                if sum(1 for _ in entries) >= 256:
                    raise ReleaseUpdateError("managed update attempt capacity exhausted")
            try:
                fd = os.open(f"{previous}-to-{expected}", os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                             0o600, dir_fd=claims)
            except FileExistsError as exc:
                raise ReleaseUpdateError("automatic staging already attempted for this release and target") from exc
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
            os.fsync(claims)
        finally:
            os.close(claims)
    finally:
        os.close(device)


def run_managed_update(root, journal, pins, expected, prepare_stage, supervisor, create_backup,
                       *, wait, message, startup_timeout, reinstall=False, before_mutation=None,
                       offline_check=None):
    if lifecycle.ownership_from_env()[0] != "borrowed":
        raise ReleaseUpdateError("managed update requires an owned lifecycle lock")
    if not positive_build(expected):
        raise ReleaseUpdateError("managed update requires an exact target build")
    require_clear(journal)
    with open_current(root) as (previous, fd):
        if int(expected) < int(previous.split('-', 1)[0]):
            raise ReleaseUpdateError("refusing to open the live saves on an older build; use paired rollback")
        if reinstall:
            verify_selected_saves(root, fd)
        elif verify_selected(root, previous, fd) == expected:
            return "Managed release is already current."
    if offline_check is not None:
        if not reinstall:
            raise ReleaseUpdateError("boot maintenance permits only an explicit reinstall")
        offline_check()
    else:
        supervisor.state()  # Refuse a missing or unreadable s6 service before staging.
    if not reinstall:
        _claim_attempt(journal.ops_dir, previous, expected)
    # Explicit reinstall gets one stage without resetting the automatic claim.
    candidate = prepare_stage(expected)
    if not isinstance(candidate, StagedRelease) or candidate.build != expected:
        raise ReleaseUpdateError("staging did not return the expected build")
    require_clear(journal)
    with open_current(root) as (current, fd):
        if current != previous:
            raise ReleaseUpdateError("selected release changed before cutover")
        if reinstall:
            verify_selected_saves(root, fd)
        else:
            verify_selected(root, current, fd)
    if offline_check is not None:
        offline_check()
        if before_mutation is not None:
            before_mutation()
        selected = update_stopped(root, journal, pins, previous, candidate, offline_check, create_backup,
                                  reinstall=True)
        return f"Activated managed release {selected}; game remains stopped until a verified container boot."
    state = supervisor.state()
    was_running = state.up and state.wanted and state.normally and not state.marked
    if before_mutation is not None:
        before_mutation()
    stop(supervisor, max(1, wait), message, 120)
    selected = update_stopped(root, journal, pins, previous, candidate, supervisor.finished, create_backup,
                              reinstall=reinstall)
    if not was_running:
        return f"Activated managed release {selected}; game remains asleep."
    try:
        readiness = start(supervisor, startup_timeout, root=root)
        if "REST API healthy" not in readiness:
            raise Refused("authenticated REST readiness was not confirmed")
    except Refused as exc:
        # The new build may already have opened the world. Do not try the old
        # binaries or a second start. Preserve unsafe through the outer lock.
        try:
            stop(supervisor, 1, "Stopping after an unverified Palworld update.", 120)
        except Refused as stop_error:
            raise ReleaseUpdateError("new release is unverified; stop was not confirmed") from stop_error
        raise ReleaseUpdateError("new release did not pass authenticated readiness and was stopped") from exc
    return f"Activated managed release {selected}; {readiness}"


def run_configured_update(root, journal, pins, expected, sbin, steamcmd, *, wait, message,
                          startup_timeout, reinstall=False, before_mutation=None):
    supervisor = Supervisor(Path(os.environ.get("PALWARDEN_S6_SVC_DIR", "/run/service")) / "palworld-server")

    def offline_check():
        # This marker is written by the root entrypoint before s6 starts, and
        # the game launcher refuses it. An env flag alone proves nothing.
        try:
            require_maintenance()
        except MaintenanceError as exc:
            raise ReleaseUpdateError(str(exc)) from exc
        return True

    def prepare(build):
        return _steam_stage_worker(root, steamcmd=steamcmd, allow_download=True, expected=build, managed=True)

    def backup():
        proc = subprocess.run([str(Path(sbin) / "palworld-backup")], check=True, text=True,
                              env={**os.environ, "PALWORLD_INSTALL_DIR": str(root),
                                   "PALWORLD_SAVED_DIR": str(root / "Pal/Saved"),
                                   "PALWARDEN_SAVE_BACKUP_DIR": str(pins.backups)},
                              stdout=subprocess.PIPE, timeout=1800)
        return Path(proc.stdout.strip())

    return run_managed_update(root, journal, pins, expected, prepare, supervisor, backup,
                              wait=wait, message=message, startup_timeout=startup_timeout,
                              reinstall=reinstall, before_mutation=before_mutation,
                              offline_check=offline_check if os.environ.get("PALWARDEN_BOOT_MAINTENANCE") == "1" else None)


def _own_update(run):
    if lifecycle.ownership_from_env()[0] != "borrowed":
        raise ReleaseUpdateError("managed update requires an owned lifecycle lock")
    initial = lifecycle.read_state()
    if initial["status"] != "idle":
        raise ReleaseUpdateError("lifecycle is not idle; inspect maintenance before updating")
    begun = False

    def arm():
        nonlocal begun
        if lifecycle.read_state() != initial or not lifecycle.begin_transaction("update"):
            raise ReleaseUpdateError("lifecycle changed before cutover; update refused")
        begun = True

    try:
        outcome = run(arm)
        if begun:
            lifecycle.write_state("idle")
        return outcome
    except BaseException:
        if begun:
            try:
                lifecycle.write_state("unsafe", operation="update")
            except lifecycle.LifecycleError as exc:
                print(f"palwarden: lifecycle completion failed: {exc}", file=sys.stderr)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--expected", required=True)
    parser.add_argument("--steamcmd", required=True)
    parser.add_argument("--wait", type=lambda value: seconds(value, 0), default=300)
    parser.add_argument("--message", default="Palworld is updating.")
    parser.add_argument("--startup-timeout", type=lambda value: seconds(value, 1), default=180)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--reinstall", action="store_true")
    mode.add_argument("--own-update", action="store_true")
    args = parser.parse_args()
    if os.environ.get("PALWARDEN_MODE", "embedded") != "embedded":
        return 65
    root = args.root.absolute()
    ops = Path(os.environ.get("PALWARDEN_OPS_FILE", "/etc/palworld/palwarden.env")).parent
    backups = Path(os.environ.get("PALWARDEN_SAVE_BACKUP_DIR", "/opt/palworld/backups"))
    sbin = Path(os.environ.get("PALWARDEN_SBIN_DIR", "/usr/local/sbin"))
    def run(before_mutation):
        return run_configured_update(root, Journal(ops), BackupPins(ops, backups), args.expected,
                                     sbin, args.steamcmd, wait=args.wait, message=args.message,
                                     startup_timeout=args.startup_timeout, reinstall=args.reinstall,
                                     before_mutation=before_mutation)

    try:
        print(_own_update(run) if args.own_update else run(None))
    except (ReleaseUpdateError, Refused, JournalError, InvalidPointer, MigrationError,
            InstallError, StagingError, lifecycle.LifecycleError, OSError, subprocess.SubprocessError) as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 65
    return 0


if __name__ == "__main__":
    sys.exit(main())