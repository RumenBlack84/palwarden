#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S3 wake daemon: strict Unix-socket HTTP surface, credential handling,
# pinned-directory/socket lifecycle, admission/receipt mapping, and the
# guarded offline retire path.
#
# Verification tiers, honestly labeled:
#   * REAL Unix-domain listeners and connections, REAL store/queue files,
#     REAL daemon subprocesses with REAL flocks. Fixture paths only, under
#     this test's own temporary directory — never host service/socket paths.
#   * Injected clocks/boot identity (no host clock work).
#   * Privilege checks are unit-simulated (injected identity/seams); the
#     actual unprivileged CLI denial is real, but real-root retirement is
#     NOT verified here (deferred to the Docker tier, S5).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="$DIR/../.."
LIB="$ROOT/lib"
BIN="$ROOT/sbin/palwarden-waked"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Sentinel credential: 64 hex chars encoding 32 bytes. NEVER a real secret;
# every response/error/log path is asserted not to contain it.
SENTINEL="deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
FIX_UID="$(id -u)"
FIX_GID="$(id -g)"

PREAMBLE='
import json, os, socket, stat, sys, threading, time, importlib.machinery, importlib.util
WORK = os.environ["WORK"]
SENTINEL = os.environ["SENTINEL"]
def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[loader.name] = mod
    loader.exec_module(mod)
    return mod
wd = load("palwarden_waked", os.environ["WAKED_BIN"])
import palwarden_wake_store as ws
import palwarden_wake as wake
import palwarden_jobs as jobs
BOOT = "11111111-2222-3333-4444-555555555555"
BOOT2 = "99999999-8888-7777-6666-555555555555"
GEN = "a" * 32
clock = {"epoch": 1_800_000_000, "boottime": 10**12, "boot": BOOT}
def mk_store(state="state", **kw):
    opts = dict(epoch_fn=lambda: clock["epoch"],
                boottime_fn=lambda: clock["boottime"],
                boot_id_fn=lambda: clock["boot"])
    opts.update(kw)
    return ws.WakeStore(os.path.join(WORK, state), **opts)
def cfg(**kw):
    c = {"enabled": True, "socket_path": os.path.join(WORK, "d", "wake.sock"),
         "state_dir": os.path.join(WORK, "state"), "credential": SENTINEL,
         "bot_label": "discord", "guild_id": "10",
         "player_window": 60, "aggregate_window": 120, "aggregate_count": 5}
    c.update(kw)
    return c
def snowflake(epoch_s):
    return str(((epoch_s * 1000 - 1420070400000) << 22) + 12345)
def post_bytes(body, auth="Bearer " + SENTINEL, path="/api/wake",
               cl=None, extra=b"", method=b"POST"):
    raw = body if isinstance(body, bytes) else body.encode()
    n = len(raw) if cl is None else cl
    lines = [method + b" " + path.encode() + b" HTTP/1.1"]
    if auth is not None:
        lines.append(b"Authorization: " + auth.encode())
    lines.append(b"Content-Length: " + str(n).encode())
    if extra:
        lines.extend(extra if isinstance(extra, list) else [extra])
    return b"\r\n".join(lines) + b"\r\n\r\n" + raw
def get_bytes(path, auth="Bearer " + SENTINEL, extra=b""):
    lines = [b"GET " + path.encode() + b" HTTP/1.1"]
    if auth is not None:
        lines.append(b"Authorization: " + auth.encode())
    if extra:
        lines.extend(extra if isinstance(extra, list) else [extra])
    return b"\r\n".join(lines) + b"\r\n\r\n"
def body_json(iid=None, guild="10", user="20", **over):
    d = {"interaction_id": iid or snowflake(clock["epoch"]),
         "guild_id": guild, "user_id": user}
    d.update(over)
    return json.dumps(d).encode()
def parse_response(raw):
    head, _, rest = raw.partition(b"\r\n\r\n")
    status = int(head.split(b" ")[1])
    obj = json.loads(rest) if rest.strip() else None
    return status, obj, head
def rpc(sock_path, raw, timeout=5.0):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(sock_path)
    s.sendall(raw)
    data = b""
    while True:
        try:
            chunk = s.recv(65536)
        except socket.timeout:
            s.close()
            raise AssertionError("response timeout")
        if not chunk:
            break
        data += chunk
    s.close()
    return data
def ok_admission(store):
    # Real store admission with a fixture lifecycle (idle) and no blockers.
    def admission(iid, guild, user, epoch):
        return store.admit(bot_label="discord", interaction_id=iid,
                           guild_id=guild, user_id=user,
                           interaction_epoch=epoch, generation=GEN,
                           lifecycle_status="idle")
    return admission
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

py() {
  env WORK="$WORK" SENTINEL="$SENTINEL" WAKED_BIN="$BIN" \
      PALWARDEN_JOBS_DIR="$WORK/jobs" PYTHONPATH="$LIB" \
      PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lc" \
      PALWARDEN_LIFECYCLE_LOCK="$WORK/lc.lock" \
      RECEIPT="${RECEIPT-}" \
      python3 -c "$PREAMBLE$1"
}
reset() { rm -rf "$WORK/jobs" "$WORK/state"; }

# =========================================================================
# 0. The command compiles and exposes its surface (structural smoke).
# =========================================================================
assert_rc 0 test -f "$BIN"
assert_rc 0 env PYTHONPATH="$LIB" python3 -c \
  "compile(open('$BIN').read(), '$BIN', 'exec')"

# =========================================================================
# 1. The REAL request parser: valid shapes parse; every hostile framing,
#    duplicate, alias and forbidden shape is refused (no store needed).
# =========================================================================
reset
out="$(py '
# valid POST
req, bad = wd.parse_http_request(post_bytes(body_json()))
assert bad is None and req["method"] == "POST" and req["path"] == "/api/wake", (req, bad)
assert req["auth"] == SENTINEL, req
# valid GET receipt
rid = "ab" * 16
req, bad = wd.parse_http_request(get_bytes("/api/wake/" + rid))
assert bad is None and req["method"] == "GET" and req["receipt"] == rid, (req, bad)
# duplicate JSON keys
req, bad = wd.parse_http_request(post_bytes(
    b"{\"interaction_id\": \"123\", \"interaction_id\": \"123\","
    b" \"guild_id\": \"10\", \"user_id\": \"20\"}"))
assert req is None and bad == "body_invalid", bad
# unknown fields (incl. caller-supplied fence/action/reason)
for extra in [b", \"action\": \"server_wake\"", b", \"reason\": \"x\"",
              b", \"wake_generation\": \"x\"", b", \"token\": \"t\""]:
    req, bad = wd.parse_http_request(post_bytes(
        b"{\"interaction_id\": \"123\", \"guild_id\": \"10\", \"user_id\": \"20\""
        + extra + b"}"))
    assert req is None and bad == "body_invalid", (extra, bad)
# non-string / malformed ids
for b in [b"{\"interaction_id\": 123, \"guild_id\": \"10\", \"user_id\": \"20\"}",
          b"{\"interaction_id\": \"1e9\", \"guild_id\": \"10\", \"user_id\": \"20\"}",
          b"{\"interaction_id\": \"\", \"guild_id\": \"10\", \"user_id\": \"20\"}",
          b"{\"interaction_id\": \"123\", \"guild_id\": \"0x10\", \"user_id\": \"20\"}",
          b"{\"interaction_id\": \"123\", \"guild_id\": \"10\"}",
          b"[1,2,3]", b"null", b"\"x\""]:
    req, bad = wd.parse_http_request(post_bytes(b))
    assert req is None and bad == "body_invalid", (b, bad)
# duplicate / ambiguous auth
req, bad = wd.parse_http_request(post_bytes(body_json(), extra=[
    b"Authorization: Bearer " + SENTINEL.encode()]))
assert req is None and bad == "auth_ambiguous", bad
req, bad = wd.parse_http_request(post_bytes(body_json(), auth=None))
assert req is None and bad == "auth_missing", bad
req, bad = wd.parse_http_request(post_bytes(body_json(), auth="token " + SENTINEL))
assert req is None and bad == "auth_malformed", bad
req, bad = wd.parse_http_request(post_bytes(body_json(), auth="Bearer a Bearer b"))
assert req is None and bad == "auth_malformed", bad
# transfer-encoding / ambiguous content length
req, bad = wd.parse_http_request(post_bytes(body_json(), extra=[
    b"Transfer-Encoding: chunked"]))
assert req is None and bad == "framing_ambiguous", bad
req, bad = wd.parse_http_request(post_bytes(body_json(), cl=len(body_json()),
    extra=[b"Content-Length: " + str(len(body_json())).encode()]))
assert req is None and bad == "framing_ambiguous", bad
req, bad = wd.parse_http_request(post_bytes(body_json(), extra=[
    b"Content-Length: 10"]))
assert req is None and bad == "framing_ambiguous", bad
# body cap 1 KiB / header cap 8 KiB
big = body_json(user="2" * 1100)
req, bad = wd.parse_http_request(post_bytes(big, cl=len(big)))
assert req is None and bad == "body_too_large", bad
pad = b"X-Pad: " + b"p" * 8100
req, bad = wd.parse_http_request(post_bytes(body_json(), extra=pad))
assert req is None and bad == "headers_too_large", bad
# forbidden verbs / routes / traversal / query / encoded aliases
for raw, want in [
        (post_bytes(body_json(), method=b"PUT"), "method_unsupported"),
        (post_bytes(body_json(), method=b"DELETE"), "method_unsupported"),
        (post_bytes(body_json(), method=b"HEAD"), "method_unsupported"),
        (get_bytes("/api/wake"), "route_unsupported"),
        (get_bytes("/api/jobs"), "route_unsupported"),
        (get_bytes("/"), "route_unsupported"),
        (get_bytes("/api/wake/" + rid + "/status"), "route_unsupported"),
        (get_bytes("/api/wake/../jobs"), "route_unsupported"),
        (get_bytes("/api/wake/" + rid + "?token=x"), "route_unsupported"),
        (get_bytes("/api/wake/%30%31%32%33"), "route_unsupported"),
        (get_bytes("/api/wake/" + rid.upper()), "route_unsupported"),
        (post_bytes(body_json(), path="/api/wake?token=x"), "route_unsupported"),
        (post_bytes(body_json(), path="/api/WAKE"), "route_unsupported")]:
    req, bad = wd.parse_http_request(raw)
    assert req is None and bad == want, (raw[:60], bad, want)
# malformed request line / no CRLF framing
assert wd.parse_http_request(b"garbage")[1] in ("http_malformed", "http_unframed")
assert wd.parse_http_request(b"POST /api/wake HTTP/1.1\nAuthorization: Bearer x\n\n")[1] \
    in ("http_malformed", "http_unframed")
# credential never travels in query/body: covered above; also no cookies/CORS
# handling exists: a Cookie header is inert (never authenticates)
req, bad = wd.parse_http_request(post_bytes(body_json(), auth=None, extra=[
    b"Cookie: token=" + SENTINEL.encode()]))
assert req is None and bad == "auth_missing", bad
print("ok")')"
assert_eq "$out" "ok" "parser accepts only the exact surface; hostile framings refused"

# =========================================================================
# 2. Snowflake-derived freshness: epoch comes from the ID, never a caller
#    timestamp, clock or fence.
# =========================================================================
out="$(py '
iid = snowflake(1_800_000_000)
assert wd.snowflake_epoch(iid) == 1_800_000_000, wd.snowflake_epoch(iid)
# snowflake 0 decodes to the Discord epoch itself: a real value, rejected
# as stale by the freshness rule, never as a parse crash
assert wd.snowflake_epoch("0") == 1420070400, wd.snowflake_epoch("0")
assert wd.snowflake_epoch("abc") is None
assert wd.snowflake_epoch("") is None
print("ok")')"
assert_eq "$out" "ok" "interaction_epoch derives from the Discord snowflake"

# =========================================================================
# 3. Handler + REAL store roundtrip over the parser: one valid POST publishes
#    exactly once; every denied shape publishes nothing; response shape is
#    exact and secret-free.
# =========================================================================
reset
out="$(py '
store = mk_store()
h = lambda raw: wd.handle_request(cfg(), store, *wd.parse_http_request(raw),
                                  admission=ok_admission(store))
# sentinel-free helper
def noleak(raw):
    assert SENTINEL.encode() not in raw, "credential leaked in response bytes"
# valid POST -> 202 accepted, exact shape
status, obj = h(post_bytes(body_json()))
assert status == 202 and obj["ok"] is True, (status, obj)
assert obj["status"] == "accepted" and obj["code"] == "receipt_accepted", obj
assert set(obj) == {"ok", "request_id", "status", "code"}, obj
assert len(obj["request_id"]) <= 64 and obj["request_id"].isalnum()
assert "version" not in obj  # HTTP wrapper is its OWN spec, not the private dict
files1 = job_files()
assert len(files1) == 1, files1
# exact duplicate (lost-response replay): same receipt, still ONE job
res = h(post_bytes(body_json()))
status2, obj2 = res
assert status2 == 202 and obj2["status"] == "processing", (status2, obj2)
assert job_files() == files1, "duplicate published a second job"
# different identity, same interaction id -> 409 conflict, no new job
res = h(post_bytes(body_json(user="99")))
assert res[0] == 409 and res[1]["ok"] is False, res
assert res[1]["code"] == "conflict_identity", res
assert job_files() == files1
# wrong guild -> 403 before any store side effect
res = h(post_bytes(body_json(guild="999")))
assert res[0] == 403 and res[1]["code"] == "forbidden_guild", res
assert job_files() == files1
# wrong bearer -> 401; missing -> 401; nothing published
res = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+1)),
                   auth="Bearer " + "0"*64))
assert res[0] == 401 and res[1]["code"] == "unauthorized", res
res = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+1)), auth=None))
assert res[0] == 401, res
assert job_files() == files1
# malformed body -> 400, nothing published
res = h(post_bytes(b"{\"interaction_id\": \"1\"}"))
assert res[0] == 400 and res[1]["code"] == "malformed_request", res
assert job_files() == files1
# stale snowflake (older than the 5m window) -> 409, nothing published
res = h(post_bytes(body_json(iid=snowflake(clock["epoch"] - 400))))
assert res[0] == 409 and res[1]["code"] == "stale_interaction", res
assert job_files() == files1
# GET own receipt -> 202 processing (in-flight), exact shape
rid = None
# re-derive receipt via a fresh interaction and the store itself
d = store.intent_for_interaction("discord", snowflake(clock["epoch"]))
rid = d
res = h(get_bytes("/api/wake/" + rid))
assert res[0] == 202 and res[1]["status"] == "processing", res
assert set(res[1]) == {"ok", "request_id", "status", "code"}, res
# GET foreign / unknown / non-wake ids -> identical generic 404
f1 = h(get_bytes("/api/wake/" + "ff" * 16))
f2 = h(get_bytes("/api/wake/" + "0" * 32))
assert f1[0] == 404 == f2[0], (f1, f2)
assert f1[1] == f2[1] or (f1[1]["code"] == f2[1]["code"] == "unknown_receipt"), (f1, f2)
assert f1[1]["ok"] is False and set(f1[1]) == {"ok", "request_id", "status", "code"}
# a receipt belonging to ANOTHER bot is the same 404 and is NOT reconciled
other = mk_store()
d2 = other.admit(bot_label="otherbot", interaction_id=snowflake(clock["epoch"]),
                 guild_id="10", user_id="77",
                 interaction_epoch=clock["epoch"], generation=GEN,
                 lifecycle_status="idle")
c = other._conn()
row = c.execute("SELECT phase FROM wake_intents WHERE receipt=?",
                (d2["receipt"],)).fetchone()[0]
c.close()
res = h(get_bytes("/api/wake/" + d2["receipt"]))
assert res[0] == 404 and res[1]["code"] == "unknown_receipt", res
c = other._conn()
row2 = c.execute("SELECT phase FROM wake_intents WHERE receipt=?",
                 (d2["receipt"],)).fetchone()[0]
c.close()
assert row == row2, "foreign receipt was reconciled before the scope check"
# quota pressure -> 429 with Retry-After header AND body field
store2 = mk_store(state="state2", aggregate_count=1, aggregate_window_seconds=120)
h2 = lambda raw: wd.handle_request(cfg(), store2, *wd.parse_http_request(raw),
                                   admission=ok_admission(store2))
r1 = h2(post_bytes(body_json(iid=snowflake(clock["epoch"]), user="31")))
assert r1[0] == 202, r1
r2 = h2(post_bytes(body_json(iid=snowflake(clock["epoch"]+1), user="32")))
assert r2[0] == 429 and r2[1]["code"] == "quota_aggregate", r2
assert r2[1]["retry_after_seconds"] == 120, r2  # the AGGREGATE window (S2-05)
r3 = h2(post_bytes(body_json(iid=snowflake(clock["epoch"]+2), user="31")))
assert r3[0] == 429 and r3[1]["code"] == "quota_player", r3
assert r3[1]["retry_after_seconds"] == 60, r3
print("ok")')"
assert_eq "$out" "ok" "handler maps admission truthfully; denials publish nothing"

# --- response bytes never carry the sentinel, paths, job ids or raw output --
reset
out="$(py '
store = mk_store()
h = lambda raw: wd.handle_request(cfg(), store, *wd.parse_http_request(raw),
                                  admission=ok_admission(store))
samples = [post_bytes(body_json()), post_bytes(b"{"), post_bytes(body_json(), auth=None),
           post_bytes(body_json(), extra=[b"Transfer-Encoding: chunked"]),
           get_bytes("/api/wake/" + "ff"*16), get_bytes("/admin"),
           post_bytes(body_json(guild="9"), auth="Bearer " + "1"*64)]
blob = b""
for raw in samples:
    status, obj = h(raw)
    blob += json.dumps(obj).encode()
assert SENTINEL.encode() not in blob, "sentinel in responses"
assert b"/var/" not in blob and b"sqlite" not in blob and b"jobs/" not in blob
for status, obj in [h(r) for r in samples]:
    assert set(obj) <= {"ok", "request_id", "status", "code", "retry_after_seconds"}
print("ok")')"
assert_eq "$out" "ok" "no credential/path/job metadata in any response path"

# =========================================================================
# 4. Credential file: nofollow, regular, bounded, ownership/permission,
#    exact 64-hex content. Fail closed otherwise.
# =========================================================================
reset
out="$(py '
import stat as st
good = os.path.join(WORK, "cred"); real = os.path.join(WORK, "cred-real")
open(real, "w").write(SENTINEL + "\n")
os.chmod(real, 0o600)
os.link(real, good) if False else None
with open(good, "w") as f:
    f.write(SENTINEL)
os.chmod(good, 0o600)
assert wd.read_credential(good) == SENTINEL
# trailing newline tolerated? NO: exact 64 hex only (bounded strip of ONE
# trailing newline is allowed by the reader contract; assert the value)
# symlink -> refuse
link = os.path.join(WORK, "cred-link")
os.symlink(good, link)
try:
    wd.read_credential(link); print("SYMLINK-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "credential_unusable", e.code
# world-readable -> refuse
wide = os.path.join(WORK, "cred-wide")
with open(wide, "w") as f: f.write(SENTINEL)
os.chmod(wide, 0o644)
try:
    wd.read_credential(wide); print("WIDE-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "credential_unusable", e.code
# wrong content -> refuse
bad = os.path.join(WORK, "cred-bad")
with open(bad, "w") as f: f.write("hunter2")
os.chmod(bad, 0o600)
try:
    wd.read_credential(bad); print("BAD-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "credential_unusable", e.code
# oversized -> refuse without reading it all
huge = os.path.join(WORK, "cred-huge")
with open(huge, "w") as f: f.write("a" * 200000)
os.chmod(huge, 0o600)
try:
    wd.read_credential(huge); print("HUGE-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "credential_unusable", e.code
# missing -> refuse
try:
    wd.read_credential(os.path.join(WORK, "nope")); print("MISSING-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "credential_unusable", e.code
# directory -> refuse
try:
    wd.read_credential(WORK); print("DIR-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "credential_unusable", e.code
print("ok")')"
assert_eq "$out" "ok" "credential reader is nofollow/regular/bounded/permission-checked"

# =========================================================================
# 5. Configuration: disabled default creates nothing; enabled fails closed on
#    every invalid value.
# =========================================================================
reset
out="$(py '
base = {"PALWARDEN_WAKE_SOCKET": os.path.join(WORK, "d", "wake.sock"),
        "PALWARDEN_WAKE_STATE_DIR": os.path.join(WORK, "state"),
        "PALWARDEN_WAKE_CREDENTIAL_FILE": os.path.join(WORK, "cred"),
        "PALWARDEN_WAKE_BOT_ID": "discord",
        "PALWARDEN_WAKE_GUILD_ID": "10"}
with open(os.path.join(WORK, "cred"), "w") as f: f.write(SENTINEL)
os.chmod(os.path.join(WORK, "cred"), 0o600)
# default: disabled, no listener, no error
c = wd.build_config({**base, "PALWARDEN_WAKE_ENABLED": "false"})
assert c["enabled"] is False
c = wd.build_config(dict(base))  # unset -> disabled default
assert c["enabled"] is False
def expect_fail(env, why):
    try:
        wd.build_config(env); print("ACCEPTED:", why)
    except wd.DaemonError:
        pass
E = {**base, "PALWARDEN_WAKE_ENABLED": "true"}
expect_fail({k: v for k, v in E.items() if k != "PALWARDEN_WAKE_GUILD_ID"}, "guild")
expect_fail({**E, "PALWARDEN_WAKE_GUILD_ID": "abc"}, "guild syntax")
expect_fail({**E, "PALWARDEN_WAKE_GUILD_ID": ""}, "guild empty")
expect_fail({**E, "PALWARDEN_WAKE_BOT_ID": ""}, "bot empty")
expect_fail({**E, "PALWARDEN_WAKE_BOT_ID": "x" * 65}, "bot long")
expect_fail({**E, "PALWARDEN_WAKE_CREDENTIAL_FILE": os.path.join(WORK, "gone")}, "cred")
expect_fail({**E, "PALWARDEN_WAKE_PLAYER_WINDOW_S": "0"}, "window 0")
expect_fail({**E, "PALWARDEN_WAKE_PLAYER_WINDOW_S": "3601"}, "window big")
expect_fail({**E, "PALWARDEN_WAKE_BOT_WINDOW_S": "no"}, "window text")
expect_fail({**E, "PALWARDEN_WAKE_BOT_MAX_REQUESTS": "0"}, "count 0")
expect_fail({**E, "PALWARDEN_WAKE_BOT_MAX_REQUESTS": "101"}, "count big")
expect_fail({**E, "PALWARDEN_WAKE_ENABLED": "maybe"}, "enabled junk")
expect_fail({**E, "PALWARDEN_WAKE_SOCKET": "wake.sock"}, "relative socket")
expect_fail({**E, "PALWARDEN_WAKE_STATE_DIR": "state"}, "relative state")
# valid enabled config carries the exact C3 defaults
c = wd.build_config(E)
assert c["enabled"] is True and c["credential"] == SENTINEL, c
assert c["player_window"] == 60 and c["aggregate_window"] == 60, c
assert c["aggregate_count"] == 5 and c["bot_label"] == "discord", c
assert c["guild_id"] == "10", c
print("ok")')"
assert_eq "$out" "ok" "disabled default; enabled config fails closed"

# =========================================================================
# 6. REAL daemon subprocess: pinned directory + socket lifecycle, lifetime
#    flock singleton, live end-to-end request over a real Unix connection.
# =========================================================================
mkdir -p "$WORK/d"; chmod 750 "$WORK/d"
cat > "$WORK/driver.py" <<'EOF'
import os, sys, importlib.machinery, importlib.util
def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[loader.name] = mod
    loader.exec_module(mod)
    return mod
wd = load("palwarden_waked", os.environ["WAKED_BIN"])
import palwarden_wake_store as ws
cfg = wd.build_config()
assert cfg["enabled"], "driver must run enabled"
store = ws.WakeStore(cfg["state_dir"])
d = wd.WakeDaemon(cfg, store,
                  socket_dir_uid=int(os.environ["FIX_UID"]),
                  socket_dir_gid=int(os.environ["FIX_GID"]),
                  socket_gid=int(os.environ["FIX_GID"]))
d.bind()
# ONLY the daemon that WON the lifetime lock records its pid: a refused
# second daemon must never overwrite the live daemon's pid file.
with open(os.path.join(os.environ["WORK"], "d", "driver.pid"), "w") as f:
    f.write(str(os.getpid()))
print("READY", flush=True)
d.serve_forever()
EOF
daemon_env() {
  env -C "$WORK" WORK="$WORK" SENTINEL="$SENTINEL" WAKED_BIN="$BIN" \
      FIX_UID="$FIX_UID" FIX_GID="$FIX_GID" \
      PYTHONPATH="$LIB" PALWARDEN_JOBS_DIR="$WORK/jobs" \
      PALWARDEN_PARSER_BIN="$ROOT/bin/palworld-config-parser" \
      PALWARDEN_WAKE_ENABLED=true \
      PALWARDEN_WAKE_SOCKET="$WORK/d/wake.sock" \
      PALWARDEN_WAKE_STATE_DIR="$WORK/state" \
      PALWARDEN_WAKE_CREDENTIAL_FILE="$WORK/cred" \
      PALWARDEN_WAKE_BOT_ID=discord PALWARDEN_WAKE_GUILD_ID=10 \
      PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lc" \
      PALWARDEN_LIFECYCLE_LOCK="$WORK/lc.lock" \
      "$@"
}
mkdir -p "$WORK/lc"
python3 -c 'import json,sys; json.dump({"status":"idle","generation":"a"*32,
  "operation": None, "updated_at": "now"}, open(sys.argv[1], "w"))' \
  "$WORK/lc/state.json"

# --- disabled daemon creates NO listener even with everything in place -----
rm -f "$WORK/d/wake.sock"
daemon_env python3 -c '
import os, sys, importlib.machinery, importlib.util
sys.argv = ["palwarden-waked"]
loader = importlib.machinery.SourceFileLoader("palwarden_waked", os.environ["WAKED_BIN"])
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec); sys.modules[loader.name] = mod
loader.exec_module(mod)
os.environ["PALWARDEN_WAKE_ENABLED"] = "false"
rc = mod.main([])
assert rc == 0, rc
assert not os.path.exists(os.environ["PALWARDEN_WAKE_SOCKET"]), "listener created while disabled"
print("disabled-clean")' > "$WORK/dis.log" 2>&1
assert_eq "$?" "0" "disabled main exits cleanly"
assert_file_contains "$WORK/dis.log" "disabled-clean"
assert_path_absent "$WORK/d/wake.sock"

# --- live daemon, real connection ------------------------------------------
daemon_env python3 "$WORK/driver.py" > "$WORK/d1.log" 2>&1 &
D1=$!
ready=""
for _ in $(seq 1 100); do
  if grep -q READY "$WORK/d1.log" 2>/dev/null; then ready=1; break; fi
  kill -0 "$D1" 2>/dev/null || break
  sleep 0.1
done
assert_eq "$ready" "1" "daemon bound its fixture socket"
if [ "$ready" = "1" ]; then
  # socket is a real socket, mode 0660, group = fixture gid
  sock_mode="$(stat -c '%a' "$WORK/d/wake.sock")"
  sock_gid="$(stat -c '%g' "$WORK/d/wake.sock")"
  sock_type="$(stat -c '%F' "$WORK/d/wake.sock")"
  assert_eq "$sock_mode" "660" "socket mode"
  assert_eq "$sock_gid" "$FIX_GID" "socket group"
  assert_eq "$sock_type" "socket" "socket type"

  # live POST over a REAL Unix connection -> 202 + exactly one job file
  # (the daemon runs on REAL clocks, so the snowflake must be real-now)
  out="$(py '
now = int(time.time())
iid_live = snowflake(now)
raw = rpc(os.path.join(WORK, "d", "wake.sock"),
          post_bytes(body_json(iid=iid_live)))
status, obj, head = parse_response(raw)
assert status == 202 and obj["status"] == "accepted", (status, obj)
assert SENTINEL.encode() not in raw
# S3-01: the POST RESPONSE alone must disclose the opaque 32-hex receipt in
# the exact wrapper shape — the client has no other way to learn it.
import re as _re
rid = obj["request_id"]
assert isinstance(rid, str) and _re.fullmatch(r"[0-9a-f]{32}", rid), obj
assert set(obj) == {"ok", "request_id", "status", "code"}, obj
files = job_files()
assert len(files) == 1, files
# duplicate delivery over a NEW connection: same receipt, still one job
raw2 = rpc(os.path.join(WORK, "d", "wake.sock"),
           post_bytes(body_json(iid=iid_live)))
status2, obj2, _ = parse_response(raw2)
assert status2 == 202 and obj2["status"] == "processing", (status2, obj2)
assert obj2["request_id"] == rid, "replay disclosed a different id"
assert job_files() == files, "duplicate woke a second job"
# GET the RESPONSE-DERIVED receipt over the socket (no store lookup needed)
raw3 = rpc(os.path.join(WORK, "d", "wake.sock"), get_bytes("/api/wake/" + rid))
status3, obj3, _ = parse_response(raw3)
assert status3 == 202 and obj3["status"] == "processing", (status3, obj3)
assert obj3["request_id"] == rid, "GET echoed a different id"
# inspection-only cross-check: the disclosed id IS the stored receipt
store = mk_store()
assert store.intent_for_interaction("discord", iid_live) == rid
# disconnect WITHOUT a request, and with garbage: never wakes
s = socket.socket(socket.AF_UNIX); s.connect(os.path.join(WORK, "d", "wake.sock")); s.close()
s = socket.socket(socket.AF_UNIX); s.connect(os.path.join(WORK, "d", "wake.sock"))
s.sendall(b"\x00\x01junk"); s.close()
s = socket.socket(socket.AF_UNIX); s.connect(os.path.join(WORK, "d", "wake.sock"))
s.sendall(b"POST /api/wake HTTP/1.1\r\n"); s.close()
time.sleep(0.3)
assert job_files() == files, "disconnect/garbage woke a job"
# wrong token over the socket -> 401, still one job
raw4 = rpc(os.path.join(WORK, "d", "wake.sock"),
           post_bytes(body_json(iid=snowflake(clock["epoch"]+5)), auth="Bearer " + "7"*64))
status4, _, _ = parse_response(raw4)
assert status4 == 401, status4
assert job_files() == files
print("ok")')"
  assert_eq "$out" "ok" "live Unix daemon serves exactly-once wake admission"

  # --- second daemon cannot steal the live listener ------------------------
  daemon_env python3 "$WORK/driver.py" > "$WORK/d2.log" 2>&1 &
  D2=$!
  d2done=""
  for _ in $(seq 1 100); do
    if ! kill -0 "$D2" 2>/dev/null; then d2done="exited"; break; fi
    sleep 0.1
  done
  assert_eq "$d2done" "exited" "second daemon refused the held lifetime lock"
  if [ -n "$d2done" ]; then
    wait "$D2" 2>/dev/null
    rc2=$?
    if [ "$rc2" -ne 0 ]; then pass; else fail "second daemon exited zero"; fi
  fi
  # the live socket is untouched and still serving
  out="$(py '
raw = rpc(os.path.join(WORK, "d", "wake.sock"),
          get_bytes("/api/wake/" + "ee"*16))
status, obj, _ = parse_response(raw)
assert status == 404 and obj["code"] == "unknown_receipt", (status, obj)
print("ok")')" 2>/dev/null
  assert_eq "$out" "ok" "live socket survived the refused second daemon"

  # daemon stderr never carries the sentinel
  assert_file_not_contains "$WORK/d1.log" "$SENTINEL" "daemon log leaked credential"
fi
kill "$(cat "$WORK/d/driver.pid" 2>/dev/null || echo "$D1")" 2>/dev/null
wait "$D1" 2>/dev/null || true
rm -f "$WORK/d/wake.sock"

# --- S3-01 receipt disclosure contract over the live socket ----------------
# The opaque receipt must reach the CLIENT through the RESPONSE ALONE: a
# fresh POST discloses it, replay/coalesce/GET echo the SAME value, a lost
# response is recoverable via identical replay, terminal polling stays 200
# with the validated outcome, and no error path (own or foreign-bot) ever
# discloses a real receipt. Fresh state; real daemon; real Unix sockets.
reset
mkdir -p "$WORK/f"; chmod 750 "$WORK/f"
daemon_env python3 "$WORK/driver.py" > "$WORK/d3.log" 2>&1 &
D3=$!
ready=""
for _ in $(seq 1 100); do
  if grep -q READY "$WORK/d3.log" 2>/dev/null; then ready=1; break; fi
  kill -0 "$D3" 2>/dev/null || break
  sleep 0.1
done
assert_eq "$ready" "1" "receipt-contract daemon bound its fixture socket"
if [ "$ready" = "1" ]; then
  # the driver records its OWN pid (the backgrounded wrapper is not the
  # daemon); keep a per-daemon copy before the next driver overwrites it
  cp "$WORK/d/driver.pid" "$WORK/d/d3.pid"
  out="$(py '
import re
sock = os.path.join(WORK, "d", "wake.sock")
HEX32 = re.compile(r"[0-9a-f]{32}")
now = int(time.time())

# 1. fresh POST: the response alone discloses the receipt
iid_a = snowflake(now)
raw = rpc(sock, post_bytes(body_json(iid=iid_a, user="20")))
st, obj, _ = parse_response(raw)
assert st == 202 and obj["status"] == "accepted", (st, obj)
assert set(obj) == {"ok", "request_id", "status", "code"}, obj
rid = obj["request_id"]
assert isinstance(rid, str) and HEX32.fullmatch(rid), obj
files1 = job_files()
assert len(files1) == 1, files1

# 2. coalesced distinct interaction: SAME receipt, one job, no initiator leak
iid_b = snowflake(now + 1)
raw_b = rpc(sock, post_bytes(body_json(iid=iid_b, user="30")))
st_b, obj_b, _ = parse_response(raw_b)
assert st_b == 202 and obj_b["status"] == "accepted", (st_b, obj_b)
assert obj_b["request_id"] == rid, "coalesce disclosed a different id"
assert job_files() == files1, "coalesce published a second job"
assert iid_b.encode() not in raw_b and b"\x2230\x22" not in raw_b, "initiator leak"

# 3. GET the response-derived receipt: same id, in-flight 202
raw_g = rpc(sock, get_bytes("/api/wake/" + rid))
st_g, obj_g, _ = parse_response(raw_g)
assert st_g == 202 and obj_g["status"] == "processing", (st_g, obj_g)
assert obj_g["request_id"] == rid, obj_g
assert set(obj_g) == {"ok", "request_id", "status", "code"}, obj_g

# 4. validated terminal evidence -> 200 with the outcome, same id; replay too
jid = files1[0][:-len(".json")]
jobs.update_job(jid, state="succeeded", finished_at=int(time.time()),
                exit_code=0, wake_result={"version": 1, "status": "ready",
                                          "code": "start_ready"})
raw_t = rpc(sock, get_bytes("/api/wake/" + rid))
st_t, obj_t, _ = parse_response(raw_t)
assert st_t == 200 and obj_t["status"] == "ready" \
    and obj_t["code"] == "start_ready", (st_t, obj_t)
assert obj_t["request_id"] == rid, obj_t
raw_r = rpc(sock, post_bytes(body_json(iid=iid_a, user="20")))
st_r, obj_r, _ = parse_response(raw_r)
assert st_r == 200 and obj_r["status"] == "ready" \
    and obj_r["request_id"] == rid, (st_r, obj_r)

# 5. lost response: admission is DURABLE (queue publication observed) before
#    the client abandons the response; the identical replay recovers the
#    stable receipt and exactly one job exists for the pair.
iid_c = snowflake(now + 2)
lost = post_bytes(body_json(iid=iid_c, user="40"))
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(sock)
s.sendall(lost)
published = False
for _ in range(100):
    if len(job_files()) == 2:
        published = True
        break
    time.sleep(0.05)
assert published, "lost-response admission never durably published"
s.close()  # response abandoned, never consumed
raw_c = rpc(sock, lost)
st_c, obj_c, _ = parse_response(raw_c)
assert st_c == 202 and obj_c["status"] == "processing", (st_c, obj_c)
rid_c = obj_c["request_id"]
assert HEX32.fullmatch(rid_c) and rid_c != rid, obj_c
assert len(job_files()) == 2, "lost/replay pair published more than one job"
raw_cg = rpc(sock, get_bytes("/api/wake/" + rid_c))
st_cg, obj_cg, _ = parse_response(raw_cg)
assert st_cg == 202 and obj_cg["request_id"] == rid_c, (st_cg, obj_cg)

# 6. unknown GET: generic 404, no real receipt disclosed anywhere
raw_x = rpc(sock, get_bytes("/api/wake/" + "ee" * 16))
st_x, obj_x, _ = parse_response(raw_x)
assert st_x == 404 and obj_x["code"] == "unknown_receipt", (st_x, obj_x)
assert obj_x["request_id"] not in (rid, rid_c), obj_x
assert rid.encode() not in raw_x and rid_c.encode() not in raw_x
with open(os.path.join(WORK, "rid.txt"), "w") as f:
    f.write(rid + "\n" + rid_c)
print("ok")')"
  assert_eq "$out" "ok" "live responses disclose the stable opaque receipt end-to-end"

  # a foreign bot's daemon over the SAME store must 404 the response-derived
  # receipts and never echo them back (one indistinguishable generic 404)
  daemon_env PALWARDEN_WAKE_SOCKET="$WORK/f/wake.sock" \
      PALWARDEN_WAKE_BOT_ID=foreign \
      python3 "$WORK/driver.py" > "$WORK/df.log" 2>&1 &
  DF=$!
  fready=""
  for _ in $(seq 1 100); do
    if grep -q READY "$WORK/df.log" 2>/dev/null; then fready=1; break; fi
    kill -0 "$DF" 2>/dev/null || break
    sleep 0.1
  done
  assert_eq "$fready" "1" "foreign-bot daemon bound its own fixture socket"
  if [ "$fready" = "1" ]; then
    cp "$WORK/d/driver.pid" "$WORK/d/df.pid"
    out="$(py '
with open(os.path.join(WORK, "rid.txt")) as f:
    rid, rid_c = f.read().split("\n")
sock = os.path.join(WORK, "f", "wake.sock")
for path_id in (rid, rid_c, "ee" * 16):
    raw = rpc(sock, get_bytes("/api/wake/" + path_id))
    st, obj, _ = parse_response(raw)
    assert st == 404 and obj["code"] == "unknown_receipt", (path_id, st, obj)
    assert set(obj) == {"ok", "request_id", "status", "code"}, obj
    assert rid.encode() not in raw and rid_c.encode() not in raw, \
        "foreign 404 disclosed a real receipt"
print("ok")')"
    assert_eq "$out" "ok" "foreign bot cannot read or enumerate the receipt"
  fi
  kill "$(cat "$WORK/d/df.pid" 2>/dev/null || echo "$DF")" 2>/dev/null
  wait "$DF" 2>/dev/null || true
  rm -f "$WORK/f/wake.sock"
  assert_file_not_contains "$WORK/df.log" "$SENTINEL" "foreign daemon log leaked credential"
fi
kill "$(cat "$WORK/d/d3.pid" 2>/dev/null || echo "$D3")" 2>/dev/null
wait "$D3" 2>/dev/null || true
rm -f "$WORK/d/wake.sock"
assert_file_not_contains "$WORK/d3.log" "$SENTINEL" "receipt-contract daemon log leaked credential"

# --- stale socket is replaced; symlink/foreign entries refuse --------------
out="$(py '
# a stale socket from a dead owner is replaced by a fresh bind
p = os.path.join(WORK, "d", "wake.sock")
stale = socket.socket(socket.AF_UNIX); stale.bind(p); stale.close()
store = mk_store()
d = wd.WakeDaemon(cfg(socket_path=p), store, socket_dir_uid=os.getuid(),
                  socket_dir_gid=os.getgid(), socket_gid=os.getgid())
d.bind()
assert stat.S_ISSOCK(os.lstat(p).st_mode)
d.close()
# symlink at the socket name -> refuse, symlink survives
os.unlink(p)
os.symlink(os.path.join(WORK, "elsewhere"), p)
d = wd.WakeDaemon(cfg(socket_path=p), store, socket_dir_uid=os.getuid(),
                  socket_dir_gid=os.getgid(), socket_gid=os.getgid())
try:
    d.bind(); print("SYMLINK-BIND-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "socket_path_unusable", e.code
assert os.path.islink(p)
os.unlink(p)
# regular file at the socket name -> refuse
with open(p, "w") as f: f.write("x")
d = wd.WakeDaemon(cfg(socket_path=p), store, socket_dir_uid=os.getuid(),
                  socket_dir_gid=os.getgid(), socket_gid=os.getgid())
try:
    d.bind(); print("FILE-BIND-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "socket_path_unusable", e.code
os.unlink(p)
# pinned directory wrong mode -> refuse
bad_dir = os.path.join(WORK, "d2"); os.mkdir(bad_dir, 0o755)
d = wd.WakeDaemon(cfg(socket_path=os.path.join(bad_dir, "wake.sock")), store,
                  socket_dir_uid=os.getuid(), socket_dir_gid=os.getgid(),
                  socket_gid=os.getgid())
try:
    d.bind(); print("DIRMODE-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "socket_dir_unusable", e.code
# directory replaced by a symlink -> refuse
link_dir = os.path.join(WORK, "d3"); os.symlink(bad_dir, link_dir)
d = wd.WakeDaemon(cfg(socket_path=os.path.join(link_dir, "wake.sock")), store,
                  socket_dir_uid=os.getuid(), socket_dir_gid=os.getgid(),
                  socket_gid=os.getgid())
try:
    d.bind(); print("DIRLINK-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "socket_dir_unusable", e.code
# missing directory -> refuse (never auto-created permissive)
d = wd.WakeDaemon(cfg(socket_path=os.path.join(WORK, "gone", "wake.sock")), store,
                  socket_dir_uid=os.getuid(), socket_dir_gid=os.getgid(),
                  socket_gid=os.getgid())
try:
    d.bind(); print("DIRMISSING-ACCEPTED")
except wd.DaemonError as e:
    assert e.code == "socket_dir_unusable", e.code
print("ok")')"
assert_eq "$out" "ok" "socket lifecycle replaces only stale owned sockets"

# --- lifetime flock is real across processes -------------------------------
out="$(daemon_env python3 -c '
import os, sys, importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("palwarden_waked", os.environ["WAKED_BIN"])
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec); sys.modules[loader.name] = mod
loader.exec_module(mod)
import palwarden_wake_store as ws
cfg = mod.build_config()
store = ws.WakeStore(cfg["state_dir"])
d1 = mod.WakeDaemon(cfg, store, socket_dir_uid=int(os.environ["FIX_UID"]),
                    socket_dir_gid=int(os.environ["FIX_GID"]),
                    socket_gid=int(os.environ["FIX_GID"]))
d1.bind()
d2 = mod.WakeDaemon(cfg, store, socket_dir_uid=int(os.environ["FIX_UID"]),
                    socket_dir_gid=int(os.environ["FIX_GID"]),
                    socket_gid=int(os.environ["FIX_GID"]))
try:
    d2.bind(); print("SECOND-BIND-ACCEPTED")
except mod.DaemonError as e:
    assert e.code == "already_running", e.code
# the refused daemon never unlinked the live socket
assert os.path.exists(os.environ["PALWARDEN_WAKE_SOCKET"])
d1.close()
print("ok")')" 2>/dev/null
assert_eq "$out" "ok" "lifetime flock excludes a second daemon in-process too"

# =========================================================================
# 7. Bounded handlers and the absolute request deadline.
# =========================================================================
reset
out="$(py '
import socket as so
store = mk_store()
d = wd.WakeDaemon(cfg(socket_path=os.path.join(WORK, "d", "b.sock")), store,
                  socket_dir_uid=os.getuid(), socket_dir_gid=os.getgid(),
                  socket_gid=os.getgid(), max_handlers=1, deadline_s=1.0)
d.bind()
th = threading.Thread(target=d.serve_forever, daemon=True); th.start()
path = os.path.join(WORK, "d", "b.sock")
# occupy the single handler: headers sent, body delayed past the deadline
s1 = so.socket(so.AF_UNIX); s1.connect(path)
head = post_bytes(body_json())
s1.sendall(head[:head.index(b"\r\n\r\n") + 4])  # headers only, no body yet
time.sleep(0.2)
s2 = so.socket(so.AF_UNIX); s2.settimeout(3); s2.connect(path)
s2.sendall(get_bytes("/api/wake/" + "dd"*16))
data = b""
while True:
    c = s2.recv(65536)
    if not c: break
    data += c
s2.close()
status, obj, _ = parse_response(data)
assert status == 503 and obj["code"] == "unavailable", (status, obj)
# the slow client gets NOTHING back once its absolute budget expires
s1.settimeout(5)
s1.sendall(b"x" * 10)  # dribble bytes: per-recv must not extend the deadline
leftover = b""
try:
    while True:
        c = s1.recv(65536)
        if not c: break
        leftover += c
except so.timeout:
    print("SLOW-CLIENT-GOT-RESPONSE")
s1.close()
assert leftover == b"", leftover
# after the deadline frees the slot, a normal request succeeds again
time.sleep(1.3)
raw = rpc(path, get_bytes("/api/wake/" + "cc"*16))
status, obj, _ = parse_response(raw)
assert status == 404 and obj["code"] == "unknown_receipt", (status, obj)
assert job_files() == [], "bounded-handler probe published a job"
d.stop()
print("ok")')" 2>/dev/null
assert_eq "$out" "ok" "handler cap 503s excess; slow-client budget is absolute"

# =========================================================================
# 8. Receipt trace through job phases over the REAL handler+store:
#    queued->processing, running->processing, validated ready->200 ready,
#    terminal-without-evidence->unknown (slot held, never resubmitted),
#    window-elapsed->unknown (slot held).
# =========================================================================
reset
out="$(py '
store = mk_store()
h = lambda raw: wd.handle_request(cfg(), store, *wd.parse_http_request(raw),
                                  admission=ok_admission(store))
status, obj = h(post_bytes(body_json()))
assert status == 202, (status, obj)
rid = store.intent_for_interaction("discord", snowflake(clock["epoch"]))
row = intent(store, rid); jid = row["job_id"]
# queued
status, obj = h(get_bytes("/api/wake/" + rid))
assert status == 202 and obj["status"] == "processing", (status, obj)
# worker claimed it (running)
jobs.update_job(jid, state="running", started_at=clock["epoch"])
status, obj = h(get_bytes("/api/wake/" + rid))
assert status == 202 and obj["status"] == "processing", (status, obj)
# terminal WITHOUT validated wake_result evidence -> unknown, slot held
jobs.update_job(jid, state="succeeded", finished_at=clock["epoch"], exit_code=0)
status, obj = h(get_bytes("/api/wake/" + rid))
assert status == 200 and obj["status"] == "unknown", (status, obj)
assert obj["code"] == "unknown_start_outcome", obj
d2 = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+1), user="41")))
assert d2[0] == 202, d2  # coalesces onto the uncertain receipt; no new job
assert len(job_files()) == 1, "uncertain receipt was resubmitted"
# evidence appears (worker persisted a validated ready result) -> 200 ready
jobs.update_job(jid, wake_result={"version": 1, "status": "ready",
                                  "code": "start_ready"})
status, obj = h(get_bytes("/api/wake/" + rid))
assert status == 200 and obj["status"] == "ready" and obj["code"] == "start_ready", (status, obj)
# a resolved receipt never wakes again on replay
status, obj = h(post_bytes(body_json()))
assert status == 200 and obj["status"] == "ready", (status, obj)
assert len(job_files()) == 1
# window-elapsed queued job -> unknown, slot held, no resubmit
d3 = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+2), user="42")))
assert d3[0] == 202, d3
rid2 = store.intent_for_interaction("discord", snowflake(clock["epoch"]+2))
clock["boottime"] += 60 * 10**9   # elapsed past the <=15s fence window
status, obj = h(get_bytes("/api/wake/" + rid2))
assert status == 200 and obj["status"] == "unknown", (status, obj)
assert obj["code"] == "unknown_start_outcome", obj
assert len(job_files()) == 2, job_files()
print("ok")')"
assert_eq "$out" "ok" "receipt truthfully tracks job phases; unknown never resubmits"

# =========================================================================
# 9. Admission refuses on lifecycle state (REAL lifecycle seam, fixture dir):
#    not-idle and disruptive blockers publish nothing.
# =========================================================================
reset
out="$(py '
store = mk_store()
lc_dir = os.environ["PALWARDEN_LIFECYCLE_STATE_DIR"]
def state(status, gen=GEN):
    with open(os.path.join(lc_dir, "state.json"), "w") as f:
        json.dump({"status": status, "generation": gen, "operation": None,
                   "updated_at": "now"}, f)
adm = wd.make_admission(store, "discord",
                        disruptive=frozenset({"server_update"}))
h = lambda raw: wd.handle_request(cfg(), store, *wd.parse_http_request(raw),
                                  admission=adm)
state("active")
status, obj = h(post_bytes(body_json()))
assert status == 409 and obj["code"] == "refused_busy", (status, obj)
assert job_files() == [], job_files()
state("unsafe")
status, obj = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+1))))
assert status == 409, (status, obj)
assert job_files() == []
state("idle")
# a queued disruptive job blocks admission (same window the panel shows)
blocker = jobs.create_job("server_update", {"confirm": True})
status, obj = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+2))))
assert status == 409 and obj["code"] == "refused_disruptive", (status, obj)
assert len(job_files()) == 1, job_files()  # only the blocker exists
jobs.update_job(blocker["id"], state="succeeded", finished_at=clock["epoch"],
                exit_code=0)
status, obj = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+2))))
assert status == 202, (status, obj)
assert len(job_files()) == 2
# corrupt lifecycle state fails closed
with open(os.path.join(lc_dir, "state.json"), "w") as f: f.write("{corrupt")
status, obj = h(post_bytes(body_json(iid=snowflake(clock["epoch"]+3))))
assert status == 409 and obj["code"] == "state_unavailable", (status, obj)
assert len(job_files()) == 2
print("ok")')"
assert_eq "$out" "ok" "lifecycle/disruptive admission gates publish nothing"

# =========================================================================
# 9b. SOL-FINAL-01: exact durable replay resolves UNDER the receipt mutex
#     BEFORE the mutable NEW-admission gates (REAL make_admission +
#     handle_request + REAL store). A lost response is recoverable through
#     active / unsafe / queued-disruptive / running-disruptive /
#     unreadable-lifecycle transitions: the identical request discloses the
#     ORIGINAL receipt with the sanitized status and zero new job/quota/
#     interaction events. Changed identity still conflicts (not masked by
#     the busy gate); wrong guild still 403s before the store; a genuinely
#     NEW identity is still gated. Gate slot pinned: after locked exact
#     replay/conflict, BEFORE freshness/clock guards/quotas/coalesce.
#     (RED against the pre-repair composition: the outer closure refused
#     the replay with refused_busy/refused_disruptive/state_unavailable.)
# =========================================================================
reset
out="$(py '
store = mk_store()
lc_dir = os.environ["PALWARDEN_LIFECYCLE_STATE_DIR"]
def state(status, gen=GEN):
    with open(os.path.join(lc_dir, "state.json"), "w") as f:
        json.dump({"status": status, "generation": gen, "operation": None,
                   "updated_at": "now"}, f)
# reset() does not clear the lifecycle fixture; start from a clean idle
# state (section 9 leaves a corrupt file behind)
state("idle")
adm = wd.make_admission(store, "discord",
                        disruptive=frozenset({"server_update"}))
h = lambda raw: wd.handle_request(cfg(), store, *wd.parse_http_request(raw),
                                  admission=adm)
def counts():
    c = store._conn()
    q = c.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
    n = c.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
    c.close()
    return (q, n)
# admit through the FULL composition, then discard the response
req = post_bytes(body_json())
st, obj = h(req)
assert st == 202 and obj["status"] == "accepted", (st, obj)
rid = obj["request_id"]
files1 = job_files()
qn1 = counts()
assert len(files1) == 1 and qn1 == (1, 1), (files1, qn1)
# exact replay survives every mutable gate transition unchanged
state("active")
st2, obj2 = h(req)
assert st2 == 202 and obj2["request_id"] == rid \
    and obj2["status"] == "processing", ("active-replay", st2, obj2)
state("unsafe")
st2, obj2 = h(req)
assert st2 == 202 and obj2["request_id"] == rid, ("unsafe-replay", st2, obj2)
state("idle")
blocker = jobs.create_job("server_update", {"confirm": True})
files_blocked = job_files()
assert set(files_blocked) - set(files1) and \
    len(files_blocked) == len(files1) + 1, files_blocked
st2, obj2 = h(req)
assert st2 == 202 and obj2["request_id"] == rid, ("queued-replay", st2, obj2)
jobs.update_job(blocker["id"], state="running", started_at=clock["epoch"])
st2, obj2 = h(req)
assert st2 == 202 and obj2["request_id"] == rid, ("running-replay", st2, obj2)
with open(os.path.join(lc_dir, "state.json"), "w") as f:
    f.write("{corrupt")
st2, obj2 = h(req)
assert st2 == 202 and obj2["request_id"] == rid, ("unreadable-replay", st2, obj2)
# conservation: one receipt, one wake job (+ the planted blocker), one
# quota event, one interaction
assert job_files() == files_blocked, job_files()
assert counts() == qn1, counts()
# changed identity still conflicts under the mutex, not the busy gate
st3, obj3 = h(post_bytes(body_json(user="99")))
assert st3 == 409 and obj3["code"] == "conflict_identity", (st3, obj3)
# wrong guild stays 403 before any store touch (HTTP scope unchanged)
st4, obj4 = h(post_bytes(body_json(guild="11")))
assert st4 == 403 and obj4["code"] == "forbidden_guild", (st4, obj4)
# a genuinely NEW identity is still gated while lifecycle is unreadable
st5, obj5 = h(post_bytes(body_json(iid=snowflake(clock["epoch"] + 5),
                                   user="60")))
assert st5 == 409 and obj5["code"] == "state_unavailable", (st5, obj5)
# gate-slot precedence: NEW + stale + gate-refused -> the GATE wins
st6, obj6 = h(post_bytes(body_json(iid=snowflake(clock["epoch"] - 400),
                                   user="61")))
assert st6 == 409 and obj6["code"] == "state_unavailable", (st6, obj6)
state("active")
st6b, obj6b = h(post_bytes(body_json(iid=snowflake(clock["epoch"] - 400),
                                     user="61")))
assert st6b == 409 and obj6b["code"] == "refused_busy", (st6b, obj6b)
# NEW + stale + gate-pass -> freshness refuses exactly as before
state("idle")
jobs.update_job(blocker["id"], state="succeeded", finished_at=clock["epoch"],
                exit_code=0)
st7, obj7 = h(post_bytes(body_json(iid=snowflake(clock["epoch"] - 400),
                                   user="62")))
assert st7 == 409 and obj7["code"] == "stale_interaction", (st7, obj7)
# boot quarantine: NEW gated request -> gate wins; replay unaffected
state("active")
clock["boot"] = BOOT2
st8, obj8 = h(post_bytes(body_json(iid=snowflake(clock["epoch"] + 6),
                                   user="63")))
assert st8 == 409 and obj8["code"] == "refused_busy", (st8, obj8)
st8b, obj8b = h(req)
assert st8b == 202 and obj8b["request_id"] == rid, ("quarantine-replay", st8b, obj8b)
clock["boot"] = BOOT
# full quota: exact replay still discloses the original receipt
state("idle")
for k in range(4):
    dk = h(post_bytes(body_json(iid=snowflake(clock["epoch"] + 10 + k),
                                user=str(70 + k))))
    assert dk[0] == 202, dk
dq = h(post_bytes(body_json(iid=snowflake(clock["epoch"] + 15), user="75")))
assert dq[0] == 429 and dq[1]["code"] == "quota_aggregate", dq
state("active")
st9, obj9 = h(req)
assert st9 == 202 and obj9["request_id"] == rid, ("quota-replay", st9, obj9)
# NEW identity under full quota + idle gate-pass -> quota refusal stands
state("idle")
dqn = h(post_bytes(body_json(iid=snowflake(clock["epoch"] + 16), user="76")))
assert dqn[0] == 429 and dqn[1]["code"] == "quota_aggregate", dqn
# terminal replay: validated evidence -> 200 ready even under active
qn_full = counts()  # the quota section legitimately charged 4 coalesce joins
jid = intent(store, rid)["job_id"]
assert jid + ".json" in job_files(), job_files()
jobs.update_job(jid, state="succeeded", finished_at=clock["epoch"],
                exit_code=0, wake_result={"version": 1, "status": "ready",
                                          "code": "start_ready"})
state("active")
stT, objT = h(req)
assert stT == 200 and objT["status"] == "ready" \
    and objT["request_id"] == rid, ("terminal-replay", stT, objT)
# conservation still exact after the whole transition storm: no NEW job,
# quota event or interaction beyond the deliberate quota-section charges
assert job_files() == files_blocked, job_files()
assert counts() == qn_full, counts()
# concurrent identical publication through the REAL composition: one
# immutable job, one quota charge, one interaction, one receipt
state("idle")
store2 = mk_store(state="statec")
adm2 = wd.make_admission(store2, "discord",
                         disruptive=frozenset({"server_update"}))
h2 = lambda raw: wd.handle_request(cfg(), store2,
                                   *wd.parse_http_request(raw),
                                   admission=adm2)
req2 = post_bytes(body_json(iid=snowflake(clock["epoch"] + 20), user="80"))
results = []
barrier = threading.Barrier(2)
def racer():
    barrier.wait()
    results.append(h2(req2))
ts = [threading.Thread(target=racer) for _ in range(2)]
for t in ts: t.start()
for t in ts: t.join(15)
assert len(results) == 2, results
assert all(r[0] == 202 and r[1]["request_id"] == results[0][1]["request_id"]
           for r in results), results
c2 = store2._conn()
q2 = c2.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
n2 = c2.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
c2.close()
assert (q2, n2) == (1, 1), (q2, n2)
print("ok")')"
assert_eq "$out" "ok" "exact replay resolves before mutable NEW-admission gates (SOL-FINAL-01)"

# =========================================================================
# 10. Offline retire: guarded store primitive + CLI denial tiers.
# =========================================================================
reset
out="$(py '
store = mk_store()
d = store.admit(bot_label="discord", interaction_id=snowflake(clock["epoch"]),
                guild_id="10", user_id="20",
                interaction_epoch=clock["epoch"], generation=GEN,
                lifecycle_status="idle")
row = intent(store, d["receipt"])
# make it unknown: job vanished while reserved
jobs.job_path(row["job_id"]).unlink()
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?", (d["receipt"],))
c.commit(); c.close()
store.reconcile(d["receipt"])
def snapshot():
    r = intent(store, d["receipt"])
    cq = store._conn()
    q = cq.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
    n = cq.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
    cq.close()
    return (r["phase"], r["outstanding"], r["result_json"], q, n)
before = snapshot()
# unexpired + same boot -> refuse, zero mutation
try:
    store.retire_unknown(d["receipt"], expected_job_id=row["job_id"],
                         expected_fence=json.loads(row["fence_json"]))
    print("UNEXPIRED-RETIRED")
except ValueError:
    pass
assert snapshot() == before, "unexpired retire mutated state"
# wrong expected identity -> refuse (intent changed under the checker)
try:
    store.retire_unknown(d["receipt"], expected_job_id="f" * 32,
                         expected_fence=json.loads(row["fence_json"]))
    print("MISMATCH-RETIRED")
except ValueError:
    pass
assert snapshot() == before
try:
    store.retire_unknown(d["receipt"], expected_job_id=row["job_id"],
                         expected_fence={"wake_fence_version": 9})
    print("FENCE-MISMATCH-RETIRED")
except ValueError:
    pass
assert snapshot() == before
# clock unavailable -> refuse (never retire blind)
try:
    store2 = mk_store(state="state", boottime_fn=lambda: None)
    store2.retire_unknown(d["receipt"], expected_job_id=row["job_id"],
                          expected_fence=json.loads(row["fence_json"]))
    print("BLIND-RETIRED")
except (ValueError, TypeError):
    pass
assert snapshot() == before
# live publisher holds the receipt mutex -> lock timeout, zero mutation
import subprocess
holder = subprocess.Popen(
    ["python3", "-c",
     "import os,time,sys; sys.path.insert(0, os.environ[\x27PYTHONPATH\x27]);"
     "import palwarden_wake_store as ws;"
     "s = ws.WakeStore(os.path.join(os.environ[\x27WORK\x27], \x27state\x27));"
     "f = s.lock._acquire(); f.__enter__(); time.sleep(3); f.__exit__(None,None,None)"],
    env={**os.environ})
time.sleep(0.5)
try:
    store.retire_unknown(d["receipt"], expected_job_id=row["job_id"],
                         expected_fence=json.loads(row["fence_json"]))
    print("LOCK-BYPASSED")
except ws.WakeStoreError as e:
    assert e.code == "store_lock_timeout", e.code
holder.kill(); holder.wait()
assert snapshot() == before, "contended retire mutated state"
# expiry elapsed, same boot -> retires the SLOT ONLY
clock["boottime"] += 60 * 10**9
r = store.retire_unknown(d["receipt"], expected_job_id=row["job_id"],
                         expected_fence=json.loads(row["fence_json"]))
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
assert r["result"] == {"version": 1, "status": "unknown",
                       "code": "operator_reconciled"}, r
cq = store._conn()
q = cq.execute("SELECT COUNT(*) FROM quota_events").fetchone()[0]
n = cq.execute("SELECT COUNT(*) FROM interactions").fetchone()[0]
cq.close()
assert q == before[3] and n == before[4], "retire touched quota/history"
assert job_files() == [], "retire published a job"
# public poll stays honest after retirement
pub = store.public_receipt(d["receipt"])
assert pub == {"version": 1, "status": "unknown", "code": "operator_reconciled"}, pub
# boot change also qualifies even when unexpired (admit BEFORE the flip:
# a boot change quarantines NEW admissions). The live-intent probe uses a
# DIFFERENT bot label: while the d2 slot is outstanding, a same-bot admit
# COALESCES onto it instead of creating its own submitted intent.
d2 = store.admit(bot_label="discord", interaction_id=snowflake(clock["epoch"]+1),
                 guild_id="10", user_id="21", interaction_epoch=clock["epoch"],
                 generation=GEN, lifecycle_status="idle")
d3 = store.admit(bot_label="other", interaction_id=snowflake(clock["epoch"]+2),
                 guild_id="10", user_id="22", interaction_epoch=clock["epoch"],
                 generation=GEN, lifecycle_status="idle")
assert d3["outcome"] == "accepted" and d3["receipt"] != d2["receipt"], d3
row2 = intent(store, d2["receipt"])
jobs.job_path(row2["job_id"]).unlink()
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?", (d2["receipt"],))
c.commit(); c.close()
store.reconcile(d2["receipt"])
clock["boot"] = BOOT2
clock["boottime"] = 10**12
r2 = store.retire_unknown(d2["receipt"], expected_job_id=row2["job_id"],
                          expected_fence=json.loads(row2["fence_json"]))
assert r2["phase"] == "resolved" and r2["outstanding"] == 0, r2
# a live (submitted) intent refuses even with the boot changed
row3 = intent(store, d3["receipt"])
clock["boottime"] += 60 * 10**9
try:
    store.retire_unknown(d3["receipt"], expected_job_id=row3["job_id"],
                         expected_fence=json.loads(row3["fence_json"]))
    print("LIVE-RETIRED")
except ValueError:
    pass
r3 = intent(store, d3["receipt"])
assert r3["phase"] == "submitted" and r3["outstanding"] == 1, r3
print("ok")')"
assert_eq "$out" "ok" "retire rechecks immutably under the mutex and frees only the slot"

# --- retire_core precondition matrix (unit-simulated identity) --------------
reset
out="$(py '
store = mk_store()
d = store.admit(bot_label="discord", interaction_id=snowflake(clock["epoch"]),
                guild_id="10", user_id="20", interaction_epoch=clock["epoch"],
                generation=GEN, lifecycle_status="idle")
row = intent(store, d["receipt"])
jobs.job_path(row["job_id"]).unlink()
c = store._conn()
c.execute("UPDATE wake_intents SET phase=\x27reserved\x27 WHERE receipt=?", (d["receipt"],))
c.commit(); c.close()
store.reconcile(d["receipt"])
def fake_lc(status="idle", svc="stopped", busy=False):
    class Fd: pass
    def acquire():
        if busy: raise RuntimeError("busy")
        return Fd()
    return (acquire, lambda fd: None,
            lambda: {"status": status, "generation": GEN},
            lambda: svc)
def run(**kw):
    acquire, release, read_state, svc = fake_lc(**kw)
    return wd.retire_core(store, d["receipt"], is_root=True, acquire=acquire,
                          release=release, read_state=read_state,
                          service_state=svc,
                          clocks=lambda: (clock["epoch"], clock["boottime"],
                                          clock["boot"]))
# not root -> deny before ANY mutation
acquire, release, read_state, svc = fake_lc()
calls = []
rc, code = wd.retire_core(store, d["receipt"], is_root=False,
                          acquire=lambda: calls.append("acquire"),
                          release=lambda fd: None, read_state=read_state,
                          service_state=svc,
                          clocks=lambda: (clock["epoch"], clock["boottime"], clock["boot"]))
assert rc != 0 and code == "not_root", (rc, code)
assert calls == [], "non-root path touched the lifecycle lock"
r = intent(store, d["receipt"])
assert r["phase"] == "unknown" and r["outstanding"] == 1, r
# running service refuses
clock["boottime"] += 60 * 10**9
rc, code = run(svc="running"); assert rc != 0 and code == "service_not_stopped", (rc, code)
rc, code = run(svc="crash-backoff"); assert rc != 0 and code == "service_not_stopped", (rc, code)
rc, code = run(svc="unknown"); assert rc != 0 and code == "service_not_stopped", (rc, code)
rc, code = run(svc="no-supervisor"); assert rc != 0 and code == "service_not_stopped", (rc, code)
r = intent(store, d["receipt"]); assert r["phase"] == "unknown" and r["outstanding"] == 1
# lifecycle not idle refuses
rc, code = run(status="active"); assert rc != 0 and code == "lifecycle_not_idle", (rc, code)
rc, code = run(status="unsafe"); assert rc != 0 and code == "lifecycle_not_idle", (rc, code)
rc, code = run(status="unknown"); assert rc != 0 and code == "lifecycle_not_idle", (rc, code)
# busy lifecycle lock refuses without waiting
rc, code = run(busy=True); assert rc != 0 and code == "lifecycle_busy", (rc, code)
# unknown receipt refuses
rc, code2 = wd.retire_core(store, "ab" * 16, is_root=True,
                           acquire=fake_lc()[0], release=lambda fd: None,
                           read_state=fake_lc()[2], service_state=fake_lc()[3],
                           clocks=lambda: (clock["epoch"], clock["boottime"], clock["boot"]))
assert rc != 0 and code2 == "unknown_receipt", (rc, code2)
# happy path: idle + stopped + expired -> retires, lifecycle released
released = []
acquire, release, read_state, svc = fake_lc()
rc, code = wd.retire_core(store, d["receipt"], is_root=True, acquire=acquire,
                          release=lambda fd: released.append(1),
                          read_state=read_state, service_state=svc,
                          clocks=lambda: (clock["epoch"], clock["boottime"], clock["boot"]))
assert rc == 0 and code == "retired", (rc, code)
assert released == [1], "lifecycle ownership not released"
r = intent(store, d["receipt"])
assert r["phase"] == "resolved" and r["outstanding"] == 0, r
assert json.loads(r["result_json"])["code"] == "operator_reconciled", r
print("ok")')"
assert_eq "$out" "ok" "retire_core refuses every unsafe precondition before mutation"

# --- the REAL CLI denies as an unprivileged caller, before any mutation ----
reset
py '
store = mk_store()
d = store.admit(bot_label="discord", interaction_id=snowflake(clock["epoch"]),
                guild_id="10", user_id="20", interaction_epoch=clock["epoch"],
                generation=GEN, lifecycle_status="idle")
row = intent(store, d["receipt"])
print(d["receipt"], row["job_id"])' > "$WORK/r.txt"
RECEIPT="$(cut -d' ' -f1 "$WORK/r.txt")"
before_jobs="$(find "$WORK/jobs" -name '*.json' 2>/dev/null | wc -l)"
rc=0
daemon_env "$BIN" retire --receipt "$RECEIPT" --confirm \
  > "$WORK/retire.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass; else fail "unprivileged retire exited zero"; fi
assert_file_contains "$WORK/retire.log" "not_root"
after_jobs="$(find "$WORK/jobs" -name '*.json' 2>/dev/null | wc -l)"
assert_eq "$after_jobs" "$before_jobs" "unprivileged retire changed the queue"
out="$(py '
store = mk_store()
r = intent(store, os.environ["RECEIPT"])
assert r["phase"] == "submitted" and r["outstanding"] == 1, r
print("ok")')"
assert_eq "$out" "ok" "unprivileged retire left the intent untouched"
# missing --confirm is a usage error, never a mutation
rc=0
daemon_env "$BIN" retire --receipt "$RECEIPT" > "$WORK/retire2.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass; else fail "retire without --confirm exited zero"; fi
# unknown flags / missing receipt are usage errors
rc=0
daemon_env "$BIN" retire --receipt > /dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass; else fail "retire missing value exited zero"; fi
rc=0
daemon_env "$BIN" retire --receipt "$RECEIPT" --confirm --force \
  > /dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass; else fail "retire accepted an unknown flag"; fi

# =========================================================================
# 11. Result vocabulary: operator_reconciled is canonical in the shared
#     allowlist (S2-07) and the HTTP wrapper renders it truthfully.
# =========================================================================
out="$(py '
assert "operator_reconciled" in wake.WAKE_RESULT_STATUS_CODES["unknown"]
r = wake.build_result("unknown", "operator_reconciled")
assert wake.validate_result(r) is None
try:
    wake.build_result("ready", "operator_reconciled"); print("BAD-COMBO")
except wake.WakeResultError:
    pass
print("ok")')"
assert_eq "$out" "ok" "operator_reconciled is unknown-only in the shared allowlist"

assert_report
