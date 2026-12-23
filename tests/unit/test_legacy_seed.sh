#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - "$DIR/../.." <<'PY'
import json
import os
import stat
import subprocess
import sys
import tarfile
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

import palwarden_legacy_seed
import palwarden_lifecycle as lifecycle
from palwarden_release_bootstrap import BootstrapError, _steam_stage_worker, bootstrap_release
from palwarden_release_migration import MigrationError, migrate_staged
from palwarden_release_journal import Journal
from palwarden_release_pointer import open_current
from palwarden_legacy_seed import seed_legacy
from palwarden_release_staging import StagedRelease, StagingError
from palwarden_release_stage_worker import prepare_boot_stage
from palwarden_release_update import ReleaseUpdateError, _own_update, run_managed_update, update_stopped
from palwarden_backup_pins import BackupPins


REPO = Path(sys.argv.pop()).resolve()


class LegacySeedTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.source = Path(tmp.name) / 'gamefiles'
        self.stage = self.source / 'releases'
        self.stage.mkdir(mode=0o750, parents=True)
        self.saved = self.source / 'Pal/Saved/SaveGames'
        self.saved.mkdir(parents=True)
        self.world = self.saved / 'Level.sav'
        self.world.write_bytes(b'world')
        self.binary = self.source / 'Pal/Binaries/Linux/PalServer-Linux-Shipping'
        self.binary.parent.mkdir(parents=True)
        self.binary.write_bytes(b'payload')
        self.binary.chmod(0o700)
        (self.source / 'PalServer.sh').write_bytes(b'launcher')
        (self.source / 'PalServer.sh').chmod(0o700)
        self.manifest = self.source / 'steamapps/appmanifest_2394010.acf'
        self.manifest.parent.mkdir()
        self.manifest.write_text('"AppState" { "appid" "2394010" "StateFlags" "4" "buildid" "200" }')
        (self.source / 'custom-unknown').mkdir()
        (self.source / 'custom-unknown/do-not-copy').touch()

    def test_copy_only_verified_payload_without_consuming_source(self):
        seed = seed_legacy(self.source, self.stage)
        self.assertEqual(seed.build, '200')
        self.assertEqual((seed.path / self.binary.relative_to(self.source)).read_bytes(), b'payload')
        self.assertFalse((seed.path / 'Pal/Saved').exists())
        self.assertFalse((seed.path / 'custom-unknown').exists())
        self.assertEqual(self.world.read_bytes(), b'world')
        self.assertFalse((self.source / 'current').exists())

    def test_migration_keeps_legacy_save_location_and_selects_verified_copy(self):
        staged = seed_legacy(self.source, self.stage)
        journal = Journal(self.source.parent, owner_uid=os.geteuid())
        selected = migrate_staged(self.source, journal, staged)
        self.assertIsNone(journal.read())
        with open_current(self.source) as (release, _):
            self.assertEqual(release, selected)
        relocated_save = self.stage / selected / 'Pal/Saved/SaveGames/Level.sav'
        self.assertTrue(os.path.samefile(relocated_save, self.world))
        self.assertEqual(self.world.read_bytes(), b'world')
        self.assertEqual(self.binary.read_bytes(), b'payload')

    def test_bootstrap_migrates_once_and_verifies_again_after_recreation(self):
        ops = self.source.parent
        journal = Journal(ops, owner_uid=os.geteuid())
        with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(ops / 'lock'),
                                     'PALWARDEN_LIFECYCLE_STATE_DIR': str(ops / 'lifecycle')}):
            lifecycle.ensure_state()
            def stage(source, store):
                with self.assertRaises(lifecycle.LifecycleError):
                    lifecycle.acquire(timeout=0)
                return seed_legacy(source, store)

            self.assertEqual(bootstrap_release(self.source, journal, stage), '200')
            with open_current(self.source) as (release, _):
                self.assertTrue(release.startswith('200-'))
            self.assertEqual(bootstrap_release(self.source, Journal(ops, owner_uid=os.geteuid()),
                                               lambda *_: self.fail('existing release was restaged')), '200')
            self.assertEqual(self.world.read_bytes(), b'world')

    def test_bootstrap_does_not_call_staging_with_unsafe_lifecycle(self):
        ops = self.source.parent
        journal = Journal(ops, owner_uid=os.geteuid())
        with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(ops / 'lock'),
                                     'PALWARDEN_LIFECYCLE_STATE_DIR': str(ops / 'lifecycle')}):
            lifecycle.ensure_state()
            lock = lifecycle.acquire()
            try:
                lifecycle.write_state('unsafe')
            finally:
                lifecycle.release(lock)
            with self.assertRaisesRegex(BootstrapError, 'idle'):
                bootstrap_release(self.source, journal, lambda *_: self.fail('unsafe state was bypassed'))
        self.assertFalse((self.source / 'current').exists())
        self.assertEqual(list(self.stage.iterdir()), [])

    def test_boot_stage_remains_offline_for_verified_legacy_install(self):
        installer = [sys.executable, '-c', 'raise SystemExit(91)']
        steamlib = self.source / 'linux64/steamclient.so'
        steamlib.parent.mkdir()
        steamlib.write_bytes(b'fixture library')
        staged = prepare_boot_stage(self.source, steamcmd=installer, allow_download=False)
        self.assertEqual(staged.build, '200')
        self.assertEqual(staged.path.parent, self.stage)
        self.assertFalse((staged.path / 'Pal/Saved').exists())
        self.assertEqual((staged.path / 'Pal/Binaries/Linux/steamclient.so').read_bytes(), b'fixture library')
        self.assertFalse((self.source / 'Pal/Binaries/Linux/steamclient.so').exists())

    def test_bootstrap_routes_preparation_to_the_game_account(self):
        receipt = {'path': str(self.stage / '.stage-abcdefgh'), 'build': '200'}
        with patch('palwarden_release_bootstrap.subprocess.run', autospec=True) as run:
            run.return_value.stdout = json.dumps(receipt)
            self.assertEqual(_steam_stage_worker(self.source, steamcmd='/fixture/steamcmd',
                                                allow_download=True, expected='200').build, '200')
            args, kwargs = run.call_args
            self.assertEqual(args[0], ['/command/s6-setuidgid', 'steam', sys.executable, '-m',
                                       'palwarden_release_stage_worker', str(self.source),
                                       '--steamcmd', '/fixture/steamcmd', '--allow-download', '--expected', '200'])
            self.assertEqual(kwargs['env']['HOME'], '/home/steam')
            run.return_value.stdout = '{"path":null,"build":"200"}'
            with self.assertRaises(StagingError):
                _steam_stage_worker(self.source, steamcmd='/fixture/steamcmd',
                                    allow_download=False, expected=None)

    def test_boot_stage_honors_opt_out_and_does_not_reuse_partial_stages(self):
        self.manifest.write_text(self.manifest.read_text().replace('"4"', '"6"'))
        installer = [sys.executable, '-c', 'raise SystemExit(91)']
        with self.assertRaisesRegex(StagingError, 'downloads are disabled'):
            prepare_boot_stage(self.source, steamcmd=installer, allow_download=False)
        with self.assertRaisesRegex(StagingError, 'exit 91'):
            prepare_boot_stage(self.source, steamcmd=installer, allow_download=True,
                               expected='201', reserve_bytes=0)
        first = list(self.stage.iterdir())
        self.assertEqual(len(first), 1)
        with self.assertRaisesRegex(StagingError, 'not empty'):
            prepare_boot_stage(self.source, steamcmd=installer, allow_download=True,
                               expected='201', reserve_bytes=0)
        self.assertEqual(list(self.stage.iterdir()), first)

    def test_interruption_after_pointer_leaves_the_journal_pending(self):
        staged = seed_legacy(self.source, self.stage)
        journal = Journal(self.source.parent, owner_uid=os.geteuid())
        with patch.object(journal, 'complete', side_effect=OSError('fixture')):
            with self.assertRaises(MigrationError):
                migrate_staged(self.source, journal, staged)
        with open_current(self.source) as (release, _):
            self.assertEqual(journal.read().target, release)
        self.assertEqual(self.world.read_bytes(), b'world')

    def test_managed_launcher_uses_the_same_release_for_cwd_and_libraries(self):
        self.binary.write_text('#!/usr/bin/python3\nimport json, os, sys\n'
                               'print(json.dumps([os.getcwd(), os.environ["LD_LIBRARY_PATH"], sys.argv[1:]]))\n')
        selected = migrate_staged(self.source, Journal(self.source.parent, owner_uid=os.geteuid()),
                                  seed_legacy(self.source, self.stage))
        release_dir = self.stage / selected
        cmd = [sys.executable, '-m', 'palwarden_release_launch', str(self.source)]
        loaded = subprocess.run(cmd, capture_output=True, text=True, timeout=5, check=True)
        cwd, paths, argv = json.loads(loaded.stdout)
        self.assertEqual(Path(cwd), release_dir)
        self.assertEqual(paths.split(':'), [str(release_dir / 'linux64'), str(release_dir / 'Pal/Binaries/Linux')])
        self.assertEqual(argv, ['Pal', '-useperfthreads', '-NoAsyncLoadingThread', '-UseMultithreadForDS'])
        saved = release_dir / 'Pal/Saved'
        saved.unlink()
        saved.symlink_to('../../..')
        denied = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        self.assertEqual(denied.returncode, 65)
        self.assertEqual(denied.stdout, '')

    def test_update_check_reads_managed_build_and_does_not_fall_back_to_legacy_apply(self):
        selected = migrate_staged(self.source, Journal(self.source.parent, owner_uid=os.geteuid()),
                                  seed_legacy(self.source, self.stage))
        self.manifest.write_text(self.manifest.read_text().replace('"200"', '"198"'))
        result = self.source.parent / 'installer-called'
        steam = self.source.parent / 'fixture-steamcmd'
        steam.write_text('#!/bin/sh\ncase "$*" in\n  *+app_info_print*)\n'
                         '    printf \'"branches"\\n"public"\\n"buildid" "201"\\n\' ;;\n'
                         '  *) touch "$TEST_INSTALL_LOG"; exit 43 ;;\nesac\n')
        steam.chmod(0o700)
        env = {**os.environ, 'PALWORLD_INSTALL_DIR': str(self.source),
               'PALWORLD_DROP_PRIV': '', 'PALWORLD_STEAMCMD': str(steam),
               'PALWARDEN_OPS_FILE': str(self.source.parent / 'ops.env'),
               'PALWARDEN_LIFECYCLE_LOCK': str(self.source.parent / 'lifecycle.lock'),
               'PALWARDEN_LIFECYCLE_STATE_DIR': str(self.source.parent / 'lifecycle'),
               'PALWARDEN_S6_SVC_DIR': str(self.source.parent / 'no-s6-services'),
               'TEST_INSTALL_LOG': str(result)}
        cmd = ['bash', str(REPO / 'sbin/palworld-update')]
        check = subprocess.run(cmd + ['--check'], env=env, capture_output=True, text=True, timeout=5)
        self.assertEqual(check.returncode, 10, check.stdout + check.stderr)
        self.assertIn('local=200, remote=201', check.stdout)
        apply = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=5)
        self.assertEqual(apply.returncode, 65, apply.stdout + apply.stderr)
        # A recovery preview needs public metadata even if the installed
        # manifest is broken. It may not acquire lifecycle or stage a payload.
        (self.stage / selected / 'steamapps/appmanifest_2394010.acf').unlink()
        env['PALWARDEN_LIFECYCLE_LOCK'] = str(self.source.parent / 'public-probe.lock')
        public = subprocess.run(cmd + ['--public-build'], env=env, capture_output=True, text=True, timeout=5)
        self.assertEqual(public.returncode, 0, public.stderr)
        self.assertEqual(public.stdout, '201\n')
        self.assertFalse(Path(env['PALWARDEN_LIFECYCLE_LOCK']).exists())
        self.assertFalse(result.exists())
        self.assertEqual(self.source.joinpath('current').readlink(), Path('releases') / selected)

    def test_cutover_refuses_when_active_publication_fails(self):
        ops = self.source.parent
        journal = Journal(ops, owner_uid=os.geteuid())
        old = migrate_staged(self.source, journal, seed_legacy(self.source, self.stage))
        self.manifest.write_text(self.manifest.read_text().replace('"200"', '"201"'))
        staged = seed_legacy(self.source, self.stage)
        pins = BackupPins(ops, ops / 'backups', owner_uid=os.geteuid())
        supervisor = SimpleNamespace(state=lambda: SimpleNamespace(
            up=True, wanted=True, normally=True, marked=False))
        with patch.dict(os.environ, {lifecycle.LOCK_ENV: str(ops / 'lock'),
                                     lifecycle.STATE_ENV: str(ops / 'state')}):
            before = lifecycle.ensure_state()
            lock = lifecycle.acquire(timeout=0)
            try:
                with patch.dict(os.environ, lifecycle.ownership_env(lock)), \
                        patch.object(lifecycle, '_atomic_write_state',
                                     side_effect=lifecycle.LifecycleError('injected publication failure')) as publish, \
                        patch('palwarden_release_update.stop') as stop_game:
                    def run(arm):
                        return run_managed_update(
                            self.source, journal, pins, '201', lambda _: staged, supervisor,
                            lambda: self.fail('backed up without durable admission'),
                            wait=1, message='test', startup_timeout=1, before_mutation=arm)

                    with self.assertRaisesRegex(lifecycle.LifecycleError, 'injected publication failure'):
                        _own_update(run)
                    publish.assert_called_once()
                    self.assertEqual(publish.call_args.args[1]['status'], 'active')
                    stop_game.assert_not_called()
                    self.assertEqual(lifecycle.read_state(), before)
                    self.assertEqual(os.readlink(self.source / 'current'), f'releases/{old}')
                    self.assertIsNone(journal.read())
                    self.assertEqual(self.world.read_bytes(), b'world')
                    self.assertFalse((staged.path / 'Pal/Saved').exists())

                # A directory sync can fail after replacement is visible. In
                # that case the controller still cannot proceed to cutover.
                self.manifest.write_text(self.manifest.read_text().replace('"201"', '"202"'))
                staged = seed_legacy(self.source, self.stage)
                steps = []
                real_sync, real_replace = os.fsync, os.replace

                def sync(fd):
                    if stat.S_ISDIR(os.fstat(fd).st_mode):
                        steps.append('directory')
                        raise OSError('injected directory sync failure')
                    steps.append('file')
                    real_sync(fd)

                def replace(src, dst):
                    steps.append('replace')
                    real_replace(src, dst)

                with patch.dict(os.environ, lifecycle.ownership_env(lock)), \
                        patch('palwarden_release_update.stop') as stop_game:
                    def run(arm):
                        # Limit interception to lifecycle publication; the
                        # independent attempt claim uses its own fsyncs.
                        def fail_publication():
                            with patch.object(os, 'fsync', side_effect=sync), \
                                    patch.object(os, 'replace', side_effect=replace):
                                arm()

                        return run_managed_update(
                            self.source, journal, pins, '202', lambda _: staged, supervisor,
                            lambda: self.fail('backed up without confirmed directory sync'),
                            wait=1, message='test', startup_timeout=1, before_mutation=fail_publication)

                    with self.assertRaisesRegex(lifecycle.LifecycleError, 'directory sync failure'):
                        _own_update(run)
                    self.assertEqual(steps, ['file', 'replace', 'directory'])
                    stop_game.assert_not_called()
                    self.assertEqual(lifecycle.read_state()['status'], 'active')
                    self.assertEqual(os.readlink(self.source / 'current'), f'releases/{old}')
                    self.assertIsNone(journal.read())
                    self.assertEqual(self.world.read_bytes(), b'world')
                    self.assertFalse((staged.path / 'Pal/Saved').exists())
            finally:
                lifecycle.release(lock)

    def test_stage_failure_never_stops_game_and_reopen_cannot_repeat_attempt(self):
        ops = self.source.parent
        journal = Journal(ops, owner_uid=os.geteuid())
        old = migrate_staged(self.source, journal, seed_legacy(self.source, self.stage))
        pins = BackupPins(ops, ops / 'backups', owner_uid=os.geteuid())
        state = SimpleNamespace(up=True, wanted=True, normally=True, marked=False)
        supervisor = SimpleNamespace(state=lambda: state)
        attempted = []

        def failed_stage(expected):
            attempted.append(expected)
            raise StagingError('fixture download failed')

        with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(ops / 'lifecycle.lock')}):
            lock = lifecycle.acquire()
            try:
                with patch.dict(os.environ, lifecycle.ownership_env(lock)), \
                        patch('palwarden_release_update.stop') as stop_game:
                    with self.assertRaises(StagingError):
                        run_managed_update(self.source, journal, pins, '201', failed_stage, supervisor,
                                           lambda: self.fail('unexpected backup'), wait=1, message='test',
                                           startup_timeout=1)
                    with self.assertRaisesRegex(ReleaseUpdateError, 'already attempted'):
                        run_managed_update(self.source, Journal(ops, owner_uid=os.geteuid()), pins, '201',
                                           failed_stage, supervisor, lambda: self.fail('unexpected backup'),
                                           wait=1, message='test', startup_timeout=1)
                    with self.assertRaises(StagingError):
                        run_managed_update(self.source, journal, pins, '201', failed_stage, supervisor,
                                           lambda: self.fail('unexpected backup'), wait=1, message='test',
                                           startup_timeout=1, reinstall=True)
                    with self.assertRaisesRegex(ReleaseUpdateError, 'paired rollback'):
                        run_managed_update(self.source, journal, pins, '199', failed_stage, supervisor,
                                           lambda: self.fail('unexpected backup'), wait=1, message='test',
                                           startup_timeout=1, reinstall=True)
                    with self.assertRaisesRegex(ReleaseUpdateError, 'already attempted'):
                        run_managed_update(self.source, journal, pins, '201', failed_stage, supervisor,
                                           lambda: self.fail('unexpected backup'), wait=1, message='test',
                                           startup_timeout=1)
                    stop_game.assert_not_called()
            finally:
                lifecycle.release(lock)
        self.assertEqual(attempted, ['201', '201'])
        with open_current(self.source) as (selected, _):
            self.assertEqual(selected, old)

    def test_reinstall_cli_refuses_unmanaged_and_read_only_combinations(self):
        command = ['bash', str(REPO / 'sbin/palworld-reinstall')]
        env = {**os.environ, 'PALWORLD_INSTALL_DIR': str(self.source), 'PALWARDEN_MODE': 'embedded'}
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 65, result.stdout + result.stderr)
        self.assertIn('managed embedded installation', result.stderr)
        invalid = subprocess.run(command + ['--check'], env=env, capture_output=True, text=True, timeout=5)
        self.assertEqual(invalid.returncode, 64, invalid.stdout + invalid.stderr)

    def test_unverified_restart_issues_one_stop_and_no_second_start(self):
        ops = self.source.parent
        journal = Journal(ops, owner_uid=os.geteuid())
        migrate_staged(self.source, journal, seed_legacy(self.source, self.stage))
        supervisor = SimpleNamespace(state=lambda: SimpleNamespace(up=True, wanted=True, normally=True, marked=False),
                                     finished=lambda: True)
        pins = BackupPins(ops, ops / 'backups', owner_uid=os.geteuid())
        with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(ops / 'lifecycle.lock')}):
            lock = lifecycle.acquire()
            try:
                with patch.dict(os.environ, lifecycle.ownership_env(lock)), \
                        patch('palwarden_release_update.stop') as stop_game, \
                        patch('palwarden_release_update.start', return_value='REST not configured') as start_game, \
                        patch('palwarden_release_update.update_stopped', return_value='201-b12bc34d') as switch:
                    with self.assertRaisesRegex(ReleaseUpdateError, 'readiness and was stopped'):
                        run_managed_update(self.source, journal, pins, '201',
                                           lambda build: StagedRelease(self.stage, build), supervisor,
                                           lambda: self.fail('mocked switch must own the backup'), wait=1,
                                           message='test', startup_timeout=1)
                    self.assertEqual(stop_game.call_count, 2)  # shut down before switch; stop failed candidate
                    start_game.assert_called_once()
                    switch.assert_called_once()
            finally:
                lifecycle.release(lock)

    def test_stopped_reinstall_can_replace_a_broken_release_without_losing_its_save(self):
        self.check_stopped_activation(reinstall=True)

    def test_stopped_update_pairs_the_previous_release_with_a_real_backup(self):
        self.check_stopped_activation(reinstall=False)

    def check_stopped_activation(self, *, reinstall):
        ops = self.source.parent
        journal = Journal(ops, owner_uid=os.geteuid())
        old = migrate_staged(self.source, journal, seed_legacy(self.source, self.stage))
        if reinstall:
            (self.stage / old / 'steamapps/appmanifest_2394010.acf').unlink()
        else:
            self.manifest.write_text(self.manifest.read_text().replace('"200"', '"201"'))
        candidate = seed_legacy(self.source, self.stage)
        backups = ops / 'backups'
        pins = BackupPins(ops, backups, owner_uid=os.geteuid())
        (self.source / 'Pal/Saved/Config').mkdir()
        (self.source / 'Pal/Saved/Config/PalWorldSettings.ini').write_bytes(b'cfg')

        def backup():
            result = subprocess.run(['bash', str(REPO / 'sbin/palworld-backup')],
                                    env={**os.environ, 'PALWORLD_INSTALL_DIR': str(self.source),
                                         'PALWORLD_SAVED_DIR': str(self.source / 'Pal/Saved'),
                                         'PALWARDEN_SAVE_BACKUP_DIR': str(backups)},
                                    capture_output=True, text=True, check=True, timeout=5)
            return Path(result.stdout.strip())

        with patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(ops / 'lifecycle.lock'),
                                     'PALWARDEN_BACKUP_LOCK': str(ops / 'backup.lock')}):
            with self.assertRaisesRegex(ReleaseUpdateError, 'lifecycle'):
                update_stopped(self.source, journal, pins, old, candidate, lambda: True, backup)
            lock = lifecycle.acquire()
            try:
                with patch.dict(os.environ, lifecycle.ownership_env(lock)):
                    with self.assertRaisesRegex(ReleaseUpdateError, 'stopped'):
                        update_stopped(self.source, journal, pins, old, candidate, lambda: False,
                                       lambda: self.fail('backup called while game not stopped'))
                    backups.mkdir(mode=0o750)
                    bad = backups / 'palworld-save-20000101T000000Z.tar.gz'
                    bad.write_bytes(b'not a valid archive')
                    with self.assertRaisesRegex(ReleaseUpdateError, 'valid rollback archive'):
                        update_stopped(self.source, journal, pins, old, candidate, lambda: True, lambda: bad,
                                       reinstall=reinstall)
                    with open_current(self.source) as (selected, _):
                        self.assertEqual(selected, old)
                    new = update_stopped(self.source, journal, pins, old, candidate, lambda: True, backup,
                                         reinstall=reinstall)
            finally:
                lifecycle.release(lock)
        self.assertNotEqual(old, new)
        self.assertTrue(new.startswith('200-' if reinstall else '201-'))
        with tarfile.open(pins.verify(old), 'r:gz') as saved_backup:
            member, = [m for m in saved_backup if m.name.endswith('/Level.sav')]
            with saved_backup.extractfile(member) as body:
                self.assertEqual(body.read(), self.world.read_bytes())
        self.assertEqual(self.world.read_bytes(), b'world')
        self.assertIsNone(journal.read())
        with open_current(self.source) as (selected, _):
            self.assertEqual(selected, new)

    def test_refuses_links_in_payload_without_allocating(self):
        (self.binary.parent / 'alias').symlink_to(self.world)
        with self.assertRaisesRegex(StagingError, 'links or special'):
            seed_legacy(self.source, self.stage)
        self.assertEqual(list(self.stage.iterdir()), [])

    def test_mount_id_change_rejected_even_when_device_is_unchanged(self):
        real_mount_id = palwarden_legacy_seed._mount_id
        binary_dir = self.binary.parent

        def observed_mount(fd):
            actual = real_mount_id(fd)
            if os.path.samestat(os.fstat(fd), binary_dir.stat()):
                return actual + 1
            return actual

        with patch('palwarden_legacy_seed._mount_id', side_effect=observed_mount):
            with self.assertRaisesRegex(StagingError, 'mount boundary'):
                seed_legacy(self.source, self.stage)
        self.assertEqual(list(self.stage.iterdir()), [])

    def test_rejects_incomplete_build_and_insufficient_headroom(self):
        original = self.manifest.read_text()
        self.manifest.write_text(original.replace('"4"', '"6"'))
        with self.assertRaisesRegex(StagingError, 'complete Palworld install'):
            seed_legacy(self.source, self.stage)
        self.manifest.write_text(original)
        with self.assertRaisesRegex(StagingError, 'free space'):
            seed_legacy(self.source, self.stage, reserve_bytes=2**63)
        self.assertEqual(list(self.stage.iterdir()), [])


unittest.main()
PY
