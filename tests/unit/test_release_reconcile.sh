#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import palwarden_lifecycle as lifecycle
from palwarden_release_activation import publish_pending
from palwarden_release_journal import Journal, PendingRelease
from palwarden_release_reconcile import ReconcileError, reconcile


class ReconcileTests(unittest.TestCase):
    def setUp(self):
        owned = TemporaryDirectory()
        self.addCleanup(owned.cleanup)
        self.base = Path(owned.name)
        self.root = self.base / 'server'
        self.current = self.root / 'current'
        self.old, self.new = '201-11112222', '202-33334444'
        self.save = self.root / 'Pal/Saved/SaveGames/Level.sav'
        self.save.parent.mkdir(parents=True)
        self.save.write_text('world progress')
        for release in (self.old, self.new):
            path = self.root / 'releases' / release
            binary = path / 'Pal/Binaries/Linux/PalServer-Linux-Shipping'
            binary.parent.mkdir(parents=True)
            for file in (binary, path / 'PalServer.sh'):
                file.touch(mode=0o700)
            (path / 'Pal/Saved').symlink_to('../../../Pal/Saved')
            (path / 'steamapps').mkdir()
            (path / 'steamapps/appmanifest_2394010.acf').write_text(
                '"AppState" { "appid" "2394010" "StateFlags" "4" "buildid" "' + release[:3] + '" }')
        self.current.symlink_to('releases/' + self.old)
        self.journal = Journal(self.base, owner_uid=os.geteuid())
        self.pending = PendingRelease('a' * 32, self.old, self.new)
        self.holder = patch.dict(os.environ, {'PALWARDEN_LIFECYCLE_LOCK': str(self.base / 'lc.lock'),
                                            'PALWARDEN_LIFECYCLE_STATE_DIR': str(self.base / 'lc')})
        self.holder.start()
        self.addCleanup(self.holder.stop)
        lifecycle.ensure_state()
        self.fence = patch('palwarden_release_reconcile.require_maintenance')
        self.fence.start()
        self.addCleanup(self.fence.stop)

    def reconcile(self, accept=None):
        return reconcile(self.root, self.journal, accept=accept)

    def test_only_completes_selected_verified_target_preserving_world_and_unsafe(self):
        self.journal.begin(self.pending)
        publish_pending(self.root, self.journal, self.pending)
        lifecycle.write_state('unsafe', operation='update')
        state = lifecycle.read_state()
        old_save = self.save.stat()
        current = self.current.lstat()
        self.assertEqual(self.reconcile()['status'], 'target_verified')
        self.assertEqual(self.journal.read(), self.pending)
        self.assertEqual(self.reconcile(self.pending.transaction_id)['status'], 'completed')
        self.assertIsNone(self.journal.read())
        self.assertTrue(os.path.samestat(self.current.lstat(), current))
        self.assertEqual(self.current.readlink(), Path('releases') / self.new)
        self.assertTrue(os.path.samestat(self.save.stat(), old_save))
        self.assertEqual(self.save.read_text(), 'world progress')
        self.assertEqual(lifecycle.read_state(), state)

    def test_unpublished_stale_or_broken_target_refused(self):
        self.journal.begin(self.pending)
        self.assertEqual(self.reconcile()['status'], 'publication_not_proven')
        with self.assertRaisesRegex(ReconcileError, 'publication_not_proven'):
            self.reconcile(self.pending.transaction_id)
        publish_pending(self.root, self.journal, self.pending)
        with self.assertRaisesRegex(ReconcileError, 'transaction changed'):
            self.reconcile('b' * 32)
        (self.root / 'releases' / self.new / 'steamapps/appmanifest_2394010.acf').unlink()
        self.assertEqual(self.reconcile()['status'], 'target_unverified')
        with self.assertRaisesRegex(ReconcileError, 'target_unverified'):
            self.reconcile(self.pending.transaction_id)
        self.assertEqual(self.journal.read(), self.pending)

    def test_paired_transaction_never_cleared_by_binary_reconciliation(self):
        pair = PendingRelease('c' * 32, self.old, self.new, 'palworld-save-20261222T020000Z.tar.gz', 'e' * 64)
        self.journal.begin(pair)
        publish_pending(self.root, self.journal, pair)
        self.assertEqual(self.reconcile()['status'], 'paired_requires_review')
        with self.assertRaisesRegex(ReconcileError, 'paired_requires_review'):
            self.reconcile(pair.transaction_id)
        self.assertEqual(self.journal.read(), pair)

    def test_directory_sync_failure_retains_journal(self):
        self.journal.begin(self.pending)
        publish_pending(self.root, self.journal, self.pending)
        with patch('palwarden_release_reconcile.os.fsync', side_effect=OSError('fixture')):
            with self.assertRaises(ReconcileError):
                self.reconcile(self.pending.transaction_id)
        self.assertEqual(self.journal.read(), self.pending)


unittest.main()
PY
