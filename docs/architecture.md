# Architecture

How the `palwarden` pieces fit together on a running host.

## Big picture

In embedded mode, the `palworld-server` s6 service runs the game as `steam`.
The game writes saves and config to the persistent `Pal/Saved` mount. Periodic
s6 services collect REST telemetry into SQLite, publish optional Discord
reports, and check for updates, memory pressure, or backups due. The web UI
queues requests; the root job worker runs only allowed actions.

In external mode only the monitoring services run, using the configured remote
REST endpoint. See the [Docker process model](../docker/README.md#process-model).

## Layers

**1. The server** — s6 supervises the game binary directly, as `steam`, and
sends SIGINT on shutdown to save the world. The container publishes the game
port; the REST endpoint stays private by default.

**2. REST API client layer** — `palworld-api` is the low-level client
(`save`/`stop`/`info`/`metrics`) that talks to `127.0.0.1:8212` using HTTP Basic
auth with `admin` + `ADMIN_PASSWORD` from `/etc/palworld/settings.env`.
`palworld-api-save` and `palworld-api-stop` are thin notifying wrappers.

**3. Lifecycle orchestration** — `palworld-graceful-stop` stops the s6 service
with SIGINT, leaving it wanted-down. `palworld-graceful-restart` stops it before
applying config, starts it again, and probes REST if configured. Every
supported state change — these, update, restore, the idle stop, and every wake
path — runs under one cooperative lock, `/run/palworld-lifecycle.lock`
(`lib/palwarden_lifecycle.py`, shared shell/Python flock protocol with inherited
descriptors for nested calls), with a generation-marked state file at
`/var/lib/palwarden-ops/lifecycle/state.json` fencing queued wakes against
intervening maintenance. Raw `s6-svc`/signals/root commands bypass it by
design; that boundary is documented, not papered over. The idle/knock pair
(`palworld-idle-watch`, `palworld-knock`) automates the down and up edges of
this layer: a stop on positive empty evidence, and an idempotent
`start_if_down` wake that only ever starts a confirmed-stopped, wanted-down
service.

**4. Config management** — env-driven, backed up on every change:
- `palworld-config-apply-env` renders `settings.env` → `PalWorldSettings.ini`
  (via `palworld-config-parser`, with secrets written separately), backs up the
  old file, posts a redacted diff, and records an event marker.
- `palworld-engine-config` manages `Engine.ini` performance levers from
  `engine.env`, with `apply` / `status` / `rollback` subcommands and backups.
- `palworld-config-pretty` regenerates human-readable `*.pretty.ini` references.
- `palworld-config-snapshot` captures a labeled bundle of config + live state.

**5. Telemetry** — `palworld-fps` owns `metrics.sqlite3`: it `sample`s FPS and
player count from the REST API on a 15s timer (7-day retention), stores
operational `fps_events` markers, and produces `report` / `compare` / `graph`
output. `palworld-health-report` reads that DB and system state into one daily
Discord-safe summary.

**6. Notification** — `lib/palworld-notify` is a sourced shell function every
script calls. It reads the Discord webhook from `/etc/palworld/notify.env` and
no-ops silently if that file is absent, so the tooling runs fine without Discord.

**7. Watchers** — periodic s6 jobs: `memory-watch` (graceful restart over a
memory threshold — the container's cgroup limit when there is one, else host RAM),
`service-events` (notice restarts/outages and record them as markers, classified
planned vs unexpected), and `public-info-watch` (republish join info on change).
Two are long-running rather than timer-driven, and supervised as such in the
container: `idle-watch` (stop on sustained *observed* emptiness — sampler
evidence no older than 60s plus a final empty-players check under the lifecycle
lock) and `palworld-knock` (lease the game's UDP port only while the server is
down-and-wanted-down, wake on a matching packet; the sampler's
`presence_state` singleton in the telemetry DB is what idle eligibility reads).

Restart detection samples state and main PID because s6 keeps no cumulative
restart counter.

**8. Web UI control plane** — the same operator commands, reachable from a
browser on `127.0.0.1:8088`, split across a privilege boundary that is a *file*,
not a socket:

```
   browser ──Basic auth──► palworld-config-webui.service
   (SSH tunnel)            palwarden-webui --serve   (user: palworld)
                             · serves the dashboard + editors + GET /api/*
                             · POST /api/jobs: validate, then write a job file
                             ▼
                           /var/lib/palworld/jobs/<id>.json   (0700, owned by palworld)
                             ▼
                           palwarden-jobd.service      (root)
                             · re-validates action + params against its own
                               allowlist — the queue is untrusted input
                             · runs a fixed argv template, one job at a time
                               under flock /run/palwarden-jobd.lock
                             · records state, exit code and output on the job
```

The property that matters: **the process that parses HTTP has no privilege, and
the process with privilege has no network input.** `palwarden-webui` refuses to
start as root and can do nothing worse than write a job file. `palwarden-jobd`
never trusts what it reads, so a bug in the HTTP handler — or a hand-edited job
file — cannot reach anything outside the allowlist. Both halves must be enabled;
with `jobd` down, jobs queue and never run.

Authentication is Basic on every path from `/etc/palworld/webui.env`, plus
`WEBUI_TOKEN` in `X-Palwarden-Token` and an `Origin`/`Sec-Fetch-Site` check on
mutations, and `confirm: true` for disruptive actions. The token is a **CSRF
defence, not a second factor**: the pages fetch it from `GET /api/token` with the
Basic session they already hold, so Basic auth alone is what gates mutation. What
the custom header stops is a *cross-site* page acting as you — it cannot set the
header without a preflight we never answer, and it cannot read the token either.
Details and the recovery procedures are in
[`tools.md`](tools.md#web-ui-control-plane) and
[`palworld-service-runbook.md`](palworld-service-runbook.md) §14.

Two things this split deliberately does *not* do:

- It does not hide the server's own secrets from a UI user. The editors preload
  the live `PalWorldSettings.ini` via `GET /current/PalWorldSettings.ini`, so
  anyone who can log in reads `AdminPassword` in cleartext. `/api/config` redacts
  `AdminPassword`/`ServerPassword`, but that is defence-in-depth for diffs, logs
  and screenshots — not a boundary. What the separate `webui.env` credentials buy
  is the reverse direction: an in-game admin who knows `ADMIN_PASSWORD` does not
  thereby get shell-level control of the host.
- It does not make the queue directory root-owned. It is owned by the
  unprivileged web user on purpose, because that user is the one writing job
  files; root only reads and updates them. Root ownership breaks every button.

### Player presence & the Players tab

Palworld persists no playtime (the save format was checked exhaustively —
see `docs/superpowers/specs/2026-08-16-player-presence-design.md`), so
palwarden observes it: the 15-second `palworld-fps sample` tick also calls
`GET /v1/api/players` and folds who it sees into identity rows and
grace-window sessions in `metrics.sqlite3`. The Players tab reads the rollup
via `GET /api/playtime`. Two contracts matter: the metrics and presence
passes fail independently (a REST outage is a gap in observation, never a
sampler error), and playtime is **tracked-since**, not all-time — the page
says so. The REST payload's `ip`/`ping`/`location` are deliberately never
stored.

What presence can't tell — what a player has *done* — comes from the saves:
a periodic `palworld-player-stats refresh` (s6 service, 60s)
parses `Players/<uid>.sav` copies (never the live files; the game rewrites
them on autosave) into `/var/lib/palworld/player-stats.json`, re-parsing only
changed mtimes. The Players tab joins that snapshot to the presence cards by
UID via `GET /api/player-stats`. Everything degrades instead of failing: the
GVAS reader (`lib/palwarden_gvas.py`) skips unknown properties per-field so a
game update dulls the board rather than breaking it, a missing pyooz codec
(the one optional dependency — the game Oodle-compresses saves) is a reported
snapshot state, and the page falls back to presence-only when the stats fetch
fails. The snapshot also retains the raw per-key ledgers for the planned
Discord milestone diffing (backlog item 10). Spec:
`docs/superpowers/specs/2026-08-18-player-stats-board-design.md`.

### The settings editor

`webui/PalWorldSettingsEditor.html` is a fork of the MIT upstream settings
editor (see `CREDITS.md`) with the live control plane integrated directly into
the page — the full ~90-field form gained **Load Live Config**, which fills the
form from `GET /current/PalWorldSettings.ini`, and save buttons that diff the
form against that baseline and send only the *changed* keys as a
`settings_save` (file-only) or `settings_save_apply_restart` (disruptive) job.
Served over HTTP it is the live editor (fields the page can never save —
passwords, the REST API keys, `CrossplayPlatforms` — are hidden); opened as a
local file it remains upstream's offline generate/copy editor. jobd validates
every key and value against the live config's own shapes using
`palworld-config-parser`'s resolver/renderer — the exact code `config_apply`
runs later — refuses the password keys (managed via `settings.env`) and the
REST API keys (the control plane's own lifeline), and merge-writes
`PALWORLD_SETTINGS_OVERRIDES` (`/etc/palworld/settings-overrides.env` on bare
metal, `/var/lib/palworld/settings-overrides.env` in the container — on the
`palwarden-state` volume for the same reason the backup schedule is).
`palworld-config-apply-env` applies that file in a second parser pass after
`settings.env`, on every apply including the container's boot-time one: a value
saved in the browser wins over its `PALWORLD_CFG_*` variable and is re-asserted
on every start, while an untouched key stays owned by whatever set it. The
disruptive composite applies **inside the restart window**
(`palworld-graceful-restart --apply-config`), after the server has fully
stopped — the game rewrites its config from memory as it exits, so an apply
against a running server is silently clobbered.

### The backup panel

`webui/backups.html` is the same control plane applied to world saves: list,
download, upload, import, restore, delete, and the schedule form. It adds no new
privilege — every mutation is still a job file that `palwarden-jobd` re-validates
and runs as root (`backup_import`, `backup_restore`, `backup_delete`,
`backup_schedule_save`) — plus two endpoints that move *bytes* rather than jobs:
`POST /api/backups/upload` (streams into the staging dir; promotes nothing) and
`GET /api/backups/<name>/download` (streams one archive out). Both are described
in [`tools.md`](tools.md#palwarden-webui).

Scheduled backups are a third path that involves neither: `palworld-backups
--if-due --prune`, run as root on a short fixed tick by
the `backup-auto` s6 service. The panel writes the **schedule** through
`backup_schedule_save` to `/var/lib/palworld/backup.env`
(`PALWORLD_BACKUP_SCHEDULE`), on the state volume so it survives recreation.

**Why the two new directories have opposite ownership.** This is the panel's whole
security argument, and getting either one backwards is silent on the happy path:

| Path | Owner | Mode | Because |
|------|-------|------|---------|
| `/var/lib/palworld/uploads` | service account | 0700 | The unprivileged web process is its **only writer** — it streams a browser upload straight into it, exactly as it writes the job queue. `palwarden-webui` refuses an upload outright unless it owns this directory with no group/other bits, so a root-owned one breaks every upload. |
| `/opt/palworld/restore-scratch` | `root:root` | 0700 | `palworld-restore` copies an archive here and validates **the copy**, because `palworld-backup` chowns each archive to the service account — so an archive in the backups directory is writable by the web process, and validating one in place would prove the name and not the bytes. |

The scratch directory's **parent** matters as much as the directory: it lives under
the root-owned `/opt/palworld` rather than beside `uploads`, because
`/var/lib/palworld` is `0755` service-account-owned. Inside a tree that account
can write, a "root-only" directory is not root-only — the account could pre-create
it, or `rename` root's aside and put its own at the same name at any moment, and a
substituted archive would then be restored while the job reported success. That is
not hypothetical: an earlier draft defaulted the scratch directory to
`/var/lib/palworld/restore-scratch` and a review demonstrated exactly that. The
tool also `fstat`s the directory it opened and refuses one it does not own, so a
mis-provisioned mount gets a clean refusal rather than a silent hole. The image
and its entrypoint create the directory with the required ownership.

Ordinary recovery procedures — a failed restore, changing the schedule — are in
[`palworld-service-runbook.md`](palworld-service-runbook.md) §15.

### Discord wake sidecar (optional)

A third way to start the server — after the UDP knock and the panel's
`server_wake` job — comes in from Discord. It is a separate, opt-in
container (`wake-bot`) plus a tiny daemon (`palwarden-waked serve`, s6
service `wake-api`) inside the main container. The trust chain is deliberately
narrow: Discord delivers a verified slash-command interaction to the bot; the
bot asserts the player's identity to the daemon over a dedicated Unix socket
(one scoped bearer credential, `POST /api/wake` + receipt `GET` only — no
panel, REST, file or job routes); the daemon admits the request through the
same idle/generation/queue checks the panel uses, records an idempotent
receipt and quota reservation in its own SQLite store, and publishes a fixed
`server_wake` job that root `palwarden-jobd` executes under the lifecycle
lock. The bot shares only the read-only socket volume with the main
container, not its bridge or PID namespace, and holds the Discord token the
main container never sees. Separate bridges do not guarantee that a
host-published panel is unreachable. Execution-time v2 fences (boot id +
monotonic clock) keep a stale or rolled-back wake from starting the server.
Full operator guide:
[`discord-bot-setup.md`](discord-bot-setup.md).

## Data / state directories

| Location | Owner | Purpose |
|----------|-------|---------|
| `/opt/palworld/server` | `steam` | Game install + `Pal/Saved` (config, saves). Not in this repo. |
| `/opt/palworld/tools` | `steam` | Web UI assets. |
| `/opt/palworld/backups` | `root` (0755) | World save tarballs from `palworld-backup`. Root-owned deliberately — see the note below. |
| `/opt/palworld/config-backups` | `steam` | Timestamped `PalWorldSettings.ini` / `Engine.ini` backups. |
| `/opt/palworld/config-snapshots` | `root` (0755) | Labeled config+state snapshots. Root-owned deliberately — see the note below. |
| `/etc/palworld` | mixed | `settings.env`, `notify.env`, `engine.env`, templates. |
| `/var/lib/palworld` | `steam` | `metrics.sqlite3`, `public-info.env`, `service-events.json` (last observed service state), and `backup.env` (the schedule). |
| `/var/lib/palworld/jobs` | `steam` (0700) | Control-plane job queue: `<id>.json` per job. Written by the web UI, executed by `palwarden-jobd`. |
| `/var/lib/palworld/wake` | `steam` (0600 DB) | Discord `/wake` receipt/quota store (`receipts.sqlite3`) — container-only, overlay opt-in; survives recreation. |
| `/var/lib/palworld/uploads` | `steam` (0700) | Upload staging for the backup panel. Written by the web UI, read (and emptied) by `palworld-restore --import`. |
| `/opt/palworld/restore-scratch` | `root` (0700) | Where `palworld-restore` copies an archive to validate it. Root-owned *and* under a root-owned parent — see below. |
| `/var/log/palworld` | `steam` | `server.log`. |
| `/run/palworld-*.lock` | — | `flock` files preventing overlapping timer runs. |
| `/run/palwarden-jobd.lock` | root | `palwarden-jobd`'s exclusive lock — one worker, one job at a time. |

**Why `backups` and `config-snapshots` are root-owned.** Only root ever writes
them — `palwarden-jobd`'s `backup` and `snapshot_create` actions, the timers, or a
hand-run command. The web UI only *lists* them, which `0755` already permits;
world-save archives are pruned by `palworld-backups --prune` (also root, from the
scheduled tick), while `config-snapshots` still has no retention at all. When they
were service-account-owned, the unprivileged web
process could rename a directory root had just created and drop a symlink in its
place, redirecting root's writes — and its `chown` — anywhere on the filesystem.
`config-backups` stays service-account-owned because `palworld-engine-config
rollback` reads from it and the web UI is expected to manage it; it is safe there
because every use validates the name and opens it `O_NOFOLLOW`. The *archives* in
`backups` are still chowned to the service account (the root-owned directory is
what keeps their names from being substituted), which is precisely why
`palworld-restore` validates a root-owned copy instead of the file in place.

## Concurrency & safety

- Timer-driven jobs that can collide with each other or with the server take a
  `flock` (`fps-sample`, `update`, `memory-watch`, `backup-auto`).
- Above those sits the lifecycle lock, `/run/palworld-lifecycle.lock`: every
  supported controller of server state holds it across its whole transaction,
  and the knock listener leases the UDP port *under* it (socket closed before
  the lock is released), so a supported manual start cannot slip past the
  listener. Outer job/update/backup locks are always acquired before it, never
  inside it; read-only queries never take it.
- `palwarden-jobd` takes its lock in **every** mode — the daemon loop, `--once`
  and `--reap` alike — so a hand-run one-shot can never race the service or
  mistake a live job for an orphan.
- That lock makes the *worker* single, not the schedule, so the backup family
  (`backup`, `backup_import`, `backup_restore`, `backup_delete`) also takes
  `/run/palworld-backups.lock` — the scheduled tick's lock.
  The tick takes it with `-n` and skips; jobd waits, because an action an operator
  queued must not be dropped for a tar that happened to be running.
- Every config mutation writes a timestamped backup first; `engine-config` and
  `config-snapshot` add rollback paths.
