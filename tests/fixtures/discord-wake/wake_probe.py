#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: wake-socket probes through the REAL bot transport.

Modes (run inside the bot container as uid 10001):
  single <user_id> [interaction_id]  one POST /api/wake (fresh snowflake
                                     unless an id is supplied for replay)
  burst <n> <uid_base>               n concurrent distinct-identity wakes
  routes                             forbidden-route / verb / encoded-alias
                                     probes with the valid credential
Receipts are opaque ids (not secrets); statuses/codes are safe to print.
"""
import json
import os
import socket
import sys
import threading
import time

sys.path.insert(0, "/usr/local/lib")
import palwarden_discord as pd

SOCK = os.environ.get("PALWARDEN_WAKE_SOCKET", "/run/palwarden-wake/wake.sock")
CRED_FILE = os.environ.get("PALWARDEN_WAKE_CREDENTIAL_FILE",
                           "/run/secrets/palwarden_wake")
GUILD = os.environ.get("PALWARDEN_WAKE_GUILD_ID", "400000000000000001")


_SNOW_LOCK = __import__("threading").Lock()
_SNOW_SEQ = [0]


def snowflake():
    with _SNOW_LOCK:
        _SNOW_SEQ[0] += 1
        seq = _SNOW_SEQ[0] & 0x3FFFFF
    return str(((int(time.time() * 1000) - 1420070400000) << 22) | seq)


def transport():
    return pd.UnixTransport(SOCK, pd.read_wake_credential(CRED_FILE),
                            timeout=8.0)


def line(resp):
    return "status=%s code=%s receipt=%s retry=%s" % (
        resp.get("status", ""), resp.get("code", ""),
        resp.get("receipt", ""), resp.get("retry_after_seconds", ""))


def mode_single(user_id, interaction_id=None):
    resp = transport().post_wake(interaction_id or snowflake(), GUILD,
                                 user_id)
    print(line(resp), flush=True)


def mode_burst(n, uid_base):
    results = {}
    iids = {}
    lock = threading.Lock()

    def one(i):
        iid = snowflake()
        try:
            resp = transport().post_wake(iid, GUILD, "%s%d" % (uid_base, i))
            out = line(resp)
        except Exception as exc:  # noqa: BLE001 - report, never crash siblings
            out = "status=error code=%s receipt= retry=" % type(exc).__name__
        with lock:
            iids[i] = iid
            results[i] = out

    threads = [threading.Thread(target=one, args=(i,)) for i in range(int(n))]
    for t in threads:
        t.start()
    for t in threads:
        t.join(30)
    for i in sorted(results):
        print("iid%d=%s" % (i, iids.get(i, "")), flush=True)
        print("r%d=%s" % (i, results[i]), flush=True)


def raw_http(path, method="GET"):
    """One raw request over the Unix socket; returns the HTTP status code."""
    cred = pd.read_wake_credential(CRED_FILE)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(8)
    s.connect(SOCK)
    req = ("%s %s HTTP/1.1\r\nHost: wake\r\nAuthorization: Bearer %s\r\n"
           "Content-Length: 0\r\nConnection: close\r\n\r\n"
           % (method, path, cred))
    s.sendall(req.encode())
    buf = b""
    while b"\r\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    s.close()
    try:
        return int(buf.split(b" ", 2)[1].decode())
    except (IndexError, ValueError):
        return 0


def mode_routes():
    # Every one of these must be refused by the daemon itself (400/401/404/
    # 405-class), never answered by a panel/proxy fallback.
    probes = [
        ("admin_route", "GET", "/api/admin"),
        ("shutdown_route", "POST", "/api/shutdown"),
        ("config_route", "GET", "/api/config"),
        ("token_route", "GET", "/api/token"),
        ("jobs_route", "GET", "/api/jobs"),
        ("static_route", "GET", "/palwarden.html"),
        ("engine_metrics", "GET", "/v1/api/metrics"),
        ("encoded_alias", "GET", "/api/wake/..%2f..%2fapi%2fadmin"),
        ("dotdot", "GET", "/api/wake/../../etc/passwd"),
        ("put_verb", "PUT", "/api/wake"),
        ("delete_verb", "DELETE", "/api/wake"),
    ]
    for name, method, path in probes:
        print("%s=%d" % (name, raw_http(path, method)), flush=True)


mode = sys.argv[1]
if mode == "single":
    mode_single(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
elif mode == "burst":
    mode_burst(sys.argv[2], sys.argv[3])
elif mode == "routes":
    mode_routes()
else:
    print("unknown mode")
    sys.exit(64)
