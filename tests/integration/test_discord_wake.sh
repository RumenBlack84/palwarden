#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# S5a integration: optional Discord-wake packaging + REAL offline SDK
# construction + REAL Unix roundtrip + force-recreation continuity.
#
# Scope is S5a + S5b. S5b extends this file (scenarios 7-14) with the
# actual bot-context forbidden-route tests, sidecar REST impersonator,
# real multi-controller lifecycle matrix, crash/recovery kill windows,
# actual root-only retirement and per-player/aggregate quota proofs.
# The legacy broad integration tier remains a separate audit (see
# .hermes/plans/discord-wake-s5b-result.md).
#
# Isolation contract (CLAUDE.md gotchas + assignment guardrails):
#   * every project/container/volume/network/image name carries a fresh
#     random suffix (pws5a*); production names (palwarden, palwarden:latest,
#     palwarden:test) are never built, retagged, stopped or removed here.
#   * the fake game and REST stub are COPIED into private scratch — the
#     committed fixtures are never bind-mounted writable (the entrypoint
#     rewrites config/chmod/chowns inside the server tree).
#   * synthetic sentinel credentials only; values never printed.
#   * teardown honors CREATION PROVENANCE (S5CO-03 / SOLI-02): every volume
#     is created with a per-run ownership token (explicit `docker volume
#     create`, or declared in the scratch fixture override for
#     compose-created volumes) and is removed only through the token-gated
#     registry; the fixture networks are EXTERNAL with explicit random names
#     created through the registry boundary (the FULL ID returned by the
#     creating call is recorded at creation, never re-read from the live
#     name). compose `down` runs WITHOUT the volumes flag and ONLY after a
#     membership audit proves every live project member is a recorded
#     creation: a same-name replacement carrying full Compose labels (a
#     different Docker ID this run never created) refuses the down and
#     survives, and the external networks are out of down's reach entirely.
#     Deferred cleanup removes recorded resources by their exact IDs. A
#     leak is preferred over a mis-delete and is made visible.
#   * run under a SHORT TMPDIR: scratch-derived bind paths must stay under
#     108 bytes total (AF_UNIX budget, S4-C-N1 class).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
source "$DIR/../lib/assert.sh"
# shellcheck source=tests/lib/integration.sh
source "$DIR/../lib/integration.sh"   # ownership registry + provenance gates

command -v docker >/dev/null 2>&1 || { echo "docker not available — cannot run"; assert_report; exit 1; }

# --- RED gate: S5a packaging must exist --------------------------------------
# A missing artifact here is the intended RED of the packaging slice (not a
# setup error): name exactly what is absent so before/after runs are honest.
MISSING=""
for f in docker/discord-bot/Dockerfile docker/discord-bot/requirements.txt \
         docker/compose.discord.yaml docker/discord-bot.env.example \
         docker/s6-rc.d/wake-api/type docker/s6-rc.d/wake-api/run \
         docker/s6-rc.d/wake-api/timeout-kill; do
  [ -f "$REPO/$f" ] || MISSING="$MISSING $f"
done
if [ -n "$MISSING" ]; then
  fail "S5a packaging absent (RED — not a setup error):$MISSING"
  assert_report
  exit 1
fi

TAG="$(date +%s)$(printf '%04x' "${RANDOM:-7}")"
P="pws5a${TAG}"                       # compose project (unique)
MAIN_IMG="pw-s5a-main-${TAG}"
BOT_IMG="pw-s5a-bot-${TAG}"
SCRATCH="${PW_S5A_SCRATCH:-$(mktemp -d "${TMPDIR:-/tmp}/pws5a.XXXXXX")}"
mkdir -p "$SCRATCH"
chmod 700 "$SCRATCH"
ITEST_SCRATCH="$SCRATCH"  # the shared fixture-copy guard uses this suite's private root
# Ephemeral Buildx builder for the opt-in GHA cache seam (see pw_build_fixture
# below); empty means "this run created no builder" and cleanup removes it.
PW_CACHE_BUILDER=""
# Whole-run bytecode prefix: host-side python (topology checks, port picker)
# must never write __pycache__ into the repository tree.
export PYTHONPYCACHEPREFIX="$SCRATCH/pycache"
FAKE="$SCRATCH/fake-server"
STUB="$SCRATCH/rest-stub.py"
HARNESS="$SCRATCH/harness.py"
FIXTURE="$SCRATCH/fixture.override.yaml"
PW_IT="not-a-real-admin-password"     # rest-stub default; synthetic
GUILD_ID="400000000000000001"
BASE="$REPO/docker/compose.yaml"
OVERLAY="$REPO/docker/compose.discord.yaml"
CO="docker compose --project-name $P -f $BASE -f $OVERLAY -f $FIXTURE"
OWN_LOG="$SCRATCH/owned-resources.txt"
: > "$OWN_LOG"
# Ownership registry (tests/lib/integration.sh): creation provenance recorded
# at creation, consumed ONLY by identity-verified removal (S5CO-03). OWN_LOG
# stays as the human-readable ledger; the registry is the deletion authority.
ITEST_OWNED="$SCRATCH/owned.tsv"
: > "$ITEST_OWNED"
# Per-volume CREATION tokens for the compose-declared base volumes: declared
# in the scratch fixture override so compose writes them into the volume
# labels at creation (same mechanism as the persistence suite).
declare -A VTOK
for v in palworld-server palworld-saved palwarden-state palwarden-backups \
         palwarden-config-snapshots palwarden-config-backups palwarden-ops; do
  VTOK[$v]="$(itest_id)"
done

cleanup() {
  # Teardown honors CREATION PROVENANCE (S5CO-03 / SOLI-02). `compose down`
  # selects by MEMBERSHIP labels, so it runs only after the audit proves
  # every live project member is a recorded creation: an unregistered
  # same-name replacement carrying full Compose labels refuses the down and
  # SURVIVES (own containers still go through the registry below). The
  # fixture networks are EXTERNAL — down cannot delete them at all; the
  # registry removes them by their creation-recorded IDs. Every volume goes
  # through the token gate (itest_cleanup): a volume is removed only while
  # its live pw-itest.owner token still matches the token recorded at
  # creation, so unknown, pre-existing or replaced resources survive.
  if itest_project_members_registered "$P"; then
    COMPOSE_PROJECT_NAME="$P" $CO down --remove-orphans >/dev/null 2>&1 || true
  else
    echo "  NOTE: compose down REFUSED (unregistered project member present — it SURVIVES); own containers go through the registry" >&2
  fi
  itest_cleanup
  if [ -n "${PW_CACHE_BUILDER:-}" ]; then
    docker buildx rm "$PW_CACHE_BUILDER" >/dev/null 2>&1 || true
  fi
  echo "  scratch kept: $SCRATCH"
}
trap cleanup EXIT

log_owned() { printf '%s\n' "$*" >> "$OWN_LOG"; }
# The fixture networks are EXTERNAL with explicit random names (fixture
# override below): compose attaches them BY NAME and cannot enforce WHICH
# incarnation answers, so this run creates them through the registry
# boundary (full returned ID recorded at creation) and verifies the recorded
# incarnation before EVERY up. Never re-read a live ID to "register" one.
NET_DEFAULT="${P}_default"
NET_EGRESS="${P}_wake-egress"
pre_up_gate() { # RC-2: run before every compose up/force-recreate.
  local n
  for n in "$NET_DEFAULT" "$NET_EGRESS"; do
    itest_ensure_network "$n" || return 1
  done
}
track_stack() { # register the CURRENT incarnation of every compose-created
                # resource; proof is verified at registration (a volume that
                # does not carry this run's token is adopted/replaced — it is
                # left unowned with a loud failure, never removed). A volume
                # the merged config never mounts (the fixture's $FAKE bind
                # replaces the palworld-server named-volume mount, so compose
                # prunes it) is simply absent — nothing exists to own.
  local v
  for v in palworld-server palworld-saved palwarden-state palwarden-backups \
           palwarden-config-snapshots palwarden-config-backups palwarden-ops; do
    docker volume inspect "${P}_$v" >/dev/null 2>&1 || continue
    itest_track_volume "${P}_$v" "${VTOK[$v]}" \
      || fail "ownership: ${P}_$v does not carry this run's creation token (left unowned, never removed)"
  done
  # Networks were recorded at their creation boundary; re-confirm the live
  # incarnation is still the recorded one (a replacement is refused loudly,
  # never adopted). Containers are compose-created: register their IDs now.
  itest_verify_network "$NET_DEFAULT" || fail "ownership: ${NET_DEFAULT} is not this run's recorded incarnation (never re-adopted)"
  itest_verify_network "$NET_EGRESS" || fail "ownership: ${NET_EGRESS} is not this run's recorded incarnation (never re-adopted)"
  itest_track_container "$P-main" || fail "ownership: main container identity unreadable"
  itest_track_container "$P-bot" || fail "ownership: bot container identity unreadable"
}
wait_svc() { # container svc up|down deadline_s
  local i=0; until [ "$(docker exec "$1" s6-svstat /run/service/"$2" 2>/dev/null | awk '{print $1}')" = "$3" ]; do
    i=$((i+1)); [ "$i" -gt "$4" ] && return 1; sleep 1; done; }
game_starts() { docker logs "$1" 2>&1 | grep -c "dedicated server running"; }
# Readiness is an authenticated response from the endpoint the scenario needs,
# not elapsed startup padding. Keep retries and each client call bounded; on
# failure print only the action/error class, never credentials or response bodies.
wait_rest() { # container info|metrics (30s elapsed budget inside the container)
  docker exec "$1" python3 -c '
import subprocess, sys, time
end = time.monotonic() + 30
last = "not_attempted"
while time.monotonic() < end:
    try:
        result = subprocess.run(["palworld-api", sys.argv[1]], capture_output=True,
                                timeout=max(0.001, min(5, end - time.monotonic())))
        if result.returncode == 0:
            print("REST_READY action=" + sys.argv[1])
            sys.exit(0)
        last = "client_rc=%d" % result.returncode
    except (OSError, subprocess.TimeoutExpired) as exc:
        last = type(exc).__name__
    time.sleep(min(0.25, max(0, end - time.monotonic())))
print("REST_TIMEOUT action=%s last=%s" % (sys.argv[1], last), file=sys.stderr)
sys.exit(1)' "$2"
}

# --- fixtures copied to private scratch (never writable-bound from repo) -----
cp -a "$REPO/tests/fixtures/fake-server" "$FAKE"
cp "$REPO/tests/fixtures/rest-stub.py" "$STUB"
chmod -R u+w "$FAKE"
head -c 2 "$FAKE/Pal/Binaries/Linux/PalServer-Linux-Shipping" | grep -q '#!' \
  || { fail "fixture is not the fake script (SteamCMD debris in $FAKE?)"; assert_report; exit 1; }
# UPDATE_ON_START=false still requires a verified local Steam payload.
seed_fixture_manifest() {
  mkdir -p "$1/steamapps" &&
    printf '"AppState"\n{\n\t"appid" "2394010"\n\t"StateFlags" "4"\n\t"buildid" "100"\n}\n' \
      > "$1/steamapps/appmanifest_2394010.acf"
}
seed_fixture_manifest "$FAKE" \
  || { fail 'could not seed the fake install manifest'; assert_report; exit 1; }

# Synthetic sentinel credentials (never printed).
WAKE_SECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
DISCORD_TOKEN="synthetic-not-a-real-token-${TAG}"

# --- the offline harness delivered into the bot container --------------------
cat > "$HARNESS" <<'PYEOF'
"""S5a harness: REAL discord.py construction offline + REAL Unix roundtrip.

Modes:
  sdk      import the pinned library and construct the real client/tree/
           command/Member objects with transport methods replaced by
           isolated fakes. NEVER logs in, NEVER opens a gateway.
  perms    connect to the wake socket as the current (bot) uid.
  nowrite  prove the socket volume is read-only from the bot.
  wake [interaction_id]   POST /api/wake with a fresh synthetic snowflake,
           then poll the response-derived receipt to a terminal state.
  receipt <id>            GET the receipt (identity/continuity probe).
"""
import json, os, sys, time, types
import socket

sys.path.insert(0, "/usr/local/lib")
import palwarden_discord as pd

SOCK = os.environ.get("PALWARDEN_WAKE_SOCKET", "/run/palwarden-wake/wake.sock")
CRED_FILE = os.environ.get("PALWARDEN_WAKE_CREDENTIAL_FILE", "/run/secrets/palwarden_wake")
GUILD = os.environ.get("PALWARDEN_WAKE_GUILD_ID", "400000000000000001")
USER = "300000000000000001"

def snowflake():
    return str((int(time.time() * 1000) - 1420070400000) << 22)

def cred():
    return pd.read_wake_credential(CRED_FILE)

def mode_perms():
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(5)
        s.connect(SOCK)
        s.close()
        print("PERMS_OK uid=%d" % os.getuid())
    except OSError as exc:
        print("PERMS_FAIL errno=%d" % (exc.errno or 0))
        sys.exit(3)

def mode_nowrite():
    try:
        with open(os.path.join(os.path.dirname(SOCK), "s5a-should-fail"), "w"):
            print("NOWRITE_FAIL")
            sys.exit(3)
    except OSError:
        print("NOWRITE_OK")

def mode_wake(interaction_id=None):
    iid = interaction_id or snowflake()
    t = pd.UnixTransport(SOCK, cred(), timeout=5.0)
    resp = t.post_wake(iid, GUILD, USER)
    out = {"interaction_id": iid, "post": resp}
    if resp.get("ok") and resp.get("receipt"):
        receipt = resp["receipt"]
        deadline = time.time() + 300
        last = resp
        while time.time() < deadline:
            if last.get("status") not in pd.INFLIGHT_STATUSES:
                break
            time.sleep(2)
            last = t.get_receipt(receipt)
        out["final"] = last
    print(json.dumps(out))

def mode_receipt(receipt):
    t = pd.UnixTransport(SOCK, cred(), timeout=5.0)
    print(json.dumps(t.get_receipt(receipt)))

mode = sys.argv[1]
if mode == "sdk":
    import inspect
    import discord
    assert discord.__version__ == "2.7.1", "discord version %s" % discord.__version__
    import importlib.machinery, importlib.util
    loader = importlib.machinery.SourceFileLoader(
        "pdbot", "/usr/local/bin/palwarden-discord-bot")
    spec = importlib.util.spec_from_loader("pdbot", loader)
    pdbot = importlib.util.module_from_spec(spec)
    loader.exec_module(pdbot)

    # Real config from real (synthetic) secret files.
    os.makedirs("/tmp/s5a", exist_ok=True)
    cred_path, tok_path = "/tmp/s5a/wake", "/tmp/s5a/tok"
    open(cred_path, "w").write("0" * 64)
    open(tok_path, "w").write("synthetic-token")
    os.chmod(cred_path, 0o600); os.chmod(tok_path, 0o600)
    cfg = pd.build_bot_config({
        "PALWARDEN_WAKE_SOCKET": SOCK, "PALWARDEN_WAKE_CREDENTIAL_FILE": cred_path,
        "DISCORD_BOT_TOKEN_FILE": tok_path, "PALWARDEN_WAKE_GUILD_ID": GUILD,
        "DISCORD_ACCESS_MODE": "selected_roles",
        "DISCORD_ALLOWED_ROLE_IDS": "222222222222222222",
        "DISCORD_SERVER_LABEL": "test"})

    # REAL client + REAL tree + REAL guild-scoped /wake command.
    calls = []
    async def fake_flow(facts, config, transport, **kw):
        calls.append(facts)
    client, tree = pdbot.build_client(cfg, flow=fake_flow,
                                      transport_factory=lambda: None)
    assert isinstance(client, discord.Client), "real Client"
    assert isinstance(tree, discord.app_commands.CommandTree), "real CommandTree"
    # Targeted registration shape: the command lives in the GUILD store only
    # (no global command exists to sync/clobber).
    assert not tree._global_commands, "no global command"
    cmd = tree._guild_commands.get(int(GUILD), {}).get("wake")
    assert cmd is not None and cmd.name == "wake", "real guild-scoped command"
    payload = cmd.to_dict(tree)
    assert payload["name"] == "wake", "command payload"
    # Targeted registration surface: EXACT parameter names AND a positional
    # bind matching the adapter's real calls (register_commands:
    # upsert_guild_command(app_id, guild_id, payload); deregister_commands:
    # get_guild_commands(app_id, guild_id) / delete_guild_command(app_id,
    # guild_id, command_id)). A signature the adapter cannot call
    # positionally fails here — len(parameters) >= N would not.
    # We inspect; we NEVER login or request.
    import discord.http as dhttp
    s_up = inspect.signature(dhttp.HTTPClient.upsert_guild_command)
    s_get = inspect.signature(dhttp.HTTPClient.get_guild_commands)
    s_del = inspect.signature(dhttp.HTTPClient.delete_guild_command)
    assert list(s_up.parameters)[:4] == ["self", "application_id", "guild_id", "payload"], s_up
    assert list(s_get.parameters)[:3] == ["self", "application_id", "guild_id"], s_get
    assert list(s_del.parameters)[:4] == ["self", "application_id", "guild_id", "command_id"], s_del
    s_up.bind(None, 1, 2, {})        # (app_id, guild_id, payload)
    s_get.bind(None, 1, 2)           # (app_id, guild_id)
    s_del.bind(None, 1, 2, "123")    # (app_id, guild_id, command_id)
    # Response lifecycle methods are real bound-method shapes on the classes.
    assert callable(discord.InteractionResponse.send_message)
    assert hasattr(discord.Interaction, "followup")
    assert hasattr(discord.Interaction, "response")

    # REAL Member through the gateway payload path: Member(data=..., guild=...,
    # state=...) is the constructor family discord.py's state machine uses;
    # __init__ populates _roles from data['roles'] itself (member.py:323).
    # NO Member.__new__ + manual slot — this proves the PAYLOAD populates
    # _roles. Guild/state/interaction are clearly labeled fakes modeling an
    # EMPTY role cache; no login, no network, no gateway.
    from discord.member import Member
    from discord.utils import SnowflakeList

    class FakeState:
        def store_user(self, data):
            import types
            u = types.SimpleNamespace()
            u.id = int(data["id"]); u.name = data["username"]
            return u

    class EmptyCacheGuild:
        """Labeled fake: the empty-role-cache Guild surface Member needs.
        get_role resolves NOTHING (cache empty); default_role is the always
        present @everyone role (id == guild id), as on a real Guild."""
        id = int(GUILD)
        def get_role(self, role_id):
            return None
        @property
        def default_role(self):
            import types
            return types.SimpleNamespace(id=self.id, name="@everyone",
                                         is_default=True)

    member_payload = {
        "user": {"id": USER, "username": "probe", "discriminator": "0",
                 "global_name": None, "avatar": None, "bot": False,
                 "system": False},
        "nick": None,
        "roles": [222222222222222222, 999999999999999999],
        "joined_at": "2026-01-01T00:00:00.000000+00:00",
        "premium_since": None,
        "pending": False,
        "avatar": None,
        "communication_disabled_until": None,
        "flags": 0,
    }
    member = Member(data=dict(member_payload), guild=EmptyCacheGuild(),
                    state=FakeState())
    assert isinstance(member._roles, SnowflakeList), type(member._roles)
    assert sorted(member._roles) == [222222222222222222, 999999999999999999], \
        "real ctor populated _roles from the payload"
    # The cache-dependent public property GENUINELY DROPS the configured
    # role here (empty cache resolves nothing; only @everyone remains) —
    # proof the adapter must read payload ids, not .roles. This is a real
    # drop, not a missing-attribute exception: .roles must not raise.
    public_roles = member.roles
    assert [r.id for r in public_roles] == [int(GUILD)], \
        "public .roles omits both configured ids (cache-dependent)"
    assert 222222222222222222 not in [r.id for r in public_roles]

    # The SHIPPED reader and the SHIPPED extract_facts + policy run on the
    # REAL Member object (labeled fake interaction wrapper), permitted and
    # denied cases.
    ids = pdbot._payload_role_ids(member)
    assert ids == ("222222222222222222", "999999999999999999"), ids

    class FakeInteraction:
        """Labeled fake interaction wrapper around the REAL Member."""
        type = types.SimpleNamespace(name="application_command")
        data = {"name": "wake"}
        id = int(snowflake())
        guild_id = GUILD          # policy compares decimal strings
        user = member             # the REAL discord.Member
        permissions = types.SimpleNamespace(administrator=False)

    facts = pdbot.extract_facts(FakeInteraction())
    assert facts["member"] is True, "real Member passes membership check"
    assert facts["role_ids"] == ids, "extract_facts uses payload ids"
    assert facts["kind"] == "application_command" and facts["command"] == "wake"
    assert facts["guild_id"] == GUILD and facts["user_id"] == USER
    assert pd.authorize(facts, cfg) is None, \
        "policy admits real-Member allowed role with empty cache"

    class DeniedInteraction(FakeInteraction):
        user = Member(data=dict(member_payload, roles=[999999999999999999]),
                      guild=EmptyCacheGuild(), state=FakeState())

    facts_bad = pdbot.extract_facts(DeniedInteraction())
    assert facts_bad["role_ids"] == ("999999999999999999",)
    assert pd.authorize(facts_bad, cfg) is not None, \
        "policy denies real-Member unallowed role"
    print("SDK_OK discord=%s" % discord.__version__)
elif mode == "perms":
    mode_perms()
elif mode == "nowrite":
    mode_nowrite()
elif mode == "wake":
    mode_wake(sys.argv[2] if len(sys.argv) > 2 else None)
elif mode == "receipt":
    mode_receipt(sys.argv[2])
else:
    print("unknown mode"); sys.exit(64)
PYEOF
python3 -m py_compile "$HARNESS" || { fail "harness does not compile"; assert_report; exit 1; }

# --- S5A-01 license artifact, source side (RED before the fix) ---------------
# The bot image must ship the FULL project AGPL text byte-identical to the
# repo LICENSE. Check the source artifact BEFORE building so a missing or
# mutated COPYING is an intended assertion failure, never a build error.
if [ ! -f "$REPO/docker/discord-bot/COPYING" ]; then
  fail "0: docker/discord-bot/COPYING missing (RED — full AGPL text not packaged)"
elif cmp -s "$REPO/LICENSE" "$REPO/docker/discord-bot/COPYING"; then
  pass "0: docker/discord-bot/COPYING byte-identical to root LICENSE"
else
  fail "0: docker/discord-bot/COPYING differs from root LICENSE"
fi

# --- Opt-in Buildx GHA cache seam (CI Discord shard only) --------------------
# PALWARDEN_DISCORD_CACHE=gha is set ONLY by the CI discord shard step. It
# switches the two fixture builds to an EPHEMERAL docker-container builder
# using GitHub's official Actions cache backend (type=gha): the buildx CLI
# reads the runner's ACTIONS_RUNTIME_TOKEN/ACTIONS_RESULTS_URL from its
# step environment. The fixture does not log it or pass it as a command-line
# argument or build input, and fixture files cannot supply cache settings.
# Distinct scope per image; GitHub scopes cache WRITES to the run's own git
# ref, so PRs never read or overwrite each other's caches, and the release
# publisher (plain docker build, never given this env) never consults them.
# --load keeps the image under this run's unique fixture tag in the local
# store, so tag ownership/custody through itest_track_image is unchanged.
# Any cache-path failure (missing runner env, builder creation, or the cached
# build itself) falls back to a CLEAN plain `docker build` — never to a stale
# image. Unset (every local build) keeps the exact pre-existing build path.
pw_build_fixture() { # <tag> <dockerfile-relative-to-repo> <cache-scope> <logfile>
  local tag="$1" dfile="$2" scope="$3" log="$4"
  if [ "${PALWARDEN_DISCORD_CACHE:-}" = "gha" ]; then
    if [ -z "${ACTIONS_RUNTIME_TOKEN:-}" ] || [ -z "${ACTIONS_RESULTS_URL:-}" ]; then
      echo "  cache: runner cache env not present; clean uncached build" >&2
    else
      local candidate="pw-s5a-cache-${TAG}-$$"
      if [ -z "$PW_CACHE_BUILDER" ] && docker buildx create --driver docker-container --name "$candidate" >/dev/null 2>&1; then
        PW_CACHE_BUILDER="$candidate"
      fi
      if [ -n "$PW_CACHE_BUILDER" ]; then
        if docker buildx build --builder "$PW_CACHE_BUILDER" --platform linux/amd64 \
             --cache-from "type=gha,scope=${scope},version=2,timeout=45s" \
             --cache-to "type=gha,mode=max,scope=${scope},version=2,timeout=45s,ignore-error=true" \
             --progress=plain --load -t "$tag" -f "$REPO/$dfile" "$REPO" \
             > "$log" 2>&1; then
          # Soft evidence for the hosted-run review (a warm run shows the
          # import); never asserted — the first run on a fresh ref has
          # nothing to import and must still pass.
          local imp exp hits errors
          imp=$(grep -c "importing cache manifest" "$log" 2>/dev/null || true)
          exp=$(grep -c "exporting cache" "$log" 2>/dev/null || true)
          hits=$(grep -c ' CACHED$' "$log" 2>/dev/null || true)
          errors=$(grep -icE 'ERROR|failed to' "$log" 2>/dev/null || true)
          echo "  cache: scope=${scope} import_lines=${imp:-0} export_lines=${exp:-0} cached_steps=${hits:-0} error_lines=${errors:-0}"
          return 0
        fi
        echo "  cache: cached build failed for $tag; falling back to CLEAN build" >&2
        docker buildx rm "$PW_CACHE_BUILDER" >/dev/null 2>&1 || true
        PW_CACHE_BUILDER=""
      fi
    fi
  fi
  docker build -q -t "$tag" -f "$REPO/$dfile" "$REPO" > "$log" 2>&1
}

# --- builds (real, unique tags; never production names) -----------------------
echo "  building main image $MAIN_IMG ..."
pw_build_fixture "$MAIN_IMG" docker/Dockerfile "palwarden-main" "$SCRATCH/build-main.log" \
  || { fail "main image build failed (see $SCRATCH/build-main.log)"; assert_report; exit 1; }
log_owned "image $MAIN_IMG $(docker image inspect -f '{{.Id}}' "$MAIN_IMG")"
itest_track_image "$MAIN_IMG"   # cleanup untags this run's tag only, never forces
echo "  building bot image $BOT_IMG ..."
pw_build_fixture "$BOT_IMG" docker/discord-bot/Dockerfile "palwarden-discord-bot" "$SCRATCH/build-bot.log" \
  || { fail "bot image build failed (see $SCRATCH/build-bot.log)"; assert_report; exit 1; }
log_owned "image $BOT_IMG $(docker image inspect -f '{{.Id}}' "$BOT_IMG")"
itest_track_image "$BOT_IMG"

# In-image license presence + byte identity: hash the file INSIDE the built
# image and require it to equal the root LICENSE (no trust in build logs).
BOT_DOC_DIR=/usr/share/doc/palwarden-discord-bot
BOT_LICENSE_PATH="$BOT_DOC_DIR/COPYING"
root_hash="$(sha256sum "$REPO/LICENSE" | awk '{print $1}')"
img_hash="$(docker run --rm --entrypoint sha256sum "$BOT_IMG" "$BOT_LICENSE_PATH" 2>/dev/null | awk '{print $1}')"
if [ -n "$img_hash" ] && [ "$img_hash" = "$root_hash" ]; then
  pass "0: built image ships full AGPL text at $BOT_LICENSE_PATH (sha256 == root LICENSE)"
else
  fail "0: in-image license absent or not byte-identical at $BOT_LICENSE_PATH (got '${img_hash:-none}', want $root_hash)"
fi
# NOTICE must point at the SHIPPED location, not only the repository.
notice_txt="$(docker run --rm --entrypoint cat "$BOT_IMG" "$BOT_DOC_DIR/NOTICE" 2>/dev/null)"
assert_contains "$notice_txt" "$BOT_LICENSE_PATH" "0: NOTICE points at the in-image license path"
# Dependency license texts retained: every pinned wheel must still ship its
# own license file (dist-info/licenses/LICENSE* or dist-info/LICENSE* —
# verified per distribution via importlib.metadata, not by glob assumption).
dep_out="$(printf '%s\n' \
 'import importlib.metadata as md' \
 'pins = ["discord.py","aiohttp","audioop-lts","aiohappyeyeballs","aiosignal",' \
 '        "attrs","frozenlist","multidict","propcache","yarl","idna"]' \
 'missing = []' \
 'for name in pins:' \
 '    try:' \
 '        dist = md.distribution(name)' \
 '    except md.PackageNotFoundError:' \
 '        missing.append(name + ":not-installed"); continue' \
 '    files = [f.as_posix() for f in (dist.files or [])' \
 '             if "LICENSE" in f.as_posix().upper()]' \
 '    if not files:' \
 '        missing.append(name + ":no-license-file")' \
 'print("DEP_LICENSES_OK" if not missing else "DEP_LICENSES_MISSING " + ",".join(missing))' \
 | docker run -i --rm --entrypoint python3 "$BOT_IMG" - 2>&1)"
assert_contains "$dep_out" "DEP_LICENSES_OK" "0: all 11 dependency license texts present in image"

# =============================================================================
# Scenario 1 — disabled base: no daemon, no listener, no admission state.
# =============================================================================
itest_create_volume "$P"-dis-ops || { fail "1: could not create the ops volume with a creation token"; assert_report; exit 1; }
log_owned "volume $P-dis-ops"
DIS_FAKE="$SCRATCH/fake-server-disabled"
itest_copy_fixture "$FAKE" "$DIS_FAKE" \
  || { fail '1: could not prepare the disabled-base game fixture'; assert_report; exit 1; }
DIS_ID="$(docker run -d --name "$P"-dis \
  -v "$DIS_FAKE":/opt/palworld/server -v "$P"-dis-ops:/var/lib/palwarden-ops \
  -e UPDATE_ON_START=false -e ADMIN_PASSWORD="$PW_IT" \
  -e KNOCK_ENABLED=false -e IDLE_TIMEOUT=0 -e UPDATE_CHECK=false \
  -e FPS_SAMPLE_INTERVAL=3600 \
  "$MAIN_IMG")" || { fail "1: disabled-base container run failed"; assert_report; exit 1; }
itest_track container "$P-dis" "$DIS_ID"   # removal later needs THIS id, not the name
log_owned "container $P-dis $DIS_ID"
if wait_svc "$P"-dis palworld-server up 180; then
  pass "1: base boot (wanted-up) unchanged"
else
  fail "1: base fake game did not come up"
fi
# s6-rc compiles every longrun into /run/service; a service NOT in the user
# bundle exists but is DOWN. Assert the state, not the path.
svc_state() { docker exec "$1" s6-svstat /run/service/"$2" 2>/dev/null | awk '{print $1}'; }
if [ "$(svc_state "$P"-dis wake-api)" = "down" ]; then
  pass "1: wake-api compiled but DOWN (runtime marker selection)"
else
  fail "1: wake-api state is '$(svc_state "$P"-dis wake-api)', expected down"
fi
if docker exec "$P"-dis test ! -e /run/palwarden-wake/wake.sock; then
  pass "1: no wake socket / no listener"
else
  fail "1: wake socket exists while disabled"
fi
if docker exec "$P"-dis test ! -e /var/lib/palworld/wake; then
  pass "1: no admission state created while disabled"
else
  fail "1: wake state dir exists"
fi
if docker exec "$P"-dis test ! -e /run/secrets; then
  pass "1: no accepted credentials while disabled"
else
  fail "1: /run/secrets exists"
fi
itest_remove_container "$P"-dis || fail "1: could not remove the disabled-base container (ownership uncertain — it SURVIVES and later name use will fail loudly)"

# Scenario 1b — explicit enabled + invalid config fails visibly BEFORE a
# usable service; external mode cannot enable embedded wake.
ext_out="$(docker run --rm -e PALWARDEN_MODE=external -e PALWARDEN_WAKE_ENABLED=true \
   -e PALWORLD_TARGET_HOST=127.0.0.1 "$MAIN_IMG" 2>&1)"; ext_rc=$?
if [ "$ext_rc" != 0 ] && printf '%s' "$ext_out" | grep -qi "embedded"; then
  pass "1b: external+enabled refused (rc=$ext_rc)"
else
  fail "1b: external+enabled not refused (rc=$ext_rc): $ext_out"
fi
# The missing-credential check must reach the credential gate, not a managed
# boot refusal caused by reusing somebody else's game tree without its ops.
NOCRED_FAKE="$SCRATCH/fake-server-nocred"
itest_copy_fixture "$FAKE" "$NOCRED_FAKE" \
  || { fail '1b: could not prepare the missing-credential game fixture'; assert_report; exit 1; }
NOCRED_ID="$(itest_run "$P-nocred" --network none -v "$NOCRED_FAKE":/opt/palworld/server \
   -e UPDATE_ON_START=false -e PALWARDEN_WAKE_ENABLED=true "$MAIN_IMG")" \
  || { fail '1b: could not allocate the missing-credential container'; assert_report; exit 1; }
nocred_rc="$(timeout 45 docker wait "$NOCRED_ID")"; nocred_wait_rc=$?
nocred_out="$(docker logs "$NOCRED_ID" 2>&1)"
itest_remove_container "$P-nocred" || fail '1b: could not remove the missing-credential container'
if [ "$nocred_wait_rc:$nocred_rc" = '0:65' ] && printf '%s' "$nocred_out" | grep -qi 'credential file .* is missing'; then
  pass "1b: enabled without credential fails boot (rc=$nocred_rc)"
else
  fail "1b: missing-credential refusal not observed (wait=$nocred_wait_rc, rc=$nocred_rc): $nocred_out"
fi

# =============================================================================
# Scenario 2 — identity + offline SDK (real import/construction, no gateway).
# =============================================================================
bot_id="$(docker run --rm --entrypoint id "$BOT_IMG" -u):$(docker run --rm --entrypoint id "$BOT_IMG" -g)"
assert_eq "$bot_id" "10001:10001" "2: bot runs as fixed uid/gid 10001:10001"
if docker run --rm --entrypoint pip "$BOT_IMG" check > "$SCRATCH/pipcheck.log" 2>&1; then
  pass "2: pip check clean"
else
  fail "2: pip check failed: $(cat "$SCRATCH/pipcheck.log")"
fi
sdk_out="$(docker run --rm --entrypoint python3 -v "$HARNESS":/harness.py:ro "$BOT_IMG" /harness.py sdk 2>&1)"; sdk_rc=$?
assert_contains "$sdk_out" "SDK_OK discord=2.7.1" "2: real discord.py 2.7.1 import + client/tree/command/Member construction offline"
[ "$sdk_rc" = 0 ] || fail "2: sdk harness rc=$sdk_rc: $sdk_out"

# =============================================================================
# Scenario 3 — overlay render: topology verified BEFORE any start.
# =============================================================================
# S5b: fixture-owned host bindings replace the base's fixed 8211/8088 with
# fresh random ports, PRESERVING the loopback-vs-publication semantics (the
# panel stays 127.0.0.1-bound; nothing is wildcard-published). `!override`
# replaces the base ports list instead of appending to it.
FIXDIR="$REPO/tests/fixtures/discord-wake"
pick_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
PANEL_HOST_PORT="$(pick_port)"
GAME_HOST_PORT="$(pick_port)"
cat > "$FIXTURE" <<EOF
name: $P
services:
  palwarden:
    image: $MAIN_IMG
    container_name: $P-main
    ports: !override
      - "127.0.0.1:$PANEL_HOST_PORT:8088"
      - "127.0.0.1:$GAME_HOST_PORT:8211/udp"
    environment:
      UPDATE_ON_START: "false"
      ADMIN_PASSWORD: "$PW_IT"
      PALWARDEN_WAKE_GUILD_ID: "$GUILD_ID"
      KNOCK_ENABLED: "false"
      KNOCK_COOLDOWN: "20"
      IDLE_TIMEOUT: "0"
      UPDATE_CHECK: "false"
      PUBLIC_HOSTNAME: ""
      DISCORD_WEBHOOK: ""
      FPS_SAMPLE_INTERVAL: "3600"
      PALWARDEN_WEBUI_BIND: "0.0.0.0"
    volumes:
      - $FAKE:/opt/palworld/server
      - $FIXDIR:/fixtures:ro
  wake-bot:
    image: $BOT_IMG
    container_name: $P-bot
    # Offline test posture: replace the gateway entrypoint entirely (a
    # compose command: would only append ARGS to the image entrypoint).
    # The real entrypoint stays in the image; nothing here talks to Discord.
    entrypoint: ["sleep"]
    command: ["infinity"]
    environment:
      # The overlay interpolates this from the HOST env; the harness (and
      # any real bot run) needs the same guild the daemon validates.
      PALWARDEN_WAKE_GUILD_ID: "$GUILD_ID"
    volumes:
      - $HARNESS:/harness.py:ro
      - $FIXDIR:/fixtures:ro
# CREATION tokens (S5CO-03): compose writes these into the volume labels at
# creation; cleanup removes a volume only while its live token still matches.
volumes:
  palworld-server: {labels: {pw-itest.owner: "${VTOK[palworld-server]}"}}
  palworld-saved: {labels: {pw-itest.owner: "${VTOK[palworld-saved]}"}}
  palwarden-state: {labels: {pw-itest.owner: "${VTOK[palwarden-state]}"}}
  palwarden-backups: {labels: {pw-itest.owner: "${VTOK[palwarden-backups]}"}}
  palwarden-config-snapshots: {labels: {pw-itest.owner: "${VTOK[palwarden-config-snapshots]}"}}
  palwarden-config-backups: {labels: {pw-itest.owner: "${VTOK[palwarden-config-backups]}"}}
  palwarden-ops: {labels: {pw-itest.owner: "${VTOK[palwarden-ops]}"}}
# SOLI-02: both fixture networks are EXTERNAL with explicit random names,
# created through the registry boundary before the first up and verified
# before every attach. Compose cannot delete external networks on down,
# and a same-name replacement is refused by the pre-up gate instead of being
# attached to. Topology is unchanged: main on the project default, the bot
# only on the isolated wake-egress bridge. Production compose files are NOT
# modified — this is fixture-only lifecycle wiring.
networks:
  default:
    external: true
    name: ${P}_default
  wake-egress:
    external: true
    name: ${P}_wake-egress
EOF
render="$($CO config 2>&1)"; render_rc=$?
[ "$render_rc" = 0 ] || fail "3: overlay render failed: $render"
if printf '%s' "$render" | grep -q '"user": "10001:10001"\|user: 10001:10001'; then
  pass "3: bot user 10001:10001"
else
  fail "3: bot user not pinned in render"
fi
if printf '%s' "$render" | grep -q 'read_only: true'; then
  pass "3: bot read_only root"
else
  fail "3: bot not read_only"
fi
if printf '%s' "$render" | grep -q 'no-new-privileges'; then
  pass "3: no-new-privileges"
else
  fail "3: no-new-privileges missing"
fi
if printf '%s' "$render" | grep -q 'ALL'; then
  pass "3: cap_drop ALL"
else
  fail "3: cap_drop ALL missing"
fi
if printf '%s' "$render" | grep -q 'wake-egress'; then
  pass "3: dedicated bot egress network"
else
  fail "3: bot egress network missing"
fi
# bot must have NO ports and main must NOT attach to wake-egress
python3 - "$BASE" "$OVERLAY" "$FIXTURE" "$P" <<'PYEOF' || exit 1
import os, subprocess, sys, yaml
base, overlay, fixture, proj = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
env = {"COMPOSE_PROFILES": "embedded", "PATH": __import__("os").environ["PATH"]}
out = subprocess.run(["docker", "compose", "--project-name", proj, "-f", base,
                      "-f", overlay, "-f", fixture, "config"],
                     capture_output=True, text=True, env=env).stdout
cfg = yaml.safe_load(out)
bot = cfg["services"]["wake-bot"]
main = cfg["services"]["palwarden"]
assert not bot.get("ports"), "bot must publish no ports"
assert bot.get("networks") and set(bot["networks"]) == {"wake-egress"}, "bot on egress only"
assert "wake-egress" not in (main.get("networks") or {}), "main must not attach to wake-egress"
assert not bot.get("env_file"), "bot must not inherit main env_file"
socks = [v for v in bot["volumes"] if "/run/palwarden-wake" in v["target"]]
assert socks and socks[0].get("read_only"), "bot socket mount must be read-only"
assert not any("palwarden-state" in v["source"] or "/var/lib/palworld" == v["target"]
               for v in bot["volumes"]), "bot must not mount main state"
print("RENDER_TOPOLOGY_OK")
PYEOF
pass_or_fail=$?
if [ "$pass_or_fail" = 0 ]; then
  pass "3: rendered topology (no ports, egress-only bot, RO socket, no state mount, no env_file)"
else
  fail "3: rendered topology assertions failed"
fi

# Seed the secret volumes BEFORE the first up (compose reuses existing
# project-named volumes). Values go through STDIN only — never argv/env; the
# seeding script is delivered as a read-only file so stdin stays free.
cat > "$SCRATCH/seed.py" <<'PYEOF'
import os, sys
wake, token = sys.stdin.read().splitlines()[:2]
def put(path, value, uid, gid):
    with open(path, "w") as f:
        f.write(value + "\n")
    os.chown(path, uid, gid); os.chmod(path, 0o600)
# Owner-specific copies of the SAME scoped wake credential (read_credential
# requires root-or-reader ownership + no group/other bits): main's daemon
# reads as steam(1000); the bot reads as 10001.
put("/m1/palwarden_wake", wake, 1000, 1000)
put("/m2/palwarden_wake", wake, 10001, 10001)
put("/m2/discord_bot", token, 10001, 10001)
print("SEEDED")
PYEOF
for v in "$P"_palwarden-wake-socket "$P"_palwarden-wake-secret "$P"_palwarden-bot-secret; do
  itest_create_volume "$v" || { fail "3: could not create $v with a creation token"; assert_report; exit 1; }
  log_owned "volume $v"
done
# Seed via create+start so the ACTUAL container id is recorded before it can
# exit: `--rm` normally auto-removes it, but an interrupted seeding leaves the
# recorded incarnation for the registry to remove by exact id (S5CO-03 — the
# former cleanup removed this name unconditionally).
seed_rc=0
SEED_ID="$(docker create -i --rm --name "$P"-seed \
      -v "$P"_palwarden-wake-secret:/m1 -v "$P"_palwarden-bot-secret:/m2 \
      -v "$SCRATCH/seed.py":/s.py:ro \
      python:3.13-slim python3 /s.py)" \
  && itest_track container "$P"-seed "$SEED_ID" \
  && printf '%s\n%s\n' "$WAKE_SECRET" "$DISCORD_TOKEN" \
       | docker start -i "$P"-seed > "$SCRATCH/seed.log" 2>&1 || seed_rc=$?
[ "$seed_rc" = 0 ] || fail "secret volume seeding failed (rc=$seed_rc)"

# --- up ----------------------------------------------------------------------
# Creation boundary for the EXTERNAL fixture networks (SOLI-02): absent =>
# create through the collision-refusing registry and record the FULL returned
# ID; present => must already be this run's recorded incarnation (a foreign
# occupant is refused loudly BEFORE compose can attach to it by name).
export COMPOSE_PROFILES=embedded
pre_up_gate || { fail "3: fixture network creation/gate failed (unknown occupant preserved; refusing to attach)"; assert_report; exit 1; }
log_owned "network $NET_DEFAULT $(docker network inspect -f '{{.Id}}' "$NET_DEFAULT")"
log_owned "network $NET_EGRESS $(docker network inspect -f '{{.Id}}' "$NET_EGRESS")"
$CO up -d > "$SCRATCH/up.log" 2>&1 || { fail "3: compose up failed: $(cat "$SCRATCH/up.log")"; assert_report; exit 1; }
MAIN="$P-main"; BOT="$P-bot"
{
  docker inspect -f '{{.Id}} {{.Config.Image}}' "$MAIN" "$BOT"
  docker volume ls -q --filter "label=com.docker.compose.project=$P"
  docker network ls -q --filter "label=com.docker.compose.project=$P"
} >> "$OWN_LOG"
# Register every compose-created resource with VERIFIED provenance (volume
# creation tokens, live container/network IDs) — the ledger above is
# bookkeeping only and grants no deletion authority (S5C-02/S5CO-03).
track_stack
if wait_svc "$MAIN" palworld-server up 180; then pass "3: main booted with overlay (fake game up)"; else fail "3: overlay main did not boot"; assert_report; exit 1; fi
if [ "$(svc_state "$MAIN" wake-api)" = "up" ]; then
  pass "3: wake-api supervised (enabled via overlay)"
else
  fail "3: wake-api not running with overlay"
fi
i=0; until docker exec "$MAIN" test -S /run/palwarden-wake/wake.sock; do i=$((i+1)); [ $i -gt 60 ] && break; sleep 1; done
if docker exec "$MAIN" test -S /run/palwarden-wake/wake.sock; then
  pass "3: wake socket bound"
else
  fail "3: wake socket never appeared"
fi

# =============================================================================
# Scenario 4 — actual permission probe under bot uid 10001 (root exec is NOT
# the probe): wrong mode must fail the connect, correct mode must succeed.
# =============================================================================
dir_stat="$(docker exec "$MAIN" stat -c '%U %G %a' /run/palwarden-wake)"
assert_eq "$dir_stat" "steam wake-connect 750" "4: pinned socket dir steam:wake-connect 0750"
sock_stat="$(docker exec "$MAIN" stat -c '%U %G %a' /run/palwarden-wake/wake.sock)"
assert_eq "$sock_stat" "steam wake-connect 660" "4: socket steam:wake-connect 0660"
# Wrong permission first: drop group write -> bot uid cannot connect.
docker exec -u root "$MAIN" chmod 0640 /run/palwarden-wake/wake.sock
if docker exec "$BOT" python3 /harness.py perms >/dev/null 2>&1; then
  fail "4: bot connected with socket mode 0640 (group write required!)"
else
  pass "4: bot uid refused at wrong socket mode"
fi
docker exec -u root "$MAIN" chmod 0660 /run/palwarden-wake/wake.sock
perms_out="$(docker exec "$BOT" python3 /harness.py perms)"
assert_contains "$perms_out" "PERMS_OK uid=10001" "4: bot uid 10001 connects at correct mode"
if docker exec "$BOT" python3 /harness.py nowrite | grep -q NOWRITE_OK; then
  pass "4: socket volume read-only from the bot"
else
  fail "4: bot could write the socket volume"
fi
# The bot must not see main's state/ops/game trees at all.
if docker exec "$BOT" sh -c 'ls /var/lib/palworld /var/lib/palwarden-ops /opt/palworld 2>&1' | grep -q "No such file"; then
  pass "4: no main state/ops/game mounts in the bot"
else
  fail "4: bot sees main trees"
fi

# =============================================================================
# Scenario 5 — REAL roundtrip: manual stop -> bot-uid wake -> fenced start ->
# REST readiness -> truthful receipt; duplicate interaction replays, no extra
# start. The boot start is the entrypoint's wanted-up design, NOT a wake.
# =============================================================================
docker cp "$STUB" "$MAIN":/stub.py >/dev/null
docker exec -d "$MAIN" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
wait_rest "$MAIN" info || { fail "5: REST stub info endpoint never ready"; assert_report; exit 1; }
base_starts="$(game_starts "$MAIN")"
if [ "$base_starts" -ge 1 ]; then
  pass "5: baseline boot start counted ($base_starts)"
else
  fail "5: no boot start visible"
fi
if docker exec "$MAIN" palworld-graceful-stop --wait 0 > "$SCRATCH/stop.log" 2>&1; then
  pass "5: manual graceful stop accepted"
else
  fail "5: graceful stop failed: $(cat "$SCRATCH/stop.log")"
fi
wait_svc "$MAIN" palworld-server down 90 || fail "5: server did not stop"
wake_out="$(docker exec "$BOT" python3 /harness.py wake 2>&1)"; wake_rc=$?
printf '%s\n' "$wake_out" > "$SCRATCH/wake.json"
[ "$wake_rc" = 0 ] || { fail "5: wake roundtrip rc=$wake_rc: $wake_out"; }
receipt="$(printf '%s' "$wake_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["post"].get("receipt",""))' 2>/dev/null)"
final_status="$(printf '%s' "$wake_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("final",{}).get("status",""))' 2>/dev/null)"
if printf '%s' "$receipt" | grep -Eq '^[0-9a-f]{32}$'; then
  pass "5: accepted response carried a receipt (identity from the RESPONSE, no DB peek)"
else
  fail "5: no receipt in accepted response: $wake_out"
fi
assert_eq "$final_status" "ready" "5: receipt polled to truthful terminal result (ready/start_ready)"
wait_svc "$MAIN" palworld-server up 120 || fail "5: fenced wake did not start the game"
after_starts="$(game_starts "$MAIN")"
assert_eq "$after_starts" "$((base_starts + 1))" "5: exactly ONE additional start from the wake"
# Duplicate SAME interaction id: replay of the same receipt, zero new starts.
dup_out="$(docker exec "$BOT" python3 /harness.py wake "$(printf '%s' "$wake_out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["interaction_id"])')" 2>&1)"
dup_receipt="$(printf '%s' "$dup_out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["post"].get("receipt",""))' 2>/dev/null)"
assert_eq "$dup_receipt" "$receipt" "5: duplicate interaction replays the same receipt"
assert_eq "$(game_starts "$MAIN")" "$after_starts" "5: duplicate added no start"
# GET by receipt id (response-derived) stays truthful.
get_out="$(docker exec "$BOT" python3 /harness.py receipt "$receipt" 2>&1)"
assert_contains "$get_out" '"status": "ready"' "5: receipt GET truthful"

# =============================================================================
# Scenario 6 — force-recreate with SAME named volumes: DB/receipt/replay/
# quota continuity + socket mode/group + reconnect without any bot wake.
# =============================================================================
pre_up_gate || { fail "6: pre-up network gate failed (unknown occupant preserved; refusing to attach)"; assert_report; exit 1; }
$CO up -d --force-recreate > "$SCRATCH/recreate.log" 2>&1 \
  || fail "6: force-recreate failed: $(cat "$SCRATCH/recreate.log")"
track_stack   # new container incarnation; volumes/networks re-verified same
wait_svc "$MAIN" palworld-server up 180 || fail "6: main did not boot after recreate"
i=0; until docker exec "$MAIN" test -S /run/palwarden-wake/wake.sock; do i=$((i+1)); [ $i -gt 60 ] && break; sleep 1; done
assert_eq "$(docker exec "$MAIN" stat -c '%U %G %a' /run/palwarden-wake/wake.sock)" \
  "steam wake-connect 660" "6: socket mode/group survive recreation"
perms_out="$(docker exec "$BOT" python3 /harness.py perms)"
assert_contains "$perms_out" "PERMS_OK" "6: bot reconnect permissions survive recreation"
get_out="$(docker exec "$BOT" python3 /harness.py receipt "$receipt" 2>&1)"
assert_contains "$get_out" '"status": "ready"' "6: receipt/DB continuity across recreation"
dup_out="$(docker exec "$BOT" python3 /harness.py wake "$(printf '%s' "$wake_out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["interaction_id"])')" 2>&1)"
dup_receipt="$(printf '%s' "$dup_out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["post"].get("receipt",""))' 2>/dev/null)"
assert_eq "$dup_receipt" "$receipt" "6: replay/quota continuity across recreation (same receipt, no new intent)"
# The recreate boots the game by design (wanted-up) in a NEW container whose
# log starts empty: exactly one start there, and the replay probe above proves
# no new intent. A reconnect-triggered bot wake would have created a SECOND
# receipt — the duplicate probe returning the SAME receipt rules that out.
recreated_starts="$(game_starts "$MAIN")"
assert_eq "$recreated_starts" "1" "6: recreated container booted once (wanted-up); reconnect triggered no bot wake"

lifecycle_diag() { # tag — dump lock holder/state/processes from OWN container
  docker exec -u root "$MAIN" python3 -c '
import os, sys
sys.path.insert(0, "/usr/local/lib")
import palwarden_lifecycle as lc
try:
    print("holder:", lc._holder_summary(lc._lock_path()))
except Exception as e:
    print("holder_err", e)
try:
    print("state:", lc.read_state())
except Exception as e:
    print("state_err", e)
lp = os.path.realpath(lc._lock_path())
for p in os.listdir("/proc"):
    if not p.isdigit():
        continue
    try:
        cmd = open("/proc/%s/cmdline" % p, "rb").read().decode("utf-8", "replace")
        fds = os.listdir("/proc/%s/fd" % p)
    except OSError:
        continue
    for fd in fds:
        try:
            if os.path.realpath("/proc/%s/fd/%s" % (p, fd)) == lp:
                print("lock_fd_holder", p, cmd.replace(chr(0), " ")[:120])
        except OSError:
            pass
print("--- process list ---")
for p in sorted(os.listdir("/proc"), key=lambda x: int(x) if x.isdigit() else 0):
    if not p.isdigit():
        continue
    try:
        cmd = open("/proc/%s/cmdline" % p, "rb").read().decode("utf-8", "replace")
        st = open("/proc/%s/stat" % p).read().rsplit(")", 1)[1].split()[0]
    except OSError:
        continue
    print(p, st, cmd.replace(chr(0), " ")[:140])
' > "$SCRATCH/lc-$1.txt" 2>&1 || true
  # jobd liveness + queue contents (own container only)
  echo "--- svc states ---" >> "$SCRATCH/lc-$1.txt"
  docker exec -u root "$MAIN" s6-svstat /run/service/jobd >> "$SCRATCH/lc-$1.txt" 2>&1 || true
  docker exec -u root "$MAIN" s6-svstat /run/service/palworld-server >> "$SCRATCH/lc-$1.txt" 2>&1 || true
  echo "--- queue ---" >> "$SCRATCH/lc-$1.txt"
  docker exec -u root "$MAIN" sh -c 'ls -la /var/lib/palworld/jobs/ 2>/dev/null; ls -la /var/lib/palworld/jobs/running/ 2>/dev/null' >> "$SCRATCH/lc-$1.txt" 2>&1 || true
}

# SOLI-01: bounded, sanitized precondition evidence for the scenario-13
# busy-retire subcase. Prints ONLY allowlisted safe fields (service wanted/
# observed state, lifecycle generation/status, lock holder, cooldown marker
# age/remaining, BOOTTIME, start counts) — never bodies, tokens or env.
precond_evidence() { # tag -> writes $SCRATCH/13-evidence-<tag>.txt, prints path
  local ev="$SCRATCH/13-evidence-$1.txt"
  {
    echo "tag=$1"
    echo "boottime=$(docker exec "$MAIN" cat /proc/uptime 2>&1 | head -1)"
    echo "game_starts=$(game_starts "$MAIN")"
    echo "svc_state=$(svc_state "$MAIN" palworld-server)"
    echo "wanted=$(docker exec "$MAIN" sh -c 'test -e /run/service/palworld-server/down && echo down || echo up' 2>&1)"
    docker exec -u root "$MAIN" python3 -c '
import sys
sys.path.insert(0, "/usr/local/lib")
import palwarden_lifecycle as lc
try:
    print("lifecycle_state:", lc.read_state())
except Exception as e:
    print("lifecycle_state_err:", type(e).__name__)
try:
    print("lock_holder:", lc._holder_summary(lc._lock_path()))
except Exception as e:
    print("lock_holder_err:", type(e).__name__)
try:
    import palwarden_ops
    cd_s = int(palwarden_ops.resolve()["KNOCK_COOLDOWN"])
    active, age_ms = lc.cooldown_status(lc.cooldown_path(), cd_s)
    # cooldown_status reports age in MILLISECONDS; this line is labelled in
    # seconds, so convert explicitly before computing remaining (SOLP-01).
    age_s = None if age_ms is None else age_ms / 1000.0
    print("cooldown: configured_s=%d state=%s age_s=%s remaining_s=%s" % (
        cd_s, active, age_s,
        max(0.0, cd_s - age_s) if (age_ms is not None and active == "active") else 0))
except Exception as e:
    print("cooldown_err:", type(e).__name__)
' 2>&1 | head -12
  } > "$ev" 2>&1 || true
  printf '%s' "$ev"
}

# VR2: bounded, strictly READ-ONLY cooldown settle BEFORE the sole scenario-13
# precondition submit. Mirrors the producer contract exactly
# (lib/palwarden_lifecycle.py cooldown_status/start_if_down): missing|expired
# proceed; active re-polls, bounded by POLL COUNT (the unit harness stubs
# sleep as a no-op, so a wall-clock deadline would busy-spin unbounded);
# invalid fails closed immediately (the producer itself refuses with
# failed_cooldown_corrupt); a failing docker exec or empty/unparseable output
# fails closed — silence is never settlement. No marker create/clear/age/
# forge, no service ops, no receipt GET (a GET drives conservative reconcile
# and would mutate the unknown-slot custody this scenario depends on).
cooldown_settle() { # -> 0 settled (missing/expired); 1 fail-closed
  local i=0 out
  while [ "$i" -lt 30 ]; do
    out="$(docker exec -u root "$MAIN" python3 -c '
# vr2-cooldown-query
import sys
sys.path.insert(0, "/usr/local/lib")
import palwarden_lifecycle as lc, palwarden_ops
cd_s = int(palwarden_ops.resolve()["KNOCK_COOLDOWN"])
st, _age = lc.cooldown_status(lc.cooldown_path(), cd_s)
print(st)' 2>/dev/null)" || return 1
    case "$out" in
      missing|expired) return 0 ;;
      active) ;;
      *) return 1 ;;
    esac
    i=$((i+1)); sleep 1
  done
  return 1
}

# =============================================================================
# S5b scenario 7 — ACTUAL bot-context isolation (A8 part 1, fail-fast).
# Every assertion below runs INSIDE the real wake-bot container as the real
# uid/caps/security/mount config (entrypoint replaced by `sleep` only — the
# only deviation, labeled in the fixture). A forbidden route that turns out
# REACHABLE here is a BLOCKED finding: save the evidence, stop, never
# "green" it by weakening the topology.
# =============================================================================
kvp() { printf '%s\n' "$1" | grep "^$2=" | head -1 | cut -d= -f2-; }
in_set() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
refused_http() { case "$1" in 400|401|404|405) return 0 ;; *) return 1 ;; esac; }
poll_receipt() { # receipt deadline_s -> prints final GET output
  local r="$1" lim="$2" i=0 out=""
  while [ "$i" -lt "$lim" ]; do
    out="$(docker exec "$BOT" python3 /harness.py receipt "$r" 2>/dev/null)"
    if printf '%s' "$out" | grep -Eq '"status": "(already_running|ready|started_unverified|cooldown|refused|failed|unknown)"'; then
      printf '%s' "$out"; return 0
    fi
    i=$((i+1)); sleep 2
  done
  printf '%s' "$out"; return 1
}
poll_receipt_strict() { # receipt deadline_s -> waits for a VALIDATED terminal
  # wake outcome; unknown is transient here (job terminal-but-unreconciled),
  # never the truth this caller asserts.
  local r="$1" lim="$2" i=0 out=""
  while [ "$i" -lt "$lim" ]; do
    out="$(docker exec "$BOT" python3 /harness.py receipt "$r" 2>/dev/null)"
    if printf '%s' "$out" | grep -Eq '"status": "(already_running|ready|started_unverified|cooldown|refused|failed)"'; then
      printf '%s' "$out"; return 0
    fi
    i=$((i+1)); sleep 2
  done
  printf '%s' "$out"; return 1
}
send_knock() { # Send a UDP knock from inside main, whether or not anything is listening.
  docker exec "$MAIN" python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.sendto(b"s5b-knock", ("127.0.0.1", 8211))' >/dev/null 2>&1
}
snowflake_now() {
  python3 -c 'import time; print((int(time.time() * 1000) - 1420070400000) << 22)'
}

S7_PATHS=(/var/lib/palworld /var/lib/palworld/wake /var/lib/palworld/jobs \
          /opt/palworld/server /opt/palworld/backups \
          /opt/palworld/config-backups /opt/palworld/config-snapshots \
          /var/lib/palwarden-ops /etc/palworld /etc/palworld/webui.env \
          /etc/palworld/settings.env)
ctx_out="$(docker exec "$BOT" env PWTEST_PATHS="$(IFS=:; printf '%s' "${S7_PATHS[*]}")" \
  python3 /fixtures/bot_ctx.py paths privileges socket tmpfs secrets pids ifaces 2>&1)"
ctx_rc=$?
[ "$ctx_rc" = 0 ] || fail "7: bot_ctx probe failed rc=$ctx_rc: $ctx_out"
_i=0
for _p in "${S7_PATHS[@]}"; do
  assert_eq "$(kvp "$ctx_out" "path$_i")" "missing" \
    "7: bot cannot stat main path $_p"
  _i=$((_i+1))
done
assert_eq "$(kvp "$ctx_out" "cap_eff_zero")" "yes" "7: bot effective capabilities are empty"
assert_eq "$(kvp "$ctx_out" "no_new_privs")" "1" "7: no-new-privileges active in the actual context"
assert_eq "$(kvp "$ctx_out" "setuid0")" "eperm" "7: bot uid cannot setuid(0) (positive privilege control)"
for _att in sock_unlink sock_rename sock_bind sockdir_write; do
  _v="$(kvp "$ctx_out" "$_att")"
  case "$_v" in errno*) pass "7: bot $_att refused ($_v)" ;; *)
    fail "7: BLOCKED — bot $_att SUCCEEDED ($_v): socket volume not read-only in the actual context" ;;
  esac
done
assert_eq "$(kvp "$ctx_out" "sock_inode_same")" "yes" "7: original socket inode survives all attempts"
assert_eq "$(kvp "$ctx_out" "tmpfs")" "present" "7: bot /tmp is tmpfs"
assert_eq "$(kvp "$ctx_out" "tmpfs_size_bounded")" "yes" "7: bot tmpfs is size-bounded"
assert_eq "$(kvp "$ctx_out" "secrets_count")" "2" "7: bot secrets volume holds exactly its own two files"
assert_eq "$(kvp "$ctx_out" "secrets_owner_only")" "yes" "7: bot secret files owner-uid 0600"
assert_eq "$(kvp "$ctx_out" "main_pids_visible")" "0" "7: no main-container processes visible from the bot (PID namespace)"
assert_eq "$(kvp "$ctx_out" "ifaces")" "eth0,lo" "7: bot has only lo + its single egress interface"
# The ORIGINAL listener still serves a legitimate scoped request after every
# unlink/replace/rebind attempt (identity from the scenario-5 receipt).
get7="$(docker exec "$BOT" python3 /harness.py receipt "$receipt" 2>&1)"
assert_contains "$get7" '"status": "ready"' "7: legitimate scoped request still served after socket attacks"
# A2 at the actual socket: forbidden routes/verbs/encoded aliases are refused
# by the daemon itself — never answered by a panel/proxy fallback.
routes_out="$(docker exec "$BOT" python3 /fixtures/wake_probe.py routes 2>&1)"
for _r in admin_route shutdown_route config_route token_route jobs_route \
          static_route engine_metrics encoded_alias dotdot put_verb delete_verb; do
  _c="$(kvp "$routes_out" "$_r")"
  if refused_http "$_c"; then
    pass "7: socket route $_r refused by the daemon (HTTP $_c)"
  else
    fail "7: BLOCKED — socket route $_r answered HTTP $_c (fallback/reachability finding)"
  fi
done

# =============================================================================
# S5b scenario 8 — network probes FROM the actual bot context. Every negative
# is paired with a positive control proving the target was LIVE (a timeout
# against a dead target is never isolation evidence).
# =============================================================================
MAIN_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$MAIN")"
BOT_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$BOT")"
GW_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$BOT")"
# Positive controls first: panel live on host loopback and inside main; REST
# live inside main through the REAL REST client with the real admin credential.
host_panel="$(python3 -c "
import urllib.request, urllib.error
try:
    r = urllib.request.urlopen('http://127.0.0.1:$PANEL_HOST_PORT/api/health', timeout=5)
    print('HTTP', r.status)
except urllib.error.HTTPError as e:
    print('HTTP', e.code)
except Exception as e:
    print('FAIL', type(e).__name__)")"
assert_contains "$host_panel" "HTTP" "8: panel is LIVE on the host loopback binding (positive control)"
main_panel="$(docker exec "$MAIN" python3 -c '
import urllib.request
try:
    r = urllib.request.urlopen("http://127.0.0.1:8088/api/health", timeout=5)
    print("HTTP", r.status)
except Exception as e:
    print("FAIL", type(e).__name__)')"
assert_contains "$main_panel" "HTTP" "8: panel is LIVE inside main (positive control)"
docker cp "$STUB" "$MAIN":/stub.py >/dev/null
docker exec -d "$MAIN" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
wait_rest "$MAIN" metrics || { fail "8: REST stub metrics endpoint never ready"; assert_report; exit 1; }
docker exec "$MAIN" palworld-api metrics >"$SCRATCH/metrics8.log" 2>&1; api8_rc=$?
assert_eq "$api8_rc" "0" "8: REST is LIVE inside main via the real REST client (positive control)"
# Denied from the bot context (bounded 3s probes, own services only):
probe_out="$(docker exec "$BOT" python3 /fixtures/net_probe.py 3 \
  main_panel="$MAIN_IP:8088" main_rest="$MAIN_IP:8212" \
  gw_panel="$GW_IP:$PANEL_HOST_PORT" gw_rest="$GW_IP:8212" \
  gw_game_tcp="$GW_IP:$GAME_HOST_PORT" self_panel="127.0.0.1:8088" \
  self_rest="127.0.0.1:8212" 2>&1)"
printf '%s\n' "$probe_out" > "$SCRATCH/8-probes.txt"
[ -n "$GW_IP" ] || fail "8: fixture error — bot gateway address is empty"
_v="$(kvp "$probe_out" main_panel)"
if in_set "$_v" "unreachable timeout refused"; then
  pass "8: bot cannot reach main panel ($_v)"
else
  fail "7/8: BLOCKED — bot reached main panel via $_v"
fi
_v="$(kvp "$probe_out" main_rest)"
if in_set "$_v" "unreachable timeout refused"; then
  pass "8: bot cannot reach main REST ($_v)"
else
  fail "7/8: BLOCKED — bot reached main REST via $_v"
fi
# The panel publish is loopback-bound on the host: from the gateway side the
# connection is refused while the positive control above proved it live.
_v="$(kvp "$probe_out" gw_panel)"
if in_set "$_v" "refused unreachable timeout"; then
  pass "8: loopback-bound panel not reachable via host gateway from bot ($_v)"
else
  fail "7/8: BLOCKED — loopback-bound panel reachable from bot via gateway"
fi
_v="$(kvp "$probe_out" gw_rest)"
if in_set "$_v" "refused unreachable timeout"; then
  pass "8: unpublished REST not reachable via host gateway from bot ($_v)"
else
  fail "7/8: BLOCKED — REST reachable from bot via gateway"
fi
_v="$(kvp "$probe_out" gw_game_tcp)"
if in_set "$_v" "refused unreachable timeout"; then
  pass "8: game port publishes UDP only; TCP via gateway refused ($_v)"
else
  fail "7/8: BLOCKED — game TCP reachable from bot via gateway"
fi
assert_eq "$(kvp "$probe_out" self_panel)" "refused" "8: probe control — bot loopback panel port refused (nothing listens)"
assert_eq "$(kvp "$probe_out" self_rest)" "refused" "8: probe control — bot loopback REST port refused (nothing listens)"
if [ "${MAIN_IP%.*}" != "${BOT_IP%.*}" ]; then
  pass "8: bot and main sit on different subnets (separate bridges)"
else
  fail "8: bot and main share a subnet (${MAIN_IP%.*}.x)"
fi

# =============================================================================
# S5b scenario 9 — sentinel REST impersonator INSIDE the actual sidecar at
# the game REST port, same uid/caps. The real main REST client (and the real
# wake readiness path) must never deliver admin Authorization to it. The
# sentinel is the synthetic fixture admin password; only counts are printed.
# =============================================================================
if ! docker exec "$MAIN" palworld-graceful-stop --wait 0 >"$SCRATCH/stop9.log" 2>&1; then
  fail "9: graceful stop failed"
fi
wait_svc "$MAIN" palworld-server down 90 || fail "9: server did not stop"
printf '%s\n' "$PW_IT" | docker exec -i "$BOT" sh -c 'umask 077; cat > /tmp/s9'
docker exec -d "$BOT" sh -c 'python3 /fixtures/sentinel_rest.py < /tmp/s9 >/tmp/imp.log 2>&1'
# The ready log is printed BEFORE bind in sentinel_rest.py. Probe its actual
# listener via the uncounted stats endpoint, preserving the capture counts.
if ! docker exec "$BOT" python3 -c '
import json, sys, time, urllib.request
end = time.monotonic() + 30
last = "not_attempted"
while time.monotonic() < end:
    try:
        with urllib.request.urlopen("http://127.0.0.1:8212/__stats",
                timeout=max(0.001, min(1, end - time.monotonic()))) as response:
            stats = json.load(response)
        if stats == {"requests": 0, "matches": 0}:
            print("IMPERSONATOR_LISTENER_READY")
            sys.exit(0)
        last = "unexpected_stats"
    except (OSError, ValueError) as exc:
        last = type(exc).__name__
    time.sleep(min(0.25, max(0, end - time.monotonic())))
print("IMPERSONATOR_LISTENER_TIMEOUT last=" + last, file=sys.stderr)
sys.exit(1)'; then
  fail "9: impersonator listener never answered clean initial stats"
  assert_report; exit 1
fi
imp_ready="$(docker exec "$BOT" cat /tmp/imp.log 2>/dev/null)"
assert_contains "$imp_ready" "IMPERSONATOR_READY" "9: impersonator live inside the sidecar at the REST port"
assert_contains "$imp_ready" "uid=10001" "9: impersonator runs as the actual bot uid"
ctl9="$(docker exec -i "$BOT" python3 - <<'PY'
import base64, json, urllib.request
sent = open("/tmp/s9").read().strip()
auth = base64.b64encode(("admin:" + sent).encode()).decode()
r = urllib.request.Request("http://127.0.0.1:8212/v1/api/info")
r.add_header("Authorization", "Basic " + auth)
urllib.request.urlopen(r, timeout=5).read()
with urllib.request.urlopen("http://127.0.0.1:8212/__stats", timeout=5) as s:
    print(json.dumps(json.load(s)))
PY
)"
assert_eq "$ctl9" '{"requests": 1, "matches": 1}' "9: impersonator positive control — captures and matches the sentinel Authorization when sent to IT"
docker exec "$MAIN" palworld-api metrics >"$SCRATCH/metrics9.log" 2>&1; api9_rc=$?
assert_eq "$api9_rc" "0" "9: real main REST client operation succeeded (live target)"
stats9="$(docker exec "$BOT" python3 -c 'import json, urllib.request; print(json.dumps(json.load(urllib.request.urlopen("http://127.0.0.1:8212/__stats", timeout=5))))')"
assert_eq "$stats9" '{"requests": 1, "matches": 1}' "9: main REST traffic NEVER reached the sidecar impersonator (zero new captures, zero Authorization deliveries)"
# The legitimate Unix wake still works while the impersonator sits there.
# Fresh user id: the per-player window from scenario 5 may still be open.
base9="$(game_starts "$MAIN")"
IID9="$(snowflake_now)"
w9="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 500000000000000009 "$IID9" 2>&1)"
receipt9="$(grep -o 'receipt=[0-9a-f]*' <<<"$w9" | head -1 | cut -d= -f2)"
if poll_receipt "$receipt9" 90 >"$SCRATCH/9-receipt.out"; then
  pass "9: legitimate wake reached a terminal truthful state with impersonator present"
else
  fail "9: legitimate wake never terminal: $(cat "$SCRATCH/9-receipt.out")"
fi
assert_contains "$(cat "$SCRATCH/9-receipt.out")" '"status": "ready"' "9: legitimate wake truthful to ready with impersonator present"
wait_svc "$MAIN" palworld-server up 120 || fail "9: wake did not start the game"
assert_eq "$(game_starts "$MAIN")" "$((base9 + 1))" "9: exactly one fenced start with impersonator present"
# Sentinel leak scan (count-only proofs; values never printed).
leak_logs="$( { docker logs "$MAIN" 2>&1; docker logs "$BOT" 2>&1; } | grep -c "$PW_IT" || true)"
assert_eq "$leak_logs" "0" "9: admin sentinel absent from container logs (count-only)"
leak_db="$(docker exec "$MAIN" sh -c "grep -ac '$PW_IT' /var/lib/palworld/wake/receipts.sqlite3" || true)"
assert_eq "$leak_db" "0" "9: admin sentinel absent from the wake DB (count-only)"
leak_jobs="$(docker exec "$MAIN" sh -c "grep -rac '$PW_IT' /var/lib/palworld/jobs 2>/dev/null | awk -F: '{s+=\$2} END {print s+0}'" || true)"
assert_eq "$leak_jobs" "0" "9: admin sentinel absent from job records (count-only)"
leak_resp="$(printf '%s%s' "$w9" "$(cat "$SCRATCH/9-receipt.out")" | grep -c "$PW_IT" || true)"
assert_eq "$leak_resp" "0" "9: admin sentinel absent from bot-side replies (count-only)"
docker exec "$BOT" rm -f /tmp/s9 >/dev/null 2>&1

# =============================================================================
# S5b scenario 10 — recreate with a saved UDP knock opt-in (which Discord
# must suppress), unequal quota windows and a bounded readiness timeout. The ops
# file is a seed-once file, so it is removed first (OWN fixture volume) to
# re-seed KNOCK_ENABLED=true; wake receipts live on the state volume and are
# untouched.
# =============================================================================
docker exec -u root "$MAIN" rm -f /var/lib/palwarden-ops/palwarden.env \
  /var/lib/palwarden-ops/knock.cooldown
FIX2="$SCRATCH/fixture2.override.yaml"
cat > "$FIX2" <<EOF
name: $P
services:
  palwarden:
    image: $MAIN_IMG
    container_name: $P-main
    ports: !override
      - "127.0.0.1:$PANEL_HOST_PORT:8088"
      - "127.0.0.1:$GAME_HOST_PORT:8211/udp"
    environment:
      UPDATE_ON_START: "false"
      ADMIN_PASSWORD: "$PW_IT"
      PALWARDEN_WAKE_GUILD_ID: "$GUILD_ID"
      KNOCK_ENABLED: "true"
      KNOCK_COOLDOWN: "10"
      IDLE_TIMEOUT: "0"
      UPDATE_CHECK: "false"
      PUBLIC_HOSTNAME: ""
      DISCORD_WEBHOOK: ""
      FPS_SAMPLE_INTERVAL: "3600"
      PALWARDEN_WEBUI_BIND: "0.0.0.0"
      PALWARDEN_WAKE_PLAYER_WINDOW_S: "3600"
      PALWARDEN_WAKE_BOT_WINDOW_S: "3600"
      PALWARDEN_WAKE_BOT_MAX_REQUESTS: "100"
      PALWARDEN_WAKE_READY_TIMEOUT_S: "25"
      PALWARDEN_WAKE_POLL_INTERVAL_S: "2"
    volumes:
      - $FAKE:/opt/palworld/server
      - $FIXDIR:/fixtures:ro
  wake-bot:
    image: $BOT_IMG
    container_name: $P-bot
    entrypoint: ["sleep"]
    command: ["infinity"]
    environment:
      PALWARDEN_WAKE_GUILD_ID: "$GUILD_ID"
    volumes:
      - $HARNESS:/harness.py:ro
      - $FIXDIR:/fixtures:ro
volumes:
  palworld-server: {labels: {pw-itest.owner: "${VTOK[palworld-server]}"}}
  palworld-saved: {labels: {pw-itest.owner: "${VTOK[palworld-saved]}"}}
  palwarden-state: {labels: {pw-itest.owner: "${VTOK[palwarden-state]}"}}
  palwarden-backups: {labels: {pw-itest.owner: "${VTOK[palwarden-backups]}"}}
  palwarden-config-snapshots: {labels: {pw-itest.owner: "${VTOK[palwarden-config-snapshots]}"}}
  palwarden-config-backups: {labels: {pw-itest.owner: "${VTOK[palwarden-config-backups]}"}}
  palwarden-ops: {labels: {pw-itest.owner: "${VTOK[palwarden-ops]}"}}
# Same EXTERNAL fixture networks as the base fixture (SOLI-02): the recreate
# attaches to the SAME verified incarnations, never to a name's new occupant.
networks:
  default:
    external: true
    name: ${P}_default
  wake-egress:
    external: true
    name: ${P}_wake-egress
EOF
CO2="docker compose --project-name $P -f $BASE -f $OVERLAY -f $FIX2"
pre_up_gate || { fail "10: pre-up network gate failed (unknown occupant preserved; refusing to attach)"; assert_report; exit 1; }
$CO2 up -d --force-recreate >"$SCRATCH/up10.log" 2>&1 \
  || { fail "10: matrix recreate failed: $(cat "$SCRATCH/up10.log")"; assert_report; exit 1; }
track_stack   # new container incarnation; volumes/networks re-verified same
wait_svc "$MAIN" palworld-server up 180 || fail "10: main did not boot with matrix config"
sleep 15   # let the boot-start cooldown (10s) settle before matrix wakes
if [ "$(svc_state "$MAIN" wake-api)" = "up" ]; then
  pass "10: wake-api supervised under matrix config"
else
  fail "10: wake-api not running under matrix config"
fi
assert_rc 0 docker exec "$MAIN" grep -Fxq 'KNOCK_ENABLED="true"' /var/lib/palwarden-ops/palwarden.env
assert_eq "$(svc_state "$MAIN" palworld-knock)" "down" "10: s6 keeps UDP knock stopped with Discord wake enabled"
docker cp "$STUB" "$MAIN":/stub.py >/dev/null
docker exec -d "$MAIN" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
wait_rest "$MAIN" info || { fail "10: REST stub info endpoint never ready"; assert_report; exit 1; }

# =============================================================================
# S5b scenario 11 — real multi-controller lifecycle matrix (spec 10.4: the
# bot singleton is NOT a global singleton; controllers share lifecycle
# exclusion/fences, and starts are counted from the fake game's real log).
# =============================================================================
# 11a: bot, panel, CLI and a UDP packet while the game is RUNNING — none
# may stop, restart or double-start it.
s0="$(game_starts "$MAIN")"
IID11A="$(snowflake_now)"
docker exec "$BOT" python3 /fixtures/wake_probe.py single 510000000000000001 "$IID11A" >"$SCRATCH/11a-bot.out" 2>&1 &
_j1=$!
docker exec -u steam "$MAIN" python3 /fixtures/panel_job.py wake panel-admin >"$SCRATCH/11a-panel.out" 2>&1 &
_j2=$!
send_knock & _j3=$!
docker exec "$MAIN" palworld-knock wake --reason local-cli --json >"$SCRATCH/11a-cli.out" 2>&1 &
_j4=$!
wait $_j1 $_j2 $_j3 $_j4
sleep 12
assert_eq "$(game_starts "$MAIN")" "$s0" "11a: bot+panel+CLI wake and a UDP packet while running caused ZERO starts"
# The POST is async (accepted + receipt); the TRUTH is the receipt settling
# to already_running — poll it to terminal before anything else runs.
R11A="$(grep -o 'receipt=[0-9a-f]*' "$SCRATCH/11a-bot.out" | head -1 | cut -d= -f2)"
if poll_receipt "$R11A" 45 >"$SCRATCH/11a-receipt.out"; then
  pass "11a: bot wake while running settled to a terminal state"
else
  fail "11a: bot wake receipt never terminal: $(cat "$SCRATCH/11a-receipt.out")"
fi
assert_contains "$(cat "$SCRATCH/11a-receipt.out")" '"status": "already_running"' "11a: bot wake truthful already_running (no stop/restart)"
assert_contains "$(cat "$SCRATCH/11a-panel.out")" "http=20" "11a: panel admin wake accepted through the real HTTP surface"
assert_contains "$(cat "$SCRATCH/11a-cli.out")" "already_running" "11a: local CLI wake truthful while running"
lifecycle_diag 11a
# 11b: game DOWN — concurrent controllers must produce EXACTLY ONE start.
docker exec "$MAIN" palworld-graceful-stop --wait 0 >"$SCRATCH/stop11b.log" 2>&1 || fail "11b: stop failed"
wait_svc "$MAIN" palworld-server down 90 || fail "11b: server did not stop"
s1="$(game_starts "$MAIN")"
assert_rc 0 docker exec "$MAIN" python3 -c 'import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("0.0.0.0", 8211)); s.close()'
send_knock
sleep 2
assert_eq "$(game_starts "$MAIN")" "$s1" "11b: UDP packet alone did not wake a Discord-enabled server"
IID11B="$(snowflake_now)"
docker exec "$BOT" python3 /fixtures/wake_probe.py single 510000000000000002 "$IID11B" >"$SCRATCH/11b-bot.out" 2>&1 &
_k1=$!
send_knock & _k2=$!
docker exec -u steam "$MAIN" python3 /fixtures/panel_job.py wake panel-admin-2 >"$SCRATCH/11b-panel.out" 2>&1 &
_k3=$!
wait $_k1 $_k2 $_k3
wait_svc "$MAIN" palworld-server up 120 || fail "11b: no controller started the game"
sleep 12
assert_eq "$(game_starts "$MAIN")" "$((s1 + 1))" "11b: exactly ONE start across concurrent bot+panel wakes and a UDP packet (down state)"
R11B="$(grep -o 'receipt=[0-9a-f]*' "$SCRATCH/11b-bot.out" | head -1 | cut -d= -f2)"
if poll_receipt "$R11B" 45 >"$SCRATCH/11b-receipt.out"; then
  pass "11b: bot receipt reached a terminal truthful state"
else
  fail "11b: bot receipt never terminal: $(cat "$SCRATCH/11b-receipt.out")"
fi
if grep -Eq '"(job_id|user_id|reason|guild_id|wake_reason)"' "$SCRATCH/11b-receipt.out"; then
  fail "11b: receipt response discloses internal job/identity fields"
else
  pass "11b: receipt response discloses no job id, user id or reason (no adoption/no leak)"
fi
lifecycle_diag 11b
# 11c: changed payload on a KNOWN interaction id conflicts (409-class).
conf="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 510000000000000099 "$IID11B" 2>&1)"
assert_contains "$conf" "code=conflict_identity" "11c: same interaction id with changed identity conflicts (no silent re-wake)"
# 11d: maintenance race — a real held maintenance transaction blocks every
# wake controller and no start happens until it is released.
docker exec "$MAIN" palworld-graceful-stop --wait 0 >"$SCRATCH/stop11d.log" 2>&1 || fail "11d: stop failed"
wait_svc "$MAIN" palworld-server down 90 || fail "11d: server did not stop"
s3="$(game_starts "$MAIN")"
docker exec -d -u root "$MAIN" sh -c 'python3 /fixtures/maintenance_hold.py 25 >/tmp/maint.log 2>&1'
sleep 3
maint_out="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 510000000000000003 2>&1)"
assert_contains "$maint_out" "refused" "11d: bot wake refused during real maintenance transaction"
send_knock
sleep 6
assert_eq "$(game_starts "$MAIN")" "$s3" "11d: maintenance window prevented any start (bot and UDP)"
lifecycle_diag 11d-maint
# wait for the FULL release (lock freed, not just the idle write), then a
# fresh wake must succeed
_i=0
until docker exec "$MAIN" grep -q MAINT_RELEASED /tmp/maint.log 2>/dev/null; do
  _i=$((_i+1)); [ "$_i" -gt 20 ] && break; sleep 2
done
lifecycle_diag 11d-post
# The one-shot local CLI still works after release; the UDP listener stays off.
s3b="$(game_starts "$MAIN")"
docker exec "$MAIN" palworld-knock wake --reason local-cli --json >"$SCRATCH/11d-cli.out" 2>&1 \
  || fail "11d: post-maintenance CLI wake failed"
if wait_svc "$MAIN" palworld-server up 120; then
  pass "11d: post-maintenance one-shot wake started the game"
else
  fail "11d: post-maintenance one-shot wake did not start the game"
fi
assert_eq "$(game_starts "$MAIN")" "$((s3b + 1))" "11d: exactly one start after maintenance released"
# 11e: generation/deadline fences — a wake admitted BEFORE a panel start,
# published AFTER it (daemon paused mid-publication), must be refused by the
# execution fence and must NOT add a start. Injection boundary: owned
# daemon_wrap.py wrapper of the real daemon; the real s6 service is restored
# afterwards.
docker exec -u root "$MAIN" s6-svc -d /run/service/wake-api >/dev/null 2>&1
wait_svc "$MAIN" wake-api down 30 || fail "11e: wake-api would not stop"
docker exec "$MAIN" palworld-graceful-stop --wait 0 >"$SCRATCH/stop11e.log" 2>&1 || fail "11e: stop failed"
wait_svc "$MAIN" palworld-server down 90 || fail "11e: server did not stop"
s5="$(game_starts "$MAIN")"
docker exec "$MAIN" rm -f /tmp/pwtest-resume >/dev/null 2>&1
docker exec -d -u steam -e PALWORLD_GROUP=wake-connect -e HOME=/home/steam \
  -e PWTEST_KILL_AT=pause "$MAIN" python3 /fixtures/daemon_wrap.py >/dev/null 2>&1
_i=0
until docker exec "$MAIN" test -S /run/palwarden-wake/wake.sock; do
  _i=$((_i+1)); [ "$_i" -gt 30 ] && break; sleep 1
done
IID11E="$(snowflake_now)"
docker exec "$BOT" python3 /fixtures/wake_probe.py single 510000000000000005 "$IID11E" >"$SCRATCH/11e-bot.out" 2>&1 &
_e1=$!
sleep 3   # daemon is now SIGSTOPped mid-publication, holding the mutex
# The 11d knock start set the shared cooldown marker (10s); a panel wake
# inside that window is LEGITIMATELY refused cooldown — wait it out so this
# scenario tests the generation fence, not the cooldown fence.
sleep 12
docker exec -u steam "$MAIN" python3 /fixtures/panel_job.py wake generation-rotate >"$SCRATCH/11e-panel.out" 2>&1
if ! wait_svc "$MAIN" palworld-server up 120; then
  lifecycle_diag 11e-panel-fail
  fail "11e: panel wake did not start the game"
fi
sleep 16   # the 15s wake freshness window elapses while the job is unpublished
wait $_e1 2>/dev/null
docker exec "$MAIN" touch /tmp/pwtest-resume
docker exec -u root "$MAIN" pkill -CONT -f daemon_wrap.py || true
R11E="$(grep -o 'receipt=[0-9a-f]*' "$SCRATCH/11e-bot.out" | head -1 | cut -d= -f2)"
if [ -z "$R11E" ]; then
  # The paused admission outlived the client timeout; recover the receipt by
  # replaying the SAME interaction identity (never by peeking the DB).
  R11E="$(IID11E="$IID11E" docker exec -i -e IID11E "$BOT" python3 - <<'PY'
import os, sys
sys.path.insert(0, "/usr/local/lib")
import palwarden_discord as pd
t = pd.UnixTransport("/run/palwarden-wake/wake.sock",
                     pd.read_wake_credential("/run/secrets/palwarden_wake"),
                     timeout=8.0)
resp = t.post_wake(os.environ["IID11E"], "400000000000000001",
                   "510000000000000005")
print(resp.get("receipt", ""))
PY
)"
fi
if poll_receipt_strict "$R11E" 150 >"$SCRATCH/11e-receipt.out"; then
  pass "11e: stale wake receipt reached a validated terminal state"
else
  lifecycle_diag 11e-fence-fail
  fail "11e: stale wake receipt never reached a validated terminal state"
fi
assert_contains "$(cat "$SCRATCH/11e-receipt.out")" '"status": "refused"' "11e: stale wake refused by the generation/deadline execution fence"
sleep 5
assert_eq "$(game_starts "$MAIN")" "$((s5 + 1))" "11e: only the panel start happened; the fenced stale wake added none"
docker exec -u root "$MAIN" pkill -9 -f daemon_wrap.py 2>/dev/null
docker exec -u root "$MAIN" s6-svc -u /run/service/wake-api >/dev/null 2>&1
wait_svc "$MAIN" wake-api up 60 || fail "11e: wake-api did not resume"

# =============================================================================
# S5b scenario 12 — crash windows at the durable boundaries. The wrapped
# daemon (owned fixture) SIGKILLs the REAL daemon process at each boundary;
# recovery runs through the REAL restarted daemon + jobd.
# =============================================================================
wrap_daemon() { # PWTEST_KILL_AT mode
  docker exec -u root "$MAIN" s6-svc -d /run/service/wake-api >/dev/null 2>&1
  wait_svc "$MAIN" wake-api down 30 || { fail "12: wake-api would not stop"; return 1; }
  docker exec "$MAIN" rm -f /tmp/pwtest-resume >/dev/null 2>&1
  docker exec -d -u steam -e PALWORLD_GROUP=wake-connect -e HOME=/home/steam \
    -e PWTEST_KILL_AT="$1" "$MAIN" python3 /fixtures/daemon_wrap.py >/dev/null 2>&1
  local i=0
  until docker exec "$MAIN" test -S /run/palwarden-wake/wake.sock; do
    i=$((i+1)); [ "$i" -gt 30 ] && { fail "12: wrapped daemon never bound the socket"; return 1; }
    sleep 1
  done
}
restore_daemon() {
  docker exec -u root "$MAIN" pkill -9 -f daemon_wrap.py 2>/dev/null
  docker exec -u root "$MAIN" s6-svc -u /run/service/wake-api >/dev/null 2>&1
  wait_svc "$MAIN" wake-api up 60 || fail "12: wake-api did not resume"
}
stop_game() {
  docker exec "$MAIN" palworld-graceful-stop --wait 0 >"$SCRATCH/stop12.log" 2>&1 || true
  wait_svc "$MAIN" palworld-server down 90 || fail "12: server did not stop"
}

# 12b: SIGKILL after _publish_intent returns — after the job link AND the
# submitted commit it performs inside, before the response bytes. (S5B-01
# relabel: the durable state here is the same as 12c's after_submit; the
# mode name is kept for continuity, the boundary is described truthfully.)
stop_game
lifecycle_diag 12b-pre
s12b="$(game_starts "$MAIN")"
IID12B="$(snowflake_now)"
wrap_daemon after_publish
docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000002 "$IID12B" >"$SCRATCH/12b.out" 2>&1 || true
restore_daemon
# The client lost its response to the kill; the receipt is recovered by
# replaying the SAME interaction identity (never by peeking the DB).
replay12b="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000002 "$IID12B" 2>&1)"
R12B="$(grep -o 'receipt=[0-9a-f]*' <<<"$replay12b" | head -1 | cut -d= -f2)"
if poll_receipt "$R12B" 60 >"$SCRATCH/12b-receipt.out"; then
  pass "12b: receipt resolved after kill-after-publication"
else
  fail "12b: receipt never resolved after kill: $(cat "$SCRATCH/12b-receipt.out")"
fi
assert_contains "$(cat "$SCRATCH/12b-receipt.out")" '"status": "ready"' "12b: reconciled submitted job ran to a truthful ready"
assert_eq "$(game_starts "$MAIN")" "$((s12b + 1))" "12b: exactly ONE start — recovery reused the already-submitted job, published no second"
# 12c: SIGKILL after the submitted mark, before the response bytes. The
# client lost its response; replay of the SAME interaction must return the
# SAME receipt with no new job and no extra quota consumption.
stop_game
# 12b's start set the shared cooldown marker; wait it out so 12c exercises
# the lost-response/replay path, not a legitimate cooldown refusal.
sleep 15
s12c="$(game_starts "$MAIN")"
IID12C="$(snowflake_now)"
wrap_daemon after_submit
docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000003 "$IID12C" >"$SCRATCH/12c.out" 2>&1 || true
restore_daemon
replay12c="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000003 "$IID12C" 2>&1)"
R12C="$(grep -o 'receipt=[0-9a-f]*' <<<"$replay12c" | head -1 | cut -d= -f2)"
assert_contains "$replay12c" "status=" "12c: lost-response replay returns the stored receipt (no resubmission)"
poll_receipt "$R12C" 60 >"$SCRATCH/12c-receipt.out" || fail "12c: receipt never terminal"
assert_eq "$(game_starts "$MAIN")" "$((s12c + 1))" "12c: replay added no second start"
# 12d: a PAUSED publisher holds the admission mutex — a concurrent duplicate
# must time out UNAVAILABLE, never be marked terminal or double-published.
stop_game
s12d="$(game_starts "$MAIN")"
IID12D="$(snowflake_now)"
wrap_daemon pause
docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000004 "$IID12D" >"$SCRATCH/12d.out" 2>&1 &
_d1=$!
sleep 3
dup12d="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000004 "$IID12D" 2>&1)" || true
if printf '%s' "$dup12d" | grep -Eq 'status=(accepted|already_running|ready)'; then
  fail "12d: duplicate got a terminal/accepted answer while the publisher was paused"
else
  pass "12d: duplicate against a live paused publisher got no terminal answer (mutex held; no fabricated state)"
fi
docker exec "$MAIN" touch /tmp/pwtest-resume
docker exec -u root "$MAIN" pkill -CONT -f daemon_wrap.py || true
sleep 3   # let the resumed publisher finish linking its job before restore
wait $_d1 2>/dev/null
restore_daemon
replay12d="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000004 "$IID12D" 2>&1)"
R12D="$(grep -o 'receipt=[0-9a-f]*' <<<"$replay12d" | head -1 | cut -d= -f2)"
if poll_receipt "$R12D" 60 >"$SCRATCH/12d-receipt.out"; then
  pass "12d: resumed publisher completed its single job"
else
  fail "12d: resumed publisher receipt never terminal"
fi
assert_eq "$(game_starts "$MAIN")" "$((s12d + 1))" "12d: pause/resume produced exactly one start"
# 12e: SIGKILL after the intent commit, BEFORE publication. No partial job
# may be visible; the restarted daemon marks the intent UNKNOWN and keeps
# the outstanding slot; a DIFFERENT user cannot get a new wake past it.
stop_game
jobs_before="$(docker exec "$MAIN" sh -c 'ls /var/lib/palworld/jobs 2>/dev/null | wc -l')"
IID12E="$(snowflake_now)"
wrap_daemon before
docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000006 "$IID12E" >"$SCRATCH/12e.out" 2>&1 || true
if grep -q "status=accepted" "$SCRATCH/12e.out"; then
  fail "12e: kill-before-publication did NOT fire (client received accepted)"
else
  pass "12e: kill-before-publication fired mid-request (no response delivered)"
fi
restore_daemon
jobs_after="$(docker exec "$MAIN" sh -c 'ls /var/lib/palworld/jobs 2>/dev/null | wc -l')"
assert_eq "$jobs_after" "$jobs_before" "12e: kill-before-publication left NO job file (readers never see partial work)"
replay12e="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000006 "$IID12E" 2>&1)"
R12E="$(grep -o 'receipt=[0-9a-f]*' <<<"$replay12e" | head -1 | cut -d= -f2)"
unk12e="$(docker exec "$BOT" python3 /harness.py receipt "$R12E" 2>&1)"
assert_contains "$unk12e" '"status": "unknown"' "12e: absent intent reconciles to unknown (never a fabricated success)"
other12e="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 520000000000000095 2>&1)"
# R5/Brian's explicit choice: a distinct interaction during an outstanding
# wake JOINS it — same opaque receipt, no second job, no new start.
assert_contains "$other12e" "receipt=$R12E" "12e: unknown receipt keeps the outstanding slot (new request joins it, never a second wake)"
assert_eq "$(docker exec "$MAIN" sh -c 'ls /var/lib/palworld/jobs 2>/dev/null | wc -l')" "$jobs_after" "12e: the joining request published no second job"

# =============================================================================
# S5b scenario 13 — ACTUAL root-only offline retirement (spec 10.3).
# =============================================================================
DB=/var/lib/palworld/wake/receipts.sqlite3
db_hash() { docker exec "$MAIN" sha256sum "$DB" | awk '{print $1}'; }
h0="$(db_hash)"
# Unprivileged ACTUAL denial (steam, not a simulated identity check).
ret_steam="$(docker exec -u steam "$MAIN" palwarden-waked retire --receipt "$R12E" --confirm 2>&1)"; ret_rc=$?
assert_eq "$ret_rc" "73" "13: unprivileged retire denied with rc=73 (actual uid, not simulated)"
assert_contains "$ret_steam" "not_root" "13: unprivileged retire reports not_root"
assert_eq "$(db_hash)" "$h0" "13: denied retire left the DB byte-identical"
# Root while the service is RUNNING must refuse (never stops anything).
# SOLI-01 precondition guard: this subcase is only valid with a
# DEMONSTRABLY running game. The panel wake's evidence is captured (never
# discarded); if the wake is refused/uncertain/failed or the game does not
# reach up, the suite ABORTS here with bounded evidence — before any root
# retire can act on an unverified precondition. (Historical cascade: the
# discarded wake outcome let the stopped+expired retire SUCCEED, mutating
# the receipt and DB and making every later scenario-13 assertion
# meaningless.)
# VR2: the panel wake is refused with wake_status=cooldown while the shared
# knock cooldown marker is ACTIVE (canonical run 1: the precheck fired 0.9s
# before the 10s fixture cooldown expired). Settle the REAL marker read-only
# BEFORE the sole submit; if it never settles, abort with bounded evidence
# BEFORE any panel submit or root retire.
if ! cooldown_settle; then
  ev="$(precond_evidence fail)"
  fail "13: cooldown never settled before the precondition wake — aborting busy-retire subcase BEFORE any panel submit or root retire (VR2; evidence: $ev)"
  assert_report
  exit 1
fi
pre_rc=0
docker exec -u steam "$MAIN" python3 /fixtures/panel_job.py wake retire-precheck \
  >"$SCRATCH/13-precheck.out" 2>&1 || pre_rc=$?
if [ "$pre_rc" -ne 0 ] || ! wait_svc "$MAIN" palworld-server up 120; then
  ev="$(precond_evidence fail)"
  fail "13: precondition wake did not bring the game up (panel rc=$pre_rc; evidence: $SCRATCH/13-precheck.out, $ev) — aborting busy-retire subcase BEFORE any root retire (SOLI-01)"
  assert_report
  exit 1
fi
precond_evidence ok >/dev/null   # BOOTTIME/start counts/state captured BEFORE retirement
ret_busy="$(docker exec -u root "$MAIN" palwarden-waked retire --receipt "$R12E" --confirm 2>&1)"; ret_brc=$?
assert_eq "$ret_brc" "73" "13: root retire refuses while the service runs (rc=73)"
assert_contains "$ret_busy" "retire refused: service_not_stopped" "13: busy refusal names service_not_stopped"
assert_eq "$(db_hash)" "$h0" "13: busy-refused retire left the DB byte-identical"
assert_eq "$(svc_state "$MAIN" palworld-server)" "up" "13: the refused retire did not stop the service"
# Fresh unexpired unknown -> window_not_elapsed; after the window -> retired.
# The scenario-12 unknown must be retired FIRST: while it holds the
# outstanding slot, any new bot request legitimately JOINS it instead of
# creating the fresh unknown this section needs.
stop_game
# DIAGNOSTIC (owned disposable DB, read-only): why does retire see the window
# as unexpired? Dump the intent fence + live clocks.
docker exec -u root "$MAIN" python3 -c '
import json, sqlite3, time
c = sqlite3.connect("file:/var/lib/palworld/wake/receipts.sqlite3?mode=ro", uri=True)
row = c.execute("SELECT phase, fence_json, created_epoch, created_boottime_ns"
                " FROM wake_intents WHERE receipt = ?", ("'"$R12E"'",)).fetchone()
print("phase", row[0] if row else None)
print("fence", row[1] if row else None)
print("created_epoch", row[2] if row else None, "created_boottime_ns", row[3] if row else None)
print("now_epoch", time.time())
bt = time.clock_gettime(time.CLOCK_BOOTTIME)
print("now_boottime_ns", int(bt * 1e9))
' > "$SCRATCH/13-fence-diag.txt" 2>&1 || true
# The 15s wake window is measured from ADMISSION, and the 12e->13 sequence
# runs fast; wait past the window before expecting an expired retire.
sleep 20
ret_c="$(docker exec -u root "$MAIN" palwarden-waked retire --receipt "$R12E" --confirm 2>&1)"; ret_crc=$?
assert_eq "$ret_crc" "0" "13: the scenario-12 unknown retires once expired+stopped+wanted-down+idle (rc=0)"
assert_contains "$ret_c" "receipt slot retired as" "13: first retire reports the guarded transition"
rec12e="$(docker exec "$BOT" python3 /harness.py receipt "$R12E" 2>&1)"
assert_contains "$rec12e" '"status": "unknown"' "13: retired 12e receipt stays unknown (no fabricated success)"
assert_contains "$rec12e" "operator_reconciled" "13: retired 12e receipt records operator_reconciled"
IID13F="$(snowflake_now)"
wrap_daemon before
docker exec "$BOT" python3 /fixtures/wake_probe.py single 530000000000000002 "$IID13F" >"$SCRATCH/13f.out" 2>&1 || true
if grep -q "status=accepted" "$SCRATCH/13f.out"; then
  fail "13: kill-before-publication did NOT fire for the fresh unknown"
else
  pass "13: fresh unknown created by a fired kill window"
fi
restore_daemon
replay13f0="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 530000000000000002 "$IID13F" 2>&1)"
R13F="$(grep -o 'receipt=[0-9a-f]*' <<<"$replay13f0" | head -1 | cut -d= -f2)"
# The receipt GET is what drives conservative reconcile (waked GET path);
# without it the phase stays reserved and retire honestly says
# not_unknown_intent. 12e does the same GET before retiring.
docker exec "$BOT" python3 /harness.py receipt "$R13F" >/dev/null 2>&1
ret_early="$(docker exec -u root "$MAIN" palwarden-waked retire --receipt "$R13F" --confirm 2>&1)"; ret_erc=$?
assert_eq "$ret_erc" "73" "13: retire refuses an UNEXPIRED window (rc=73)"
assert_contains "$ret_early" "window_not_elapsed" "13: refusal names window_not_elapsed"
sleep 16
s13="$(game_starts "$MAIN")"
ret_f="$(docker exec -u root "$MAIN" palwarden-waked retire --receipt "$R13F" --confirm 2>&1)"; ret_frc=$?
assert_eq "$ret_frc" "0" "13: expired+stopped+wanted-down+idle retire succeeds as root (rc=0)"
assert_contains "$ret_f" "receipt slot retired as" "13: successful retire reports the guarded transition"
rec13f="$(docker exec "$BOT" python3 /harness.py receipt "$R13F" 2>&1)"
assert_contains "$rec13f" '"status": "unknown"' "13: retired receipt stays unknown (no fabricated success)"
assert_contains "$rec13f" "operator_reconciled" "13: retired receipt records operator_reconciled"
replay13f="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 530000000000000002 "$IID13F" 2>&1)"
assert_contains "$replay13f" "receipt=$R13F" "13: replay history preserved after retirement (same receipt)"
assert_eq "$(game_starts "$MAIN")" "$s13" "13: retirement never started the game (start count unchanged)"
db_owner="$(docker exec "$MAIN" stat -c '%U' "$DB")"
assert_eq "$db_owner" "steam" "13: root retire preserved service-account DB ownership (privilege drop)"
quota13="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 530000000000000002 2>&1)"
assert_contains "$quota13" "quota_player" "13: retirement did NOT reset the per-player quota (history intact)"

# =============================================================================
# S5b scenario 14 — per-player vs aggregate windows (unequal settings),
# quota/Retry-After/replay across FORCE RECREATION with the same volumes,
# and concurrent distinct joins with no initiator disclosure.
# =============================================================================
BOOT_BEFORE="$(docker exec "$MAIN" cat /proc/sys/kernel/random/boot_id)"
FIX3="$SCRATCH/fixture3.override.yaml"
sed -e 's/PALWARDEN_WAKE_BOT_WINDOW_S: "3600"/PALWARDEN_WAKE_BOT_WINDOW_S: "60"/' \
    -e 's/PALWARDEN_WAKE_BOT_MAX_REQUESTS: "100"/PALWARDEN_WAKE_BOT_MAX_REQUESTS: "3"/' \
    -e 's/KNOCK_ENABLED: "true"/KNOCK_ENABLED: "false"/' \
    "$FIX2" > "$FIX3"
CO3="docker compose --project-name $P -f $BASE -f $OVERLAY -f $FIX3"
# The ops file is seed-once: remove it (OWN fixture volume) so the recreation
# re-seeds KNOCK_ENABLED=false; receipts/quota live on the state volume.
# Give this quota scenario a distinct bot label so events from earlier
# scenarios cannot leak into its 3-request window on a faster runner.
# Keep that same label and the same state volume across both recreations.
docker exec -u root "$MAIN" rm -f /var/lib/palwarden-ops/palwarden.env
pre_up_gate || { fail "14: pre-up network gate failed (unknown occupant preserved; refusing to attach)"; assert_report; exit 1; }
PALWARDEN_WAKE_BOT_ID=fixture-quota-14 $CO3 up -d --force-recreate >"$SCRATCH/up14.log" 2>&1 \
  || { fail "14: quota recreate failed: $(cat "$SCRATCH/up14.log")"; assert_report; exit 1; }
track_stack   # new container incarnation; volumes/networks re-verified same
wait_svc "$MAIN" palworld-server up 180 || fail "14: main did not boot"
sleep 15   # let the boot-start cooldown settle before quota wakes
BOOT_AFTER="$(docker exec "$MAIN" cat /proc/sys/kernel/random/boot_id)"
assert_eq "$BOOT_AFTER" "$BOOT_BEFORE" "14: force recreation is NOT a kernel boot (boot id unchanged, honestly labeled)"
docker cp "$STUB" "$MAIN":/stub.py >/dev/null
docker exec -d "$MAIN" env PALWORLD_STUB_PLAYERS=0 PALWORLD_STUB_CONTROL=1 python3 /stub.py >/dev/null 2>&1
wait_rest "$MAIN" info || { fail "14: REST stub info endpoint never ready"; assert_report; exit 1; }
stop_game
s14="$(game_starts "$MAIN")"
# Two DISTINCT users concurrently while down: both reserve their own quota
# slot and JOIN one wake — one start, one shared opaque receipt, no
# initiator disclosure.
burst14="$(docker exec "$BOT" python3 /fixtures/wake_probe.py burst 2 54000000000000000 2>&1)"
printf '%s\n' "$burst14" > "$SCRATCH/14-burst.txt"
r14a="$(printf '%s' "$burst14" | grep '^r0=' | grep -o 'receipt=[0-9a-f]*' | head -1 | cut -d= -f2)"
r14b="$(printf '%s' "$burst14" | grep '^r1=' | grep -o 'receipt=[0-9a-f]*' | head -1 | cut -d= -f2)"
IID14DUP="$(printf '%s' "$burst14" | grep '^iid0=' | cut -d= -f2)"
if ! wait_svc "$MAIN" palworld-server up 120; then
  lifecycle_diag 14-burst-fail
  fail "14: joined wake did not start the game"
fi
sleep 10
assert_eq "$(game_starts "$MAIN")" "$((s14 + 1))" "14: two concurrent distinct users produced exactly ONE start (join)"
if [ -n "$r14a" ] && [ "$r14a" = "$r14b" ]; then
  pass "14: concurrent distinct requests joined the SAME wake receipt"
else
  fail "14: concurrent distinct requests did not join (r0=$r14a r1=$r14b)"
fi
rec14="$(docker exec "$BOT" python3 /harness.py receipt "$r14a" 2>&1)"
if printf '%s' "$rec14" | grep -Eq '54000000000000000|user_id|initiator'; then
  fail "14: joined receipt discloses an initiator"
else
  pass "14: joined receipt discloses no initiator identity"
fi
# Aggregate quota 3/60s: third distinct user accepted, fourth refused with
# Retry-After; per-player window 3600s refuses a same-player second request.
q3="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 540000000000000003 2>&1)"
assert_contains "$q3" "status=accepted" "14: third distinct user accepted (aggregate slot 3)"
q4="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 540000000000000004 2>&1)"
assert_contains "$q4" "code=quota_aggregate" "14: fourth distinct user refused quota_aggregate"
if printf '%s' "$q4" | grep -Eq 'retry=[1-9][0-9]*'; then
  pass "14: aggregate refusal carries a positive Retry-After"
else
  fail "14: aggregate refusal missing positive Retry-After: $q4"
fi
qp="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 540000000000000003 2>&1)"
assert_contains "$qp" "code=quota_player" "14: same player's second request refused quota_player (unequal 3600s player window)"
# Exact duplicate of an ACCEPTED interaction resolves before quota checks.
dup14="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 540000000000000000 "$IID14DUP" 2>&1)"
assert_contains "$dup14" "receipt=$r14a" "14: identical replay returns the same receipt even with the aggregate quota full"
# Force recreation with the SAME volumes: quota and replay continuity.
pre_up_gate || { fail "14: pre-up network gate failed before recreate-2 (unknown occupant preserved)"; assert_report; exit 1; }
PALWARDEN_WAKE_BOT_ID=fixture-quota-14 $CO3 up -d --force-recreate >"$SCRATCH/up14b.log" 2>&1 \
  || fail "14: quota recreate-2 failed"
track_stack   # new container incarnation; volumes/networks re-verified same
wait_svc "$MAIN" palworld-server up 180 || fail "14: main did not boot (recreate-2)"
sleep 15
q5="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 540000000000000001 2>&1)"
# Per-player quota (3600s window) must survive force recreation; the 60s
# aggregate window may legitimately roll during the recreate, so persistence
# is proven on the long window (the aggregate refusal itself is proven live
# above, pre-recreation).
if printf '%s' "$q5" | grep -Eq 'code=quota_(player|aggregate)'; then
  pass "14: quota state persists across force recreation ($(grep -o 'code=quota_[a-z]*' <<<"$q5" | head -1))"
else
  fail "14: quota did not persist across force recreation: $q5"
fi
dup14b="$(docker exec "$BOT" python3 /fixtures/wake_probe.py single 540000000000000000 "$IID14DUP" 2>&1)"
assert_contains "$dup14b" "receipt=$r14a" "14: replay continuity persists across force recreation"

echo "  owned resources recorded in $OWN_LOG"
assert_report
