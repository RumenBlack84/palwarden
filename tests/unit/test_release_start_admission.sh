#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
result=$(PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import os
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import palwarden_lifecycle as lifecycle
import palwarden_release_launch as launch
import palwarden_supervised as supervised
from palwarden_release_journal import Journal, PendingRelease
from palwarden_release_start_admission import AdmissionError, admit_launch, issue_start
from palwarden_release_start_claim import StartClaims
from palwarden_world_writer import WorldWriter, WorldWriterError


def refuses(admit, expected):
    try:
        with admit():
            raise AssertionError('unexpected game launch')
    except AdmissionError as exc:
        assert expected in str(exc), str(exc)


with TemporaryDirectory() as temp:
    home = Path(temp)
    root = home / 'game'
    stable = root / 'Pal/Saved'
    (stable / 'SaveGames').mkdir(parents=True)
    for release in ('201-00110022', '202-00110033'):
        path = root / 'releases' / release
        binary = path / 'Pal/Binaries/Linux/PalServer-Linux-Shipping'
        binary.parent.mkdir(parents=True)
        for file in (path / 'PalServer.sh', binary):
            file.touch(mode=0o700)
        (path / 'Pal/Saved').symlink_to('../../../Pal/Saved')
        (path / 'steamapps').mkdir()
        (path / 'steamapps/appmanifest_2394010.acf').write_text(
            '"AppState" { "appid" "2394010" "StateFlags" "4" "buildid" "' + release[:3] + '" }')
    current = root / 'current'
    current.symlink_to('releases/201-00110022')
    journal = Journal(home, owner_uid=os.geteuid())
    start_claims = StartClaims(home)
    env = {'PALWARDEN_LIFECYCLE_LOCK': str(home / 'lifecycle.lock'),
           'PALWARDEN_LIFECYCLE_STATE_DIR': str(home / 'lifecycle'),
           'PALWARDEN_OPS_FILE': str(home / 'palwarden.env')}
    with patch.dict(os.environ, env), \
         patch('palwarden_release_start_admission.require_normal_boot') as boot:
        lifecycle.ensure_state()
        admission = lambda: admit_launch(root, journal, start_claims)
        with admission() as (release, fd):
            assert release == '201-00110022'
            assert os.path.samestat(os.fstat(fd), (root / 'releases' / release).stat())
            try:
                contender = lifecycle.acquire(timeout=0)
            except lifecycle.LifecycleError:
                pass
            else:
                lifecycle.release(contender)
                raise AssertionError('normal launch did not retain its lifecycle lock')
        lock = lifecycle.acquire(timeout=0)
        try:
            with patch.dict(os.environ, lifecycle.ownership_env(lock)):
                assert lifecycle.begin_transaction('update')
                refuses(admission, 'no pending')
                class FixtureSupervisor:
                    def finished(self):
                        return True

                    def state(self, **_):
                        return supervised.State(True, True, True, os.getpid(), False)

                    def assert_target(self, pid, **_):
                        assert pid == os.getpid()

                    def command(self, *args, **_):
                        assert args[0] == 's6-svc' and args[-1] == '-U'
                        assert start_claims.pending(), 'controller did not authorize before dispatch'
                        with patch.object(launch, 'configured_authorities', return_value=(journal, start_claims)), \
                             patch.object(launch, '_require_root'), \
                             patch.object(launch, '_exec_game', side_effect=exec_fixture), \
                             patch.object(sys, 'argv', ['launcher', str(root), '--supervised']):
                            try:
                                launch.main()
                            except SystemExit as exc:
                                assert exc.code == 0
                            else:
                                raise AssertionError('the launcher did not reach the admitted exec')
                        return type('Result', (), {'returncode': 0})()

                def exec_fixture(fd, *, supervised):
                    assert supervised
                    assert os.path.samestat(os.fstat(fd), (root / 'releases/201-00110022').stat())
                    writer = WorldWriter(home, stable, owner_uid=os.geteuid())
                    assert writer.has_record() and writer.known_build() is None
                    raise SystemExit(0)

                with patch.object(supervised, 'configured_authorities', return_value=(journal, start_claims)), \
                     patch.object(supervised, 'LocalAPI') as api:
                    api.return_value.call.return_value = 'accepted'
                    assert supervised.start(FixtureSupervisor(), 2, root=root) == 'Game process started; REST API healthy.'
                    writer = WorldWriter(home, stable, owner_uid=os.geteuid())
                    assert writer.known_build() == '201'
                    api.return_value.call.return_value = 'unconfigured'
                    assert 'readiness unverified' in supervised.start(FixtureSupervisor(), 2, root=root)
                    assert writer.known_build() is None
                refuses(admission, 'no pending')
                issue_start(root, journal, start_claims)
                with patch.object(launch, 'configured_authorities', return_value=(journal, start_claims)), \
                     patch.object(launch, '_require_root'), patch.object(launch, '_exec_game') as invoked, \
                     patch.object(WorldWriter, 'possible', side_effect=WorldWriterError('storage fault')), \
                     patch.object(sys, 'argv', ['launcher', str(root), '--supervised']):
                    assert launch.main() == 65
                    invoked.assert_not_called()
                refuses(admission, 'no pending')
                issue_start(root, journal, start_claims)
                with admission() as (release, fd):
                    assert release == '201-00110022'
                    assert os.path.samestat(os.fstat(fd), (root / 'releases' / release).stat())
                refuses(admission, 'no pending')
                issue_start(root, journal, start_claims)
                current.unlink()
                current.symlink_to('releases/202-00110033')
                refuses(admission, 'no longer matches')
                issue_start(root, journal, start_claims)
                journal.begin(PendingRelease('a' * 32, '202-00110033', '201-00110022'))
                refuses(admission, 'transaction is pending')
                journal.complete(journal.read())
                lifecycle.write_state('unsafe', operation='update')
                refuses(admission, 'unsafe')
        finally:
            lifecycle.release(lock)
        refuses(admission, 'unsafe')
        assert boot.call_count
print('ok')
PY
) || result='fixture failed'
assert_eq "$result" 'ok' 'normal launch holds lifecycle; maintenance launch needs the exact live one-use claim'
assert_report
