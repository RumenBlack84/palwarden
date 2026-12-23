#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - "$DIR/../.." <<'PY'
import os
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from palwarden_release_journal import Journal, JournalError, PendingRelease, require_clear


REPO = Path(sys.argv.pop()).resolve()


class JournalTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.ops = Path(tmp.name)
        self.record = self.ops / 'release-transaction.json'
        self.pending = PendingRelease('a' * 32, '27406539-a12bc34d', '27406540-b12bc34d')

    def journal(self):
        return Journal(self.ops, owner_uid=os.geteuid())

    def test_pending_survives_reopen_and_is_never_overwritten(self):
        self.assertIsNone(self.journal().read())
        require_clear(self.journal())
        self.journal().begin(self.pending)
        with self.assertRaisesRegex(JournalError, 'pending'):
            require_clear(self.journal())
        self.assertEqual(self.journal().read(), self.pending)
        self.assertEqual(self.record.stat().st_mode & 0o777, 0o600)
        with self.assertRaises(JournalError):
            self.journal().begin(PendingRelease('b' * 32, None, '27406541-c12bc34d'))
        self.assertEqual(self.journal().read(), self.pending)
        self.assertEqual(list(self.ops.iterdir()), [self.record])

    def test_untrusted_record_is_never_treated_as_absent(self):
        for payload in (b'', b'{}', b'null', b'x' * 8192,
                        b'{"version":1,"version":1,"transaction_id":"a","previous":null,"target":"a"}'):
            with self.subTest(payload=payload[:64]):
                self.record.write_bytes(payload)
                self.record.chmod(0o600)
                with self.assertRaises(JournalError):
                    self.journal().read()

    def test_completion_only_removes_matching_transaction(self):
        self.journal().begin(self.pending)
        different = PendingRelease('b' * 32, None, '27406541-c12bc34d')
        with self.assertRaises(JournalError):
            self.journal().complete(different)
        self.assertEqual(self.journal().read(), self.pending)
        self.journal().complete(self.pending)
        self.assertIsNone(self.journal().read())

    def test_file_mode_and_directory_mode_are_checked(self):
        self.journal().begin(self.pending)
        self.record.chmod(0o660)
        with self.assertRaises(JournalError):
            self.journal().read()
        self.record.chmod(0o600)
        self.ops.chmod(0o770)
        with self.assertRaises(JournalError):
            self.journal().read()

    def test_dangling_link_and_fifo_fail_closed_without_blocking(self):
        self.record.symlink_to('missing')
        with self.assertRaises(JournalError):
            self.journal().read()
        self.record.unlink()
        os.mkfifo(self.record, 0o600)
        with self.assertRaises(JournalError):
            self.journal().read()

    def test_unsynced_body_not_published(self):
        with patch('palwarden_release_journal.os.fsync', side_effect=OSError('fixture')):
            with self.assertRaises(JournalError):
                self.journal().begin(self.pending)
        self.assertIsNone(self.journal().read())
        self.assertEqual(list(self.ops.iterdir()), [])

    def test_uncertain_publication_leaves_pending_record_for_reconciliation(self):
        real_fsync = os.fsync

        def fail_directory_sync(fd):
            if os.path.samestat(os.fstat(fd), self.ops.stat()):
                raise OSError('fixture')
            real_fsync(fd)

        with patch('palwarden_release_journal.os.fsync', side_effect=fail_directory_sync):
            with self.assertRaises(JournalError):
                self.journal().begin(self.pending)
        self.assertEqual(self.journal().read(), self.pending)


class CallerTests(unittest.TestCase):
    def test_boot_check_distinguishes_new_and_managed_installations(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            state = root / 'state.json'
            env = {**os.environ, 'PALWARDEN_LIFECYCLE_STATE_DIR': temp}
            check = [sys.executable, '-m', 'palwarden_lifecycle', 'boot-check']

            def result(*options):
                return subprocess.run(check + list(options), env=env, capture_output=True,
                                      text=True, timeout=5).returncode

            self.assertEqual(result('--allow-uninitialized'), 0)
            self.assertEqual(result(), 65)
            state.write_text('{"status":"idle","generation":"existing"}')
            state.chmod(0o644)
            self.assertEqual(result(), 0)
            state.chmod(0o666)
            self.assertEqual(result(), 65)
            state.unlink()
            state.symlink_to(root / 'missing')
            self.assertEqual(result('--allow-uninitialized'), 65)

    def test_non_idle_lifecycle_with_clear_journal_routes_to_diagnostics_before_setup(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            state_dir = root / 'lifecycle'
            state_dir.mkdir()
            state = state_dir / 'state.json'
            mkdir = root / 'mkdir'
            mkdir.write_text('#!/bin/sh\n[ "$*" = "-p /etc/palworld" ] || exit 94\nexit 93\n')
            mkdir.chmod(0o700)
            python = root / 'python3'
            python.write_text('#!/bin/sh\ncase "$*" in\n'
                              '"-m palwarden_release_journal"|"-m palwarden_boot_maintenance mark") exit 0;;\n'
                              'esac\n'
                              f'exec "{sys.executable}" "$@"\n')
            python.chmod(0o700)
            for raw in ('{"status":"unsafe","generation":"existing"}',
                        '{"status":"active","generation":"existing"}', '{'):
                with self.subTest(state=raw):
                    state.write_text(raw)
                    result = subprocess.run(
                        ['bash', str(REPO / 'docker/entrypoint.sh')],
                        env={**os.environ, 'PALWARDEN_MODE': 'embedded',
                             'PALWORLD_INSTALL_DIR': str(root / 'install'),
                             'PALWARDEN_LIFECYCLE_STATE_DIR': str(state_dir),
                             'PATH': f'{root}:{os.environ["PATH"]}'},
                        capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(result.returncode, 93, result.stdout + result.stderr)
                    self.assertIn('diagnostic-only maintenance', result.stdout)
                    self.assertEqual(state.read_text(), raw)

    def test_supervisor_checks_boot_marker_without_environment_flag(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            python = root / 'python3'
            python.write_text('#!/bin/sh\ncase "$*" in\n'
                              '"-m palwarden_release_journal") exit 0;;\n'
                              '"-m palwarden_boot_maintenance allow-launch") exit 65;;\n'
                              '*) exit 94;;\nesac\n')
            python.chmod(0o700)
            result = subprocess.run(
                ['bash', str(REPO / 'docker/s6-rc.d/palworld-server/run')],
                env={**os.environ, 'PALWARDEN_BOOT_MAINTENANCE': '',
                     'PATH': f'{root}:{os.environ["PATH"]}'},
                capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(result.returncode, 65, result.stdout + result.stderr)

    def test_supervisor_refuses_read_only_maintenance(self):
        result = subprocess.run(
            ['bash', str(REPO / 'docker/s6-rc.d/palworld-server/run')],
            env={**os.environ, 'PALWARDEN_BOOT_MAINTENANCE': '1'},
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertIn('read-only boot maintenance', result.stderr)

    def test_damaged_managed_install_reaches_management_setup(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            install = root / 'install'
            install.mkdir()
            (install / 'current').symlink_to('releases/missing')
            ops_file = root / 'palwarden.env'
            # Stop the real entrypoint at the first management setup write;
            # this fixture must never touch the host's /etc/palworld.
            mkdir = root / 'mkdir'
            mkdir.write_text('#!/bin/sh\n[ "$*" = "-p /etc/palworld" ] || exit 94\nexit 93\n')
            mkdir.chmod(0o700)
            # Simulate a trusted empty journal and a refused managed release
            # without needing root-owned paths on a non-root test host.
            python = root / 'python3'
            python.write_text('#!/bin/sh\ncase "$*" in\n'
                              '"-m palwarden_release_journal") exit 0;;\n'
                              '"-m palwarden_lifecycle boot-check") exit 0;;\n'
                              '"-m palwarden_release_bootstrap "*) exit 65;;\n'
                              '"-m palwarden_boot_maintenance mark") exit 0;;\n'
                              '*) exit 94;;\nesac\n')
            python.chmod(0o700)
            result = subprocess.run(
                ['bash', str(REPO / 'docker/entrypoint.sh')],
                env={**os.environ, 'PALWARDEN_MODE': 'embedded',
                     'PALWORLD_INSTALL_DIR': str(install), 'PALWARDEN_OPS_FILE': str(ops_file),
                     'PALWARDEN_LIFECYCLE_STATE_DIR': str(root / 'lifecycle'),
                     'PALWARDEN_LIFECYCLE_LOCK': str(root / 'lifecycle.lock'),
                     'PATH': f'{root}:{os.environ["PATH"]}'},
                capture_output=True, text=True, timeout=8,
            )
            self.assertEqual(result.returncode, 93, result.stdout + result.stderr)
            self.assertIn('recovery-only maintenance', result.stdout, result.stderr)
            self.assertEqual(os.readlink(install / 'current'), 'releases/missing')

    def test_unreadable_journal_routes_to_diagnostics_but_supervisor_still_refuses(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            not_directory = root / 'unavailable-ops'
            not_directory.touch()
            mutator = root / 'mkdir'
            mutator.write_text('#!/bin/sh\n[ "$*" = "-p /etc/palworld" ] || exit 94\nexit 93\n')
            mutator.chmod(0o700)
            # Use the actual journal reader for the bad directory. Stub only
            # the production /run marker so this case has no host side effects.
            python = root / 'python3'
            python.write_text('#!/bin/sh\n[ "$*" != "-m palwarden_boot_maintenance mark" ] || exit 0\n'
                              f'exec "{sys.executable}" "$@"\n')
            python.chmod(0o700)
            with self.subTest(caller='entrypoint'):
                result = subprocess.run(
                    ['bash', str(REPO / 'docker/entrypoint.sh')],
                    env={**os.environ, 'PALWARDEN_MODE': 'embedded',
                         'PALWARDEN_OPS_FILE': str(not_directory / 'palwarden.env'),
                         'PATH': f'{root}:{os.environ["PATH"]}'},
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(result.returncode, 93, result.stdout + result.stderr)
                self.assertIn('diagnostic-only maintenance', result.stdout)
                self.assertEqual(not_directory.read_bytes(), b'')
                self.assertIn('could not read release journal', result.stderr)
            with self.subTest(caller='supervisor'):
                result = subprocess.run(
                    ['bash', str(REPO / 'docker/s6-rc.d/palworld-server/run')],
                    cwd=root, env={**os.environ,
                                   'PALWARDEN_OPS_FILE': str(not_directory / 'palwarden.env')},
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(result.returncode, 65, result.stdout + result.stderr)
                self.assertIn('could not read release journal', result.stderr)


unittest.main()
PY
