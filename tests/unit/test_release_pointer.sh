#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
import os

from palwarden_release_pointer import InvalidPointer, open_current, release_id


class PointerTests(unittest.TestCase):
    def test_relative_release_target(self):
        self.assertEqual(release_id('releases/27406539-a12bc34d'), '27406539-a12bc34d')

    def test_outside_ambiguous_and_malformed_targets(self):
        for target in (
            '/releases/27406539-a12bc34d', '../releases/27406539-a12bc34d',
            'releases/../Pal/Saved', 'releases//27406539-a12bc34d',
            'releases/27406539-a12bc34d/', 'releases/./27406539-a12bc34d',
            'releases/27406539-A12BC34D', 'releases/027406539-a12bc34d',
            'releases/27406539-a12bc34d\n', 'releases/0-a12bc34d', '',
        ):
            with self.subTest(target=target), self.assertRaises(InvalidPointer):
                release_id(target)


class ActiveDirectoryTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / 'gamefiles'
        self.target = 'releases/27406539-a12bc34d'
        self.active = self.root / self.target
        self.active.mkdir(parents=True)
        self.pointer = self.root / 'current'
        self.pointer.symlink_to(self.target)

    def test_selection_fd_stays_with_selected_release(self):
        (self.active / 'marker').write_bytes(b'old')
        new = self.root / 'releases/27406540-1234abcd'
        new.mkdir()
        (new / 'marker').write_bytes(b'new')
        replacement = self.root / '.next'
        replacement.symlink_to(new.relative_to(self.root))
        with open_current(self.root) as (identifier, fd):
            self.assertEqual(identifier, '27406539-a12bc34d')
            replacement.replace(self.pointer)
            with os.fdopen(os.open('marker', os.O_RDONLY, dir_fd=fd), 'rb') as marker:
                self.assertEqual(marker.read(), b'old')
        with self.assertRaises(OSError):
            os.fstat(fd)
        with open_current(self.root) as (identifier, _):
            self.assertEqual(identifier, '27406540-1234abcd')

    def test_no_pointer_refuses_selection(self):
        self.pointer.unlink()
        with self.assertRaises(InvalidPointer), open_current(self.root):
            self.fail('a missing pointer must not select a legacy release')

    def test_symlink_release_directory_refused(self):
        self.active.rmdir()
        self.active.symlink_to(self.root)
        with self.assertRaises(InvalidPointer), open_current(self.root):
            self.fail('a release directory symlink must not be followed')

    def test_symlink_releases_parent_refused(self):
        store = self.root / 'releases'
        outside = self.root.parent / 'outside'
        store.rename(outside)
        store.symlink_to(outside)
        with self.assertRaises(InvalidPointer), open_current(self.root):
            self.fail('a store symlink must not be followed')


unittest.main()
PY
