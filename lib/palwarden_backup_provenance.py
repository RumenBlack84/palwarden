# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Record build provenance without mistaking installed binaries for a save writer."""

import argparse
import json
import os
import sys
from pathlib import Path

from palwarden_release_pointer import InvalidPointer, open_current
from palwarden_steam_install import APP_ID, InstallError, positive_build, read_app_state
from palwarden_supervised import observe_world_writer
from palwarden_world_writer import WorldWriterError, configured_writer


def _complete_build(root_fd):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("steamapps", flags, dir_fd=root_fd)
    try:
        fields = read_app_state(Path(f"/proc/self/fd/{fd}") / f"appmanifest_{APP_ID}.acf")
    finally:
        os.close(fd)
    build = fields.get("buildid")
    if fields.get("appid") == APP_ID and fields.get("stateflags") == "4" and positive_build(build):
        return build
    return None


def installed_target(root):
    """Return the observed build and directory identity from the same open tree."""
    root = Path(root)
    try:
        if os.path.lexists(root / "current"):
            with open_current(root) as (release, fd):
                build = _complete_build(fd)
                st = os.fstat(fd)
                if build == release.split("-", 1)[0]:
                    return build, release, st.st_dev, st.st_ino
        else:
            fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                build = _complete_build(fd)
                st = os.fstat(fd)
                if build is not None:
                    return build, None, st.st_dev, st.st_ino
            finally:
                os.close(fd)
    except (InvalidPointer, InstallError, OSError, UnicodeError):
        pass
    return None


def installed_provenance(root):
    """Classify a valid local manifest as installed-only, not as a world writer."""
    target = installed_target(root)
    build = target[0] if target is not None else None
    return {"version": 1, "source": "installed-only" if build else "unknown", "build": build}


def _known_world(root, saved, *, observe):
    if (saved is None or os.environ.get("PALWARDEN_CONTAINER") != "1"
            or os.environ.get("PALWARDEN_MODE") != "embedded"):
        return None
    try:
        if not saved.samefile(root / "Pal/Saved"):
            return None
        writer = configured_writer(root, saved)
        evidence = writer.known_evidence()
        if evidence is None and observe and writer.has_record():
            observe_world_writer(writer)
            evidence = writer.known_evidence()
        return evidence
    except (WorldWriterError, OSError):
        return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--saved", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--snapshot", type=Path, help="write private evidence alongside archive staging")
    mode.add_argument("--verify", type=Path, help="recheck that any claimed world build survived backup creation")
    args = parser.parse_args()
    if args.verify is not None:
        try:
            with args.verify.open("rb") as stream:
                snapshot = json.loads(stream.read(4097))
        except (OSError, ValueError, RecursionError):
            return 65
        if snapshot is not None and snapshot != _known_world(args.root, args.saved, observe=False):
            print("palworld-backup: world writer changed during archive creation; no archive was published",
                  file=sys.stderr)
            return 65
        return 0
    evidence = _known_world(args.root, args.saved, observe=True) if args.snapshot is not None else None
    if args.snapshot is not None:
        args.snapshot.write_text(json.dumps(evidence, sort_keys=True), encoding="ascii")
    if evidence is None:
        data = installed_provenance(args.root)
    else:
        data = {"version": 1, "source": "last-known-world", "build": evidence["release"].split("-", 1)[0]}
    print(json.dumps(data))
    return 0


if __name__ == "__main__":
    sys.exit(main())
