#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import os
import stat
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from palwarden_recovery_confirmations import ConfirmationError, Confirmations


class ConfirmationTests(unittest.TestCase):
    def setUp(self):
        work = TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.ops = Path(work.name)
        self.key = 'a' * 32
        self.gen = 'b' * 32
        self.binding = '202.' + '8' * 64
        self.target = '201-01234567'
        self.boot = '00000000-0000-4000-8000-000000000001'
        clocks = patch.multiple('palwarden_recovery_confirmations.wake',
                                read_boot_id=lambda: self.boot,
                                read_boottime_ns=lambda: self.now)
        self.now = 10_000_000_000
        clocks.start()
        self.addCleanup(clocks.stop)

    def store(self):
        return Confirmations(self.ops, owner_uid=os.geteuid())

    def issue(self):
        self.store().issue(self.key, 'reinstall', self.gen, self.target, self.binding)

    def consume(self, kind='reinstall', generation=None):
        return self.store().consume(self.key, kind, generation or self.gen)

    def test_one_use_persists_and_cannot_be_transferred_to_another_action(self):
        self.issue()
        with self.assertRaises(ConfirmationError):
            self.consume('rollback')
        self.assertEqual(self.consume(), (self.target, self.binding))
        with self.assertRaises(ConfirmationError):
            self.consume()

    def test_two_connections_cannot_redeem_the_same_preview(self):
        self.issue()
        def attempt(_):
            try:
                return self.consume()
            except ConfirmationError:
                return None
        with ThreadPoolExecutor(2) as pool:
            self.assertCountEqual(list(pool.map(attempt, range(2))), [(self.target, self.binding), None])

    def test_expired_or_rotated_previews_are_ineligible(self):
        self.issue()
        with self.assertRaises(ConfirmationError):
            self.consume(generation='c' * 32)
        self.now += 300_000_000_000
        with self.assertRaises(ConfirmationError):
            self.consume()
        self.issue()  # only expired rows can be reclaimed
        self.boot = '00000000-0000-4000-8000-000000000002'
        with self.assertRaises(ConfirmationError):
            self.consume()

    def test_issuer_cannot_replace_a_live_preview(self):
        self.issue()
        with self.assertRaises(ConfirmationError):
            self.store().issue(self.key, 'reinstall', self.gen, self.target, '203.' + '9' * 64)
        self.assertEqual(self.consume(), (self.target, self.binding))

    def test_private_store_refuses_symlink_or_writeable_parent(self):
        self.ops.chmod(0o777)
        with self.assertRaises(ConfirmationError):
            self.issue()
        self.ops.chmod(0o700)
        private = self.ops / 'recovery-previews'
        private.symlink_to(self.ops)
        with self.assertRaises(ConfirmationError):
            self.issue()
        private.unlink()
        self.issue()
        self.assertEqual(stat.S_IMODE(private.stat().st_mode), 0o700)


unittest.main()
PY
