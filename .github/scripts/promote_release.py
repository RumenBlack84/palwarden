# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Trusted-default-branch promotion; artifacts are data, never executable code."""
import io
import json
import os
import re
import subprocess
import sys
import zipfile

from ghcr_manifest import resolve
from release_receipt import REPO, PACKAGES, VERSION, DIGEST, receipt, require

ARCHIVE_LIMIT = 1024 * 1024
RECEIPT_LIMIT = 16384


def download(path, limit):
    # Stream a bounded response; do not buffer an arbitrarily large ZIP in RAM.
    with subprocess.Popen(['gh', 'api', path], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as proc:
        data = proc.stdout.read(limit + 1)
        if len(data) > limit:
            proc.kill(); proc.wait()
            raise ValueError('API response exceeds size limit')
        require(proc.wait(timeout=60) == 0, 'GitHub API request failed')
    return data


def api(path):
    return json.loads(download(path, ARCHIVE_LIMIT))


def command(args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=120, check=False)
    if result.returncode:
        if args[:3] == ['gh', 'release', 'view'] and result.stderr.strip() == 'release not found':
            return ''
        raise RuntimeError('External command failed; inspect job logs and retry unchanged inputs')
    return result.stdout


def exact_json(data):
    def pairs(items):
        result = {}
        for k, v in items:
            require(k not in result, 'Duplicate receipt field')
            result[k] = v
        return result
    return json.loads(data, object_pairs_hook=pairs)


def tag_commit(tag):
    obj = api(f'repos/{REPO}/git/ref/tags/{tag}')['object']
    seen = set()
    for _ in range(8):
        sha = obj['sha']
        require(bool(re.fullmatch(r'[0-9a-f]{40}', sha)), 'Invalid tag object')
        require(sha not in seen, 'Cyclic tag')
        seen.add(sha)
        if obj['type'] == 'commit':
            return sha
        require(obj['type'] == 'tag', 'Tag does not resolve to commit')
        obj = api(f'repos/{REPO}/git/tags/{sha}')['object']
    raise ValueError('Tag peel depth exceeded')


def inputs():
    e = os.environ
    require(e.get('GITHUB_REPOSITORY') == REPO and e.get('GITHUB_EVENT_NAME') == 'workflow_dispatch'
            and e.get('GITHUB_REF') == 'refs/heads/master'
            and e.get('REF_PROTECTED') == 'true', 'Untrusted dispatch context')
    x = {k: e[k] for k in ('RUN_ID', 'RUN_ATTEMPT', 'ARTIFACT_ID', 'TARGET_TAG', 'MAIN_DIGEST',
                           'BOT_DIGEST', 'PRIOR_VERSION', 'PRIOR_MAIN_DIGEST', 'PRIOR_BOT_DIGEST',
                           'QUALIFICATION')}
    require(all(re.fullmatch(r'[1-9][0-9]*', x[k]) for k in ('RUN_ID','RUN_ATTEMPT','ARTIFACT_ID')), 'Invalid numeric ID')
    require(bool(re.fullmatch('v' + VERSION, x['TARGET_TAG'])), 'Invalid target tag')
    require(bool(re.fullmatch(VERSION, x['PRIOR_VERSION'])), 'Invalid predecessor version')
    require(all(re.fullmatch(DIGEST, x[k]) for k in ('MAIN_DIGEST','BOT_DIGEST','PRIOR_MAIN_DIGEST','PRIOR_BOT_DIGEST')), 'Invalid digest')
    version = x['TARGET_TAG'][1:]
    require(tuple(map(int, x['PRIOR_VERSION'].split('.'))) < tuple(map(int, version.split('.'))), 'Stable regression')
    require(x['QUALIFICATION'] == f"{x['TARGET_TAG']} {x['MAIN_DIGEST']} {x['BOT_DIGEST']}", 'Qualification must bind exact pair')
    return x


def protected_branch():
    repo = api(f'repos/{REPO}')
    require(repo['default_branch'] == 'master', 'Default branch changed')
    require(api(f'repos/{REPO}/branches/master')['protected'] is True, 'Default branch is not protected')
    return repo


def verify(x):
    repo = protected_branch()
    base = f'repos/{REPO}'
    workflow = api(base + '/actions/workflows/release.yml')
    require(workflow['path'] == '.github/workflows/release.yml', 'Wrong workflow')
    run = api(base + f"/actions/runs/{x['RUN_ID']}/attempts/{x['RUN_ATTEMPT']}")
    require(run['id'] == int(x['RUN_ID']) and run['run_attempt'] == int(x['RUN_ATTEMPT'])
            and run['workflow_id'] == workflow['id'] and run['path'] == workflow['path']
            and run['event'] == 'push' and run['status'] == 'completed' and run['conclusion'] == 'success'
            and run['repository']['full_name'] == REPO and run['head_repository']['full_name'] == REPO
            and run['head_branch'] == x['TARGET_TAG'], 'Unqualified source workflow attempt')
    commit = tag_commit(x['TARGET_TAG'])
    require(run['head_sha'] == commit, 'Tag moved or source mismatch')
    artifact = api(base + f"/actions/artifacts/{x['ARTIFACT_ID']}")
    association = artifact['workflow_run']
    require(artifact['id'] == int(x['ARTIFACT_ID']) and artifact['expired'] is False
            and artifact['name'] == f"release-receipt-{x['RUN_ID']}-{x['RUN_ATTEMPT']}"
            and association['id'] == run['id'] and association['head_sha'] == commit
            and association['repository_id'] == repo['id'] and association['head_repository_id'] == repo['id'],
            'Wrong or expired receipt artifact')
    data = download(base + f"/actions/artifacts/{x['ARTIFACT_ID']}/zip", ARCHIVE_LIMIT)
    require(len(data) <= ARCHIVE_LIMIT, 'Archive too large')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        entries = archive.infolist()
        require(len(entries) == 1 and entries[0].filename == 'release-receipt.json'
                and entries[0].file_size <= RECEIPT_LIMIT, 'Invalid receipt archive entries or size')
        with archive.open(entries[0]) as stream:
            raw = stream.read(RECEIPT_LIMIT + 1)
        require(len(raw) <= RECEIPT_LIMIT, 'Receipt too large')
    expected = receipt(commit, x['TARGET_TAG'][1:], x['RUN_ID'], x['RUN_ATTEMPT'], x['MAIN_DIGEST'], x['BOT_DIGEST'])
    actual = exact_json(raw)
    require(isinstance(actual, dict) and type(actual.get('schema')) is int and actual == expected,
            'Receipt does not match independently verified provenance')
    target = [x['MAIN_DIGEST'], x['BOT_DIGEST']]
    prior = [x['PRIOR_MAIN_DIGEST'], x['PRIOR_BOT_DIGEST']]
    for i, package in enumerate(PACKAGES):
        require(resolve(package, x['TARGET_TAG'][1:]) == target[i], 'Numbered target changed')
        require(resolve(package, x['PRIOR_VERSION']) == prior[i], 'Numbered predecessor changed')
    return target, prior, commit


def aliases():
    return [resolve(p, 'latest') for p in PACKAGES]


def execute(phase):
    require(phase in ('preflight','publish','announce'), 'Unknown phase')
    x = inputs()
    target, prior, commit = verify(x)
    state = aliases()
    require(state in (prior, [prior[0], target[1]], target), 'Unrelated or reverse partial stable drift')
    if phase == 'preflight':
        return
    if phase == 'publish':
        # Full provenance and current aliases are re-read inside this write job,
        # never accepted from preflight outputs or downloaded executable code.
        for i in (1, 0):
            if state[i] == target[i]:
                continue
            protected_branch()
            require(tag_commit(x['TARGET_TAG']) == commit and aliases() == state, 'Concurrent source/alias drift')
            command(['docker','buildx','imagetools','create','--prefer-index=false','--tag',
                     f'ghcr.io/{PACKAGES[i]}:latest', f'ghcr.io/{PACKAGES[i]}@{target[i]}'])
            state[i] = target[i]
            require(aliases() == state, 'Alias readback failed; retry only with unchanged inputs')
        require(aliases() == target, 'Final pair mismatch')
        return
    require(state == target, 'Cannot announce an incomplete pair')
    protected_branch()
    require(tag_commit(x['TARGET_TAG']) == commit and aliases() == target, 'Announcement source/pair drift')
    args = ['gh','release','view',x['TARGET_TAG'],'--repo',REPO,'--json','tagName,isDraft,isPrerelease']
    existing = command(args)
    if not existing:
        command(['gh','release','create',x['TARGET_TAG'],'--repo',REPO,'--title',
                 'palwarden ' + x['TARGET_TAG'],'--generate-notes','--verify-tag'])
        existing = command(args)
    release = json.loads(existing)
    require(release['tagName'] == x['TARGET_TAG'] and release['isDraft'] is False
            and release['isPrerelease'] is False, 'Existing release is not the expected stable release')


if __name__ == '__main__':
    try:
        execute(sys.argv[1])
    except (ValueError, KeyError, TypeError, OSError, RuntimeError, zipfile.BadZipFile, subprocess.SubprocessError) as exc:
        print(f'Promotion refused: {type(exc).__name__}. No automatic recovery; retain exact inputs for review.', file=sys.stderr)
        sys.exit(1)
