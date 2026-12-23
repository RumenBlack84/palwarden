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

from palwarden_world_writer import WorldWriter, WorldWriterError


class WorldWriterTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.ops = self.base / 'ops'
        self.ops.mkdir(mode=0o700)
        self.saved = self.base / 'server/Pal/Saved'
        self.world = self.saved / 'SaveGames'
        self.world.mkdir(parents=True)
        self.record = self.ops / 'world-writer.json'
        self.store = WorldWriter(self.ops, self.saved, owner_uid=os.geteuid())

    def test_installed_or_attempted_does_not_prove_writer(self):
        self.assertIsNone(self.store.known_build())
        self.store.possible('201-11112222', pid=431, started=8)
        self.assertIsNone(self.store.known_build())
        self.assertFalse(self.store.ready(pid=431, started=9))
        self.assertFalse(self.store.ready(pid=432, started=8))
        self.assertIsNone(self.store.known_build())
        self.assertTrue(self.store.ready(pid=431, started=8))
        self.assertEqual(self.store.known_build(), '201')
        self.store.possible('202-33334444', pid=432, started=9)
        self.assertIsNone(self.store.known_build())
        self.assertFalse(self.store.ready(pid=431, started=8))
        self.assertTrue(self.store.ready(pid=432, started=9))
        self.assertEqual(self.store.known_build(), '202')

    def test_possible_from_earlier_boot_cannot_be_confirmed(self):
        with patch('palwarden_world_writer.read_boot_id', return_value='old'):
            self.store.possible('201-11112222', pid=431, started=8)
        with patch('palwarden_world_writer.read_boot_id', return_value='new'):
            self.assertFalse(self.store.ready(pid=431, started=8))
            self.assertIsNone(self.store.known_build())

    def test_replacement_and_explicit_restore_invalidation_remove_provenance(self):
        self.store.possible('201-11112222', pid=431, started=8)
        self.assertTrue(self.store.ready(pid=431, started=8))
        self.world.rename(self.saved / 'old')
        self.world.mkdir()
        self.assertIsNone(self.store.known_build())
        self.store.possible('202-33334444', pid=432, started=9)
        self.assertTrue(self.store.ready(pid=432, started=9))
        self.store.invalidate()
        self.assertIsNone(self.store.known_build())
        self.assertFalse(self.store.ready(pid=432, started=9))

    def test_alias_and_malformed_writer_records_are_not_authority(self):
        sentinel = self.base / 'untouched'
        sentinel.write_text('evidence')
        self.record.symlink_to(sentinel)
        with self.assertRaises(WorldWriterError):
            self.store.known_build()
        self.assertEqual(sentinel.read_text(), 'evidence')
        self.record.unlink()
        self.record.write_text('{"build":"99999","state":"known"}')
        self.record.chmod(0o600)
        with self.assertRaises(WorldWriterError):
            self.store.known_build()

    def test_possible_sync_failure_cannot_return_success(self):
        with patch('palwarden_world_writer.os.fsync', side_effect=OSError('fixture')):
            with self.assertRaises(WorldWriterError):
                self.store.possible('201-11112222', pid=431, started=8)
        self.assertIsNone(self.store.known_build())


unittest.main()
PY
