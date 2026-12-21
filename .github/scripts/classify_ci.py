# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Print docs or full for a GitHub pull request's exact committed changes."""

import re
import subprocess
import sys

OID = re.compile(r"[0-9a-f]{40}")
RAW = re.compile(rb":([0-7]{6}) ([0-7]{6}) [0-9a-f]{40} [0-9a-f]{40} ([AMD])")
MODES = {b"A": (b"000000", b"100644"), b"M": (b"100644", b"100644"),
         b"D": (b"100644", b"000000")}
DOC = re.compile(rb"docs/(?:[A-Za-z0-9_. -]+/)*[A-Za-z0-9_. -]+\.md")
IMAGE = re.compile(rb"docs/assets/(?:[A-Za-z0-9_. -]+/)*[A-Za-z0-9_. -]+\.(?:png|jpe?g|webp)", re.I)


def git(*args):
    return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL, timeout=30)


def is_docs_diff(raw):
    fields = raw.split(b"\0")
    if len(fields) < 3 or fields.pop() != b"" or len(fields) % 2:
        return False
    for header, path in zip(fields[::2], fields[1::2]):
        match = RAW.fullmatch(header)
        if not match or MODES[match[3]] != (match[1], match[2]):
            return False
        if path == b"docs/tools.md" or any(part in (b".", b"..") for part in path.split(b"/")):
            return False
        if path != b"README.md" and not DOC.fullmatch(path) and not IMAGE.fullmatch(path):
            return False
    return True


def classify(event, base, head):
    if event != "pull_request" or not OID.fullmatch(base) or not OID.fullmatch(head):
        return "full"
    try:
        for commit in (base, head):
            if git("cat-file", "-t", commit) != b"commit\n":
                return "full"
        bases = git("merge-base", "--all", base, head).decode("ascii").splitlines()
        if len(bases) != 1 or not OID.fullmatch(bases[0]):
            return "full"
        raw = git("diff", "--raw", "-z", "--no-renames", "--no-abbrev", bases[0], head, "--")
        return "docs" if is_docs_diff(raw) else "full"
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return "full"


if __name__ == "__main__":
    print(classify(*sys.argv[1:]) if len(sys.argv) == 4 else "full")
