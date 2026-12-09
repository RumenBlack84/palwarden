#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: sentinel REST impersonator for the A8 credential test.

Runs INSIDE the actual sidecar (bot container, real uid/caps/security) bound
to the game REST port on the bot's own network. Reads the synthetic admin
sentinel from STDIN (never argv/env/logs). For every request it records only:
a request count and whether the Authorization header equals the expected
`Basic base64(admin:<sentinel>)` value — compared internally, the sentinel is
never echoed.

GET /__stats -> {"requests": N, "matches": M} (the stats call itself is not
counted). Any other request answers a minimal REST-shaped 200 so a real
client cannot tell it is being watched.
"""
import base64
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

SENTINEL = sys.stdin.readline().rstrip("\n")
if not SENTINEL:
    print("IMPERSONATOR_NO_SENTINEL", flush=True)
    sys.exit(2)
EXPECTED = "Basic " + base64.b64encode(
    ("admin:" + SENTINEL).encode()).decode()
PORT = int(os.environ.get("PWTEST_PORT", "8212"))

STATE = {"requests": 0, "matches": 0}


class H(BaseHTTPRequestHandler):
    def _handle(self):
        if self.path == "/__stats":
            body = json.dumps(STATE).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        STATE["requests"] += 1
        auth = self.headers.get("Authorization", "")
        if auth == EXPECTED:
            STATE["matches"] += 1
        body = b'{"version":"impersonated","servername":"x"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = _handle
    do_POST = _handle

    def log_message(self, *a):
        pass


print("IMPERSONATOR_READY port=%d uid=%d" % (PORT, os.getuid()), flush=True)
HTTPServer(("0.0.0.0", PORT), H).serve_forever()
