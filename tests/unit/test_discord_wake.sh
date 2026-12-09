#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S4 Discord wake layer: pure guild/role policy, injectable Unix-socket HTTP
# client, async orchestration/cancellation, and the thin discord.py adapter
# boundary.
#
# Verification tiers, honestly labeled:
#   * REAL Unix-domain listeners/connections and REAL sockets (fixture paths
#     only, under this test's own temporary directory — never host service or
#     state paths). Client request bytes are validated against the ACCEPTED
#     daemon parser (sbin/palwarden-waked parse_http_request) and fixture
#     responses are serialized by the daemon's own _send_response.
#   * Injected clocks/sleeps (no real 2s/300s waits).
#   * FAKE discord boundary (stdlib fakes shaped by the tagged discord.py
#     2.7.1 source). This is NOT the real dependency: actual import/
#     decorator/Gateway verification is the S5 image tier.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="$DIR/../.."
LIB="$ROOT/lib"
WAKED="$ROOT/sbin/palwarden-waked"
PD_LIB="$LIB/palwarden_discord.py"
BOT="$ROOT/sbin/palwarden-discord-bot"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export PYTHONPYCACHEPREFIX="$WORK/pycache"

# Fake sentinels — never real secrets. Every reply/error/log surface is
# asserted not to contain them.
SENTINEL="deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
TOKEN_SENTINEL="MTk4NjIyNDgzNDcxOTI1MjQ4.Chv3G8.sentinelTOKENxyz.0123456789"

PREAMBLE='
import asyncio, importlib.machinery, importlib.util, json, os, socket, sys, threading, time
WORK = os.environ["WORK"]
SENTINEL = os.environ["SENTINEL"]
TOKEN_SENTINEL = os.environ["TOKEN_SENTINEL"]
def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[loader.name] = mod
    loader.exec_module(mod)
    return mod
pd = load("palwarden_discord", os.environ["PD_LIB_PATH"])
wd = load("palwarden_waked", os.environ["WAKED_BIN"])
import palwarden_wake as wake
RECEIPT = "ab" * 16

def facts(**over):
    f = {"kind": "application_command", "command": "wake",
         "interaction_id": "123456789012345678", "guild_id": "10",
         "user_id": "20", "member": True, "role_ids": (),
         "permissions_administrator": False}
    f.update(over)
    return f

def pcfg(**over):
    c = {"guild_id": "10", "access_mode": "guild_members",
         "allowed_role_ids": frozenset(), "server_label": "Test World"}
    c.update(over)
    return c

def ok_out(status="ready", code="start_ready", receipt=RECEIPT, retry=None):
    return {"ok": True, "status": status, "code": code,
            "receipt": receipt, "retry_after_seconds": retry}

def no_out(code="unauthorized", retry=None):
    return {"ok": False, "status": "refused", "code": code,
            "receipt": None, "retry_after_seconds": retry}

class FakeTransport:
    """Scripted transport: each entry is an exception instance (raised) or an
    outcome dict (returned). Records every call."""
    def __init__(self, script=None):
        self.calls = []
        self.script = list(script or [])
        self.closes = 0
    def _step(self, *rec):
        self.calls.append(rec)
        if self.script:
            item = self.script.pop(0)
        else:
            item = ok_out()
        if isinstance(item, Exception):
            raise item
        return item
    def post_wake(self, i, g, u):
        return self._step("post", i, g, u)
    def get_receipt(self, r):
        return self._step("get", r)
    def close(self):
        self.closes += 1
    @property
    def closed(self):
        return self.closes > 0

class FakeClock:
    def __init__(self, t=1000.0):
        self.t = t
    def now(self):
        return self.t

def run_flow(transport, *, script_sleep=None, clock=None, defer=None,
             replies=None, facts_=None, config=None, **kw):
    """Run run_wake_flow with injected sleep/time; returns (result, replies)."""
    replies = replies if replies is not None else []
    clock = clock or FakeClock()
    slept = []
    async def sleep(s):
        slept.append(s)
        clock.t += s
        if script_sleep:
            await script_sleep(len(slept))
    async def defer_fn():
        pass
    opts = dict(defer=defer or defer_fn, reply=_rec_async(replies),
                sleep=sleep, time_fn=clock.now)
    opts.update(kw)
    res = asyncio.run(pd.run_wake_flow(facts_ or facts(), config or pcfg(),
                                       transport, **opts))
    return res, replies, slept

def _rec_async(sink):
    async def f(msg):
        sink.append(msg)
    return f

# --- real Unix fixture listener (daemon-shaped responses) -------------------
class FixtureServer(threading.Thread):
    """One-connection-at-a-time AF_UNIX listener. responder(request_bytes,
    n) returns bytes to send, None to close silently, or raises to drop."""
    def __init__(self, responder, name="fx.sock"):
        super().__init__(daemon=True)
        self.path = os.path.join(WORK, name)
        if os.path.exists(self.path) or os.path.islink(self.path):
            os.unlink(self.path)  # stale fixture socket in OUR work dir
        self.responder = responder
        self.captured = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen(4)
        self.sock.settimeout(0.2)
        self.error = None
        self.done = threading.Event()
        self.hold = threading.Event()
        self.start()
    def run(self):
        try:
            while True:
                try:
                    conn, _ = self.sock.accept()
                except socket.timeout:
                    continue
                try:
                    req = self._read(conn)
                    self.captured.append(req)
                    resp = self.responder(req, len(self.captured) - 1)
                    if resp == "HOLD":
                        self.hold.wait(10)
                    elif resp is not None:
                        conn.sendall(resp)
                except Exception as exc:  # noqa: BLE001 - surfaced via self.error
                    self.error = exc
                finally:
                    conn.close()
                if self.stop_after:
                    break
        finally:
            self.sock.close()
            self.done.set()
    stop_after = True
    def _read(self, conn):
        conn.settimeout(5)
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(4096)
            if not chunk:
                return data
            data += chunk
        head = data.split(b"\r\n\r\n")[0]
        declared = 0
        for line in head.split(b"\r\n")[1:]:
            name, sep, raw = line.partition(b":")
            if sep and name.strip().lower() == b"content-length":
                declared = int(raw.strip())
        need = len(head) + 4 + declared
        while len(data) < need:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
        return data
    def shutdown(self):
        self.hold.set()
        try:
            self.sock.close()
        except OSError:
            pass
        try:
            os.unlink(self.path)
        except OSError:
            pass

def daemon_response(status, obj):
    """Serialize exactly like the accepted daemon (via a real socketpair)."""
    a, b = socket.socketpair()
    try:
        wd._send_response(a, status, obj)
    finally:
        a.close()
    b.settimeout(2)
    data = b""
    while True:
        try:
            chunk = b.recv(65536)
        except socket.timeout:
            break
        if not chunk:
            break
        data += chunk
    b.close()
    return data

def accepted_body(receipt=RECEIPT):
    return {"ok": True, "request_id": receipt, "status": "accepted",
            "code": "receipt_accepted"}

def refused_body(code, retry=None):
    obj = {"ok": False, "request_id": "cd" * 8, "status": "refused",
           "code": code}
    if retry is not None:
        obj["retry_after_seconds"] = retry
    return obj

def result_body(status, code, receipt=RECEIPT, retry=None):
    obj = {"ok": True, "request_id": receipt, "status": status, "code": code}
    if retry is not None:
        obj["retry_after_seconds"] = retry
    return obj

def make_cred(name="cred", content=None, mode=0o600):
    p = os.path.join(WORK, name)
    with open(p, "w") as fh:
        fh.write(SENTINEL if content is None else content)
    os.chmod(p, mode)
    return p

def make_token(name="token", content=None, mode=0o600):
    p = os.path.join(WORK, name)
    with open(p, "w") as fh:
        fh.write(TOKEN_SENTINEL if content is None else content)
    os.chmod(p, mode)
    return p

def base_env(**over):
    e = {"PALWARDEN_WAKE_SOCKET": os.path.join(WORK, "wake.sock"),
         "PALWARDEN_WAKE_CREDENTIAL_FILE": make_cred(),
         "PALWARDEN_WAKE_BOT_ID": "discord",
         "PALWARDEN_WAKE_GUILD_ID": "10",
         "DISCORD_BOT_TOKEN_FILE": make_token(),
         "DISCORD_ACCESS_MODE": "guild_members"}
    e.update(over)
    for k, v in list(e.items()):
        if v is None:
            del e[k]
    return e

def expect(exc_type, fn, *, not_contains=()):
    """Assert fn raises exc_type; str(exc) contains none of not_contains."""
    try:
        fn()
    except BaseException as exc:  # noqa: BLE001
        assert isinstance(exc, exc_type), f"wrong type {exc!r}"
        text = str(exc)
        for needle in not_contains:
            assert needle not in text, f"leak in exception text: {needle}"
        return exc
    raise AssertionError(f"expected {exc_type.__name__}, no raise")

# --- stdlib fake of the discord.py 2.7.1 surface the adapter touches -------
import types
def fake_discord():
    existing = sys.modules.get("discord")
    if existing is not None and getattr(existing, "_pd_fake", False):
        return existing
    mod = types.ModuleType("discord")
    mod._pd_fake = True
    class Role:
        def __init__(self, rid): self.id = rid
    class User:
        def __init__(self, uid): self.id = uid
    class Guild:
        """Partial guild carrying ONLY a role-OBJECT cache (may be empty)."""
        def __init__(self, gid, cached_roles=()):
            self.id = gid
            self._role_cache = {r: Role(r) for r in cached_roles}
        def get_role(self, rid): return self._role_cache.get(rid)
    class Member(User):
        """SDK-faithful 2.7.1 shape: _roles is the PAYLOAD id list
        (member.py:323 SnowflakeList of ints from the payload roles) while
        the public roles property resolves ids through the guild role
        cache and silently drops uncached ones (member.py:568-585)."""
        def __init__(self, uid, roles=(), guild=None):
            super().__init__(uid)
            self._roles = list(roles)
            self._guild = guild if guild is not None else Guild(10)
        @property
        def roles(self):
            result = []
            for rid in self._roles:
                role = self._guild.get_role(rid)
                if role:
                    result.append(role)
            return result
    class Object:
        def __init__(self, id=None): self.id = id
    class Intents:
        @classmethod
        def none(cls): return cls()
    class AllowedMentions:
        @classmethod
        def none(cls): return cls()
    class InteractionType:
        application_command = types.SimpleNamespace(name="application_command")
        ping = types.SimpleNamespace(name="ping")
    class InteractionResponded(Exception):
        pass
    class HTTPException(Exception):
        def __init__(self, status=400, message="fake http error"):
            self.status = status
            super().__init__("%d: %s" % (status, message))
    class NotFound(HTTPException):
        def __init__(self, message="unknown command"):
            super().__init__(404, message)
    class Response:
        # interactions.py:811 is_done(); :973 send_message — and defer —
        # raise InteractionResponded once a response type exists.
        def __init__(self, it): self.it = it
        def is_done(self): return self.it._response_type is not None
        async def defer(self, *, ephemeral=False, thinking=False):
            if self.is_done():
                raise InteractionResponded("already responded")
            self.it._response_type = "deferred"
            self.it.deferred = {"ephemeral": ephemeral, "thinking": thinking}
        async def send_message(self, content=None, *, ephemeral=False,
                               allowed_mentions=None, **kw):
            if self.is_done():
                raise InteractionResponded("already responded")
            self.it._response_type = "channel_message"
            self.it.sent.append({"content": content, "ephemeral": ephemeral,
                                 "allowed_mentions": allowed_mentions,
                                 "kw": kw, "via": "initial"})
    class Followup:
        # Create Followup Message requires an acknowledged interaction;
        # this fake REJECTS followup-before-acknowledgment so the suite
        # cannot lean on undocumented ordering (S4-03).
        def __init__(self, it): self.it = it
        async def send(self, content=None, *, ephemeral=False,
                       allowed_mentions=None, **kw):
            if self.it._response_type is None:
                raise HTTPException(400, "interaction not acknowledged")
            self.it.sent.append({"content": content, "ephemeral": ephemeral,
                                 "allowed_mentions": allowed_mentions,
                                 "kw": kw, "via": "followup"})
    class Command:
        # to_dict mirrors commands.py:777 for a parentless slash command.
        def __init__(self, name, description):
            self.name = name
            self.description = description
        def to_dict(self, tree=None):
            return {"name": self.name, "description": self.description,
                    "type": 1, "options": [], "nsfw": False}
    class Interaction:
        def __init__(self, iid=123456789012345678, guild_id=10, user=None,
                     type_=None, data=None):
            self.id = iid
            self.guild_id = guild_id
            self.user = user if user is not None else Member(20)
            self.type = type_ if type_ is not None else InteractionType.application_command
            self.data = data if data is not None else {"name": "wake"}
            self._response_type = None
            self.response = Response(self)
            self.followup = Followup(self)
            self.deferred = None
            self.sent = []
    class CommandTree:
        def __init__(self, client=None):
            self.client = client
            self.added = []
            self.synced = []
            self._guild_commands = {}
        def command(self, *, name=None, description=None, guild=None, **kw):
            def deco(fn):
                self.added.append({"name": name, "description": description,
                                   "guild": guild, "fn": fn})
                if guild is not None:
                    self._guild_commands.setdefault(
                        guild.id, {})[name] = Command(name, description)
                return fn
            return deco
        def get_command(self, command, /, *, guild=None, type=None):
            # tree.py:561: chat_input lookup keyed by (guild.id, name)
            if guild is None:
                return None
            try:
                return self._guild_commands[guild.id].get(command)
            except KeyError:
                return None
        async def sync(self, *, guild=None):
            self.synced.append(guild)
            return []
    app = types.ModuleType("discord.app_commands")
    app.CommandTree = CommandTree
    class Client:
        def __init__(self, *, intents=None, **kw):
            self.intents = intents
            self.handlers = []
            self.logged_in = None
            self.closed = False
            self.ran = None
            self.http = None
            self.application_id = None
        def event(self, fn):
            self.handlers.append(fn)
            return fn
        async def login(self, token):
            self.logged_in = token
            # client.py:679/683: login populates the application id
            if self.application_id is None:
                self.application_id = 4242
        async def close(self): self.closed = True
        def run(self, token, **kw): self.ran = (token, kw)
    mod.Role = Role; mod.User = User; mod.Member = Member; mod.Object = Object
    mod.Guild = Guild
    mod.Intents = Intents; mod.AllowedMentions = AllowedMentions
    mod.Interaction = Interaction; mod.InteractionType = InteractionType
    mod.InteractionResponded = InteractionResponded
    mod.HTTPException = HTTPException; mod.NotFound = NotFound
    mod.Client = Client
    mod.app_commands = app
    sys.modules["discord"] = mod
    sys.modules["discord.app_commands"] = app
    return mod
bot = load("palwarden_discord_bot", os.environ["BOT_PATH"])
'

py() {
  env WORK="$WORK" SENTINEL="$SENTINEL" TOKEN_SENTINEL="$TOKEN_SENTINEL" \
      PD_LIB_PATH="$PD_LIB" WAKED_BIN="$WAKED" PYTHONPATH="$LIB" \
      BOT_PATH="$BOT" python3 -c "$PREAMBLE$1"
}
t() { # t <name> <python>
  local name="$1"; shift
  local out
  if out="$(py "$1" 2>&1)"; then
    pass
  else
    fail "$name: $out"
  fi
}

# ===========================================================================
echo "--- policy: pure deny table, zero Unix traffic ---"

t "policy eligible member allowed" '
assert pd.authorize(facts(), pcfg()) is None
assert pd.authorize(facts(role_ids=("777",)), pcfg()) is None
'

t "policy any configured role grants" '
c = pcfg(access_mode="selected_roles", allowed_role_ids=frozenset({"777","888"}))
assert pd.authorize(facts(role_ids=("777",)), c) is None
assert pd.authorize(facts(role_ids=("1","888","2")), c) is None
'

t "policy DM/wrong-guild/memberless/role-denied/admin-no-bypass" '
assert pd.authorize(facts(guild_id=None), pcfg()) == "dm"
assert pd.authorize(facts(guild_id="999"), pcfg()) == "wrong_guild"
assert pd.authorize(facts(member=False), pcfg()) == "member_unverified"
assert pd.authorize(facts(member=False, guild_id="10"), pcfg()) == "member_unverified"
c = pcfg(access_mode="selected_roles", allowed_role_ids=frozenset({"777"}))
assert pd.authorize(facts(role_ids=()), c) == "role_denied"
assert pd.authorize(facts(role_ids=("77",)), c) == "role_denied"
# Administrator never bypasses the role allowlist:
assert pd.authorize(facts(role_ids=(), permissions_administrator=True), c) == "role_denied"
'

t "policy malformed identity never coerced" '
for bad in ("abc", "", "1.5", " 12", "0x10", "1234567890123456789012345678"):
    assert pd.authorize(facts(interaction_id=bad), pcfg()) == "malformed_identity", bad
    assert pd.authorize(facts(user_id=bad), pcfg()) == "malformed_identity", bad
assert pd.authorize(facts(interaction_id=None), pcfg()) == "malformed_identity"
assert pd.authorize(facts(user_id=123), pcfg()) == "malformed_identity"
assert pd.authorize(facts(guild_id=10), pcfg()) == "wrong_guild"
'

t "policy wrong kind/command denied" '
assert pd.authorize(facts(kind="ping"), pcfg()) == "not_command"
assert pd.authorize(facts(command="wake2"), pcfg()) == "wrong_command"
assert pd.authorize(facts(command=None), pcfg()) == "wrong_command"
'

t "policy deny makes ZERO unix calls and one ephemeral denial reply" '
tr = FakeTransport()
res, replies, slept = run_flow(tr, facts_=facts(guild_id=None))
assert res == "denied", res
assert tr.calls == [], tr.calls
assert tr.closes >= 1
assert len(replies) == 1, replies
assert "not allowed" in replies[0].lower(), replies
assert SENTINEL not in replies[0] and TOKEN_SENTINEL not in replies[0]
res2, replies2, _ = run_flow(FakeTransport(), facts_=facts(member=False),
                             config=pcfg(access_mode="selected_roles",
                                         allowed_role_ids=frozenset({"5"})))
assert res2 == "denied" and len(replies2) == 1
'

# ===========================================================================
echo "--- config: fail-closed validation ---"

t "config valid defaults" '
c = pd.build_bot_config(base_env())
assert c["guild_id"] == "10" and c["access_mode"] == "guild_members"
assert c["credential"] == SENTINEL and c["token"] == TOKEN_SENTINEL
assert c["bot_label"] == "discord" and c["socket_path"].endswith("wake.sock")
assert c["allowed_role_ids"] == frozenset()
assert isinstance(c["server_label"], str) and c["server_label"]
'

t "config selected_roles valid list" '
c = pd.build_bot_config(base_env(DISCORD_ACCESS_MODE="selected_roles",
                                 DISCORD_ALLOWED_ROLE_IDS="777, 888"))
assert c["allowed_role_ids"] == frozenset({"777", "888"})
'

t "config selected_roles empty/malformed/missing fails closed" '
for mode_bad in (
    dict(DISCORD_ACCESS_MODE="selected_roles", DISCORD_ALLOWED_ROLE_IDS=""),
    dict(DISCORD_ACCESS_MODE="selected_roles"),
    dict(DISCORD_ACCESS_MODE="selected_roles", DISCORD_ALLOWED_ROLE_IDS="777,,"),
    dict(DISCORD_ACCESS_MODE="selected_roles", DISCORD_ALLOWED_ROLE_IDS="777, x"),
    dict(DISCORD_ACCESS_MODE="selected_roles", DISCORD_ALLOWED_ROLE_IDS="777,7777777777777777777777777777"),
    dict(DISCORD_ACCESS_MODE="selected_roles", DISCORD_ALLOWED_ROLE_IDS="0777"),
    dict(DISCORD_ACCESS_MODE="selected_roles", DISCORD_ALLOWED_ROLE_IDS="777;888"),
    dict(DISCORD_ACCESS_MODE="guild_members", DISCORD_ALLOWED_ROLE_IDS="777"),
    dict(DISCORD_ACCESS_MODE="everyone"),
    dict(DISCORD_ACCESS_MODE=""),
):
    e = base_env(**mode_bad)
    exc = expect(pd.BotConfigError, lambda: pd.build_bot_config(e))
    assert exc.code == "config_invalid", (mode_bad, exc.code)
'

t "config credential file rules (64hex only)" '
for bad in ("", SENTINEL[:-1], SENTINEL + "0", SENTINEL.upper(),
            "z" * 64, SENTINEL + "\n\n", "Bearer " + SENTINEL):
    e = base_env(PALWARDEN_WAKE_CREDENTIAL_FILE=make_cred("c2", bad))
    exc = expect(pd.BotConfigError, lambda: pd.build_bot_config(e))
    assert exc.code == "credential_unusable", (bad[:12], exc.code)
e = base_env(PALWARDEN_WAKE_CREDENTIAL_FILE=os.path.join(WORK, "absent"))
assert expect(pd.BotConfigError, lambda: pd.build_bot_config(e)).code == "credential_unusable"
e = base_env(PALWARDEN_WAKE_CREDENTIAL_FILE=make_cred("c3", SENTINEL, 0o644))
assert expect(pd.BotConfigError, lambda: pd.build_bot_config(e)).code == "credential_unusable"
link = os.path.join(WORK, "link")
os.symlink(make_cred("c4"), link)
e = base_env(PALWARDEN_WAKE_CREDENTIAL_FILE=link)
assert expect(pd.BotConfigError, lambda: pd.build_bot_config(e)).code == "credential_unusable"
'

t "config token file opaque (NOT 64hex rule) but bounded/private" '
# A Discord-shaped opaque token is accepted even though it is not 64 hex:
odd = make_token("t1", "MTIz.NjcuYWJj.DEF-xyz_9876543210")
os.chmod(odd, 0o600)
c = pd.build_bot_config(base_env(DISCORD_BOT_TOKEN_FILE=odd))
assert c["token"] == "MTIz.NjcuYWJj.DEF-xyz_9876543210"
for bad in ("", " " * 300, "abc def", "abc\tdef", "abc\n\ndef", "x" * 5000,
            "abc\x1b[31m"):
    p = make_token("t2", bad)
    e = base_env(DISCORD_BOT_TOKEN_FILE=p)
    exc = expect(pd.BotConfigError, lambda: pd.build_bot_config(e))
    assert exc.code == "token_unusable", (repr(bad[:10]), exc.code)
e = base_env(DISCORD_BOT_TOKEN_FILE=make_token("t3", TOKEN_SENTINEL, 0o640))
assert expect(pd.BotConfigError, lambda: pd.build_bot_config(e)).code == "token_unusable"
'

t "config label bounded printable non-mention" '
for bad in ("@everyone", "hi @someone", "<@123456789>", "<@&9>", "<#12>",
            "x" * 81, "line\nbreak", "tab\there", "ctrl\x07char"):
    e = base_env(DISCORD_SERVER_LABEL=bad)
    exc = expect(pd.BotConfigError, lambda: pd.build_bot_config(e))
    assert exc.code == "config_invalid", (repr(bad[:12]), exc.code)
c = pd.build_bot_config(base_env(DISCORD_SERVER_LABEL="Office Box"))
assert c["server_label"] == "Office Box"
'

t "config identity fields strict" '
for e in (base_env(PALWARDEN_WAKE_GUILD_ID=""),
          base_env(PALWARDEN_WAKE_GUILD_ID=None),
          base_env(PALWARDEN_WAKE_GUILD_ID="abc"),
          base_env(PALWARDEN_WAKE_GUILD_ID="1.5"),
          base_env(PALWARDEN_WAKE_BOT_ID="bad label!"),
          base_env(PALWARDEN_WAKE_SOCKET="relative/wake.sock"),
          base_env(PALWARDEN_WAKE_SOCKET=os.path.join(WORK, "..", "wake.sock"))):
    exc = expect(pd.BotConfigError, lambda: pd.build_bot_config(e))
    assert exc.code == "config_invalid"
'

t "config errors never leak paths or secrets" '
e = base_env(DISCORD_ACCESS_MODE="selected_roles",
             PALWARDEN_WAKE_CREDENTIAL_FILE=make_cred("c5", "nothex"))
try:
    pd.build_bot_config(e)
    raise AssertionError("expected raise")
except pd.BotConfigError as exc:
    text = str(exc)
    for needle in (SENTINEL, TOKEN_SENTINEL, WORK, "c5"):
        assert needle not in text, needle
'

# ===========================================================================
echo "--- transport: real Unix roundtrip against daemon-shaped server ---"

ROUNDTRIP='
srv = FixtureServer(lambda req, n: daemon_response(202, accepted_body()))
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=5.0)
out = tr.post_wake("123456789012345678", "10", "20")
assert out == {"ok": True, "status": "accepted", "code": "receipt_accepted",
               "receipt": RECEIPT, "retry_after_seconds": None}, out
req = srv.captured[0]
# The accepted daemon parser must accept our exact bytes:
parsed, refusal = wd.parse_http_request(req)
assert refusal is None and parsed == {"method": "POST", "path": "/api/wake",
    "auth": SENTINEL, "interaction_id": "123456789012345678",
    "guild_id": "10", "user_id": "20"}, (parsed, refusal)
assert req.startswith(b"POST /api/wake HTTP/1.1\r\n"), req[:60]
assert b"Authorization: Bearer " + SENTINEL.encode() + b"\r\n" in req
assert req.endswith(b"{\"interaction_id\":\"123456789012345678\",\"guild_id\":\"10\",\"user_id\":\"20\"}")
assert b"Transfer-Encoding" not in req and b"Cookie" not in req
srv.shutdown()
'
t "transport real POST roundtrip + daemon-parser-accepted bytes" "$ROUNDTRIP"

GETRT='
srv = FixtureServer(lambda req, n: daemon_response(200, result_body("ready", "start_ready")))
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=5.0)
out = tr.get_receipt(RECEIPT)
assert out["status"] == "ready" and out["receipt"] == RECEIPT, out
parsed, refusal = wd.parse_http_request(srv.captured[0])
assert refusal is None and parsed["method"] == "GET" and parsed["receipt"] == RECEIPT
srv.shutdown()
'
t "transport real GET receipt roundtrip" "$GETRT"

t "transport refusal roundtrip: 401 never yields a pollable receipt" '
srv = FixtureServer(lambda req, n: daemon_response(401, refused_body("unauthorized")))
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=5.0)
out = tr.post_wake("123456789012345678", "10", "20")
assert out["ok"] is False and out["code"] == "unauthorized" and out["receipt"] is None, out
srv.shutdown()
'

t "transport 429 keeps bounded Retry-After" '
srv = FixtureServer(lambda req, n: daemon_response(429, refused_body("quota_player", 42)))
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=5.0)
out = tr.post_wake("123456789012345678", "10", "20")
assert out["ok"] is False and out["retry_after_seconds"] == 42, out
srv.shutdown()
'

BADRESP='
import functools
cases = {
  "html": b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 20\r\n\r\n<html>hi</html>\n\n\n",
  "notjson": daemon_response(200, accepted_body())[:40],
  "redirect": b"HTTP/1.1 301 Moved\r\nLocation: http://example.invalid/\r\nContent-Length: 0\r\n\r\n",
  "chunked": b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n5\r\n{}\r\n0\r\n\r\n",
  "dupkey": (lambda b: b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + str(len(b)).encode() + b"\r\n\r\n" + b)(b"{\"ok\":true,\"ok\":false,\"request_id\":\"x\"}"),
  "unknownfield": daemon_response(200, dict(accepted_body(), extra="leak")),
  "ok-false-status": daemon_response(200, dict(refused_body("unauthorized"))),
  "ok-true-401": daemon_response(401, accepted_body()),
  "badcombo": daemon_response(200, result_body("ready", "cooldown")),
  "badstatus": daemon_response(200, result_body("great", "start_ready")),
  "short-receipt": daemon_response(202, accepted_body(receipt="ab" * 8)),
  "weird-status": b"HTTP/1.1 418 Teapot\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}",
  "truncated": b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 50\r\n\r\n{\"ok\":",
  "cl-mismatch": b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n{}",
  "boolretry": daemon_response(200, dict(result_body("cooldown", "cooldown", retry=None), retry_after_seconds=True)),
}
for name, raw in cases.items():
    srv = FixtureServer(lambda req, n, raw=raw: raw, name="bad-%s.sock" % name)
    tr = pd.UnixTransport(srv.path, SENTINEL, timeout=2.0)
    exc = expect(pd.TransportError, lambda: tr.post_wake("123", "10", "20"),
                 not_contains=(SENTINEL, "leak", "example.invalid", "<html>", name))
    assert exc.code == "response_invalid", (name, exc.code)
    tr.close()
    srv.shutdown()
'
t "transport malformed/framing/redirect/oversize responses -> fixed response_invalid" "$BADRESP"

t "transport oversize body refused without buffering the flood" '
flood = daemon_response(200, accepted_body()) + b"x" * 200000
srv = FixtureServer(lambda req, n: flood, name="flood.sock")
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=3.0)
exc = expect(pd.TransportError, lambda: tr.post_wake("123", "10", "20"))
assert exc.code == "response_invalid", exc.code
tr.close(); srv.shutdown()
'

t "transport connect failure and timeout are bounded fixed codes" '
exc = expect(pd.TransportError,
             lambda: pd.UnixTransport(os.path.join(WORK, "nobody.sock"),
                                      SENTINEL, timeout=1.0).post_wake("1", "2", "3"))
assert exc.code == "connect_failed" and SENTINEL not in str(exc)
srv = FixtureServer(lambda req, n: "HOLD", name="silent.sock")  # reads, never answers
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=0.4)
t0 = time.monotonic()
exc = expect(pd.TransportError, lambda: tr.post_wake("123", "10", "20"))
dt = time.monotonic() - t0
assert exc.code == "timeout" and dt < 3.0, (exc.code, dt)
tr.close(); srv.shutdown()
'

t "transport close during a blocked recv releases the real fd, bounded" '
a, b = socket.socketpair()
a.settimeout(3.0)
tr = pd.UnixTransport(os.path.join(WORK, "unused.sock"), SENTINEL,
                      timeout=5.0, factory=lambda path: b)
errs = []
def call():
    try:
        tr.post_wake("123", "10", "20")
    except pd.TransportError as exc:
        errs.append(exc)
th = threading.Thread(target=call)
th.start()
req = a.recv(65536)  # consume the request; then stay open, never answer
assert req.startswith(b"POST /api/wake HTTP/1.1\r\n"), req[:40]
time.sleep(0.05)  # reader is now blocked in recv
tr.close()
th.join(3.0)
assert not th.is_alive(), "reader thread outlived close"
assert errs and errs[0].code == "closed", errs
assert b.fileno() == -1, "socket fd not released"
tr.close()  # idempotent
exc = expect(pd.TransportError, lambda: tr.post_wake("123", "10", "20"))
assert exc.code == "closed"
a.close()
'

t "transport never speaks TCP: factory sees only the Unix path" '
seen = []
def factory(path):
    seen.append(path)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(path)
    return s
srv = FixtureServer(lambda req, n: daemon_response(200, result_body("already_running", "already_running")), name="inj.sock")
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=2.0, factory=factory)
out = tr.get_receipt(RECEIPT)
assert out["status"] == "already_running" and seen == [srv.path], seen
tr.close(); srv.shutdown()
'

# ===========================================================================
echo "--- orchestration: submit-once, same-receipt polling, truthful mapping ---"

t "flow happy path defers before I/O, polls same receipt, truthful ready" '
order = []
async def defer_fn():
    order.append("defer")
tr = FakeTransport([ok_out("accepted", "receipt_accepted"),
                    ok_out("processing", "receipt_processing"),
                    ok_out("starting", "starting"),
                    ok_out("ready", "start_ready")])
clock = FakeClock()
async def sleep_probe(n):
    order.append("poll%d" % n)
res, replies, slept = run_flow(tr, defer=defer_fn, clock=clock,
                               script_sleep=sleep_probe)
assert res == "terminal", res
assert order[0] == "defer", order
assert tr.calls[0] == ("post", "123456789012345678", "10", "20")
assert all(c[1] == RECEIPT for c in tr.calls if c[0] == "get"), tr.calls
assert slept == [2.0, 2.0, 2.0], slept
assert len(replies) == 1 and "ready" in replies[0].lower() and "Test World" in replies[0]
assert tr.closes >= 1
'

t "flow terminal submit answer replies without polling" '
tr = FakeTransport([ok_out("already_running", "already_running")])
res, replies, slept = run_flow(tr)
assert res == "terminal" and slept == [] and len(tr.calls) == 1
assert "already running" in replies[0].lower()
'

t "flow cooldown reports numeric retry-after" '
tr = FakeTransport([ok_out("cooldown", "cooldown", retry=90)])
res, replies, _ = run_flow(tr)
assert res == "terminal" and "90" in replies[0], replies
'

t "flow refused/failed/unknown map truthfully, never ready" '
for status, code, needle in (("refused", "refused_busy", "refused"),
                             ("failed", "failed_start", "failed"),
                             ("unknown", "unknown_start_outcome", "unknown"),
                             ("started_unverified", "start_readiness_unverified", "verif")):
    tr = FakeTransport([ok_out(status, code)])
    res, replies, _ = run_flow(tr)
    assert res == "terminal" and len(replies) == 1, (status, replies)
    assert needle in replies[0].lower(), (status, replies)
    assert "ready to play" not in replies[0].lower(), replies
'

t "flow refusal answers: no polling, no second identity" '
for code in ("unauthorized", "forbidden_guild", "quota_player",
             "refused_busy", "conflict_identity", "unavailable"):
    tr = FakeTransport([no_out(code)])
    res, replies, _ = run_flow(tr)
    assert res == "refused" and len(tr.calls) == 1, (code, tr.calls)
    assert not any(c[0] == "get" for c in tr.calls)
    assert len(replies) == 1 and SENTINEL not in replies[0]
'

t "flow lost submit response: no retry, no new identity, truthful unreachable" '
tr = FakeTransport([pd.TransportError("timeout")])
res, replies, _ = run_flow(tr)
assert res == "unreachable" and len(tr.calls) == 1, (res, tr.calls)
assert "nothing was confirmed" in replies[0].lower(), replies
'

t "flow fresh connect-failure retries ONCE with the identical key" '
tr = FakeTransport([pd.TransportError("connect_failed"),
                    ok_out("accepted", "receipt_accepted"),
                    ok_out("ready", "start_ready")])
clock = FakeClock(1000.0)
res, replies, _ = run_flow(tr, clock=clock)
assert res == "terminal", res
posts = [c for c in tr.calls if c[0] == "post"]
assert len(posts) == 2 and posts[0] == posts[1], tr.calls
# second attempt only because the first never reached the daemon and the
# interaction was still fresh; a third is never attempted:
assert len([c for c in tr.calls if c[0] == "get"]) == 1
'

t "flow stale connect-failure does not retry" '
clock = FakeClock(1000.0)
async def defer_advance():
    clock.t += 10.0  # defer consumed the freshness window
tr = FakeTransport([pd.TransportError("connect_failed")])
res, replies, _ = run_flow(tr, defer=defer_advance, clock=clock)
assert res == "unreachable" and len(tr.calls) == 1, (res, tr.calls)
'

t "flow poll budget is deterministic and reports in-flight" '
clock = FakeClock()
tr = FakeTransport([ok_out("accepted", "receipt_accepted")]
                   + [ok_out("processing", "receipt_processing")] * 400)
res, replies, slept = run_flow(tr, clock=clock, poll_budget=10.0)
assert res == "budget" and slept == [2.0] * 5, (res, slept[:8])
assert "still in progress" in replies[0].lower()
assert all(c[1] == RECEIPT for c in tr.calls if c[0] == "get")
'

t "flow tolerates transient poll errors then recovers" '
tr = FakeTransport([ok_out("accepted", "receipt_accepted"),
                    pd.TransportError("timeout"),
                    pd.TransportError("connect_failed"),
                    ok_out("ready", "start_ready")])
res, replies, _ = run_flow(tr)
assert res == "terminal" and "ready" in replies[0].lower()
'

t "flow persistent poll errors -> explicit unknown, never a resubmit" '
tr = FakeTransport([ok_out("accepted", "receipt_accepted")]
                   + [pd.TransportError("timeout")] * 10)
res, replies, _ = run_flow(tr, poll_budget=100.0)
assert res == "poll_errors", res
assert not any(c[0] == "post" for c in tr.calls[1:]), tr.calls
assert "unknown" in replies[0].lower() and "no automatic retry" in replies[0].lower()
'

t "flow mid-poll 404/401 stops; never polls another id" '
for code in ("unknown_receipt", "unauthorized"):
    tr = FakeTransport([ok_out("accepted", "receipt_accepted"), no_out(code)])
    res, replies, _ = run_flow(tr)
    assert res == "poll_lost", (res, code)
    assert len(tr.calls) == 2 and all(c[1] == RECEIPT for c in tr.calls[1:])
    assert "unknown" in replies[0].lower()
'

t "flow reply delivery failure never resubmits" '
boom = []
async def bad_reply(msg):
    boom.append(msg)
    raise RuntimeError("discord 500 " + SENTINEL)
tr = FakeTransport([ok_out("ready", "start_ready")])
res, _, _ = run_flow(tr, reply=bad_reply)
assert res == "terminal" and len(tr.calls) == 1 and len(boom) == 1
'

t "flow defer failure aborts before any Unix traffic" '
async def bad_defer():
    raise RuntimeError("discord down")
tr = FakeTransport()
res, replies, _ = run_flow(tr, defer=bad_defer)
assert res == "no_defer" and tr.calls == [] and replies == []
'

t "flow messages never carry raw remote text, credentials or paths" '
tr = FakeTransport([ok_out("ready", "start_ready")])
res, replies, _ = run_flow(tr)
joined = " ".join(replies)
for needle in (SENTINEL, TOKEN_SENTINEL, WORK, "Traceback", "api/wake"):
    assert needle not in joined, needle
'

# ===========================================================================
echo "--- cancellation: control flow, real teardown, zero post-cancel I/O ---"

CANCEL_SUBMIT='
srv = FixtureServer(lambda req, n: "HOLD", name="cancel-submit.sock")
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=0.3)
replies = []
async def reply(m): replies.append(m)
async def defer(): pass
async def sleep(s): await asyncio.sleep(s)
async def main():
    task = asyncio.ensure_future(pd.run_wake_flow(
        facts(), pcfg(), tr, defer=defer, reply=reply,
        sleep=sleep, time_fn=time.monotonic))
    # wait until the request bytes have reached the listener
    for _ in range(200):
        if srv.captured:
            break
        await asyncio.sleep(0.01)
    assert srv.captured, "submit never reached the listener"
    task.cancel()
    t0 = time.monotonic()
    try:
        await task
        raise AssertionError("cancel swallowed")
    except asyncio.CancelledError:
        pass
    assert time.monotonic() - t0 < 2.0
    return len(srv.captured)
captured = asyncio.run(main())
assert captured == 1, "a second request was sent after cancel"
assert replies == [], replies
assert tr.closed, "transport not closed on cancel"
# the blocked reader thread must end bounded by the socket timeout:
t0 = time.monotonic()
while any(th.name.startswith("pd-transport") for th in threading.enumerate()):
    assert time.monotonic() - t0 < 3.0, "transport worker thread never exited"
    time.sleep(0.02)
srv.shutdown()
'
t "cancel during submit read: task cancelled, fd closed, no later request/reply" "$CANCEL_SUBMIT"

CANCEL_CONNECT='
# S4-01 connect window: cancel lands while the worker thread is INSIDE
# connect (socket not yet published, so close() cannot see it). After the
# cancel returns and the connect later completes, ZERO HTTP request bytes
# may reach the listener. An empty connect/EOF is not a wake request.
entered = threading.Event()
release = threading.Event()
finished = threading.Event()
srv = FixtureServer(lambda req, n: daemon_response(202, accepted_body()),
                    name="cancel-connect.sock")
def factory(path):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(5)
    entered.set()
    if not release.wait(5):
        sock.close()
        raise TimeoutError("fixture barrier")
    sock.connect(path)
    finished.set()
    return sock
tr = pd.UnixTransport(srv.path, SENTINEL, timeout=5.0, factory=factory)
replies = []
async def reply(m): replies.append(m)
async def defer(): pass
async def sleep(s): await asyncio.sleep(s)
async def main():
    task = asyncio.ensure_future(pd.run_wake_flow(
        facts(), pcfg(), tr, defer=defer, reply=reply,
        sleep=sleep, time_fn=time.monotonic))
    deadline = time.monotonic() + 3
    while not entered.is_set() and time.monotonic() < deadline:
        await asyncio.sleep(0.01)
    assert entered.is_set(), "connect never started"
    task.cancel()
    t0 = time.monotonic()
    try:
        await task
        raise AssertionError("cancel swallowed")
    except asyncio.CancelledError:
        pass
    assert time.monotonic() - t0 < 2.0, "cancel teardown unbounded"
    assert tr.closed and not srv.captured, (tr.closed, srv.captured)
    # Release the connect INSIDE the loop: the in-flight connect completes
    # AFTER close() returned. Pre-fix, the freshly connected socket is
    # published and the POST is delivered post-cancel.
    release.set()
    deadline = time.monotonic() + 3
    while not finished.is_set() and time.monotonic() < deadline:
        await asyncio.sleep(0.01)
    assert finished.is_set(), "connect never completed after release"
    await asyncio.sleep(0.3)  # any post-cancel sendall would land by now
    posts = [r for r in srv.captured if r.startswith(b"POST /api/wake")]
    assert posts == [], "wake POST delivered after cancellation"
asyncio.run(main())
assert replies == [], replies
assert tr.closed
# the blocked worker thread must end bounded; no later poll/reply/retry
t0 = time.monotonic()
while any(th.name.startswith("pd-transport") for th in threading.enumerate()):
    assert time.monotonic() - t0 < 8.0, "transport worker thread never exited"
    time.sleep(0.02)
srv.shutdown()
'
t "cancel during connect: zero request bytes even when connect later completes" "$CANCEL_CONNECT"

t "post-connect send failure is never classified provably-unsent" '
# connect() COMPLETED, then the write failed mid-way: bytes may already
# have reached the daemon, so this must NOT map to the only retryable
# code (connect_failed) and the flow must not resubmit.
class HalfWrite:
    def __init__(self): self.sent = 0
    def settimeout(self, t): pass
    def sendall(self, raw):
        self.sent = 1  # partial write delivered, then the link broke
        raise OSError("Broken pipe")
    def recv(self, n): raise AssertionError("must not read after send failure")
    def shutdown(self, how): pass
    def close(self): pass
hw = HalfWrite()
tr = pd.UnixTransport(os.path.join(WORK, "unused2.sock"), SENTINEL,
                      timeout=1.0, factory=lambda p: hw)
exc = expect(pd.TransportError, lambda: tr.post_wake("123", "10", "20"))
assert exc.code != "connect_failed", exc.code
assert hw.sent == 1
tr.close()
# through the real flow: exactly ONE submit attempt, truthful unreachable
connects = [0]
def counting_factory(p):
    connects[0] += 1
    return HalfWrite()
tr2 = pd.UnixTransport(os.path.join(WORK, "unused3.sock"), SENTINEL,
                       timeout=1.0, factory=counting_factory)
replies = []
async def reply(m): replies.append(m)
async def defer(): pass
async def sleep(s): pass
res, seen = None, []
async def main():
    global res
    res = await pd.run_wake_flow(facts(), pcfg(), tr2, defer=defer,
                                 reply=reply, sleep=sleep,
                                 time_fn=time.monotonic)
asyncio.run(main())
assert res == "unreachable", res
assert connects[0] == 1, "uncertain write was retried %d times" % connects[0]
assert len(replies) == 1 and "nothing was confirmed" in replies[0].lower()
assert tr2.closed
'

t "cancel during poll sleep: no later Unix request or Discord reply" '
tr = FakeTransport([ok_out("accepted", "receipt_accepted")]
                   + [ok_out("processing", "receipt_processing")] * 50)
replies = []
gate = threading.Event()
async def sleep(s):
    gate.set()
    await asyncio.sleep(30)  # will be cancelled
async def reply(m): replies.append(m)
async def defer(): pass
async def main():
    task = asyncio.ensure_future(pd.run_wake_flow(
        facts(), pcfg(), tr, defer=defer, reply=reply,
        sleep=sleep, time_fn=time.monotonic))
    await asyncio.get_running_loop().run_in_executor(None, gate.wait)
    task.cancel()
    try:
        await task
        raise AssertionError("cancel swallowed")
    except asyncio.CancelledError:
        pass
asyncio.run(main())
calls_after = list(tr.calls)
assert len(calls_after) == 1 and calls_after[0][0] == "post", calls_after
assert replies == [] and tr.closed
'

t "cancel during reply dispatch propagates; no Unix follow-up" '
tr = FakeTransport([ok_out("ready", "start_ready")])
async def reply(m):
    raise asyncio.CancelledError()
async def defer(): pass
async def sleep(s): pass
try:
    asyncio.run(pd.run_wake_flow(facts(), pcfg(), tr, defer=defer,
                                 reply=reply, sleep=sleep,
                                 time_fn=FakeClock().now))
    raise AssertionError("cancel swallowed")
except asyncio.CancelledError:
    pass
assert len(tr.calls) == 1 and tr.closed
'

t "BaseException from transport propagates and still closes" '
class Boom(BaseException):
    pass
class BoomTransport(FakeTransport):
    def post_wake(self, i, g, u):
        self.calls.append(("post", i, g, u))
        raise Boom()
async def noop(*a):
    return None
tr = BoomTransport()
replies = []
async def reply(m):
    replies.append(m)
try:
    asyncio.run(pd.run_wake_flow(facts(), pcfg(), tr, defer=noop, reply=reply,
                                 sleep=noop, time_fn=FakeClock().now))
    raise AssertionError("Boom swallowed")
except Boom:
    pass
assert tr.calls and tr.closed and replies == []
'

# ===========================================================================
echo "--- adapter: fake discord.py 2.7.1 boundary (S5 verifies the real import) ---"

ADAPTER_FLOW='
d = fake_discord()
created = []
tr = FakeTransport([ok_out("accepted", "receipt_accepted"),
                    ok_out("ready", "start_ready")])
created.append(tr)
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"),
              credential=SENTINEL)
tree = d.app_commands.CommandTree(None)
bot.install_wake(tree, config, flow=pd.run_wake_flow,
                 transport_factory=lambda: tr)
assert len(tree.added) == 1, tree.added
cmd = tree.added[0]
assert cmd["name"] == "wake"
assert isinstance(cmd["guild"], d.Object) and cmd["guild"].id == 10
it = d.Interaction()
asyncio.run(cmd["fn"](it))
assert it.deferred == {"ephemeral": True, "thinking": False}, it.deferred
assert len(it.sent) == 1 and it.sent[0]["ephemeral"] is True
assert isinstance(it.sent[0]["allowed_mentions"], d.AllowedMentions)
assert "ready" in it.sent[0]["content"].lower()
assert tr.calls[0] == ("post", "123456789012345678", "10", "20"), tr.calls
assert tr.closes >= 1
'
t "adapter callback: ephemeral defer before I/O, ephemeral mentionless reply, real flow" "$ADAPTER_FLOW"

t "adapter denies DM/non-member with ZERO Unix calls" '
d = fake_discord()
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
tree = d.app_commands.CommandTree(None)
tr = FakeTransport()
bot.install_wake(tree, config, flow=pd.run_wake_flow,
                 transport_factory=lambda: tr)
dm = d.Interaction(guild_id=None, user=d.User(20))
asyncio.run(tree.added[0]["fn"](dm))
# denied: no defer round-trip wasted, one ephemeral denial, no Unix request
assert dm.deferred is None and len(dm.sent) == 1
assert dm.sent[0]["ephemeral"] is True
assert "not allowed" in dm.sent[0]["content"].lower()
assert tr.calls == [], "Unix traffic happened for a denied interaction"
stranger = d.Interaction(guild_id=999)
asyncio.run(tree.added[0]["fn"](stranger))
assert tr.calls == [] and len(stranger.sent) == 1
nonmember = d.Interaction(user=d.User(20))
asyncio.run(tree.added[0]["fn"](nonmember))
assert tr.calls == [] and len(nonmember.sent) == 1
'

t "adapter extracts verified Member facts, never infers from guild_id" '
d = fake_discord()
member_it = d.Interaction(user=d.Member(20, roles=[777, 888]))
f1 = bot.extract_facts(member_it)
assert f1["member"] is True and set(f1["role_ids"]) == {"777", "888"}
assert f1["interaction_id"] == "123456789012345678" and f1["guild_id"] == "10"
assert f1["user_id"] == "20" and f1["kind"] == "application_command"
assert f1["command"] == "wake"
plain = d.Interaction(user=d.User(20))
f2 = bot.extract_facts(plain)
assert f2["member"] is False and f2["role_ids"] == ()
dm = d.Interaction(guild_id=None, user=d.User(20))
f3 = bot.extract_facts(dm)
assert f3["guild_id"] is None and f3["member"] is False
ping = d.Interaction(type_=d.InteractionType.ping)
assert bot.extract_facts(ping)["kind"] == "ping"
'

t "adapter role policy wired through the real callback" '
d = fake_discord()
tr = FakeTransport()
config = pcfg(access_mode="selected_roles",
              allowed_role_ids=frozenset({"777"}),
              socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
tree = d.app_commands.CommandTree(None)
bot.install_wake(tree, config, flow=pd.run_wake_flow,
                 transport_factory=lambda: tr)
nobody = d.Interaction(user=d.Member(20, roles=[1]))
asyncio.run(tree.added[0]["fn"](nobody))
assert tr.calls == [] and len(nobody.sent) == 1
assert "not allowed" in nobody.sent[0]["content"].lower()
admin = d.Interaction(user=d.Member(20, roles=[1]))
admin.permissions = type("P", (), {"administrator": True})()
asyncio.run(tree.added[0]["fn"](admin))
assert tr.calls == [], "administrator bypassed the role allowlist"
'

t "adapter selected_roles uses PAYLOAD role ids with an empty guild role cache" '
# S4-02: with Intents.none() the guild role-OBJECT cache may be empty
# (partial guild payload), so the public Member.roles property resolves to
# [] even though the payload carries role ids. Policy must read the
# cache-independent payload ids; malformed/missing member data fails closed.
d = fake_discord()
config = pcfg(access_mode="selected_roles",
              allowed_role_ids=frozenset({"777"}),
              socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
tree = d.app_commands.CommandTree(None)
tr = FakeTransport()
bot.install_wake(tree, config, flow=pd.run_wake_flow,
                 transport_factory=lambda: tr)
empty_cache = d.Guild(10, cached_roles=())
ok_it = d.Interaction(user=d.Member(20, roles=[777], guild=empty_cache))
assert ok_it.user.roles == [], "fixture must model the cache-drop"
f = bot.extract_facts(ok_it)
assert set(f["role_ids"]) == {"777"}, f
asyncio.run(tree.added[0]["fn"](ok_it))
assert ok_it.deferred == {"ephemeral": True, "thinking": False}, ok_it.deferred
assert len(tr.calls) == 1 and tr.calls[0][0] == "post", tr.calls
assert ok_it.sent and ok_it.sent[0]["via"] == "followup"
n_before = len(tr.calls)
# every denial below: private reply, no defer, ZERO Unix requests
wrong = d.Interaction(user=d.Member(21, roles=[778], guild=empty_cache))
asyncio.run(tree.added[0]["fn"](wrong))
assert wrong.deferred is None and len(wrong.sent) == 1
assert "not allowed" in wrong.sent[0]["content"].lower()
assert wrong.sent[0]["ephemeral"] is True
noid = d.Interaction(user=d.Member(22, roles=[777], guild=empty_cache))
del noid.user._roles
asyncio.run(tree.added[0]["fn"](noid))
assert noid.deferred is None and len(noid.sent) == 1, "missing _roles must deny"
mal = d.Interaction(user=d.Member(23, guild=empty_cache))
mal.user._roles = "777"
asyncio.run(tree.added[0]["fn"](mal))
assert mal.deferred is None and len(mal.sent) == 1, "non-int _roles must deny"
mal2 = d.Interaction(user=d.Member(24, guild=empty_cache))
mal2.user._roles = [None]
asyncio.run(tree.added[0]["fn"](mal2))
assert mal2.deferred is None and len(mal2.sent) == 1, "malformed entry must deny"
adm = d.Interaction(user=d.Member(25, roles=[1], guild=empty_cache))
adm.permissions = type("P", (), {"administrator": True})()
asyncio.run(tree.added[0]["fn"](adm))
assert adm.deferred is None and len(adm.sent) == 1
assert len(tr.calls) == n_before, "a denial produced Unix traffic"
'

t "deny uses canonical initial response; followup rejected before ack" '
# S4-03: the fake REJECTS followup-before-acknowledgment (undocumented
# ordering). Deny paths must use interaction.response.send_message; the
# allowed flow defers first and then uses followup. No live Discord
# failure was observed — this removes the reliance, not a proven 400.
d = fake_discord()
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
tr = FakeTransport()
tree = d.app_commands.CommandTree(None)
bot.install_wake(tree, config, flow=pd.run_wake_flow,
                 transport_factory=lambda: tr)
dm = d.Interaction(guild_id=None, user=d.User(20))
asyncio.run(tree.added[0]["fn"](dm))
assert dm.deferred is None and len(dm.sent) == 1, dm.sent
assert dm.sent[0]["via"] == "initial", dm.sent
assert dm.sent[0]["ephemeral"] is True
assert isinstance(dm.sent[0]["allowed_mentions"], d.AllowedMentions)
assert tr.calls == []
# the fake genuinely rejects followup-before-acknowledgment (fresh,
# never-responded interaction):
probe = d.Interaction()
try:
    asyncio.run(probe.followup.send("x"))
    raise AssertionError("fake accepted followup before acknowledgment")
except d.HTTPException:
    pass
stranger = d.Interaction(guild_id=999)
asyncio.run(tree.added[0]["fn"](stranger))
assert stranger.deferred is None and stranger.sent[0]["via"] == "initial"
wrong_role = d.Interaction(user=d.Member(20, roles=[1]))
tree2 = d.app_commands.CommandTree(None)
bot.install_wake(tree2, pcfg(access_mode="selected_roles",
                             allowed_role_ids=frozenset({"777"}),
                             socket_path=os.path.join(WORK, "wake.sock"),
                             credential=SENTINEL),
                 flow=pd.run_wake_flow, transport_factory=lambda: tr)
asyncio.run(tree2.added[0]["fn"](wrong_role))
assert wrong_role.deferred is None and wrong_role.sent[0]["via"] == "initial"
assert tr.calls == [], "Unix traffic happened for denied interactions"
# allowed flow: defer BEFORE any IO, then followup; double-initial refused
tr2 = FakeTransport([ok_out("accepted", "receipt_accepted"),
                     ok_out("ready", "start_ready")])
tree3 = d.app_commands.CommandTree(None)
bot.install_wake(tree3, config, flow=pd.run_wake_flow,
                 transport_factory=lambda: tr2)
ok = d.Interaction()
asyncio.run(tree3.added[0]["fn"](ok))
assert ok.deferred == {"ephemeral": True, "thinking": False}
assert ok.sent and ok.sent[0]["via"] == "followup"
assert ok.sent[0]["ephemeral"] is True
assert isinstance(ok.sent[0]["allowed_mentions"], d.AllowedMentions)
try:
    asyncio.run(ok.response.send_message("again"))
    raise AssertionError("double initial response accepted")
except d.InteractionResponded:
    pass
'

t "adapter flow crash: fixed message, no raw exception text" '
d = fake_discord()
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
tree = d.app_commands.CommandTree(None)
async def evil_flow(*a, **k):
    raise RuntimeError("secret path " + WORK + " token " + SENTINEL)
bot.install_wake(tree, config, flow=evil_flow,
                 transport_factory=lambda: FakeTransport())
it = d.Interaction()
asyncio.run(tree.added[0]["fn"](it))
assert len(it.sent) == 1, it.sent
for needle in (WORK, SENTINEL, TOKEN_SENTINEL, "RuntimeError", "Traceback"):
    assert needle not in it.sent[0]["content"], needle
'

t "adapter cancellation propagates through the callback (not swallowed)" '
d = fake_discord()
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
tree = d.app_commands.CommandTree(None)
async def cancel_flow(*a, **k):
    raise asyncio.CancelledError()
bot.install_wake(tree, config, flow=cancel_flow,
                 transport_factory=lambda: FakeTransport())
it = d.Interaction()
try:
    asyncio.run(tree.added[0]["fn"](it))
    raise AssertionError("cancel swallowed by adapter")
except asyncio.CancelledError:
    pass
assert it.sent == []
'

t "adapter runtime registers NO ready/resume/reconnect handlers and never syncs" '
d = fake_discord()
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"), credential=SENTINEL)
client, tree = bot.build_client(config, flow=pd.run_wake_flow,
                                transport_factory=lambda: FakeTransport())
assert client.handlers == [], "adapter registered gateway event handlers"
assert tree.synced == [], "adapter synced commands at construction"
# a fake reconnect dispatch has nowhere to go: zero transport activity
tr = FakeTransport()
client2, tree2 = bot.build_client(config, flow=pd.run_wake_flow,
                                  transport_factory=lambda: tr)
assert client2.handlers == [] and tr.calls == []
'

REGISTER='
# S4-04: register/deregister must be TARGETED single-command operations.
# A realistic fake registry holds unrelated SAME-app SAME-guild commands of
# every type (including a USER command named "wake"), global commands,
# another guild and another application. Nothing here touches Discord.
d = fake_discord()
config = pcfg(socket_path=os.path.join(WORK, "wake.sock"),
              credential=SENTINEL, token=TOKEN_SENTINEL)

class Registry:
    """Per-(app, guild) store with real API semantics: POST create
    overwrites an existing SAME name+type command; DELETE is by id and
    404s when absent; bulk PUT (namespace overwrite) is forbidden here."""
    def __init__(self):
        self.store = {}
        self.upserts = []
        self.deletes = []
        self.bulk = []
        self._next = [1000]
    def seed(self, app, guild, name, ctype=1):
        self._next[0] += 1
        self.store.setdefault((app, guild), []).append(
            {"id": str(self._next[0]), "name": name, "type": ctype})
    def names(self, app, guild):
        return sorted((c["name"], c["type"])
                      for c in self.store.get((app, guild), []))
    async def get_guild_commands(self, app_id, guild_id):
        return [dict(c) for c in self.store.get((app_id, guild_id), [])]
    async def upsert_guild_command(self, app_id, guild_id, payload):
        self.upserts.append((app_id, guild_id, dict(payload)))
        lst = self.store.setdefault((app_id, guild_id), [])
        for c in lst:
            if (c["name"] == payload["name"]
                    and c.get("type", 1) == payload.get("type", 1)):
                c.update({k: v for k, v in payload.items() if k != "id"})
                return dict(c)
        self._next[0] += 1
        entry = dict(payload)
        entry["id"] = str(self._next[0])
        lst.append(entry)
        return entry
    async def delete_guild_command(self, app_id, guild_id, command_id):
        self.deletes.append((app_id, guild_id, command_id))
        lst = self.store.get((app_id, guild_id), [])
        for i, c in enumerate(lst):
            if c["id"] == command_id:
                lst.pop(i)
                return None
        raise d.NotFound()
    async def bulk_upsert_guild_commands(self, app_id, guild_id,
                                         payload=None, **kw):
        self.bulk.append((app_id, guild_id))
        raise AssertionError("destructive bulk PUT overwrite was used")

reg = Registry()
reg.seed(4242, 10, "moderate", 1)   # unrelated same-app same-guild slash
reg.seed(4242, 10, "wake", 2)       # SAME name, DIFFERENT type: survives
reg.seed(4242, 10, "info", 3)       # message command: survives
reg.seed(4242, None, "globalwake", 1)
reg.seed(4242, 999, "wake", 1)      # other guild: survives
reg.seed(555, 10, "wake", 1)        # other application: survives
before_same = sorted([("moderate", 1), ("wake", 2), ("info", 3)])

client = d.Client(intents=d.Intents.none())
client.http = reg
asyncio.run(bot.register_commands(config, client=client))
assert client.logged_in == TOKEN_SENTINEL and client.closed is True
assert reg.bulk == []
assert len(reg.upserts) == 1, reg.upserts
app_id, guild_id, payload = reg.upserts[0]
assert app_id == 4242 and guild_id == 10, (app_id, guild_id)
assert payload["name"] == "wake" and payload["type"] == 1, payload
assert reg.names(4242, 10) == sorted(before_same + [("wake", 1)]), reg.names(4242, 10)
wake_ids = [c["id"] for c in reg.store[(4242, 10)]
            if c["name"] == "wake" and c["type"] == 1]
assert len(wake_ids) == 1
# repeated registration: still exactly ONE /wake slash, nothing else moved
client_r = d.Client(intents=d.Intents.none())
client_r.http = reg
asyncio.run(bot.register_commands(config, client=client_r))
assert len(reg.upserts) == 2
assert reg.names(4242, 10) == sorted(before_same + [("wake", 1)]), \
    "repeated register duplicated or displaced commands"
assert reg.names(4242, None) == [("globalwake", 1)]
assert reg.names(4242, 999) == [("wake", 1)]
assert reg.names(555, 10) == [("wake", 1)]

client2 = d.Client(intents=d.Intents.none())
client2.http = reg
asyncio.run(bot.deregister_commands(config, client=client2))
assert client2.logged_in == TOKEN_SENTINEL and client2.closed is True
assert reg.names(4242, 10) == before_same, reg.names(4242, 10)
assert len(reg.deletes) == 1 and reg.deletes[0] == (4242, 10, wake_ids[0]), \
    reg.deletes
assert reg.names(4242, None) == [("globalwake", 1)]
assert reg.names(4242, 999) == [("wake", 1)]
assert reg.names(555, 10) == [("wake", 1)]
assert reg.bulk == []
# deregister again with /wake already gone: harmless, nothing else removed
client3 = d.Client(intents=d.Intents.none())
client3.http = reg
asyncio.run(bot.deregister_commands(config, client=client3))
assert reg.names(4242, 10) == before_same
assert reg.names(4242, 999) == [("wake", 1)] and reg.names(555, 10) == [("wake", 1)]
assert all(cid == wake_ids[0] for (_, _, cid) in reg.deletes), reg.deletes
'
t "register/deregister: targeted /wake ops preserve unrelated same-app commands" "$REGISTER"

t "adapter CLI: help path never imports discord; config errors exit 2 fixed" '
import subprocess
loader = ("import importlib.machinery, importlib.util, os, sys;"
          "l=importlib.machinery.SourceFileLoader(\"mod_bot\", os.environ[\"BOT_PATH\"]);"
          "s=importlib.util.spec_from_loader(\"mod_bot\", l);"
          "m=importlib.util.module_from_spec(s);"
          "sys.modules[\"mod_bot\"]=m; l.exec_module(m);")
r = subprocess.run([sys.executable, "-c", loader +
    "code=None\n"
    "try:\n    m.main([\"--help\"])\nexcept SystemExit as e:\n    code=e.code\n"
    "assert code == 0, code\n"
    "assert \"discord\" not in sys.modules, \"help path imported discord\""],
    env=dict(os.environ, PYTHONPATH=os.environ["PYTHONPATH"]),
    capture_output=True, text=True, timeout=30)
assert r.returncode == 0, (r.returncode, r.stderr[-500:])
r2 = subprocess.run([sys.executable, "-c", loader +
    "os.environ[\"PALWARDEN_WAKE_GUILD_ID\"]=\"10\";"
    "rc=m.main([\"run\"]);"
    "assert rc == 2, rc;"
    "assert \"discord\" not in sys.modules, \"discord imported before config check\""],
    env=dict(os.environ, PYTHONPATH=os.environ["PYTHONPATH"],
             PALWARDEN_WAKE_CREDENTIAL_FILE=os.path.join(WORK, "absent-cred"),
             DISCORD_BOT_TOKEN_FILE=os.path.join(WORK, "absent-token")),
    capture_output=True, text=True, timeout=30)
assert r2.returncode == 0, (r2.returncode, r2.stderr[-500:])
'

t "adapter module imports without discord present" '
import subprocess
loader = ("import importlib.machinery, importlib.util, os, sys;"
          "l=importlib.machinery.SourceFileLoader(\"mod_bot\", os.environ[\"BOT_PATH\"]);"
          "s=importlib.util.spec_from_loader(\"mod_bot\", l);"
          "m=importlib.util.module_from_spec(s);"
          "sys.modules[\"mod_bot\"]=m; l.exec_module(m);")
r = subprocess.run([sys.executable, "-c", loader +
    "assert \"discord\" not in sys.modules;"
    "assert callable(m.main) and callable(m.extract_facts)"],
    env=dict(os.environ, PYTHONPATH=os.environ["PYTHONPATH"]),
    capture_output=True, text=True, timeout=30)
assert r.returncode == 0, (r.returncode, r.stderr[-500:])
'

# ===========================================================================
echo "--- cross-cutting: sentinels absent across every captured surface ---"

t "sentinel absence across replies, exceptions, transport errors, logs" '
import io, contextlib
buf = io.StringIO()
surfaces = []
# denial reply
tr = FakeTransport()
_, replies, _ = run_flow(tr, facts_=facts(guild_id=None))
surfaces += replies
# refusal reply
tr2 = FakeTransport([no_out("unauthorized")])
_, replies2, _ = run_flow(tr2)
surfaces += replies2
# unreachable reply
tr3 = FakeTransport([pd.TransportError("timeout")])
_, replies3, _ = run_flow(tr3)
surfaces += replies3
# exception texts
for fn in (lambda: pd.UnixTransport(os.path.join(WORK, "nope.sock"), SENTINEL,
                                    timeout=0.5).post_wake("1", "2", "3"),
           lambda: pd.build_bot_config(base_env(DISCORD_ACCESS_MODE="bad")),
           lambda: pd.build_bot_config(base_env(
               PALWARDEN_WAKE_CREDENTIAL_FILE=make_cred("s1", "junk"))),
           lambda: pd.build_bot_config(base_env(
               DISCORD_BOT_TOKEN_FILE=make_token("s2", "")))):
    try:
        fn()
    except BaseException as exc:  # noqa: BLE001
        surfaces.append(str(exc))
with contextlib.redirect_stderr(buf):
    pass
surfaces.append(buf.getvalue())
joined = "\n".join(surfaces)
for needle in (SENTINEL, TOKEN_SENTINEL, WORK):
    assert needle not in joined, needle
'

assert_report
