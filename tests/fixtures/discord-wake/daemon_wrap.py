#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: crash/pause injection wrapper around the REAL wake daemon.

Runs inside the MAIN container as steam (same identity the s6 wake-api run
script uses). It loads the shipped /usr/local/sbin/palwarden-waked module
unchanged and wraps ONLY the two store seams with process-level interruption
at durable boundaries:

  PWTEST_KILL_AT=before       SIGKILL after the intent commit, BEFORE the
                              job publication primitive runs
  PWTEST_KILL_AT=after_publish SIGKILL after _publish_intent returns — that
                              is AFTER the job link AND the submitted commit
                              it performs inside, BEFORE the response bytes
                              (durable state matches after_submit; S5B-01
                              relabel — this is not a pre-mark window)
  PWTEST_KILL_AT=after_submit SIGKILL after admit() returns (fully
                              submitted), BEFORE the response bytes
  PWTEST_KILL_AT=pause        SIGSTOP before publication (mutex held); the
                              test resumes by creating /tmp/pwtest-resume
                              and sending SIGCONT

This is the labeled injection boundary: the interruption points are real
SIGKILL/SIGSTOP of the real daemon process; the wrapped seams are the real
store methods, not fakes. No production file is modified.
"""
import importlib.machinery
import importlib.util
import os
import signal
import sys
import time

loader = importlib.machinery.SourceFileLoader(
    "pwwaked", "/usr/local/sbin/palwarden-waked")
spec = importlib.util.spec_from_loader("pwwaked", loader)
waked = importlib.util.module_from_spec(spec)
loader.exec_module(waked)

boundary = os.environ.get("PWTEST_KILL_AT", "")
store_cls = waked.store_mod.WakeStore
orig_publish = store_cls._publish_intent
orig_admit = store_cls.admit


def publish(self, *a, **k):
    if boundary == "pause":
        os.kill(os.getpid(), signal.SIGSTOP)
        while not os.path.exists("/tmp/pwtest-resume"):
            time.sleep(0.2)
    if boundary == "before":
        os.kill(os.getpid(), signal.SIGKILL)
    r = orig_publish(self, *a, **k)
    if boundary == "after_publish":
        os.kill(os.getpid(), signal.SIGKILL)
    return r


def admit(self, *a, **k):
    r = orig_admit(self, *a, **k)
    if boundary == "after_submit":
        os.kill(os.getpid(), signal.SIGKILL)
    return r


store_cls._publish_intent = publish
store_cls.admit = admit
sys.exit(waked.main([]))
