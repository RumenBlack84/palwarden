# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Verify registry classification and actual publication script ordering offline."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
PUBLISH = ROOT / ".github/scripts/publish_images.sh"
BOOTSTRAP = ROOT / ".github/scripts/bootstrap_bot_latest.sh"
SPEC = importlib.util.spec_from_file_location("registry", ROOT / ".github/scripts/ghcr_manifest.py")
assert SPEC is not None and SPEC.loader is not None
REGISTRY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REGISTRY)
with patch.dict(sys.modules, {"ghcr_manifest": REGISTRY}):
    BACKFILL_SPEC = importlib.util.spec_from_file_location(
        "backfill", ROOT / ".github/scripts/check_backfill_target.py")
    assert BACKFILL_SPEC is not None and BACKFILL_SPEC.loader is not None
    BACKFILL = importlib.util.module_from_spec(BACKFILL_SPEC)
    BACKFILL_SPEC.loader.exec_module(BACKFILL)
PACKAGE = "rumenblack84/palwarden-discord-bot"
DIGEST = "sha256:" + "a" * 64
OTHER = "sha256:" + "b" * 64
TAG = "8.4.2"
BOOT_MAIN = "sha256:fdb39b9387fa5a5ae104557a778126562cd37765ff748d005a20be9339e32426"
BOOT_BOT = "sha256:1f1f3749ecd019df3ab8da6e7acb7b7f046443b889e5d13dc5bd856615f537f9"
TOKEN = (200, None, b'{"token":"synthetic"}')


class ManifestTests(unittest.TestCase):
    def check(self, replies, expected_status, *args):
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.object(REGISTRY, "request", side_effect=replies) as request:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                self.assertEqual(REGISTRY.main([PACKAGE, TAG, *args]), expected_status)
        self.assertNotIn("synthetic", stdout.getvalue() + stderr.getvalue())
        self.assertEqual(request.call_args_list[0].args[1], {})
        if len(replies) == 2:
            self.assertEqual(request.call_args_list[1].args[1]["Authorization"], "Bearer synthetic")
        return stdout.getvalue()

    def test_present_and_expected(self):
        self.assertEqual(self.check([TOKEN, (200, DIGEST, b"")], 0, DIGEST), DIGEST + "\n")
        self.check([TOKEN, (200, DIGEST, b"")], 2, OTHER)
        self.check([TOKEN, (200, None, b"")], 2)

    def test_missing_vs_ambiguous(self):
        self.check([TOKEN, (404, None, b'{"errors":[{"code":"MANIFEST_UNKNOWN"}]}')], 3)
        for reply in ((404, None, b'{"errors":[{"code":"NAME_UNKNOWN"}]}'),
                      (404, None, b"broken"), (403, None, b""), (429, None, b"")):
            self.check([TOKEN, reply], 2)
        self.check([(403, None, b"")], 2)
        self.check([(200, None, b'{"token":"synthetic bad"}')], 2)
        self.check([TimeoutError("synthetic")], 2)


class BackfillTests(unittest.TestCase):
    def test_public_package_uses_registry_presence(self):
        for digest, result in ((DIGEST, 1), (None, 0)):
            with patch.object(REGISTRY, "resolve", return_value=digest), \
                    patch.object(BACKFILL, "package_metadata_status") as metadata, \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(BACKFILL.check(), result)
                metadata.assert_not_called()

    def test_bootstrap_requires_denial_and_authenticated_404(self):
        denied = (403, None, b'{"errors":[{"code":"DENIED"}]}')
        with patch.object(REGISTRY, "resolve", side_effect=REGISTRY.RegistryError), \
                contextlib.redirect_stdout(io.StringIO()):
            for status in (200, 401, 403, 404, 500):
                with patch.object(REGISTRY, "request", return_value=denied), \
                        patch.object(BACKFILL, "package_metadata_status", return_value=status):
                    if status == 404:
                        self.assertEqual(BACKFILL.check(), 0)
                    else:
                        with self.assertRaises(REGISTRY.RegistryError):
                            BACKFILL.check()
            with patch.object(REGISTRY, "request", return_value=(429, None, b"")), \
                    patch.object(BACKFILL, "package_metadata_status") as metadata:
                with self.assertRaises(REGISTRY.RegistryError):
                    BACKFILL.check()
                metadata.assert_not_called()


# All executable effects are recorded in this isolated harness. The real
# release shell script is invoked unmodified, including its command ordering.
STUB = r'''
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
args = sys.argv[1:]
case = os.environ["CASE"]
with open(os.environ["EVENTS"], "a") as stream:
    stream.write(json.dumps([name, *args]) + "\n")
if name == "git":
    if case == 'wrong-checkout':
        print('2' * 40); sys.exit(0)
    print("aac591da1af65700671b45780ac2f4dc84380780"
          if case.startswith("bootstrap-") and case != "bootstrap-wrong-revision" else os.environ["GITHUB_SHA"])
elif name == "python3":
    if args[0] == ".github/scripts/release_receipt.py":
        os.execv(sys.executable, [sys.executable, *args])
    if args[0] != ".github/scripts/ghcr_manifest.py":
        sys.exit(44)
    if case.startswith("bootstrap-"):
        bot = args[1].endswith("-discord-bot")
        if len(args) == 3:
            if case in ("bootstrap-conflict", "bootstrap-current"):
                print("conflict" if case == "bootstrap-conflict" else
                      "sha256:1f1f3749ecd019df3ab8da6e7acb7b7f046443b889e5d13dc5bd856615f537f9")
                sys.exit(0)
            sys.exit(2 if case == "bootstrap-uncertain" else 3)
        if (case == "bootstrap-main-mismatch" and not bot) or (
                case == "bootstrap-bot-mismatch" and bot) or (
                case == "bootstrap-readback" and bot and args[2] == "latest"):
            sys.exit(2)
    elif len(args) == 3:
        if case == "existing":
            print("sha256:" + "a" * 64)
            sys.exit(0)
        sys.exit(2 if case == "denied" else 3)
    if case == "readback-fail" and args[1].endswith("-discord-bot"):
        sys.exit(2)
    if args[2] == "latest" and case in ("bot-readback", "main-readback"):
        if args[1].endswith("-discord-bot") == (case == "bot-readback"):
            sys.exit(2)
    print(args[-1])
elif name == "docker":
    if args[0] == 'build' and case == 'build-fail':
        sys.exit(1)
    if args[0] == "push":
        bot = "-discord-bot:" in args[-1]
        if case == ("push-bot-fail" if bot else "push-main-fail"):
            sys.exit(1)
        print("8.4.2: digest: sha256:" + ("b" if bot else "a") * 64 + " size: 100")
    elif args[0] == "buildx":
        if case == "bootstrap-write-fail" or case == (
                "bot-promotion" if "-discord-bot:latest" in args[-2] else "main-promotion"):
            sys.exit(1)
    elif args[0] != "build":
        sys.exit(44)
elif name != "sleep":
    sys.exit(44)
'''


class PublishTests(unittest.TestCase):
    def scenario(self, case, script=PUBLISH, overrides=None):
        with tempfile.TemporaryDirectory(prefix="pw-publish-test-") as temp:
            path = Path(temp)
            for name in ("git", "python3", "docker", "sleep"):
                command = path / name
                command.write_text(f"#!{sys.executable}\n" + STUB)
                command.chmod(0o700)
            log = path / "events"
            env = {"PATH": f"{temp}:{os.defpath}", "CASE": case, "EVENTS": str(log),
                   "GITHUB_REPOSITORY": "RumenBlack84/palwarden", "GITHUB_REF_NAME": f"v{TAG}",
                   "GITHUB_SHA": "1" * 40, "GITHUB_EVENT_NAME": "push",
                   "GITHUB_REF": f"refs/tags/v{TAG}", "GITHUB_RUN_ID": "123",
                   "GITHUB_RUN_ATTEMPT": "2", "RELEASE_RECEIPT": str(path / "receipt.json")}
            env.update(overrides or {})
            proc = subprocess.run(["bash", str(script)], cwd=ROOT, env=env, text=True,
                                  capture_output=True, timeout=15, check=False)
            events = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            receipt = path / "receipt.json"
            if script == PUBLISH:
                if proc.returncode == 0:
                    self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)
                    self.assertEqual(json.loads(receipt.read_text()), {
                        "schema": 1, "repository": "RumenBlack84/palwarden",
                        "ref": f"refs/tags/v{TAG}", "commit": "1" * 40,
                        "version": TAG, "run_id": "123", "run_attempt": "2",
                        "main": {"package": "ghcr.io/rumenblack84/palwarden", "digest": DIGEST},
                        "bot": {"package": f"ghcr.io/{PACKAGE}", "digest": OTHER}})
                else:
                    self.assertFalse(receipt.exists())
            return proc, events

    def test_both_readbacks_precede_promotion(self):
        proc, events = self.scenario("success")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        builds = [i for i, e in enumerate(events) if e[:2] == ["docker", "build"]]
        pushes = [i for i, e in enumerate(events) if e[:2] == ["docker", "push"]]
        self.assertEqual(len(builds), 2)
        self.assertEqual(len(pushes), 2)
        self.assertLess(max(builds), min(pushes))
        promoted = [e[-2:] for e in events if e[:2] == ["docker", "buildx"]]
        self.assertEqual(promoted, [])
        self.assertEqual([e[2:] for e in events[max(pushes)+1:] if e[1] == '.github/scripts/ghcr_manifest.py'],
                         [["rumenblack84/palwarden", TAG, DIGEST], [PACKAGE, TAG, OTHER]])
        self.assertTrue(any("org.opencontainers.image.version=" + TAG in e for e in events))

    def test_failure_never_promotes(self):
        for case, push_count in (("existing", 0), ("denied", 0), ("build-fail", 0),
                                 ("wrong-checkout", 0), ("push-main-fail", 1),
                                 ("push-bot-fail", 2), ("readback-fail", 2)):
            with self.subTest(case=case):
                proc, events = self.scenario(case)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(any(e[:2] == ["docker", "buildx"] for e in events))
                self.assertEqual(sum(e[:2] == ["docker", "push"] for e in events), push_count)

    def test_invalid_context_rejected_before_build(self):
        for override in ({"GITHUB_EVENT_NAME": "workflow_dispatch"},
                         {"GITHUB_REPOSITORY": "fork/palwarden"},
                         {"GITHUB_REF": "refs/heads/master"},
                         {"GITHUB_REF_NAME": "v01.2.3"},
                         {"GITHUB_RUN_ATTEMPT": "02"}):
            with self.subTest(override=override):
                proc, events = self.scenario("success", overrides=override)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(any(e[0] == "docker" for e in events))

    def test_bootstrap_only_changes_missing_bot_alias(self):
        cases = (("absent", 0, 1), ("current", 0, 0), ("conflict", 1, 0),
                 ("uncertain", 1, 0), ("main-mismatch", 2, 0),
                 ("bot-mismatch", 2, 0), ("wrong-revision", 1, 0),
                 ("write-fail", 1, 1), ("readback", 1, 1))
        for case, status, count in cases:
            with self.subTest(case=case):
                proc, events = self.scenario(f"bootstrap-{case}", BOOTSTRAP)
                self.assertEqual(proc.returncode, status, proc.stderr)
                docker = [e for e in events if e[0] == "docker"]
                self.assertEqual(len(docker), count)
                for event in docker:
                    self.assertEqual(event[:5], ["docker", "buildx", "imagetools", "create", "--prefer-index=false"])
                    self.assertEqual(event[-2], f"ghcr.io/{PACKAGE}:latest")
                    self.assertEqual(event[-1], f"ghcr.io/{PACKAGE}@{BOOT_BOT}")
                if status == 0:
                    checks = [["rumenblack84/palwarden", "1.0.0", BOOT_MAIN],
                              ["rumenblack84/palwarden", "latest", BOOT_MAIN],
                              [PACKAGE, "1.0.0", BOOT_BOT]]
                    calls = [e[2:] for e in events if e[0] == "python3"]
                    self.assertEqual(calls, checks + [[PACKAGE, "latest"],
                                                    [PACKAGE, "latest", BOOT_BOT]] + checks)


if __name__ == "__main__":
    unittest.main()
