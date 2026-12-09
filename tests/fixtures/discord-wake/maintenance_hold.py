#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: hold a REAL maintenance transaction for N seconds.

Runs as root inside the MAIN container — the same real lifecycle module and
lock the supported maintenance paths use (jobd/restore). While it holds,
wake admission and knock wake must refuse and no controller may mutate the
service. Releases by writing idle and releasing the lock.
"""
import sys
import time

sys.path.insert(0, "/usr/local/lib")
import palwarden_lifecycle as lc  # noqa: E402

fd = lc.acquire(timeout=15)
if not lc.begin_transaction("maintenance"):
    print("MAINT_REFUSED_PRESERVED_UNSAFE", flush=True)
    lc.release(fd)
    sys.exit(1)
print("MAINT_ACTIVE", flush=True)
time.sleep(float(sys.argv[1]) if len(sys.argv) > 1 else 25)
lc.write_state("idle")
lc.release(fd)
print("MAINT_RELEASED", flush=True)
