#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
result=$(PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
import os
from pathlib import Path
from tempfile import TemporaryDirectory

from palwarden_boot_maintenance import (MaintenanceError, clear_maintenance, mark_maintenance,
                                        require_maintenance, require_normal_boot)

with TemporaryDirectory() as tmp:
    parent = Path(tmp)
    fence = parent / 'maintenance'
    def refuse():
        try:
            require_maintenance(fence)
        except MaintenanceError:
            return
        raise AssertionError('untrusted or missing fence was accepted')

    refuse()
    require_normal_boot(fence)
    mark_maintenance(fence)
    assert fence.stat().st_mode & 0o777 == 0o600
    require_maintenance(fence)
    mark_maintenance(fence)
    require_maintenance(fence)
    try:
        require_normal_boot(fence)
    except MaintenanceError:
        pass
    else:
        raise AssertionError('launch did not check the marker')
    clear_maintenance(fence)
    require_normal_boot(fence)
    mark_maintenance(fence)
    fence.chmod(0o666)
    refuse()
    fence.unlink()
    refuse()
    target = parent / 'sentinel'
    target.write_text('unchanged')
    fence.symlink_to(target)
    refuse()
    try:
        mark_maintenance(fence)
    except MaintenanceError:
        pass
    else:
        raise AssertionError('existing symlink accepted')
    assert target.read_text() == 'unchanged'
    fence.unlink()
    os.mkfifo(fence)
    refuse()
    fence.unlink()
    parent.chmod(0o777)
    refuse()
print('ok')
PY
) || result='fixture failed'
assert_eq "$result" 'ok' 'only an authentic boot marker permits offline maintenance; aliases and wrong modes are refused'
assert_report
