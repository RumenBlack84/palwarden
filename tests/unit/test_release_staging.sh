#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from palwarden_release_staging import StagingError, stage_install


INSTALLER = '''
import pathlib, sys
mode, force, path, *args = sys.argv[1:]
assert force == '+force_install_dir' and args == ['+login', 'anonymous', '+app_update', '2394010', 'validate', '+quit']
stage = pathlib.Path(path)
assert not list(stage.iterdir())
(stage / 'steamapps').mkdir()
(stage / 'Pal/Binaries/Linux').mkdir(parents=True)
for name in ('PalServer.sh', 'Pal/Binaries/Linux/PalServer-Linux-Shipping'):
    (stage / name).write_text('synthetic payload')
    (stage / name).chmod(0o755)
build = 199 if mode == 'stale' else 200
(stage / 'steamapps/appmanifest_2394010.acf').write_text(
    f'"AppState" {{ "appid" "2394010" "StateFlags" "4" "buildid" "{build}" }}')
if mode == 'save-link':
    (stage / 'Pal/Saved').symlink_to(stage.parent.parent / 'live-saves')
sys.exit(8 if mode == 'failed' else 0)
'''


class StagingTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.stages = root / 'stages'
        self.stages.mkdir()
        self.live = root / 'live'
        self.live.mkdir()
        self.pointer = root / 'current'
        self.pointer.symlink_to('live')
        self.saves = root / 'live-saves'
        self.saves.mkdir()
        (self.saves / 'Level.sav').write_bytes(b'original')
        self.addCleanup(self.check_live)

    def check_live(self):
        self.assertEqual(self.pointer.readlink(), Path('live'))
        self.assertEqual(list(self.live.iterdir()), [])
        self.assertEqual((self.saves / 'Level.sav').read_bytes(), b'original')

    def stage(self, mode):
        return stage_install(self.stages, [sys.executable, '-c', INSTALLER, mode], expected='200')

    def test_clean_verified_install_is_not_promoted(self):
        result = self.stage('ok')
        self.assertEqual(result.build, '200')
        self.assertEqual(result.path.parent, self.stages)
        self.assertTrue((result.path / 'PalServer.sh').is_file())
        self.assertFalse((result.path / 'Pal/Saved').exists())

    def test_failed_exit_refuses_even_complete_payload(self):
        with self.assertRaisesRegex(StagingError, 'exit 8'):
            self.stage('failed')
        self.assertEqual(len(list(self.stages.iterdir())), 1)

    def test_wrong_build_and_save_alias_are_refused(self):
        for mode, message in [('stale', 'expected build 200'), ('save-link', 'save path')]:
            with self.subTest(mode=mode), self.assertRaisesRegex(StagingError, message):
                self.stage(mode)

    def test_noncanonical_expected_build_creates_nothing(self):
        with self.assertRaises(StagingError):
            stage_install(self.stages, [sys.executable, '-c', 'raise SystemExit(0)'], expected='0200')
        self.assertEqual(list(self.stages.iterdir()), [])

    def test_timeout_and_aliased_stage_parent_refuse(self):
        alias = self.stages.parent / 'alias'
        alias.symlink_to(self.stages)
        with self.assertRaisesRegex(StagingError, 'real directory'):
            stage_install(alias, [sys.executable, '-c', 'raise SystemExit(0)'], expected='200')
        self.assertEqual(list(self.stages.iterdir()), [])
        with self.assertRaisesRegex(StagingError, 'timed out'):
            stage_install(self.stages, [sys.executable, '-c', 'import time; time.sleep(10)'],
                          expected='200', timeout=0.1)


unittest.main()
PY
