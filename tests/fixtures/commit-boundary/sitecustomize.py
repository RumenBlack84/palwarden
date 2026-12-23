# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Test-only trace gate; mounted, never installed into a Palwarden image."""
import json
import os
from pathlib import Path
import sys
import time

ROW = os.environ.get("PALWARDEN_TEST_COMMIT_ROW", "")
CONTROL = Path("/interruption")


def halt(frame, event):
    # Never release on timeout: that would turn an assertion/setup failure into
    # permission for a destructive phase to continue. Only pidfd kill is expected.
    fields = Path("/proc/self/stat").read_text().rsplit(")", 1)[1].split()
    receipt = {"row": ROW, "pid": os.getpid(), "ppid": os.getppid(),
               "started": fields[19], "file": frame.f_code.co_filename,
               "function": frame.f_code.co_name, "line": frame.f_lineno,
               "event": event}
    temp = CONTROL / f"boundary-{os.getpid()}.tmp"
    temp.write_text(json.dumps(receipt) + "\n")
    temp.replace(CONTROL / "boundary.json")
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        time.sleep(.05)
    os._exit(97)


LINES = {}


def trace(frame, event, arg):
    filename, function = frame.f_code.co_filename, frame.f_code.co_name
    pointer = (filename == "/usr/local/lib/palwarden_release_activation.py"
               and function == "publish_pending" and "-pointer-" in ROW)
    world = (filename == "/usr/local/sbin/palworld-restore"
             and function == "_swap_contents" and ROW.startswith("rollback-world-"))
    if not (pointer or world):
        return None
    if world and ((ROW.endswith("before") and event == "call")
                  or (ROW.endswith("after") and event == "return")):
        halt(frame, event)
    if event == "line":
        needle = ("os.replace(temporary, \"current\"," if ROW.endswith("before")
                  else "os.fsync(root_fd)") if pointer else "fresh = sorted(os.listdir(tfd))"
        key = (filename, needle)
        if key not in LINES:
            matches = [i for i, line in enumerate(Path(filename).read_text().splitlines(), 1)
                       if line.strip().startswith(needle)]
            if len(matches) != 1:
                os._exit(98)
            LINES[key] = matches[0]
        if frame.f_lineno == LINES[key] and (pointer or ROW.endswith("empty")):
            halt(frame, event)
    return trace


if ROW:
    allowed = {"update-pointer-before", "update-pointer-after",
               "rollback-world-before", "rollback-world-empty", "rollback-world-after",
               "rollback-pointer-before", "rollback-pointer-after"}
    if ROW not in allowed or not CONTROL.is_dir():
        os._exit(99)
    # Steam staging/build probes legitimately run as steam. They are not the
    # commit authority and must not be refused or instrumented by this seam.
    if os.geteuid() == 0:
        sys.settrace(trace)
