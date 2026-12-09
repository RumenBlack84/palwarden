#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S1c2: sanitized jobd wake-result collection and persistence.
#
# The wake consumer slice must never persist a raw child stream, argv,
# exception or traceback for a server_wake job: every terminal path stores a
# validated version-1 `wake_result` plus a fixed allowlisted
# `wake_diagnostic` token. Two tiers, both fixture-only:
#
#   1. an imported-jobd driver that runs the REAL run_job/poll_once/
#      reap_orphans against fake knock executables (every entry/terminal
#      path: valid rc table, exit/result mismatches, malformed payloads,
#      oversize, invalid UTF-8, timeout, spawn/read failures, injected
#      execute exceptions, the poll_once outer handler, orphan reaping,
#      cancellation, sentinel absence, bounded storage, no auto-retry);
#   2. the REAL `palworld-knock wake --json` CLI end-to-end through
#      `jobd --once` with stubbed supervisor/REST/notify boundaries, so the
#      producer/consumer argv/exit/schema roundtrip is proved, not just a
#      fake JSON helper.
#
# No real services, no network, no installed /usr/local helpers.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="$DIR/../.."
JOBD="$ROOT/sbin/palwarden-jobd"
KNOCK="$ROOT/sbin/palworld-knock"
LIB="$ROOT/lib"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/jobs" "$WORK/bin" "$WORK/etc" "$WORK/backups" \
         "$WORK/uploads" "$WORK/savebackups" "$WORK/lifecycle-state" \
         "$WORK/svc/palworld-server" "$WORK/state"

# =============================================================================
# 1. Imported-jobd driver over fake knock executables.
# =============================================================================
cat > "$WORK/driver.py" <<'PY'
"""Drive the real jobd wake consumer against fake knock executables.

Prints one 'name=ok' / 'name=WRONG:detail' line per check; the bash wrapper
turns those into assertions. Every scenario uses a unique sentinel injected
into the child's streams/argv/exception and asserts it is absent from the
persisted raw job file, the public serializer, and this process's captured
service stdout/stderr.
"""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import re
import sys
import time

loader = importlib.machinery.SourceFileLoader("jobd_under_test", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
sys.modules[loader.name] = mod
loader.exec_module(mod)

import palwarden_jobs as jobs
import palwarden_lifecycle as lc
import palwarden_wake as wake

WORK = os.environ["S1C2_WORK"]
BIN = os.path.join(WORK, "bin")
KNOCK_STUB = os.path.join(BIN, "palworld-knock")
SENTINELS = ("SENTINEL-CRED-9f31", "SENTINEL-PATH-4b77", "SENTINEL-EXC-77aa",
             "SENTINEL-STDERR-2c50")

RESULTS = []


def check(name, cond, detail=""):
    ok = bool(cond)
    RESULTS.append((name, ok, "" if ok else str(detail)[:300]))
    print("%s=%s%s" % (name, "ok" if ok else "WRONG",
                       "" if ok else ":" + str(detail)[:300]), flush=True)


def scenario(fn):
    """Run one scenario; an exception (e.g. a missing S1c2 symbol) is a
    recorded failure, never a crash that hides the other results."""
    name = fn.__name__
    try:
        fn()
    except Exception as exc:  # noqa: BLE001 - RED must report, not crash
        check(name + ".crash", False, "%s: %s" % (type(exc).__name__, exc))


def fresh_fence_params(**extra):
    lc.ensure_state()
    st = lc.read_state()
    if st["status"] != "idle":
        lc.write_state("idle", force=True, rotate=True)
        st = lc.read_state()
    params = wake.mint_fence(st["generation"])
    params.update(extra)
    return params


def run_wake(**extra):
    params = fresh_fence_params(**extra)
    job = jobs.create_job("server_wake", params)
    t0 = time.monotonic()
    mod.run_job(job)
    return jobs.read_job(job["id"]), time.monotonic() - t0


def set_stub(body_lines, exit_code="0", pre=""):
    """Write the fake knock: logs argv, counts starts, emits stdout, exits."""
    with open(KNOCK_STUB, "w") as fh:
        fh.write("#!/usr/bin/env bash\n")
        fh.write('echo "$@" >> "%s/argv.log"\n' % WORK)
        fh.write('echo x >> "%s/start.count"\n' % WORK)
        if pre:
            fh.write(pre)
        for line in body_lines:
            fh.write(line + "\n")
        fh.write("exit %s\n" % exit_code)
    os.chmod(KNOCK_STUB, 0o755)


def json_line(status, code, extra=""):
    retry = ", \"retry_after_seconds\": 570" if status == "cooldown" else ""
    return ('echo \'{\"version\": 1, \"status\": \"%s\", \"code\": \"%s\"%s%s}\''
            % (status, code, extra, retry))


def result_fields(job):
    r = (job or {}).get("wake_result")
    if not isinstance(r, dict):
        return ("ABSENT",)
    return (r.get("version"), r.get("status"), r.get("code"),
            r.get("retry_after_seconds", "MISSING"))


def diag_of(job):
    return (job or {}).get("wake_diagnostic")


def count_file(name):
    try:
        with open(os.path.join(WORK, name)) as fh:
            return sum(1 for _ in fh)
    except OSError:
        return 0


def reset_counters():
    for f in ("argv.log", "start.count"):
        try:
            os.unlink(os.path.join(WORK, f))
        except OSError:
            pass


def wait_group_sleepers_gone(pgid, timeout=3.0):
    """Return diagnostics for live `sleep 30` processes in OUR child's
    process group once none remain, or the last diagnostics.

    Scoped to the owned group (the collector spawns the CLI with
    start_new_session, so the child's pid IS its pgid): a global pgrep
    would also match unrelated `sleep 30` processes from other suites or
    sessions on the host, which is not this fixture's child to reap. A
    genuinely leaked sleeper lives its full 30s, so settling for up to
    `timeout` seconds still catches every real escape.
    """
    deadline = time.time() + timeout
    while True:
        diag = group_sleepers_diag(pgid)
        if diag == "" or time.time() >= deadline:
            return diag
        time.sleep(0.1)


def group_sleepers_diag(pgid):
    """pid/ppid/pgrp of live `sleep 30` processes whose pgid == pgid."""
    lines = []
    if pgid is None:
        return ""
    for p in os.popen("pgrep -x sleep || true").read().split():
        try:
            with open("/proc/%s/cmdline" % p, "rb") as fh:
                cmd = fh.read().replace(b"\0", b" ").decode(errors="replace").strip()
            if cmd != "sleep 30":
                continue
            st = open("/proc/%s/stat" % p, encoding="utf-8").read()
            parts = st[st.rfind(")") + 2:].split()
            ppid, pgrp = parts[1], parts[2]
            if int(pgrp) == int(pgid):
                lines.append("pid=%s ppid=%s pgrp=%s" % (p, ppid, pgrp))
        except OSError:
            continue
    return "; ".join(lines)


def assert_no_sentinels(name, job_id):
    """Sentinels must be absent from raw job file, public serializer, and the
    service stdout/stderr this driver process writes (captured by the shell)."""
    try:
        with open(jobs.job_path(job_id)) as fh:
            raw = fh.read()
    except OSError:
        raw = ""
    pub = json.dumps(jobs.public_job(jobs.read_job(job_id) or {}))
    out = open(os.path.join(WORK, "driver.out"), encoding="utf-8",
               errors="replace").read()
    err = open(os.path.join(WORK, "driver.err"), encoding="utf-8",
               errors="replace").read()
    for s in SENTINELS:
        check(name + ".no-cred." + s[:14],
              s not in raw and s not in pub and s not in out and s not in err,
              "sentinel %s present (raw=%s pub=%s out=%s err=%s)"
              % (s, s in raw, s in pub, s in out, s in err))




# --- import safety: loading the module ran nothing ---------------------------
def scenario_00():
    check("import.safe", not os.path.exists(os.path.join(WORK, "import.proof"))
          and count_file("start.count") == 0,
          "importing jobd must not execute anything")
    check("import.main_guard",
          open(sys.argv[1], encoding="utf-8").read().find(
              'if __name__ == "__main__":') >= 0)

# --- argv contract: fixed machine-mode argv, --json exactly once -------------
def scenario_01():
    reset_counters()
    job, _ = run_wake(reason="operator wake")
    argv = open(os.path.join(WORK, "argv.log")).read()
    check("argv.json", argv.count("--json") == 1, argv)
    check("argv.order",
          argv.startswith(
              "wake --reason operator wake --json --fence-version 2 ")
          or ("wake --json" in argv and "--fence-version 2" in argv), argv)
    check("argv.fence", "--fence-boot-id" in argv and "--fence-expires-at" in argv,
          argv)
    check("ready.result", result_fields(job) == (1, "ready", "start_ready",
                                                "MISSING"), job)
    check("ready.state", job["state"] == "succeeded" and job["exit_code"] == 0,
          job)
    check("ready.diag", diag_of(job) == "wake_ok", diag_of(job))
    check("ready.output.codeonly",
          job["output"] == "wake: ready start_ready\n", repr(job["output"]))
    check("ready.one_start", count_file("start.count") == 1)

# --- valid outcome / rc table ------------------------------------------------
def scenario_02():
    for status, code, rc, state in (
            ("already_running", "already_running", "0", "succeeded"),
            ("starting", "starting", "0", "succeeded"),
            ("started_unverified", "start_readiness_unverified", "0", "succeeded"),
            ("cooldown", "cooldown", "0", "succeeded"),
            ("refused", "refused_fence", "65", "failed"),
            ("refused", "refused_busy", "75", "failed"),
            ("refused", "refused_maintenance", "65", "failed"),
            ("failed", "failed_usage", "64", "failed"),
            ("failed", "failed_start", "1", "failed"),
            ("failed", "failed_internal", "1", "failed"),
            ("unknown", "unknown_start_outcome", "1", "failed"),
            ("unknown", "unknown_outcome", "1", "failed")):
        reset_counters()
        set_stub([json_line(status, code)], rc)
        job, _ = run_wake()
        check("table.%s.%s.%s" % (status, code, rc),
              result_fields(job) == (1, status, code,
                                     570 if status == "cooldown" else "MISSING")
              and job["state"] == state and diag_of(job) == "wake_ok"
              and count_file("start.count") == 1, job)
        check("table.%s.output" % code,
              job["output"] == "wake: %s %s\n" % (status, code),
              repr(job["output"]))

    # rc0 no-op meanings are distinct and never collapse into ready
    reset_counters()
    set_stub([json_line("cooldown", "cooldown")])
    job, _ = run_wake()
    check("noop.cooldown_not_ready",
          result_fields(job) == (1, "cooldown", "cooldown", 570)
          and job["state"] == "succeeded", job)

# --- exit/result mismatches: never apparent success --------------------------
def scenario_03():
    for status, code, rc in (("ready", "start_ready", "1"),
                             ("ready", "start_ready", "65"),
                             ("already_running", "already_running", "75"),
                             ("cooldown", "cooldown", "64"),
                             ("refused", "refused_fence", "0"),
                             ("refused", "refused_busy", "65"),
                             ("failed", "failed_usage", "1"),
                             ("failed", "failed_start", "64"),
                             ("ready", "start_ready", "66")):
        reset_counters()
        set_stub([json_line(status, code)], rc)
        job, _ = run_wake()
        check("mismatch.%s.%s" % (code, rc),
              result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
              and job["state"] == "failed"
              and diag_of(job) == "wake_exit_mismatch"
              and count_file("start.count") == 1, job)

# --- malformed / hostile payloads: fixed diagnostics, unknown outcome --------
def scenario_04():
    BAD_PAYLOADS = [
        ("missing", ["# emit nothing"], "wake_no_result"),
        ("truncated", ["echo '{\"version\": 1, \"stat'"], "wake_malformed_result"),
        ("concatenated",
         ["echo '{\"version\": 1, \"status\": \"ready\", \"code\": \"start_ready\"}'"
          " ; echo '{\"version\": 1, \"status\": \"ready\", \"code\": \"start_ready\"}'"],
         "wake_malformed_result"),
        ("dupkey",
         ["echo '{\"version\": 1, \"version\": 1, \"status\": \"ready\","
          " \"code\": \"start_ready\"}'"], "wake_malformed_result"),
        ("nan",
         ["echo '{\"version\": 1, \"status\": \"cooldown\", \"code\": \"cooldown\","
          " \"retry_after_seconds\": NaN}'"], "wake_malformed_result"),
        ("extrafield",
         ["echo '{\"version\": 1, \"status\": \"ready\", \"code\": \"start_ready\","
          " \"message\": \"SENTINEL-CRED-9f31\"}'"], "wake_malformed_result"),
        ("badtype",
         ["echo '{\"version\": \"1\", \"status\": \"ready\","
          " \"code\": \"start_ready\"}'"], "wake_malformed_result"),
        ("boolversion",
         ["echo '{\"version\": true, \"status\": \"ready\","
          " \"code\": \"start_ready\"}'"], "wake_malformed_result"),
        ("receipt.accepted",
         ["echo '{\"version\": 1, \"status\": \"accepted\","
          " \"code\": \"receipt_accepted\"}'"], "wake_malformed_result"),
        ("receipt.processing",
         ["echo '{\"version\": 1, \"status\": \"processing\","
          " \"code\": \"receipt_processing\"}'"], "wake_malformed_result"),
        ("badcombo",
         ["echo '{\"version\": 1, \"status\": \"ready\", \"code\": \"cooldown\","
          " \"retry_after_seconds\": 5}'"], "wake_malformed_result"),
        ("plainword", ["echo ready"], "wake_malformed_result"),
        ("array", ["echo '[1, 2]'"], "wake_malformed_result"),
    ]
    for name, lines, want_diag in BAD_PAYLOADS:
        reset_counters()
        set_stub(lines, "0")
        job, _ = run_wake()
        check("bad.%s" % name,
              result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
              and job["state"] == "failed" and diag_of(job) == want_diag
              and count_file("start.count") == 1, job)
        assert_no_sentinels("bad.%s" % name, job["id"])

    # invalid UTF-8 on stdout
    reset_counters()
    set_stub(["printf 'a\\xffb'"], "0")
    job, _ = run_wake()
    check("bad.utf8",
          result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and diag_of(job) == "wake_invalid_encoding", job)

    # oversize stdout with NO trailing newline (must not be buffered whole)
    reset_counters()
    set_stub(["head -c 131072 /dev/zero | tr '\\0' 'a'"], "0")
    job, _ = run_wake()
    check("bad.oversize_nonl",
          result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and diag_of(job) == "wake_oversized_result", job)

    # valid JSON followed by a huge junk tail without newline: still oversize
    reset_counters()
    set_stub([json_line("ready", "start_ready"),
              "head -c 131072 /dev/zero | tr '\\0' 'a'"], "0")
    job, _ = run_wake()
    check("bad.oversize_tail",
          result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and diag_of(job) == "wake_oversized_result", job)

    # bounded storage: the persisted job file stays small after a flood
    size = os.path.getsize(jobs.job_path(job["id"]))
    check("bounded.storage", size < 16384, "job file %d bytes" % size)
    check("bounded.buffer_source",
          mod.WAKE_RESULT_READ_BOUND <= wake.RESULT_MAX_BYTES + 4096
          and mod.WAKE_READ_CHUNK <= 4096,
          (mod.WAKE_RESULT_READ_BOUND, mod.WAKE_READ_CHUNK))
    src = open(sys.argv[1], encoding="utf-8").read()
    check("bounded.no_communicate", "communicate(" not in src,
          "collector must not use communicate()")

# --- stderr flood is discarded, never merged ---------------------------------
def scenario_05():
    reset_counters()
    set_stub(["echo SENTINEL-STDERR-2c50 >&2", "head -c 65536 /dev/zero | tr '\\0' 'e' >&2",
              json_line("ready", "start_ready")], "0")
    job, _ = run_wake()
    check("stderr.flood_discarded",
          result_fields(job) == (1, "ready", "start_ready", "MISSING")
          and job["state"] == "succeeded", job)
    assert_no_sentinels("stderr.flood", job["id"])

# --- silent child hits the step timeout (fixture STEP_TIMEOUT=2) -------------
def scenario_06():
    reset_counters()
    set_stub(["sleep 30"], "0")
    # Spy the collector's Popen to learn the owned child's pid: with
    # start_new_session that pid is the child's pgid, so the reaped-check
    # can look at OUR group only instead of any `sleep 30` on the host
    # (test_jobd.sh legitimately spawns one in its own generic-path test).
    real_popen = mod.subprocess.Popen
    child = {"pid": None}

    def spy_popen(*a, **k):
        proc = real_popen(*a, **k)
        child["pid"] = proc.pid
        return proc

    mod.subprocess.Popen = spy_popen
    try:
        job, elapsed = run_wake()
    finally:
        mod.subprocess.Popen = real_popen
    check("timeout.unknown",
          result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and job["state"] == "failed" and diag_of(job) == "wake_timeout", job)
    check("timeout.bounded", elapsed < 10, "elapsed %.1fs" % elapsed)
    assert_no_sentinels("timeout", job["id"])
    # the owned child was terminated, not orphaned
    sleeper = wait_group_sleepers_gone(child["pid"])
    check("timeout.child_reaped", sleeper == "",
          "owned-group sleep 30 still alive: %s" % sleeper)
    # no automatic second run
    mod.poll_once()
    check("timeout.no_retry", count_file("start.count") == 1,
          count_file("start.count"))

# --- spawn failure: definite pre-execution failure, never unknown ------------
def scenario_07():
    os.unlink(KNOCK_STUB)
    reset_counters()
    params = fresh_fence_params()
    job0 = jobs.create_job("server_wake", params)
    mod.run_job(job0)
    job = jobs.read_job(job0["id"])
    check("spawn.failed_definite",
          result_fields(job) == (1, "failed", "failed_internal", "MISSING")
          and job["state"] == "failed" and diag_of(job) == "wake_spawn_failed",
          job)

# --- injected read error mid-stream ------------------------------------------
def scenario_08():
    set_stub([json_line("ready", "start_ready")], "0")
    real_read = os.read
    # Target the CHILD's stdout fd exactly: the jobs store reads every job
    # file through os.read too, so "the first fd we read" would arm on the
    # queue file and inject into storage instead of the pipe. Spy on the
    # collector's own Popen to learn the real child descriptor.
    real_popen = mod.subprocess.Popen
    child = {"fd": None}

    def spy_popen(*a, **k):
        proc = real_popen(*a, **k)
        child["fd"] = (proc.stdout.fileno()
                       if proc.stdout is not None else None)
        return proc

    state = {"n": 0}

    def flaky_read(fd, n):
        if child["fd"] is not None and fd == child["fd"]:
            state["n"] += 1
            if state["n"] == 2:
                raise OSError("SENTINEL-EXC-77aa injected read failure")
        return real_read(fd, n)

    reset_counters()
    mod.subprocess.Popen = spy_popen
    os.read = flaky_read
    try:
        job, _ = run_wake()
    finally:
        os.read = real_read
        mod.subprocess.Popen = real_popen
    check("read.error_unknown",
          result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and diag_of(job) == "wake_read_error", job)
    assert_no_sentinels("read.error", job["id"])

# --- unexpected execute exception via the poll_once outer handler ------------
def scenario_09():
    params = fresh_fence_params()
    job0 = jobs.create_job("server_wake", params)


    def boom_execute(job_id, action, p, env=None, pass_fds=()):
        raise RuntimeError("SENTINEL-EXC-77aa injected execute-boundary failure")


    real_execute = mod._execute_job
    mod._execute_job = boom_execute
    err_buf = io.StringIO()
    try:
        with contextlib.redirect_stderr(err_buf):
            mod.poll_once()
    finally:
        mod._execute_job = real_execute
    job = jobs.read_job(job0["id"])
    check("outer.wake_unknown",
          result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and job["state"] == "failed" and diag_of(job) == "wake_internal_error",
          job)
    outer_err = err_buf.getvalue()
    check("outer.wake_no_traceback", "Traceback" not in outer_err, outer_err[:200])
    check("outer.wake_no_sentinel",
          all(s not in outer_err for s in SENTINELS), outer_err[:200])
    check("outer.wake_output_fixed",
          job["output"] == "wake aborted; outcome unknown\n", repr(job["output"]))
    assert_no_sentinels("outer", job0["id"])

    # non-wake jobs keep their existing traceback diagnostics (not suppressed)
    job1 = jobs.create_job("backup", {})


    def boom_backup(job_id, action, p, env=None, pass_fds=()):
        raise RuntimeError("NONWAKE-TRACEBACK-MARKER")


    mod._execute_job = boom_backup
    err_buf = io.StringIO()
    try:
        with contextlib.redirect_stderr(err_buf):
            mod.poll_once()
    finally:
        mod._execute_job = real_execute
    check("outer.nonwake_traceback",
          "Traceback" in err_buf.getvalue()
          and "NONWAKE-TRACEBACK-MARKER" in err_buf.getvalue(),
          err_buf.getvalue()[:200])

# --- fence refusal at execution: typed refused result, no CLI ----------------
def scenario_10():
    global real_read, state
    reset_counters()
    lc.ensure_state()
    lc.write_state("active", "update", rotate=True)
    params = wake.mint_fence(lc.read_state()["generation"])
    lc.write_state("idle", force=True, rotate=True)
    # fence minted against the rotated-away generation -> refusal before spawn
    job0 = jobs.create_job("server_wake", params)
    mod.run_job(job0)
    job = jobs.read_job(job0["id"])
    check("fence.refused_typed",
          result_fields(job) == (1, "refused", "refused_fence", "MISSING")
          and job["state"] == "failed" and job["exit_code"] == 65
          and diag_of(job) == "wake_fence_refused", job)
    check("fence.no_cli", count_file("start.count") == 0)
    check("fence.output_text", "generation" in job["output"], repr(job["output"]))

    # state unreadable -> failed_state_unreadable, fixed text, no raw exception
    reset_counters()
    real_read_state = mod.lc.read_state
    # Mint the fence BEFORE patching read_state: fresh_fence_params reads the
    # state itself, and a patched reader would fail the fixture, not the
    # consumer under test.
    params = fresh_fence_params()


    def unreadable_state():
        raise mod.lc.LifecycleError("SENTINEL-EXC-77aa state unreadable")


    mod.lc.read_state = unreadable_state
    try:
        job0 = jobs.create_job("server_wake", params)
        mod.run_job(job0)
        job = jobs.read_job(job0["id"])
    finally:
        mod.lc.read_state = real_read_state
    check("fence.state_unreadable",
          result_fields(job) == (1, "failed", "failed_state_unreadable", "MISSING")
          and job["state"] == "failed" and diag_of(job) == "wake_state_unreadable",
          job)
    check("fence.state_unreadable.fixed",
          job["output"] == ("refused: lifecycle state unreadable, refusing to "
                            "wake blind\n"), repr(job["output"]))
    assert_no_sentinels("fence.state_unreadable", job["id"])

# --- pre-spawn validation refusal carries a typed result ----------------------
def scenario_11():
    job0 = jobs.create_job("server_wake", {"wake_generation": "zz"})
    mod.run_job(job0)
    job = jobs.read_job(job0["id"])
    check("validation.typed",
          result_fields(job) == (1, "failed", "failed_usage", "MISSING")
          and job["state"] == "failed"
          and diag_of(job) == "wake_validation_failed", job)

# --- stale/untrusted queue contents are replaced at the wake boundary --------
def scenario_12():
    global real_execute
    params = fresh_fence_params()
    job0 = jobs.create_job("server_wake", params)
    jobs.update_job(job0["id"],
                    output="SENTINEL-CRED-9f31 planted stale output\n",
                    wake_result={"version": 99, "status": "bogus"},
                    wake_diagnostic="planted-token")
    set_stub([json_line("ready", "start_ready")], "0")
    mod.run_job(job0)
    job = jobs.read_job(job0["id"])
    check("boundary.stale_cleared",
          "SENTINEL-CRED-9f31" not in job["output"]
          and result_fields(job) == (1, "ready", "start_ready", "MISSING")
          and diag_of(job) == "wake_ok", job)

# --- orphan reaping: unknown, never inferred ready/definitive failure --------
def scenario_13():
    global real_read_state
    # Counters start clean so reap.no_reexec measures ONLY what the reap did:
    # the previous scenario's stub run must not be mistaken for a re-execution.
    reset_counters()
    params = fresh_fence_params()
    job0 = jobs.create_job("server_wake", params)
    jobs.update_job(job0["id"], state="running",
                    output="planted stale\n",
                    wake_result={"version": 1, "status": "ready",
                                 "code": "start_ready"})
    reaped = mod.reap_orphans()
    job = jobs.read_job(job0["id"])
    check("reap.unknown",
          reaped >= 1 and job["state"] == "failed" and job["exit_code"] == 1
          and result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and diag_of(job) == "wake_orphaned", job)
    check("reap.stale_replaced", "planted stale" not in job["output"]
          and job["output"] == "wake interrupted; outcome unknown\n",
          repr(job["output"]))
    check("reap.no_reexec", count_file("start.count") == 0)

# --- cancellation: KeyboardInterrupt stays control flow -----------------------
def scenario_14():
    # The child must emit SOMETHING before it stalls: a fully silent child
    # never becomes readable, so an fd-targeted interrupt on a later read
    # could never fire. One byte then sleep = interrupt lands mid-execution.
    set_stub(["echo x", "sleep 30"], "0")
    params = fresh_fence_params()
    job0 = jobs.create_job("server_wake", params)
    real_read = os.read
    # Same child-fd targeting as scenario_08: the interrupt must land on the
    # collector's read of the child's pipe (mid-execution), not on the jobs
    # store's own os.read of the queue file.
    real_popen = mod.subprocess.Popen
    child = {"fd": None, "pid": None}

    def spy_popen(*a, **k):
        proc = real_popen(*a, **k)
        child["fd"] = (proc.stdout.fileno()
                       if proc.stdout is not None else None)
        child["pid"] = proc.pid
        return proc

    state = {"n": 0}

    def interrupting_read(fd, n):
        if child["fd"] is not None and fd == child["fd"]:
            state["n"] += 1
            if state["n"] == 1:
                raise KeyboardInterrupt("injected cancellation")
        return real_read(fd, n)

    mod.subprocess.Popen = spy_popen
    os.read = interrupting_read
    raised = False
    try:
        try:
            mod.run_job(job0)
        except KeyboardInterrupt:
            raised = True
    finally:
        os.read = real_read
        mod.subprocess.Popen = real_popen
    job = jobs.read_job(job0["id"])
    check("cancel.propagates", raised and job["state"] == "failed"
          and result_fields(job) == (1, "unknown", "unknown_outcome", "MISSING")
          and diag_of(job) == "wake_cancelled", job)
    sleeper = wait_group_sleepers_gone(child["pid"])
    check("cancel.child_cleaned", sleeper == "", sleeper)

# --- public serializer passes wake fields through ----------------------------
def scenario_15():
    global real_read, state
    pub = jobs.public_job({"action": "server_wake", "params": {},
                           "wake_result": {"version": 1, "status": "ready",
                                           "code": "start_ready"},
                           "wake_diagnostic": "wake_ok"})
    check("public.passthrough",
          pub.get("wake_result", {}).get("status") == "ready"
          and pub.get("wake_diagnostic") == "wake_ok")

# --- diagnostic enum is fixed and allowlisted --------------------------------
def scenario_16():
    check("diag.enum",
          isinstance(mod.WAKE_DIAGNOSTICS, frozenset)
          and "wake_ok" in mod.WAKE_DIAGNOSTICS
          and all(isinstance(t, str) for t in mod.WAKE_DIAGNOSTICS),
          sorted(mod.WAKE_DIAGNOSTICS))
    check("diag.never_exception_derived",
          all(not t.startswith("SENTINEL") for t in mod.WAKE_DIAGNOSTICS))

for fn in (scenario_00, scenario_01, scenario_02, scenario_03, scenario_04, scenario_05, scenario_06, scenario_07, scenario_08, scenario_09, scenario_10, scenario_11, scenario_12, scenario_13, scenario_14, scenario_15, scenario_16):
    scenario(fn)

sys.exit(0 if all(ok for _, ok, _ in RESULTS) else 1)

PY

jobd_env() {
  env PALWARDEN_JOBS_DIR="$WORK/jobs" PYTHONPATH="$LIB" \
    PALWARDEN_SBIN_DIR="$WORK/bin" PALWORLD_ENGINE_ENV="$WORK/etc/engine.env" \
    PALWORLD_BACKUP_DIR="$WORK/backups" PALWARDEN_JOBD_LOCK="$WORK/jobd.lock" \
    PALWARDEN_UPLOAD_DIR="$WORK/uploads" PALWARDEN_SAVE_BACKUP_DIR="$WORK/savebackups" \
    PALWORLD_BACKUP_SCHEDULE="$WORK/etc/backup.env" \
    PALWARDEN_PARSER_BIN="$ROOT/bin/palworld-config-parser" \
    PALWORLD_CONFIG_FILE="$WORK/PalWorldSettings.ini" \
    PALWARDEN_OPS_FILE="$WORK/ops.env" PALWORLD_GROUP="$(id -gn)" \
    PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lifecycle-state" \
    PALWARDEN_LIFECYCLE_LOCK="$WORK/lifecycle.lock" \
    PALWORLD_SETTINGS_OVERRIDES="$WORK/etc/settings-overrides.env" \
    "$@"
}

# Default fake knock: valid ready machine result.
cat > "$WORK/bin/palworld-knock" <<'EOF'
#!/usr/bin/env bash
echo "$@" >> "$S1C2_WORK/argv.log"
echo x >> "$S1C2_WORK/start.count"
echo '{"version": 1, "status": "ready", "code": "start_ready"}'
EOF
chmod +x "$WORK/bin/palworld-knock"

driver_out="$(S1C2_WORK="$WORK" PALWARDEN_JOBD_STEP_TIMEOUT=2 \
  jobd_env python3 "$WORK/driver.py" "$JOBD" \
  > "$WORK/driver.out" 2> "$WORK/driver.err"; echo $?)"
driver_rc="$driver_out"

if [ "$driver_rc" != "0" ] && ! grep -q '=' "$WORK/driver.out"; then
  fail "driver crashed (rc=$driver_rc): $(head -c 400 "$WORK/driver.err")"
else
  while IFS= read -r line; do
    name="${line%%=*}"
    val="${line#*=}"
    case "$val" in
      ok) pass ;;
      *) fail "$name ($val)" ;;
    esac
  done < "$WORK/driver.out"
  # The driver's own captured stderr must never carry a wake traceback.
  assert_file_not_contains "$WORK/driver.err" "Traceback" \
    "no traceback on the service log for wake paths"
fi

# =============================================================================
# 2. End-to-end: real `palworld-knock wake --json` through `jobd --once`.
# =============================================================================
# The real CLI is the producer under test; tier 2 is meaningless without it.
[ -x "$KNOCK" ] || fail "real knock CLI missing at $KNOCK"
# Stubs mirror test_wake_results.sh: supervisor/REST/notify boundaries only.
mkdir -p "$WORK/e2e/bin" "$WORK/e2e/svc/palworld-server" "$WORK/e2e/state"
cat > "$WORK/e2e/bin/s6-svstat" <<EOF
#!/usr/bin/env bash
sf="$WORK/e2e/svc/palworld-server/svstat"
case "\$(cat "\$sf" 2>/dev/null)" in
  up)   echo "up (pid 4242 pgid 4242) 100 seconds"; exit 0 ;;
  starting) echo "up (no pid) 0 seconds"; exit 0 ;;
  down) echo "down: status 111, 100 seconds"; exit 1 ;;
  *)    echo "s6-svstat: unable: query failure" >&2; exit 127 ;;
esac
EOF
cat > "$WORK/e2e/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$WORK/e2e/systemctl.log"
case "\$1" in
  start)
    rm -f "$WORK/e2e/svc/palworld-server/down"
    echo up > "$WORK/e2e/svc/palworld-server/svstat"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat > "$WORK/e2e/bin/palworld-api" <<EOF
#!/usr/bin/env bash
echo '{"serverfps": 50}'
exit 0
EOF
cat > "$WORK/e2e/bin/palworld-notify" <<'EOF'
#!/usr/bin/env bash
palworld_notify() { exit 0; }
EOF
chmod +x "$WORK/e2e/bin/s6-svstat" "$WORK/e2e/bin/systemctl" \
         "$WORK/e2e/bin/palworld-api" "$WORK/e2e/bin/palworld-notify"

# ops config with a fake credential that must never reach a job record.
PYTHONPATH="$LIB" python3 -c '
import sys
import palwarden_ops as ops
sys.stdout.write(ops.render({
    "IDLE_TIMEOUT": 0, "IDLE_CHECK_INTERVAL": 60,
    "KNOCK_ENABLED": True, "KNOCK_COOLDOWN": 600,
    "KNOCK_TOKEN": "E2E-FAKE-TOKEN-DO-NOT-LEAK"}))' > "$WORK/e2e/ops.env"

e2e_jobs="$WORK/e2e/jobs"
mkdir -p "$e2e_jobs"
e2e_env() {
  env -i PATH="$WORK/e2e/bin:/usr/bin:/bin" HOME="$HOME" \
    PYTHONPATH="$LIB" PALWARDEN_CONTAINER=1 \
    PALWARDEN_PARSER_BIN="$ROOT/bin/palworld-config-parser" \
    PALWARDEN_JOBS_DIR="$e2e_jobs" \
    PALWARDEN_SBIN_DIR="$ROOT/sbin" \
    PALWARDEN_JOBD_LOCK="$WORK/e2e/jobd.lock" \
    PALWARDEN_LIFECYCLE_LOCK="$WORK/e2e/lifecycle.lock" \
    PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/e2e/state" \
    PALWARDEN_S6_SVC_DIR="$WORK/e2e/svc" \
    PALWARDEN_OPS_FILE="$WORK/e2e/ops.env" \
    PALWORLD_KNOCK_COOLDOWN_FILE="$WORK/e2e/knock.cooldown" \
    PALWORLD_API_BIN="$WORK/e2e/bin/palworld-api" \
    PALWARDEN_NOTIFY_HELPER="$WORK/e2e/bin/palworld-notify" \
    PALWARDEN_WAKE_READY_TIMEOUT_S=0 \
    PALWARDEN_WAKE_START_TIMEOUT_S=0 \
    PALWARDEN_WAKE_POLL_INTERVAL_S=0.05 \
    E2E_HOLD_READY="${E2E_HOLD_READY:-/nonexistent}" \
    E2E_HOLD_RELEASE="${E2E_HOLD_RELEASE:-/nonexistent}" \
    "$@"
}
e2e_lc() { e2e_env python3 -c "$1"; }
e2e_reset() {
  echo down > "$WORK/e2e/svc/palworld-server/svstat"
  touch "$WORK/e2e/svc/palworld-server/down"
  rm -f "$WORK/e2e/systemctl.log" "$WORK/e2e/knock.cooldown"
  e2e_lc 'import palwarden_lifecycle as lc
try:
    st = lc.read_state()
except lc.LifecycleError:
    st = {"status": "idle"}
if st["status"] != "idle":
    lc.write_state("idle", force=True, rotate=True)
lc.ensure_state()' >/dev/null
}
e2e_enqueue() {  # enqueue a server_wake with a freshly minted v2 fence
  e2e_env python3 -c '
import json, sys
import palwarden_lifecycle as lc
import palwarden_wake as w
lc.ensure_state()
st = lc.read_state()
if st["status"] != "idle":
    lc.write_state("idle", force=True, rotate=True)
    st = lc.read_state()
params = w.mint_fence(st["generation"])
mut = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else ""
if mut == "boottime-expired":
    now = w.read_boottime_ns()
    params["wake_admitted_boottime_ns"] = now - 30_000_000_000
    params["wake_expires_boottime_ns"] = now - 15_000_000_000
print(json.dumps(params))' "${1-}"
}
e2e_run() { e2e_env python3 "$JOBD" --once > "$WORK/e2e/jobd.out" 2> "$WORK/e2e/jobd.err"; }
e2e_probe() {
  e2e_env python3 -c '
import json, sys
import palwarden_jobs as j
job = j.read_job(sys.argv[1]) or {}
r = job.get("wake_result")
if not isinstance(r, dict):
    r = {"status": "ABSENT"}
print(json.dumps({"state": job.get("state"), "exit": job.get("exit_code"),
                  "status": r.get("status"), "code": r.get("code"),
                  "retry": r.get("retry_after_seconds"),
                  "diag": job.get("wake_diagnostic"),
                  "output": job.get("output")}))' "$1"
}

# --- real CLI: down server -> own start -> ready ------------------------------
e2e_reset
id="$(e2e_enqueue | PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$e2e_jobs" python3 -c '
import json, sys
import palwarden_jobs as j
print(j.create_job("server_wake", json.loads(sys.stdin.read()))["id"])' \
  | tail -n1)"
e2e_run
probe="$(e2e_probe "$id")"
assert_eq "$(printf '%s' "$probe" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["code"], d["state"], d["exit"], d["diag"])')" \
  "ready start_ready succeeded 0 wake_ok" "e2e real CLI ready roundtrip ($probe)"
assert_eq "$(grep -c '^start ' "$WORK/e2e/systemctl.log" 2>/dev/null || true)" "1" \
  "e2e ready issued exactly one real start"
assert_file_not_contains "$WORK/e2e/jobs/$id.json" "E2E-FAKE-TOKEN-DO-NOT-LEAK" \
  "the fake ops credential never reaches the job file"
assert_file_not_contains "$WORK/e2e/jobs/$id.json" "Traceback" \
  "no traceback in the job file"

# --- real CLI: already-running -> rc0 no-op, never ready ----------------------
e2e_reset
echo up > "$WORK/e2e/svc/palworld-server/svstat"
rm -f "$WORK/e2e/svc/palworld-server/down"
id="$(e2e_enqueue | PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$e2e_jobs" python3 -c '
import json, sys
import palwarden_jobs as j
print(j.create_job("server_wake", json.loads(sys.stdin.read()))["id"])' \
  | tail -n1)"
e2e_run
probe="$(e2e_probe "$id")"
assert_eq "$(printf '%s' "$probe" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["state"])')" \
  "already_running succeeded" "e2e already-running is a succeeded no-op, not ready ($probe)"
# Missing log (no start was ever issued) must read as 0, not as "".
starts="$(grep -c '^start ' "$WORK/e2e/systemctl.log" 2>/dev/null || true)"
assert_eq "${starts:-0}" "0" \
  "e2e already-running issued no start"

# --- real CLI: cooldown -> rc0 with numeric retry, not ready ------------------
e2e_reset
now_ms=$(( $(date +%s) * 1000 - 30000 ))
printf '%s\n' "$now_ms" > "$WORK/e2e/knock.cooldown"
id="$(e2e_enqueue | PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$e2e_jobs" python3 -c '
import json, sys
import palwarden_jobs as j
print(j.create_job("server_wake", json.loads(sys.stdin.read()))["id"])' \
  | tail -n1)"
e2e_run
probe="$(e2e_probe "$id")"
assert_eq "$(printf '%s' "$probe" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["state"], isinstance(d["retry"], int))')" \
  "cooldown succeeded True" "e2e cooldown no-op carries numeric retry ($probe)"
assert_file_exists "$WORK/e2e/knock.cooldown" \
  "e2e cooldown marker not refunded by the wake"

# --- real CLI: lifecycle lock busy -> refused/refused_busy rc75 ---------------
e2e_reset
export E2E_HOLD_READY="$WORK/e2e/hold.ready"
export E2E_HOLD_RELEASE="$WORK/e2e/hold.release"
rm -f "$WORK/e2e/hold.ready" "$WORK/e2e/hold.release"
# The holder releases its OWN lock on a file signal: `kill $!` cannot be
# trusted here (backgrounding a shell function makes $! the subshell, not
# the python that holds the flock), and a leaked holder would poison every
# later scenario with refused_busy.
e2e_env python3 -c '
import os, sys, time
import palwarden_lifecycle as lc
fd = lc.acquire(timeout=0)
open(os.environ["E2E_HOLD_READY"], "w").write("ready")
for _ in range(400):
    if os.path.exists(os.environ["E2E_HOLD_RELEASE"]):
        break
    time.sleep(0.05)
try:
    lc.release(fd)
except Exception:
    pass' &
hold_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -f "$WORK/e2e/hold.ready" ] && break
  sleep 0.2
done
id="$(e2e_enqueue | PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$e2e_jobs" python3 -c '
import json, sys
import palwarden_jobs as j
print(j.create_job("server_wake", json.loads(sys.stdin.read()))["id"])' \
  | tail -n1)"
e2e_run
probe="$(e2e_probe "$id")"
assert_eq "$(printf '%s' "$probe" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["code"], d["exit"], d["state"])')" \
  "refused refused_busy 75 failed" "e2e busy lock -> refused_busy rc75 ($probe)"
touch "$E2E_HOLD_RELEASE"
wait "$hold_pid" 2>/dev/null || true

# --- pre-spawn fence expiry: refused before the CLI ever runs -----------------
e2e_reset
id="$(e2e_enqueue boottime-expired | PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$e2e_jobs" python3 -c '
import json, sys
import palwarden_jobs as j
print(j.create_job("server_wake", json.loads(sys.stdin.read()))["id"])' \
  | tail -n1)"
e2e_run
probe="$(e2e_probe "$id")"
assert_eq "$(printf '%s' "$probe" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["code"], d["exit"], d["state"], d["diag"])')" \
  "refused refused_fence 65 failed wake_fence_refused" \
  "e2e expired fence refused pre-spawn ($probe)"
assert_path_absent "$WORK/e2e/systemctl.log" \
  "expired fence never reached the service"

# --- service state unknown (supervisor query failure) -> refused, typed ------
e2e_reset
echo broken > "$WORK/e2e/svc/palworld-server/svstat"
id="$(e2e_enqueue | PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$e2e_jobs" python3 -c '
import json, sys
import palwarden_jobs as j
print(j.create_job("server_wake", json.loads(sys.stdin.read()))["id"])' \
  | tail -n1)"
e2e_run
probe="$(e2e_probe "$id")"
assert_eq "$(printf '%s' "$probe" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["code"], d["state"])')" \
  "refused refused_service_state_unknown failed" \
  "e2e unknown service state stays typed refused, never blind ($probe)"

assert_report
