#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
result=$(PYTHONPATH="$DIR/../../lib" python3 - <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import stat
from tempfile import TemporaryDirectory
from unittest.mock import patch

from palwarden_release_start_claim import StartClaimError, StartClaims, StartIdentity
from palwarden_release_start_owner import ControllerLease


def refuses(action, reason):
    try:
        action()
    except StartClaimError as exc:
        assert reason in str(exc), str(exc)
    else:
        raise AssertionError('accepted invalid start claim')


with TemporaryDirectory() as tmp:
    work = Path(tmp)
    store = StartClaims(work)
    build = StartIdentity('a' * 32, '201-00110022', 7, 42)
    replacement = StartIdentity(build.generation, build.release, 7, 43)
    stale = StartIdentity('b' * 32, build.release, build.device, build.inode)
    with patch.object(ControllerLease, 'capture', return_value=ControllerLease(1, 10, 3)), \
         patch.object(ControllerLease, 'require_live'), \
         patch('palwarden_release_start_claim.read_boot_id', return_value='boot-a') as boot, \
         patch('palwarden_release_start_claim.read_boottime_ns', return_value=100_000_000_000) as time:
        refuses(lambda: store.consume(build), 'no pending')
        store.issue(build)
        refuses(lambda: store.issue(build), 'already pending')
        store.consume(build)
        refuses(lambda: store.consume(build), 'no pending')
        store.issue(build)
        def launch(_):
            try:
                store.consume(build)
                return True
            except StartClaimError as exc:
                assert 'no pending' in str(exc), str(exc)
                return False
        with ThreadPoolExecutor(max_workers=2) as pool:
            assert sorted(pool.map(launch, range(2))) == [False, True]
        sync = os.fsync
        def fail_directory_sync(fd):
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError('injected directory sync failure')
            sync(fd)
        with patch('palwarden_release_start_claim.os.fsync', side_effect=fail_directory_sync):
            refuses(lambda: store.issue(build), 'unavailable')
        refuses(lambda: store.consume(build), 'no pending')
        for identity in [replacement, stale]:
            store.issue(build)
            refuses(lambda: store.consume(identity), 'no longer matches')
            refuses(lambda: store.consume(build), 'no pending')
        store.issue(build)
        time.return_value += 31_000_000_000
        refuses(lambda: store.consume(build), 'expired')
        store.issue(build)
        boot.return_value = 'boot-b'
        refuses(lambda: store.consume(build), 'no longer matches')
    sentinel = work / 'sentinel'
    sentinel.write_text('unchanged')
    pending = work / 'game-start-claim.json'
    pending.symlink_to(sentinel)
    refuses(lambda: store.consume(build), 'not trusted')
    assert sentinel.read_text() == 'unchanged'
    work.chmod(0o777)
    refuses(lambda: store.issue(build), 'directory is not trusted')
print('ok')
PY
) || result='fixture failed'
assert_eq "$result" 'ok' 'a maintenance launch claim is single-use, expires, and binds boot, generation and release inode'
assert_report
