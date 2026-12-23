# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Receipt schema shared by numbered publication and trusted promotion."""
import json
import os
from pathlib import Path
import re
import sys
import tempfile

REPO = 'RumenBlack84/palwarden'
PACKAGES = ('rumenblack84/palwarden', 'rumenblack84/palwarden-discord-bot')
VERSION = r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
DIGEST = r'sha256:[0-9a-f]{64}'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def receipt(commit, version, run_id, attempt, main, bot):
    require(bool(re.fullmatch(r'[0-9a-f]{40}', commit)), 'Invalid commit')
    require(bool(re.fullmatch(VERSION, version)), 'Invalid version')
    require(all(re.fullmatch(r'[1-9][0-9]*', x) for x in (run_id, attempt)), 'Invalid run identity')
    require(all(re.fullmatch(DIGEST, x) for x in (main, bot)), 'Invalid digest')
    return dict(schema=1, repository=REPO, ref='refs/tags/v' + version, commit=commit,
                version=version, run_id=run_id, run_attempt=attempt,
                main=dict(package='ghcr.io/' + PACKAGES[0], digest=main),
                bot=dict(package='ghcr.io/' + PACKAGES[1], digest=bot))


def write(path, data):
    path = Path(path)
    # Never replace an older receipt or leave a usable partial receipt.
    fd, temporary = tempfile.mkstemp(prefix='.receipt-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(data, stream, sort_keys=True)
            stream.write('\n'); stream.flush(); os.fsync(stream.fileno())
        os.link(temporary, path)
    finally:
        os.unlink(temporary)


if __name__ == '__main__':
    write(sys.argv[1], receipt(*sys.argv[2:]))
