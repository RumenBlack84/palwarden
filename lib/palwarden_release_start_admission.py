# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Lifecycle admission for a pinned, verified managed Palworld release."""

from contextlib import contextmanager
import os
from pathlib import Path
import re

import palwarden_lifecycle as lifecycle
from palwarden_boot_maintenance import MaintenanceError, require_normal_boot
from palwarden_release_journal import Journal, JournalError, require_clear
from palwarden_release_migration import MigrationError, verify_selected
from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_release_start_claim import StartClaimError, StartClaims, StartIdentity
from palwarden_release_start_owner import ControllerLeaseError
from palwarden_steam_install import InstallError


class AdmissionError(RuntimeError):
    """The selected release is not authorized to launch."""


_GENERATION = re.compile(r"[0-9a-f]{32}")
_REFUSALS = (ControllerLeaseError, InstallError, InvalidPointer, JournalError,
             MaintenanceError, MigrationError, OSError, StartClaimError,
             UnicodeError, lifecycle.LifecycleError)


def configured_authorities():
    ops = Path(os.environ.get("PALWARDEN_OPS_FILE", "/etc/palworld/palwarden.env")).parent
    return Journal(ops), StartClaims(Path("/run"))


def _allowed_state(journal, *, locked_here=False):
    require_normal_boot()
    require_clear(journal)
    state = lifecycle.read_state()
    status, generation = state["status"], state["generation"]
    if status not in (("idle",) if locked_here else ("idle", "active")):
        label = status if status in ("active", "unsafe") else "unknown"
        raise AdmissionError(f"game launch refused: lifecycle is {label}")
    if not isinstance(generation, str) or not _GENERATION.fullmatch(generation):
        raise AdmissionError("game launch refused: lifecycle generation is unavailable")
    return status, generation


def _identity(generation, release, fd):
    info = os.fstat(fd)
    return StartIdentity(generation, release, info.st_dev, info.st_ino)


def issue_start(root, journal, claims):
    """Arm one controller start. Claim publication verifies the issuer's lock."""
    try:
        state = _allowed_state(journal)
        with open_current(root) as (release, fd):
            verify_selected(root, release, fd)
            if _allowed_state(journal) != state:
                raise AdmissionError("lifecycle changed while arming game start")
            claims.issue(_identity(state[1], release, fd))
    except _REFUSALS as exc:
        raise AdmissionError(str(exc)) from exc


@contextmanager
def admit_launch(root, journal, claims, *, before_exec=None):
    """Keep the actual checked release descriptor open across the exec boundary.

    A normal idle launch takes the lifecycle lock itself. With a controller
    holding the lock, only one launch may consume its live, exact start claim.
    """
    admission_fd = None
    try:
        try:
            admission_fd = lifecycle.acquire(timeout=0)
        except lifecycle._LockBusy:
            pass
        owned = admission_fd is not None
        state = _allowed_state(journal, locked_here=owned)
        if owned:
            claims.require_empty()
        with open_current(root) as (release, fd):
            verify_selected(root, release, fd)
            owner = None if owned else claims.consume(_identity(state[1], release, fd))
            if before_exec is not None:
                before_exec(release)
            if _allowed_state(journal, locked_here=owned) != state:
                raise AdmissionError("lifecycle changed during game start admission")
            if owner is not None:
                owner.require_live()
            yield release, fd
    except _REFUSALS as exc:
        raise AdmissionError(str(exc)) from exc
    finally:
        if admission_fd is not None:
            lifecycle.release(admission_fd)
