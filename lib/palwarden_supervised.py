# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Embedded game supervision. Mutating verbs require the caller's lifecycle lock."""

import argparse
import base64
from dataclasses import dataclass
import http.client
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

from palwarden_lifecycle import ownership_from_env
from palwarden_release_start_admission import AdmissionError, configured_authorities, issue_start
from palwarden_release_start_claim import StartClaimError
from palwarden_release_start_owner import ControllerLeaseError, process_start_time
from palwarden_world_writer import WorldWriterError, configured_writer


class Refused(Exception):
    pass


@dataclass(frozen=True)
class State:
    up: bool
    wanted: bool
    normally: bool
    pid: int
    marked: bool

    @property
    def fenced(self):
        return self.marked and not self.wanted and not self.normally

    @property
    def stopped(self):
        # svstat's ready field is process readiness, not down-and-finished.
        # The latter is established separately by svwait -D.
        return self.fenced and not self.up


class Supervisor:
    def __init__(self, directory):
        self.directory = Path(directory)

    def command(self, *argv, limit=3):
        try:
            return subprocess.run([*argv, str(self.directory)], text=True,
                                  capture_output=True, timeout=limit, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise Refused(f"{argv[0]} could not complete") from exc

    def state(self, limit=3):
        result = self.command("s6-svstat", "-o", "up,wantedup,normallyup,pid", limit=limit)
        values = result.stdout.split()
        if result.returncode or len(values) != 4 or any(v not in {"true", "false"} for v in values[:3]):
            raise Refused("embedded s6 service state is unknown")
        try:
            pid = int(values[3])
        except ValueError as exc:
            raise Refused("embedded s6 service PID is unknown") from exc
        up, wanted, normally = (v == "true" for v in values[:3])
        if up != (pid > 0):
            raise Refused("embedded s6 service state is inconsistent")
        marker = self.directory / "down"
        return State(up, wanted, normally, pid, marker.is_file() and not marker.is_symlink())

    def arm(self, initial):
        if self.command("s6-svc", "-Q").returncode:
            raise Refused("could not request wanted-down without signaling")
        deadline = time.monotonic() + 3
        while (left := deadline - time.monotonic()) > 0:
            state = self.state(limit=left)
            if state.up and state.pid != initial.pid:
                raise Refused("game process changed while arming shutdown")
            if state.fenced:
                return state
            time.sleep(min(0.05, left))
        raise Refused("wanted-down was not confirmed by the supervisor")

    def assert_target(self, pid, *, fenced=True, limit=3):
        state = self.state(limit=limit)
        if not state.up or state.pid != pid or (fenced and not state.fenced):
            raise Refused("game process or wanted state changed before the operation")

    def wait_down(self, budget):
        result = self.command("s6-svwait", "-D", "-t", str(budget * 1000), limit=budget + 1)
        if result.returncode or not self.state().stopped:
            raise Refused("shutdown was not confirmed; leaving the service requested down")

    def finished(self):
        return (self.state().stopped
                and self.command("s6-svwait", "-D", "-t", "100").returncode == 0
                and self.state().stopped)


class LocalAPI:
    def __init__(self, limit=3):
        config = os.environ.get("PALWORLD_SETTINGS_ENV", "/etc/palworld/settings.env")
        try:
            Path(config).stat()
        except FileNotFoundError:
            self.headers = None
            return
        result = subprocess.run(
            ["bash", "-c", 'set -e; source "$1" >/dev/null; printf "%s\\0" '
             '"${REST_API_ENABLED:-False}" "${REST_API_HOST:-127.0.0.1}" '
             '"${REST_API_PORT:-8212}" "${ADMIN_PASSWORD:-}"', "settings", config],
            stdin=subprocess.DEVNULL, capture_output=True, timeout=limit, check=False)
        if result.returncode:
            raise Refused("could not read local REST settings")
        try:
            enabled, host, port, password, end = result.stdout.decode().split("\0")
        except ValueError as exc:
            raise Refused("invalid local REST settings") from exc
        if end or enabled not in {"True", "False"}:
            raise Refused("invalid local REST enable setting")
        self.headers = None
        if enabled == "False" or not password:
            return
        if host not in {"127.0.0.1", "localhost", "::1"}:
            raise Refused("supervised REST requires a loopback endpoint")
        self.host, self.port = ("127.0.0.1" if host == "localhost" else host), int(port)
        if not 1 <= self.port <= 65535:
            raise Refused("invalid local REST port")
        token = base64.b64encode(f"admin:{password}".encode()).decode()
        self.headers = {"Authorization": f"Basic {token}", "Content-Type": "application/json"}

    def call(self, action, *, validate_target, data=None, budget=15):
        if self.headers is None:
            return "unconfigured"
        conn = http.client.HTTPConnection(self.host, self.port, timeout=budget)
        # A whole-request bound also covers slow headers that never time out per read.
        # These CLI calls run in their own process; no shared signal handler is changed.
        def expire(_sig, _frame):
            raise TimeoutError

        old = signal.signal(signal.SIGALRM, expire)
        signal.setitimer(signal.ITIMER_REAL, budget)
        try:
            try:
                conn.connect()
            except ConnectionRefusedError:
                return "not-connected"
            validate_target()
            # Never open a second socket after the PID check, even on a broken pipe.
            conn.auto_open = False
            conn.request("GET" if action == "info" else "POST", f"/v1/api/{action}",
                         body=None if action == "info" else json.dumps(data or {}).encode(),
                         headers=self.headers)
            with conn.getresponse() as response:
                return "accepted" if 200 <= response.status < 300 else "http-error"
        except (OSError, http.client.HTTPException):
            return "unknown"
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, old)
            conn.close()


def stop(supervisor, notice, message, budget):
    initial = supervisor.state()
    if initial.stopped:
        if supervisor.finished():
            return "Game already asleep; no shutdown request sent."
        supervisor.wait_down(budget)
        return "Previously requested shutdown is now confirmed."
    if initial.up and (initial.marked or not initial.wanted or not initial.normally):
        if not initial.fenced:
            raise Refused("inconsistent wanted-down state; refusing to signal or issue REST requests")
        supervisor.wait_down(budget)
        return "Previously requested shutdown is now confirmed."
    current = supervisor.arm(initial)
    if not current.up:
        supervisor.wait_down(budget)
        return "Game was not running; stopped state confirmed."
    check = lambda: supervisor.assert_target(current.pid)
    api = LocalAPI()
    result = api.call("save", validate_target=check)
    if result in {"unconfigured", "not-connected"}:
        # Use a pidfd so even exit/PID reuse between check and signal cannot
        # target another process. Unlike s6's -d, SIGINT does not arm timeout-kill.
        with_pid = os.pidfd_open(current.pid)
        try:
            check()
            signal.pidfd_send_signal(with_pid, signal.SIGINT)
        except ProcessLookupError:
            pass
        finally:
            os.close(with_pid)
        supervisor.wait_down(budget)
        return "REST unavailable before shutdown; stopped with SIGINT (no player notice)."
    if result != "accepted":
        raise Refused(f"REST save {result}; no shutdown request was sent")
    result = api.call("shutdown", validate_target=check, data={"waittime": notice, "message": message})
    if result != "accepted":
        # After an attempted shutdown do not send a second request or signal.
        raise Refused(f"REST shutdown {result}; leaving the service requested down without retry")
    supervisor.wait_down(notice + budget)
    return "Timed REST shutdown confirmed."


def confirm_world_writer(supervisor, writer, pid, started, *, limit=3):
    """Record proof only after the caller observed authenticated local REST."""
    if started is None:
        return False
    try:
        supervisor.assert_target(pid, fenced=False, limit=limit)
        if process_start_time(pid) != started:
            return False
        return writer.ready(pid=pid, started=started)
    except (ControllerLeaseError, Refused, WorldWriterError):
        # This is not the startup verdict. Inability to establish provenance
        # leaves the possible-writer record in force, not a guessed build.
        return False


def observe_world_writer(writer):
    """Best-effort one-shot observation for unattended boot before a backup."""
    supervisor = Supervisor(Path(os.environ.get("PALWARDEN_S6_SVC_DIR", "/run/service")) / "palworld-server")
    try:
        state = supervisor.state()
        if not (state.up and state.wanted and state.normally and not state.marked):
            return
        started = process_start_time(state.pid)
        api = LocalAPI()
        health = api.call("info", validate_target=lambda: supervisor.assert_target(state.pid, fenced=False), budget=3)
        if health == "accepted":
            confirm_world_writer(supervisor, writer, state.pid, started)
    except (ControllerLeaseError, Refused, OSError, ValueError, subprocess.SubprocessError):
        return


def start(supervisor, budget, *, root=None):
    if not supervisor.finished():
        raise Refused("game is not confirmed stopped; refusing start")
    deadline = time.monotonic() + budget
    def remaining():
        left = deadline - time.monotonic()
        if left <= 0:
            raise Refused("startup/readiness deadline expired; no retry issued")
        return min(left, 3)

    root = Path(root or os.environ.get("PALWORLD_INSTALL_DIR", "/opt/palworld/server"))
    claims = None
    if os.path.lexists(root / "current"):
        journal, claims = configured_authorities()
        try:
            issue_start(root, journal, claims)
        except AdmissionError as exc:
            raise Refused(f"managed start refused: {exc}") from exc
    result = supervisor.command("s6-svc", "-wu", "-T", str(budget * 1000), "-U", limit=budget + 1)
    if result.returncode:
        raise Refused("start not confirmed; inspect s6 before retrying")
    if claims is not None:
        try:
            while claims.pending():
                time.sleep(min(0.05, remaining()))
        except StartClaimError as exc:
            raise Refused("managed start admission could not be observed; no retry issued") from exc
    state = supervisor.state(limit=remaining())
    if not state.up or not state.wanted or not state.normally or state.marked:
        raise Refused("start not confirmed by s6")
    started = None
    if claims is not None:
        try:
            started = process_start_time(state.pid)
        except ControllerLeaseError:
            pass
    api = LocalAPI(limit=remaining())
    while (left := deadline - time.monotonic()) > 0:
        result = api.call("info", validate_target=lambda: supervisor.assert_target(
                          state.pid, fenced=False, limit=remaining()),
                          budget=min(left, 15))
        if result in {"accepted", "unconfigured"}:
            supervisor.assert_target(state.pid, fenced=False, limit=remaining())
            if claims is not None and result == "accepted":
                confirm_world_writer(supervisor, configured_writer(root), state.pid, started, limit=remaining())
            return ("Game process started; REST API healthy." if result == "accepted"
                    else "Game process started; REST not configured (readiness unverified).")
        time.sleep(min(0.25, max(0, deadline - time.monotonic())))
    raise Refused("game start observed, but REST readiness was not confirmed; no retry issued")


def seconds(value, minimum):
    if not value.isascii() or not value.isdecimal() or len(value) > 4 or not minimum <= int(value) <= 900:
        raise argparse.ArgumentTypeError(f"expected {minimum}–900 seconds")
    return int(value)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("stop", "start", "active", "ensure-up", "restart"))
    parser.add_argument("--wait", type=lambda s: seconds(s, 0), default=30)
    parser.add_argument("--timeout", type=lambda s: seconds(s, 1), default=120)
    parser.add_argument("--message")
    args = parser.parse_args()
    service = Path(os.environ.get("PALWARDEN_S6_SVC_DIR", "/run/service")) / "palworld-server"
    try:
        if os.environ.get("PALWARDEN_MODE", "embedded") != "embedded" or not service.is_dir():
            raise Refused("the embedded Palworld s6 service is unavailable")
        if ownership_from_env()[0] != "borrowed":
            raise Refused("supervised operation requires the lifecycle lock")
        supervisor = Supervisor(service)
        if args.action == "active":
            state = supervisor.state()
            print(int(state.up and state.wanted and state.normally and not state.marked))
        elif args.action == "stop":
            # Real Palworld rejects a zero-second shutdown request. Translate
            # it before sending anything, never by retrying an attempted POST.
            notice = max(1, args.wait)
            unit = "second" if notice == 1 else "seconds"
            print(stop(supervisor, notice, args.message if args.message is not None
                       else f"Server maintenance: stopping in {notice} {unit}.", args.timeout))
        elif args.action == "ensure-up":
            state = supervisor.state()
            if not (state.up and state.wanted and state.normally and not state.marked):
                print(start(supervisor, args.timeout))
        elif args.action == "restart":
            print(stop(supervisor, max(1, args.wait), args.message or "Restarting Palworld.", args.timeout))
            print(start(supervisor, args.timeout))
        else:
            print(start(supervisor, args.timeout))
    except Refused as exc:
        print(f"palwarden: {exc}", file=sys.stderr)
        return 1
    except (OSError, ValueError, subprocess.TimeoutExpired):
        print("palwarden: supervised operation failed; inspect s6 and local REST settings", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
