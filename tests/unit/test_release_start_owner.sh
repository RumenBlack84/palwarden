#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
result=$(PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
from dataclasses import replace
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

import palwarden_lifecycle as lifecycle
from palwarden_release_start_owner import ControllerLease, ControllerLeaseError
from palwarden_release_start_claim import StartClaimError, StartClaims, StartIdentity


def refuses(fn):
    try:
        fn()
    except ControllerLeaseError:
        return
    raise AssertionError('unowned start was allowed')


with TemporaryDirectory() as temp:
    lock = Path(temp) / 'lifecycle.lock'
    with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(lock)}):
        raw = os.open(lock, os.O_WRONLY | os.O_CREAT, 0o600)
        try:
            with patch.dict(os.environ, lifecycle.ownership_env(raw)):
                refuses(ControllerLease.capture)
        finally:
            os.close(raw)
        fd = lifecycle.acquire(timeout=0)
        with patch.dict(os.environ, lifecycle.ownership_env(fd)):
            owner = ControllerLease.capture()
            owner.require_live()
            refuses(lambda: replace(owner, started=owner.started + 1).require_live())
            refuses(lambda: replace(owner, fd=fd + 1000).require_live())
            # Verify from a distinct process, not just an inherited descriptor.
            checker = ('import sys; from palwarden_release_start_owner import ControllerLease; '
                       'ControllerLease(*map(int, sys.argv[1:])).require_live()')
            subprocess.run([sys.executable, '-c', checker, str(owner.pid), str(owner.started), str(owner.fd)],
                           check=True, timeout=5)
            store = StartClaims(Path(temp))
            identity = StartIdentity('a' * 32, '201-00110022', 7, 42)
            store.issue(identity)
            assert store.consume(identity) == owner
            store.issue(identity)
            lifecycle.release(fd)
            # The same PID may remain alive after dropping its lifecycle lock.
            refuses(owner.require_live)
            try:
                store.consume(identity)
            except StartClaimError as exc:
                assert 'no longer holds the lifecycle lock' in str(exc), str(exc)
            else:
                raise AssertionError('claim outlived the issuing lock')
print('ok')
PY
) || result='fixture failed'
assert_eq "$result" 'ok' 'start authorization requires a still-live controller with the actual lifecycle flock'
assert_report
