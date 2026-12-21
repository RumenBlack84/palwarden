# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Refuse a 1.0.0 backfill unless the public tag is absent or package is new."""
import http.client
import json
import os
import sys
from urllib.parse import urlencode

import ghcr_manifest

OWNER = "rumenblack84"
NAME = "palwarden-discord-bot"
PACKAGE = f"{OWNER}/{NAME}"
VERSION = "1.0.0"


def package_metadata_status():
    conn = http.client.HTTPSConnection("api.github.com", timeout=15)
    try:
        conn.request("GET", f"/users/{OWNER}/packages/container/{NAME}", headers={
            "Authorization": "Bearer " + os.environ["GH_TOKEN"],
            "Accept": "application/vnd.github+json",
            "User-Agent": "palwarden-discord-backfill",
        })
        return conn.getresponse().status
    finally:
        conn.close()


def check():
    try:
        digest = ghcr_manifest.resolve(PACKAGE, VERSION)
    except ghcr_manifest.RegistryError:
        # GHCR denies anonymous token acquisition before the first public push.
        # Require an authenticated package 404 in addition to that exact denial.
        # A private/inaccessible package may also look absent; GHCR still
        # enforces package authorization at push. Do not accept a known private
        # package, ambiguous transport errors, or a different registry status.
        query = urlencode({"service": "ghcr.io", "scope": f"repository:{PACKAGE}:pull"})
        status, _, body = ghcr_manifest.request(f"/token?{query}", {})
        if (status == 403 and any(isinstance(item, dict) and item.get("code") == "DENIED"
                                  for item in json.loads(body).get("errors", []))
                and package_metadata_status() == 404):
            print("Package not visible to the workflow; attempting first publication.")
            return 0
        raise
    if digest is not None:
        print(f"Refusing to overwrite {PACKAGE}:{VERSION}", file=sys.stderr)
        return 1
    print(f"Public package exists and version {VERSION} is absent.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(check())
    except (ghcr_manifest.RegistryError, OSError, http.client.HTTPException,
            ValueError, TypeError, AttributeError, KeyError):
        sys.exit("Unable to establish safe conditions for backfill; no push attempted.")
