#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: panel-admin controller through the REAL webui HTTP surface.

Runs inside the MAIN container as steam (the webui's own service identity).
Reads the container-generated credentials from /etc/palworld/webui.env
(0640 root:steam) — values are used in-memory only, never printed.

Modes:
  wake [reason]        POST /api/jobs {"action":"server_wake"} (unfenced
                       panel wake, exactly what the browser button does),
                       then poll the returned job to a TERMINAL state and
                       print sanitized precondition evidence (SOLI-01).
  status <job_id>      GET /api/jobs/<id>
  jobs                 GET /api/jobs (id/action/status list only)

wake evidence discipline: only the HTTP status, the public job id, the
job's terminal state and exit code, and the wake result's status/code are
printed — never raw bodies, job params, output blobs, credentials or
headers. Any surfaced error text is credential-redacted (complete values,
before any lossy step), then whitespace-collapsed and truncated.

wake exit codes (precondition semantics for scenario callers):
  0  the wake outcome means the game is up: ready / already_running
  3  uncertain: the job never reached a terminal state within the bounded
     poll, the result was starting/started_unverified, or unparsable
  4  refused/failed: non-202 POST, cooldown, refused, failed, unknown;
     also a transport failure (connection refused/reset) at the token or
     poll stage, reported as a bounded `token_error=`/`poll_error=`
     `transport:` line. A poll-stage transport failure is NOT proof the
     wake was never dispatched: the fixture never re-submits it.
A cooldown is a SUCCESSFUL job (the knock CLI treats it as a no-op) but a
precondition FAILURE here: no start happened.

Isolation seams (unit tier; container defaults unchanged):
  PALWARDEN_WEBUI_ENV_FILE            credentials file (default
                                      /etc/palworld/webui.env)
  PALWARDEN_PANEL_JOB_POLL_S          terminal-state poll deadline (90)
  PALWARDEN_PANEL_JOB_POLL_INTERVAL_S poll interval (1.0)
"""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request

CREDS = {}
_CREDS_PATH = os.environ.get(
    "PALWARDEN_WEBUI_ENV_FILE", "/etc/palworld/webui.env")
for _line in open(_CREDS_PATH):
    _line = _line.strip()
    if _line and not _line.startswith("#") and "=" in _line:
        k, v = _line.split("=", 1)
        CREDS[k] = v.strip('"')

BASE = "http://127.0.0.1:" + str(
    int(os.environ.get("PALWARDEN_WEBUI_PORT", "8088")))
AUTH = "Basic " + base64.b64encode(
    ("%s:%s" % (CREDS["WEBUI_USER"], CREDS["WEBUI_PASSWORD"])).encode()
).decode()

POLL_S = float(os.environ.get("PALWARDEN_PANEL_JOB_POLL_S", "90"))
POLL_INTERVAL_S = float(
    os.environ.get("PALWARDEN_PANEL_JOB_POLL_INTERVAL_S", "1.0"))


def req(method, path, body=None, token=None):
    r = urllib.request.Request(
        BASE + path, method=method,
        data=json.dumps(body).encode() if body is not None else None)
    r.add_header("Authorization", AUTH)
    if token:
        r.add_header("X-Palwarden-Token", token)
    if body is not None:
        r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=15) as resp:
            return resp.status, resp.read().decode()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode()


def sanitize(text):
    """Bounded, credential-redacted single-line text for evidence.

    Complete credential values are replaced BEFORE any lossy transform:
    truncating first can cut a credential at the 200-char boundary so the
    full-string replace no longer matches and a prefix leaks. Longest
    values are replaced first so a credential containing another cannot
    leave a tail of the longer value behind.
    """
    if not isinstance(text, str):
        return ""
    for value in sorted((v for v in CREDS.values() if v), key=len,
                        reverse=True):
        text = text.replace(value, "[redacted]")
    return " ".join(text.split())[:200]


_WAKE_STATUSES = frozenset(
    ("ready", "started_unverified", "already_running", "starting",
     "cooldown", "refused", "failed", "unknown"))


def wake_result(output):
    """Pull status/code (and bounded refusal text) from the job output.

    The REAL producer shape: jobd's wake collector consumes the CLI's
    machine JSON and re-emits a summary line into the job `output` field —
    `wake: <status> <code>[(retry)]` for wake outcomes and
    `refused: <bounded text>` for admission/fence refusals. A raw JSON
    result line is also accepted (defensive fallback). Only allowlisted
    fields are returned — the blob itself is never printed.
    """
    status = code = detail = ""
    for line in (output or "").splitlines():
        line = line.strip()
        if line.startswith("wake: "):
            parts = line[len("wake: "):].split(" ", 2)
            cand = parts[0]
            if cand in _WAKE_STATUSES:
                status = cand
                code = parts[1].split(" ")[0] if len(parts) > 1 else ""
        elif line.startswith("refused: "):
            status, code = "refused", "refused"
            detail = line[len("refused: "):]
        elif line.startswith("{") and line.endswith("}"):
            try:
                res = json.loads(line)
            except ValueError:
                continue
            if isinstance(res, dict) and res.get("status") in _WAKE_STATUSES:
                status = str(res["status"])
                code = str(res.get("code", ""))
    return status, code, detail


mode = sys.argv[1]
try:
    st, tok_body = req("GET", "/api/token")
except OSError as exc:
    # Transport failure at the token stage: the documented bounded rc 4
    # convention (same as the POST handler below). No request was sent to
    # /api/jobs, so nothing was dispatched and nothing is retried.
    print("http=0")
    print("token_error=transport: %s" % type(exc).__name__)
    sys.exit(4)
token = json.loads(tok_body).get("data", {}).get("token", "")

if mode == "wake":
    reason = sys.argv[2] if len(sys.argv) > 2 else "panel-admin"
    try:
        st, body = req("POST", "/api/jobs",
                       {"action": "server_wake", "reason": reason}, token)
    except OSError as exc:
        print("http=0")
        print("post_error=transport: %s" % type(exc).__name__)
        sys.exit(4)
    print("http=%d" % st)
    if st != 202:
        try:
            err = json.loads(body).get("error", "")
        except ValueError:
            err = ""
        print("post_error=%s" % (sanitize(err) or "no structured error"))
        sys.exit(4)
    try:
        job_id = json.loads(body).get("id", "")
    except ValueError:
        job_id = ""
    if not job_id:
        print("post_error=accepted response carried no job id")
        sys.exit(4)
    print("job_id=%s" % job_id)

    state, exit_code, output = "", None, ""
    deadline = time.monotonic() + POLL_S
    while True:
        try:
            st2, body2 = req("GET", "/api/jobs/" + job_id)
        except OSError as exc:
            # Transport failure while polling an ALREADY-ADMITTED job: the
            # documented bounded rc 4 convention. This is not proof the
            # wake was never dispatched, so the wake is never re-submitted
            # and no outcome is claimed — the job id above is the evidence.
            print("poll_error=transport: %s" % type(exc).__name__)
            sys.exit(4)
        if st2 == 200:
            try:
                job = json.loads(body2).get("data", {})
            except ValueError:
                job = {}
            if isinstance(job, dict):
                state = str(job.get("state", ""))
                exit_code = job.get("exit_code")
                output = job.get("output") or ""
        if state in ("succeeded", "failed"):
            break
        if time.monotonic() >= deadline:
            print("job_state=%s" % (state or "unreadable"))
            print("wake_status=timeout")
            sys.exit(3)
        time.sleep(POLL_INTERVAL_S)

    print("job_state=%s exit_code=%s" % (
        state, exit_code if exit_code is not None else "-"))
    ws, wc, wd = wake_result(output)
    if ws:
        print("wake_status=%s wake_code=%s" % (ws, wc))
        if wd:
            print("wake_detail=%s" % (sanitize(wd) or "-"))
    else:
        print("wake_status=unparsed")
    if state == "succeeded" and ws in ("ready", "already_running"):
        sys.exit(0)
    if ws in ("starting", "started_unverified") or (
            state == "succeeded" and not ws):
        sys.exit(3)
    sys.exit(4)
elif mode == "status":
    st, body = req("GET", "/api/jobs/" + sys.argv[2])
    print("http=%d body=%s" % (st, body[:500]))
elif mode == "jobs":
    st, body = req("GET", "/api/jobs")
    try:
        jobs = json.loads(body).get("data", {}).get("jobs", [])
    except (ValueError, AttributeError):
        jobs = []
    for j in jobs[:20]:
        print("job id=%s action=%s status=%s" % (
            j.get("id", "?"), j.get("action", "?"), j.get("status", "?")))
else:
    print("unknown mode")
    sys.exit(64)
