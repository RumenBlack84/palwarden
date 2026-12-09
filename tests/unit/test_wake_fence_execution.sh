#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S1b: the FINAL fenced-start boundary (spec 10.2). These drive the REAL
# functions — palwarden_lifecycle.start_if_down and palwarden-jobd's
# _wake_fence_refusal — with injected fixture clocks and stubbed final
# effects (service mutation, readiness, notify). They prove:
#   * a slow supervisor/config/cooldown read cannot consume the fence
#     deadline and still authorize a start (zero service-mutation trace),
#   * a slow cooldown PERSISTENCE is challenged too: the cooldown stays
#     consumed (never refunded) and the start still does not happen,
#   * a valid in-window start may finish readiness after expiry,
#   * lifecycle ownership still excludes competitors during a fenced start,
#   * a queue wait that elapses BOOTTIME while the epoch rolls BACK still
#     refuses at the worker boundary (BOOTTIME is authoritative),
#   * unfenced start_if_down callers behave exactly as before.
# No host clock changes, no sleeps-as-proof, no real services.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="$DIR/../.."
LIB="$ROOT/lib"

WORK="$(mktemp -d)"
export WORK
trap 'rm -rf "$WORK"' EXIT

export PYTHONPATH="$LIB"
export PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock"
export PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/state"
export PALWARDEN_JOBS_DIR="$WORK/jobs"
export PALWARDEN_PARSER_BIN="$ROOT/bin/palworld-config-parser"

cat > "$WORK/driver.py" <<'PY'
import importlib.machinery
import importlib.util
import json
import os
import sys

import palwarden_lifecycle as lc
import palwarden_wake as wake

BOOT = "deadbeef-2222-3333-4444-555555555555"
GEN = "a" * 32
E0 = 1_700_000_000
BT0 = 500 * 10**9  # 500s into this boot
S = 10**9
CFG = {"KNOCK_COOLDOWN": 600}


class Clock:
    def __init__(self):
        self.epoch = E0
        self.bt = BT0

    def advance(self, seconds):
        # Elapsed time advances BOOTTIME only; epoch rollback is explicit.
        self.bt += int(seconds * S)


clock = Clock()
# The shared readers are the only clock/boot sources the production code
# uses; injecting here is the fixture seam (the readers keep __cause__ on
# real failures; nothing here fabricates permissive live state).
wake.read_boot_id = lambda: BOOT
wake.read_epoch_seconds = lambda: clock.epoch
wake.read_boottime_ns = lambda: clock.bt


def fresh_fence():
    return wake.mint_fence(GEN)


def fast_service(service=None):
    return "running" if TRACE["starts"] else "stopped"


def slow_service(service=None):
    clock.advance(16)  # a supervisor read slower than the whole fence window
    return "running" if TRACE["starts"] else "stopped"


def setup():
    global TRACE
    TRACE = {"starts": [], "cooldown_writes": [], "competitor": None}
    lc.read_state = lambda: {"status": "idle", "generation": GEN,
                             "operation": None, "updated": None}
    lc.service_state = fast_service
    lc.cooldown_status = lambda *a, **k: ("missing", None)
    lc.write_cooldown = lambda path=None, at_ms=None: (
        TRACE["cooldown_writes"].append(1) or 0)
    lc._start_service = lambda fd, service=None: TRACE["starts"].append("start")
    lc._readiness = lambda *a, **k: "healthy"
    lc._notify = lambda *a, **k: None
    lc.ensure_state()


def run(**kw):
    fd = lc.acquire(timeout=0)
    try:
        return lc.start_if_down(fd, **kw)
    finally:
        lc.release(fd)


def check(name, cond, detail=""):
    print("%s=%s" % (name, "ok" if cond else "WRONG:" + str(cond) + str(detail)))


# --- 1. slow read consumes the deadline: refused, zero starts, zero cooldown
setup()
lc.service_state = slow_service
r = run(fence=fresh_fence(), config=CFG)
check("slow_read.refused", r["status"] == "refused", r)
check("slow_read.no_start", TRACE["starts"] == [])
check("slow_read.no_cooldown_write", TRACE["cooldown_writes"] == [],
      "the gate runs before the cooldown write")

# --- 2. slow cooldown persistence: refused, cooldown consumed, never refunded
setup()
def slow_write(path=None, at_ms=None):
    TRACE["cooldown_writes"].append(1)
    clock.advance(16)  # the fsync itself outlives the fence
    return 0
lc.write_cooldown = slow_write
r = run(fence=fresh_fence(), config=CFG)
check("slow_write.refused", r["status"] == "refused", r)
check("slow_write.no_start", TRACE["starts"] == [])
check("slow_write.cooldown_consumed", TRACE["cooldown_writes"] == [1],
      "persist-before-start stands; nothing refunds it")

# --- 3. valid in-window start; readiness may finish after expiry
setup()
def late_readiness(*a, **k):
    clock.advance(20)
    return "healthy"
lc._readiness = late_readiness
fence = fresh_fence()
r = run(fence=fence, config=CFG)
check("valid.started", r["status"] == "started", r)
check("valid.one_start", TRACE["starts"] == ["start"])
check("valid.readiness", r.get("readiness") == "healthy")

# --- 4. ownership still excludes competitors during a fenced start
setup()
def probing_service(service=None):
    if TRACE["competitor"] is None:
        try:
            fd2 = lc.acquire(timeout=0)
            lc.release(fd2)
            TRACE["competitor"] = "allowed"
        except lc.LifecycleError:
            TRACE["competitor"] = "excluded"
    return "running" if TRACE["starts"] else "stopped"
lc.service_state = probing_service
r = run(fence=fresh_fence(), config=CFG)
check("ownership.started", r["status"] == "started", r)
check("ownership.excluded", TRACE["competitor"] == "excluded")

# --- 5. queue wait: BOOTTIME elapsed while the epoch rolls BACK -> refused
setup()
loader = importlib.machinery.SourceFileLoader(
    "jobd_exec", os.path.join(os.environ["ROOT"], "sbin", "palwarden-jobd"))
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
sys.modules[loader.name] = mod
loader.exec_module(mod)
fence = fresh_fence()          # admitted fresh...
clock.advance(16)              # ...waits in the queue past its BOOTTIME life...
clock.epoch -= 30              # ...while the wall clock rolls BACKWARD
r = mod._wake_fence_refusal(fence)
check("queue_wait.refused", r is not None and "expired" in r, r)

# --- 6. unfenced callers are unchanged: a slow read still starts normally
setup()
lc.service_state = slow_service
r = run(config=CFG)
check("unfenced.started", r["status"] == "started", r)
check("unfenced.one_start", TRACE["starts"] == ["start"])
PY

out="$(ROOT="$ROOT" PYTHONPYCACHEPREFIX="$WORK/pycache" python3 "$WORK/driver.py" 2>&1)"
get() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }

assert_eq "$(get slow_read.refused)" "ok" \
  "a supervisor read that consumes the fence window refuses the start"
assert_eq "$(get slow_read.no_start)" "ok" \
  "the expiry case leaves the service-mutation trace empty"
assert_eq "$(get slow_read.no_cooldown_write)" "ok" \
  "the final gate runs before the cooldown is written"
assert_eq "$(get slow_write.refused)" "ok" \
  "a cooldown persistence that consumes the fence window refuses the start"
assert_eq "$(get slow_write.no_start)" "ok" \
  "the post-write gate still issues zero start commands"
assert_eq "$(get slow_write.cooldown_consumed)" "ok" \
  "the consumed cooldown is never refunded or cleared"
assert_eq "$(get valid.started)" "ok" \
  "a fence valid at the start decision starts once"
assert_eq "$(get valid.one_start)" "ok" "exactly one start command"
assert_eq "$(get valid.readiness)" "ok" \
  "readiness finishing after expiry does not undo a valid start"
assert_eq "$(get ownership.started)" "ok" "the fenced start runs under ownership"
assert_eq "$(get ownership.excluded)" "ok" \
  "lifecycle ownership still excludes competitors mid-start"
assert_eq "$(get queue_wait.refused)" "ok" \
  "elapsed BOOTTIME refuses at the worker boundary despite a rolled-back epoch"
assert_eq "$(get unfenced.started)" "ok" \
  "unfenced start_if_down callers keep their existing behaviour"
assert_eq "$(get unfenced.one_start)" "ok" "the unfenced path still starts once"

assert_report
