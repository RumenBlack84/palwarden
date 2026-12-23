#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Container-only interruption oracle for test_update_apply.sh (never host-run).

Real s6 jobd -> installed CLI -> staging/stop controllers. Only the Steam and
Palworld payloads are doubles. No product imports are patched, no queue states
or lifecycle records are manufactured. SIGSTOP/SIGKILL use pinned pidfds in
this container's PID namespace; only the supervised worker and descendants
proven while their parents are frozen are in custody. Game is NOT in that tree.
"""
import json
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess
import sys
import time

import palwarden_jobs as jobs
import palwarden_lifecycle as lifecycle

CONTROL = Path("/interruption")
ROOT = Path("/opt/palworld/server")
JOBD = "/run/service/jobd"
GAME = "/run/service/palworld-server"


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def command(*argv, ok=True, timeout=15):
    result = subprocess.run(argv, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout)
    check(not ok or result.returncode == 0,
          f"{argv!r}: rc={result.returncode}: {result.stdout}")
    return result


def until(predicate, label, budget=20):
    deadline = time.monotonic() + budget
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.05)
    raise AssertionError(f"deadline: {label}")


def game_pid():
    if not Path(GAME).exists():
        return 0  # Diagnostic entrypoint intentionally omits the game service.
    values = command("s6-svstat", "-o", "up,pid", GAME).stdout.split()
    check(len(values) == 2 and values[0] in ("true", "false"), "unknown game supervisor state")
    pid = int(values[1])
    check((pid > 0) == (values[0] == "true"), "inconsistent game PID/up state")
    return pid if values[0] == "true" else 0


def ready():
    return command("palworld-api", "info", ok=False, timeout=5).returncode == 0


def snapshot():
    with sqlite3.connect("/var/lib/palworld/metrics.sqlite3") as db:
        completed = db.execute("select count(*) from fps_events where label = ?",
                               ("Palworld update completed",)).fetchone()[0]
    return {"state": lifecycle.read_state(), "selected": os.readlink(ROOT / "current"),
            "world": (ROOT / "Pal/Saved/SaveGames/Level.sav").read_bytes().hex(),
            "completed": completed,
            "launches": (CONTROL / "launches").read_text(), "game_pid": game_pid()}


def preserved(before, after, *, state=True, game=True):
    keys = ["selected", "world", "completed", "launches"]
    if state:
        keys.append("state")
    if game:
        keys.append("game_pid")
    for key in keys:
        check(after[key] == before[key], f"changed {key}: {before[key]!r} -> {after[key]!r}")


def proc(pid):
    # comm can contain spaces and ')'; fields after the last ')' begin at state.
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    argv = Path(f"/proc/{pid}/cmdline").read_bytes().replace(b"\0", b" ").decode()
    return {"pid": pid, "state": fields[0], "ppid": int(fields[1]),
            "started": fields[19], "argv": argv}


def children(pid):
    result = []
    for path in Path("/proc").iterdir():
        if path.name.isdecimal():
            try:
                item = proc(int(path.name))
            except (FileNotFoundError, ProcessLookupError):
                continue
            if item["ppid"] == pid and item["state"] != "Z":
                result.append(item["pid"])
    return result


class Custody:
    def __init__(self):
        self.owned = []
        self.exited = False

    def freeze(self, pid, parent=None):
        before = proc(pid)
        check(pid > 1 and pid != os.getpid(), "refusing init/self custody")
        if parent is not None:
            check(before["ppid"] == parent, "descendant reparented before custody")
        fd = os.pidfd_open(pid)
        try:
            after = proc(pid)
            check(after["started"] == before["started"], "PID reused while pinning")
            signal.pidfd_send_signal(fd, signal.SIGSTOP)
        except BaseException:
            os.close(fd)
            raise
        self.owned.append((fd, before))
        until(lambda: proc(pid)["state"] in ("T", "t", "Z"), "owned process frozen", 3)
        check(len(self.owned) <= 32, "unexpectedly large worker subtree")
        for child in children(pid):
            try:
                self.freeze(child, pid)
            except (FileNotFoundError, ProcessLookupError):
                # Short-lived gate sleep may exit before its parent is stopped.
                continue

    def kill_and_observe(self):
        # Worker is frozen: -Q disarms s6 restart without sending a signal.
        # Exact pidfd SIGKILL prevents Python finally/normal CLI completion.
        try:
            command("s6-svc", "-Q", JOBD)
        finally:
            for fd, _ in reversed(self.owned):
                try:
                    signal.pidfd_send_signal(fd, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        for fd, item in self.owned:
            poll = select.poll()
            poll.register(fd, select.POLLIN)
            check(poll.poll(5000), f"owned PID did not exit: {item}")
            print("exited owned process", json.dumps(item), flush=True)
        command("s6-svwait", "-D", "-t", "5000", JOBD, timeout=6)
        self.exited = True

    def close(self):
        for fd, _ in self.owned:
            os.close(fd)


def interrupt(phase):
    check(phase in ("stage", "cutover"), "invalid phase")
    until(ready, "initial authenticated fixture readiness")
    # A successful actual update establishes managed selection and event DB.
    command("env", "STUB_REMOTE_BUILDID=450", "palworld-update", "--wait", "0",
            "--startup-timeout", "10", timeout=40)
    until(ready, "managed positive control readiness")
    before = snapshot()
    check(before["state"]["status"] == "idle" and before["game_pid"] > 1,
          "positive control must be managed, idle, and running")
    check(before["selected"].startswith("releases/450-"), "wrong positive control build")
    for gate in ("stage", "stop"):
        if gate == "stage" or phase == "cutover":
            (CONTROL / gate / "armed").touch()
    job_id = jobs.create_job("update_apply", {"confirm": True, "wait": 0})["id"]
    stage_witness = CONTROL / "stage/entered"
    until(stage_witness.exists, "actual Steam app_update entered")
    steam_pid = int(stage_witness.read_text())
    check(jobs.read_job(job_id)["state"] == "running", "jobd did not own running job")
    if phase == "cutover":
        (CONTROL / "stage/release").touch()
        stop_witness = CONTROL / "stop/entered"
        until(stop_witness.exists, "actual game SIGINT after timed REST shutdown")
        check(int(stop_witness.read_text()) == before["game_pid"], "wrong shutdown target")
    owned = Custody()
    try:
        worker = int(command("s6-svstat", "-o", "pid", JOBD).stdout.strip())
        check("palwarden-jobd" in proc(worker)["argv"], "not the supervised jobd worker")
        owned.freeze(worker)
        rows = [row for _, row in owned.owned]
        check(any("palworld-update" in row["argv"] for row in rows), "no actual CLI in custody")
        check(any("palwarden_release_update" in row["argv"] for row in rows),
              "no managed update controller in custody")
        check(before["game_pid"] not in {row["pid"] for row in rows}, "game must not be worker-owned")
        if phase == "stage":
            check(steam_pid in {row["pid"] for row in rows}, "Steam witness not in worker subtree")
        at_phase = snapshot()
        preserved(before, at_phase, state=phase == "stage")
        if phase == "cutover":
            check(at_phase["state"]["status"] == "active", "durable active admission not witnessed")
            check(at_phase["state"]["operation"] == "update", "wrong active operation")
        receipt = {"phase": phase, "job_id": job_id, "before": before,
                   "at_phase": at_phase, "custody": rows, "steam_pid": steam_pid}
        (CONTROL / "custody.json").write_text(json.dumps(receipt, indent=2) + "\n")
        print("phase positively witnessed", json.dumps(receipt), flush=True)
        owned.kill_and_observe()
        check(jobs.read_job(job_id)["state"] == "running", "job terminalized before actual reaping")
        preserved(at_phase, snapshot())
        # Real installed worker entry point under its real flock, not a direct
        # mocked reap_orphans call. --reap does not rotate the runtime generation.
        reaped = command("palwarden-jobd", "--reap")
        item = jobs.read_job(job_id)
        check(item["state"] == "failed" and item["exit_code"] == 1, "orphan not failed by reaper")
        check("worker restarted; this job did not finish" in item["output"], "missing real reap witness")
        preserved(at_phase, snapshot())
        receipt.update(reaped=item, reap_stdout=reaped.stdout, after_reap=snapshot())
        print("actual worker reap preserved phase", json.dumps(receipt), flush=True)
        if phase == "stage":
            command("palworld-graceful-stop", "--wait", "0", timeout=20)
            command("systemctl", "start", "palworld.service", timeout=20)
            until(ready, "later start after idle interruption/reap")
            after_start = snapshot()
            check(after_start["state"]["status"] == "idle", "later start did not leave lifecycle idle")
            check(after_start["game_pid"] > 1 and after_start["game_pid"] != before["game_pid"],
                  "later start did not launch a fresh game")
            check(after_start["launches"] != before["launches"], "no actual later launch witness")
            for key in ("selected", "world", "completed"):
                check(after_start[key] == before[key], f"later start changed {key}")
            receipt["after_start"] = after_start
        else:
            (CONTROL / "stop/release").touch()
            until(lambda: game_pid() == 0, "original game finished shutdown")
            # Do not invoke the start shim here. Its eager acquisition can
            # legitimately escalate abandoned active to unsafe before refusing.
            # Recreate directly from the active record left by the killed owner;
            # the explicit-start refusal is tested after that fresh boot.
            before_recreation = snapshot()
            preserved(at_phase, before_recreation, game=False)
            check(before_recreation["game_pid"] == 0, "game running before recreation")
            receipt["before_recreation"] = before_recreation
        (CONTROL / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
        print("interruption acceptance prepared", phase, flush=True)
    finally:
        # Even an assertion failure cannot leave frozen processes. Repeat only
        # exact pidfd kills; parent EXIT trap removes the recorded container ID.
        try:
            if owned.owned and not owned.exited:
                owned.kill_and_observe()
        finally:
            owned.close()
            (CONTROL / "stage/release").touch()
            (CONTROL / "stop/release").touch()


def recreated():
    receipt = json.loads((CONTROL / "result.json").read_text())
    check(receipt["phase"] == "cutover", "wrong recreation evidence")
    before = receipt["before_recreation"]
    # Wait for the real entrypoint's diagnostic management services to start.
    until(lambda: command("s6-svstat", "-o", "up", JOBD, ok=False).stdout.strip() == "true",
          "recreated diagnostic jobd")
    after = snapshot()
    preserved(before, after, state=False)
    check(after["state"]["status"] in ("active", "unsafe"), "recreation cleared lifecycle fence")
    item = jobs.read_job(receipt["job_id"])
    check(item["state"] == "failed" and item["exit_code"] == 1, "recreation lost reaped queue evidence")
    # A launch log is appended at binary entry, so this catches an already-exited
    # transient game too; a single s6 up=false sample alone cannot prove no launch.
    for _ in range(20):
        time.sleep(.1)
        preserved(before, snapshot(), state=False)
    result = command("systemctl", "start", "palworld.service", ok=False)
    check(result.returncode != 0, "recreated fence admitted explicit start")
    preserved(before, snapshot(), state=False)
    receipt["recreated"] = snapshot()
    (CONTROL / "recreated.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print("recreation kept game fenced", json.dumps(receipt), flush=True)


if __name__ == "__main__":
    check(CONTROL.is_dir() and os.geteuid() == 0, "requires disposable root fixture container")
    check(os.readlink("/proc/self/ns/pid") != "", "requires procfs pid namespace")
    if sys.argv[1] == "recreated":
        recreated()
    else:
        interrupt(sys.argv[1])
