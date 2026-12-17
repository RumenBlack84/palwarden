#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# RC1 / SOL-RECHECK-01 regression (REVISION 3): absolute socket-teardown
# budget, bounded response sends on BOTH real send sites, and the real
# handler cap in sbin/palwarden-waked.
#
# Revision 1 corrections (coordinator audit P1-P5):
#   P1 handler occupancy observed via the stored thread target accessed
#      with getattr defaults (threading.Thread has NO public .target;
#      installed /usr/lib/python3.13/threading.py:906 stores self._target;
#      _MainThread stores _target=None at :1353, so every thread is safe).
#   P2 Thread.join() ALWAYS RETURNS NONE (threading.py:1067 docstring):
#      every join is followed by is_alive() inspection; the T2c blocked
#      send is released with shutdown(SHUT_WR) then close on the OWNED
#      socket (close alone is not a portable unblock), and the primary
#      bounded-return observation is snapshotted BEFORE any cleanup.
#   P3 every created handle is registered in an Owned custody registry at
#      creation and released under finally even when a phase wait raises;
#      ONE absolute deadline covers every connect/send/recv exchange with
#      an observed-elapsed assert after the final operation; response
#      reads stop at the ACTUAL parsed Content-Length; success is never
#      claimed when cleanup failed (CLEANUP-WARN protocol below).
#   P4 the active-writer proof snapshots writer phase immediately BEFORE
#      the actual close and afterwards distinguishes still-active vs a
#      close-INDUCED send-error exit vs natural budget completion, so a
#      close-induced writer exit is never called a product failure.
#   P5 drain byte-budget coverage is SOURCE-ONLY (see audit; no dynamic
#      65536-byte claim); layout/staging contract documented below.
#
# Revision 2 corrections (coordinator static findings RC1-R1A-01..04):
#   R1A-01 all four a/b pair sites (T1/T1e/T2c/T5) now build REAL
#      socket.socketpair(AF_UNIX, SOCK_STREAM) endpoints; BOTH returned
#      handles are registered in Owned immediately at creation. Two
#      independent socket.socket() calls were never connected.
#   R1A-02 report() passes ONLY on child rc 0 AND the intended marker;
#      watchdog status (124/137), a post-marker nonzero exit, SETUP text
#      and CLEANUP-WARN each keep their own distinct failure label.
#   R1A-03 bounded_connect closes its locally created socket on EVERY
#      exception before re-raising the original error (caller-side
#      registration after return cannot cover helper-internal failures).
#   R1A-04 the AF_UNIX path guard is genuinely byte-wise (wc -c) with an
#      enforced pure-ASCII precondition on the exact full path.
#
# Revision 3 correction (coordinator runtime evidence, fixture-local label
# RC1-R3-01; actual GREEN1 + cleanup diagnosis1 under
# .hermes/evidence/discord-wake-rc1-revision2-*):
#   R3-01 the full staged GREEN run reached all 8 primary markers but
#      T2a/T2b/T3 each printed CLEANUP-WARN "daemon thread alive after
#      stop+join". The diagnosis captured the REAL owned accept thread
#      still blocked in socket.py accept -> serve_forever:768 after the
#      unchanged release: stop()/_release_bind close the listener from
#      another thread, and close() alone does not reliably unblock a
#      blocked accept on Linux. The ONLY code delta here is in the
#      Owned.release daemon branch: BEFORE d.stop() closes the listener,
#      shutdown(SHUT_RDWR) the OWN creation-registered listener of that
#      exact registered daemon (fixture-side teardown AFTER all primary
#      observations), then retain the original bounded join(3) +
#      is_alive check and CLEANUP-WARN propagation unchanged. An absent
#      or already-closed listener skips ONLY the shutdown, never stop
#      or the join; a native OSError from shutdown is swallowed as
#      best-effort and can neither mask a primary error nor fake
#      cleanup success, because the is_alive check still fails
#      teardown. Product stop, _close_quietly, _send_response, handler
#      caps, timing bounds, primary assertions and the result wrapper
#      are untouched; no claim that every handler thread is
#      individually joined (that coverage limit is preserved).
#
# Verification tiers, honestly labeled:
#   * REAL stdlib AF_UNIX listeners, socketpairs and connections; REAL
#     store SQLite files and REAL flocks under this run's own private root.
#   * SIMULATED (labeled): identity/clock seams, the reject-by-default
#     admission recorder, and T5's synthetic raising socket object.
#   * SOURCE-ONLY (not dynamically exercised): CLOSE_DRAIN_BYTES=65536.
#   * No TCP, no real supervisor/service/socket, no Docker, no credentials.
#
# Timing constants come from the product source: CLOSE_DEADLINE_S=1.0,
# CLOSE_DRAIN_BYTES=65536, SEND_TIMEOUT_S=0.5, per-recv idle
# min(0.2, remaining), MAX_BODY_BYTES=1024, fixture deadline_s=0.4.
# Hostile writers dribble 8 bytes/50ms = 160 B/s for DRIBBLE_S=4.0s: at
# most 640 bytes total, so a declared Content-Length of 1024 (WITHIN
# MAX_BODY_BYTES) can NEVER be completed -- the handler MUST reach its
# absolute request deadline (request_timeout), never a framing/oversize/
# JSON refusal masquerading as a timeout. Bounds: T1 2.0s = 1.0 close +
# 1.0 margin; T2a/T2b 2.6s = 0.5 send + 1.0 drain + 1.1 margin; T2c 2.5s
# = 0.5 send + 2.0 margin; outer per-snippet watchdog timeout -k 5 90.
#
# Result protocol per test: primary assertions first, then the OK marker
# line, then finally-cleanup which prints CLEANUP-WARN lines on any
# bounded-join/termination failure. The bash wrapper FAILS a test whose
# output contains CLEANUP-WARN even if the OK marker is present: cleanup
# failure is reported separately and never counted as regression proof,
# and success is never claimed after a silently failed cleanup.
#
# Custody contract: the run creates its OWN genuinely new, empty,
# owner-private (0700, non-symlink) root via mktemp under the CALLER's
# TMPDIR, verifies that custody BEFORE any mkdir/trap/child write, records
# uid/mode/dev/inode and enforces the byte-wise AF_UNIX path budget, and
# removes only that root. Coordinator-authorized runs supply a private
# managed TMPDIR (never the system tmp).
#
# Layout / invocation contract: this file is written in the evidence
# controls/ directory but derives ROOT from its OWN location, so it is
# only runnable when placed tests/unit/ beside tests/lib/assert.sh (the
# tests/run.sh convention: plain bash, NO mandatory env). Future evidence
# runs must either (a) stage a BYTE-IDENTICAL copy into a correct-layout
# staging tree (tests/unit/ + tests/lib/assert.sh + lib/ + sbin/), or
# (b) wait for separate byte-identical promotion approval (NOT granted
# here). Never run this file from evidence controls/ with a fallback root.
# A missing assertion helper aborts setup visibly (exit 2).
#
# Optional evidence-run overrides (recorded, never mandatory):
#   WAKE_TEARDOWN_WAKED          alternate waked source (e.g. the
#                                authenticated archived pre-fix original)
#   WAKE_TEARDOWN_WAKED_SHA256   required exact SHA256 of that source
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$DIR/../.."
if [ ! -f "$DIR/../lib/assert.sh" ]; then
  echo "SETUP: assertion helper missing at $DIR/../lib/assert.sh (wrong layout; see staging contract)" >&2
  exit 2
fi
source "$DIR/../lib/assert.sh"

BIN="${WAKE_TEARDOWN_WAKED:-$ROOT/sbin/palwarden-waked}"
BIN_SHA_WANT="${WAKE_TEARDOWN_WAKED_SHA256:-}"
[ -f "$BIN" ] || { echo "SETUP: waked source missing: $BIN" >&2; exit 2; }
BIN_SHA="$(sha256sum "$BIN" | cut -d" " -f1)"
if [ -n "$BIN_SHA_WANT" ] && [ "$BIN_SHA" != "$BIN_SHA_WANT" ]; then
  echo "SETUP: waked sha256 $BIN_SHA != required $BIN_SHA_WANT" >&2
  exit 2
fi
echo "source: $BIN sha256=$BIN_SHA"

# --- creation custody (before any mkdir, trap or child write) --------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wake-teardown-XXXXXX")" \
  || { echo "SETUP: mktemp failed" >&2; exit 2; }
if [ ! -d "$WORK" ] || [ -L "$WORK" ]; then
  echo "SETUP: custody root is not a plain directory: $WORK" >&2; exit 2
fi
WORK_MODE="$(stat -c "%a" "$WORK")"
if [ "$WORK_MODE" != "700" ]; then
  echo "SETUP: custody root not owner-private (mode $WORK_MODE): $WORK" >&2
  exit 2
fi
if [ -n "$(ls -A "$WORK")" ]; then
  echo "SETUP: custody root is not empty: $WORK" >&2; exit 2
fi
WORK_ID="$(stat -c "dev=%d ino=%i uid=%u gid=%g mode=%a" "$WORK")"
echo "custody: root=$WORK $WORK_ID"

cleanup() { rm -rf -- "$WORK"; }
trap cleanup EXIT

# AF_UNIX sun_path budget: 107 usable bytes (108 with the NUL). R1A-04:
# the check is genuinely BYTE-wise via wc -c (${#p} counts CHARACTERS
# under a multibyte locale) and the exact full path must be pure ASCII,
# so the byte budget and the character budget coincide. The managed
# TMPDIR custody root is preserved; refusal stays a visible SETUP abort.
sockpath() {
  local p="$WORK/d/$1" n
  case "$p" in
    *[![:ascii:]]*)
      echo "SETUP: socket path must be pure ASCII: $p" >&2
      exit 2 ;;
  esac
  n="$(printf '%s' "$p" | wc -c)"
  if [ "$n" -gt 107 ]; then
    echo "SETUP: socket path too long (${n} bytes>107): $p" >&2
    exit 2
  fi
  printf "%s" "$p"
}
sockpath t2a.sock >/dev/null
sockpath t2b.sock >/dev/null
sockpath t3.sock >/dev/null
sockpath t4.sock >/dev/null
sockpath t5s.sock >/dev/null

SENTINEL="deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

PREAMBLE='
import json, os, socket, sys, threading, time, importlib.machinery, importlib.util
WORK = os.environ["WORK"]
SENTINEL = os.environ["SENTINEL"]
DRIBBLE_S = float(os.environ.get("RC1_DRIBBLE_S", "4.0"))
def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[loader.name] = mod
    loader.exec_module(mod)
    return mod
wd = load("palwarden_waked", os.environ["WAKED_BIN"])
import palwarden_wake_store as ws
BOOT = "11111111-2222-3333-4444-555555555555"
GEN = "a" * 32
clock = {"epoch": 1_800_000_000, "boottime": 10**12, "boot": BOOT}
def mk_store(state="state", **kw):
    opts = dict(epoch_fn=lambda: clock["epoch"],
                boottime_fn=lambda: clock["boottime"],
                boot_id_fn=lambda: clock["boot"])
    opts.update(kw)
    return ws.WakeStore(os.path.join(WORK, state), **opts)
def cfg(**kw):
    c = {"enabled": True, "socket_path": os.path.join(WORK, "d", "w.sock"),
         "state_dir": os.path.join(WORK, "state"), "credential": SENTINEL,
         "bot_label": "discord", "guild_id": "10",
         "player_window": 60, "aggregate_window": 120, "aggregate_count": 5}
    c.update(kw)
    return c
def snowflake(epoch_s):
    return str(((epoch_s * 1000 - 1420070400000) << 22) + 12345)
def post_bytes(body, auth="Bearer " + SENTINEL, path="/api/wake", cl=None,
               extra=b"", method=b"POST"):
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
def close_quietly(*socks):
    for s in socks:
        if s is None:
            continue
        try:
            s.close()
        except OSError:
            pass
def wait_until(pred, timeout, what):
    # Event/barrier observation, not a sleep scheduling guess. A failure
    # here is a SETUP error (labeled), never an intended RED.
    t0 = time.monotonic()
    while not pred():
        if time.monotonic() - t0 > timeout:
            raise AssertionError("SETUP: %s not observed within %.1fs"
                                 % (what, timeout))
        time.sleep(0.01)
def bounded_connect(path, bound, deadline_box):
    # R1A-03: the helper OWNS the socket until it returns. Callers can
    # only register via Owned AFTER this call, and the rpc s=None
    # finally cannot close a socket that raised inside the helper, so
    # EVERY risky operation runs under a try that closes the local
    # handle on any exception before re-raising the ORIGINAL error.
    # connect runs under the shared absolute deadline in deadline_box
    # (a one-element list holding the monotonic deadline).
    s = socket.socket(socket.AF_UNIX)
    try:
        deadline_box[0] = time.monotonic() + bound
        s.settimeout(max(0.01, deadline_box[0] - time.monotonic()))
        s.connect(path)
    except Exception:
        # close_quietly catches OSError, the only error class socket
        # .close() raises; the original exception always propagates.
        close_quietly(s)
        raise
    return s
def remaining(deadline_box):
    return deadline_box[0] - time.monotonic()
def recv_message(s, deadline_box, what):
    # Read ONE HTTP response under the caller-shared absolute deadline,
    # stopping at the ACTUAL parsed Content-Length (no arbitrary length
    # constants). Every recv uses the remaining budget, never a reset.
    data = b""
    head_end = -1
    cl = None
    while True:
        rem = remaining(deadline_box)
        if rem <= 0:
            raise AssertionError("SETUP: %s absolute budget exhausted" % what)
        s.settimeout(rem)
        try:
            c = s.recv(65536)
        except socket.timeout:
            raise AssertionError("SETUP: %s recv timeout" % what)
        if not c:
            break
        data += c
        if head_end < 0:
            head_end = data.find(b"\r\n\r\n")
            if head_end >= 0:
                for line in data[:head_end].split(b"\r\n")[1:]:
                    name, sep, val = line.partition(b":")
                    if name.strip().lower() == b"content-length":
                        cl = int(val.strip())
        if cl is not None and len(data) >= head_end + 4 + cl:
            break
    return data
def rpc(sock_path, raw, bound=3.0):
    # ONE absolute deadline shared across connect, send and EVERY recv:
    # resetting the timeout per recv is not a total bound. The observed
    # elapsed time is asserted AFTER the final operation.
    box = [0.0]
    t_start = time.monotonic()
    s = None
    try:
        s = bounded_connect(sock_path, bound, box)
        s.settimeout(max(0.01, remaining(box)))
        s.sendall(raw)
        data = b""
        while True:
            rem = remaining(box)
            if rem <= 0:
                raise AssertionError("rpc budget exhausted before EOF")
            s.settimeout(rem)
            try:
                chunk = s.recv(65536)
            except socket.timeout:
                raise AssertionError("rpc response timeout (bound %.1fs)"
                                     % bound)
            if not chunk:
                break
            data += chunk
        elapsed = time.monotonic() - t_start
        assert elapsed <= bound, ("rpc overran its absolute bound: %.2f > %.2f"
                                  % (elapsed, bound))
        return data, elapsed
    finally:
        close_quietly(s)
def job_files():
    d = os.path.join(WORK, "jobs")
    return sorted(f for f in os.listdir(d) if f.endswith(".json")) \
        if os.path.isdir(d) else []
def new_events():
    lock = threading.Lock()
    ev = []
    def log_fn(code):
        with lock:
            ev.append(code)
    return ev, log_fn
def stub_admission(events):
    # Reject-by-default admission recorder (SIMULATED gate): proves no
    # teardown probe reaches the wake gate. Never touches lifecycle/store.
    def admission(iid, guild, user, epoch):
        events.append("ADMISSION_CALLED")
        return {"outcome": "refused", "code": "refused_busy",
                "receipt": None, "retry_after_seconds": None}
    return admission
class Owned:
    # Creation-custody registry: every socket/writer/daemon is registered
    # at the moment of creation and released in reverse order under
    # finally, so a raise during any phase wait cannot leak handles.
    # release() RETURNS cleanup warnings; the snippet prints them as
    # CLEANUP-WARN lines so primary failures and cleanup failures stay
    # separate and success is never claimed after failed cleanup.
    def __init__(self):
        self.items = []
    def sock(self, s):
        self.items.append(("sock", s))
        return s
    def writer(self, w):
        self.items.append(("writer", w))
        return w
    def daemon(self, d, th):
        self.items.append(("daemon", d, th))
        return d, th
    def release(self):
        warns = []
        for item in reversed(self.items):
            kind = item[0]
            try:
                if kind == "sock":
                    item[1].close()
                elif kind == "writer":
                    item[1].stop()
                    if not item[1].join(6):
                        warns.append("writer still alive after bounded join")
                else:
                    d = item[1]
                    th = item[2]
                    # R3-01: the accept thread can be blocked INSIDE
                    # d._listener.accept() (serve_forever:768). stop()
                    # -> _release_bind() closes the listener from THIS
                    # thread, and close() alone does not reliably
                    # unblock a concurrent accept on Linux -- exactly
                    # the captured diagnosis stack. BEFORE stop(),
                    # shutdown(SHUT_RDWR) the OWN listener of this
                    # exact creation-registered daemon (registered in
                    # make_daemon right after the private bind; never
                    # a host/production/unregistered socket lookup),
                    # so the blocked accept raises OSError and
                    # serve_forever returns. Fixture-side teardown
                    # only, AFTER every primary observation: release
                    # runs under the snippet finally, past the marker.
                    listener = d._listener
                    if listener is not None:
                        try:
                            listener.shutdown(socket.SHUT_RDWR)
                        except OSError:
                            # Already closed or shut down: best-effort
                            # unblock only. Swallowed here it cannot
                            # mask a primary error (release runs under
                            # finally; warnings are reported
                            # separately) and cannot fake cleanup
                            # success: the bounded join + is_alive
                            # checks below still warn if the accept
                            # thread did not exit. stop() and the join
                            # below run regardless of this outcome.
                            pass
                    d.stop()
                    try:
                        th.join(3)
                    except RuntimeError:
                        pass  # never started (partial init)
                    if th.is_alive():
                        warns.append("daemon thread alive after stop+join")
            except OSError as exc:
                warns.append("%s during %s cleanup"
                             % (type(exc).__name__, kind))
        return warns
def make_daemon(res, store, sock_name, events, log_fn, **kw):
    opts = dict(socket_dir_uid=os.getuid(), socket_dir_gid=os.getgid(),
                socket_gid=os.getgid(), max_handlers=1, deadline_s=0.4,
                log_fn=log_fn, admission=stub_admission(events))
    opts.update(kw)
    path = os.path.join(WORK, "d", sock_name)
    d = wd.WakeDaemon(cfg(socket_path=path), store, **opts)
    try:
        d.bind()
    except Exception:
        # partially initialized: release the bind/lock fds, then re-raise
        try:
            d.stop()
        except OSError:
            pass
        raise
    th = threading.Thread(target=d.serve_forever, daemon=True)
    # registered BEFORE start so release() covers a failed start too
    res.daemon(d, th)
    th.start()
    return d, th, path
class Writer:
    # Hostile writer with its OWN bounds: per-send remaining-deadline
    # check, a socket send timeout so a blocking send can never hang the
    # test, an explicit stop signal, and explicit phase observations
    # (started / finished-naturally(budget) / stopped / send-error /
    # eof-sent). It NEVER closes or shuts down its socket: no EOF unless
    # the test itself sends one.
    def __init__(self, sock, chunk, period=0.05, duration=None,
                 daemon=True, send_timeout=0.5):
        duration = DRIBBLE_S if duration is None else duration
        self.sock, self.chunk, self.period = sock, chunk, period
        self.end = time.monotonic() + duration
        self.stop_flag = threading.Event()
        self.started = False
        self.finished = False
        self.stopped = False
        self.eof_sent = False
        self.n = 0
        self.first_at = None
        self.last_at = None
        self.reason = None
        sock.settimeout(send_timeout)
        self.thread = threading.Thread(target=self.run, daemon=daemon)
    def start(self):
        self.thread.start()
        return self
    def run(self):
        try:
            while True:
                if self.stop_flag.is_set():
                    self.stopped = True
                    self.reason = "stopped"
                    return
                rem = self.end - time.monotonic()
                if rem <= 0:
                    self.finished = True
                    self.reason = "budget"
                    return
                try:
                    self.sock.sendall(self.chunk)
                except OSError:
                    self.reason = "send-error"
                    return
                now = time.monotonic()
                self.n += 1
                if self.first_at is None:
                    self.started = True
                    self.first_at = now
                self.last_at = now
                if self.stop_flag.wait(min(self.period, rem)):
                    self.stopped = True
                    self.reason = "stopped"
                    return
        except Exception:
            self.reason = "unexpected"
    def stop(self):
        self.stop_flag.set()
    def join(self, timeout):
        # join() always returns None (threading.py:1067): inspect
        # is_alive() afterwards and return THAT.
        self.thread.join(timeout)
        return not self.thread.is_alive()
def handler_threads(d):
    # P1: threading.Thread exposes NO public .target attribute. The
    # installed stdlib stores the constructor target as self._target
    # (/usr/lib/python3.13/threading.py:906) and _MainThread stores
    # _target=None (:1353), so getattr with a None default is safe for
    # EVERY thread including main. Bound-method equality compares
    # __self__/__func__, so re-reading d._handled_connection compares
    # True for threads the accept loop actually admitted. This observes
    # occupancy WITHOUT ever stealing the handler semaphore permit and
    # without replacing any product cap/helper path.
    want = d._handled_connection
    found = []
    for t in threading.enumerate():
        tgt = getattr(t, "_target", None)
        if tgt is None:
            continue
        try:
            if tgt == want:
                found.append(t)
        except Exception:
            continue
    return found
def occupy_slot(res, d, path):
    # Occupy the single handler slot with a REAL incomplete request:
    # declared Content-Length 1024 (WITHIN MAX_BODY_BYTES) while the
    # writer can send at most 640 bytes in its whole finite lifetime, so
    # the body NEVER completes and the handler MUST reach its absolute
    # request deadline (request_timeout) -- never framing/oversize/JSON
    # refusal. Slot occupancy is PROVEN by the admitted handler thread
    # (permit already consumed), not by a sleep guess. Both handles are
    # registered BEFORE any phase wait, so a raise cannot leak them.
    box = [0.0]
    t_start = time.monotonic()
    s = res.sock(socket.socket(socket.AF_UNIX))
    box[0] = t_start + 2.0
    s.settimeout(max(0.01, box[0] - time.monotonic()))
    s.connect(path)
    head = post_bytes(body_json(), cl=1024)
    s.settimeout(max(0.01, box[0] - time.monotonic()))
    s.sendall(head[:head.index(b"\r\n\r\n") + 4])
    w = res.writer(Writer(s, b"y" * 8).start())
    wait_until(lambda: len(handler_threads(d)) >= 1, 1.0,
               "handler thread admitted (slot acquired)")
    wait_until(lambda: w.started, 1.0, "occupier first byte")
    el = time.monotonic() - t_start
    assert el <= 2.0, "SETUP: occupy exchange took %.2fs > 2.0s bound" % el
    return s, w
def drain_sinks(ev):
    # Effect sink checked for EVERY daemon case: no admission call, no
    # wake publication, no unexpected event codes.
    assert "ADMISSION_CALLED" not in ev, ev
    assert job_files() == [], job_files()
    allowed = {"request_timeout", "handler_overflow", "request_served",
               "request_refused", "client_disconnect", "framing_refused",
               "headers_overflow", "handler_error"}
    assert set(ev) <= allowed, ev
'

py() {
  # Clean shell initialization: no inherited environment beyond the explicit
  # fixture variables; TMPDIR is passed through so any child mktemp stays
  # inside our custody root; bounded by an outer watchdog.
  env -i PATH=/usr/bin:/bin HOME="$WORK" TMPDIR="$WORK" \
      WORK="$WORK" SENTINEL="$SENTINEL" WAKED_BIN="$BIN" \
      PYTHONPATH="$ROOT/lib" PALWARDEN_JOBS_DIR="$WORK/jobs" \
      PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lc" \
      PALWARDEN_LIFECYCLE_LOCK="$WORK/lc.lock" \
      RC1_DRIBBLE_S="${RC1_DRIBBLE_S:-4.0}" \
      timeout -k 5 90 python3 -c "$PREAMBLE$1"
}

# report <name> <rc> <out>: R1A-02. PASS requires child rc 0 AND the
# intended marker; a marker printed before finally can never conceal a
# nonzero exit or a watchdog kill. Watchdog status (timeout: 124/137), a
# post-marker nonzero exit, SETUP text and CLEANUP-WARN each fail under
# their own distinct label; an intended RED stays a plain rc!=0 failure.
report() {
  local name="$1" rc="$2" out="$3" marker="$4"
  case "$out" in
    *CLEANUP-WARN*)
      fail "$name cleanup failure (separate from primary, rc=$rc): $out" ;;
    *SETUP:*)
      fail "$name SETUP failure (rc=$rc; not intended RED): $out" ;;
    *)
      if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        fail "$name watchdog status $rc (marker never overrides): $out"
      elif [ "$rc" -ne 0 ]; then
        case "$out" in
          *"$marker"*)
            fail "$name printed marker yet exited rc=$rc (post-marker failure; never GREEN): $out" ;;
          *)
            fail "$name (rc=$rc): $out" ;;
        esac
      else
        case "$out" in
          *"$marker"*) echo "  $out"; pass ;;
          *) fail "$name marker missing with rc=0: $out" ;;
        esac
      fi ;;
  esac
}

mkdir -p "$WORK/d"; chmod 750 "$WORK/d"
mkdir -p "$WORK/lc" "$WORK/jobs"
python3 -c 'import json,sys; json.dump({"status":"idle","generation":"a"*32,
  "operation": None, "updated_at": "now"}, open(sys.argv[1], "w"))' \
  "$WORK/lc/state.json"

# =========================================================================
# T1. REAL socketpair total bound + ACTIVE-WRITER PROOF (P4): writer phase
#     is snapshotted immediately BEFORE the actual close (active, not
#     finished, no EOF) and AFTER it distinguishes still-active from a
#     close-INDUCED send-error exit; natural budget completion before the
#     close boundary would mean the close overran the writer budget and is
#     caught by the total-bound assert. Actual counts and timestamps are
#     printed. (Old code: drains until the finite dribble ends, dt ~= 4.2s:
#     intended RED on the total bound.)
# =========================================================================
out="$(py '
BOUND = 2.0  # CLOSE_DEADLINE_S 1.0 + 1.0 scheduling margin
res = Owned()
try:
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    res.sock(a)
    res.sock(b)
    w = res.writer(Writer(b, b"x" * 64, duration=4.0).start())
    wait_until(lambda: w.started, 2.0, "T1 writer start")
    pre = (w.thread.is_alive(), w.n, w.finished, w.reason, w.eof_sent)
    assert pre[0] and not pre[2] and pre[3] is None and not pre[4] \
        and pre[1] > 0, ("SETUP: writer not active immediately before "
                         "close: %r" % (pre,))
    t0 = time.monotonic()
    wd._close_quietly(a)
    dt = time.monotonic() - t0
    snap = (w.thread.is_alive(), w.n, w.reason, w.last_at, w.eof_sent)
    assert dt <= BOUND, ("T1 total-bound failure: close took %.2fs > %.1fs "
                         "(writer sent %d chunks; old EOF-drain behavior)"
                         % (dt, BOUND, snap[1]))
    assert not snap[4], "writer must never send EOF"
    active_at_boundary = snap[0] or (snap[3] is not None and snap[3] >= t0) \
        or (snap[2] == "send-error" and snap[1] > pre[1])
    assert active_at_boundary, ("no input activity up to the close "
                                "boundary: pre=%r snap=%r" % (pre, snap))
    assert snap[2] in (None, "send-error"), \
        ("writer ended by %r before observation: natural completion "
         "before close means the close overran the writer budget"
         % snap[2])
    print("T1-OK dt=%.2f pre_n=%d snap_n=%d reason=%r alive=%s"
          % (dt, pre[1], snap[1], snap[2], snap[0]))
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t1=$?
report "T1 bounded teardown" "$rc_t1" "$out" "T1-OK"

# =========================================================================
# T1e. Retained positive: a GENUINE normal EOF (peer really closed) still
#     ends the drain promptly. REAL socketpair. Must pass before AND after.
# =========================================================================
out="$(py '
res = Owned()
try:
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    res.sock(a)
    res.sock(b)
    b.close()  # genuine EOF: the peer is really gone
    t0 = time.monotonic()
    wd._close_quietly(a)
    dt = time.monotonic() - t0
    assert dt < 0.5, "EOF drain not prompt: %.2fs" % dt
    print("T1E-OK dt=%.3f" % dt)
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t1e=$?
report "T1e normal EOF" "$rc_t1e" "$out" "T1E-OK"

# =========================================================================
# T2a. REAL overflow accept progress, non-reading response peer: with the
#     slot OCCUPIED (admitted-handler-thread proven) a hostile overflow
#     peer floods input bytes and never reads. The accept thread must
#     progress within the absolute bound and a legitimate request must be
#     served; the FINAL elapsed INCLUDING the last successful RPC is
#     asserted <= BOUND, and no attempt may start unless it fits the
#     remaining budget (no floor that extends the deadline). Mechanism
#     note (honest labeling): the small fixed 503 normally FITS the
#     independent server->client buffer, so this control pins the OLD
#     accept thread via the EOF drain, not via send backpressure; send
#     backpressure is proven separately in T2c.
#     (Old code: accept pinned ~4s -> intended RED.)
# =========================================================================
out="$(py '
BOUND = 2.6  # send 0.5 + drain 1.0 + 1.1 scheduling margin
res = Owned()
ev, log_fn = new_events()
store = mk_store()
try:
    d, th, path = make_daemon(res, store, "t2a.sock", ev, log_fn)
    s1, w1 = occupy_slot(res, d, path)
    box = [0.0]
    s2 = res.sock(bounded_connect(path, 2.0, box))
    w2 = res.writer(Writer(s2, b"z" * 4096, period=0.0).start())
    t0 = time.monotonic()
    status = None
    while True:
        rem = BOUND - (time.monotonic() - t0)
        if rem <= 0.2:  # never start an attempt that cannot fit
            break
        try:
            raw, _ = rpc(path, get_bytes("/api/wake/" + "cc" * 16),
                         bound=min(1.0, rem))
            status, obj, _ = parse_response(raw)
            if status == 404 and obj["code"] == "unknown_receipt":
                break
        except (AssertionError, OSError):
            status = None
        time.sleep(0.05)
    dt = time.monotonic() - t0
    assert status == 404, ("legitimate request not served within bound "
                           "(%.1fs, last=%r) -- accept pinned by overflow "
                           "EOF drain" % (dt, status))
    assert dt <= BOUND, ("T2a final elapsed %.2fs exceeded BOUND %.1f "
                         "including last operation" % (dt, BOUND))
    wait_until(lambda: "handler_overflow" in ev, 2.0,
               "handler_overflow event")
    drain_sinks(ev)
    print("T2A-OK dt=%.2f" % dt)
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t2a=$?
report "T2a overflow accept progress" "$rc_t2a" "$out" "T2A-OK"

# =========================================================================
# T2b. REAL overflow accept path, drain variant: the hostile peer READS
#     the fixed 503 under ONE absolute connect+recv deadline (stop at the
#     ACTUAL parsed Content-Length, elapsed asserted), then dribbles
#     unread bytes faster than the idle timeout past every bound. Accept
#     must still progress; final elapsed INCLUDING the last successful
#     RPC is asserted <= BOUND. (Old code: EOF drain in the accept thread
#     pins it ~4s.)
# =========================================================================
out="$(py '
BOUND = 2.6
res = Owned()
ev, log_fn = new_events()
store = mk_store("state2")
try:
    d, th, path = make_daemon(res, store, "t2b.sock", ev, log_fn)
    s1, w1 = occupy_slot(res, d, path)
    box = [0.0]
    t_ref = time.monotonic()
    box[0] = t_ref + 3.0
    s2 = res.sock(bounded_connect(path, 3.0, box))
    refusal = recv_message(s2, box, "T2b refusal")
    el = time.monotonic() - t_ref
    assert el <= 3.0, "T2b refusal exchange took %.2fs > 3.0s bound" % el
    assert b"503" in refusal.split(b"\r\n")[0], refusal[:80]
    w2 = res.writer(Writer(s2, b"z" * 16).start())  # dribble AFTER refusal
    t0 = time.monotonic()
    status = None
    while True:
        rem = BOUND - (time.monotonic() - t0)
        if rem <= 0.2:
            break
        try:
            raw, _ = rpc(path, get_bytes("/api/wake/" + "cc" * 16),
                         bound=min(1.0, rem))
            status, obj, _ = parse_response(raw)
            if status == 404 and obj["code"] == "unknown_receipt":
                break
        except (AssertionError, OSError):
            status = None
        time.sleep(0.05)
    dt = time.monotonic() - t0
    assert status == 404, ("accept pinned by dribbling overflow peer "
                           "(%.1fs, last=%r)" % (dt, status))
    assert dt <= BOUND, ("T2b final elapsed %.2fs exceeded BOUND %.1f "
                         "including last operation" % (dt, BOUND))
    wait_until(lambda: "handler_overflow" in ev, 2.0,
               "handler_overflow event")
    drain_sinks(ev)
    print("T2B-OK dt=%.2f refusal_len=%d" % (dt, len(refusal)))
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t2b=$?
report "T2b overflow drain bound" "$rc_t2b" "$out" "T2B-OK"

# =========================================================================
# T2c. SEPARATE REAL server-outgoing backpressure control (no daemon):
#     prefill an OWNED socketpair SERVER send queue to DEMONSTRATED
#     would-block (peer never reads), restore the intended infinite
#     blocking state, then call the ACTUAL _send_response with the ACTUAL
#     fixed 503 response and prove a bounded return WHILE the pressure
#     remains. P2: the bounded-return fact is snapshotted BEFORE any
#     cleanup; release uses shutdown(SHUT_WR) then close on the OWNED
#     socket (close alone is not a portable unblock of a blocked send);
#     join() returns None, so is_alive() is inspected afterwards. The
#     primary intended RED assert runs before the cleanup assert, and a
#     cleanup failure is reported separately, never as regression proof.
# =========================================================================
out="$(py '
BOUND = 2.5  # SEND_TIMEOUT_S 0.5 + 2.0 scheduling margin
res = Owned()
t = None
try:
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    res.sock(a)
    res.sock(b)
    a.setblocking(False)
    prefilled = 0
    try:
        while True:
            prefilled += a.send(b"p" * 65536)
    except BlockingIOError:
        pass
    assert prefilled > 0, "SETUP: prefill filled nothing (queue not bounded?)"
    a.setblocking(True)  # intended state: fresh overflow conn had NO timeout
    resp = wd._response(503, "unavailable", False)  # ACTUAL fixed response
    done = {"returned": False}
    def send_once():
        wd._send_response(a, *resp)
        done["returned"] = True
    t = threading.Thread(target=send_once, daemon=False)
    t0 = time.monotonic()
    t.start()
    t.join(BOUND)  # join returns None; is_alive inspected below
    dt = time.monotonic() - t0
    returned = done["returned"]  # snapshot BEFORE any release/cleanup
    try:
        a.shutdown(socket.SHUT_WR)  # release primitive for a blocked send
    except OSError:
        pass
    close_quietly(a)
    t.join(5)
    cleanup_alive = t.is_alive()
    assert returned, ("send-budget RED: actual _send_response did not "
                      "return within %.1fs while the peer never read "
                      "(prefilled=%d bytes) -- unbounded sendall"
                      % (BOUND, prefilled))
    assert dt <= BOUND, "SETUP: observed %.2fs exceeded bound" % dt
    assert not cleanup_alive, ("CLEANUP-WARN: send thread alive after "
                               "owned shutdown/close + bounded join")
    print("T2C-OK dt=%.2f prefilled=%d" % (dt, prefilled))
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t2c=$?
report "T2c outgoing send backpressure bound" "$rc_t2c" "$out" "T2C-OK"

# =========================================================================
# T3. REAL slot lifetime through REAL teardown: _handled_connection must
#     hold the semaphore THROUGH the bounded drain (actual handler-finally
#     semantics) and release it exactly once afterwards. Observed via the
#     real semaphore: held during teardown, a new request overflow-refused
#     (503 + handler_overflow), capacity recovers to exactly max_handlers
#     (one acquire succeeds, the next fails -- no double release), then a
#     legitimate request is served. Handler census uses the P1 stored-
#     target observation. Join results are checked (never discarded).
#     (Old code: slot released BEFORE the drain -> behavioral RED.)
# =========================================================================
out="$(py '
res = Owned()
ev, log_fn = new_events()
store = mk_store("state3")
try:
    d, th, path = make_daemon(res, store, "t3.sock", ev, log_fn)
    sa, wa = occupy_slot(res, d, path)
    wait_until(lambda: "request_timeout" in ev, 2.0,
               "handler request_timeout (teardown entry)")
    held = not d._slots.acquire(blocking=False)
    if not held:
        d._slots.release()
    assert held, ("slot released before teardown completed "
                  "(old finally order)")
    raw, _ = rpc(path, get_bytes("/api/wake/" + "dd" * 16), bound=3.0)
    status, obj, _ = parse_response(raw)
    assert status == 503 and obj["code"] == "unavailable", \
        ("new request not overflow-refused during teardown: %r %r"
         % (status, obj))
    wait_until(lambda: "handler_overflow" in ev, 2.0,
               "handler_overflow event")
    census = handler_threads(d)
    assert len(census) <= 1, \
        ("admitted handler threads above cap during teardown: %r"
         % [t.name for t in census])
    if not wa.join(8):
        raise AssertionError("SETUP: occupier writer did not finish "
                             "within bounded join")
    got = d._slots.acquire(timeout=4.0)
    assert got, "handler cap never recovered (slot leak)"
    assert not d._slots.acquire(blocking=False), \
        "capacity inflated: double release"
    d._slots.release()
    raw, _ = rpc(path, get_bytes("/api/wake/" + "ee" * 16), bound=3.0)
    status, obj, _ = parse_response(raw)
    assert status == 404, "capacity not usable after recovery: %r" % status
    drain_sinks(ev)
    print("T3-OK census=%d" % len(census))
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t3=$?
report "T3 slot-through-teardown cap" "$rc_t3" "$out" "T3-OK"

# =========================================================================
# T4. Retained green behavior (must pass BEFORE and AFTER the repair):
#     normal EOF roundtrip, queued fixed refusal delivered to a READING
#     peer, _send_response exception path to a gone peer, and zero wake
#     publication by any teardown probe. Every exchange runs under an
#     absolute deadline with an observed-elapsed assert; every handle is
#     registered at creation. REAL AF_UNIX; labeled.
# =========================================================================
out="$(py '
res = Owned()
ev, log_fn = new_events()
store = mk_store("state4")
try:
    d, th, path = make_daemon(res, store, "t4.sock", ev, log_fn,
                              max_handlers=2)
    raw, _ = rpc(path, get_bytes("/api/wake/" + "ab" * 16), bound=3.0)
    status, obj, head = parse_response(raw)
    assert status == 404 and obj["code"] == "unknown_receipt", (status, obj)
    assert b"Connection: close" in head
    # Peer EOF can arrive before the handler releases its slot in finally.
    # Do not let the next pair race with the normal roundtrip teardown.
    wait_until(lambda: not handler_threads(d), 1.0,
               "normal roundtrip handler finished releasing its slot")
    # queued fixed refusal to a READING overflow peer: occupy both slots
    t0 = time.monotonic()
    box0 = [t0 + 2.0]
    s1 = res.sock(socket.socket(socket.AF_UNIX))
    s2 = res.sock(socket.socket(socket.AF_UNIX))
    s1.settimeout(max(0.01, box0[0] - time.monotonic())); s1.connect(path)
    s2.settimeout(max(0.01, box0[0] - time.monotonic())); s2.connect(path)
    headb = post_bytes(body_json())
    hb = headb[:headb.index(b"\r\n\r\n") + 4]
    s1.settimeout(max(0.01, box0[0] - time.monotonic())); s1.sendall(hb)
    s2.settimeout(max(0.01, box0[0] - time.monotonic())); s2.sendall(hb)
    el = time.monotonic() - t0
    assert el <= 2.0, "T4 occupy exchange took %.2fs > 2.0s bound" % el
    wait_until(lambda: len(handler_threads(d)) >= 2, 1.0,
               "both handler threads admitted (both slots held)")
    box = [0.0]
    t_ref = time.monotonic()
    s3 = res.sock(bounded_connect(path, 3.0, box))
    data = recv_message(s3, box, "T4 refusal")
    el = time.monotonic() - t_ref
    assert el <= 3.0, "T4 refusal exchange took %.2fs > 3.0s bound" % el
    status, obj, _ = parse_response(data)
    assert status == 503 and obj["code"] == "unavailable", (status, obj)
    # _send_response exception path: peer already gone -> no raise
    t_ref = time.monotonic()
    boxd = [t_ref + 2.0]
    dead = res.sock(socket.socket(socket.AF_UNIX))
    dead.settimeout(max(0.01, boxd[0] - time.monotonic()))
    dead.connect(path)
    resp = wd._response(503, "unavailable", False)
    dead.close()
    wd._send_response(dead, *resp)   # must not raise
    el = time.monotonic() - t_ref
    assert el <= 2.0, "T4 dead-peer exchange took %.2fs" % el
    drain_sinks(ev)
    print("T4-OK")
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t4=$?
report "T4 retained behavior" "$rc_t4" "$out" "T4-OK"

# =========================================================================
# T5. Exception-path hardening (RED before the repair, GREEN after): close
#     must execute even when shutdown/settimeout/recv raise, and
#     _close_quietly must not raise for an already-closed REAL socket.
#     The BoomSock case is a SIMULATED socket object (labeled); the closed
#     socket and socketpair cases are REAL. All REAL handles registered.
# =========================================================================
out="$(py '
res = Owned()
try:
    # REAL: already-closed socket -> no raise, close idempotent
    dead = res.sock(socket.socket(socket.AF_UNIX))
    dead.bind(os.path.join(WORK, "d", "t5s.sock"))
    dead.close()
    wd._close_quietly(dead)              # must not raise
    # REAL socketpair: normal path still closes
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    res.sock(a)
    res.sock(b)
    wd._close_quietly(a)
    try:
        a.recv(16)
        raise AssertionError("socket still open after close")
    except OSError:
        pass
    # SIMULATED raising socket (labeled): every phase raises OSError;
    # close must still execute and _close_quietly must not raise.
    class BoomSock:
        def __init__(self):
            self.close_calls = 0
        def shutdown(self, how):
            raise OSError("boom shutdown")
        def settimeout(self, t):
            raise OSError("boom settimeout")
        def recv(self, n):
            raise OSError("boom recv")
        def close(self):
            self.close_calls += 1
    boom = BoomSock()
    wd._close_quietly(boom)              # must not raise
    assert boom.close_calls >= 1, "close did not execute under exceptions"
    print("T5-OK")
finally:
    for wmsg in res.release():
        print("CLEANUP-WARN:", wmsg)
' 2>&1)"
rc_t5=$?
report "T5 exception-path close" "$rc_t5" "$out" "T5-OK"

assert_report
