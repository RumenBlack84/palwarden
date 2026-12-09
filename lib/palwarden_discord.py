#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""palwarden_discord — pure Discord wake policy, Unix-socket client, orchestration.

Stdlib-only by design: the whole module ships in the bot image and is fully
testable without discord.py installed. The Gateway adapter
(``sbin/palwarden-discord-bot``) is the ONLY place discord.py is imported.

Pieces (plan C4, spec §5/§7):

* ``build_bot_config`` — fail-closed validation of the shared plan-C3 env
  names. The wake credential is a private FILE of exactly 64 hex characters;
  the Discord token is a separate OPAQUE private file (never the 64-hex rule,
  never env/argv/URL). Enabled-but-invalid configuration refuses startup.
* ``authorize`` — pure guild/ANY-role policy over interaction FACTS extracted
  from verified Discord member data. DMs, wrong guilds, missing/ambiguous
  membership and unmatched roles deny; administrators have NO bypass;
  display names are never identities. Denials happen before any Unix traffic.
* ``UnixTransport`` — HTTP-shaped requests over an AF_UNIX socket ONLY (no
  TCP, URL or redirect fallback), exact 3-field POST body and single Bearer
  header, strict response validation against the accepted daemon's fixed
  vocabulary (``palwarden_wake``). Malformed/framing/oversize/redirect
  responses become one fixed ``response_invalid`` code — raw remote text is
  never surfaced.
* ``run_wake_flow`` — async orchestration: policy, ephemeral defer before
  slow I/O, submit ONCE, poll the SAME receipt (2s interval, 300s budget,
  injectable clock), truthful outcome mapping. Cancellation is control flow:
  ``CancelledError``/``BaseException`` propagate, the owned transport is
  closed (real fd release, bounded), and no Unix request or Discord reply
  follows a cancellation. An already-accepted server job may still finish —
  cancellation is not a rollback or a no-start proof, and no message here
  claims otherwise.

Receipt rule (S3-01): an accepted/known response's ``request_id`` IS the
stable opaque 32-hex receipt and the only pollable id. Auth/refusal
correlation ids are never treated as receipts, so a refusal can never start
polling.
"""

import asyncio
import json
import os
import re
import socket
import stat
import threading

# The accepted S1 shared validator supplies the result vocabulary; importing
# it is reuse of the pure contract, not daemon coupling.
try:
    import palwarden_wake as _wake
except ImportError:  # pragma: no cover - packaging fallback (sbin/../lib layout)
    import sys
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
    import palwarden_wake as _wake

__all__ = (
    "BotConfigError", "TransportError", "UnixTransport",
    "build_bot_config", "read_wake_credential", "read_bot_token",
    "authorize", "parse_wake_response", "outcome_message", "run_wake_flow",
    "DENIED_MESSAGE", "TERMINAL_STATUSES", "INFLIGHT_STATUSES",
    "DECIMAL_ID_RE", "RECEIPT_RE",
)

# --- strict formats (identical rules to the accepted daemon) -----------------
DECIMAL_ID_RE = re.compile(r"\A[0-9]{1,25}\Z")
RECEIPT_RE = re.compile(r"\A[0-9a-f]{32}\Z")
_CORRELATION_RE = re.compile(r"\A[0-9a-f]{16}\Z")
_HEX64_RE = re.compile(r"\A[0-9a-f]{64}\Z")
_BOT_LABEL_RE = re.compile(r"\A[A-Za-z0-9._-]{1,64}\Z")
_TOKEN_RE = re.compile(r"\A[!-~]{1,256}\Z")      # opaque, printable, bounded
_LABEL_RE = re.compile(r"\A[ -~]{1,80}\Z")       # printable, bounded
_SECRET_MAX_BYTES = 4096
_RESPONSE_MAX_BYTES = 65_536
RETRY_MAX_SECONDS = 86_400

INFLIGHT_STATUSES = frozenset({"accepted", "processing", "starting"})
TERMINAL_STATUSES = frozenset(_wake.RESULT_STATUSES) - INFLIGHT_STATUSES

# Fixed refusal codes the accepted daemon answers (never raw remote text).
CLIENT_REFUSAL_CODES = frozenset({
    "unauthorized", "malformed_request", "forbidden_guild", "unknown_receipt",
    "conflict_identity", "stale_interaction", "future_interaction",
    "refused_fence", "refused_busy", "refused_disruptive", "state_unavailable",
    "quota_player", "quota_aggregate", "boot_quarantine", "clock_rollback",
    "unavailable",
})

_DENY_REASONS = frozenset({
    "not_command", "wrong_command", "dm", "wrong_guild", "member_unverified",
    "malformed_identity", "role_denied",
})

_TRANSPORT_CODES = frozenset({"connect_failed", "timeout", "closed",
                              "response_invalid"})

# --- fixed, bounded reply surface (spec D6: status + label only) -------------
DENIED_MESSAGE = "⛔ You're not allowed to wake {label}."
UNREACHABLE_MESSAGE = ("⚠️ The wake service is unreachable right now — "
                       "nothing was confirmed started. Try again later.")
BUDGET_MESSAGE = ("⏳ The wake is still in progress; check again later. "
                  "(No automatic retry was made.)")
POLL_UNKNOWN_MESSAGE = ("❓ The wake outcome is unknown — no automatic retry "
                        "was made. An operator may need to check before "
                        "trying again.")
_OUTCOME_MESSAGES = {
    "ready": "✅ {label} is up and ready to play.",
    "started_unverified": ("⚠️ {label} was started, but readiness could not "
                           "be verified."),
    "already_running": "ℹ️ {label} is already running.",
    "cooldown": "⏳ A wake was just attempted; try again in {retry}s.",
    "cooldown_noretry": "⏳ A wake was just attempted; try again later.",
    "refused": "⛔ The wake request was refused (server busy or unavailable "
               "right now).",
    "failed": "⛔ The wake attempt failed. An operator may need to check.",
    "unknown": POLL_UNKNOWN_MESSAGE,
}


class BotConfigError(Exception):
    """Startup refusal carrying exactly one fixed code.

    Codes: ``config_invalid``, ``credential_unusable``, ``token_unusable``.
    The message IS the code, so no path, value or secret can leak through
    exception text.
    """

    def __init__(self, code):
        if code not in ("config_invalid", "credential_unusable",
                        "token_unusable"):
            raise ValueError(f"unknown bot config code: {code!r}")
        self.code = code
        super().__init__(code)


class TransportError(Exception):
    """Fixed transport outcome: connect_failed | timeout | closed |
    response_invalid. The message IS the code; raw remote bytes never ride
    on the exception."""

    def __init__(self, code):
        if code not in _TRANSPORT_CODES:
            raise ValueError(f"unknown transport code: {code!r}")
        self.code = code
        super().__init__(code)


# ---------------------------------------------------------------------------
# Private-file readers (bounded, no-follow, regular, owner-only)
# ---------------------------------------------------------------------------

def _read_secret_file(path, pattern, code):
    if not isinstance(path, str) or not os.path.isabs(path) \
            or ".." in path.split("/"):
        raise BotConfigError("config_invalid")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError:
        raise BotConfigError(code) from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise BotConfigError(code)
        if st.st_uid not in (0, os.geteuid()):
            raise BotConfigError(code)
        if st.st_mode & 0o077:
            raise BotConfigError(code)
        if st.st_size > _SECRET_MAX_BYTES:
            raise BotConfigError(code)
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            total += len(chunk)
            if total > _SECRET_MAX_BYTES:
                raise BotConfigError(code)
            chunks.append(chunk)
    finally:
        os.close(fd)
    raw = b"".join(chunks)
    if raw.endswith(b"\n"):
        raw = raw[:-1]
    try:
        text = raw.decode("ascii")
    except UnicodeDecodeError:
        raise BotConfigError(code) from None
    if not pattern.match(text):
        raise BotConfigError(code)
    return text


def read_wake_credential(path):
    """The scoped wake credential: exactly 64 lowercase hex characters."""
    return _read_secret_file(path, _HEX64_RE, "credential_unusable")


def read_bot_token(path):
    """The Discord token: OPAQUE printable content (NOT the 64-hex rule)."""
    return _read_secret_file(path, _TOKEN_RE, "token_unusable")


# ---------------------------------------------------------------------------
# Configuration (exact plan-C3 names; fail closed)
# ---------------------------------------------------------------------------

def _abs_path(value):
    return (isinstance(value, str) and os.path.isabs(value)
            and ".." not in value.split("/")
            and bool(os.path.basename(value.rstrip("/"))))


def build_bot_config(env=None):
    """Resolve the bot's environment or refuse with one fixed code.

    Running the bot IS the opt-in (the daemon owns the enabled flag); an
    enabled bot with any missing/invalid value fails startup closed. There
    is no token/credential value in env — only file paths — and no fallback
    to guild-wide access when selected-role configuration is broken.
    """
    env = os.environ if env is None else env

    socket_path = env.get("PALWARDEN_WAKE_SOCKET",
                          "/run/palwarden-wake/wake.sock")
    cred_path = env.get("PALWARDEN_WAKE_CREDENTIAL_FILE",
                        "/run/secrets/palwarden_wake")
    token_path = env.get("DISCORD_BOT_TOKEN_FILE",
                         "/run/secrets/discord_bot")
    if not (_abs_path(socket_path) and _abs_path(cred_path)
            and _abs_path(token_path)):
        raise BotConfigError("config_invalid")

    bot_label = env.get("PALWARDEN_WAKE_BOT_ID", "discord")
    if not isinstance(bot_label, str) or not _BOT_LABEL_RE.match(bot_label):
        raise BotConfigError("config_invalid")

    guild_id = env.get("PALWARDEN_WAKE_GUILD_ID", "")
    if not isinstance(guild_id, str) or not DECIMAL_ID_RE.match(guild_id):
        raise BotConfigError("config_invalid")

    credential = read_wake_credential(cred_path)
    token = read_bot_token(token_path)

    mode = env.get("DISCORD_ACCESS_MODE", "guild_members")
    if mode not in ("guild_members", "selected_roles"):
        raise BotConfigError("config_invalid")

    raw_roles = env.get("DISCORD_ALLOWED_ROLE_IDS", "")
    if not isinstance(raw_roles, str):
        raise BotConfigError("config_invalid")
    allowed = set()
    if raw_roles != "":
        parts = [p.strip() for p in raw_roles.split(",")]
        for part in parts:
            # Strict operator config: a zero-padded id could never match the
            # canonical str(role.id), so it is malformed, not coerced.
            if not re.match(r"\A[1-9][0-9]{0,24}\Z", part):
                raise BotConfigError("config_invalid")
            allowed.add(part)
    if mode == "selected_roles" and not allowed:
        # Empty/missing explicit restrictions NEVER fall back to guild-wide.
        raise BotConfigError("config_invalid")
    if mode == "guild_members" and allowed:
        # Configured roles with guild-wide mode is an ambiguous operator
        # intent; fail closed rather than silently ignoring one of them.
        raise BotConfigError("config_invalid")

    label = env.get("DISCORD_SERVER_LABEL", "the server")
    if not isinstance(label, str) or not _LABEL_RE.match(label) \
            or "@" in label or "<" in label:
        # Bounded printable, and never mention-capable (@, <@, <@&, <#, @everyone).
        raise BotConfigError("config_invalid")

    return {
        "socket_path": socket_path,
        "credential": credential,
        "token": token,
        "bot_label": bot_label,
        "guild_id": guild_id,
        "access_mode": mode,
        "allowed_role_ids": frozenset(allowed),
        "server_label": label,
    }


# ---------------------------------------------------------------------------
# Pure authorization policy (BEFORE any Unix traffic)
# ---------------------------------------------------------------------------

def authorize(facts, config):
    """Return ``None`` when the interaction may wake, else a fixed reason.

    ``facts`` are adapter-extracted values from VERIFIED interaction member
    data — never inferred from ``guild_id`` alone and never display names:
    kind, command, interaction_id, guild_id, user_id, member (bool: the
    payload carried a real Member), role_ids (decimal strings),
    permissions_administrator (captured, never used to allow).
    """
    if not isinstance(facts, dict):
        return "not_command"
    if facts.get("kind") != "application_command":
        return "not_command"
    if facts.get("command") != "wake":
        return "wrong_command"
    guild_id = facts.get("guild_id")
    if guild_id is None:
        return "dm"
    if guild_id != config["guild_id"]:
        return "wrong_guild"
    # Identity fields must already be well-formed decimal strings; a
    # malformed identity is never coerced into a valid one.
    for key in ("interaction_id", "user_id"):
        value = facts.get(key)
        if not isinstance(value, str) or not DECIMAL_ID_RE.match(value):
            return "malformed_identity"
    if facts.get("member") is not True:
        # Missing/ambiguous verified membership fails closed. Administrators
        # are members too, but admin status is never required or sufficient.
        return "member_unverified"
    if config["access_mode"] == "selected_roles":
        role_ids = facts.get("role_ids")
        if not isinstance(role_ids, (tuple, list, frozenset, set)):
            return "member_unverified"
        allowed = config["allowed_role_ids"]
        if not allowed.intersection(str(r) for r in role_ids):
            return "role_denied"
    return None


# ---------------------------------------------------------------------------
# Response validation (pure; mirrors the accepted daemon's fixed table)
# ---------------------------------------------------------------------------

def _no_dup_pairs(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError("duplicate_json_key")
        obj[key] = value
    return obj


def _plain_int(value, low, high):
    return (isinstance(value, int) and not isinstance(value, bool)
            and low <= value <= high)


def parse_wake_response(http_status, body):
    """Validate one daemon response into a client outcome dict.

    Raises ``TransportError('response_invalid')`` for anything outside the
    accepted daemon's exact contract — never surfacing remote text.
    """
    if http_status not in (200, 202, 400, 401, 403, 404, 409, 429, 503):
        raise TransportError("response_invalid")
    try:
        obj = json.loads(body.decode("utf-8"), object_pairs_hook=_no_dup_pairs)
    except (UnicodeDecodeError, ValueError):
        raise TransportError("response_invalid") from None
    if not isinstance(obj, dict):
        raise TransportError("response_invalid")
    fields = {"ok", "request_id", "status", "code", "retry_after_seconds"}
    if not set(obj) <= fields or not ({"ok", "request_id", "status", "code"}
                                      <= set(obj)):
        raise TransportError("response_invalid")
    ok = obj["ok"]
    request_id = obj["request_id"]
    status = obj["status"]
    code = obj["code"]
    retry = obj.get("retry_after_seconds")
    if not isinstance(ok, bool) or not isinstance(request_id, str) \
            or not isinstance(status, str) or not isinstance(code, str):
        raise TransportError("response_invalid")
    if retry is not None and not _plain_int(retry, 0, RETRY_MAX_SECONDS):
        raise TransportError("response_invalid")
    if ok:
        if http_status not in (200, 202):
            raise TransportError("response_invalid")
        if not RECEIPT_RE.match(request_id):
            raise TransportError("response_invalid")
        if status not in _wake.RESULT_STATUSES \
                or code not in _wake.WAKE_RESULT_STATUS_CODES[status]:
            raise TransportError("response_invalid")
        if (status in INFLIGHT_STATUSES) != (http_status == 202):
            raise TransportError("response_invalid")
        if retry is not None and status != "cooldown":
            raise TransportError("response_invalid")
        return {"ok": True, "status": status, "code": code,
                "receipt": request_id, "retry_after_seconds": retry}
    # Refusal: fixed shape; its correlation id is DISCARDED (never a receipt).
    if http_status not in (400, 401, 403, 404, 409, 429, 503):
        raise TransportError("response_invalid")
    if status != "refused" or code not in CLIENT_REFUSAL_CODES \
            or not _CORRELATION_RE.match(request_id):
        raise TransportError("response_invalid")
    if retry is not None and http_status not in (429, 503):
        raise TransportError("response_invalid")
    return {"ok": False, "status": "refused", "code": code,
            "receipt": None, "retry_after_seconds": retry}


# ---------------------------------------------------------------------------
# Unix transport (AF_UNIX only; one request per connection, like the daemon)
# ---------------------------------------------------------------------------

class UnixTransport:
    """HTTP-shaped client bound to ONE Unix socket path.

    The path is operator configuration, never interaction data. There is no
    TCP, URL or redirect fallback: the default factory creates an AF_UNIX
    stream socket and nothing else. Every request is bounded by ``timeout``
    and by a fixed response-size cap; ``close`` is idempotent, releases the
    real fd and wakes a blocked reader via shutdown, so cancellation
    teardown is bounded rather than merely caught at the task surface.
    A cancellation that lands DURING connect is caught by the publication
    guard in ``_request_inner``: a socket whose connect finishes after
    ``close()`` returned is closed without ever sending a request.
    """

    def __init__(self, socket_path, credential, *, timeout=5.0, factory=None):
        if not isinstance(socket_path, str) or not socket_path:
            raise ValueError("socket path required")
        if not isinstance(credential, str) or not credential:
            raise ValueError("credential required")
        self._path = socket_path
        self._credential = credential
        self._timeout = float(timeout)
        self._factory = factory or self._default_factory
        self._sock = None
        self._closed = False

    # -- connection ---------------------------------------------------------
    def _default_factory(self, path):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.settimeout(self._timeout)
            sock.connect(path)
        except BaseException:
            sock.close()
            raise
        return sock

    def _connect(self):
        try:
            sock = self._factory(self._path)
        except TransportError:
            raise
        except OSError:
            raise TransportError("connect_failed") from None
        except BaseException:
            raise TransportError("connect_failed") from None
        try:
            sock.settimeout(self._timeout)
        except OSError:
            pass
        return sock

    # -- request/response ---------------------------------------------------
    def post_wake(self, interaction_id, guild_id, user_id):
        body = ("{\"interaction_id\":\"%s\",\"guild_id\":\"%s\","
                "\"user_id\":\"%s\"}"
                % (interaction_id, guild_id, user_id)).encode("ascii")
        head = ("POST /api/wake HTTP/1.1\r\n"
                "Host: palwarden-wake\r\n"
                "Authorization: Bearer %s\r\n"
                "Content-Type: application/json\r\n"
                "Content-Length: %d\r\n"
                "Connection: close\r\n\r\n"
                % (self._credential, len(body))).encode("ascii")
        return self._request(head + body)

    def get_receipt(self, receipt):
        if not isinstance(receipt, str) or not RECEIPT_RE.match(receipt):
            raise TransportError("response_invalid")
        head = ("GET /api/wake/%s HTTP/1.1\r\n"
                "Host: palwarden-wake\r\n"
                "Authorization: Bearer %s\r\n"
                "Connection: close\r\n\r\n"
                % (receipt, self._credential)).encode("ascii")
        return self._request(head)

    def _request(self, raw):
        if self._closed:
            raise TransportError("closed")
        # Name the worker thread so owners can prove bounded teardown of the
        # blocking socket call after a cancellation.
        thread = threading.current_thread()
        previous_name = thread.name
        thread.name = "pd-transport"
        try:
            return self._request_inner(raw)
        finally:
            thread.name = previous_name

    def _request_inner(self, raw):
        sock = self._connect()
        # S4-01 publication guard: close() can only shut down a socket it
        # can SEE (``self._sock``), so a cancellation landing DURING the
        # blocking connect must be caught here instead. Re-check
        # ``_closed`` before publishing, and once more right after (close
        # may run between the two): either way the fresh socket is closed
        # and zero request bytes are ever sent post-cancel. No lock is
        # held across connect/send, so teardown cannot deadlock; the
        # checks are GIL-sequential against close()'s set-then-read of
        # _closed/_sock (if close read _sock before our publish, its
        # earlier _closed set is visible at our second check; if it read
        # after, it shuts the published socket and sendall fails closed).
        if self._closed:
            self._close_socket(sock)
            raise TransportError("closed")
        self._sock = sock
        if self._closed:
            sock = self._sock
            self._sock = None
            if sock is not None:
                self._close_socket(sock)
            raise TransportError("closed")
        try:
            try:
                sock.sendall(raw)
            except OSError:
                if self._closed:
                    raise TransportError("closed") from None
                # connect COMPLETED: a failed write may already have
                # delivered bytes, so this is NOT provably-unsent and must
                # never carry the only retryable code (connect_failed).
                raise TransportError("response_invalid") from None
            status, headers, body = self._read_response(sock)
        except socket.timeout:
            raise TransportError("timeout") from None
        except TransportError:
            raise
        except OSError:
            if self._closed:
                raise TransportError("closed") from None
            raise TransportError("response_invalid") from None
        finally:
            self._sock = None
            self._close_socket(sock)
        return parse_wake_response(status, body)

    def _read_response(self, sock):
        data = b""
        while b"\r\n\r\n" not in data:
            if self._closed:
                raise TransportError("closed")
            chunk = sock.recv(4096)
            if not chunk:
                raise TransportError("response_invalid")
            data += chunk
            if len(data) > _RESPONSE_MAX_BYTES:
                raise TransportError("response_invalid")
        head_bytes, _, rest = data.partition(b"\r\n\r\n")
        lines = head_bytes.split(b"\r\n")
        parts = lines[0].split(b" ", 2)
        if len(parts) < 2 or parts[0] != b"HTTP/1.1" \
                or not parts[1].isdigit() or len(parts[1]) != 3:
            raise TransportError("response_invalid")
        status = int(parts[1])
        headers = {}
        lengths = 0
        declared = 0
        for line in lines[1:]:
            name, sep, value = line.partition(b":")
            if not sep:
                raise TransportError("response_invalid")
            key = name.strip().lower()
            value = value.strip()
            if key == b"transfer-encoding":
                raise TransportError("response_invalid")
            if key == b"content-length":
                lengths += 1
                if not value.isdigit() or len(value) > 7:
                    raise TransportError("response_invalid")
                declared = int(value)
            if key in headers and key != b"content-length":
                raise TransportError("response_invalid")
            headers[key] = value
        if lengths > 1:
            raise TransportError("response_invalid")
        if status in (301, 302, 303, 307, 308):
            raise TransportError("response_invalid")  # never follow redirects
        if not headers.get(b"content-type", b"").lower() \
                .startswith(b"application/json"):
            raise TransportError("response_invalid")
        if lengths == 1:
            need = len(head_bytes) + 4 + declared
            while len(data) < need:
                if self._closed:
                    raise TransportError("closed")
                chunk = sock.recv(4096)
                if not chunk:
                    raise TransportError("response_invalid")
                data += chunk
                if len(data) > _RESPONSE_MAX_BYTES:
                    raise TransportError("response_invalid")
            body = data[len(head_bytes) + 4:need]
            if len(data) != need:
                raise TransportError("response_invalid")
        else:
            while True:
                if self._closed:
                    raise TransportError("closed")
                chunk = sock.recv(4096)
                if not chunk:
                    break
                rest += chunk
                if len(rest) > _RESPONSE_MAX_BYTES:
                    raise TransportError("response_invalid")
            body = rest
        return status, headers, body

    # -- teardown -----------------------------------------------------------
    @property
    def closed(self):
        return self._closed

    def _close_socket(self, sock):
        try:
            sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            sock.close()
        except OSError:
            pass

    def close(self):
        """Idempotent; releases the fd and wakes any blocked reader."""
        self._closed = True
        sock = self._sock
        if sock is not None:
            self._close_socket(sock)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
        return False


# ---------------------------------------------------------------------------
# Outcome mapping (fixed strings; label is pre-validated non-mention)
# ---------------------------------------------------------------------------

def outcome_message(outcome, label):
    """One fixed, bounded reply string for one validated outcome."""
    if not outcome.get("ok"):
        code = outcome.get("code")
        if code in ("quota_player", "quota_aggregate") \
                or outcome.get("retry_after_seconds") is not None:
            retry = outcome.get("retry_after_seconds")
            if retry is not None:
                return _OUTCOME_MESSAGES["cooldown"].format(
                    label=label, retry=int(retry))
        return _OUTCOME_MESSAGES["refused"]
    status = outcome["status"]
    if status == "cooldown":
        retry = outcome.get("retry_after_seconds")
        if retry is None:
            return _OUTCOME_MESSAGES["cooldown_noretry"]
        return _OUTCOME_MESSAGES["cooldown"].format(label=label,
                                                    retry=int(retry))
    template = _OUTCOME_MESSAGES.get(status, _OUTCOME_MESSAGES["unknown"])
    return template.format(label=label)


# ---------------------------------------------------------------------------
# Async orchestration
# ---------------------------------------------------------------------------

async def _deliver(reply, message):
    """Send one ephemeral message; delivery failure never resubmits."""
    try:
        await reply(message)
    except asyncio.CancelledError:
        raise
    except Exception:
        pass


async def run_wake_flow(facts, config, transport, *, defer, reply, sleep,
                        time_fn, poll_interval=2.0, poll_budget=300.0,
                        max_poll_errors=3, submit_fresh_s=2.0):
    """Drive one eligible interaction to one truthful ephemeral answer.

    Order is contractual: pure policy -> (deny: single reply, ZERO Unix
    calls) -> ephemeral defer BEFORE slow I/O -> submit ONCE -> poll the
    SAME receipt. Transport retry happens only for a fast connect failure
    (the request provably never reached the daemon) while the interaction
    is still fresh, always with the identical key/body. A lost response,
    timeout, refusal, budget exhaustion or delivery failure NEVER produces
    another identity or an automatic replacement wake.

    ``CancelledError`` and other ``BaseException``s propagate; the owned
    transport is always closed and no Unix request or Discord reply
    follows a cancellation. Returns a fixed token:
    denied | no_defer | unreachable | refused | terminal | budget |
    poll_errors | poll_lost.
    """
    label = config.get("server_label", "the server")
    decision = authorize(facts, config)
    if decision is not None:
        try:
            await _deliver(reply, DENIED_MESSAGE.format(label=label))
        finally:
            transport.close()
        return "denied"
    start = time_fn()
    try:
        try:
            await defer()
        except asyncio.CancelledError:
            raise
        except Exception:
            # Cannot talk to Discord: make no Unix request at all.
            return "no_defer"
        identity = (facts["interaction_id"], facts["guild_id"],
                    facts["user_id"])
        outcome = None
        try:
            outcome = await asyncio.to_thread(transport.post_wake, *identity)
        except asyncio.CancelledError:
            raise
        except TransportError as exc:
            if exc.code == "connect_failed" \
                    and (time_fn() - start) < submit_fresh_s:
                try:
                    outcome = await asyncio.to_thread(
                        transport.post_wake, *identity)
                except asyncio.CancelledError:
                    raise
                except Exception:
                    outcome = None
            else:
                # Lost reply / timeout / malformed answer: the request may
                # have been admitted. Never retry, never re-identify.
                outcome = None
        except Exception:
            outcome = None
        if outcome is None:
            await _deliver(reply, UNREACHABLE_MESSAGE)
            return "unreachable"
        if not outcome["ok"]:
            # Refusals (including 401/403/429) answer directly; their
            # correlation id is not a receipt, so nothing is polled.
            await _deliver(reply, outcome_message(outcome, label))
            return "refused"
        if outcome["status"] in TERMINAL_STATUSES:
            await _deliver(reply, outcome_message(outcome, label))
            return "terminal"
        receipt = outcome["receipt"]
        errors = 0
        while True:
            if (time_fn() - start) >= poll_budget:
                await _deliver(reply, BUDGET_MESSAGE)
                return "budget"
            await sleep(poll_interval)
            try:
                outcome = await asyncio.to_thread(transport.get_receipt,
                                                  receipt)
            except asyncio.CancelledError:
                raise
            except TransportError:
                # Poll failure is NOT proof the game was stopped; tolerate
                # a bounded run of transient errors, then say "unknown".
                errors += 1
                if errors >= max_poll_errors:
                    await _deliver(reply, POLL_UNKNOWN_MESSAGE)
                    return "poll_errors"
                continue
            errors = 0
            if not outcome["ok"]:
                await _deliver(reply, POLL_UNKNOWN_MESSAGE)
                return "poll_lost"
            if outcome["status"] in TERMINAL_STATUSES:
                await _deliver(reply, outcome_message(outcome, label))
                return "terminal"
    finally:
        transport.close()
