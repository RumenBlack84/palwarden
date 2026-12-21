#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$ROOT/.github/scripts/classify_ci.py" <<'PY'
from pathlib import Path
import subprocess
import sys
import tempfile

classifier = sys.argv[1]
with tempfile.TemporaryDirectory(prefix='pw-ci-docs-') as work:
    root = Path(work)
    def git(*args):
        return subprocess.check_output(['git', '-C', work, *args], text=True).strip()
    def write(path, text):
        p = root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    def commit():
        git('add', '-A')
        git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'fixture')
        return git('rev-parse', 'HEAD')
    def check(mode, base, head, event='pull_request'):
        result = subprocess.check_output([sys.executable, classifier, event, base, head], cwd=work, text=True).strip()
        assert result == mode, (mode, result)
    git('init', '-q')
    for name in ('README.md', 'CHANGELOG.md', 'docs/guide.md', 'docs/tools.md', 'lib/demo.py'):
        write(name, 'base')
    origin = commit()
    write('lib/demo.py', 'base branch only')
    divergent = commit()
    git('checkout', '--detach', '-q', origin)
    write('README.md', 'edited')
    write('docs/assets/demo.png', 'fixture')
    docs = commit()
    check('docs', divergent, docs)
    check('full', divergent, docs, 'push')
    check('full', docs, docs)
    check('full', '0' * 40, docs)
    git('rm', '-q', 'docs/guide.md')
    removed = commit()
    check('docs', divergent, removed)
    for src, dst in [('lib/demo.py', 'docs/moved.md'), ('README.md', 'outside.txt')]:
        git('checkout', '--detach', '-q', docs)
        git('mv', src, dst)
        check('full', divergent, commit())
    for path in ('docs/tools.md', 'CHANGELOG.md', 'docs/new\nline.md', '.github/demo.yml'):
        git('checkout', '--detach', '-q', docs)
        write(path, 'changed')
        check('full', divergent, commit())
    git('checkout', '--detach', '-q', docs)
    (root / 'docs/guide.md').unlink()
    (root / 'docs/guide.md').symlink_to('../README.md')
    check('full', divergent, commit())
print('Docs CI classifier: exact merge base, mixed paths, moves, deletes, invalid inputs and symlink cases passed.')
PY
