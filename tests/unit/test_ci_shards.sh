#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
# Source-contract checks plus execution of the actual aggregate shell, no Docker.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/tests/lib/assert.sh"
python3 - "$ROOT" <<'PY'
import itertools
import os
from pathlib import Path
import re
import subprocess
import sys

root = Path(sys.argv[1])

def jobs(path):
    text = path.read_text()
    # The workflows deliberately use plain, two-space job keys (no YAML deps).
    return dict(re.findall(r'^  ([a-z_]+):\n(.*?)(?=^  [a-z_]+:|\Z)',
                           text.split('jobs:\n', 1)[1], re.M | re.S))

def needs(job):
    value = re.search(r'^    needs: (.+)$', job, re.M).group(1)
    return set(value.strip('[]').replace(' ', '').split(','))

shards = {'integration_discord': 'discord', 'integration_idle': 'idle',
          'integration_core': 'core'}
for filename in ('ci.yml', 'release.yml'):
    workflow = jobs(root / '.github/workflows' / filename)
    for job, shard in shards.items():
        body = workflow[job]
        assert f'./tests/run.sh --integration-only {shard}' in body, (filename, job)
        assert 'setup-node' not in body, (filename, job)
        assert 'actions/checkout@v4' in body
        assert 'mktemp -d "${RUNNER_TEMP:?}/pw.XXXXXX"' in body
        assert 'export TMPDIR' in body
        assert 'test_discord_wake.sh' not in body, 'membership belongs only in runner'
    gate = workflow['integration']
    assert 'name: Integration tests (Docker)' in gate
    assert re.search(r'^    if: (?:\$\{\{ )?always\(\)', gate, re.M)
    ci = filename == 'ci.yml'
    assert needs(gate) == set(shards) | ({'classify'} if ci else set()), (filename, needs(gate))
    for job, shard in shards.items():
        assert f'{shard.upper()}_RESULT: ${{{{ needs.{job}.result }}}}' in gate
    script = re.search(r'^        run: \|\n((?:          .*\n?)+)', gate, re.M).group(1)
    script = '\n'.join(line[10:] for line in script.splitlines())
    states = ('success', 'failure', 'cancelled', 'skipped')
    modes = itertools.product(states, ('docs', 'full', '')) if ci else [('success', 'full')]
    for status, mode in modes:
        expected = 'skipped' if ci and status == 'success' and mode == 'docs' else 'success'
        for results in itertools.product(states, repeat=3):
            env = dict(os.environ, CLASS_RESULT=status, CLASS_MODE=mode,
                       **{f'{s.upper()}_RESULT': r for s, r in zip(shards.values(), results)})
            result = subprocess.run(['bash', '-e', '-u', '-o', 'pipefail'], input=script,
                                    text=True, env=env, capture_output=True)
            assert (result.returncode == 0) == all(r == expected for r in results), (filename, status, mode, results)
    unit = workflow['unit']
    assert 'name: Unit tests' in unit
    assert 'setup-node@v4' in unit and "node-version: '20'" in unit
    assert 'run: ./tests/run.sh' in unit
    if filename == 'ci.yml':
        assert '- name: Reject cancelled workflows\n        if: cancelled()\n        run: exit 1' in gate
        classifier = workflow['classify']
        assert 'github.event_name == \'pull_request\'' in classifier
        assert 'fetch-depth: 0' in classifier and 'persist-credentials: false' in classifier
        assert 'git show "$BASE:.github/scripts/classify_ci.py" | python3 -I -' in classifier
        fallback = "needs.classify.result != 'success' || needs.classify.outputs.mode != 'docs'"
        assert needs(unit) == {'classify'} and 'if: ${{ !cancelled() }}' in unit
        assert unit.count(f'if: {fallback}') == 3
        for job in shards:
            assert needs(workflow[job]) == {'classify'}
            assert 'if: ${{ !cancelled() && (' + fallback + ') }}' in workflow[job]
        lint = workflow['lint']
        assert 'name: Lint (shellcheck + python)' in lint
        for check in ('tests/check_quickstart_examples.py',
                      'tests/check_discord_release_compose.py', './tests/lint.sh'):
            assert check in lint
    else:
        gate = workflow['tests']
        assert 'always()' in gate
        assert needs(gate) == {'unit', 'integration'}
        assert 'UNIT_RESULT: ${{ needs.unit.result }}' in gate
        assert 'INTEGRATION_RESULT: ${{ needs.integration.result }}' in gate
        script = re.search(r'^        run: \|\n((?:          .*\n?)+)', gate, re.M).group(1)
        script = '\n'.join(line[10:] for line in script.splitlines())
        for a, b in itertools.product(('success', 'failure', 'cancelled', 'skipped'), repeat=2):
            env = dict(os.environ, UNIT_RESULT=a, INTEGRATION_RESULT=b)
            result = subprocess.run(['bash', '-e', '-u', '-o', 'pipefail'], input=script,
                                    text=True, env=env, capture_output=True)
            assert (result.returncode == 0) == (a == b == 'success'), (a, b)
        assert 'Changelog entry exists for this tag' in unit
        assert 'tests/check_discord_release_compose.py' in unit
        assert needs(workflow['docker']) == {'tests'}
        assert 'release' not in workflow
        assert 'bash .github/scripts/publish_images.sh' in workflow['docker']
        assert 'actions/upload-artifact@v4' in workflow['docker']
        assert 'if-no-files-found: error' in workflow['docker']
        assert 'overwrite: false' in workflow['docker']
        promotion = jobs(root / '.github/workflows/promote-release.yml')
        assert needs(promotion['aliases']) == {'preflight'}
        assert needs(promotion['release']) == {'aliases'}
        for job in promotion.values():
            assert "github.ref == 'refs/heads/master' && github.ref_protected" in job
            assert "github.repository == 'RumenBlack84/palwarden'" in job
            assert "github.event_name == 'workflow_dispatch'" in job
            assert 'persist-credentials: false' in job
        assert 'packages: write' not in promotion['preflight']
        assert 'packages: write' in promotion['aliases']
        assert 'contents: write' not in promotion['aliases']
        assert 'contents: write' in promotion['release']
        assert 'packages: write' not in promotion['release']
print('workflow source contracts and aggregate status combinations passed')
PY
rc=$?
assert_eq "$rc" 0 'CI/release shard and fail-closed aggregate contracts'
assert_report
