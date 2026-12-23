#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Native installed-controller commit oracle. Disposable container ONLY."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import select
import signal
import subprocess
import sys
import time

# Reuse the reviewed custody algorithm without invoking its stage/cutover main.
base = runpy.run_path("/fixtures/managed-update-interruption.py", run_name="custody_fixture")
check, command, until = (base[name] for name in ("check", "command", "until"))
proc, ready, game_pid = (base[name] for name in ("proc", "ready", "game_pid"))
lifecycle = base["lifecycle"]
ROOT = Path("/opt/palworld/server")
SAVED = ROOT / "Pal/Saved"
CONTROL = Path("/interruption")
JOURNAL = Path(os.environ["PALWARDEN_OPS_FILE"]).parent / "release-transaction.json"
OLD = {"Level.sav": b"SOL-RC-01 paired baseline\n", "Players/fixture.sav": b"paired player\n"}
NEW = {"Level.sav": b"SOL-RC-01 newer progress\n", "Players/fixture.sav": b"newer player\n"}


def world(directory=SAVED):
    top = directory / "SaveGames"
    if not top.exists():
        return {}
    result = {}
    for path in sorted(top.rglob("*")):
        check(not path.is_symlink(), "unexpected save symlink")
        if path.is_file():
            result[str(path.relative_to(top))] = path.read_bytes().hex()
    return result


def encoded(value):
    return {key: data.hex() for key, data in value.items()}


def write_world(value):
    # Only two exact files in the disposable fake world; never erase a tree.
    check(set(world()) <= set(value), "unknown fixture save files")
    for name, data in value.items():
        path = SAVED / "SaveGames" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)


def snapshot():
    journal = JOURNAL.read_text()
    # Read all actual saved bytes, including evacuated evidence, not just names.
    replaced = {p.name: world(p) for p in sorted(SAVED.parent.glob("Saved.replaced-*"))}
    staged = {p.name: world(p) for p in sorted(SAVED.parent.glob("Saved.restore-*"))}
    return {"selected": os.readlink(ROOT / "current"), "world": world(),
            "journal": journal, "journal_digest": hashlib.sha256(journal.encode()).hexdigest(),
            "state": lifecycle.read_state(), "launches": (CONTROL / "launches").read_text(),
            "game_pid": game_pid(), "replaced": replaced, "staged": staged,
            "saved_identity": [SAVED.stat().st_dev, SAVED.stat().st_ino]}


def stable(before, after, *, boot=False):
    for key in ("selected", "world", "journal", "launches", "replaced", "staged", "saved_identity"):
        check(before[key] == after[key], f"changed {key}: {before[key]!r} -> {after[key]!r}")
    check(after["game_pid"] == 0, "game process present")
    if boot:
        check(after["state"]["status"] in ("active", "unsafe"), "boot cleared lifecycle fence")
        check(after["state"]["generation"] == before["state"]["generation"],
              "boot rotated the pending transaction generation")
        # Existing init_runtime -> escalate_abandoned -> write_state('unsafe')
        # retains generation but explicitly resets operation to None. Preserve
        # the full pre-kill record in the receipt, and assert that exact contract.
        expected_operation = None if after["state"]["status"] == "unsafe" else before["state"]["operation"]
        check(after["state"]["operation"] == expected_operation, "unexpected boot operation evidence")
    else:
        check(before["state"] == after["state"], "interruption changed lifecycle evidence")


class ControllerCustody(base["Custody"]):
    def kill_and_observe(self):
        # Direct CLI, not jobd: never disarm/kill a supervisor or unrelated game.
        for fd, _ in reversed(self.owned):
            try:
                signal.pidfd_send_signal(fd, signal.SIGKILL)
            except ProcessLookupError:
                pass
        for fd, item in self.owned:
            poll = select.poll()
            poll.register(fd, select.POLLIN)
            check(poll.poll(5000), f"owned process did not exit: {item}")
        self.exited = True


def update(build):
    command("env", f"STUB_REMOTE_BUILDID={build}", "palworld-update", "--wait", "0",
            "--startup-timeout", "10", timeout=45)
    until(ready, "managed positive-control readiness")
    check(lifecycle.read_state()["status"] == "idle", "positive control not idle")
    selected = os.readlink(ROOT / "current")
    check(selected.startswith(f"releases/{build}-"), "positive control selected wrong build")
    return selected


def interrupt(row):
    until(ready, "initial fixture readiness")
    old = update(450)
    write_world(OLD)
    rollback = row.startswith("rollback-")
    if rollback:
        current = update(500)
        write_world(NEW)
        preview = command("palworld-rollback", "--preview", old.removeprefix("releases/")).stdout
        confirmations = [line.split(": ", 1)[1] for line in preview.splitlines()
                         if line.startswith("Confirmation (valid for five minutes): ")]
        check(len(confirmations) == 1, "missing real CLI confirmation")
        argv = ["palworld-rollback", "--apply", old.removeprefix("releases/"),
                "--confirm", confirmations[0], "--wait", "0", "--startup-timeout", "10"]
    else:
        current = old
        argv = ["palworld-update", "--wait", "0", "--startup-timeout", "10"]
    launches = (CONTROL / "launches").read_text()
    check(not JOURNAL.exists(), "positive control left pending journal")
    environment = {**os.environ, "PYTHONPATH": "/fixtures/commit-boundary:/usr/local/lib",
                   "PALWARDEN_TEST_COMMIT_ROW": row, "STUB_REMOTE_BUILDID": "500"}
    owned = ControllerCustody()
    # Output file remains open across kill, preserving actual controller output.
    with (CONTROL / "controller.log").open("w") as log:
        child = subprocess.Popen(argv, env=environment, stdout=log, stderr=subprocess.STDOUT)
        identity = proc(child.pid)
        try:
            witness_path = CONTROL / "boundary.json"
            def witness_ready():
                check(child.poll() is None, "controller exited before boundary")
                return witness_path.exists()
            until(witness_ready, "actual commit boundary", 65)
            witness = json.loads(witness_path.read_text())
            check(witness["row"] == row, "wrong trace gate")
            check(proc(child.pid)["started"] == identity["started"], "controller identity changed")
            owned.freeze(child.pid)
            rows = [item for _, item in owned.owned]
            check(any(item["pid"] == witness["pid"] and item["started"] == witness["started"]
                      for item in rows), "boundary witness outside exact controller custody")
            check(all(item["pid"] != game_pid() for item in rows), "game in controller custody")
            at = snapshot()
            pending = json.loads(at["journal"])
            check(at["state"]["status"] == "active", "not an actual active transaction")
            check(at["state"]["operation"] == ("restore" if rollback else "update"), "wrong operation")
            check(at["game_pid"] == 0 and at["launches"] == launches, "premature game launch")
            check(pending["previous"] == current.removeprefix("releases/"), "wrong journal predecessor")
            check(pending["target"].startswith("450-" if rollback else "500-"), "wrong journal target")
            check(pending["target"] != pending["previous"], "no actual switch")
            if rollback:
                check(pending["target"] == old.removeprefix("releases/"), "rollback target drift")
                check(pending["version"] == 2 and pending["archive"] and pending["archive_digest"],
                      "missing paired journal evidence")
            else:
                check(pending["version"] == 1, "not binary-only update journal")
            expected_pointer = ("releases/" + pending["target"] if row.endswith("pointer-after") else current)
            expected_world = (NEW if row == "rollback-world-before" else
                              {} if row == "rollback-world-empty" else OLD)
            check(at["selected"] == expected_pointer, "wrong actual pointer at boundary")
            check(at["world"] == encoded(expected_world), "wrong actual save bytes at boundary")
            if rollback and row != "rollback-world-before":
                check(encoded(NEW) in at["replaced"].values(), "newer recovery world not retained")
            if row in ("rollback-world-before", "rollback-world-empty"):
                check(encoded(OLD) in at["staged"].values(), "paired extracted world not retained")
            receipt = {"row": row, "witness": witness, "custody": rows, "at_boundary": at}
            (CONTROL / "boundary-receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
            owned.kill_and_observe()
            child.wait(timeout=5)
            stable(at, snapshot())
            receipt["after_kill"] = snapshot()
            (CONTROL / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
            print(json.dumps(receipt), flush=True)
        finally:
            try:
                if owned.owned and not owned.exited:
                    owned.kill_and_observe()
                elif not owned.owned and child.poll() is None:
                    # Still prove the same Popen PID before using audited custody.
                    check(proc(child.pid)["started"] == identity["started"], "cleanup identity changed")
                    owned.freeze(child.pid)
                    owned.kill_and_observe()
                child.wait(timeout=5)
            finally:
                owned.close()


def recreated():
    receipt = json.loads((CONTROL / "result.json").read_text())
    before = receipt["after_kill"]
    until(lambda: command("s6-svstat", "-o", "up", "/run/service/jobd", ok=False).stdout.strip() == "true",
          "diagnostic boot services")
    for _ in range(20):
        stable(before, snapshot(), boot=True)
        time.sleep(.1)
    refusal = command("systemctl", "start", "palworld.service", ok=False)
    check(refusal.returncode != 0, "explicit start bypassed pending transaction")
    stable(before, snapshot(), boot=True)
    receipt["recreated"] = snapshot()
    receipt["start_refusal"] = {"rc": refusal.returncode, "output": refusal.stdout}
    (CONTROL / "recreated.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps(receipt), flush=True)


if __name__ == "__main__":
    check(os.geteuid() == 0 and CONTROL.is_dir(), "disposable root fixture required")
    if sys.argv[1] == "recreated":
        recreated()
    else:
        interrupt(sys.argv[1])
