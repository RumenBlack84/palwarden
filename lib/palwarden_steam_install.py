# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Verify SteamCMD's local AppState before Palwarden starts an updated game."""

import argparse
import os
from pathlib import Path
import re
import stat
import sys

APP_ID = "2394010"
MANIFEST_LIMIT = 256 * 1024
SERVER_BINARY = "Pal/Binaries/Linux/PalServer-Linux-Shipping"
FIELDS = {"appid", "buildid", "stateflags"}
# Quoted KeyValues strings may include escaped characters, braces and //.
TOKEN = re.compile(r'\s+|//[^\r\n]*|(?P<quoted>"(?:[^"\\\r\n]|\\[^\r\n])*")|(?P<brace>[{}])')
BUILD = re.compile(r"[1-9][0-9]{0,19}\Z")


class InstallError(Exception):
    pass


def positive_build(value):
    return isinstance(value, str) and BUILD.fullmatch(value) is not None


def tokens(text):
    pos = 0
    while pos < len(text):
        match = TOKEN.match(text, pos)
        if match is None:
            raise InstallError("Steam app manifest has invalid KeyValues syntax")
        if match.lastgroup == "quoted":
            yield "value", match["quoted"][1:-1]
        elif match.lastgroup == "brace":
            yield match["brace"], ""
        pos = match.end()


def app_state(text):
    """Parse the manifest shape, retaining only direct, unique contract fields."""
    stream = iter(tokens(text))
    first = next(stream, None)
    if first is None or first[0] != "value" or first[1].lower() != "appstate":
        raise InstallError("Steam app manifest does not have an AppState root")
    if next(stream, None) != ("{", ""):
        raise InstallError("Steam app manifest has no AppState object")
    depth = 1
    fields = {}
    while depth:
        item = next(stream, None)
        if item is None:
            raise InstallError("Steam app manifest ended inside an object")
        kind, key = item
        if kind == "}":
            depth -= 1
            continue
        if kind != "value":
            raise InstallError("Steam app manifest has an invalid object key")
        value = next(stream, None)
        if value is None or value[0] == "}":
            raise InstallError("Steam app manifest has a missing value")
        key = key.lower()
        if depth == 1 and key in FIELDS:
            if key in fields or value[0] != "value":
                raise InstallError(f"Steam app manifest has an invalid or duplicate {key}")
            fields[key] = value[1]
        if value[0] == "{":
            depth += 1
            if depth > 32:
                raise InstallError("Steam app manifest nesting exceeds limit")
    if next(stream, None) is not None:
        raise InstallError("Steam app manifest has data after AppState")
    return fields


def read_app_state(path):
    # The install tree is writable by Steam. Do not follow a symlink or block
    # on a FIFO while verifying a file from it under an administrative caller.
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise InstallError("Steam app manifest is not a regular file")
        raw = f.read(MANIFEST_LIMIT + 1)
    if len(raw) > MANIFEST_LIMIT:
        raise InstallError("Steam app manifest exceeds size limit")
    return app_state(raw.decode("utf-8-sig"))


def build_id(install_dir, *, expected=None, metadata_only=False, prepare_executables=False):
    directory = Path(install_dir)
    fields = read_app_state(directory / "steamapps" / f"appmanifest_{APP_ID}.acf")
    build = fields.get("buildid")
    if not positive_build(build):
        raise InstallError("Steam app manifest has no valid buildid")
    if not metadata_only:
        if fields.get("appid") != APP_ID or fields.get("stateflags") != "4":
            raise InstallError("Steam app manifest does not report a complete Palworld install (StateFlags=4)")
        if expected is not None and expected != build:
            raise InstallError(f"Steam reports installed build {build}; expected build {expected}")
        for relative in ("PalServer.sh", SERVER_BINARY):
            executable = directory / relative
            try:
                st = executable.lstat()
            except FileNotFoundError:
                raise InstallError(f"missing or non-executable server file: {relative}") from None
            if not stat.S_ISREG(st.st_mode):
                raise InstallError(f"missing or non-executable server file: {relative}")
            # Already usable payload may belong to the host's bind-mount owner.
            # Repair only our own regular files, and only when needed.
            if prepare_executables and not os.access(executable, os.X_OK) and st.st_uid == os.geteuid():
                try:
                    executable.chmod(stat.S_IMODE(st.st_mode) | stat.S_IXUSR, follow_symlinks=False)
                except OSError as exc:
                    raise InstallError(f"could not set execute permission on server file: {relative}") from exc
            if not os.access(executable, os.X_OK):
                raise InstallError(f"missing or non-executable server file: {relative}")
    return build


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("install_dir")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--expected-build")
    mode.add_argument("--metadata-only", action="store_true")
    parser.add_argument("--prepare-executables", action="store_true")
    args = parser.parse_args()
    if args.expected_build is not None and not positive_build(args.expected_build):
        parser.error("expected build must be a positive decimal ID")
    try:
        print(build_id(args.install_dir, expected=args.expected_build, metadata_only=args.metadata_only,
                       prepare_executables=args.prepare_executables))
    except InstallError as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 1
    except (OSError, UnicodeError):
        print("palwarden: could not read a valid local Steam app manifest", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
