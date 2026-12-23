#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# Integration acceptance: idle-shutdown & knock-wake (plan Task 11, spec §9).
#
# Isolated scenarios (S5c): fresh RANDOM image tag / container / project /
# volume names and a free loopback port, all collision-checked BEFORE any
# mutation — a taken name fails setup, it is never adopted or removed. The
# committed fake-server fixture is copied into private scratch before any
# container may write through the bind mount. Cleanup removes only the IDs
# recorded as created by this run (tests/lib/integration.sh). Reuses the
# inspected fixtures: the fake game (which really binds UDP 8211 while
# running) and the REST stub (schema-correct /v1/api/players;
# PALWORLD_STUB_PLAYERS=0 = positive empty evidence). Requires docker +
# docker compose and an exported TMPDIR (private scratch; host /tmp refused).
# Slow by design: the idle scenario waits on REAL elapsed eligibility (uptime
# AND observed-empty both covering the seeded minute) — aging identity rows is
# not sufficient.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"
# shellcheck source=tests/lib/integration.sh
source "$DIR/../lib/integration.sh"

itest_scratch pw-itest-idle >/dev/null \
  || { echo "setup: export TMPDIR to a private scratch first (host /tmp is not used)" >&2; exit 1; }
SCRATCH="$ITEST_SCRATCH"
RUN="$(itest_id)"
IMG="pw-itest-idle-$RUN"
C="pw-itest-idle-$RUN-a"
PROJECT="pw-itest-idle-$RUN"
OPS_VOL="pw-itest-idle-$RUN-ops"
FAKE_SRC="$REPO/tests/fixtures/fake-server"
STUB="$REPO/tests/fixtures/rest-stub.py"
PW_IT="not-a-real-admin-password"
trap itest_cleanup EXIT

# Collision checks BEFORE any mutation; nothing pre-existing is adopted/removed.
itest_reserve_image "$IMG" || { echo "setup: image tag already exists: $IMG" >&2; exit 1; }
itest_reserve_container "$C" || { echo "setup: container name already exists: $C" >&2; exit 1; }
itest_reserve_project "$PROJECT" || { echo "setup: compose project already exists: $PROJECT" >&2; exit 1; }
itest_track_project "$PROJECT"   # reservation bookkeeping ONLY — scenario 5's
                                 # compose resources are registered individually
                                 # (network ID, container ID, volume token) as
                                 # they are created; a live label scan grants
                                 # no deletion authority (S5C-02)
itest_reserve_volume "$OPS_VOL" || { echo "setup: ops volume already exists: $OPS_VOL" >&2; exit 1; }
HOSTPORT="$(itest_free_port)" || { echo "setup: no free loopback port" >&2; exit 1; }

# The entrypoint WRITES applied config into the server tree, so the committed
# fixture is copied first: a writable bind mount of the repo path would let a
# root container mutate (or later force-delete) committed source.
# run_c: reserve the name, launch detached, record the ACTUAL created id.
run_c() { local name="$1"; shift; itest_run "$name" "$@" >/dev/null; }
svc_state() { docker exec "$1" s6-svstat /run/service/"$2" 2>/dev/null | awk '{print $1}'; }
wait_svc() { # name svc up|down deadline_s
  local i=0; until [ "$(svc_state "$1" "$2")" = "$3" ]; do i=$((i+1)); [ "$i" -gt "$4" ] && return 1; sleep 1; done; }
knock_holds() { # container: is the knock daemon's pid the UDP 8211 holder?
  local kp; kp="$(docker exec -u root "$1" s6-svstat /run/service/palworld-knock 2>/dev/null | sed -n 's/.*pid \([0-9]*\).*/\1/p')"
  [ -n "$kp" ] && port_holders "$1" 8211 | grep -q "pid=${kp}[,)]"
}
udp_send() { python3 -c "import socket,sys; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(2); s.sendto(sys.argv[3].encode(),('127.0.0.1',int(sys.argv[2])))" _ "$1" "$2"; }
port_holders() { docker exec -u root "$1" python3 -c 'import subprocess,re,sys
out=subprocess.run(["ss","-lunp"],capture_output=True,text=True).stdout
print(" ".join(l for l in out.splitlines() if re.search(r":"+sys.argv[1]+r"\s", l)))' "$2" 2>/dev/null || true; }
# ss -p can hide other users' process IDs on hosted Docker. As the game
# user, match the supervised process's file descriptors to the kernel's
# UDP entries and refuse any additional socket bound to the same port.
game_owns_udp() { docker exec -u steam "$1" python3 -c '
from pathlib import Path
import sys

pid, port = sys.argv[1], int(sys.argv[2])
bound = []
for table in ("udp", "udp6"):
    for row in Path(f"/proc/net/{table}").read_text().splitlines()[1:]:
        fields = row.split()
        if int(fields[1].rsplit(":", 1)[1], 16) == port:
            bound.append(f"socket:[{fields[9]}]")
if len(bound) != 1:
    sys.exit(1)
for descriptor in Path(f"/proc/{pid}/fd").iterdir():
    try:
        if str(descriptor.readlink()) == bound[0]:
            sys.exit(0)
    except FileNotFoundError:
        continue
sys.exit(1)' "$2" "$3" 2>/dev/null; }
webui_creds() { # name -> sets WU WP WT
  WU="$(docker exec "$1" sed -n 's/^WEBUI_USER="\(.*\)"$/\1/p' /etc/palworld/webui.env)"
  WP="$(docker exec "$1" sed -n 's/^WEBUI_PASSWORD="\(.*\)"$/\1/p' /etc/palworld/webui.env)"
  WT="$(docker exec "$1" sed -n 's/^WEBUI_TOKEN="\(.*\)"$/\1/p' /etc/palworld/webui.env)"
}
api() { local name="$1"; shift; docker exec "$name" curl -s "$@"; }

# json_field <body> <dotted.path> — parse the API envelope and print ONE
# field (raw, newline-free). Typed assertions go through this: the job body
# echoes request params (reason, wake_generation, ...), so a whole-body
# substring match can never prove WHICH field carried the evidence.
json_field() {
  python3 -c 'import json,sys
try:
    node = json.loads(sys.argv[1])
except ValueError:
    sys.exit(0)
for part in sys.argv[2].split("."):
    if not isinstance(node, dict):
        sys.exit(0)
    node = node.get(part)
if node is not None:
    print(node, end="")' "$1" "$2"
}
wait_job() { # name job_id deadline -> final state
  local st=""
  for _ in $(seq 1 "$3"); do
    st="$(api "$1" -u "$WU:$WP" "http://127.0.0.1:8088/api/jobs/$2" | sed -n 's/.*"state": "\([a-z]*\)".*/\1/p' | head -1)"
    case "$st" in queued|running|"") sleep 1 ;; *) echo "$st"; return ;; esac
  done
  echo "$st"; }

head -c 2 "$FAKE_SRC/Pal/Binaries/Linux/PalServer-Linux-Shipping" | grep -q '#!' \
  || { fail "fixture is not the fake script (SteamCMD debris in $FAKE_SRC? git clean that dir)"; assert_report; exit 1; }
itest_copy_fixture "$FAKE_SRC" "$SCRATCH/fake-server" \
  || { fail "could not copy the fixture into scratch"; assert_report; exit 1; }
FAKE="$SCRATCH/fake-server"
# UPDATE_ON_START=false still requires a verified local Steam payload.
seed_fixture_manifest() {
  mkdir -p "$1/steamapps" &&
    printf '"AppState"\n{\n\t"appid" "2394010"\n\t"StateFlags" "4"\n\t"buildid" "100"\n}\n' \
      > "$1/steamapps/appmanifest_2394010.acf"
}
seed_fixture_manifest "$FAKE" \
  || { fail 'could not seed the fake install manifest'; assert_report; exit 1; }

echo "  building $IMG ..."
docker build -q -f "$REPO/docker/Dockerfile" -t "$IMG" "$REPO" >/dev/null 2>&1 \
  || { fail "image build failed"; assert_report; exit 1; }
itest_track_image "$IMG"

# =============================================================================
# Scenario 2 — idle stop -> UDP wake, with REAL eligibility and REAL sockets.
# Fresh ops volume seeded with IDLE_TIMEOUT=1 minute and UDP knock opted in.
# The fake game really binds UDP 8211 (conflict with the helper by design);
# the REST stub answers the sampler with the schema-valid EMPTY players list.
# =============================================================================
# Created EXPLICITLY with a creation-time ownership token (not implicitly by
# `docker run`, which cannot label): the token is what lets cleanup prove the
# volume it removes is still this run's incarnation (S5C-01).
itest_create_volume "$OPS_VOL" \
  || { fail "2: could not create the ops volume with an ownership token"; assert_report; exit 1; }
run_c "$C" -v "$FAKE":/opt/palworld/server -v "$OPS_VOL":/var/lib/palwarden-ops \
  -e ADMIN_PASSWORD="$PW_IT" -e FPS_SAMPLE_INTERVAL=2 \
  -e UPDATE_ON_START=false \
  -e IDLE_TIMEOUT=1 -e IDLE_CHECK_INTERVAL=5 \
  -e KNOCK_ENABLED=true \
  -p "127.0.0.1:$HOSTPORT:8211/udp" "$IMG" \
  || { fail "2: could not start the fixture container (name collision or docker error)"; assert_report; exit 1; }
wait_svc "$C" palworld-server up 120 || fail "2: fake game did not come up"
assert_rc 0 docker exec "$C" grep -Fxq 'KNOCK_ENABLED="true"' /var/lib/palwarden-ops/palwarden.env
docker cp "$STUB" "$C":/stub.py >/dev/null
docker exec -d "$C" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
# The stub must answer before evidence counts; bounded poll through the API
# helper exactly as the sampler uses it.
ok=0
for _ in $(seq 1 30); do
  api "$C" -u "admin:$PW_IT" http://127.0.0.1:8212/v1/api/players | grep -q '"players"' && { ok=1; break; }
  sleep 1
done
assert_eq "$ok" "1" "2: REST stub answering /v1/api/players inside the container"

# While the game runs it owns UDP 8211: the knock listener must NOT hold it.
docker exec "$C" sh -c 'sleep 8'   # several lease attempts
holders="$(port_holders "$C" 8211)"
if knock_holds "$C"; then fail "2: knock stole the port from the running game"
elif [ -z "$holders" ]; then fail "2: nobody holds UDP 8211 (fixture bind failed?)"
else pass "2: UDP 8211 held by the running game, never by knock"; fi

# Positive empty evidence must be accumulating (not merely identity rows).
ok=0
for _ in $(seq 1 40); do
  row="$(docker exec "$C" python3 -c "import sqlite3;r=sqlite3.connect('/var/lib/palworld/metrics.sqlite3').execute('select valid,empty_since_ms from presence_state where id=1').fetchone();print(r)" 2>/dev/null)"
  printf '%s' "$row" | grep -qE '^\(1, [0-9]+\)$' && { ok=1; break; }
  sleep 1
done
assert_eq "$ok" "1" "2: presence_state valid with a real empty_since_ms (empty sampling running)"

# No premature stop: the tick cannot fire before BOTH real service uptime and
# observed-empty duration cover the seeded minute. Sample early on purpose.
docker exec "$C" sh -c 'sleep 20'
assert_eq "$(svc_state "$C" palworld-server)" "up" "2: no premature stop before the eligibility window closes"

# Bounded wait for the real stop (tick every 5s + graceful SIGINT save).
if wait_svc "$C" palworld-server down 180; then
  pass "2: idle tick stopped the server after real elapsed eligibility"
else
  fail "2: server never stopped within the bounded deadline"
fi
state_json="$(docker exec "$C" python3 -m palwarden_lifecycle state --json 2>/dev/null)"
assert_contains "$state_json" '"status": "idle"' "2: idle marker written to the lifecycle state"

# UDP to the PUBLISHED HOST port must wake exactly once: one start, REST
# ready, game owns the socket again. The lease gap (port closed ~0.15s
# between leases) can drop a single datagram by design, so ring like a real
# client: repeatedly, bounded, until the wake lands.
ok=0
for _ in $(seq 1 60); do
  udp_send "$HOSTPORT" knock-from-host
  [ "$(svc_state "$C" palworld-server)" = up ] && { ok=1; break; }
  sleep 0.5
done
if [ "$ok" = 1 ]; then pass "2: UDP knock on the host port woke the server"
else fail "2: UDP knock did not wake the server"; fi
# Positive ownership, not just absence of the knock PID: s6 supervises the
# fake game directly, so its live PID must appear as the UDP 8211 holder.
# This is an iteration bound (30 probes, each REST call capped at 2s).
ok=0; game_pid=""; holders=""
for _ in $(seq 1 30); do
  game_pid="$(docker exec -u root "$C" s6-svstat /run/service/palworld-server 2>/dev/null | sed -n 's/.*pid \([0-9]*\).*/\1/p')"
  holders="$(port_holders "$C" 8211)"
  if [ -n "$game_pid" ] && game_owns_udp "$C" "$game_pid" 8211 \
      && api "$C" --fail --max-time 2 -u "admin:$PW_IT" http://127.0.0.1:8212/v1/api/info | grep -q servername; then
    ok=1; break
  fi
  sleep 0.5
done
if [ "$ok" = 1 ]; then pass "2: the woken game owns UDP 8211 again and REST info answers"
else fail "2: wake readiness never observed (game_pid=$game_pid; UDP holders=$holders; service=$(svc_state "$C" palworld-server))"; fi
assert_contains "$(docker logs "$C" 2>&1)" "wake started" "2: the wake is recorded in the service log"

# =============================================================================
# Scenario 3 — stale sampler with healthy info: NO stop, ever.
# Halt presence sampling while /v1/api/info keeps answering; with old identity
# rows and ample uptime the tick must still refuse (evidence is UNKNOWN).
# The supervised loop is frozen first: with the 0-player stub it would
# legitimately re-stop the just-woken server after another full idle minute,
# racing the stale window we are trying to create.
# =============================================================================
docker exec "$C" s6-svc -d /run/service/idle-watch
docker exec "$C" rm -f /var/lib/palwarden-ops/knock.cooldown
if [ "$(svc_state "$C" palworld-server)" = down ]; then
  docker exec "$C" systemctl start palworld.service
  wait_svc "$C" palworld-server up 60 || fail "3: could not restart for the stale test"
fi
docker exec "$C" s6-svc -d /run/service/fps-sample
docker exec "$C" sh -c 'sleep 70'   # > MAX_GAP_MS (60s) with sampling dead
if api "$C" -u "admin:$PW_IT" http://127.0.0.1:8212/v1/api/info | grep -q servername; then
  pass "3: info endpoint still healthy while the sampler is dead"
else
  fail "3: info endpoint died with the sampler (fixture problem)"
fi
# One-shot tick against a temp copy pinned to the 1-minute rule (the real ops
# file gets a long timeout below so the loop cannot re-stop the world mid-run).
docker exec "$C" sh -c 'sed s/IDLE_TIMEOUT="1"/IDLE_TIMEOUT="1"/ /var/lib/palwarden-ops/palwarden.env > /tmp/ops-stale.env'
tick="$(docker exec "$C" env PALWARDEN_OPS_FILE=/tmp/ops-stale.env \
  python3 /usr/local/sbin/palworld-idle-watch 2>&1)"
assert_eq "$(svc_state "$C" palworld-server)" "up" "3: stale evidence never stops the server (tick: $tick)"
assert_contains "$tick" "stale" "3: tick names the stale evidence"
# Long timeout for the remainder of the run: the 0-player stub would keep
# re-stopping every woken server after one idle minute.
docker exec -u root "$C" sed -i 's/^IDLE_TIMEOUT="1"/IDLE_TIMEOUT="999"/' /var/lib/palwarden-ops/palwarden.env
docker exec "$C" s6-svc -u /run/service/idle-watch

# =============================================================================
# Scenario 4 — maintenance windows and wake races.
# =============================================================================
webui_creds "$C"
# The wake fence admits only against a CONFIRMED idle lifecycle; re-establish
# idle (init-runtime rotates an idle generation) before submitting fresh
# maintenance. The worker may start that maintenance before the wake request.
docker exec "$C" python3 -m palwarden_lifecycle init-runtime --json >/dev/null
# Stop via a queued disruptive job (the supported manual path).
stop_id="$(api "$C" -X POST -u "$WU:$WP" -H "X-Palwarden-Token: $WT" \
  -H 'Content-Type: application/json' -d '{"action":"graceful_stop","params":{"wait":0,"confirm":true}}' \
  http://127.0.0.1:8088/api/jobs | grep -oE '[0-9a-f]{32}' | head -1)"
# (4a) API wake while a disruptive job is queued/running -> 409 naming the
# blocker (the wake is never even enqueued).
resp="$(api "$C" -w '\n%{http_code}' -X POST -u "$WU:$WP" \
  -H "X-Palwarden-Token: $WT" -H 'Content-Type: application/json' \
  -d '{"action":"server_wake","params":{"reason":"itest-race"}}' http://127.0.0.1:8088/api/jobs)"
assert_eq "$(printf '%s' "$resp" | tail -1)" "409" "4a: wake behind a queued maintenance job is refused with 409"
case "$resp" in
  *"disruptive job is queued or running"*|*"lifecycle status is active, not idle"*)
    pass "4a: the 409 names queued or active maintenance" ;;
  *) fail "4a: the 409 did not name a maintenance blocker: $resp" ;;
esac
assert_eq "$(wait_job "$C" "$stop_id" 60)" "succeeded" "4: graceful_stop job completed"

# (4b) crash wanted-up: down WITHOUT the wanted-down marker = crash-backoff;
# knock must not arm and an explicit wake must refuse.
# Isolate the state verdict from the listener's nonblocking lease race.
docker exec "$C" s6-svc -d /run/service/palworld-knock
wait_svc "$C" palworld-knock down 30 || fail "4b: knock daemon did not stop"
docker exec "$C" s6-svc -d /run/service/palworld-server
wait_svc "$C" palworld-server down 60 || fail "4b: server did not stop"
docker exec "$C" rm -f /run/service/palworld-server/down
code="$(docker exec "$C" python3 /usr/local/sbin/palworld-knock wake --reason itest-crash 2>&1; echo "rc=$?")"
assert_contains "$code" "refused" "4b: wake refused in crash-backoff (never start blind)"
assert_contains "$code" "crash" "4b: the refusal names crash-backoff"
assert_eq "$(svc_state "$C" palworld-server)" "down" "4b: crash-backoff wake did not start the service"
docker exec "$C" sh -c 'mkdir -p /run/service/palworld-server && touch /run/service/palworld-server/down'
docker exec "$C" s6-svc -u /run/service/palworld-knock
wait_svc "$C" palworld-knock up 30 || fail "4b: knock daemon did not resume"

# (4c) maintenance window under ownership: UDP must neither bind nor wake.
docker exec -d "$C" python3 -c '
import socket, subprocess, sys
p = subprocess.Popen([sys.executable, "-c",
  "import socket,time; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);"
  "s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind((\"0.0.0.0\",8211));"
  "print(s.recvfrom(64))"], stdout=subprocess.PIPE, text=True)
# This phase models lock contention only. Eager acquisition would publish a
# transaction with no owner to complete it and correctly fence the next start.
rc = subprocess.run(["python3","-m","palwarden_lifecycle","acquire","--lock-only","--",
  "sh", "-c", "touch /tmp/itest-maintenance-ready; sleep 12"]).returncode
sys.exit(rc)' >/dev/null 2>&1
docker exec "$C" sh -c 'for i in $(seq 1 100); do test -f /tmp/itest-maintenance-ready && exit 0; sleep 0.1; done; exit 1' \
  || fail "4c: maintenance holder never acquired the lock"
docker exec "$C" sh -c 'sleep 3'   # holder owns lock + port
code="$(docker exec "$C" python3 /usr/local/sbin/palworld-knock wake --reason itest-busy 2>&1; echo "rc=$?")"
assert_eq "$(printf '%s' "$code" | tail -1)" "rc=75" "4c: explicit wake exits busy while maintenance holds the lock"
assert_contains "$code" "lifecycle is busy" "4c: explicit wake names lock contention"
assert_eq "$(svc_state "$C" palworld-server)" "down" "4c: busy explicit wake did not start the service"
udp_send "$HOSTPORT" knock-during-maintenance
docker exec "$C" sh -c 'sleep 3'
assert_eq "$(svc_state "$C" palworld-server)" "down" "4c: UDP during a maintenance window does not wake"
if knock_holds "$C"; then fail "4c: knock bound the port inside the maintenance window"
else pass "4c: knock never binds while maintenance owns the port"; fi

# (4d) concurrent supported manual start waits for the lock (socket released):
# the maintenance holder above still has ~6s of lock left.
t0=$(date +%s)
docker exec "$C" systemctl start palworld.service
t1=$(date +%s)
if [ $((t1 - t0)) -ge 3 ]; then pass "4d: manual start blocked on the lifecycle lock ($((t1-t0))s)"
else fail "4d: manual start did not wait for the maintenance window ($((t1-t0))s)"; fi
wait_svc "$C" palworld-server up 30 || fail "4d: start proceeded after the window"

# (4e) interrupted maintenance: an unsafe marker inhibits wake until an
# operator acknowledges it (root, service stopped). Stop FIRST: wake reports
# already-running while the service is up and never consults the state file.
# A zero-timeout CLI cannot promise to win a daemon lease gap. Stop and wait
# for the listener here: 4c separately proves real contention stays fail-closed.
docker exec "$C" s6-svc -d /run/service/palworld-knock
wait_svc "$C" palworld-knock down 30 || fail "4e: knock daemon did not stop"
docker exec "$C" palworld-graceful-stop --wait 0 >/dev/null 2>&1
wait_svc "$C" palworld-server down 60 || fail "4e: could not stop for the unsafe test"
docker exec "$C" rm -f /var/lib/palwarden-ops/knock.cooldown   # isolate the unsafe verdict from the scenario-2 cooldown
docker exec "$C" python3 -c 'import sys; sys.path.insert(0,"/usr/local/lib"); import palwarden_lifecycle as lc; lc.write_state("unsafe","update")'
code="$(docker exec "$C" python3 /usr/local/sbin/palworld-knock wake --reason itest-unsafe 2>&1; echo "rc=$?")"
assert_eq "$(printf '%s' "$code" | tail -1)" "rc=65" "4e: unsafe wake returns a state refusal, not lock contention"
assert_contains "$code" "refused" "4e: wake refused while maintenance is unacknowledged"
assert_contains "$code" "unsafe" "4e: the refusal names the unsafe maintenance state"
assert_eq "$(svc_state "$C" palworld-server)" "down" "4e: unsafe wake did not start the service"
assert_contains "$(docker exec "$C" python3 -m palwarden_lifecycle state --json)" '"status": "unsafe"' \
  "4e: wake preserves the unsafe marker until acknowledgment"
ack="$(docker exec "$C" python3 -m palwarden_lifecycle acknowledge-maintenance --confirm 2>&1; echo "rc=$?")"
assert_contains "$ack" "rc=0" "4e: acknowledge-maintenance succeeds once the service is stopped"
docker exec "$C" s6-svc -u /run/service/palworld-knock
wait_svc "$C" palworld-knock up 30 || fail "4e: knock daemon did not resume"

# (4f) fence expiry: a job file whose wake window lapsed is refused by the
# worker (crafted queue file — the queue is the only writer path anyway).
# The tuple must be fully VALID except for the one property under test:
#   * interval 1s — the real admission cap is 0 < interval <= 15s, and the
#     old 300s tuple was refused as fence_interval_invalid BEFORE the expiry
#     check while the old whole-body substring assertion passed on the
#     echoed params ("expired" rides in reason=itest-expired) instead of on
#     the refusal;
#   * the LIVE generation and boot id are read from the container, so no
#     other refusal branch can fire and no wrong-generation fallback can
#     mask the expiry mutation;
#   * PINNED expiry type: BOOTTIME (elapsed-window) expiry. The admitted
#     pair sits 2s in the past with a 1s window and the epoch deadline
#     stays an hour fresh, so the refusal can only be fence_expired — an
#     epoch or interval refusal fails the exact-text assertion below.
# Public wire contract for every fence subcause: generic wake_result
# refused/refused_fence + wake_diagnostic wake_fence_refused with EX_DATAERR
# (65); the EXACT bounded output text distinguishes which refusal, so every
# assertion is a typed-field parse, never a substring grep of the body.
docker exec "$C" python3 -c '
import json, os, time
jid = "a"*32
with open("/var/lib/palwarden-ops/lifecycle/state.json") as f:
    live_generation = json.load(f)["generation"]
with open("/proc/sys/kernel/random/boot_id") as f:
    boot_id = f.read().strip()
now_bt = int(time.clock_gettime(time.CLOCK_BOOTTIME) * 1000000000)
job = {"id": jid, "action": "server_wake",
       "params": {"reason": "itest-expired",
                  "wake_fence_version": 2,
                  "wake_generation": live_generation,
                  "wake_expires_at": int(time.time()) + 3600,
                  "wake_boot_id": boot_id,
                  "wake_admitted_boottime_ns": now_bt - 2000000000,
                  "wake_expires_boottime_ns": now_bt - 1000000000},
       "state": "queued", "created_at": int(time.time()), "seq": time.time_ns(),
       "started_at": None, "finished_at": None, "exit_code": None, "output": ""}
p = f"/var/lib/palworld/jobs/{jid}.json"
with open(p, "w") as f: json.dump(job, f)
# The queue readers run as steam; a root-owned 0600 file is unreadable and
# therefore "not a job". Hand it to the directory owner, exactly as the
# real writers do.
os.chown(p, os.stat("/var/lib/palworld/jobs").st_uid, os.stat("/var/lib/palworld/jobs").st_gid)
os.chmod(p, 0o600)'
docker exec "$C" test -f /var/lib/palworld/jobs/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json \
  || fail "4f: crafted job file missing; queue: $(docker exec "$C" ls /var/lib/palworld/jobs/ 2>&1 | head -5)"
body=""
for _ in $(seq 1 40); do
  body="$(api "$C" -u "$WU:$WP" http://127.0.0.1:8088/api/jobs/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)"
  printf '%s' "$body" | grep -qE '"state": "(succeeded|failed)"' && break
  sleep 1
done
assert_ne "$(json_field "$body" data.state)" "" "4f: the crafted wake reached a terminal state"
assert_eq "$(json_field "$body" data.state)" "failed" \
  "4f: the expired wake is terminal failed (missing or nonterminal fails here)"
assert_eq "$(json_field "$body" data.exit_code)" "65" \
  "4f: the fence refusal exits EX_DATAERR (65)"
assert_eq "$(json_field "$body" data.wake_result.status)" "refused" \
  "4f: typed wake_result status is refused"
assert_eq "$(json_field "$body" data.wake_result.code)" "refused_fence" \
  "4f: typed wake_result code is the generic fence refusal"
assert_eq "$(json_field "$body" data.wake_diagnostic)" "wake_fence_refused" \
  "4f: the wake diagnostic names the fence refusal"
# The sentinel "." after the value preserves the refusal's exact trailing
# newline through command substitution (which would otherwise strip it).
out4f="$(json_field "$body" data.output; echo .)"
assert_eq "$out4f" \
  "refused: wake request expired: its elapsed window passed while it waited
." \
  "4f: output is EXACTLY the bounded elapsed-window refusal (pinned BOOTTIME expiry; an epoch/interval/generation refusal fails here)"
assert_eq "$(svc_state "$C" palworld-server)" "down" "4f: expired wake did not start the service"

# (4g) changed generation: a wake admitted for generation X must not execute
# after maintenance rotated to Y (worker-side fence half). Crafted job file
# pinned to an all-f generation that no real state can hold — otherwise a
# complete, FRESH v2 tuple with a valid 2s interval (the old 300s tuple was
# refused as fence_interval_invalid before the generation check, and the old
# substring assertion passed on the echoed wake_generation param instead of
# on the refusal), so the generation mismatch is the ONLY perturbation and
# the refusal can only be fence_generation_rotated.
docker exec "$C" python3 -c "
import json, os, time
jid = 'c'*32
now_bt = int(time.clock_gettime(time.CLOCK_BOOTTIME) * 1000000000)
with open('/proc/sys/kernel/random/boot_id') as f:
    boot_id = f.read().strip()
job = {'id': jid, 'action': 'server_wake',
       'params': {'reason': 'itest-stalegen',
                  'wake_fence_version': 2,
                  'wake_generation': 'f'*32,
                  'wake_expires_at': int(time.time()) + 3600,
                  'wake_boot_id': boot_id,
                  'wake_admitted_boottime_ns': now_bt,
                  'wake_expires_boottime_ns': now_bt + 2000000000},
       'state': 'queued', 'created_at': int(time.time()), 'seq': time.time_ns(),
       'started_at': None, 'finished_at': None, 'exit_code': None, 'output': ''}
with open(f'/var/lib/palworld/jobs/{jid}.json', 'w') as f: json.dump(job, f)
st = os.stat('/var/lib/palworld/jobs')
os.chown(f'/var/lib/palworld/jobs/{jid}.json', st.st_uid, st.st_gid)
os.chmod(f'/var/lib/palworld/jobs/{jid}.json', 0o600)"
docker exec "$C" test -f /var/lib/palworld/jobs/cccccccccccccccccccccccccccccccc.json \
  || fail "4g: crafted job file missing; queue: $(docker exec "$C" ls /var/lib/palworld/jobs/ 2>&1 | head -5)"
body=""
for _ in $(seq 1 40); do
  body="$(api "$C" -u "$WU:$WP" http://127.0.0.1:8088/api/jobs/cccccccccccccccccccccccccccccccc)"
  printf '%s' "$body" | grep -qE '"state": "(succeeded|failed)"' && break
  sleep 1
done
assert_ne "$(json_field "$body" data.state)" "" "4g: the crafted stale-generation wake reached a terminal state"
assert_eq "$(json_field "$body" data.state)" "failed" \
  "4g: the generation-mismatched wake is terminal failed (missing or nonterminal fails here)"
assert_eq "$(json_field "$body" data.exit_code)" "65" \
  "4g: the fence refusal exits EX_DATAERR (65)"
assert_eq "$(json_field "$body" data.wake_result.status)" "refused" \
  "4g: typed wake_result status is refused"
assert_eq "$(json_field "$body" data.wake_result.code)" "refused_fence" \
  "4g: typed wake_result code is the generic fence refusal"
assert_eq "$(json_field "$body" data.wake_diagnostic)" "wake_fence_refused" \
  "4g: the wake diagnostic names the fence refusal"
out4g="$(json_field "$body" data.output; echo .)"
assert_eq "$out4g" \
  "refused: lifecycle generation changed since this wake was admitted (maintenance ran, or the runtime restarted); wake refused
." \
  "4g: output is EXACTLY the bounded generation-rotation refusal (an expiry/interval refusal fails here)"
assert_eq "$(svc_state "$C" palworld-server)" "down" \
  "4g: the refused wake never reached the spawn — the service stays down"

# =============================================================================
# Scenario 5 — force-recreate persistence vs changed seeds; fresh-volume reset.
# =============================================================================
CC="$C"   # docker-run container until compose takes ownership below
webui_creds "$CC"
put_id="$(api "$CC" -X PUT -u "$WU:$WP" -H "X-Palwarden-Token: $WT" \
  -H 'Content-Type: application/json' \
  -d '{"IDLE_TIMEOUT":30,"KNOCK_TOKEN":"synthetic-itest-token-0123456789"}' \
  http://127.0.0.1:8088/api/palwarden-config | grep -oE '[0-9a-f]{32}' | head -1)"
assert_eq "$(wait_job "$CC" "$put_id" 40)" "succeeded" "5: config-save job completed"
before_bytes="$(docker exec "$CC" cat /var/lib/palwarden-ops/palwarden.env)"
before_mode="$(docker exec "$CC" stat -c '%U:%G:%a' /var/lib/palwarden-ops/palwarden.env)"

# Changed env seeds + SAME ops volume, via compose --force-recreate.
# The compose fixture lives in scratch (never in the repo tree).
COMPOSE="$SCRATCH/fixture-compose.yaml"
export PALWARDEN_IDLE_TEST_SERVER="$FAKE"
cat > "$COMPOSE" <<EOF
name: $PROJECT
services:
  palwarden:
    image: $IMG
    container_name: "$C"
    environment:
      ADMIN_PASSWORD: "$PW_IT"
      FPS_SAMPLE_INTERVAL: "2"
      UPDATE_ON_START: "false"
      IDLE_TIMEOUT: "999"
      IDLE_CHECK_INTERVAL: "77"
      KNOCK_ENABLED: "false"
      KNOCK_COOLDOWN: "4321"
      KNOCK_TOKEN: "seed-must-not-override"
      PALWARDEN_OPS_FILE: /var/lib/palwarden-ops/palwarden.env
    volumes:
      - \${PALWARDEN_IDLE_TEST_SERVER:?missing fixture server}:/opt/palworld/server
      - $OPS_VOL:/var/lib/palwarden-ops
    ports:
      - "127.0.0.1:$HOSTPORT:8211/udp"
volumes:
  $OPS_VOL:
    external: true
# SOLI-02: the project network is EXTERNAL with an explicit random name,
# created through the registry boundary (full returned ID recorded) and
# verified before every up. down cannot delete it; the registry removes the
# recorded ID. The scenario's real down/up semantics are unchanged: the
# container is destroyed and recreated, the ops volume is external and goes
# through the token gate.
networks:
  default:
    external: true
    name: ${PROJECT}_default
EOF
# (itest_cleanup is already the EXIT trap; the compose fixture lives in kept
# scratch, so there is nothing else to remove here.)
# The docker-run container must go before compose can own the name — and it
# goes through the registry gate: removed only while the live container still
# carries the ID recorded at its creation (S5CO-03). The former defensive
# `compose ps -q | docker rm -f` was name-based deletion of a resource this
# run never created: the project was reserved clean and this is the first
# compose `up` below, so no compose-labeled container can predate it.
if ! itest_remove_container "$CC" 2>"$SCRATCH/rm5.err"; then
  # rc1 with the container still present = the gate refused (unknown or
  # replaced incarnation). rc1 with it already gone is benign.
  if docker inspect --type container "$C" >/dev/null 2>&1; then
    fail "5: refusing to remove $CC (ownership uncertain) — compose up below fails loudly on the name and the unknown container SURVIVES: $(cat "$SCRATCH/rm5.err")"
  fi
fi
# The EXTERNAL project network is created through the registry boundary
# BEFORE compose attaches (full returned ID recorded; a foreign occupant of
# the name is refused loudly, never adopted — SOLI-02 RC-2).
itest_ensure_network "${PROJECT}_default" \
  || { fail "5: project network creation/gate failed (unknown occupant never adopted)"; assert_report; exit 1; }
co_err="$(docker compose -f "$COMPOSE" up -d --force-recreate 2>&1)" \
  || fail "5: compose force-recreate failed: $co_err"
CC="$(docker compose -f "$COMPOSE" ps -q palwarden)"
[ -n "$CC" ] && itest_track_container "$CC"
wait_svc "$CC" palworld-server up 120 || fail "5: server did not come back after recreate"
# The stub lived in the writable layer, which the recreate wiped; the wake
# readiness path needs it again later, so restore it now.
docker cp "$STUB" "$CC":/stub.py >/dev/null
docker exec -d "$CC" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
after_bytes="$(docker exec "$CC" cat /var/lib/palwarden-ops/palwarden.env)"
after_mode="$(docker exec "$CC" stat -c '%U:%G:%a' /var/lib/palwarden-ops/palwarden.env)"
assert_eq "$after_bytes" "$before_bytes" "5: saved ops file byte-identical across force-recreate with CHANGED seeds"
assert_eq "$after_mode" "$before_mode" "5: ops file ownership/mode preserved across recreate"
assert_contains "$after_bytes" "synthetic-itest-token-0123456789" "5: saved token survived the recreate"
assert_contains "$after_bytes" 'IDLE_TIMEOUT="30"' "5: saved IDLE_TIMEOUT (30) beat the new seed (999)"

# Verify fresh seeding on a separate unconverted install. Removing only the
# ops volume of a managed install loses lifecycle evidence; that combination
# now correctly refuses boot instead of seeding from the environment.
# Gated `down` (SOLI-02 RC-1): compose selects by membership labels, so the
# audit must first prove every live project member is a recorded creation of
# this run; an unregistered same-name replacement refuses the down and
# SURVIVES. The EXTERNAL network is out of down's reach; the ops volume goes
# through the token gate on the next line.
if itest_project_members_registered "$PROJECT"; then
  docker compose -f "$COMPOSE" down >/dev/null 2>&1
else
  fail "5: down refused — unregistered container carries this project's labels (unknown preserved; own resources go through the registry)"
fi
vrm_err="$(itest_remove_volume "$OPS_VOL" 2>&1)" \
  || fail "5: fresh-volume case could not remove the ops volume: $vrm_err"
# The recreated volume is a NEW resource: create it with a FRESH ownership
# token so cleanup can again prove the exact incarnation (S5C-01).
itest_create_volume "$OPS_VOL" || fail "5: fresh ops volume create failed"
fresh_server="$SCRATCH/fresh-fake-server"
if ! itest_copy_fixture "$FAKE_SRC" "$fresh_server" || ! seed_fixture_manifest "$fresh_server"; then
  fail '5: fresh local install fixture could not be prepared'; assert_report; exit 1
fi
export PALWARDEN_IDLE_TEST_SERVER="$fresh_server"
# The EXTERNAL network SURVIVED `down` — the pre-up gate verifies the SAME
# recorded incarnation still answers the name (no new network is born, and a
# replacement would be refused instead of adopted — SOLI-02 RC-2).
itest_ensure_network "${PROJECT}_default" \
  || { fail "5: pre-up network gate failed (unknown occupant preserved)"; assert_report; exit 1; }
co_err="$(docker compose -f "$COMPOSE" up -d 2>&1)" \
  || fail "5: fresh-volume recreate failed: $co_err"
CC="$(docker compose -f "$COMPOSE" ps -q palwarden)"
[ -n "$CC" ] && itest_track_container "$CC"
# Compose returning from up -d only proves the container started. The
# entrypoint seeds ops before enabling the game; wait for that boot witness.
wait_svc "$CC" palworld-server up 60 || {
  docker logs --tail 80 "$CC" >&2
  fail '5: fresh fixture game did not start'; assert_report; exit 1
}
docker cp "$STUB" "$CC":/stub.py >/dev/null
docker exec -d "$CC" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
fresh="$(docker exec "$CC" cat /var/lib/palwarden-ops/palwarden.env)"
assert_contains "$fresh" 'IDLE_TIMEOUT="999"' "5: new install with fresh ops volume seeds from the environment"
assert_contains "$fresh" 'KNOCK_TOKEN="seed-must-not-override"' "5: fresh seed carries the new token"

# =============================================================================
# Scenario 6 — live configuration edits, no service/container restart, and
# secret handling across the queue.
# =============================================================================
docker exec "$CC" sh -c 'sleep 5'
docker cp "$STUB" "$CC":/stub.py >/dev/null
docker exec -d "$CC" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
webui_creds "$CC"

save_and_wait() { local body="$1"; local jid
  jid="$(api "$CC" -X PUT -u "$WU:$WP" -H "X-Palwarden-Token: $WT" \
    -H 'Content-Type: application/json' -d "$body" \
    http://127.0.0.1:8088/api/palwarden-config | grep -oE '[0-9a-f]{32}' | head -1)"
  wait_job "$CC" "$jid" 40 >/dev/null; }

# The fresh volume above seeded KNOCK_ENABLED=false, so the listener is
# CORRECTLY closed at first; enable it explicitly before the handoff tests.
save_and_wait '{"KNOCK_ENABLED":true}'
# Stop the game so the listener CAN hold the port (handoff), then edit live.
docker exec "$CC" palworld-graceful-stop --wait 0 >/dev/null 2>&1
wait_svc "$CC" palworld-server down 60 || fail "6: could not stop the server for the listener tests"
ok=0; for _ in $(seq 1 20); do knock_holds "$CC" && { ok=1; break; }; sleep 1; done
assert_eq "$ok" "1" "6: listener armed on the free port while the server is down"

save_and_wait '{"KNOCK_ENABLED":false}'
ok=0; for _ in $(seq 1 20); do knock_holds "$CC" || { ok=1; break; }; sleep 1; done
assert_eq "$ok" "1" "6: disabling knock closes the socket by the next lease (no restart)"
sv1="$(docker exec "$CC" s6-svstat /run/service/palworld-knock | grep -oE 'pid [0-9]+' | grep -oE '[0-9]+')"
save_and_wait '{"KNOCK_ENABLED":true}'
ok=0; for _ in $(seq 1 20); do knock_holds "$CC" && { ok=1; break; }; sleep 1; done
assert_eq "$ok" "1" "6: re-enabling knock re-arms live"
sv2="$(docker exec "$CC" s6-svstat /run/service/palworld-knock | grep -oE 'pid [0-9]+' | grep -oE '[0-9]+')"
assert_eq "$sv1" "$sv2" "6: enable/disable applied WITHOUT restarting the knock service"

# Live token edit: old token dead, new token wakes.
save_and_wait '{"KNOCK_TOKEN":"live-edit-token-42"}'
udp_send "$HOSTPORT" old-token-is-gone
docker exec "$CC" sh -c 'sleep 4'
assert_eq "$(svc_state "$CC" palworld-server)" "down" "6: the replaced token no longer wakes"
docker exec "$CC" rm -f /var/lib/palwarden-ops/knock.cooldown   # scenario 2's wake cooldown must not mask the token verdict
ok=0
for _ in $(seq 1 60); do
  udp_send "$HOSTPORT" live-edit-token-42
  [ "$(svc_state "$CC" palworld-server)" = up ] && { ok=1; break; }
  sleep 0.5
done
if [ "$ok" = 1 ]; then pass "6: the live-edited token wakes without any restart"
else fail "6: live-edited token did not wake"; fi

# Live idle-interval edit applies (file changed, watcher pid unchanged).
save_and_wait '{"IDLE_CHECK_INTERVAL":45}'
iw1="$(docker exec "$CC" s6-svstat /run/service/idle-watch | grep -oE 'pid [0-9]+' | grep -oE '[0-9]+')"
assert_contains "$(docker exec "$CC" cat /var/lib/palwarden-ops/palwarden.env)" 'IDLE_CHECK_INTERVAL="45"' "6: idle interval edit saved"
iw2="$(docker exec "$CC" s6-svstat /run/service/idle-watch | grep -oE 'pid [0-9]+' | grep -oE '[0-9]+')"
assert_eq "$iw1" "$iw2" "6: idle watcher not restarted for the edit (live reload)"

# Secret handling: the queue scrubs the token after the job finishes, and no
# public API surface carries it.
assert_eq "$(docker exec "$CC" sh -c 'grep -rl "live-edit-token-42" /var/lib/palworld/jobs/ 2>/dev/null | wc -l')" "0" \
    "6: no completed job file still contains the token"
get_cfg="$(api "$CC" -u "$WU:$WP" http://127.0.0.1:8088/api/palwarden-config)"
assert_contains "$get_cfg" '"token_configured": true' "6: public view reports token_configured"
case "$get_cfg" in *live-edit-token-42*) fail "6: token leaked in GET /api/palwarden-config";; *) pass "6: token absent from the public config view";; esac
case "$(docker exec "$CC" grep -c live-edit-token-42 /var/log/palworld/*.log 2>/dev/null; docker logs "$CC" 2>&1)" in
  *live-edit-token-42*) fail "6: token leaked into logs";; *) pass "6: token absent from container logs";; esac

assert_report