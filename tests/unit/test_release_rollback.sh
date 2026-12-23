#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/restore-fixture.sh"
WORK="$(restore_fixture_work)" || exit 1
trap 'rm -rf -- "$WORK"' EXIT
PYTHONPATH="$DIR/../../lib" python3 - "$DIR/../.." "$WORK" <<'PY'
import fcntl
import grp
import importlib.machinery
import importlib.util
import os
import pwd
import shutil
import subprocess
import sys
import tarfile
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import palwarden_jobs as jobs
import palwarden_lifecycle as lifecycle
from palwarden_backup_pins import BackupPins
from palwarden_release_journal import Journal, JournalError, require_clear
from palwarden_release_pointer import open_current
from palwarden_release_staging import StagedRelease
from palwarden_release_rollback import (RollbackError, preview_rollback, restore_pair,
                                       rollback_stopped, run_rollback)
from palwarden_recovery_confirmations import ConfirmationError, Confirmations
from palwarden_recovery_worker import (apply_reinstall_preview, apply_rollback_preview,
                                       publish_reinstall_preview, publish_rollback_preview)
from palwarden_supervised import State, Supervisor

REPO, WORK = map(lambda p: Path(p).resolve(), sys.argv[1:])
del sys.argv[1:]


class RollbackTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(dir=WORK)
        self.addCleanup(tmp.cleanup)
        self.ops = Path(tmp.name)
        self.root = self.ops / 'gamefiles'
        self.backups = self.ops / 'backups'
        self.backups.mkdir()
        self.previous, self.target = '201-00110022', '200-00330044'
        for release in (self.previous, self.target):
            path = self.root / 'releases' / release
            bin_path = path / 'Pal/Binaries/Linux/PalServer-Linux-Shipping'
            bin_path.parent.mkdir(parents=True)
            bin_path.touch()
            bin_path.chmod(0o700)
            launcher = path / 'PalServer.sh'
            launcher.touch()
            launcher.chmod(0o700)
            (path / 'steamapps').mkdir()
            build = release.split('-')[0]
            (path / 'steamapps/appmanifest_2394010.acf').write_text(
                f'"AppState" {{ "appid" "2394010" "StateFlags" "4" "buildid" "{build}" }}')
            (path / 'Pal/Saved').symlink_to('../../../Pal/Saved')
        (self.root / 'current').symlink_to(f'releases/{self.previous}')
        self.saved = self.root / 'Pal/Saved'
        self.world = self.saved / 'SaveGames/Level.sav'
        self.world.parent.mkdir(parents=True)
        (self.saved / 'Config').mkdir()
        self.world.write_text('before rollback')
        self.source = self.backups / 'palworld-save-20261221T020355Z.tar.gz'
        old = self.ops / 'old.sav'
        old.write_text('old paired world')
        with tarfile.open(self.source, 'w:gz') as tf:
            tf.add(old, 'SaveGames/Level.sav')
        self.journal = Journal(self.ops, owner_uid=os.geteuid())
        self.pins = BackupPins(self.ops, self.backups, owner_uid=os.geteuid())
        self.pins.pin(self.target, self.source.name)
        self.lock = self.ops / 'backup.lock'
        bin_dir = self.ops / 'bin'
        self.svc = self.ops / 'sv/palworld-server'
        self.svc.mkdir(parents=True)
        (self.svc / 'down').touch()
        bin_dir.mkdir()
        for cmd, payload in [('s6-svstat', 'printf "false false false -1\\n"'), ('s6-svwait', 'exit 0')]:
            stub = bin_dir / cmd
            stub.write_text(f'#!/bin/sh\n{payload}\n')
            stub.chmod(0o700)
        env = patch.dict(os.environ, {
            'PALWARDEN_LIFECYCLE_LOCK': str(self.ops / 'lifecycle.lock'),
            'PALWARDEN_LIFECYCLE_STATE_DIR': str(self.ops / 'lifecycle-state'),
            'PALWARDEN_OPS_FILE': str(self.ops / 'palwarden.env'),
            'PALWARDEN_BACKUP_LOCK': str(self.lock), 'PALWARDEN_BACKUP_LOCK_WAIT': '0',
            'PALWARDEN_RESTORE_SCRATCH': str(self.ops / 'scratch'),
            'PALWARDEN_S6_SVC_DIR': str(self.svc.parent),
            'PALWARDEN_MODE': 'embedded', 'PALWARDEN_CONTAINER': '1',
            'PALWORLD_USER': pwd.getpwuid(os.geteuid()).pw_name,
            'PALWORLD_GROUP': grp.getgrgid(os.getegid()).gr_name,
            'PALWORLD_SETTINGS_ENV': str(self.ops / 'absent-settings.env'),
            'PATH': f'{bin_dir}:{os.environ["PATH"]}',
        })
        self.addCleanup(env.stop)
        env.start()
        lifecycle.ensure_state()
        fd = lifecycle.acquire()
        self.addCleanup(lifecycle.release, fd)
        lease = patch.dict(os.environ, lifecycle.ownership_env(fd))
        lease.start()
        self.addCleanup(lease.stop)

    def current(self):
        with open_current(self.root) as (release, _):
            return release

    def run_pair(self, restore, *, active=None, stopped=None):
        return rollback_stopped(self.root, self.journal, self.pins, active or self.previous,
                                self.target, stopped or Supervisor(self.svc).finished, restore)

    def test_real_restore_pairs_world_and_release_and_keeps_safety_archive(self):
        from palwarden_world_writer import WorldWriter

        writer = WorldWriter(self.ops, self.saved, owner_uid=os.geteuid())
        writer.possible(self.previous, pid=431, started=123)
        self.assertTrue(writer.ready(pid=431, started=123))
        self.assertEqual(writer.known_build(), '201')
        record = self.ops / 'world-writer.json'

        def restore(archive, digest):
            pending = self.journal.read()
            self.assertEqual((pending.previous, pending.target), (self.previous, self.target))
            self.assertEqual((pending.archive, pending.archive_digest), (archive.name, digest))
            with self.lock.open('r+b') as contender, self.assertRaises(BlockingIOError):
                fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(self.current(), self.previous)
            restore_pair(self.root, REPO / 'sbin', archive, digest)
            self.assertFalse(record.exists(), 'restore must durably discard the old world writer record')
            self.assertEqual(self.world.read_text(), 'old paired world')
            self.assertEqual(self.current(), self.previous)
        self.assertEqual(self.run_pair(restore), self.target)
        self.assertEqual(self.current(), self.target)
        self.assertEqual(self.world.read_text(), 'old paired world')
        self.assertIsNone(self.journal.read())
        safety, = set(self.backups.glob('*.tar.gz')) - {self.source}
        with tarfile.open(safety) as tf:
            self.assertEqual(tf.extractfile('SaveGames/Level.sav').read(), b'before rollback')
        self.assertTrue((self.svc / 'down').exists())

    def test_restore_refuses_world_swap_when_writer_store_is_untrusted(self):
        from palwarden_world_writer import WorldWriter

        writer = WorldWriter(self.ops, self.saved, owner_uid=os.geteuid())
        writer.possible(self.previous, pid=431, started=123)
        self.assertTrue(writer.ready(pid=431, started=123))
        alias = self.ops / 'ops-alias'
        alias.symlink_to(self.ops, target_is_directory=True)
        before = self.world.stat()

        def restore(archive, digest):
            with patch.dict(os.environ, {'PALWARDEN_OPS_FILE': str(alias / 'palwarden.env')}):
                restore_pair(self.root, REPO / 'sbin', archive, digest)

        with self.assertRaises(RollbackError):
            self.run_pair(restore)
        self.assertEqual(writer.known_build(), '201')
        self.assertEqual(self.current(), self.previous)
        self.assertTrue(os.path.samestat(before, self.world.stat()))
        self.assertEqual(self.world.read_text(), 'before rollback')
        self.assertIsNotNone(self.journal.read())

    def test_ambiguous_restore_keeps_persisted_fence_and_current(self):
        def failing(archive, digest):
            self.world.write_text('world switch interrupted')
            raise subprocess.CalledProcessError(1, 'restore')
        with self.assertRaises(RollbackError):
            self.run_pair(failing)
        self.assertEqual(self.current(), self.previous)
        self.assertEqual(self.world.read_text(), 'world switch interrupted')
        with self.assertRaisesRegex(JournalError, 'pending'):
            require_clear(Journal(self.ops, owner_uid=os.geteuid()))
        self.assertEqual(self.journal.read().archive, self.source.name)

    def test_refuses_stale_selection_busy_game_or_corrupt_archive_without_writes(self):
        never = lambda *_: self.fail('refused rollback reached the restore')
        with self.assertRaisesRegex(RollbackError, 'predecessor'):
            self.run_pair(never, active='202-ffffffff')
        with self.assertRaisesRegex(RollbackError, 'stopped'):
            self.run_pair(never, stopped=lambda: False)
        self.source.write_bytes(b'not the pinned bytes')
        with self.assertRaisesRegex(RollbackError, 'pin'):
            self.run_pair(never)
        self.assertIsNone(self.journal.read())
        self.assertEqual(self.world.read_text(), 'before rollback')
        self.assertEqual(self.current(), self.previous)

    def test_pointer_failure_after_restoring_world_does_not_clear_the_fence(self):
        from palwarden_release_activation import ActivationError

        def restore(*_):
            self.world.write_text('old paired world')
        with patch('palwarden_release_rollback.publish_pending', side_effect=ActivationError('fixture')):
            with self.assertRaises(RollbackError):
                self.run_pair(restore)
        self.assertEqual(self.world.read_text(), 'old paired world')
        self.assertEqual(self.current(), self.previous)
        with self.assertRaises(JournalError):
            require_clear(self.journal)

    def test_interruption_after_pointer_switch_still_blocks_boot(self):
        def restore(*_):
            self.world.write_text('old paired world')
        with patch.object(self.journal, 'complete', side_effect=OSError('fixture interrupted commit')):
            with self.assertRaises(RollbackError):
                self.run_pair(restore)
        self.assertEqual(self.current(), self.target)
        self.assertEqual(self.world.read_text(), 'old paired world')
        fresh_reader = Journal(self.ops, owner_uid=os.geteuid())
        with self.assertRaisesRegex(JournalError, 'pending'):
            require_clear(fresh_reader)

    def test_symlinked_target_is_refused_before_writing_journal(self):
        target = self.root / 'releases' / self.target
        target.rename(target.with_name('aliased'))
        target.symlink_to('aliased')
        with self.assertRaisesRegex(RollbackError, 'directory could not be opened'):
            self.run_pair(lambda *_: self.fail('an aliased release reached restore'))
        self.assertIsNone(self.journal.read())
        self.assertEqual(self.world.read_text(), 'before rollback')
        self.assertEqual(self.current(), self.previous)


    def preview(self):
        return preview_rollback(self.root, self.journal, self.pins, self.target)

    def apply(self, token, restore, supervisor=None):
        return run_rollback(self.root, self.journal, self.pins, self.target, token,
                            supervisor or Supervisor(self.svc), restore, wait=0, startup_timeout=5)

    def test_confirmed_controller_preserves_sleep_and_rejects_replay(self):
        preview = self.preview()
        self.assertEqual(preview['archive'], self.source.name)
        generation = lifecycle.read_state()['generation']
        with patch('palwarden_release_rollback.start', side_effect=AssertionError('unexpected start')):
            result = self.apply(preview['confirmation'],
                                lambda a, d: restore_pair(self.root, REPO / 'sbin', a, d))
        self.assertIn('remains asleep', result)
        self.assertEqual(self.current(), self.target)
        self.assertEqual(self.world.read_text(), 'old paired world')
        self.assertEqual(lifecycle.read_state()['status'], 'idle')
        self.assertNotEqual(lifecycle.read_state()['generation'], generation)
        with self.assertRaises(RollbackError):
            self.apply(preview['confirmation'], lambda *_: self.fail('replayed restore'))

    def test_stale_or_expired_confirmation_never_stops_or_writes(self):
        with patch('palwarden_release_rollback.wake.read_boottime_ns', return_value=10_000_000_000):
            preview = self.preview()
            lifecycle.write_state('idle', rotate=True)
            with patch('palwarden_release_rollback.stop', side_effect=AssertionError('unexpected stop')):
                with self.assertRaisesRegex(RollbackError, 'stale'):
                    self.apply(preview['confirmation'], self.fail)
            preview = self.preview()
        with patch('palwarden_release_rollback.wake.read_boottime_ns', return_value=311_000_000_000):
            with patch('palwarden_release_rollback.stop', side_effect=AssertionError('unexpected stop')):
                with self.assertRaisesRegex(RollbackError, 'expired'):
                    self.apply(preview['confirmation'], self.fail)
        self.assertIsNone(self.journal.read())
        self.assertEqual(self.current(), self.previous)
        self.assertEqual(self.world.read_text(), 'before rollback')

    def test_failed_running_readiness_preserves_pair_and_marks_unsafe(self):
        class RunningFixture:
            def state(self): return State(True, True, True, 701, False)
            def finished(self): return True
        def start_unverified(_supervisor, _timeout, *, root):
            self.assertEqual(root, self.root)
            self.assertEqual(self.current(), self.target)
            self.assertEqual(self.world.read_text(), 'old paired world')
            self.assertEqual(lifecycle.read_state()['status'], 'active')
            with self.lock.open('r+b') as contender:
                fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return 'REST not configured'
        preview = self.preview()
        with patch('palwarden_release_rollback.stop') as stop_mock, \
                patch('palwarden_release_rollback.start', side_effect=start_unverified) as start_mock:
            with self.assertRaisesRegex(RollbackError, 'did not pass authenticated readiness'):
                self.apply(preview['confirmation'], lambda *_: self.world.write_text('old paired world'),
                           supervisor=RunningFixture())
        self.assertEqual(stop_mock.call_count, 2)
        self.assertEqual(start_mock.call_count, 1)
        self.assertEqual(self.current(), self.target)
        self.assertEqual(lifecycle.read_state()['status'], 'unsafe')


    def test_queue_preview_is_a_public_selector_not_a_cli_confirmation(self):
        store = Confirmations(self.ops, owner_uid=os.geteuid())
        job_id = 'a' * 32
        public = publish_rollback_preview(self.root, self.journal, self.pins, store, job_id, self.target)
        self.assertEqual(public, {'active': self.previous, 'target': self.target,
                                  'archive': self.source.name, 'preview': job_id})
        self.assertEqual(self.current(), self.previous)
        with self.assertRaises(ConfirmationError):
            apply_rollback_preview(self.root, self.journal, self.pins, store, 'b' * 32,
                                   Supervisor(self.svc), self.fail)
        result = apply_rollback_preview(self.root, self.journal, self.pins, store, job_id,
                                        Supervisor(self.svc),
                                        lambda a, d: restore_pair(self.root, REPO / 'sbin', a, d))
        self.assertIn('remains asleep', result)
        with self.assertRaises(ConfirmationError):
            apply_rollback_preview(self.root, self.journal, self.pins, store, job_id,
                                   Supervisor(self.svc), self.fail)
        self.assertEqual(self.current(), self.target)
        self.assertEqual(self.world.read_text(), 'old paired world')


    def with_job_runner(self, scenario, **env):
        loader = importlib.machinery.SourceFileLoader('rollback_jobd_test', str(REPO / 'sbin/palwarden-jobd'))
        module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
        with patch.dict(os.environ, {'PALWARDEN_PARSER_BIN': str(REPO / 'bin/palworld-config-parser')}):
            loader.exec_module(module)
        uid = os.geteuid()
        with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(self.ops / 'queue-lifecycle.lock'),
                                     'PALWARDEN_OPS_FILE': str(self.ops / 'palwarden.env'),
                                     'PALWORLD_INSTALL_DIR': str(self.root), **env}), \
                patch.object(module, 'SBIN', REPO / 'sbin'), \
                patch.object(module, 'SAVE_BACKUP_DIR', self.backups), \
                patch.object(module.jobs, 'JOBS_DIR', self.ops / 'jobs'), \
                patch.object(module, 'Journal', lambda ops: Journal(ops, owner_uid=uid)), \
                patch.object(module, 'BackupPins', lambda ops, bk: BackupPins(ops, bk, owner_uid=uid)), \
                patch.object(module, 'Confirmations', lambda ops: Confirmations(ops, owner_uid=uid)):
            def execute(action, params):
                created = module.jobs.create_job(action, params)
                job = module.jobs.claim_next()
                self.assertEqual(job['id'], created['id'])
                module.run_job(job)
                return module.jobs.read_job(job['id'])
            scenario(execute)

    def test_maintenance_worker_rejects_ordinary_queue_actions(self):
        from palwarden_boot_maintenance import mark_maintenance, require_maintenance
        marker = self.ops / 'boot-maintenance'
        generation = lifecycle.read_state()['generation']

        def scenario(execute):
            untrusted = execute('recovery_status', {})
            self.assertEqual(untrusted['state'], 'failed')
            self.assertNotIn('recovery_status', untrusted)
            mark_maintenance(marker)
            for action, params in [('graceful_restart', {'confirm': True}),
                                   ('rollback_preview', {'release': self.target}),
                                   ('backup_delete', {'backup': self.source.name, 'confirm': True})]:
                job = execute(action, params)
                self.assertEqual(job['state'], 'failed')
                self.assertIn('boot maintenance', job['output'])
            status = execute('recovery_status', {})
            self.assertEqual(status['state'], 'succeeded', status['output'])
            self.assertTrue(status['recovery_status']['boot_maintenance'])
            self.assertEqual(status['recovery_status']['candidates'], [])
            self.assertEqual(lifecycle.read_state()['generation'], generation)
            self.assertEqual(self.current(), self.previous)
            self.assertTrue(self.source.is_file())
        with patch('palwarden_boot_maintenance.require_maintenance', side_effect=lambda path=marker: require_maintenance(path)):
            self.with_job_runner(scenario, PALWARDEN_BOOT_MAINTENANCE='1')

    def test_diagnostic_worker_reports_pending_pair_without_mutating_it(self):
        from palwarden_boot_maintenance import mark_maintenance, require_maintenance
        from palwarden_release_journal import PendingRelease

        marker = self.ops / 'boot-maintenance'
        mark_maintenance(marker)
        pending = PendingRelease('3' * 32, self.previous, self.target, self.source.name, '4' * 64)
        self.journal.begin(pending)
        before = (self.ops / 'release-transaction.json').read_bytes()
        saved = self.world.stat()

        def scenario(execute):
            status = execute('recovery_status', {})
            self.assertEqual(status['state'], 'succeeded', status['output'])
            self.assertEqual(status['recovery_status']['fence'], 'journal_pending')
            self.assertTrue(status['recovery_status']['diagnostics_only'])
            denied = execute('reinstall_apply', {'preview': '5' * 32, 'confirm': True})
            self.assertEqual(denied['state'], 'failed')
            self.assertIn('unavailable in this boot maintenance mode', denied['output'])
        with patch('palwarden_boot_maintenance.require_maintenance', side_effect=lambda: require_maintenance(marker)):
            self.with_job_runner(scenario, PALWARDEN_BOOT_MAINTENANCE='diagnostic')
        self.assertEqual((self.ops / 'release-transaction.json').read_bytes(), before)
        self.assertEqual(self.current(), self.previous)
        self.assertTrue(os.path.samestat(saved, self.world.stat()))
        self.assertEqual(self.world.read_text(), 'before rollback')

    def test_job_runner_claims_valid_preview_and_never_publishes_its_binding(self):
        def scenario(execute):
            preview = execute('rollback_preview', {'release': self.target})
            self.assertEqual(preview['state'], 'succeeded', preview['output'])
            self.assertEqual(set(jobs.public_job(preview)['rollback_preview']),
                             {'preview', 'active', 'target', 'archive'})
            params = {'preview': preview['id'], 'confirm': True}
            applied = execute('rollback_apply', params)
            self.assertEqual(applied['state'], 'succeeded', applied['output'])
            self.assertEqual(self.current(), self.target)
            self.assertEqual(self.world.read_text(), 'old paired world')
            replay = execute('rollback_apply', params)
            self.assertEqual(replay['state'], 'failed')
            self.assertIn('already used', replay['output'])
        self.with_job_runner(scenario)

    def test_job_runner_reinstalls_after_rollback_and_keeps_new_progress_and_both_pins(self):
        manifest = 'steamapps/appmanifest_2394010.acf'
        steam = self.ops / 'steamcmd-fixture'
        steam.write_text('#!/bin/sh\nprintf \'"branches"\\n"public"\\n"buildid" "202"\\n\'\n')
        steam.chmod(0o700)
        stamp = self.ops / 'archive-stamp'
        stamp.write_text('20261222T020000Z\n')
        date = self.ops / 'bin/date'
        date.write_text('#!/bin/sh\nexec /bin/cat "$TEST_ARCHIVE_STAMP"\n')
        date.chmod(0o700)

        def stage(root, *, steamcmd, expected, **_):
            self.assertEqual(expected, '202')
            self.assertEqual(lifecycle.read_state()['status'], 'idle')
            candidate = root / 'releases/.stage-10203040'
            shutil.copytree(root / 'releases' / self.previous, candidate, symlinks=True)
            (candidate / 'Pal/Saved').unlink()
            (candidate / manifest).write_text((candidate / manifest).read_text().replace('"201"', '"202"'))
            return StagedRelease(candidate, expected)

        def scenario(execute):
            rollback = execute('rollback_preview', {'release': self.target})
            self.assertEqual(rollback['state'], 'succeeded', rollback['output'])
            applied = execute('rollback_apply', {'preview': rollback['id'], 'confirm': True})
            self.assertEqual(applied['state'], 'succeeded', applied['output'])
            self.assertEqual(self.current(), self.target)
            self.assertEqual(self.world.read_text(), 'old paired world')
            self.world.write_text('new progress after rollback')
            (self.saved / 'Config').mkdir(exist_ok=True)
            saved_before = self.world.stat()
            (self.root / 'releases' / self.target / manifest).unlink()
            stamp.write_text('20261222T020001Z\n')
            preview_job = execute('reinstall_preview', {})
            self.assertEqual(preview_job['state'], 'succeeded', preview_job['output'])
            self.assertEqual(preview_job['reinstall_preview'], {'preview': preview_job['id'],
                                                               'active': self.target, 'target_build': '202'})
            apply_job = execute('reinstall_apply', {'preview': preview_job['id'], 'confirm': True})
            self.assertEqual(apply_job['state'], 'succeeded', apply_job['output'])
            self.assertTrue(self.current().startswith('202-'))
            self.assertEqual(self.world.read_text(), 'new progress after rollback')
            self.assertTrue(os.path.samestat(saved_before, self.world.stat()))
            fresh = self.pins.verify(self.target)
            self.assertNotEqual(fresh, self.source)
            with tarfile.open(fresh) as tf:
                self.assertEqual(tf.extractfile('SaveGames/Level.sav').read(), b'new progress after rollback')
            self.assertEqual(self.pins.protected_names(), {self.source.name, fresh.name})
            self.assertIsNone(self.journal.read())
        with patch('palwarden_release_update._steam_stage_worker', side_effect=stage):
            self.with_job_runner(scenario, PALWORLD_STEAMCMD=str(steam), PALWORLD_DROP_PRIV='',
                                 TEST_ARCHIVE_STAMP=str(stamp))


    def test_reinstall_preview_checks_exact_public_build_before_mutation(self):
        # Reinstall must work without the broken old manifest. The stable save
        # alias, unlike the old payload, must still be verifiable.
        (self.root / 'releases' / self.previous / 'steamapps/appmanifest_2394010.acf').unlink()
        store = Confirmations(self.ops, owner_uid=os.geteuid())
        rid = 'd' * 32
        self.assertEqual(publish_reinstall_preview(self.root, self.journal, store, rid, lambda: '202'),
                         {'preview': rid, 'active': self.previous, 'target_build': '202'})
        with self.assertRaisesRegex(ConfirmationError, 'public build changed'):
            apply_reinstall_preview(self.root, self.journal, store, rid, lambda: '203',
                                    lambda *_: self.fail('unpreviewed build was passed to the installer'))
        self.assertEqual(lifecycle.read_state()['status'], 'idle')
        self.assertEqual(self.current(), self.previous)
        self.assertEqual(self.world.read_text(), 'before rollback')

    def test_confirmed_offline_reinstall_leaves_game_down_without_supervisor(self):
        from palwarden_release_update import ReleaseUpdateError, run_configured_update
        from palwarden_boot_maintenance import mark_maintenance, require_maintenance

        release = self.root / 'releases' / self.previous
        candidate = self.root / 'releases/.stage-00012345'
        shutil.copytree(release, candidate, symlinks=True)
        (candidate / 'Pal/Saved').unlink()
        (release / 'steamapps/appmanifest_2394010.acf').unlink()
        before = self.world.stat()
        old_pointer = self.current()
        store = Confirmations(self.ops, owner_uid=os.geteuid())
        lookup = lambda: '201'
        marker = self.ops / 'boot-maintenance'

        def install(expected, begin_mutation):
            return run_configured_update(self.root, self.journal, self.pins, expected,
                                         REPO / 'sbin', '/unused/steamcmd', wait=1,
                                         message='fixture', startup_timeout=1, reinstall=True,
                                         before_mutation=begin_mutation)

        with patch.dict(os.environ, {'PALWARDEN_BOOT_MAINTENANCE': '1'}), \
             patch('palwarden_release_update._steam_stage_worker', return_value=StagedRelease(candidate, '201')) as stage, \
             patch('palwarden_release_update.Supervisor.state', side_effect=AssertionError('consulted game supervisor')), \
             patch('palwarden_release_update.require_maintenance', create=True,
                   side_effect=lambda: require_maintenance(marker)) as fence:
            rid = 'f' * 32
            publish_reinstall_preview(self.root, self.journal, store, rid, lookup)
            with self.assertRaisesRegex(ReleaseUpdateError, 'no boot maintenance marker'):
                apply_reinstall_preview(self.root, self.journal, store, rid, lookup, install)
            stage.assert_not_called()
            self.assertEqual(self.current(), old_pointer)
            mark_maintenance(marker)
            rid = '8' * 32
            publish_reinstall_preview(self.root, self.journal, store, rid, lookup)
            msg = apply_reinstall_preview(self.root, self.journal, store, rid, lookup, install)
            self.assertIn('remains stopped', msg)
            self.assertGreaterEqual(fence.call_count, 4)
        self.assertNotEqual(self.current(), old_pointer)
        self.assertTrue(self.current().startswith('201-'))
        self.assertTrue(os.path.samestat(before, self.world.stat()))
        self.assertEqual(self.world.read_text(), 'before rollback')
        self.assertIsNone(self.journal.read())
        self.assertEqual(lifecycle.read_state()['status'], 'idle')
        with tarfile.open(self.pins.verify(self.previous)) as archive:
            self.assertEqual(archive.extractfile('SaveGames/Level.sav').read(), b'before rollback')

    def test_reinstall_only_fences_after_verified_stage_is_ready(self):
        store = Confirmations(self.ops, owner_uid=os.geteuid())
        rid = 'e' * 32
        lookup = lambda: '202'
        generation = lifecycle.read_state()['generation']
        publish_reinstall_preview(self.root, self.journal, store, rid, lookup)

        def install(expected, begin_mutation):
            self.assertEqual(expected, '202')
            self.assertEqual(lifecycle.read_state()['status'], 'idle')
            begin_mutation()
            self.assertEqual(lifecycle.read_state()['status'], 'active')
            raise OSError('fixture mutation failed')

        with self.assertRaises(OSError):
            apply_reinstall_preview(self.root, self.journal, store, rid, lookup, install)
        self.assertEqual(lifecycle.read_state()['status'], 'unsafe')
        self.assertNotEqual(lifecycle.read_state()['generation'], generation)


    def test_status_discovers_pairs_without_mutation_and_excludes_lost_archive(self):
        generation = lifecycle.read_state()['generation']

        def scenario(execute):
            job = execute('recovery_status', {})
            self.assertEqual(job['state'], 'succeeded', job['output'])
            self.assertEqual(job['recovery_status'], {
                'active': self.previous, 'install': 'verified', 'fence': 'clear',
                'candidates': [{'release': self.target, 'archive': self.source.name}], 'pins': 'checked',
            })
            with self.source.open('r+b') as stream:
                stream.seek(-1, os.SEEK_END)
                byte = stream.read(1)
                stream.seek(-1, os.SEEK_END)
                stream.write(bytes([byte[0] ^ 1]))
            changed = execute('recovery_status', {})
            self.assertEqual(changed['recovery_status']['candidates'], job['recovery_status']['candidates'])
            preview = execute('rollback_preview', {'release': self.target})
            self.assertEqual(preview['state'], 'failed')  # inventory never authorizes archive bytes
            self.source.unlink()
            missing = execute('recovery_status', {})
            self.assertEqual(missing['recovery_status']['candidates'], [])
            (self.root / 'releases' / self.previous / 'steamapps/appmanifest_2394010.acf').unlink()
            broken = execute('recovery_status', {})
            self.assertEqual(broken['recovery_status']['install'], 'repairable')
            self.assertEqual(lifecycle.read_state()['generation'], generation)
            self.assertEqual(self.current(), self.previous)
            self.assertEqual(self.world.read_text(), 'before rollback')
            self.assertFalse((self.ops / 'recovery-previews').exists())

        self.with_job_runner(scenario)


unittest.main()
PY
