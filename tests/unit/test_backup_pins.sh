#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - "$DIR/../../sbin/palworld-backups" <<'PY'
import fcntl
import hashlib
import io
import os
import subprocess
import sys
import tarfile
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from palwarden_backup_pins import BackupPins, PinError


TOOL = Path(sys.argv.pop()).resolve()


class PinTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.ops = root / 'ops'
        self.ops.mkdir(mode=0o750)
        self.backups = root / 'backups'
        self.backups.mkdir(mode=0o750)
        self.archive = self.backups / 'palworld-save-20261221T020355Z.tar.gz'
        with tarfile.open(self.archive, 'w:gz') as tf:
            member = tarfile.TarInfo('SaveGames/Level.sav')
            member.size = 5
            tf.addfile(member, io.BytesIO(b'world'))
        self.release = '27406539-a12bc34d'
        self.pins = BackupPins(self.ops, self.backups, owner_uid=os.geteuid())

    def test_new_reader_sees_pinned_archive_and_exact_pair(self):
        self.assertEqual(self.pins.protected_names(), set())
        self.pins.pin(self.release, self.archive.name)
        reopened = BackupPins(self.ops, self.backups, owner_uid=os.geteuid())
        self.assertEqual(reopened.protected_names(), {self.archive.name})
        self.assertEqual(reopened.verify(self.release), self.archive)
        self.assertEqual(reopened.verified_pair(self.release),
                         (self.archive, hashlib.sha256(self.archive.read_bytes()).hexdigest()))
        with self.assertRaises(PinError):
            reopened.pin(self.release, self.archive.name)

    def test_same_name_replacement_and_in_place_write_are_ineligible(self):
        self.pins.pin(self.release, self.archive.name)
        with self.archive.open('r+b') as stream:
            stream.seek(-1, os.SEEK_END)
            stream.write(b'Z')
        with self.assertRaises(PinError):
            self.pins.verify(self.release)
        replacement = self.archive.with_suffix('.new')
        replacement.write_bytes(self.archive.read_bytes())
        replacement.replace(self.archive)
        with self.assertRaises(PinError):
            self.pins.verify(self.release)
        self.assertEqual(self.pins.protected_names(), {self.archive.name})

    def test_departure_uses_newest_pair_and_retains_the_previous_protection(self):
        self.pins.pin(self.release, self.archive.name)
        fresh = self.backups / 'palworld-save-20261222T020355Z.tar.gz'
        with tarfile.open(fresh, 'w:gz') as tf:
            member = tarfile.TarInfo('SaveGames/Level.sav')
            member.size = 7
            tf.addfile(member, io.BytesIO(b'changed'))
        self.pins.pin_departure(self.release, fresh.name)
        reopened = BackupPins(self.ops, self.backups, owner_uid=os.geteuid())
        self.assertEqual(reopened.verify(self.release), fresh)
        self.assertEqual(reopened.protected_names(), {self.archive.name, fresh.name})
        with self.assertRaises(PinError):
            self.pins.pin_departure(self.release, self.archive.name)
        self.assertEqual(reopened.verify(self.release), fresh)
        os.utime(self.archive, (1, 1))
        (self.ops / 'backup.env').write_text('BACKUP_KEEP_MIN=1\nBACKUP_RETENTION_DAYS=1\n')
        self.assertNotEqual(self.manage('--delete', self.archive.name).returncode, 0)
        self.assertEqual(self.manage('--prune').returncode, 0)
        self.assertTrue(self.archive.exists())
        fresh.unlink()
        with self.assertRaises(PinError):
            reopened.verify(self.release)  # no fallback to older progress

    def test_interrupted_repin_keeps_original_selection_and_protection(self):
        self.pins.pin(self.release, self.archive.name)
        fresh = self.backups / 'palworld-save-20261222T020355Z.tar.gz'
        fresh.write_bytes(self.archive.read_bytes())
        with patch('palwarden_backup_pins.os.replace', side_effect=OSError('before publication')):
            with self.assertRaises(PinError):
                self.pins.pin_departure(self.release, fresh.name)
        self.assertEqual(self.pins.verify(self.release), self.archive)
        self.assertEqual(self.pins.protected_names(), {self.archive.name})

    def test_unreadable_pin_data_never_becomes_empty_protection(self):
        self.pins.pin(self.release, self.archive.name)
        record, = (self.ops / 'rollback-pins').iterdir()
        record.write_text('{}')
        with self.assertRaises(PinError):
            self.pins.protected_names()
        record.unlink()
        record.symlink_to(self.archive)
        with self.assertRaises(PinError):
            self.pins.protected_names()


    def manage(self, *args):
        env = {**os.environ, 'PALWARDEN_OPS_FILE': str(self.ops / 'palwarden.env'),
               'PALWARDEN_SAVE_BACKUP_DIR': str(self.backups),
               'PALWORLD_BACKUP_SCHEDULE': str(self.ops / 'backup.env'),
               'PALWARDEN_BACKUP_LOCK': str(self.ops / 'backup.lock'),
               'PALWARDEN_BACKUP_LOCK_WAIT': '0'}
        return subprocess.run([sys.executable, str(TOOL), *args], env=env,
                              capture_output=True, text=True, timeout=5)

    def test_operator_and_scheduler_cannot_remove_the_paired_backup(self):
        self.pins.pin(self.release, self.archive.name)
        unpinned = self.backups / 'palworld-save-20261220T020355Z.tar.gz'
        unpinned.write_bytes(self.archive.read_bytes())
        newest = self.backups / 'palworld-save-20261222T020355Z.tar.gz'
        newest.write_bytes(self.archive.read_bytes())
        for path in (self.archive, unpinned, newest):
            os.utime(path, (1, 1))
        (self.ops / 'backup.env').write_text('BACKUP_KEEP_MIN=1\nBACKUP_RETENTION_DAYS=1\n')
        deleted = self.manage('--delete', self.archive.name)
        self.assertNotEqual(deleted.returncode, 0)
        self.assertIn('pinned', deleted.stderr)
        pruned = self.manage('--prune')
        self.assertEqual(pruned.returncode, 0, pruned.stderr)
        self.assertTrue(self.archive.exists())
        self.assertFalse(unpinned.exists())
        self.assertTrue(newest.exists())

    def test_cli_cannot_delete_while_backup_lock_is_held(self):
        lock = os.open(self.ops / 'backup.lock', os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            refused = self.manage('--delete', self.archive.name)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn('backup lock', refused.stderr)
            self.assertTrue(self.archive.exists())
        finally:
            os.close(lock)

    def test_invalid_pin_storage_blocks_cli_removal(self):
        self.pins.pin(self.release, self.archive.name)
        record, = (self.ops / 'rollback-pins').iterdir()
        record.write_text('{}')
        for mode in (('--delete', self.archive.name), ('--prune',)):
            with self.subTest(mode=mode):
                rejected = self.manage(*mode)
                self.assertNotEqual(rejected.returncode, 0)
                self.assertIn('rollback pin', rejected.stderr)
                self.assertTrue(self.archive.exists())


unittest.main()
PY
