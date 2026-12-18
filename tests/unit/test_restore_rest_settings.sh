#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -eu
cd "$(dirname "$0")/../.."
PYTHONPATH=lib python3 -B - <<'PY'
import os
import tempfile
from pathlib import Path
from palwarden_restore_rest import prepare, RestoreSettingsError

with tempfile.TemporaryDirectory() as root:
    d = Path(root)
    env = d / 'runtime.env'
    env.write_text('REST_API_ENABLED=True\nREST_API_PORT=8217\nADMIN_PASSWORD="fixture\\$new\\`value"\n')
    stage = d / 'stage'
    stage.mkdir()
    ini = stage / 'Config/LinuxServer/PalWorldSettings.ini'
    fd = os.open(stage, os.O_DIRECTORY)
    try:
        prepare(fd, env)
        assert 'AdminPassword="fixture$new`value"' in ini.read_text()
        assert 'RESTAPIPort=8217' in ini.read_text()
        ini.write_text('[/Script/Pal.PalGameWorldSettings]\nOptionSettings=(ServerName="Archived, World",DenyTechnologyList=,AdminPassword="old")\n')
        prepare(fd, env)
        assert 'ServerName="Archived, World"' in ini.read_text()
        assert 'DenyTechnologyList=,' in ini.read_text()
        assert 'AdminPassword="old"' not in ini.read_text()
        env.write_text('REST_API_ENABLED=True\nADMIN_PASSWORD=\n')
        before = ini.read_bytes()
        try:
            prepare(fd, env)
        except RestoreSettingsError:
            pass
        else:
            raise AssertionError('enabled REST without credential was not rejected')
        assert ini.read_bytes() == before
        env.write_text('REST_API_ENABLED=False\n')
        prepare(fd, env)
        assert 'RESTAPIEnabled=False' in ini.read_text()
        env.unlink()
        before = ini.read_bytes()
        prepare(fd, env)
        assert ini.read_bytes() == before
        env.write_text('REST_API_ENABLED=True\nADMIN_PASSWORD=fixture\n')
        for bad in ('not an ini', '[/Script/Pal.PalGameWorldSettings]\nOptionSettings=(RESTAPIPort=1,restapiport=2)'):
            ini.write_text(bad)
            try:
                prepare(fd, env)
            except RestoreSettingsError:
                pass
            else:
                raise AssertionError('invalid staged config was not rejected')
            assert ini.read_text() == bad
        ini.unlink()
        other = d / 'not-staged.ini'
        other.write_text('untouched')
        ini.symlink_to(other)
        try:
            prepare(fd, env)
        except RestoreSettingsError:
            pass
        else:
            raise AssertionError('staged symlink was not rejected')
        assert other.read_text() == 'untouched'
    finally:
        os.close(fd)
print('Restore REST settings fixture passed')
PY
