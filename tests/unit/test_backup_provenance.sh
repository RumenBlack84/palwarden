#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import io
import json
import tarfile
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from palwarden_archive import ArchiveError, BACKUP_METADATA, extract_archive, validate_archive


class BackupMetadataTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / 'palworld-save-20261221T000000Z.tar.gz'
        self.metadata = {'version': 1, 'source': 'last-known-world', 'build': '27406539'}

    def write(self, entries=()):
        with tarfile.open(self.archive, 'w:gz') as tf:
            for name, kind, raw in [('SaveGames/Level.sav', tarfile.REGTYPE, b'world'), *entries]:
                member = tarfile.TarInfo(name)
                member.type = kind
                member.size = len(raw)
                tf.addfile(member, io.BytesIO(raw) if raw else None)

    def entry(self, *, data=None, name=BACKUP_METADATA, kind=tarfile.REGTYPE):
        return name, kind, json.dumps(self.metadata).encode() if data is None else data

    def test_metadata_is_returned_but_never_extracted(self):
        self.write([self.entry()])
        self.assertEqual(validate_archive(self.archive)['provenance'], self.metadata)
        dest = self.root / 'restored'
        self.assertEqual(extract_archive(self.archive, dest)['provenance'], self.metadata)
        self.assertEqual((dest / 'SaveGames/Level.sav').read_bytes(), b'world')
        self.assertEqual({p.name for p in dest.iterdir()}, {'SaveGames'})

    def test_legacy_archive_has_unknown_provenance(self):
        self.write()
        self.assertIsNone(validate_archive(self.archive)['provenance'])

    def test_installed_build_is_not_reported_as_world_provenance(self):
        self.metadata['source'] = 'installed-only'
        self.write([self.entry()])
        self.assertEqual(validate_archive(self.archive)['provenance']['source'], 'installed-only')

    def test_duplicate_malformed_link_oversize_and_subpath_are_rejected(self):
        cases = ([self.entry(), self.entry()], [self.entry(data=b'x' * 8192)],
                 [self.entry(data=b'{"version":1,"version":1,"source":"unknown","build":null}')],
                 [self.entry(data=b'{"version":true,"source":"unknown","build":null}')],
                 [self.entry(data=b'{"version":1,"source":"unknown","build":"200"}')],
                 [self.entry(data=b'', kind=tarfile.SYMTYPE)], [self.entry(data=b'', kind=tarfile.DIRTYPE)],
                 [self.entry(name=f'{BACKUP_METADATA}/nested')])
        for entries in cases:
            with self.subTest(entries=[e[:2] for e in entries]):
                self.write(entries)
                with self.assertRaises(ArchiveError):
                    validate_archive(self.archive)


unittest.main()
PY
