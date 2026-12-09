#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S2 wake receipt store: durable admission, quotas, the ordered admission
# transaction, crash-safe no-overwrite publication, conservative
# reconciliation, and the private/public response boundary.
#
# Verification tiers, honestly labeled:
#   * REAL durable state: real SQLite files, real queue files, real process
#     kills at injected durable boundaries, real flocks from a separate
#     process. Committed state surviving a kill is process-death durability;
#     it is NOT a simulated-power-loss or hardware guarantee.
#   * Injected clocks/boot identity (no host clock work).
#   * Threads and isolated processes contend the same admission mutex.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
LIB="$DIR/../../lib"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PREAMBLE='
import json, os
WORK = os.environ["WORK"]
import palwarden_wake_store as ws
import palwarden_jobs as jobs
import palwarden_wake as wake
BOOT = "11111111-2222-3333-4444-555555555555"
BOOT2 = "99999999-8888-7777-6666-555555555555"
GEN = "a" * 32
clock = {"epoch": 1_800_000_000, "boottime": 10**12, "boot": BOOT}
def mk(state="state", **kw):
    opts = dict(epoch_fn=lambda: clock["epoch"],
                boottime_fn=lambda: clock["boottime"],
                boot_id_fn=lambda: clock["boot"])
    opts.update(kw)
    return ws.WakeStore(os.path.join(WORK, state), **opts)
def admit(store, iid, user="20", guild="10", bot="bot1", epoch=None,
          status="idle", gen=GEN):
    return store.admit(bot_label=bot, interaction_id=str(iid),
                       guild_id=guild, user_id=user,
                       interaction_epoch=clock["epoch"] if epoch is None
                       else epoch, generation=gen, lifecycle_status=status)
def job_files():
    d = jobs.JOBS_DIR
    return sorted(p.name for p in d.glob("*.json")) if d.exists() else []
def intent(store, receipt):
    c = store._conn()
    try:
        return ws._intent_row(c, receipt)
    finally:
        c.close()
'

py() { env WORK="$WORK" PALWARDEN_JOBS_DIR="$WORK/jobs" PYTHONPATH="$LIB" python3 -c "$PREAMBLE$1"; }
reset() { rm -rf "$WORK/jobs" "$WORK/state"; }

# =========================================================================
# 1. One REAL durable admission -> publication -> reopen roundtrip, and one
#    early rejection, before anything else (helper-contract proof).
# =========================================================================
reset
out="$(py '
store = mk()
d = admit(store, 111)
assert d["outcome"] == "accepted" and d["code"] == "receipt_accepted", d
row = intent(store, d["receipt"])
job = jobs.read_job(row["job_id"])
assert job is not None and job["action"] == "server_wake", job
assert job["state"] == "queued"
# reopen (fresh store object over the same files) still resolves the receipt
store2 = mk()
pub = store2.public_receipt(d["receipt"])
assert pub["status"] == "processing", pub
# early rejection: stale interaction refuses with nothing written
d2 = admit(store2, 222, epoch=clock["epoch"] - 400)
assert d2["outcome"] == "refused" and d2["code"] == "stale_interaction", d2
assert job_files() == [row["job_id"] + ".json"], job_files()
print("ok")')"
assert_eq "$out" "ok" "real durable admission->publication->reopen roundtrip + early rejection"

# --- file permissions: 0700 dir, 0600 DB ------------------------------------
reset
out="$(py '
admit(mk(), 1)
dmode = oct(os.stat(os.path.join(WORK, "state")).st_mode & 0o777)
bmode = oct(os.stat(os.path.join(WORK, "state", "receipts.sqlite3")).st_mode & 0o777)
print(dmode, bmode)')"
assert_eq "$out" "0o700 0o600" "state dir is 0700 and the DB file is 0600"

# --- journal survives a mid-transaction kill at 0600 and rolls back ---------
# Real process death between BEGIN IMMEDIATE and COMMIT: the leftover
# rollback journal must be private (0600) and the reopen must recover with
# the transaction un-applied.
reset
cat > "$WORK/journal_child.py" <<'EOF'
import os, sys
import palwarden_wake_store as ws
os.umask(0o022)  # hostile umask: the DB perms must not depend on it
s = ws.WakeStore(os.path.join(os.environ["WORK"], "state"),
                 epoch_fn=lambda: 1, boottime_fn=lambda: 1,
                 boot_id_fn=lambda: "11111111-2222-3333-4444-555555555555")
c = s._conn()
c.execute("BEGIN IMMEDIATE")
c.execute("INSERT INTO store_meta (key,value) VALUES ('x','y')")
sys.stdout.flush()
os._exit(9)
EOF
env WORK="$WORK" PALWARDEN_JOBS_DIR="$WORK/jobs" PYTHONPATH="$LIB" \
  python3 "$WORK/journal_child.py" >/dev/null 2>&1
out="$(py '
d = os.path.join(WORK, "state")
left = {}
for f in sorted(os.listdir(d)):
    left[f] = oct(os.stat(os.path.join(d, f)).st_mode & 0o777)
print("journal" if "receipts.sqlite3-journal" in left else "NO-JOURNAL")
print("journal-mode-" + left.get("receipts.sqlite3-journal", "?"))
store = mk()
c = store._conn()
n = c.execute("SELECT COUNT(*) FROM store_meta").fetchone()[0]
c.close()
print("rolled-back" if n == 0 else "COMMITTED-LEAK")')"
assert_eq "$out" "journal
journal-mode-0o600
rolled-back" "mid-transaction kill leaves a 0600 journal and reopens rolled back"

# =========================================================================
# 2. Schema lifecycle: reject corrupt / newer / unknown; never reset.
# =========================================================================
reset
out="$(py '
admit(mk(), 1)
path = os.path.join(WORK, "state", "receipts.sqlite3")
original = open(path, "rb").read()
open(path, "wb").write(b"x" * 4096)
try:
    mk().public_receipt("0" * 32)
    print("ACCEPTED")
except ws.WakeStoreError as exc:
    print(exc.code)
print("still-garbage" if open(path, "rb").read() == b"x" * 4096 else "REWRITTEN")')"
assert_eq "$out" "store_corrupt
still-garbage" "a corrupt DB is refused as store_corrupt and never auto-reset"

reset
out="$(py '
import sqlite3
os.makedirs(os.path.join(WORK, "state"), mode=0o700, exist_ok=True)
path = os.path.join(WORK, "state", "receipts.sqlite3")
c = sqlite3.connect(path)
c.execute("CREATE TABLE someone_elses (x)")
c.execute("PRAGMA user_version=2")
c.commit(); c.close()
try:
    mk().public_receipt("0" * 32)
    print("ACCEPTED")
except ws.WakeStoreError as exc:
    print(exc.code)
c = sqlite3.connect(path)
print("still-v2" if c.execute("PRAGMA user_version").fetchone()[0] == 2 else "DOWNGRADED")
c.close()')"
assert_eq "$out" "store_schema_unsupported
still-v2" "a newer schema version is refused and never downgraded"

reset
out="$(py '
import sqlite3
os.makedirs(os.path.join(WORK, "state"), mode=0o700, exist_ok=True)
path = os.path.join(WORK, "state", "receipts.sqlite3")
c = sqlite3.connect(path)
c.execute("CREATE TABLE someone_elses (x)")
c.commit(); c.close()
try:
    mk().public_receipt("0" * 32)
    print("ACCEPTED")
except ws.WakeStoreError as exc:
    print(exc.code)')"
assert_eq "$out" "store_schema_unsupported" "an unknown schema (v0 with foreign tables) is refused"

# --- hostile state directory: symlink or group-readable -> unavailable -----
reset
out="$(py '
real = os.path.join(WORK, "real-state")
os.makedirs(real, mode=0o700)
link = os.path.join(WORK, "state")
os.symlink(real, link)
try:
    admit(mk(), 1)
    print("FOLLOWED")
except ws.WakeStoreError as exc:
    print(exc.code)')"
assert_eq "$out" "store_unavailable" "a symlinked state directory is refused, not followed"

reset
out="$(py '
store = mk()
admit(store, 1)
os.chmod(os.path.join(WORK, "state"), 0o750)
try:
    admit(mk(), 2)
    print("ACCEPTED")
except ws.WakeStoreError as exc:
    print(exc.code)')"
assert_eq "$out" "store_unavailable" "a group-accessible state directory is refused"

# --- invalid limits fail startup; no disable sentinel ------------------------
out="$(py '
bad = []
for kw in ({"player_window_seconds": 0}, {"player_window_seconds": 3601},
           {"aggregate_window_seconds": 0}, {"aggregate_window_seconds": 3601},
           {"aggregate_count": 0}, {"aggregate_count": 101},
           {"aggregate_count": True}, {"player_window_seconds": True}):
    try:
        mk(**kw)
        bad.append(repr(kw))
    except ws.WakeStoreError as exc:
        if exc.code != "store_config_invalid":
            bad.append(repr((kw, exc.code)))
print("all-refused" if not bad else "WRONG %r" % (bad,))')"
assert_eq "$out" "all-refused" "out-of-range or bool limits fail startup"

# =========================================================================
# 3. Idempotency: exact replay, conflict-before-quota, coalescing.
# =========================================================================
reset
out="$(py '
store = mk()
d = admit(store, 111, user="20")
d2 = admit(store, 111, user="20")
assert d2["outcome"] == "replay" and d2["receipt"] == d["receipt"], d2
# one receipt, one job file, one quota event
assert job_files() == [intent(store, d["receipt"])["job_id"] + ".json"]
c = store._conn()
q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
i = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
c.close()
assert (q, i) == (1, 1), (q, i)
print("ok")')"
assert_eq "$out" "ok" "exact duplicate resolves one receipt, one job, one quota event"

# --- replay resolves even when the quota is now full and stale --------------
reset
out="$(py '
store = mk(aggregate_count=2)
d = admit(store, 111, user="20")
# fill the aggregate quota with a second player
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "accepted", d2
# now quota is full AND the original interaction is beyond freshness
clock["epoch"] += 400
d3 = admit(store, 111, user="20")
assert d3["outcome"] == "replay" and d3["receipt"] == d["receipt"], d3
print("ok")')"
assert_eq "$out" "ok" "exact replay resolves before quota and freshness, even when full"

# --- changed identity conflicts BEFORE quota; nothing is written ------------
reset
out="$(py '
store = mk()
d = admit(store, 111, user="20")
before = job_files()
c = store._conn()
q0 = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
d2 = admit(store, 111, user="999")
assert d2["outcome"] == "refused" and d2["code"] == "conflict_identity", d2
c = store._conn()
q1 = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
assert q1 == q0, (q0, q1)
assert job_files() == before
# and the original receipt is untouched
assert store.public_receipt(d["receipt"])["status"] == "processing"
print("ok")')"
assert_eq "$out" "ok" "changed identity conflicts before quota and writes nothing"

# --- coalescing: distinct players share the BOT wake, each costs quota ------
reset
out="$(py '
store = mk()
d1 = admit(store, 111, user="20")
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "accepted" and d2["receipt"] == d1["receipt"], d2
assert len(job_files()) == 1, job_files()
c = store._conn()
q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
assert q == 2, q
print("ok")')"
assert_eq "$out" "ok" "distinct interactions coalesce into one BOT job, each reserving quota"

# --- per-player quota: second request from the same player refused ----------
reset
out="$(py '
store = mk()
d1 = admit(store, 111, user="20")
d2 = admit(store, 112, user="20")
assert d2["outcome"] == "refused" and d2["code"] == "quota_player", d2
assert d2["retry_after_seconds"] == 60, d2
assert len(job_files()) == 1
print("ok")')"
assert_eq "$out" "ok" "one wake per player per window; refusal carries retry-after"

# --- aggregate quota ----------------------------------------------------------
reset
out="$(py '
store = mk(aggregate_count=2)
assert admit(store, 111, user="20")["outcome"] == "accepted"
assert admit(store, 112, user="21")["outcome"] == "accepted"
d = admit(store, 113, user="22")
assert d["outcome"] == "refused" and d["code"] == "quota_aggregate", d
# S2-05: the hint names the AGGREGATE window that actually gates this refusal
assert d["retry_after_seconds"] == 60, d
print("ok")')"
assert_eq "$out" "ok" "aggregate window caps distinct players"

# --- quota survives reopen (durable, not in-memory) ---------------------------
reset
out="$(py '
admit(mk(), 111, user="20")
d = admit(mk(), 112, user="20")
assert d["outcome"] == "refused" and d["code"] == "quota_player", d
print("ok")')"
assert_eq "$out" "ok" "quota events persist across store reopen"

# --- coalescing never adopts a panel/local job --------------------------------
reset
out="$(py '
panel = jobs.create_job("backup", {})
d = admit(mk(), 111)
row = intent(mk(), d["receipt"])
assert row["job_id"] != panel["id"]
got = jobs.read_job(panel["id"])
assert got["state"] == "queued" and got["action"] == "backup", got
assert jobs.read_job(row["job_id"])["action"] == "server_wake"
print("ok")')"
assert_eq "$out" "ok" "admission never adopts or reveals a panel job"

# --- lifecycle not idle refuses a NEW intent, writes nothing ------------------
reset
out="$(py '
d = admit(mk(), 111, status="starting")
assert d["outcome"] == "refused" and d["code"] == "refused_busy", d
assert job_files() == []
c = mk()._conn()
n = c.execute("SELECT COUNT(*) FROM wake_intents").fetchone()[0]
c.close()
assert n == 0, n
print("ok")')"
assert_eq "$out" "ok" "non-idle lifecycle refuses new admission with nothing written"

# --- identity validation --------------------------------------------------------
reset
out="$(py '
store = mk()
bad = []
for kw in ({"interaction_id": "abc"}, {"interaction_id": ""},
           {"guild_id": "-1"}, {"user_id": "1.5"},
           {"interaction_epoch": True}, {"interaction_epoch": -1}):
    args = dict(bot_label="bot1", interaction_id="1", guild_id="10",
                user_id="20", interaction_epoch=clock["epoch"],
                generation=GEN, lifecycle_status="idle")
    args.update(kw)
    try:
        store.admit(**args)
        bad.append(repr(kw))
    except ValueError:
        pass
try:
    store.admit(bot_label="bad label", interaction_id="1", guild_id="10",
                user_id="20", interaction_epoch=clock["epoch"],
                generation=GEN, lifecycle_status="idle")
    bad.append("bot-label")
except ws.WakeStoreError as exc:
    if exc.code != "store_config_invalid":
        bad.append(exc.code)
print("all-refused" if not bad else "WRONG %r" % (bad,))')"
assert_eq "$out" "all-refused" "malformed identifiers and bool-as-int epochs are refused"

# --- freshness boundaries: 300s/30s inclusive, 301/31 refused -----------------
reset
out="$(py '
store = mk()
e = clock["epoch"]
assert admit(store, 1, user="1", epoch=e - 300)["outcome"] == "accepted"
assert admit(store, 2, user="2", epoch=e - 301)["code"] == "stale_interaction"
assert admit(store, 3, user="3", epoch=e + 30)["outcome"] == "accepted"
assert admit(store, 4, user="4", epoch=e + 31)["code"] == "future_interaction"
print("ok")')"
assert_eq "$out" "ok" "freshness window boundaries are exact"

# =========================================================================
# 4. Clock guards: boot quarantine and epoch rollback (injected clocks).
# =========================================================================
reset
out="$(py '
store = mk(player_window_seconds=120, aggregate_window_seconds=60)
d = admit(store, 111)
# host reboot: NEW admissions refused for the LARGEST window (120s)
clock["boot"] = BOOT2
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "unavailable" and d2["code"] == "boot_quarantine", d2
assert d2["retry_after_seconds"] == 120, d2
# historical receipts remain readable during quarantine
assert store.public_receipt(d["receipt"])["status"] == "processing"
clock["epoch"] += 119
assert admit(store, 113, user="22")["code"] == "boot_quarantine"
clock["epoch"] += 2
assert admit(store, 114, user="22")["outcome"] == "accepted"
print("ok")')"
assert_eq "$out" "ok" "boot change quarantines new admissions for the largest window"

reset
out="$(py '
store = mk()
d = admit(store, 111, user="20")
# wall-clock rollback below the persisted high-watermark
clock["epoch"] -= 100
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "unavailable" and d2["code"] == "clock_rollback", d2
# exact replay still resolves during the pause
d3 = admit(store, 111, user="20")
assert d3["outcome"] == "replay" and d3["receipt"] == d["receipt"], d3
# history untouched
c = store._conn()
n = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
assert (n, q) == (1, 1), (n, q)
# real time catching up to the high-watermark resumes admissions
clock["epoch"] += 101
assert admit(store, 113, user="21")["outcome"] == "accepted"
print("ok")')"
assert_eq "$out" "ok" "epoch rollback pauses NEW admissions without deleting history"

# =========================================================================
# 5. Reconciliation: link matching jobs; unknown otherwise; never publish.
# =========================================================================
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
fence_before = row["fence_json"]
# simulate a crash before the submitted update
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
r = store.reconcile(d["receipt"])
assert r["phase"] == "submitted", r
assert r["job_id"] == row["job_id"]
after = intent(store, d["receipt"])
assert after["fence_json"] == fence_before, "fence regenerated!"
assert job_files() == [row["job_id"] + ".json"]
print("ok")')"
assert_eq "$out" "ok" "reconcile links an existing matching job without regenerating"

reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
# the job vanished (pruned/lost) while the intent says reserved
jobs.job_path(row["job_id"]).unlink()
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
r = store.reconcile(d["receipt"])
assert r["phase"] == "unknown" and r["outstanding"] == 1, r
# NEVER recovery-publish: still zero job files, same assigned id
assert job_files() == [], job_files()
assert r["job_id"] == row["job_id"]
pub = store.public_receipt(d["receipt"])
assert pub == {"version": 1, "status": "unknown", "code": "unknown_outcome"}, pub
# a DIFFERENT interaction cannot take the protected slot either: it
# coalesces onto the unknown wake (no second job, no second start)
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "accepted" and d2["receipt"] == d["receipt"], d2
assert job_files() == [], job_files()
print("ok")')"
assert_eq "$out" "ok" "missing job reconciles to unknown/outstanding and never republishes"

reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
# mismatched job under the assigned id: tamper with the immutable action
jobs.update_job(row["job_id"], action="graceful_stop")
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
r = store.reconcile(d["receipt"])
assert r["phase"] == "unknown" and r["outstanding"] == 1, r
# the observed worker job is preserved, never deleted or reset
got = jobs.read_job(row["job_id"])
assert got is not None and got["action"] == "graceful_stop", got
print("ok")')"
assert_eq "$out" "ok" "mismatched job reconciles to unknown and is never deleted"

# --- validated terminal result resolves; garbage never does -------------------
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
result = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result=result)
pub = store.public_receipt(d["receipt"])
assert pub == result, pub
r = intent(store, d["receipt"])
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
print("ok")')"
assert_eq "$out" "ok" "a validated terminal job result resolves the receipt"

reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result={"status": "ready", "smells": "fishy"})
pub = store.public_receipt(d["receipt"])
assert pub["status"] == "unknown", pub
assert "smells" not in json.dumps(pub), pub
# S2-01: the sanitized unknown is a RENDERING, not evidence: the receipt
# must NOT be persisted as resolved and the slot must stay held.
r = intent(store, d["receipt"])
assert r["phase"] != "resolved", r
assert r["outstanding"] == 1, r
assert r["result_json"] is None, r
# the protected slot still coalesces: a new player joins, no second job
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "accepted" and d2["receipt"] == d["receipt"], d2
assert job_files() == [row["job_id"] + ".json"], job_files()
print("ok")')"
assert_eq "$out" "ok" "an invalid wake_result never resolves; fixed unknown instead"

reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
try:
    store.resolve_result(d["receipt"], {"status": "ready"})
    print("ACCEPTED")
except ValueError:
    print("rejected-invalid")
try:
    store.resolve_result(d["receipt"], wake.build_result("processing", "receipt_processing"))
    print("ACCEPTED")
except ValueError:
    print("rejected-nonterminal")
r = intent(store, d["receipt"])
assert r["outstanding"] == 1
# S2-01: a valid terminal CLAIM over a still-queued job is not evidence.
try:
    store.resolve_result(d["receipt"], wake.build_result("failed", "failed_start"))
    print("ACCEPTED")
except ValueError:
    print("rejected-no-evidence")
assert intent(store, d["receipt"])["outstanding"] == 1
# evidence-backed resolution: the REAL matched terminal job carries the result
good = wake.build_result("failed", "failed_start")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result=good)
r = store.resolve_result(d["receipt"], good)
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
assert store.public_receipt(d["receipt"]) == good
print("ok")')"
assert_eq "$out" "rejected-invalid
rejected-nonterminal
rejected-no-evidence
ok" "resolve_result requires the actual validated terminal job evidence"

# --- S2-01 evidence guard: a caller result is a CLAIM, never evidence --------
# Reviewer probe reproduced: reserved intent + absent job must NOT resolve.
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
jobs.job_path(row["job_id"]).unlink()
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
try:
    store.resolve_result(d["receipt"], wake.build_result("ready", "start_ready"))
    print("FABRICATED-RESOLVED")
except ValueError:
    print("refused-no-evidence")
r = intent(store, d["receipt"])
assert r["phase"] == "reserved" and r["outstanding"] == 1, r
assert r["result_json"] is None, r
# the slot stays protected: the next player JOINS, no new publication
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "accepted" and d2["receipt"] == d["receipt"], d2
assert job_files() == [], job_files()
# quota history intact: original reservation + the join, nothing reset
c = store._conn()
q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
assert q == 2, q
print("ok")')"
assert_eq "$out" "refused-no-evidence
ok" "resolve_result refuses an absent job and keeps the protected slot"

# --- immutable identity must match: same id, wrong action or params ----------
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
good = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0, wake_result=good)
jobs.update_job(row["job_id"], action="graceful_stop")
try:
    store.resolve_result(d["receipt"], good)
    print("FABRICATED-RESOLVED")
except ValueError:
    print("refused-action")
r = intent(store, d["receipt"])
assert r["phase"] == "submitted" and r["outstanding"] == 1, r
jobs.update_job(row["job_id"], action="server_wake",
                params={"reason": "someone else"})
try:
    store.resolve_result(d["receipt"], good)
    print("FABRICATED-RESOLVED")
except ValueError:
    print("refused-params")
assert intent(store, d["receipt"])["outstanding"] == 1, "slot freed!"
print("ok")')"
assert_eq "$out" "refused-action
refused-params
ok" "resolve_result requires exact immutable action/params match"

# --- persisted-result mismatch: a different valid result never resolves ------
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
actual = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result=actual)
try:
    store.resolve_result(d["receipt"], wake.build_result("failed", "failed_start"))
    print("OVERWROTE")
except ValueError:
    print("refused-mismatch")
r = intent(store, d["receipt"])
assert r["phase"] == "submitted" and r["outstanding"] == 1, r
# the matching evidence still resolves
r = store.resolve_result(d["receipt"], actual)
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
assert store.public_receipt(d["receipt"]) == actual
# exact replay is stable; a different result never rewrites history
r2 = store.resolve_result(d["receipt"], actual)
assert r2["phase"] == "resolved" and r2["result"] == actual, r2
try:
    store.resolve_result(d["receipt"], wake.build_result("failed", "failed_start"))
    print("OVERWROTE-HISTORY")
except ValueError:
    print("history-protected")
assert store.public_receipt(d["receipt"]) == actual
print("ok")')"
assert_eq "$out" "refused-mismatch
history-protected
ok" "resolve_result requires equality with the persisted terminal result"

# --- terminal job WITHOUT validated wake_result: uncertain, never resolved ---
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result={"status": "ready", "smells": "fishy"})
# status path: sanitized unknown publicly, NO persisted resolution
pub = store.public_receipt(d["receipt"])
assert pub == {"version": 1, "status": "unknown",
               "code": "unknown_start_outcome"}, pub
r = intent(store, d["receipt"])
assert r["phase"] != "resolved" and r["outstanding"] == 1, r
assert r["result_json"] is None, r
# reconcile path: a matched terminal job with unvalidated evidence is
# UNCERTAIN (retire-eligible), not a resolved receipt
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
r = store.reconcile(d["receipt"])
assert r["phase"] == "unknown" and r["outstanding"] == 1, r
assert r["result"] is None, r
assert job_files() == [row["job_id"] + ".json"], job_files()
print("ok")')"
assert_eq "$out" "ok" "terminal job without validated wake_result stays unknown and protected"

reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
jobs.update_job(row["job_id"], state="failed", exit_code=1)  # no wake_result
r = store.reconcile(d["receipt"])
assert r["phase"] == "unknown" and r["outstanding"] == 1, r
pub = store.public_receipt(d["receipt"])
assert pub["status"] == "unknown", pub
assert intent(store, d["receipt"])["outstanding"] == 1
d2 = admit(store, 112, user="21")
assert d2["receipt"] == d["receipt"], d2
assert job_files() == [row["job_id"] + ".json"], job_files()
print("ok")')"
assert_eq "$out" "ok" "terminal job with missing wake_result never frees the slot"

# --- a VALIDATED terminal UNKNOWN is accepted evidence (vocabulary kept) ------
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
unk = wake.build_result("unknown", "unknown_start_outcome")
jobs.update_job(row["job_id"], state="failed", exit_code=1, wake_result=unk)
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
r = store.reconcile(d["receipt"])
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
assert r["result"] == unk, r
print("ok")')"
assert_eq "$out" "ok" "a validated terminal UNKNOWN result resolves like any terminal evidence"

# --- historical replay survives job pruning (no retroactive evidence demand) --
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
good = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0, wake_result=good)
r = store.resolve_result(d["receipt"], good)
assert r["phase"] == "resolved", r
jobs.job_path(row["job_id"]).unlink()  # job pruned AFTER resolution
assert store.public_receipt(d["receipt"]) == good
d2 = admit(store, 111)
assert d2["outcome"] == "replay" and d2["receipt"] == d["receipt"], d2
print("ok")')"
assert_eq "$out" "ok" "resolved receipts replay stably after the job is pruned"

# --- execution window elapsed: unknown, slot stays held -----------------------
reset
out="$(py '
store = mk()
d = admit(store, 111)
clock["boottime"] += 16 * 10**9
st = store.status_of(d["receipt"])
assert st["phase"] != "resolved" and st["window_elapsed"] is True, st
assert st["result"]["status"] == "unknown", st
assert st["result"]["code"] == "unknown_start_outcome", st
assert intent(store, d["receipt"])["outstanding"] == 1
pub = store.public_receipt(d["receipt"])
assert pub["status"] == "unknown" and pub["code"] == "unknown_start_outcome", pub
print("ok")')"
assert_eq "$out" "ok" "elapsed window yields unknown, never a freed slot"

# =========================================================================
# 6. Publication edge paths inside admission.
# =========================================================================
reset
out="$(py '
import palwarden_jobs as j
store = mk()
real = j.publish_new_job
def boom(job):
    raise OSError(28, "injected storage full")
j.publish_new_job = boom
d = admit(store, 111)
j.publish_new_job = real
assert d["outcome"] == "unavailable", d
assert d["code"] == "store_publish_uncertain", d
row = intent(store, d["receipt"])
assert row["phase"] == "reserved" and row["outstanding"] == 1, row
# the reservation is KEPT: same interaction replays to the same receipt,
# and a different interaction from the same player pays quota
d2 = admit(store, 111)
assert d2["outcome"] == "replay" and d2["receipt"] == d["receipt"], d2
d3 = admit(store, 112, user="20")
assert d3["code"] == "quota_player", d3
print("ok")')"
assert_eq "$out" "ok" "publication failure keeps intent and quota; no free retry storm"

reset
out="$(py '
import palwarden_jobs as j
FENCE = wake.mint_fence(GEN, boot_id=BOOT, boottime_ns=clock["boottime"],
                        epoch_seconds=clock["epoch"])
params = {"reason": "player wake"}
params.update(FENCE)
fixed_id = "ab" * 16
pre = {"id": fixed_id, "action": "server_wake", "params": params,
       "state": "queued", "created_at": clock["epoch"],
       "seq": 1, "started_at": None, "finished_at": None,
       "exit_code": None, "output": ""}
assert j.publish_new_job(pre) == "published"
claimed = j.claim_next()  # a worker already owns it
store = mk(job_id_fn=lambda: fixed_id)
d = admit(store, 111)
assert d["outcome"] == "accepted", d
after = j.read_job(fixed_id)
assert after["state"] == "running", after  # never reset to queued
assert intent(store, d["receipt"])["phase"] == "submitted"
print("ok")')"
assert_eq "$out" "ok" "an existing matching job is linked, never reset"

reset
out="$(py '
import palwarden_jobs as j
fixed_id = "cd" * 16
# plant a DIFFERENT intent at the assigned id
plant = {"id": fixed_id, "action": "backup", "params": {},
         "state": "queued", "created_at": clock["epoch"], "seq": 1,
         "started_at": None, "finished_at": None, "exit_code": None,
         "output": ""}
assert j.publish_new_job(plant) == "published"
store = mk(job_id_fn=lambda: fixed_id)
d = admit(store, 111)
assert d["outcome"] == "unavailable", d
assert d["code"] == "store_publish_uncertain", d
row = intent(store, d["receipt"])
assert row["phase"] == "unknown" and row["outstanding"] == 1, row
assert j.read_job(fixed_id)["action"] == "backup"  # untouched
print("ok")')"
assert_eq "$out" "ok" "a mismatched existing job fails closed to unknown"

# --- public receipt leaks nothing private --------------------------------------
reset
out="$(py '
store = mk()
d = admit(store, 111, user="123456789012345678", guild="987654321")
row = intent(store, d["receipt"])
blob = json.dumps(store.public_receipt(d["receipt"]))
leaks = []
for secret in (row["job_id"], BOOT, "123456789012345678", "987654321",
               WORK, row["fence_json"], "bot1", str(clock["boottime"])):
    if str(secret) in blob:
        leaks.append(str(secret)[:12])
assert not leaks, leaks
assert store.public_receipt("f" * 32) is None
print("ok")')"
assert_eq "$out" "ok" "public receipt exposes only the allowlisted result shape"

# =========================================================================
# 7. Locking: threads AND processes; paused publisher stays protected.
# =========================================================================
# --- separate process holds the flock -> admission times out, bounded --------
reset
py 'admit(mk(), 1)' >/dev/null
cat > "$WORK/lock_holder.py" <<'EOF'
import os, sys, time
import palwarden_wake_store as ws
s = ws.WakeStore(os.path.join(os.environ["WORK"], "state"),
                 epoch_fn=lambda: 1, boottime_fn=lambda: 1,
                 boot_id_fn=lambda: "11111111-2222-3333-4444-555555555555")
with s.lock._acquire():
    print("HELD", flush=True)
    time.sleep(30)
EOF
env WORK="$WORK" PALWARDEN_JOBS_DIR="$WORK/jobs" PYTHONPATH="$LIB" \
  python3 "$WORK/lock_holder.py" > "$WORK/holder.out" &
HOLDER_PID=$!
for _ in $(seq 1 50); do
  grep -q HELD "$WORK/holder.out" 2>/dev/null && break
  sleep 0.1
done
out="$(py '
import time
t0 = time.monotonic()
try:
    admit(mk(), 999)
    print("ACQUIRED-WHILE-HELD")
except ws.WakeStoreError as exc:
    dt = time.monotonic() - t0
    print(exc.code if exc.code == "store_lock_timeout" else "WRONG " + exc.code)
    print("bounded" if dt < 2.5 else "UNBOUNDED %.2f" % dt)
    # reconcile and prune must refuse too — never declare the holder dead
    store = mk()
    try:
        store.reconcile("0" * 32)
        print("RECONCILED")
    except ws.WakeStoreError as exc2:
        print("reconcile-" + exc2.code)
    try:
        store.prune()
        print("PRUNED")
    except ws.WakeStoreError as exc2:
        print("prune-" + exc2.code)')"
kill "$HOLDER_PID" 2>/dev/null
wait "$HOLDER_PID" 2>/dev/null
out2="$(py '
d = admit(mk(), 998, user="42")
print("released" if d["outcome"] == "accepted" else "STILL-BLOCKED")')"
assert_eq "$out" "store_lock_timeout
bounded
reconcile-store_lock_timeout
prune-store_lock_timeout" "a live lock holder makes admission/reconcile/prune time out safely"
assert_eq "$out2" "released" "kernel lock release on process death unblocks admission"

# --- threads: paused publisher keeps its intent protected ---------------------
reset
out="$(py '
import threading
store = mk(receipt_id_fn=lambda: "re" * 16)
import palwarden_jobs as j
in_publish = threading.Event()
resume = threading.Event()
real = j.publish_new_job
def slow_publish(job):
    in_publish.set()
    assert resume.wait(10), "publisher never resumed"
    return real(job)
j.publish_new_job = slow_publish
result = {}
def publisher():
    try:
        result["d"] = admit(store, 111)
    except BaseException as exc:
        result["exc"] = exc
t = threading.Thread(target=publisher)
t.start()
assert in_publish.wait(5), "publisher never reached publication"
# while the publisher is paused mid-publication, a duplicate, a
# reconciler and a pruner must all time out — never mark it dead
try:
    admit(store, 111)
    print("DUPLICATE-ADMITTED")
except ws.WakeStoreError as exc:
    print("dup-" + exc.code)
try:
    store.reconcile("re" * 16)
    print("RECONCILED")
except ws.WakeStoreError as exc:
    print("recon-" + exc.code)
try:
    store.prune()
    print("PRUNED")
except ws.WakeStoreError as exc:
    print("prune-" + exc.code)
resume.set()
t.join(10)
j.publish_new_job = real
d = result.get("d")
assert d and d["outcome"] == "accepted", result
assert intent(store, d["receipt"])["phase"] == "submitted"
assert store.public_receipt(d["receipt"])["status"] == "processing"
assert len(job_files()) == 1
print("resumed-consistent")')"
assert_eq "$out" "dup-store_lock_timeout
recon-store_lock_timeout
prune-store_lock_timeout
resumed-consistent" "a paused publisher holds the mutex; resume yields one consistent receipt"

# =========================================================================
# 8. Crash boundaries: kill the OWNED publisher process at each durable
#    point, inspect the REAL queue files and DB, then reconcile.
# =========================================================================
cat > "$WORK/publisher_child.py" <<'EOF'
import os, sys
import palwarden_wake_store as ws
stop_at = os.environ["STOP_AT"]
def trace(name):
    if name == stop_at:
        os._exit(9)
s = ws.WakeStore(os.path.join(os.environ["WORK"], "state"),
                 epoch_fn=lambda: 1_800_000_000,
                 boottime_fn=lambda: 10**12,
                 boot_id_fn=lambda: "11111111-2222-3333-4444-555555555555",
                 trace_fn=trace)
d = s.admit(bot_label="bot1", interaction_id="777", guild_id="10",
            user_id="20", interaction_epoch=1_800_000_000,
            generation="a" * 32, lifecycle_status="idle")
print(d["outcome"], d["receipt"], flush=True)
EOF

for boundary in reserved_committed published submitted_committed; do
  reset
  export STOP_AT="$boundary"
  env WORK="$WORK" PALWARDEN_JOBS_DIR="$WORK/jobs" \
    PYTHONPATH="$LIB" python3 "$WORK/publisher_child.py" \
    > "$WORK/child.out" 2>&1
  rc=$?
  out="$(py '
boundary = os.environ["STOP_AT"]
store = mk()
c = store._conn()
rows = c.execute("SELECT receipt, phase, job_id, fence_json FROM wake_intents").fetchall()
n_int = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
n_q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
files = job_files()
if boundary == "reserved_committed":
    # committed intent, nothing published yet
    assert len(rows) == 1 and rows[0][1] == "reserved", rows
    assert files == [], files
    assert (n_int, n_q) == (1, 1), (n_int, n_q)
    fence = rows[0][3]
    r = store.reconcile(rows[0][0])
    # conservative: unknown, slot held, NO job created, fence unchanged
    assert r["phase"] == "unknown" and r["outstanding"] == 1, r
    assert job_files() == [], "recovery published a job!"
    c = store._conn()
    assert c.execute("SELECT fence_json FROM wake_intents").fetchone()[0] == fence
    c.close()
elif boundary == "published":
    # job durably on disk, intent still reserved
    assert len(rows) == 1 and rows[0][1] == "reserved", rows
    assert files == [rows[0][2] + ".json"], files
    r = store.reconcile(rows[0][0])
    assert r["phase"] == "submitted", r
    assert job_files() == files, "reconcile changed the queue"
else:
    assert len(rows) == 1 and rows[0][1] == "submitted", rows
    assert files == [rows[0][2] + ".json"], files
# never a second job, never a start, quota intact
assert len(job_files()) <= 1, job_files()
print("ok-" + boundary)')" || out="ASSERT-FAILED"
  assert_eq "$out" "ok-$boundary" "crash at $boundary leaves a conservatively recoverable state (child rc=$rc)"
done

# after a reserved_committed kill, the SAME interaction replays to the same
# receipt and a different interaction cannot double-start
reset
export STOP_AT=reserved_committed
env WORK="$WORK" PALWARDEN_JOBS_DIR="$WORK/jobs" \
  PYTHONPATH="$LIB" python3 "$WORK/publisher_child.py" >/dev/null 2>&1
out="$(py '
store = mk()
c = store._conn()
receipt = c.execute("SELECT receipt FROM wake_intents").fetchone()[0]
c.close()
store.reconcile(receipt)
d = admit(store, 777)
assert d["outcome"] == "replay" and d["receipt"] == receipt, d
d2 = admit(store, 778, user="21")
# the unknown wake still HOLDS the singleton slot: the new player joins it
# rather than triggering a second start, and no job is ever published
assert d2["outcome"] == "accepted" and d2["receipt"] == receipt, d2
assert intent(store, receipt)["outstanding"] == 1
assert job_files() == [], job_files()
assert store.public_receipt(receipt)["status"] == "unknown"
print("ok")')"
assert_eq "$out" "ok" "post-crash replay resolves to the protected receipt; no double start"

# =========================================================================
# 9. Retention and capacity: prune terminal-only; cap refuses, never evicts.
# =========================================================================
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
good = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result=good)
store.resolve_result(d["receipt"], good)
# backdate beyond retention
c = store._conn()
c.execute("UPDATE wake_intents SET updated_epoch = updated_epoch - 90000")
c.commit(); c.close()
# an unknown intent backdated just as far must SURVIVE pruning
d2 = admit(store, 112, user="21")
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27unknown\x27, updated_epoch = "
          "updated_epoch - 90000 WHERE receipt=?", (d2["receipt"],))
c.commit(); c.close()
removed = store.prune()
assert removed == 1, removed
assert intent(store, d["receipt"]) is None
assert intent(store, d2["receipt"]) is not None, "pruned an uncertain protection"
c = store._conn()
q = c.execute("SELECT COUNT(*) FROM quota_events WHERE receipt=?",
              (d["receipt"],)).fetchone()[0]
i = c.execute("SELECT COUNT(*) FROM interactions WHERE intent_receipt=?",
              (d["receipt"],)).fetchone()[0]
c.close()
assert (q, i) == (0, 0), (q, i)
print("ok")')"
assert_eq "$out" "ok" "prune removes expired terminal history only, never uncertain intents"

reset
out="$(py '
store = mk()
# fill to the cap with terminal history directly (same shape admit writes)
c = store._conn()
c.execute("BEGIN IMMEDIATE")
for n in range(ws.MAX_RETAINED):
    rec = "%040x" % n
    c.execute("INSERT INTO wake_intents (receipt, bot_label, job_id, action,"
              " params_json, fence_json, phase, created_epoch, "
              "created_boot_id, created_boottime_ns, updated_epoch, "
              "outstanding) VALUES (?, ?, ?, \x27server_wake\x27, \x27{}\x27,"
              " \x27{}\x27, \x27resolved\x27, ?, ?, ?, ?, 0)",
              (rec, "bot1", "%032x" % (n + 10**6), clock["epoch"], BOOT,
               clock["boottime"], clock["epoch"]))
    c.execute("INSERT INTO interactions (bot_label, interaction_id, "
              "guild_id, user_id, identity_digest, intent_receipt, "
              "created_epoch) VALUES (\x27bot1\x27, ?, \x2710\x27, \x279\x27,"
              " ?, ?, ?)", (str(2000000 + n),
              ws.WakeStore._identity_digest("bot1", str(2000000 + n),
                                            "10", "9", "server_wake"),
              rec, clock["epoch"]))
c.commit(); c.close()
d = admit(store, 99999, user="77")
assert d["outcome"] == "unavailable" and d["code"] == "store_capacity", d
# nothing was evicted to make room
c = store._conn()
n = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
c.close()
assert n == ws.MAX_RETAINED, n
# an EXACT replay of retained history still resolves under pressure
d2 = admit(store, 2000005, user="9")
assert d2["outcome"] == "replay", d2
print("ok")')"
assert_eq "$out" "ok" "capacity cap refuses new admissions and never evicts protections"

# =========================================================================
# 10. Fresh-descriptor locking: two threads in ONE process exclude each
#     other (a shared OFD would not).
# =========================================================================
reset
py 'admit(mk(), 1)' >/dev/null
out="$(py '
import threading, time
store = mk()
inside = threading.Event()
release = threading.Event()
errors = []
def holder():
    with store.lock._acquire():
        inside.set()
        release.wait(10)
t = threading.Thread(target=holder)
t.start()
assert inside.wait(5)
try:
    with store.lock._acquire():
        errors.append("ACQUIRED")
except ws.WakeStoreError as exc:
    if exc.code != "store_lock_timeout":
        errors.append(exc.code)
release.set(); t.join(10)
# and after release the same store acquires again cleanly
with store.lock._acquire():
    pass
print("thread-excluded" if not errors else "WRONG %r" % errors)')"
assert_eq "$out" "thread-excluded" "fresh-descriptor flock excludes threads in one process"

# --- S2-02: no advertised context composition; methods own their locking ----
reset
out="$(py '
store = mk()
d = admit(store, 111)  # state dir exists; the trap is now observable
# A public "with store.lock:" was a guaranteed self-timeout (every store
# method opens a FRESH OFD and contends with the outer holder) and shared
# one _ctx between concurrent context users. The honest contract: store
# methods own their bounded critical sections; callers never wrap them.
try:
    with store.lock:
        store.status_of(d["receipt"])
    print("COMPOSED-WITHOUT-EXCLUSION")
except TypeError:
    print("context-removed")
except ws.WakeStoreError as exc:
    print("self-contending-" + exc.code)
# sequential store operations outside any context work cleanly
d = admit(store, 111)
assert store.status_of(d["receipt"])["phase"] == "submitted", d
assert store.prune() == 0
# the internal fresh-descriptor acquisition remains the single contract
with store.lock._acquire():
    pass
print("ok")')"
assert_eq "$out" "context-removed
ok" "AdmissionLock exposes no self-contending public context manager"

# --- offline operator retirement: unknown only, frees the slot --------------
reset
out="$(py '
store = mk()
d = admit(store, 111)
row = intent(store, d["receipt"])
jobs.job_path(row["job_id"]).unlink()
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?",
          (d["receipt"],))
c.commit(); c.close()
store.reconcile(d["receipt"])
# the unknown wake holds the slot; a new player coalesces onto it
d2 = admit(store, 112, user="21")
exp_job = row["job_id"]
exp_fence = json.loads(row["fence_json"])
clock["boottime"] += 60 * 10**9   # the ORIGINAL window has genuinely elapsed
try:
    r = store.retire_unknown(d["receipt"], expected_job_id=exp_job,
                             expected_fence=exp_fence)
except ValueError as exc:
    print("unexpected", exc)
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
assert store.public_receipt(d["receipt"]) == {
    "version": 1, "status": "unknown", "code": "operator_reconciled"}
# slot freed: a fresh interaction now reserves a NEW intent and publishes
d3 = admit(store, 113, user="22")
assert d3["outcome"] == "accepted" and d3["receipt"] != d["receipt"], d3
assert len(job_files()) == 1, job_files()
# a submitted (live) intent refuses retirement
row3 = intent(store, d3["receipt"])
try:
    store.retire_unknown(d3["receipt"], expected_job_id=row3["job_id"],
                         expected_fence=json.loads(row3["fence_json"]))
    print("RETIRED-LIVE")
except ValueError:
    print("live-protected")
# retiring again is a no-op resolve refusal (already resolved)
try:
    store.retire_unknown(d["receipt"], expected_job_id=exp_job,
                         expected_fence=exp_fence)
    print("RETIRED-AGAIN")
except ValueError:
    print("already-resolved-protected")
print("ok")')"
assert_eq "$out" "live-protected
already-resolved-protected
ok" "retire_unknown frees only unknown intents and never live ones"

# =========================================================================
# 11. SOL-FINAL-01 new_admission_gate interface invariants: the gate runs
#     under the receipt mutex AFTER locked exact replay/conflict and BEFORE
#     freshness/clock guards/quotas/coalesce/reserve/publication. Direct
#     admission without a gate is unchanged; None placeholders require a
#     gate; a non-callable gate is a programming error; non-conforming gate
#     results fail closed with EXISTING codes (state_unavailable) and write
#     nothing; gate raises propagate unchanged (no laundering, no writes).
# =========================================================================
reset
out="$(py '
store = mk()
calls = []
def gate():
    calls.append(1)
    return {"generation": GEN, "lifecycle_status": "idle"}
base = dict(bot_label="bot1", interaction_id="111", guild_id="10",
            user_id="20", interaction_epoch=clock["epoch"])
# None placeholders WITHOUT a gate are a programming error
for kw in ({"generation": None, "lifecycle_status": None},
           {"generation": None, "lifecycle_status": "idle"},
           {"generation": GEN, "lifecycle_status": None}):
    try:
        store.admit(**base, **kw)
        print("PLACEHOLDER-ACCEPTED %r" % sorted(kw))
    except ValueError:
        pass
# a non-callable gate is a programming error
try:
    store.admit(**base, generation=None, lifecycle_status=None,
                new_admission_gate="not-callable")
    print("GATE-TYPE-ACCEPTED")
except ValueError:
    pass
assert job_files() == [], job_files()
# gate context drives the reserve path: fence carries the CONTEXT generation
d = store.admit(**base, generation=None, lifecycle_status=None,
                new_admission_gate=gate)
assert d["outcome"] == "accepted" and d["code"] == "receipt_accepted", d
assert len(calls) == 1, calls
row = intent(store, d["receipt"])
assert json.loads(row["fence_json"])["wake_generation"] == GEN, row
# exact replay never evaluates the gate
calls.clear()
d2 = store.admit(**base, generation=None, lifecycle_status=None,
                 new_admission_gate=gate)
assert d2["outcome"] == "replay" and d2["receipt"] == d["receipt"], d2
assert calls == [], calls
# changed identity conflicts before the gate
d3 = store.admit(**{**base, "user_id": "99"}, generation=None,
                 lifecycle_status=None, new_admission_gate=gate)
assert d3["outcome"] == "refused" and d3["code"] == "conflict_identity", d3
assert calls == [], calls
# gate refusal passes through verbatim; nothing is written
def busy():
    return {"outcome": "refused", "code": "refused_busy", "receipt": None,
            "retry_after_seconds": None}
d4 = store.admit(**{**base, "interaction_id": "222"}, generation=None,
                 lifecycle_status=None, new_admission_gate=busy)
assert d4 == {"outcome": "refused", "code": "refused_busy",
              "receipt": None, "retry_after_seconds": None}, d4
# unavailable with retry-after is preserved
def down():
    return {"outcome": "unavailable", "code": "state_unavailable",
            "receipt": None, "retry_after_seconds": 7}
d5 = store.admit(**{**base, "interaction_id": "223"}, generation=None,
                 lifecycle_status=None, new_admission_gate=down)
assert d5["outcome"] == "unavailable" and d5["code"] == "state_unavailable", d5
assert d5["retry_after_seconds"] == 7, d5
# gate-slot precedence: gate refusal wins over stale AND over quarantine
d6 = store.admit(**{**base, "interaction_id": "224",
                    "interaction_epoch": clock["epoch"] - 400},
                 generation=None, lifecycle_status=None, new_admission_gate=busy)
assert d6["code"] == "refused_busy", d6
clock["boot"] = BOOT2
d6b = store.admit(**{**base, "interaction_id": "225"}, generation=None,
                  lifecycle_status=None, new_admission_gate=busy)
assert d6b["code"] == "refused_busy", d6b
clock["boot"] = BOOT
# a gate that PASSES still faces freshness afterwards
d6c = store.admit(**{**base, "interaction_id": "226",
                     "interaction_epoch": clock["epoch"] - 400},
                  generation=None, lifecycle_status=None, new_admission_gate=gate)
assert d6c["code"] == "stale_interaction", d6c
# non-conforming gate results fail closed with the existing sanitized code
bad_results = [
    None, "x", 42, [], {},
    {"outcome": "accepted", "code": "receipt_accepted", "receipt": "ab" * 16,
     "retry_after_seconds": None},
    {"outcome": "replay", "code": "receipt_replayed", "receipt": None,
     "retry_after_seconds": None},
    {"outcome": "refused", "code": "made_up_code", "receipt": None,
     "retry_after_seconds": None},
    {"outcome": "refused", "code": "refused_busy", "receipt": "ff" * 16,
     "retry_after_seconds": None},
    {"outcome": "refused", "code": "refused_busy", "receipt": None,
     "retry_after_seconds": "soon"},
    {"outcome": "refused", "code": "refused_busy", "receipt": None,
     "retry_after_seconds": None, "extra": 1},
    {"outcome": "refused", "code": "refused_busy"},
    {"generation": GEN, "lifecycle_status": "active"},
    {"generation": "", "lifecycle_status": "idle"},
    {"generation": None, "lifecycle_status": "idle"},
    {"generation": GEN},
    {"generation": GEN, "lifecycle_status": "idle", "extra": 1},
]
for n, br in enumerate(bad_results):
    g = (lambda v: (lambda: v))(br)
    d = store.admit(**{**base, "interaction_id": str(300 + n)},
                    generation=None, lifecycle_status=None,
                    new_admission_gate=g)
    assert d == {"outcome": "refused", "code": "state_unavailable",
                 "receipt": None, "retry_after_seconds": None}, (n, d)
# nothing above wrote a job, intent, interaction or quota event
assert len(job_files()) == 1, job_files()
c = store._conn()
n_int = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
n_q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
n_w = c.execute("SELECT COUNT(*) FROM wake_intents").fetchone()[0]
c.close()
assert (n_int, n_q, n_w) == (1, 1, 1), (n_int, n_q, n_w)
# gate raises: propagated unchanged (no laundering), transaction rolled back
def boom():
    raise RuntimeError("injected gate fault")
try:
    store.admit(**{**base, "interaction_id": "400"}, generation=None,
                lifecycle_status=None, new_admission_gate=boom)
    print("RAISE-LAUNDERED")
except RuntimeError:
    pass
def ctrl():
    raise KeyboardInterrupt
try:
    store.admit(**{**base, "interaction_id": "401"}, generation=None,
                lifecycle_status=None, new_admission_gate=ctrl)
    print("CTRL-SWALLOWED")
except KeyboardInterrupt:
    pass
c = store._conn()
n_int = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
n_q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
assert (n_int, n_q) == (1, 1), (n_int, n_q)
assert len(job_files()) == 1, job_files()
# gate absent: direct admission with real args is unchanged (control)
d7 = store.admit(**{**base, "interaction_id": "500", "user_id": "31"},
                 generation=GEN, lifecycle_status="idle")
assert d7["outcome"] == "accepted", d7
print("ok")')"
assert_eq "$out" "ok" "new_admission_gate contract: slot, fail-closed, placeholders, raises"

# =========================================================================
# 12. SOL-FINAL02: validated terminal evidence is OBSERVED under the
#     admission mutex BEFORE stale-slot coalescing/capacity/pruning. A
#     matched validated terminal job releases the old outstanding slot
#     durably — independently of whether the NEW request is later refused —
#     and a genuinely new interaction gets a fresh receipt with its own
#     newly assigned job. Missing/pruned/mismatched/unvalidated/queued/
#     running/window-elapsed/unknown jobs keep the original protection
#     (coalesce, one quota charge, zero new job files). No GET, replay,
#     reconcile or status call happens between the admission and the
#     terminal write in any positive case.
# =========================================================================
reset
out="$(py '
store = mk()
d1 = admit(store, 111, user="20")
assert d1["outcome"] == "accepted", d1
row = intent(store, d1["receipt"])
jid = row["job_id"]
good = wake.build_result("ready", "start_ready")
# The worker ACTUALLY persisted a validated terminal result on the matched
# job. No GET, no replay, no reconcile, no status_of in between.
jobs.update_job(jid, state="succeeded", exit_code=0, wake_result=good)
# The service is safely stopped/idle again and both quota windows elapsed.
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
d2 = admit(store, 112, user="21")
if d2["outcome"] == "accepted" and d2["receipt"] == d1["receipt"]:
    print("COALESCED-STALE-RECEIPT")
assert d2["outcome"] == "accepted" and d2["code"] == "receipt_accepted", d2
assert d2["receipt"] != d1["receipt"], ("stale coalesce", d2)
r1 = intent(store, d1["receipt"])
assert r1["phase"] == "resolved" and r1["outstanding"] == 0, r1
assert json.loads(r1["result_json"]) == good, r1
r2 = intent(store, d2["receipt"])
assert r2["outstanding"] == 1 and r2["phase"] == "submitted", r2
assert r2["job_id"] != jid
assert sorted(job_files()) == sorted([jid + ".json", r2["job_id"] + ".json"]), job_files()
c = store._conn()
q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
i = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
old = c.execute("SELECT COUNT(*) FROM quota_events WHERE receipt=?",
                (d1["receipt"],)).fetchone()[0]
qe = c.execute("SELECT epoch FROM quota_events WHERE receipt=?",
               (d1["receipt"],)).fetchone()[0]
c.close()
assert (q, i) == (2, 2), (q, i)
assert old == 1 and qe == 1800000000, (old, qe)
assert store.public_receipt(d2["receipt"])["status"] == "processing"
print("ok")')"
assert_eq "$out" "ok" "validated terminal evidence releases the stale slot; new identity gets a new receipt+job"

# --- fresh store object (daemon reconstruction); failed + cooldown results --
reset
out="$(py '
store = mk()
d1 = admit(store, 111, user="20")
row = intent(store, d1["receipt"])
bad = wake.build_result("failed", "failed_start")
jobs.update_job(row["job_id"], state="failed", exit_code=1, wake_result=bad)
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
# A completely fresh store object over the same files (daemon
# reconstruction): the observation must come from durable state.
store2 = mk()
d2 = admit(store2, 112, user="21")
assert d2["outcome"] == "accepted" and d2["receipt"] != d1["receipt"], d2
r1 = intent(store2, d1["receipt"])
assert r1["phase"] == "resolved" and r1["outstanding"] == 0, r1
assert json.loads(r1["result_json"]) == bad, r1
# A validated cooldown terminal result also releases (evidence is
# evidence): the SECOND live wake resolves the same way.
cd = wake.build_result("cooldown", "cooldown", retry_after_seconds=60)
jobs.update_job(intent(store2, d2["receipt"])["job_id"], state="succeeded",
                exit_code=0, wake_result=cd)
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
d3 = admit(store2, 113, user="22")
assert d3["outcome"] == "accepted" and d3["receipt"] != d2["receipt"], d3
r2 = intent(store2, d2["receipt"])
assert r2["phase"] == "resolved" and r2["outstanding"] == 0, r2
assert json.loads(r2["result_json"]) == cd, r2
assert len(job_files()) == 3, job_files()
print("ok")')"
assert_eq "$out" "ok" "reconstruction + failed/cooldown validated results release the slot"

# --- resolution survives quota / stale / quarantine / capacity refusals -----
reset
out="$(py '
good = wake.build_result("ready", "start_ready")
def stale_setup(state):
    store = mk(state=state)
    d1 = admit(store, 111, user="20")
    row = intent(store, d1["receipt"])
    jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                    wake_result=good)
    return store, d1["receipt"], row["job_id"]
def assert_resolved(store, receipt, label):
    r = intent(store, receipt)
    if r["outstanding"] != 0 or r["phase"] != "resolved":
        print("RESOLUTION-LOST-ON-REFUSAL " + label)
    assert r["phase"] == "resolved" and r["outstanding"] == 0, (label, r)
    assert json.loads(r["result_json"]) == good, (label, r)
# (a) quota_player refusal AFTER the observation: nothing published, no
#     extra quota event, the observation is still durable.
store, rec, jid = stale_setup("refq")
before_jobs = len(job_files())
c = store._conn()
q0 = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
d2 = admit(store, 112, user="20")
assert d2["outcome"] == "refused" and d2["code"] == "quota_player", d2
assert_resolved(store, rec, "quota")
c = store._conn()
q1 = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
c.close()
assert (q0, q1) == (1, 1), (q0, q1)
assert len(job_files()) == before_jobs, job_files()
# (b) stale_interaction refusal after the windows elapsed.
store, rec, jid = stale_setup("refstale")
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
d3 = admit(store, 113, user="21", epoch=clock["epoch"] - 400)
assert d3["outcome"] == "refused" and d3["code"] == "stale_interaction", d3
assert_resolved(store, rec, "stale")
assert len(job_files()) == 2, job_files()
# (c) boot quarantine refusal: validated evidence is boot-independent.
store, rec, jid = stale_setup("refboot")
clock["boot"] = BOOT2
d4 = admit(store, 114, user="22")
assert d4["outcome"] == "unavailable" and d4["code"] == "boot_quarantine", d4
assert_resolved(store, rec, "boot")
assert len(job_files()) == 3, job_files()
clock["boot"] = BOOT
# (d) capacity refusal: the resolution survives rollback -> prune ->
#     reopen, and nothing is evicted to make room.
store, rec, jid = stale_setup("refcap")
c = store._conn()
c.execute("BEGIN IMMEDIATE")
for n in range(ws.MAX_RETAINED - 1):
    rec2 = "%040x" % (n + 100000)
    c.execute("INSERT INTO wake_intents (receipt, bot_label, job_id, action,"
              " params_json, fence_json, phase, created_epoch, "
              "created_boot_id, created_boottime_ns, updated_epoch, "
              "outstanding) VALUES (?, ?, ?, \x27server_wake\x27, \x27{}\x27,"
              " \x27{}\x27, \x27resolved\x27, ?, ?, ?, ?, 0)",
              (rec2, "capbot", "%032x" % (n + 10**6), clock["epoch"], BOOT,
               clock["boottime"], clock["epoch"]))
    c.execute("INSERT INTO interactions (bot_label, interaction_id, "
              "guild_id, user_id, identity_digest, intent_receipt, "
              "created_epoch) VALUES (\x27capbot\x27, ?, \x2710\x27, \x279\x27,"
              " ?, ?, ?)", (str(3000000 + n),
              ws.WakeStore._identity_digest("capbot", str(3000000 + n),
                                            "10", "9", "server_wake"),
              rec2, clock["epoch"]))
c.commit(); c.close()
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
d5 = admit(store, 115, user="23")
assert d5["outcome"] == "unavailable" and d5["code"] == "store_capacity", d5
assert_resolved(store, rec, "capacity")
assert len(job_files()) == 4, job_files()
c = store._conn()
n = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
c.close()
assert n == ws.MAX_RETAINED, n
print("ok")')"
assert_eq "$out" "ok" "the committed observation survives quota/stale/quarantine/capacity refusals"

# --- capacity pressure that a prune RELIEVES: new receipt, resolution kept --
reset
out="$(py '
store = mk(state="capok")
d1 = admit(store, 111, user="20")
row = intent(store, d1["receipt"])
good = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result=good)
c = store._conn()
c.execute("BEGIN IMMEDIATE")
for n in range(ws.MAX_RETAINED - 1):
    rec2 = "%040x" % (n + 200000)
    c.execute("INSERT INTO wake_intents (receipt, bot_label, job_id, action,"
              " params_json, fence_json, phase, created_epoch, "
              "created_boot_id, created_boottime_ns, updated_epoch, "
              "outstanding) VALUES (?, ?, ?, \x27server_wake\x27, \x27{}\x27,"
              " \x27{}\x27, \x27resolved\x27, ?, ?, ?, ?, 0)",
              (rec2, "capbot", "%032x" % (n + 2 * 10**6), clock["epoch"],
               BOOT, clock["boottime"], clock["epoch"] - 90000))
    c.execute("INSERT INTO interactions (bot_label, interaction_id, "
              "guild_id, user_id, identity_digest, intent_receipt, "
              "created_epoch) VALUES (\x27capbot\x27, ?, \x2710\x27, \x279\x27,"
              " ?, ?, ?)", (str(4000000 + n),
              ws.WakeStore._identity_digest("capbot", str(4000000 + n),
                                            "10", "9", "server_wake"),
              rec2, clock["epoch"]))
c.commit(); c.close()
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
d2 = admit(store, 112, user="21")
assert d2["outcome"] == "accepted" and d2["receipt"] != d1["receipt"], d2
r1 = intent(store, d1["receipt"])
assert r1["phase"] == "resolved" and r1["outstanding"] == 0, r1
assert len(job_files()) == 2, job_files()
print("ok")')"
assert_eq "$out" "ok" "prune-relievable capacity: observation kept, prune runs, new receipt admitted"

# --- terminal-write/admission race through the REAL flock mutex -------------
reset
out="$(py '
import threading, time as _time
store = mk(state="race", lock_timeout=10)
d1 = admit(store, 111, user="20")
row = intent(store, d1["receipt"])
res = {}
def racer():
    res["d"] = admit(store, 112, user="21")
good = wake.build_result("ready", "start_ready")
t = threading.Thread(target=racer)
with store.lock._acquire():
    t.start()
    _time.sleep(0.4)  # the racer is blocked on the real flock here
    # The matched terminal evidence lands durably WHILE admission waits.
    jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                    wake_result=good)
t.join(30)
d2 = res.get("d")
if d2 is not None and d2["outcome"] == "accepted" and d2["receipt"] == d1["receipt"]:
    print("RACE-COALESCED-STALE")
assert d2 is not None and d2["outcome"] == "accepted", d2
assert d2["receipt"] != d1["receipt"], d2
assert len(job_files()) == 2, job_files()
r1 = intent(store, d1["receipt"])
assert r1["phase"] == "resolved" and r1["outstanding"] == 0, r1
print("ok")')"
assert_eq "$out" "ok" "evidence committed while admission waits on the mutex is observed on entry"

# --- gate interaction: refusal precedes observation; replay never observes --
reset
out="$(py '
store = mk(state="gate2")
d1 = admit(store, 111, user="20")
row = intent(store, d1["receipt"])
good = wake.build_result("ready", "start_ready")
jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                wake_result=good)
clock["epoch"] += 1000
clock["boottime"] += 1_000_000_000_000
calls = []
def idle_gate():
    calls.append(1)
    return {"generation": GEN, "lifecycle_status": "idle"}
def busy():
    return {"outcome": "refused", "code": "refused_busy", "receipt": None,
            "retry_after_seconds": None}
base = dict(bot_label="bot1", guild_id="10", interaction_epoch=clock["epoch"])
# Gate refusal returns BEFORE the observation: slot untouched, nothing
# written, no job published.
d2 = store.admit(**base, interaction_id="112", user_id="21",
                 generation=None, lifecycle_status=None,
                 new_admission_gate=busy)
assert d2["code"] == "refused_busy", d2
r = intent(store, d1["receipt"])
assert r["outstanding"] == 1 and r["phase"] != "resolved", r
assert calls == [], calls
assert len(job_files()) == 1, job_files()
# Exact replay of the old interaction after the evidence write: ORIGINAL
# receipt, durably resolved status, gate never evaluated (FINAL01 replay
# through the gate transition is unchanged).
d3 = store.admit(**base, interaction_id="111", user_id="20",
                 generation=None, lifecycle_status=None,
                 new_admission_gate=idle_gate)
assert d3["outcome"] == "replay" and d3["receipt"] == d1["receipt"], d3
assert d3["status"]["phase"] == "resolved", d3
assert d3["status"]["result"] == good, d3
assert calls == [], calls
# Gate PASS then observes and releases: new receipt, one new job.
d4 = store.admit(**base, interaction_id="113", user_id="22",
                 generation=None, lifecycle_status=None,
                 new_admission_gate=idle_gate)
assert d4["outcome"] == "accepted" and d4["receipt"] != d1["receipt"], d4
assert len(calls) == 1, calls
r1 = intent(store, d1["receipt"])
assert r1["phase"] == "resolved" and r1["outstanding"] == 0, r1
assert len(job_files()) == 2, job_files()
print("ok")')"
assert_eq "$out" "ok" "gate refusal precedes observation; replay unchanged; gate pass observes"

# --- negative matrix: no evidence, no release (conservation pins) -----------
reset
out="$(py '
fails = []
def run(name, mutate):
    bot = "neg-" + name
    store = mk(state="negstate")
    d1 = admit(store, 111, user="20", bot=bot)
    row = intent(store, d1["receipt"])
    mutate(store, row)
    before = len(job_files())
    clock["epoch"] += 1000
    clock["boottime"] += 1_000_000_000_000
    d2 = admit(store, 112, user="21", bot=bot)
    r = intent(store, d1["receipt"])
    c = store._conn()
    q = c.execute("SELECT COUNT(*) FROM quota_events WHERE bot_label=?",
                  (bot,)).fetchone()[0]
    i = c.execute("SELECT COUNT(*) FROM interactions WHERE bot_label=?",
                  (bot,)).fetchone()[0]
    c.close()
    # The legitimate NEW coalesce charges exactly one quota event and one
    # interaction; the protected slot, receipt and job are conserved and NO
    # new job file appears.
    ok = (d2["outcome"] == "accepted" and d2["receipt"] == d1["receipt"]
          and r["outstanding"] == 1 and r["phase"] != "resolved"
          and r["result_json"] is None
          and len(job_files()) == before and (q, i) == (2, 2))
    if not ok:
        fails.append((name, d2, r["outstanding"], r["phase"], q, i))
def m_absent(store, row):
    os.remove(jobs.job_path(row["job_id"]))
def m_mismatch(store, row):
    jobs.update_job(row["job_id"], action="graceful_stop")
def m_invalid(store, row):
    jobs.update_job(row["job_id"], state="succeeded", exit_code=0,
                    wake_result={"status": "ready", "smells": "fishy"})
def m_missing(store, row):
    jobs.update_job(row["job_id"], state="succeeded", exit_code=0)
def m_queued(store, row):
    pass
def m_running(store, row):
    jobs.update_job(row["job_id"], state="running",
                    started_at=clock["epoch"])
def m_unknown(store, row):
    c = store._conn()
    c.execute("UPDATE wake_intents SET phase=\x27unknown\x27 WHERE receipt=?",
              (row["receipt"],))
    c.commit(); c.close()
for name, mut in (("absent", m_absent), ("mismatch", m_mismatch),
                  ("invalid", m_invalid), ("missing", m_missing),
                  ("queued", m_queued), ("running", m_running),
                  ("unknown", m_unknown)):
    run(name, mut)
if fails:
    print("NEG-FAIL " + repr(fails))
print("ok")')"
assert_eq "$out" "ok" "absent/mismatched/unvalidated/queued/running/unknown never release the slot"

assert_report
