# Discord player-initiated wake — proposed specification

Date: 2026-11-11
Status: DESIGN ACCEPTED at the reviewed digest in section 9; subsequent
clarifications below require final-plan review. No execution approval.
Source: https://github.com/RumenBlack84/palwarden/issues/23
Source updated: 2026-11-04T04:12:21Z; inspected 2026-11-11T18:42:42-05:00.
Issue title: Discord wake bot: player-initiated server wake (least-privilege, knock-token only)
Source comments at intake: none.

## 1. Goal and authority

An authorized Discord bot makes an authenticated wake request on behalf of an
eligible player. Players never receive or submit an infrastructure credential.
The bot can request a start and see minimal request status, not administer the
server. Existing game authentication remains unchanged.

Brian has explicitly approved the separate Discord sidecar direction (D4).
This approves the additional optional container alongside Palwarden, managed
through Compose; it does not approve every networking or packaging detail.
Brian has also approved D1: any member of the configured guild may request a
wake by default, with optional restriction to selected roles. A companion bot
setup and guild-installation guide is a required deliverable.
Brian has approved the player-facing `/wake` slash-command interaction: select
the command directly in Discord, without mentioning the bot, supplying a token
or selecting a server; replies are private to the requesting player. This
approves the single configured target and ephemeral interaction aspects of
D2/D6, not all remaining API, deployment or disclosure details.
Other decisions remain proposals. PostgreSQL is a future possibility, not part
of this feature; the current proposal retains SQLite without adding a database
service or a speculative database abstraction.

Sidecar direction approval is not final plan or execution approval. No implementation,
worker dispatch, Discord registration/message, tracker mutation, commit, push,
installation, live restart, merge, or deployment is authorized by this draft.

Companion provisional outline:
`../plans/2026-11-11-discord-player-wake-outline.md`.
That outline is not the implementation-ready plan required after independent
specification review. Review findings and their disposition must be recorded
before deriving that plan; then independently review it against source.

## 2. Repository evidence at intake

Checkout: `RumenBlack84/discord-wake-bot-player-initiated-server-wake-le`.
HEAD: `d4c71b4`; initial working tree clean.

- `sbin/palwarden-webui:494-522`: `wake_admission` rejects non-idle lifecycle
  state and queued/running disruptive jobs, then mints generation and expiry.
- `sbin/palwarden-webui:1405-1427`: ordinary job clients cannot choose fences.
- `sbin/palwarden-webui:1465-1602`: GET/POST/PUT currently require Basic auth
  before routing. New bot authorization must NOT become general authentication.
- `sbin/palwarden-jobd:1061-1074,1130-1131,1564-1571`: existing fixed-argv
  `server_wake`, parameter allowlist, and execution-time fence validation.
- `sbin/palworld-knock:119-185`: nonblocking lifecycle ownership, fence recheck,
  then shared start. Exit 0 includes cooldown and already-running, not just ready.
- `lib/palwarden_lifecycle.py:841-952`: start only confirmed stopped/wanted-down;
  refuse unsafe maintenance; persist global cooldown before start; check REST
  readiness. Running AND starting currently share the already-running result.
- `lib/palwarden_jobs.py:180-195`: jobs store params, state, exit code and output;
  there is no structured wake-result field in the documented schema.
- `docker/s6-rc.d/config-webui/run:17-21`: container listener defaults to all
  interfaces; `docker/compose.yaml:97-99` publishes panel to host loopback only.
- `docker/compose.yaml:123-130`: separate persistent root-owned ops volume;
  `:36-38` passes the main .env to the main container. NEVER copy this env_file
  onto a bot sidecar, since it includes administrator secrets.
- `docs/superpowers/specs/2026-11-03-docker-only-migration.md:3,23-36` is awaiting
  user sign-off. Do not silently implement that migration as part of this work.

Existing idle/knock design excludes Discord from its initial scope but permits
explicit authenticated wake with UDP disabled. Documentation status labels can
be historical; the source observations above, not old completion prose, ground
this proposal. Graphify was not run: targeted tracing located the relevant small
set of scripts and shared contracts without a whole-repository graph.

## 3. Proposed decisions requiring Brian's approval

| ID | Recommended v1 decision | Alternative / consequence |
|---|---|---|
| D1 — approved | Any member of the configured guild may use `/wake` by default; reject DMs and other guilds | Optional restriction to selected role IDs is required; linked game-account verification deferred |
| D2 — approved | One fixed embedded game service per deployment, no caller-selected target | Multiple servers require a later target-to-capability map |
| D3 — direction approved | New scoped wake credential over a dedicated Unix-domain socket; wake/status only, distinct from KNOCK_TOKEN | Exact provisioning, ownership and rotation remain subject to design review |
| D4 — direction approved | Separate non-root Discord sidecar with separate network/process namespaces; share only the dedicated wake socket directory, read-only in the bot | Shared game/host network namespace is rejected; filesystem/credential isolation remains required; see D7 for the selected published-WebUI reachability boundary |
| D5 — approved | Start any safely stopped/wanted-down game service, including ordinary manual stops; maintenance protections take precedence | VM resume / Wake-on-LAN / Proxmox control excluded |
| D6 — approved | Ephemeral slash-command replies; status and operator-configured server label only; share minimal bot-wake progress with subsequent eligible requesters | Never include passwords, addresses/join details, players, logs, or filesystem paths |
| D7 — deployment decision approved | Retain the two-container unprivileged design and accept authenticated reachability to an existing host-published WebUI; a separate network-policy container is deferred hardening | No new host systemd units, temporary-root bootstrap or policy sidecar; preserve separate administrator credentials, unpublished REST, wake-only socket and server-side fences; do not claim complete management-network isolation |
| D8 — approved after live testing | UDP knock is off by default and its listener is not started when Discord wake is enabled | Keep the saved UDP preference intact; leave the local CLI, panel wake, game port and lifecycle safeguards unchanged |

Authorization policy defaults to `guild_members`. Operators may explicitly select
`selected_roles`, which requires a nonempty list of valid role IDs; membership in
ANY configured role grants access. An empty, malformed or missing role allowlist
in selected-role mode fails startup closed, never falls back to guild-wide access.
Deleted/unmatched roles grant no access. Administrator status has no implicit
bypass; operators must assign an allowed role when using selected-role mode.
No role/account linking is needed for guild-members-only v1. Discord's verified
interaction member data is the authority for guild/user/role assertions at the
bot; display names or user-supplied command text are not identities.

The issue permits either UDP or a scoped endpoint despite its title. Brian has
approved the dedicated Unix-socket wake/status direction, scoped credential and
separate sidecar networking. This replaces the original shared-network proposal
in response to SPEC-01. It is design-direction approval, not implementation or
security-test acceptance.

## 4. Requirements and boundaries

- R1 Authorization: bot checks configured guild, member and optional allowed
  roles before calling Palwarden. Missing/ambiguous membership fails closed.
  Command visibility settings alone are not the authorization check.
- R2 Capability: dedicated credential grants only fixed-server wake submission
  and minimal status of requests belonging to that bot identity. It grants no
  panel, `/api/token`, `/api/jobs`, config, backups, player stats, REST, SSH,
  filesystem, supervisor, container-engine socket, or host-power authority.
- R3 Lifecycle: reuse `wake_admission`, `server_wake`, CLI fence validation and
  `start_if_down`. No restart, stop, config apply, maintenance acknowledgement,
  background retry after maintenance, or extension of the existing 15s fence.
  Brian approved waking any confirmed safely stopped/wanted-down game service,
  including after an ordinary manual stop, not only after automatic idle stop.
  Active/failed maintenance, unsafe/unknown state and other lifecycle refusals
  always take precedence; manual stop is not itself a persistent wake inhibit.
- R4 Abuse: retain global KNOCK_COOLDOWN (existing default 600s). Additionally
  Brian approved defaults of one new request per user per 60s and five new requests per bot
  per 60s, with only one outstanding BOT-ADMITTED wake job per server. Admission quotas live
  on the Palwarden side and survive web service/container recreation. A compromised
  bot can lie about player IDs; aggregate and lifecycle cooldown remain the hard
  boundary. Document this residual risk rather than claiming independent player
  authentication at the endpoint.
  Document operator configuration for the bot limits. Global cooldown remains
  the existing service-start-attempt gate (recorded before start), not a charge
  for every Discord message or status poll. Identical request delivery replays
  do not consume another quota slot. Every distinct valid interaction, including
  one joining an existing bot wake, reserves one request-quota slot; identical
  delivery replay and receipt polling reserve none. Check duplicate identity
  first, quotas second, coalescing third. Section 10 defines configuration bounds.
- R5 Idempotency: Discord interaction ID is the idempotency key scoped to bot
  identity. Identical replay returns the original receipt without a second job
  or quota charge. A replay with changed identity/payload is a conflict. Distinct
  interactions during an outstanding wake receive that safe outstanding status
  without another job; never silently enqueue a future wake.
  Brian explicitly chose to return the existing bot-initiated wake's minimal
  progress/status to another eligible requesting player rather than merely say
  busy. No initiating player's identity or administrator job metadata is exposed.
- R6 Truthful feedback: accepted is not started; worker-running alone is not
  ready; service-running alone is not REST healthy. Report cooldown with numeric
  retry-after. If startup occurs without configured readiness, report
  `started_unverified`, not ready. Unknown/timeout is explicit and never triggers
  a fresh wake automatically. Poll failure does not mean the game was stopped.
- R7 Secrets: Discord token only in sidecar; scoped wake credential only in
  sidecar and wake handler. Neither in player text, URLs, job params, request
  records, snapshots, HTTP access/error logs or tracebacks. No panel/REST/game
  credentials, main .env, game volumes or job queue mounted in bot. Prefer
  operator-provisioned mounted secret files; no generated secrets printed.
- R8 Opt-in: no bot, credential acceptance or new published port by default.
  Missing/empty/malformed bot credentials disable the scoped interface, never
  allow anonymous wake. Enabled but invalid bot configuration fails startup.
  Explicit wake remains independent of KNOCK_ENABLED as existing design allows.
- R9 Recovery: interrupted admission, worker death, expired fence, corrupted
  receipt/quota state or restart must not create a delayed/duplicate wake.
  Persisted maintenance inhibits wake unchanged. Preserve existing deployments
  and host-portable scripts; no new bare-metal/systemd bot feature in v1.
  Brian approved the safety properties: expired requests never execute despite
  wall-clock rollback; crash/uncertain outcomes never automatically create a
  replacement wake; concurrent duplicates cannot publish a second job or return
  a misleading terminal result. The execution-time freshness mechanism and
  publication/reconciliation exclusion are design-accepted, not implemented or
  runtime-verified fixes to SPEC-02/SPEC-03.

Non-goals: server selection, buttons, account linking, public interaction webhook,
public wake API, status dashboard, new idle policy,
new shutdown path, VM/host power, automatic deployment or production testing.
The bot cannot function when its host/container stack is powered down.

## 5. Proposed interface and result contract

The following are NEW interfaces, not claims about current endpoints.

Serve the following HTTP-shaped protocol ONLY over the dedicated Unix-domain
socket, not the panel TCP listener. Reuse shared validation/admission logic, not
the panel's general request dispatcher or static-file handlers. The socket must
never expose admin, job-list, config, backup, REST proxy or arbitrary file routes.

- `POST /api/wake`: `Authorization: Bearer <scoped credential>`; JSON containing
  only `interaction_id`, `guild_id`, `user_id` as decimal string IDs. Reject
  unknown fields, duplicate JSON keys, caller-supplied action/command/target/
  reason/fence, malformed IDs and credential ambiguity. Cap body at 1 KiB and
  use existing bounded HTTP framing/timeouts. Header credential only; no query
  credential, cookie authentication, browser CORS or redirect following.
- `GET /api/wake/<receipt>`: same bearer; a random opaque receipt belonging to
  this bot, never a raw general-job view. Unknown/foreign/non-wake IDs are the
  same generic 404. No enumeration endpoint. Reject traversal and extra paths.
- Exact socket routes/methods are allowlisted independently of panel routing;
  there is no fallback to existing Basic-auth, static or admin handlers. The
  panel TCP listener does not gain the wake credential as an authentication
  method. Existing admin Basic+CSRF+origin protections remain unchanged.
- Responses: `{ok, request_id, status, code, retry_after_seconds?}` with
  allowlisted enums, no arbitrary message/output. HTTP 202 accepted or existing
  in-flight request; 200 terminal receipt; 400 malformed; 401 invalid auth;
  403 disallowed configured guild; 404 unknown receipt; 409 maintenance/stale/
  conflict; 429 quota or global cooldown; 503 unavailable. Retry-After accompanies
  429. Terminal polling uses HTTP 200 plus the explicit outcome, not a recycled
  submission error status.
- Status vocabulary: `accepted`, `processing`, `starting`, `already_running`,
  `ready`, `started_unverified`, `cooldown`, `refused`, `failed`, `unknown`.
  `starting` requires a confirmed startup observation; otherwise show processing.
  `ready` requires successful readiness from this wake. Already-running does not
  imply ready. No stale cached success presented as current server health.
- Add structured, versioned, bounded wake results to the CLI/job path rather
  than parse human stdout or equate job exit 0 with ready. Preserve current CLI
  text/exit compatibility; proposed `wake --json` is for the job adapter. Jobd
  validates result schema and persists only whitelisted fields. Exit/fence/
  command failures also produce defined safe outcomes. General job serialization
  must not accidentally expose new private receipt metadata.
  SPEC-05 clarification: all `server_wake` execution paths bypass generic raw
  output persistence, including spawn errors, timeout, fence refusal and orphan
  cleanup. Drain bounded child output only for schema validation, discard raw
  stdout/stderr, and persist only the allowlisted structured wake result plus
  fixed safe diagnostic codes. Do not log argv, exception text or filesystem
  paths from this path. Other job actions retain their existing diagnostic output.

The endpoint trusts the configured bot to assert the player's identity, not a
player-supplied token. The intended compromised-bot authority is bounded wake
abuse, not administration; this is an acceptance property to prove, not a claim
of existing isolation. The scoped bearer travels only over the Unix socket;
no network bearer endpoint or credential-bearing proxy is introduced. This does
not claim protection against host/kernel compromise.

## 6. Persistence and crash semantics

Propose stdlib SQLite wake receipt/quota state under the existing persistent
service-owned state volume, mode 0600, unavailable to the bot. Store only bot
identity label, interaction/guild/user IDs, receipt, assigned job ID, timestamps,
quota reservations and safe outcomes. No tokens, raw bodies, Discord names or
messages. Retain receipts/idempotency keys 24h, bounded to 10000 entries; reject
new admissions rather than evict live safety/idempotency records under pressure.
After retention, reject old interaction IDs using their Discord timestamp with
an allowed freshness window (proposed 5m; tolerate at most 30s future skew).
Repeated polls remain bounded and do not reset quotas. Rollback clocks/corrupt
state fail closed rather than clearing rate limits.

Serialize admission, publication and reconciliation with the same short
process-shared mutex, as specified in section 10. Reserve quota,
receipt and a preassigned random job ID durably BEFORE publishing a job. Publish
that exact job once using a no-overwrite creation path in the existing job store;
never overwrite a live/completed job. Record submitted state afterwards. Do not
hold a DB transaction during HTTP calls, worker execution or lifecycle waits.

Crash between reservation and publication: reconciliation checks the assigned
job, validates its wake identity/fence, and only links an existing matching job.
If absent or ambiguous, return unknown and never regenerate the job.
Crash after publication but before HTTP response: identical request resolves to
that receipt/job, not a second start. Missing/pruned jobs and worker-orphan
failures never cause automatic re-execution. This favors missed wake over duplicate
or delayed wake; it does not claim distributed exactly-once execution.

Expiry is enforced by worker/CLI execution fences, independently of polling.
Polling may return a terminal result only from a validated terminal job result.
If the execution window elapsed but the job is not terminal, return `unknown`
with code `execution_window_elapsed`, not a claim that no start ever happened:
a worker could have entered the start step before expiry. Unknown does not free
the singleton slot, trigger a replacement job or erase quota. Receipt pruning
never prunes active jobs or modifies the existing worker's retention policy.

## 7. Discord adapter and deployment

Use an outbound Discord Gateway slash-command adapter, not a public inbound
HTTP listener. Proposed isolated Python bot dependency: discord.py; select and
pin a supported version and transitive dependencies during approved preflight,
not by guessing a version here. Core policy/client tests use stdlib fixtures and
must not need Discord access. No message-content/member-list privileged intent
unless the reviewed adapter proves it necessary. No Administrator permission.
Command registration is an explicit operator action, not repeated on reconnect.

Sidecar image contains only adapter and its dependencies; fixed non-root user,
read-only root filesystem, dropped capabilities, no-new-privileges, no engine
socket, no game/ops/state mounts. The bot's writable transient files use a bounded
tmpfs. Main state persists on existing volume; sidecar restart loses no admission
quota or idempotency guarantee. Propose separate compose overlay, not enabling a
bot merely by editing the base embedded profile.

Sidecar must not share the main container's network or host network namespace.
Give it outbound Discord connectivity without a shared network attachment to
the game container; keep REST unpublished. The operator-selected D7 deployment
accepts reachability to an existing host-published, separately authenticated
WebUI without granting administrator credentials or panel authentication through
the wake bearer. A compromised bot may attempt authentication attacks or exploit
a reachable management service; that residual risk is explicitly accepted, not
described as network isolation. The shipped loopback-bound panel retains its
stronger publication boundary. A policy sidecar remains optional future hardening,
not a current release requirement; see `../../backlog.md`, item 12.
Check routes through Docker bridges, host gateway and published ports as well
as direct container addresses and record actual results for the selected topology;
merely naming separate networks is not proof. Neither an HTTP401 challenge nor
authenticated reachability establishes an authentication bypass or a denial pass.

Share only a dedicated wake socket directory: main side owns socket creation;
bot mounts the directory read-only and receives only the permissions needed to
connect. No game/state/ops/job volume or main environment file is shared. Socket
directory ownership, restrictive socket permissions, stale-socket replacement,
startup order and safe reconnection across either container's recreation need
explicit design and tests. The bot must not unlink, replace or create a server
socket in that directory. Never put REST/admin traffic through the wake socket.
Bot starts/reconnects with bounded backoff and never wakes as a reconnect effect.

Bot validates membership, promptly defers an ephemeral interaction, submits once,
then polls the returned receipt at bounded intervals (proposed 2s, total 300s).
Transport retry is allowed only for the same fresh interaction/idempotency key,
never a new wake after a semantic refusal. Discord/network errors are sanitized;
no token-bearing URLs or raw exception strings. Suppress mentions in replies.
If Discord delivery fails after acceptance, do not start again. A later `/wake`
may report the outstanding request; no promise of unsolicited recovery messages.

## 8. Acceptance matrix

| ID | Observable property / required evidence |
|---|---|
| A1 / R1 | DM, wrong guild, missing member and role-denied fixtures make zero Palwarden requests; eligible interaction makes one |
| A2 / R2,R7 | Socket rejects admin/config/token/backup/static/job routes, encoded aliases and unsupported verbs with no panel fallback; panel TCP auth never accepts wake bearer; sentinel secrets absent from replies/logs/records |
| A3 / R3 | Stopped+wanted-down starts exactly once; running/starting gets no stop/restart; UDP/API concurrent requests cannot duplicate service start |
| A4 / R3,R9 | Maintenance before admission, after admission, during queue wait, expiry, unsafe marker and runtime generation change produce zero new starts |
| A5 / R4,R5 | Concurrent duplicate interaction => one job; changed payload conflicts; per-user/aggregate quotas and retry-after persist across service restart AND container recreation |
| A6 / R5,R9 | Inject interruption before/after durable receipt, queue publication and response; no duplicate job, no overwritten job and no admission recovery start |
| A7 / R6 | Exit-0 cooldown never becomes ready; starting != healthy; unconfigured readiness => started_unverified; REST timeout/start failure/worker death => safe explicit outcome |
| A8 / R7,R8,D7 | Actual sidecar cannot receive sentinel admin credentials, authenticate to panel/REST with the wake bearer, read sensitive mounts or replace the wake socket, and can still wake safely; no shared network namespace/admin env/game-state mounts/root/engine socket/published bot listener; REST remains unpublished, topology-specific network reachability is measured and any host-published WebUI access is explicitly accepted under D7, not called isolated; recreation reconnects safely and disabled feature preserves old behavior |
| A9 / R6,R9 | Discord 429/outage, lost HTTP response, polling timeout, reconnect and failed reply do not silently resubmit a new wake |
| A10 / all | Companion guide `docs/discord-bot-setup.md`, linked from README and Docker docs, covers app creation, minimal permissions/scopes/intents, guild installation, obtaining guild/role IDs, secret provisioning, Compose startup, explicit command registration, default/role-restricted access, smoke checks, troubleshooting, rotation/revocation and removal; offline runbook covers state retention, stuck maintenance and non-destructive disable/rollback |

Unit, Docker and real-Discord/game evidence are separate. Fakes prove contract
behavior, not Discord registration, live game readiness or production health.
Real Discord registration/messages and disposable real-game checks need explicit
approval. No production restart is authorized.

## 9. Review ledger and open gates

- Initial independent review via explicitly approved native Hermes reviewer:
  CHANGES REQUIRED. Fresh home-review/Qwen re-review through Orca subsequently
  ACCEPTED design candidate SHA256
  `3ca1ef7be2808103c423db0bee2eb1fd3ed4b64ee11db632edb1c14ef5173aae`
  at HEAD `d4c71b4205caecd68bbd41be088dc0e6f03ef37a`.
  Dispatch `ctx_5958cb37499a`, report `msg_4b42da77e880`.
  SPEC-01..SPEC-04 are design-accepted; all runtime acceptance remains pending.
  SPEC-05..SPEC-08 clarifications were incorporated after that reviewed digest
  and are included in final-plan review, not retroactively labelled reviewed.
  See `2026-11-11-discord-player-wake-review.md`. No implementation worker launched.
- Final plan: `../plans/2026-11-11-discord-player-wake.md` replaces the historical
  provisional outline; independent plan review and human approval remain gates.
- Baseline runtime suites: NOT RUN (inspection/design only).
- Coordinator observations: existing docs and lifecycle module docstring disagree
  on lock-order prose; preserve actual existing wake lock path and require reviewer
  to trace new store lock acquisition. Do not repair unrelated prose/code here.
- Approved: D1 guild-wide default with optional selected-role restrictions;
  D3/D4 scoped wake credential over a dedicated Unix socket with separate
  networking (detailed provisioning/packaging and verification still pending).
  Companion bot setup/guild-installation documentation is explicitly required.
- Initial per-player/aggregate limits and manual-stop/coalescing policy are
  approved. Section 10 engineering dispositions for SPEC-01 through SPEC-04
  passed independent design re-review before final plan derivation.
- Orca code64/home-review explicit-TUI assignment/result handshakes passed;
  attached-terminal liveness/cleanup remains a qualified limitation, not a gate
  bypass. Native default-profile ask/reply passed separately. See run checkpoint.
- Pending: revised security/lifecycle spec review, dependency pin/compatibility
  verification, final implementation plan review, execution budgets and explicit
  plan AND execution approval. No code, Docker, Discord or game tests have run.

## 10. Detailed engineering contracts for independent re-review

This section resolves earlier unspecified mechanisms; where earlier text is
less specific, these contracts govern. These are proposed implementation
contracts, not evidence of shipped behavior or independent acceptance.

### 10.1 Socket boundary and process ownership (SPEC-01)

Add one unprivileged `palwarden-waked` s6 service INSIDE the existing embedded
Palwarden container, not a third container and not a root network listener.
It serves only the socket protocol in section 5 and writes the existing job
queue; jobd retains privileged execution. It cannot proxy REST, dispatch general
jobs, serve files or acknowledge maintenance. The existing panel stays separate;
extract pure admission/fence helpers into a shared module instead of importing
the panel's entire handler or duplicating lifecycle state machines.

Use a dedicated named socket volume mounted at `/run/palwarden-wake` in both
containers, read-write in the main container and read-only in the bot. It holds
only `wake.sock` and the wake daemon's lifetime lock, never credentials or data.
Main image pre-creates that directory as steam:wake-connect mode 0750; socket
mode 0660. Proposal: wake-connect GID 10001, bot UID/GID 10001:10001, with steam
added to the connection group. Validate collisions at image build; do not
recursively chown mounted volumes or silently repair unexpected ownership.
An alternate GID requires rebuilding both images consistently, not a runtime
permission broadening. Socket path is operator configuration, never request data.
Explicitly set the bound socket's group to wake-connect using the daemon's
supplementary-group membership, then set/verify mode 0660 before serving. A
plain bind inherits steam's primary group, which is insufficient. Verify actual
bot connectivity and deny replacement from its read-only mount (SPEC-06).

Daemon holds a nonblocking lifetime flock before inspecting/replacing a stale
socket, and pins/validates the directory inode, owner and mode. Only the fixed
socket name may be unlinked; symlink, non-socket or foreign-owner entries refuse
startup. It binds with restrictive umask, verifies socket permissions, and
reconnects clients after daemon/container restart without generating a wake.
Read-only bot mount plus directory permissions must prevent socket replacement.
Use separate network bridges with NO shared attachment/namespace; bot has
Discord egress, main retains its existing game/panel port publications. Do not
grant NET_ADMIN or install host firewall changes automatically. Required actual
sidecar tests cover main-IP/host-gateway/published-port routes as well as its
own loopback. A shared host/main network namespace remains unsupported. Under
the later D7 decision, an existing authenticated host-published WebUI may remain
reachable when the operator accepts that risk; this supersedes the original
absolute management-denial prerequisite for that deployment only. Separate
credentials and the narrow socket API are still mandatory, and historical
loopback-fixture denial results do not certify production network isolation.

Mounted secret files are the configuration source. Main wake service and bot
each receive only the wake credential mount; Discord token mounts into bot only.
The main process may already have broader service-account privileges, so this
boundary protects against compromise of the SIDECAR, not arbitrary compromise
of the trusted wake handler/main container. Use constant-time bearer comparison.
The game shares steam's UID in the main container and may also read a
steam-readable wake credential; this is inside the declared trusted-main-
container boundary, not isolation from a compromised game process (SPEC-08).
Require an operator-generated credential of at least 32 random bytes encoded
as 64 hexadecimal characters; reject missing/invalid credentials when enabled.
Rotate by replacing that file and restarting wake daemon/bot together; no grace
key, credential output, or automatic copying of the main .env into the bot.

### 10.2 Elapsed freshness at BOTH execution boundaries (SPEC-02)

Queued wakes minted by BOTH panel and socket use a version-2 internal fence:
`wake_fence_version=2`, existing `wake_generation` and `wake_expires_at`, plus
`wake_boot_id`, `wake_admitted_boottime_ns`, `wake_expires_boottime_ns`.
Use Linux `/proc/sys/kernel/random/boot_id` and
`time.clock_gettime_ns(time.CLOCK_BOOTTIME)`: process-independent within the
main container/host, unaffected by wall-clock adjustment, including suspend.
Never substitute a process-relative timer, wall clock or bot-supplied timestamp.
Unavailable/invalid clock or boot identity refuses admission and execution.

The interval is positive and no greater than 15 seconds; all boottime fields
are plain non-boolean integers within signed 64-bit range, boot UUID canonical,
and version exactly 2. Existing generation syntax remains unchanged. Validation
checks the full tuple, interval bound, current boot ID, admission <= now < expiry,
epoch expiry and idle generation. A clock jump forward may refuse early; a
rollback cannot extend elapsed validity. Caller-supplied fence fields remain
forbidden. Comparison uses one centralized pure validator with injectable clocks
for tests; no network or lifecycle lock acquisition inside that validator.

Jobd validates just before spawning the wake CLI. CLI revalidates after taking
nonblocking lifecycle ownership, and passes the fence to `start_if_down` for a
final validation AFTER config/service/cooldown reads and immediately before the
cooldown-write/start decision. A slow supervisor read must not consume the
deadline and still authorize start. No blocking wait is added after this final
decision beyond the existing start transaction. Generation fencing still handles
maintenance/container-runtime rotation; boot ID handles host reboot. Readiness
may finish after expiry if the start decision was valid before the deadline.

Old queued version-1/epoch-only wake jobs and partial tuples are refused, never
upgraded with a fresh deadline. Upgrade notes require intentional resubmission
after inspection, not auto-replay. Legacy local UNFENCED operator CLI and UDP
wake stay unchanged; any CLI invocation claiming a fence requires the full v2
tuple. This deliberately changes the internal fenced interface, not the human
unfenced wake command. Tests cover panel minting, worker and locked CLI, boot
change, wall rollback, suspend-inclusive elapsed expiry and slow final checks.

### 10.3 Publication linearization and conservative recovery (SPEC-03)

`palwarden-waked` is a singleton via its socket-volume lifetime lock. Inside it,
all request threads use one short process-shared flock at a fixed file beside
the receipt DB, acquired with a bounded 1s deadline. Open a fresh lock descriptor
for each admission/reconciliation critical section; sharing one already-locked
open file description between threads does not provide exclusion. All submit, duplicate,
receipt reconciliation and pruning paths take this SAME mutex; the persisted
state supports safe restart but must not replace exclusion of a live publisher.
Do not acquire lifecycle or worker locks, make network calls or run a child
process while holding it. Admission reads existing lifecycle state and the
bounded queue view without taking lifecycle ownership; later execution fences
remain authoritative for races with maintenance/admin operations.

Under that mutex: check exact replay identity; validate interaction freshness;
reserve quotas and an immutable intent in SQLite; commit with synchronous FULL;
publish the job exactly once; then mark submitted in SQLite and commit. The intent
contains assigned random job ID, fixed action/reason, complete fence and request
identity digest so recovery compares the actual expected payload, not just ID.
Keep no SQLite transaction open during filesystem publication. Hold the mutex
through publication resolution and final response classification; release it
before sending the response bytes so slow clients cannot block admission.

Initial publication is a NEW job-store primitive: serialize the complete bounded
job to an unpredictable 0600 temp file, fsync it, atomically link/promote into the
assigned final name with no overwrite, fsync queue directory, then remove temp.
Readers must never see partial JSON. Existing replacement writes for worker
updates remain unchanged. An existing final name is never replaced; accept it
only if its immutable wake intent matches, otherwise fail closed. If linking,
fsync or response bookkeeping fails, preserve the original intent and do not
delete a published job or fabricate a no-effect success. Implementation must
document supported filesystem semantics; tests inject each interruption boundary.

A live paused publisher still owns the mutex, so a duplicate/reconciler times
out unavailable instead of marking its intent terminal. On process death the
kernel releases its locks; a restarted daemon may reconcile only after obtaining
the lifetime and admission locks. It links an already-existing matching job to
the receipt, or marks absent/mismatched intent unknown without publishing.
No recovery path creates a new job. Uncertain/unknown receipts keep the outstanding
slot until an underlying validated terminal job result resolves them; an operator
may need to restore jobd to drain expired jobs/reap orphans. Do not recommend
deleting the DB/quotas or starting the game to clear an uncertain receipt.

Missing-job uncertainty needs an explicit offline recovery path, not permanent
lockout: propose root-only `palwarden-waked retire --receipt ID --confirm`.
This is NOT a socket/panel/job action. It takes lifecycle ownership nonblocking,
requires current idle lifecycle and confirmed stopped/wanted-down service,
requires the original elapsed execution window to be over (or boot changed),
then takes the same receipt mutex and rechecks the immutable intent before
retiring the outstanding slot. It never publishes/deletes a job, starts/stops
the game, clears maintenance or resets quota/idempotency history. The receipt
records `unknown`/`operator_reconciled`, not a fabricated successful wake or proof
that no earlier start occurred. Later waking requires a new player command.
Database writes must preserve service-account ownership (including SQLite
journals), using a deliberate privilege drop after root-only lifecycle checks.
The receipt critical section performs no subprocess/lifecycle acquisition.
This ordering is lifecycle -> receipt ONLY for this offline operator path;
daemon admission never takes lifecycle ownership, so no reverse edge exists.
Unknown/busy/unsafe/currently running state or an unexpired intent refuses
retirement. Test both ordinary missing-job recovery and races with a live
publisher/worker; a simulated root identity check is not actual root verification.
The offline runbook must explain that a lost job while the service runs cannot
be retired immediately. Diagnose first; a separate, operator-authorized ordinary
graceful stop is required before retirement if no validated terminal job can be
recovered. The retirement command itself never stops the service (SPEC-07).

### 10.4 Deliberate singleton scope and rate accounting (SPEC-04)

The singleton covers only BOT admissions through this socket, not privileged
panel/local/UDP callers. Document this scope explicitly. Those other controllers
continue to share lifecycle exclusion, cooldown and applicable execution fences,
which prevent unsafe start decisions but do not promise one total queued job.
Never adopt or reveal a panel job as the bot's active request. A panel/UDP start
can invalidate a bot fence; report its validated outcome without automatic retry.

Eligible distinct bot requests may join an existing bot wake after reserving
their own request-quota slot and immutable interaction alias; return that wake's
opaque receipt and minimal status only. Identical deliveries resolve before
quota checks, even when the quota is now full; changed identity conflicts. A
historical response never masquerades as current server health. Failed queue
publication keeps its reservation to prevent free retry storms.

Proposed operator options: player-request window defaults 60s, allowed 1..3600s;
aggregate-request window defaults 60s, allowed 1..3600s; aggregate count defaults
5, allowed 1..100. Per-player count is one per configured window. Invalid values
fail enabled-service startup; no rate-limit-disable sentinel. Keep configuration
out of player messages. Maintain rolling-window quota events in SQLite; same-boot
accounting uses BOOTTIME. On boot change, conservatively refuse new interactions
for the largest configured request window while retaining historical receipts;
persisted epoch high-watermark prevents restart/clock rollback clearing records.
Within a boot, epoch rollback pauses NEW admissions rather than deleting state;
identical receipt replay/status can still return safe stored results. Admission
expiry at execution remains independent of all quota-store checks.
For a large epoch rollback, new admissions remain paused until the operator
corrects the clock or real time catches up with the stored high-watermark.
Document read-only diagnosis and clock correction as a separately authorized
host operation, never DB deletion or quota reset (SPEC-07).

### 10.5 Verification and remaining authority

Add deterministic tests for the four finding properties, then run fixture-based
Docker negative tests from the actual bot UID/capability/mount/network context.
No live production, Discord registration or host-firewall mutation is authorized
by this design. Select dependency versions from official package/API metadata
and verify Python/API compatibility during final planning; exercise the actual
built adapter after implementation, not as a circular prerequisite to planning.
Independent review must accept these contracts or return bounded design findings;
only then derive and independently review an implementation-ready TDD plan.
