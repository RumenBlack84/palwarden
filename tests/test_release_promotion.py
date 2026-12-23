# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Offline promotion contract: all API, registry and command boundaries mocked."""
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '.github/scripts'))
SPEC = importlib.util.spec_from_file_location('promotion', ROOT / '.github/scripts/promote_release.py')
assert SPEC is not None and SPEC.loader is not None
P = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(P)
D = ['sha256:' + c * 64 for c in 'abcd']
SHA = '1' * 40


class PromotionTests(unittest.TestCase):
    def setUp(self):
        self.env = dict(GITHUB_REPOSITORY=P.REPO, GITHUB_EVENT_NAME='workflow_dispatch',
                        GITHUB_REF='refs/heads/master', REF_PROTECTED='true',
                        RUN_ID='123', RUN_ATTEMPT='2', ARTIFACT_ID='456', TARGET_TAG='v1.2.0',
                        MAIN_DIGEST=D[0], BOT_DIGEST=D[1], PRIOR_VERSION='1.1.0',
                        PRIOR_MAIN_DIGEST=D[2], PRIOR_BOT_DIGEST=D[3],
                        QUALIFICATION=f'v1.2.0 {D[0]} {D[1]}')
        self.receipt = dict(schema=1, repository=P.REPO, ref='refs/tags/v1.2.0', commit=SHA,
                            version='1.2.0', run_id='123', run_attempt='2',
                            main=dict(package='ghcr.io/' + P.PACKAGES[0], digest=D[0]),
                            bot=dict(package='ghcr.io/' + P.PACKAGES[1], digest=D[1]))
        self.run_metadata = dict(id=123, run_attempt=2, workflow_id=77, path='.github/workflows/release.yml',
                        event='push', status='completed', conclusion='success', head_sha=SHA,
                        head_branch='v1.2.0', repository=dict(full_name=P.REPO),
                        head_repository=dict(full_name=P.REPO))
        self.artifact = dict(id=456, name='release-receipt-123-2', expired=False,
                             workflow_run=dict(id=123, head_sha=SHA, repository_id=99, head_repository_id=99))
        self.aliases = [D[2], D[3]]
        self.writes = []
        self.mutations = {}
        self.release = None

    def api(self, path):
        tail = path.removeprefix('repos/' + P.REPO)
        data = {'': dict(default_branch='master', id=99), '/branches/master': dict(protected=True),
                '/actions/workflows/release.yml': dict(id=77, path='.github/workflows/release.yml'),
                '/actions/runs/123/attempts/2': self.run_metadata,
                '/actions/artifacts/456': self.artifact,
                '/git/ref/tags/v1.2.0': dict(object=dict(type='tag', sha='2' * 40)),
                '/git/tags/' + '2' * 40: dict(object=dict(type='commit', sha=SHA))}[tail]
        return copy.deepcopy(self.mutations.get(tail, data))

    def archive(self, path, limit):
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as z:
            z.writestr('release-receipt.json', json.dumps(self.receipt))
        return output.getvalue()

    def resolve(self, package, tag):
        i = P.PACKAGES.index(package)
        return self.aliases[i] if tag == 'latest' else (D[i] if tag == '1.2.0' else D[i+2])

    def command(self, args):
        self.writes.append(args)
        if args[0] == 'docker':
            i = 1 if '-discord-bot:latest' in args[-2] else 0
            self.aliases[i] = D[i]
        elif args[:3] == ['gh', 'release', 'view']:
            return json.dumps(self.release) if self.release else ''
        elif args[:3] == ['gh', 'release', 'create']:
            self.release=dict(tagName='v1.2.0',isDraft=False,isPrerelease=False)
        return ''

    def execute(self, phase='publish'):
        with patch.dict(os.environ, self.env, clear=True), patch.object(P, 'api', self.api), \
                patch.object(P, 'download', self.archive), patch.object(P, 'resolve', self.resolve), \
                patch.object(P, 'command', self.command):
            P.execute(phase)

    def test_order_and_retries(self):
        for state, expected in (([D[2], D[3]], [1, 0]), ([D[2], D[1]], [0]), ([D[0], D[1]], [])):
            self.aliases = state.copy(); self.writes = []
            self.execute()
            self.assertEqual([a[-1] for a in self.writes], ['ghcr.io/' + P.PACKAGES[i] + '@' + D[i] for i in expected])
            self.assertEqual(self.aliases, D[:2])

    def test_invalid_inputs_zero_writes(self):
        for key, value in [('RUN_ID','01'), ('RUN_ATTEMPT','0'), ('ARTIFACT_ID','-1'),
                           ('TARGET_TAG','v01.2.0'), ('MAIN_DIGEST','bad'), ('QUALIFICATION','yes'),
                           ('PRIOR_VERSION','1.2.0'), ('GITHUB_REF','refs/heads/other'),
                           ('GITHUB_EVENT_NAME','push'), ('GITHUB_REPOSITORY','fork/palwarden'),
                           ('REF_PROTECTED','false')]:
            with self.subTest(key=key):
                old = self.env[key]; self.env[key] = value
                with self.assertRaises((ValueError, RuntimeError)): self.execute()
                self.assertEqual(self.writes, []); self.env[key] = old

    def test_metadata_substitutions_zero_writes(self):
        cases = [('/actions/runs/123/attempts/2', k, v) for k,v in
                 [('id',124), ('run_attempt',1), ('event','workflow_dispatch'), ('conclusion','failure'),
                  ('workflow_id',78), ('path','evil.yml'), ('head_sha','3'*40),
                  ('head_repository',dict(full_name='fork/palwarden'))]]
        cases += [('/actions/artifacts/456', k,v) for k,v in
                  [('expired',True), ('id',457), ('name','release-receipt-123-1'), ('workflow_run',dict(id=124))]]
        cases += [('', 'default_branch','other'), ('/branches/master','protected',False),
                  ('/git/tags/'+'2'*40, 'object',dict(type='commit',sha='4'*40))]
        for path,key,value in cases:
            with self.subTest(path=path,key=key):
                self.mutations[path] = self.api(path); self.mutations[path][key] = value
                with self.assertRaises((ValueError, RuntimeError, KeyError)): self.execute()
                self.assertEqual(self.writes, []); self.mutations.clear()

    def test_receipt_mismatch_and_archive_rejection(self):
        for key in self.receipt:
            old=self.receipt[key]; self.receipt[key]=None
            with self.assertRaises((ValueError, RuntimeError)): self.execute()
            self.receipt[key]=old
        for payload in (b'broken', b'x'*(P.ARCHIVE_LIMIT+1)):
            with patch.object(self, 'archive', return_value=payload):
                with self.assertRaises((ValueError, RuntimeError, zipfile.BadZipFile)): self.execute()
        output=io.BytesIO()
        with zipfile.ZipFile(output,'w') as z:
            z.writestr('release-receipt.json', '{}'); z.writestr('release-receipt.json','{}')
        with patch.object(self,'archive',return_value=output.getvalue()):
            with self.assertRaises(ValueError): self.execute()
        self.assertEqual(self.writes, [])

    def test_stale_numbered_and_drift(self):
        for aliases in ([D[0],D[3]], ['sha256:'+'e'*64,D[3]], [None,None]):
            self.aliases=aliases
            with self.assertRaises(ValueError): self.execute()
        with patch.object(self, 'resolve', return_value='sha256:'+'f'*64):
            with self.assertRaises(ValueError): self.execute()
        self.assertEqual(self.writes, [])

    def test_announcement_requires_pair_and_verifies_existing(self):
        with self.assertRaises(ValueError): self.execute('announce')
        self.aliases=D[:2]
        self.release=dict(tagName='v1.2.0',isDraft=False,isPrerelease=False)
        self.execute('announce')
        self.assertFalse(any(a[:3]==['gh','release','create'] for a in self.writes))
        self.release['isDraft']=True
        with self.assertRaises(ValueError): self.execute('announce')

    def test_no_announcement_after_alias_failure(self):
        with patch.object(self, 'command', side_effect=RuntimeError('fixture write failure')):
            with self.assertRaises(RuntimeError): self.execute()
        self.assertEqual(self.writes, [])


    def test_announcement_creation_failure_and_retry(self):
        self.aliases=D[:2]
        real=self.command
        def fail_create(args):
            if args[:3] == ['gh','release','create']:
                raise RuntimeError('fixture announcement failure')
            return real(args)
        with patch.object(self, 'command', side_effect=fail_create):
            with self.assertRaises(RuntimeError): self.execute('announce')
        self.assertEqual(self.aliases,D[:2])
        self.writes=[]
        self.execute('announce')
        self.assertEqual([a[2] for a in self.writes],['view','create','view'])
        self.writes=[]
        self.execute('announce')
        self.assertEqual([a[2] for a in self.writes],['view'])

    def test_partial_failure_then_unchanged_retry(self):
        real=self.command
        def fail_main(args):
            if args[-2] == 'ghcr.io/' + P.PACKAGES[0] + ':latest':
                raise RuntimeError('fixture main failure')
            return real(args)
        with patch.object(self, 'command', side_effect=fail_main):
            with self.assertRaises(RuntimeError): self.execute()
        self.assertEqual(self.aliases,[D[2],D[1]])
        self.writes=[]
        self.execute()
        self.assertEqual(len(self.writes),1)
        self.assertEqual(self.aliases,D[:2])

    def test_tag_peeling_failure_and_concurrent_drift(self):
        path='/git/tags/'+'2'*40
        for obj in (dict(type='tree',sha=SHA),dict(type='tag',sha='2'*40)):
            self.mutations[path]=dict(object=obj)
            with self.assertRaises(ValueError): self.execute()
            self.assertEqual(self.writes,[])
        self.mutations.clear()
        original=self.api
        calls=0
        def moving_api(path):
            nonlocal calls
            if path.endswith('/branches/master'):
                calls+=1
                if calls>1: return dict(protected=False)
            return original(path)
        with patch.object(self,'api',side_effect=moving_api):
            with self.assertRaises(ValueError): self.execute()
        self.assertEqual(self.writes,[])

    def test_oversized_receipt_and_malformed_json(self):
        for raw in ('x'*(P.RECEIPT_LIMIT+1),'{bad', '{"schema":1,"schema":1}'):
            output=io.BytesIO()
            with zipfile.ZipFile(output,'w',compression=zipfile.ZIP_DEFLATED) as z:
                z.writestr('release-receipt.json',raw)
            with patch.object(self,'archive',return_value=output.getvalue()):
                with self.assertRaises(ValueError): self.execute()
        self.assertEqual(self.writes,[])


    def test_receipt_schema_type(self):
        for value in (True, 1.0, '1'):
            self.receipt['schema']=value
            with self.assertRaises(ValueError): self.execute()
        self.assertEqual(self.writes,[])

    def test_real_subprocess_adapters_use_fixture_gh_only(self):
        # Exercise the actual bounded download and command adapters without an
        # installed gh, credentials or any network. These binaries are fixtures.
        with tempfile.TemporaryDirectory(prefix='pw-promotion-cli-') as directory:
            fixture=Path(directory)/'gh'
            fixture.write_text('#!'+sys.executable+'\nimport sys\n'
                               'if sys.argv[1] == "api":\n'
                               ' print("x" * 40)\n'
                               'else:\n'
                               ' print("release not found", file=sys.stderr); sys.exit(1)\n')
            fixture.chmod(0o700)
            with patch.dict(os.environ, {'PATH':directory}, clear=True):
                self.assertEqual(P.download('fixture',100),b'x'*40+b'\n')
                with self.assertRaises(ValueError): P.download('fixture',10)
                self.assertEqual(P.command(['gh','release','view','fixture']), '')
                with self.assertRaises(RuntimeError): P.command(['gh','release','create','fixture'])


if __name__ == '__main__':
    unittest.main()
