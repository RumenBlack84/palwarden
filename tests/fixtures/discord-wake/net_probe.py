#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: bounded TCP reachability probe.

Usage: net_probe.py <timeout_s> name=host:port [name=host:port ...]

Emits `name=ok|refused|timeout|err<errno>` per target. Timeouts are bounded
by argv; a timeout is reported as `timeout` (NOT as isolation evidence —
bash pairs every negative with a positive control).
"""
import errno
import socket
import sys

timeout = float(sys.argv[1])
for spec in sys.argv[2:]:
    name, hostport = spec.split("=", 1)
    host, _, port = hostport.rpartition(":")
    try:
        port = int(port)
    except ValueError:
        print("%s=badport" % name, flush=True)
        continue
    try:
        s = socket.create_connection((host, int(port)), timeout=timeout)
        s.close()
        print("%s=ok" % name, flush=True)
    except socket.timeout:
        print("%s=timeout" % name, flush=True)
    except OSError as exc:
        code = exc.errno
        if code == errno.ECONNREFUSED:
            print("%s=refused" % name, flush=True)
        elif code in (errno.ENETUNREACH, errno.EHOSTUNREACH, errno.EACCES,
                      errno.EPERM):
            print("%s=unreachable" % name, flush=True)
        else:
            print("%s=err%s" % (name, code), flush=True)
