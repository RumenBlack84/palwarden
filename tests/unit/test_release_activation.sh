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

from palwarden_release_activation import ActivationError, publish_pending
from palwarden_release_journal import Journal, PendingRelease
from palwarden_release_pointer import open_current


class PublicationTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        self.game = base / 'gamefiles'
        self.old = '27406539-a12bc34d'
        self.new = '27406540-b12bc34d'
        for release in (self.old, self.new):
            (self.game / 'releases' / release).mkdir(parents=True)
        self.active = self.game / 'current'
        self.active.symlink_to(f'releases/{self.old}')
        self.pending = PendingRelease('a' * 32, self.old, self.new)
        ops = base / 'ops'
        ops.mkdir(mode=0o700)
        self.journal = Journal(ops, owner_uid=os.geteuid())

    def test_publication_keeps_journal_and_previous_files(self):
        self.journal.begin(self.pending)
        publish_pending(self.game, self.journal, self.pending)
        with open_current(self.game) as (release, _):
            self.assertEqual(release, self.new)
        self.assertTrue((self.game / 'releases' / self.old).is_dir())
        self.assertEqual(self.journal.read(), self.pending)

    def test_no_record_and_wrong_record_cannot_publish(self):
        with self.assertRaisesRegex(ActivationError, 'journal'):
            publish_pending(self.game, self.journal, self.pending)
        self.journal.begin(PendingRelease('b' * 32, self.old, self.new))
        with self.assertRaisesRegex(ActivationError, 'journal'):
            publish_pending(self.game, self.journal, self.pending)
        self.assertEqual(self.active.readlink(), Path('releases') / self.old)

    def test_stale_predecessor_and_linked_target_are_refused(self):
        self.journal.begin(self.pending)
        self.active.unlink()
        with self.assertRaisesRegex(ActivationError, 'predecessor'):
            publish_pending(self.game, self.journal, self.pending)
        self.assertFalse(self.active.exists())
        self.active.symlink_to(f'releases/{self.old}')
        target = self.game / 'releases' / self.new
        target.rmdir()
        target.symlink_to(self.old)
        with self.assertRaises(ActivationError):
            publish_pending(self.game, self.journal, self.pending)
        self.assertEqual(self.active.readlink(), Path('releases') / self.old)

    def test_initial_selection_requires_actual_absence(self):
        pending = PendingRelease('b' * 32, None, self.new)
        self.journal.begin(pending)
        self.active.unlink()
        self.active.symlink_to('missing')
        with self.assertRaises(ActivationError):
            publish_pending(self.game, self.journal, pending)
        self.assertEqual(self.active.readlink(), Path('missing'))
        self.active.unlink()
        publish_pending(self.game, self.journal, pending)
        self.assertEqual(self.active.readlink(), Path('releases') / self.new)

    def test_sync_failure_leaves_pending_switch_fenced(self):
        self.journal.begin(self.pending)
        real_fsync = os.fsync

        def fail_mount_sync(fd):
            if os.path.samestat(os.fstat(fd), self.game.stat()):
                raise OSError('fixture')
            real_fsync(fd)

        with patch('palwarden_release_activation.os.fsync', side_effect=fail_mount_sync):
            with self.assertRaises(ActivationError):
                publish_pending(self.game, self.journal, self.pending)
        self.assertEqual(self.journal.read(), self.pending)
        self.assertEqual(self.active.readlink(), Path('releases') / self.new)
        self.assertEqual({path.name for path in self.game.iterdir()}, {'current', 'releases'})


unittest.main()
PY
