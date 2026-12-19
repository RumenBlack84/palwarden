# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Check that the copyable README quick start matches its standalone files."""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXAMPLES = (
    ("docker/quickstart.compose.yaml", "yaml"),
    ("docker/quickstart.env.example", "dotenv"),
)


def main():
    readme = (ROOT / "README.md").read_bytes()
    failed = False
    for path, language in EXAMPLES:
        link = re.escape(f"[`{path}`]({path})".encode())
        fence = b"```" + language.encode()
        blocks = re.findall(
            rb"^[^\n]*" + link + rb"[^\n]*\n\n" + fence
            + rb"\n(.*?)^```\n",
            readme,
            re.MULTILINE | re.DOTALL,
        )
        if len(blocks) != 1:
            print(f"README.md: expected one {language} code block below the link to {path}", file=sys.stderr)
            failed = True
        elif blocks[0] != (ROOT / path).read_bytes():
            print(f"README.md: {language} code block differs from {path}; copy the example into the block", file=sys.stderr)
            failed = True
    if not failed:
        print("README quick-start blocks match the Compose and env examples.")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
