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
    print(os.environ["GITHUB_SHA"])
elif name == "python3":
    if args[0] != ".github/scripts/ghcr_manifest.py":
        sys.exit(44)
    if len(args) == 3:
        if case == "existing":
            print("sha256:" + "a" * 64)
            sys.exit(0)
        sys.exit(2 if case == "denied" else 3)
    if case == "readback-fail" and args[1].endswith("-discord-bot"):
        sys.exit(2)
    print(args[-1])
elif name == "docker":
    if args[0] == "push":
        bot = "-discord-bot:" in args[-1]
        if case == ("push-bot-fail" if bot else "push-main-fail"):
            sys.exit(1)
        print("8.4.2: digest: sha256:" + ("b" if bot else "a") * 64 + " size: 100")
    elif args[0] not in ("build", "buildx"):
        sys.exit(44)
elif name != "sleep":
    sys.exit(44)
'''


class PublishTests(unittest.TestCase):
    def scenario(self, case):
        with tempfile.TemporaryDirectory(prefix="pw-publish-test-") as temp:
            path = Path(temp)
            for name in ("git", "python3", "docker", "sleep"):
                command = path / name
                command.write_text(f"#!{sys.executable}\n" + STUB)
                command.chmod(0o700)
            log = path / "events"
            env = {"PATH": f"{temp}:{os.defpath}", "CASE": case, "EVENTS": str(log),
                   "GITHUB_REPOSITORY": "RumenBlack84/palwarden", "GITHUB_REF_NAME": f"v{TAG}",
                   "GITHUB_SHA": "1" * 40}
            proc = subprocess.run(["bash", str(PUBLISH)], cwd=ROOT, env=env, text=True,
                                  capture_output=True, timeout=15, check=False)
            events = [json.loads(line) for line in log.read_text().splitlines()]
            return proc, events

    def test_both_readbacks_precede_promotion(self):
        proc, events = self.scenario("success")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        builds = [i for i, e in enumerate(events) if e[:2] == ["docker", "build"]]
        pushes = [i for i, e in enumerate(events) if e[:2] == ["docker", "push"]]
        self.assertEqual(len(builds), 2)
        self.assertEqual(len(pushes), 2)
        self.assertLess(max(builds), min(pushes))
        promote = next(i for i, e in enumerate(events) if e[:2] == ["docker", "buildx"])
        self.assertIn("ghcr.io/rumenblack84/palwarden@" + DIGEST, events[promote])
        self.assertEqual([e[2:] for e in events[max(pushes)+1:promote]],
                         [["rumenblack84/palwarden", TAG, DIGEST], [PACKAGE, TAG, OTHER]])
        self.assertEqual(events[-1][2:], ["rumenblack84/palwarden", "latest", DIGEST])
        self.assertTrue(any("org.opencontainers.image.version=" + TAG in e for e in events))

    def test_failure_never_promotes(self):
        for case, push_count in (("existing", 0), ("denied", 0), ("push-main-fail", 1),
                                 ("push-bot-fail", 2), ("readback-fail", 2)):
            with self.subTest(case=case):
                proc, events = self.scenario(case)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(any(e[:2] == ["docker", "buildx"] for e in events))
                self.assertEqual(sum(e[:2] == ["docker", "push"] for e in events), push_count)


if __name__ == "__main__":
    unittest.main()
