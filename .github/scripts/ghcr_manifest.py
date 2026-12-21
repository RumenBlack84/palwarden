# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Check a GHCR manifest using only an anonymous pull token."""

import http.client
import json
import re
import sys
from urllib.parse import quote, urlencode

DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
PACKAGE = re.compile(r"[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*")
TAG = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}")
ACCEPT = ", ".join((
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.docker.distribution.manifest.v2+json",
))


class RegistryError(Exception):
    pass


def request(path, headers):
    # Fixed HTTPS host and no redirects/configured Docker credentials.
    conn = http.client.HTTPSConnection("ghcr.io", timeout=15)
    try:
        conn.request("GET", path, headers=headers)
        response = conn.getresponse()
        body = (response.read(65537)
                if path.startswith("/token?") or response.status == 404 else b"")
        if len(body) > 65536:
            raise RegistryError("Registry response exceeds size limit")
        return response.status, response.getheader("Docker-Content-Digest"), body
    finally:
        conn.close()


def resolve(package, tag):
    if not PACKAGE.fullmatch(package) or not TAG.fullmatch(tag):
        raise RegistryError("Invalid GHCR package or tag")
    query = urlencode({"service": "ghcr.io", "scope": f"repository:{package}:pull"})
    status, _, body = request(f"/token?{query}", {})
    if status != 200:
        raise RegistryError(f"Anonymous token request failed (HTTP {status})")
    token = json.loads(body).get("token")
    if not isinstance(token, str) or not re.fullmatch(r"[A-Za-z0-9_./+=-]+", token):
        raise RegistryError("Invalid anonymous registry token response")
    status, digest, body = request(
        f"/v2/{package}/manifests/{quote(tag, safe='')}",
        {"Authorization": f"Bearer {token}", "Accept": ACCEPT},
    )
    if status == 404:
        errors = json.loads(body).get("errors")
        if (isinstance(errors, list) and errors and
                all(isinstance(item, dict) and item.get("code") == "MANIFEST_UNKNOWN"
                    for item in errors)):
            return None
    if status != 200:
        raise RegistryError(f"Anonymous manifest request failed (HTTP {status})")
    if not digest or not DIGEST.fullmatch(digest):
        raise RegistryError("Registry returned no valid manifest digest")
    return digest


def main(argv):
    if len(argv) not in (2, 3) or (len(argv) == 3 and not DIGEST.fullmatch(argv[2])):
        print("Usage: ghcr_manifest.py OWNER/PACKAGE TAG [EXPECTED_DIGEST]", file=sys.stderr)
        return 2
    try:
        digest = resolve(*argv[:2])
    except RegistryError as exc:
        print(exc, file=sys.stderr)
        return 2
    except (OSError, http.client.HTTPException, ValueError, AttributeError):
        print("Anonymous registry request or response invalid", file=sys.stderr)
        return 2
    if digest is None:
        return 3
    if len(argv) == 3 and digest != argv[2]:
        print("Anonymous registry manifest digest does not match", file=sys.stderr)
        return 2
    print(digest)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
