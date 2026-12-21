# Discord `/wake` bot setup (optional sidecar)

Player-initiated server wake: members of **one** configured Discord server
(guild) run a private `/wake` slash command, and a small sidecar bot asks
Palwarden to start the **game service** — nothing else. This guide covers
creating the Discord application, installing it into one guild, provisioning
its secrets, running the optional Compose overlay, registering the command,
what players see, the trust boundaries, and the disable / rollback / offline
recovery runbooks.

> **Status.** This feature is optional and off by default: without the overlay
> there is no wake daemon, no socket, no bot, and the base stack behaves
> exactly as before. It is container-only (embedded mode); there is no
> bare-metal/systemd bot. See [Verification status and limits](#14-verification-status-and-limits)
> for what has and has not been tested.

**Installing Palwarden 1.0?** Start with the [pull-only setup](#pull-only-setup-from-the-quick-start).
Both `1.0.0` images are public on GHCR; no repository checkout or `docker login`
is needed. You still create, invite and register your own Discord application.

---

## 1. What this is — and what it is not

**This is a new, inbound, player-facing path.** It is *separate* from the
existing **outbound** Discord integrations (`palworld-notify`, the daily
health report, public-info publishing), which post *from* the server *to* a
Discord **webhook** (`DISCORD_WEBHOOK` / `PALWORLD_DISCORD_WEBHOOK`). Those
need no bot, no token, and no application; they never receive anything. The
`/wake` sidecar is the reverse direction: a bot you create and install, which
holds a bot token and can submit exactly one kind of request.

What a successful `/wake` does:

* starts the **stopped game service** (`palworld-server` under s6) inside the
  running Palwarden container, through the same lifecycle-locked
  `server_wake` job path the panel and the UDP knock use;

What it can never do:

* power on a host, resume a VM, or start a **stopped container**. The main
  Palwarden container and its control plane must be **up** — the wake daemon
  lives inside it. If the whole stack or the host is down, `/wake` cannot
  help; that is a non-goal by design (no Wake-on-LAN, no hypervisor control).
* restart or stop the server, apply config, acknowledge maintenance, read
  player data, dispatch other jobs, or administer or authenticate to the
  admin panel or the game REST API — the wake credential and socket
  carry no such authority. The shipped bot software uses only Discord
  and a dedicated Unix socket that serves wake-submit and receipt-status
  and nothing else. That is an authority limit, not a network guarantee:
  arbitrary code in a compromised bot container may reach an
  authenticated host-published WebUI — an accepted residual risk
  explained in §10. Reachability is not authorization: REST stays
  unpublished, independent admin credentials stay out of the bot, and
  quotas and lifecycle fences stay enforced server-side.
* serve more than **one** guild and **one** game service per deployment.
  Players never choose a target and never see or supply any credential.

## 2. Architecture (who talks to whom)

```
Discord players ──/wake──► wake-bot sidecar ──Unix socket──► palwarden-waked ──► job queue ──► palwarden-jobd ──► s6 start
   (ephemeral reply)   (discord.py 2.7.1,          (wake.sock,        (admission:            (root worker)      of the
                        Intents.none(),                             scoped bearer,          fixed-argv         game service
                        outbound-only)                              quotas, receipts)       server_wake)
```

Three pieces, deliberately split:

| Piece | Where it runs | Holds | Cannot |
|---|---|---|---|
| `wake-bot` sidecar | separate container (`docker/discord-bot/`), uid/gid 10001, read-only rootfs, all capabilities dropped, only member of the `wake-egress` bridge network | the Discord bot token + its copy of the wake secret | authenticate to panel/REST using the wake credential; administer through the wake socket; publish ports; read main's `.env` |
| `wake-api` (`palwarden-waked serve`) | inside the **main** container as `steam` (+ supplementary group `wake-connect`), started only when opted in | the wake secret, the admission SQLite store | bind TCP, serve files, proxy REST, dispatch general jobs, acknowledge maintenance |
| `palwarden-jobd` (existing) | main container, root | privileged execution of the fixed `server_wake` job | take direction from the bot beyond one admitted wake request |

The bot and the daemon share exactly one thing: the `palwarden-wake-socket`
volume, mounted read-write for the daemon and **read-only** for the bot. The
bot cannot create, replace or unlink the socket from a read-only mount; the
daemon owns it. The bot's egress to the Discord Gateway shares no network,
PID or filesystem namespace with the game/panel/REST. Note that
`wake-egress` is a plain NAT bridge, not a destination filter — §10 states
exactly what the network boundary does and does not enforce.

## 3. Prerequisites

* Docker and Compose v2.26.1 or newer on Linux `amd64` for the published
  images. A repo checkout is needed only if you choose to build from source.
* A Palwarden stack configured for **embedded** mode
  (`PALWARDEN_MODE=embedded`). External mode **refuses** to start with
  `PALWARDEN_WAKE_ENABLED=true` — the wake daemon serves only its own
  container's local lifecycle.
* A Discord account you can create an application with, and a guild (server)
  you can invite the bot into. You do **not** need Discord admin rights on
  anyone else's server — only on the one you install into.

## 4. Create the Discord application and bot

### Who does what?

These are separate steps; updating Palwarden does **not** invite the bot or
register its command automatically:

| Step | Who performs it | Expected result |
|---|---|---|
| Create the Discord application and configure its bot | Application owner, in the Developer Portal | Application and private bot token exist |
| Invite the bot into the chosen server | Application owner, through the OAuth2 invitation | Bot joins the server; it may still appear **offline** |
| Provision secret files and deploy the overlay | Server operator or approved deployment automation (§5–§7) | Sidecar connects to Discord |
| Register `/wake` | Explicit operator CLI action (§8) | Command is registered in the configured server |
| Test `/wake` | An allowed member, after deployment and registration | Private reply with the actual wake outcome |

An offline bot immediately after invitation is expected: invitation does not
start the sidecar. An absent `/wake` command before registration is also
expected. Neither is a reason to grant additional bot permissions.

### Recommended bot artwork (optional)

Use the supplied **Palwarden Wake** artwork if you want a matching Discord
application icon / bot avatar and profile banner:

* **Avatar:** [download the original PNG](assets/discord-wake-bot/avatar.png)
  (1254 × 1254 pixels).
* **Banner:** [download the original PNG](assets/discord-wake-bot/banner.png)
  (2111 × 745 pixels).

<img src="assets/discord-wake-bot/avatar.png" width="160" alt="Sleepy feline wearing a purple-and-gold Egyptian headdress, framed by a peach circle">

![Sleepy feline reclining on purple-and-gold cushions in a desert beneath a crescent moon](assets/discord-wake-bot/banner.png)

Upload these manually in the Developer Portal's application/bot profile
settings where the corresponding image field is available; check Discord's
crop preview. They are optional branding, not runtime configuration, and
Palwarden does not upload or apply them automatically. Both originals were
provided by the maintainer and generated using ChatGPT; see the
[artwork notes](assets/discord-wake-bot/README.md) for provenance.

All portal steps below follow Discord's official documentation (fetched
2026-11-22; `discord.com/developers/docs/...` URLs currently redirect to
`docs.discord.com`):

* Quick start (app creation, bot token, intents, install link, scopes):
  <https://discord.com/developers/docs/quick-start/getting-started>
* OAuth2 bot flow and scopes:
  <https://discord.com/developers/docs/topics/oauth2>
* Application commands (slash commands):
  <https://discord.com/developers/docs/interactions/application-commands>
* Receiving/responding to interactions (ephemeral replies):
  <https://discord.com/developers/docs/interactions/receiving-and-responding>
* Gateway intents (what privileged intents are):
  <https://discord.com/developers/docs/topics/gateway>

Steps (label: **not executed by this project** — these are live portal actions
only you can perform):

1. **Create the application** at
   <https://discord.com/developers/applications> and give it a name.
2. **Bot page** → *Reset Token* → copy the token **once** (Discord shows it
   only at generation; you must reset to get another). Store it as a secret,
   never in chat, argv, shell history or a repo file.
3. **Privileged intents: leave every toggle OFF.** This bot connects with
   `Intents.none()` — slash commands need no gateway intents, and the bot
   never reads message content or member lists. Discord closes the Gateway
   connection (close code 4014) if a bot passes a privileged intent that
   wasn't enabled in the portal, so toggling them on is both unnecessary and
   the wrong direction.
4. **Installation page:** check **Guild Install**, uncheck **User Install**,
   and set the separate **Install Link** dropdown to **None**. Save that
   page **before** changing Public Bot. A user-context (DM) install is not
   supported: interactions without guild membership are denied.
5. **Bot page:** turn **Public Bot OFF** and leave **Requires OAuth2 Code
   Grant OFF**; save the changes. Public Bot controls who can **install**
   the bot, not which players may use `/wake`. A private bot can still be
   installed by its application owner, and allowed server members can use
   it afterwards (§6). This adapter does not implement the OAuth2 code-grant
   callback flow.
6. **OAuth2 → URL Generator:** select only these two **Scopes**:
   **`bot`** and **`applications.commands`**. When the **Bot Permissions**
   section appears, leave **every checkbox empty** (`permissions=0`). Do
   **not** select `applications.commands.permissions.update`, Administrator,
   Send Messages, or Read Message History. Scopes and permissions are
   different controls: the scopes install the bot and its command capability;
   the empty permission bitfield grants no ordinary bot channel permissions.
   Discord's OAuth2 page notes `applications.commands` is included by default
   with `bot`; selecting both explicitly makes the intended invitation clear.
   This adapter only ever answers slash-command
   interactions: an initial `interaction.response.send_message` /
   `interaction.response.defer`, or an ephemeral
   `interaction.followup.send` after deferral (`sbin/palwarden-discord-bot`
   is the only place discord.py is used). Discord's docs state
   "interactions—both receiving and responding—are webhooks under the
   hood" (receiving-and-responding page above): those replies are
   delivered via the interaction's webhook token, not as ordinary channel
   messages sent under the bot's channel permissions, so no channel
   permission is required for them. The application-commands page likewise
   treats a permission bitfield as unnecessary for slash-command use ("you
   don't need to add the bot scope or a permission bitfield to the URL"
   when no bot user is required); this app adds `bot` only to have a
   Gateway bot user, not for channel permissions. Discord's quick-start
   ticks **Send Messages**, but explicitly as an example ("for now, I'll
   just select Send Messages"), not as a minimum requirement. Note the
   bot's permission bitfield is **not** player access policy: whether a
   member can run `/wake` is governed by the guild's channel and command
   permissions plus this bot's own role allowlist (§6) — a zero bitfield
   neither grants nor denies members slash-command access.
7. **Invite it yourself into exactly one server (guild).** Open the
   **Generated URL** while signed into the **application-owner account**,
   select the intended server, and authorize installation. You must also
   have permission to add an app to that server. Palwarden deployment does
   not perform this owner authorization for you. Alternatively, build the
   same invitation explicitly and pin the target:
   `https://discord.com/oauth2/authorize?client_id=<APP_ID>&scope=bot%20applications.commands&permissions=0&guild_id=<GUILD_ID>&disable_guild_select=true`
   Replace `<APP_ID>` with the **Application ID** from General Information
   (not the bot token), and `<GUILD_ID>` with the target **Server ID**.
   (`permissions=0` requests no channel permissions, matching step 6 —
   specifying `scope` overrides the portal's Default Install Settings, so
   a hand-built URL must state the bitfield explicitly; `guild_id`
   pre-selects the guild and `disable_guild_select=true` stops the
   installer choosing another one — see the OAuth2 page above). The bot
   is configured for one guild; anything else fails closed at the daemon
   (`403 forbidden_guild`) and at the bot (`wrong_guild` denial).
8. **Collect the non-secret IDs you need** (enable *Developer Mode* in Discord's
   user settings, then right-click → *Copy Server ID* / *Copy Role ID*):
   * `PALWARDEN_WAKE_GUILD_ID` — the one guild's decimal snowflake.
   * `DISCORD_ALLOWED_ROLE_IDS` — only if you restrict to selected roles (§6).

### Private-bot portal troubleshooting

* **“Private application cannot have a default authorization link”** means
  **Installation → Install Link** is still set to a link option, or that
  page's change has not been saved. Set it to **None**, save, then return to
  **Bot** and disable Public Bot. Clearing **Permissions** is not the same
  setting and does not fix this error.
* **Default Install Settings / Permissions disappeared after choosing None:**
  this is expected portal behavior. Keep **Guild Install** enabled and
  **Install Link: None**. The manual OAuth2 invitation supplies the scopes
  and `permissions=0` explicitly; do not re-enable a provided link or Public
  Bot merely to make those fields reappear.
* **Bot is offline / `/wake` is missing after inviting:** finish the separate
  deployment and registration steps above. Portal configuration alone does
  not run the bot or register commands.

Command registration is **not** part of this: it is an explicit operator CLI
step after the stack is up (§8). Nothing registers or syncs commands at
startup or reconnect.

## 5. Deploy the optional sidecar

Discord wake and the UDP knock listener are mutually exclusive. Enabling
Discord wake keeps the UDP listener off, even if the saved `KNOCK_ENABLED`
setting is `true`. The saved setting is not overwritten, so removing the
overlay restores the saved UDP preference. This does not change Palworld's
game port or the local one-shot wake command.

**Existing deployments: stop and reconcile your current configuration first.**
The example below is a baseline, not a replacement for an existing deployment's
Compose file set, project name or overrides. Do not overwrite an existing
`.env`, omit an existing `compose.override.yaml`, or recreate the main
container without planning the game-service interruption. Creating and inviting
the Discord application (§4) can be completed before this deployment step.

If you currently access the WebUI directly on port `8088`, preserve that
operator access deliberately. A separate bot bridge alone does **not** prove
that a host-published WebUI is unreachable from the bot. Choose and record the
deployment boundary before activation (§10): retain the stronger loopback-only
publication, or explicitly accept **authenticated reachability** for an existing
LAN-published WebUI. The latter keeps the bot unprivileged and the wake-only
socket/credential split, but accepts that a compromised bot could contact the
WebUI and attempt authentication attacks or exploit a service vulnerability.
It does not authorize disabling authentication, sharing administrator secrets,
publishing REST, or calling reachability an isolation pass. Do not silently
change the panel binding and lock operators out. Neither choice requires a new
host systemd unit, temporary-root bot bootstrap, or network-policy sidecar.

What the overlay (`docker/compose.discord.yaml`) changes:

* **main (`palwarden`) service:** sets `PALWARDEN_WAKE_ENABLED=true` and the
  socket/state/credential paths, mounts `palwarden-wake-socket` read-write
  and `palwarden-wake-secret` at `/run/secrets` **read-only**. The main
  container receives the **wake secret only — never the Discord token**.
* **`wake-bot` sidecar:** separate image published to GHCR, also buildable from
  `docker/discord-bot/Dockerfile`
  (hash-pinned `discord.py==2.7.1` and transitive wheels; base image digest
  pinned). Runs as `10001:10001`, `read_only: true`, `cap_drop: [ALL]`,
  `no-new-privileges`, a bounded `/tmp` tmpfs, on the bot-only `wake-egress`
  bridge. It has **no `ports:`** (outbound-only) and deliberately **no
  `env_file:`** — only the named non-secret values below cross over, so
  main's `.env` (which contains admin secrets) never enters the bot.
* **new volumes:** `palwarden-wake-socket` (socket + daemon lock only),
  `palwarden-wake-secret` (main's copy of the wake secret),
  `palwarden-bot-secret` (bot's copies of wake secret + Discord token).
* **startup order:** the main entrypoint validates the wake configuration
  (embedded mode, socket directory `steam:wake-connect 0750`, credential
  file present) **before** enabling the `wake-api` s6 service; a bad setup
  refuses to enable wake rather than half-starting it. The bot connects to
  Discord with bounded backoff and to the socket lazily; it never wakes the
  server as a side effect of connecting or reconnecting.

### Pull-only setup from the quick start

Use Linux `amd64` and Docker Compose v2.26.1 or newer. This installs
`ghcr.io/rumenblack84/palwarden:1.0.0` and
`ghcr.io/rumenblack84/palwarden-discord-bot:1.0.0`. Keep both images on the
**same published version**. The bot package does not have a `latest` tag.

1. In your [embedded quick-start](../README.md#quick-start-host-a-server)
   directory (with `compose.yaml` and `.env`), download
   [`compose.discord.yaml`](../docker/compose.discord.yaml) and
   [`compose.discord.release.yaml`](../docker/compose.discord.release.yaml).
   Use the files linked here from the current docs: the release overlay was
   added after the `v1.0.0` source tag, so it is not in that tag's archive.
   The first overlay enables wake; the last removes the inherited bot build
   and pins both images to the same version. Use the **quick-start** base for
   this three-file recipe, not the checkout's source-build `docker/compose.yaml`.
   For an existing deployment, keep the **same Compose project name** and
   existing files and overrides. Do not replace an existing stack with
   the quick start. Enabling wake recreates the main container; schedule
   a maintenance window. Review the management-network boundary in §10
   before activation.
2. Create and invite the Discord application (§4). In `.env`, set
   `PALWARDEN_VERSION=1.0.0` (no leading `v`). Set `PALWARDEN_WAKE_GUILD_ID`
   and any access roles from §6. Do not
   put either bot secret in `.env`.
3. In Bash, keep the same project name and file order for every command:

   ```bash
   project=palwarden  # replace with the existing project name if already installed
   pw_compose() {
     docker compose -p "$project" -f compose.yaml -f compose.discord.yaml \
       -f compose.discord.release.yaml "$@"
   }
   pw_compose pull
   ```

   Stop if either image fails to pull. In the maintenance window, run
   `pw_compose up --no-start --no-build --pull never` to prepare both services and
   their volumes without starting the new containers. This can stop and
   replace the previous main container. Use the one-time stdin seeding
   recipe in §7 with this same project name to provision both secret
   volumes. Do not reseed existing secrets unless intentionally rotating
   them.
4. After provisioning the secrets, and in the maintenance window:

   ```bash
   pw_compose up -d --no-build --pull never
   ```

   Follow §8 to register `/wake` and smoke-test using the same `pw_compose`
   function. To upgrade, back up the
   world, change `PALWARDEN_VERSION` to a version available for both
   images, then repeat `pull` and `up -d --no-build --pull never` during maintenance.
   Do not use `down -v`.

### Build from a source checkout (development)

For local development, use the repository's source-build stack instead.
From the repository root, `cd docker`, create `.env` from `.env.example`
if needed, and set the guild and access options in §6. Use the same
project name, ordered files and profile for all later commands:

```bash
project=palwarden  # use the existing project name for an existing stack
pw_compose() {
  docker compose -p "$project" --profile embedded -f compose.yaml \
    -f compose.discord.yaml "$@"
}
pw_compose up --no-start --build
# Provision the two secret volumes once (§7), then:
pw_compose up -d --no-build
```

On an existing deployment, the preparation command can stop and replace
the main container; run it in the maintenance window too. Follow §8 for
registration and smoke checks. The release overlay is not used for this path.

## 6. Non-secret configuration

Copy what you need into `.env` alongside your base Compose file (`docker/.env`
for a source checkout). Names, defaults and validation below
are exactly what `docker/compose.discord.yaml`, `sbin/palwarden-waked` and
`lib/palwarden_discord.py` implement — an enabled component with any missing
or invalid value **refuses to start** (fixed code only, never values).

| Variable | Default | Valid | Meaning |
|---|---|---|---|
| `PALWARDEN_WAKE_GUILD_ID` | *(required when enabled)* | decimal, 1–25 digits | the one guild; daemon and bot must agree |
| `PALWARDEN_WAKE_BOT_ID` | `discord` | `[A-Za-z0-9._-]{1,64}` | label for this bot's admission/quota records |
| `PALWARDEN_WAKE_PLAYER_WINDOW_S` | `60` | 1–3600 | per-player rate window |
| `PALWARDEN_WAKE_BOT_WINDOW_S` | `60` | 1–3600 | per-bot (aggregate) rate window |
| `PALWARDEN_WAKE_BOT_MAX_REQUESTS` | `5` | 1–100 | per-bot requests per bot window |
| `DISCORD_ACCESS_MODE` | `guild_members` | `guild_members` \| `selected_roles` | who may run `/wake` |
| `DISCORD_ALLOWED_ROLE_IDS` | *(empty)* | comma-separated decimal role IDs, no zero padding | required in `selected_roles` mode |
| `DISCORD_SERVER_LABEL` | `the server` | printable ≤ 80 chars, no `@`, no `<` | bounded label in player replies |

Daemon-side paths (set by the overlay; override only with care):
`PALWARDEN_WAKE_SOCKET=/run/palwarden-wake/wake.sock`,
`PALWARDEN_WAKE_STATE_DIR=/var/lib/palworld/wake` (on the persistent
`palwarden-state` volume — receipts and quotas survive service restarts and
container recreation), `PALWARDEN_WAKE_CREDENTIAL_FILE=/run/secrets/palwarden_wake`,
`DISCORD_BOT_TOKEN_FILE=/run/secrets/discord_bot`.

### Example A — everyone in the guild may wake (default)

```dotenv
# docker/.env
PALWARDEN_WAKE_GUILD_ID=123456789012345678
DISCORD_ACCESS_MODE=guild_members
DISCORD_SERVER_LABEL=our Palworld server
```

### Example B — only members of specific roles

```dotenv
# docker/.env
PALWARDEN_WAKE_GUILD_ID=123456789012345678
DISCORD_ACCESS_MODE=selected_roles
DISCORD_ALLOWED_ROLE_IDS=222222222222222222,333333333333333333
```

Membership in **any** listed role grants access. There is **no implicit
administrator bypass** — server admins must hold an allowed role too, because
the policy checks the verified interaction payload's role IDs and never uses
the Administrator permission to allow. And there is **no silent fallback**:

* `selected_roles` with an empty/missing/invalid `DISCORD_ALLOWED_ROLE_IDS`
  → the bot **refuses to start** (`config_invalid`); it never falls back to
  guild-wide access.
* `guild_members` **with** a non-empty `DISCORD_ALLOWED_ROLE_IDS` is an
  ambiguous configuration and also refuses to start.
* Deleted or unmatched roles grant nothing.

## 7. Secrets: provisioning the two credential files

### Safe token handoff — never paste it into chat

The **Server ID**, **Application ID** and selected **Role IDs** are non-secret
configuration. The **bot token** is a credential; do not send it in a chat,
ordinary question form, screenshot, issue, shell command or repository file.
An ordinary chat prompt is not a secure secret-entry field. Use your password
manager or a hidden prompt in your own terminal; disable shell tracing when
handling secret values.

For an operator-assisted deployment, you may instead stage the token in a
private file **outside the checkout and build context** on the deployment or
automation host, then share only the **host and absolute file path**:

* Private directory: owned by the staging user, mode **0700**.
* Token file: regular, not symlinked, owned by that user, mode **0600**.
  **0700 is for the directory; a token file needs no execute bit.**
* Contents: only the token, optionally followed by one newline—not a
  `TOKEN=...` assignment or a quoted value. Enter it in an editor or hidden
  prompt, not as a literal shell argument.
* Deployment tooling must stream it directly to the intended secret storage,
  without displaying it, sending it to a model, exporting it into the bot's
  environment, or capturing it in logs. Verify metadata and authenticated
  operation rather than printing the file to confirm it exists.
* This staging file is **plaintext protected by permissions, not encryption**;
  its owner and host root can read it. Arrange removal after successful
  provisioning, with the owner's approval. A host staging file is not the
  final container mount: the deployed copies still need the owners below.

### Deployed secret files

Two distinct secrets, both delivered as **files** (never env values, never
argv):

* **Wake secret** — exactly **64 lowercase hex characters** (32 random
  bytes). Generate: `head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'`.
* **Discord bot token** — the opaque token from the portal (§4).

Both readers require: regular file, no symlink, owner = root **or** the
reading user, and **no group/other bits (0600)** — anything else is refused
with a fixed code. The daemon reads as `steam` (uid 1000); the bot runs as
uid 10001, and Compose file-secret uid remapping is *not* relied on, so each
side gets an **owner-specific copy** of the same wake secret:

| Volume (mounted at `/run/secrets`) | File | Owner | Content |
|---|---|---|---|
| `palwarden-wake-secret` (main) | `palwarden_wake` | `1000:1000` 0600 | wake secret only |
| `palwarden-bot-secret` (bot) | `palwarden_wake` | `10001:10001` 0600 | same wake secret |
| `palwarden-bot-secret` (bot) | `discord_bot` | `10001:10001` 0600 | Discord bot token |

After the `up --no-start` step in §5, use this one-time seeding recipe in
Bash with the **same `$project`**. It uses a disposable Python helper (Docker
may pull `python:3.13-slim`); the helper has no network access. Use a private
terminal with shell tracing off. Enter values at the hidden prompts, not in
commands, files in the repo, or chat:

```bash
docker volume inspect "${project}_palwarden-wake-secret" "${project}_palwarden-bot-secret" >/dev/null &&
read -rsp 'Wake secret (64 lowercase hex characters): ' WAKE_SECRET && printf '\n' &&
read -rsp 'Discord bot token: ' DISCORD_TOKEN && printf '\n' &&
printf '%s\n%s\n' "$WAKE_SECRET" "$DISCORD_TOKEN" | docker run -i --rm --network none \
  -v "${project}_palwarden-wake-secret:/m1" -v "${project}_palwarden-bot-secret:/m2" \
  python:3.13-slim python3 -c 'import os,sys
import re
wake, token = sys.stdin.read().splitlines()
if not re.fullmatch(r"[0-9a-f]{64}", wake) or not token or any(c.isspace() for c in token):
    sys.exit("Invalid input; no secrets written")
os.umask(0o077)
def put(p, v, u, g):
    fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as f:
        os.fchmod(f.fileno(), 0o600)
        os.fchown(f.fileno(), u, g)
        f.write(v + "\n")
put("/m1/palwarden_wake", wake, 1000, 1000)
put("/m2/palwarden_wake", wake, 10001, 10001)
put("/m2/discord_bot", token, 10001, 10001)' && printf 'Secret files provisioned.\n'
unset WAKE_SECRET DISCORD_TOKEN
```

Do not start the stack unless the helper reports `Secret files provisioned.`
If you override the Compose volume names, use their effective names instead
of the project-prefixed defaults above. This recipe replaces existing secret
files; do not run it again except for intentional rotation (§11).

Rules that keep this safe:

* Never put either secret in a command line, shell history, chat message,
  issue, log, or a committed file. The bot's added `.env` settings hold
  **names and IDs only**; its deployed secret values live in the seeded
  volumes, with any temporary staging file handled as described above.
* Never mount host root, your home directory, or the Docker socket into the
  bot; never `chmod`/`chown` trees you don't own; the seeding above touches
  only the two named volumes.
* The main container must **never** receive the Discord token; the bot must
  **never** receive main's `env_file`. The overlay enforces this split.

## 8. Register the command, then smoke-test

Registration is an explicit operator action, run once after the stack is up.
It contacts Discord live. Use the `pw_compose` function from your §5 path:

```bash
pw_compose ps
pw_compose exec wake-bot palwarden-discord-bot register
```

`register` performs a **targeted single-command upsert**: it creates/updates
**only** the `/wake` slash command in the one configured guild. It never uses
the bulk overwrite, so other commands of the same application (slash, user or
message, even one named "wake" of a different type), other guilds, and global
commands are untouched. `deregister` deletes exactly that one command (a
missing command is a harmless no-op). The CLI is
`palwarden-discord-bot [run|register|deregister]` — `run` is the container
default and never registers anything; there are no other flags (`--help`
shows only `-h`).

Deployment smoke checks (steps 2–3 use live Discord):

1. `pw_compose ps` — both
   `palwarden` and `wake-bot` running; `pw_compose logs wake-bot`
   shows no config-refusal code.
2. With the game **running**, run `/wake` in the guild → private reply
   "*ℹ️ <label> is already running.*"
3. After an idle or graceful manual **game-service** stop and once cooldown
   has cleared, `/wake` → "*✅ <label> is up and ready to play.*" (or one of
   the outcomes in §9). Leave both containers running; `docker compose stop`
   is not a game-service stop for this test.

## 9. What players see, and what each state means

Every reply is **ephemeral** (visible only to the player who ran `/wake`),
with mentions disabled, drawn from a fixed set of strings. Replies never
contain addresses, join details, passwords, player lists, logs, paths, job
IDs, or another player's identity. The only free text is your own bounded
`DISCORD_SERVER_LABEL`.

The bot defers privately within Discord's 3-second window, submits **once**,
then polls the returned receipt every 2s for up to 300s. States, exactly as
the implementation produces them:

| State | Player sees (fixed text) | Truth |
|---|---|---|
| denied | "⛔ You're not allowed to wake <label>." | policy denial (DM, wrong guild, missing member data, role denied) — zero requests made |
| accepted / joined | (deferred, then the eventual outcome) | your request was admitted, **or** you joined the bot's one outstanding wake — accepted ≠ started |
| processing / starting | (still deferred) | worker queued/running; `starting` only after a confirmed startup observation |
| ready | "✅ <label> is up and ready to play." | readiness verified from **this** wake |
| already_running | "ℹ️ <label> is already running." | service was up; not proof of REST health |
| started_unverified | "⚠️ <label> was started, but readiness could not be verified." | start happened, readiness unknown |
| cooldown | "⏳ A wake was just attempted; try again in Ns." | global cooldown (`KNOCK_COOLDOWN`, default 600s) or quota; N is the real retry-after |
| refused | "⛔ The wake request was refused (server busy or unavailable right now)." | lifecycle refusal (maintenance, busy, unsafe state…) |
| failed | "⛔ The wake attempt failed. An operator may need to check." | start definitively failed |
| unknown | "❓ The wake outcome is unknown — no automatic retry was made. An operator may need to check before trying again." | outcome genuinely uncertain — see §12 |

Rules that hold across reconnects and shutdowns:

* **A lost response, a bot restart, or a Discord delivery failure never
  triggers a replacement wake.** The bot retries transport only for a fast
  connect failure with the *identical* interaction key; after that, nothing.
* **An accepted job is never cancelled** by the player walking away, the bot
  reconnecting, or Ctrl-C. An already-accepted wake may still finish
  server-side — that is uncertainty, not rollback.
* **Quotas are not reset** by restarts or recreation; they live in the
  daemon's SQLite store on the persistent state volume.
* Every distinct valid `/wake` reserves one quota slot — **including one that
  joins an outstanding wake**. Identical delivery replays and receipt polls
  reserve none. Limits: 1 per player per `PALWARDEN_WAKE_PLAYER_WINDOW_S`
  (60s), up to `PALWARDEN_WAKE_BOT_MAX_REQUESTS` (5) per bot per
  `PALWARDEN_WAKE_BOT_WINDOW_S` (60s), and only **one outstanding
  bot-admitted wake** at a time. The global `KNOCK_COOLDOWN` (600s default,
  shared with the UDP knock and panel wake) is stamped *before* a start
  attempt and remains the hard abuse boundary.
* A **manual stop keeps the server wake-eligible** (any confirmed
  stopped/wanted-down service may be woken). Maintenance, an unsafe/unknown
  lifecycle state, or a queued disruptive job always win — those requests
  are refused, never queued for later.
* Interaction freshness is enforced from the Discord snowflake itself: older
  than 300s or more than 30s in the future → refused (`stale_interaction` /
  `future_interaction`). Receipts and idempotency records are retained 24h
  (bounded to 10000 entries; under pressure new admissions are refused,
  protections are never evicted).

## 10. Trust boundaries and limits — read before relying on this

* **The daemon trusts the bot.** The bot asserts the player's identity from
  Discord's verified interaction payload; the daemon checks the configured
  guild and the scoped bearer, not the player. A **compromised bot can lie
  about user IDs** and burn per-player quota; the aggregate quota and the
  global cooldown remain the hard boundary. There is no independent player
  authentication at the endpoint — this is documented residual risk, by
  design.
* **Same-UID exposure inside the main container.** The wake secret is
  readable by `steam` (uid 1000) — the same account the game process runs
  as. A compromised game process in the main container could read it and
  submit wakes itself. The declared boundary protects against compromise of
  the **sidecar**, not of the trusted main container.
* **What the sidecar cannot do**: read main's env, state, ops or job
  volumes; replace the socket (read-only mount); receive admin credentials;
  publish ports. Network-wise, the negative tests (probes from the actual
  bot context, §14) prove: no route to main's private addresses (panel and
  REST unreachable there), the loopback-bound panel and unpublished REST
  stay refused via the host gateway, and TCP to the game port via the
  gateway is refused. They do **not** prove destination filtering:
  `wake-egress` is a plain NAT bridge (an `internal: true` network would
  break the required Discord egress), so Docker does not restrict the
  bot's outbound destinations, and the published game port's UDP may be
  reachable from the bot via the host address subject to host firewall
  policy, as for any NAT'd container — it was not tested. What
  configuration enforces: no shared network/PID namespace with main and a
  socket-only control path — the bot's software contacts only Discord and
  the Unix socket. The measured host-gateway refusals apply to the shipped
  base compose: panel bound to `127.0.0.1`, REST API unpublished. They do
  **not** qualify a custom LAN/wildcard panel binding or a reverse proxy.
  Never publish the REST API or attach the bot to main's network. For an
  existing direct-LAN WebUI, the operator may explicitly choose authenticated
  reachability (§5): management TCP reachability is then an accepted residual
  risk, NOT a failed credential boundary or a claimed network-isolation pass.
  Keep independent WebUI/REST administrator credentials out of the bot, verify
  that the wake bearer cannot authenticate there, retain WebUI authentication
  and mutation protections, and keep the socket restricted to wake/receipt
  operations. A compromised bot can exercise its wake capability without the
  Discord adapter's role checks; server-side quotas and maintenance/lifecycle
  fences remain required. Basic authentication prevents ordinary unauthorized
  access but is not proof of endpoint unreachability or vulnerability immunity.
  A separate Docker network-policy container is recorded as optional future
  hardening in [the backlog, item 12](backlog.md), not a current dependency.
* **No protection against host or Docker-root compromise.** Anything running
  as root on the host or in the Docker engine can read the volumes and the
  socket. This feature adds **no** general-purpose management surface: the
  socket serves exactly `POST /api/wake` and `GET /api/wake/<receipt>` and
  nothing else, and the panel's Basic-auth/CSRF boundary is unchanged.

## 11. Rotation, revocation, disable, rollback

**Rotate the wake secret** (both sides must change together): generate a new
64-hex secret, rewrite **both** owner-pinned copies (§7 recipe), then restart
the bot and the wake daemon together:
`pw_compose restart wake-bot` and
`pw_compose exec -u root palwarden s6-svc -r /run/service/wake-api`
(`-r` restarts a service that is **up**: it sends the kill signal (SIGTERM by
default) and s6-supervise starts the daemon again, so it re-reads the
credential file). Two limits: `-r` has no effect if the service is down, so
if you disabled it with `s6-svc -d` below, bringing it back is a deliberate
`s6-svc -u /run/service/wake-api`; and `s6-svc` exits once the request is
delivered, not when the daemon is serving again — confirm with
`s6-svstat /run/service/wake-api`. There is no dual-key grace window —
during the swap, requests with the old secret are simply refused (401),
which is safe.

**Rotate/revoke the Discord token:** reset it in the portal (§4), rewrite
`discord_bot` in the bot secret volume, restart `wake-bot`. To revoke the
feature entirely, also `deregister` (§8) so `/wake` disappears from the
guild.

**Disable just the bot** (keeps everything else running, no game restart):

```bash
pw_compose stop wake-bot
```

The daemon keeps serving the socket but has no client; admission state,
receipts and quotas are untouched.

**Disable the wake daemon too** (operator decision, inside the running main
container — a root action, and note the daemon **re-enables on the next
container start** until the overlay/env is removed):

```bash
pw_compose exec -u root palwarden s6-svc -d /run/service/wake-api
```

**Full disable / rollback** is a planned change: while the sidecar is still
running, deregister `/wake` if you are retiring the feature; then stop it and
remove only its stopped container with `pw_compose rm -f wake-bot` (no `-v`).
Drop both Discord overlays for the pull-only path, or `compose.discord.yaml`
for the source-build path, and remove the wake settings from `.env`. Keep
the same project and other overrides. For a pull install, pin the base
service to the main image version you intend to keep before dropping the
release overlay; otherwise the quick start falls back to `latest`. Recreate
the main container in a maintenance window. ⚠️ **Recreating the main service
restarts the game** (SIGINT save, then start) — that is real maintenance, not
a background recipe; schedule it like one. To take the feature off the books
without a game restart, use the two stop steps above for the duration, then
recreate at the next window.

**Never** run `docker compose down -v` as a disable or rollback step: it
deletes the world saves, backups, ops state, receipts and quota history
along with everything else. Disabling this feature never requires touching
the `palworld-saved`, `palwarden-state`, `palwarden-ops`, backup or
receipt/quota volumes.

**Downgrade is not transparent.** Wake jobs carry a version-2 fence
(boot-id + monotonic-clock freshness). An older image's job worker may ignore
those fields, and the current code **refuses** legacy/partial fences rather
than re-deadlining them. So: do **not** roll the image back while wake jobs
are queued or outstanding. Disable admission first (§11 stops above), let
outstanding jobs drain to terminal states, inspect the store (§12), and only
then change images. Never strip fence fields, rewrite a v2 job as v1, or
regenerate deadlines to "fix" a stuck queue — those fences are what stop a
stale wake from starting the server after a reboot or clock change.

## 12. Offline recovery runbook (operator, root, in-container)

Applies when a receipt sits at `unknown` (or a reserved/submitted intent
never resolved): the outcome is uncertain — a start may or may not have
happened — and the outstanding slot stays held **on purpose** until evidence
or an operator reconciles it.

1. **Do not send another `/wake`.** Uncertain delivery never justifies a
   replacement wake; the outstanding slot blocks one anyway until resolved.
2. **Inspect, read-only.** The store is
   `/var/lib/palworld/wake/receipts.sqlite3` (mode 0600, service-owned).
   From the main container as root:

   ```bash
   pw_compose exec -u root palwarden python3 -c 'import sqlite3
   con = sqlite3.connect("file:/var/lib/palworld/wake/receipts.sqlite3?mode=ro", uri=True)
   for r in con.execute("SELECT receipt, phase, outstanding, created_epoch FROM wake_intents ORDER BY created_epoch DESC LIMIT 20"):
       print(r)'
   ```

   Read-only inspection only. **Never edit the DB by hand** — no phase
   edits, no quota deletes, no receipt pruning.
3. **Check the server itself** (`palworld-status`, the panel, `s6-svstat`)
   to learn what actually happened.
4. **Retire the receipt — only when it is genuinely dead.**
   `palwarden-waked retire --receipt <32-hex-id> --confirm` is a **root-only,
   offline operator command** (never a socket, panel or bot capability). It
   checks, in this order, and refuses honestly otherwise:
   root → takes the lifecycle lock (refuses if busy) → lifecycle state is
   `idle` → the game service is confirmed **stopped/wanted-down** → drops to
   the service account → re-checks under the store mutex that the receipt is
   still `unknown`, its immutable job/fence identity is unchanged, and the
   original freshness window has elapsed (or the boot changed). On success
   it frees **only** the outstanding slot and
   records `unknown`/`operator_reconciled`. It never publishes or deletes a
   job, starts or stops the game, clears maintenance, or resets quota or
   history. Exit codes: `0` retired; `64` usage; `75` lifecycle busy or
   store unavailable; `73` with a fixed reason (`not_root`,
   `lifecycle_not_idle`, `service_not_stopped`, `unknown_receipt`,
   `not_unknown_intent`, `window_not_elapsed`, `clocks_unavailable`, …).
   If the service is running, retire **refuses** — the wake evidently did
   something, and that is not a retirement case.
5. **Clock anomalies are separate operator decisions.** A wall-clock
   rollback makes the daemon answer new admissions with `503 clock_rollback`
   until real time catches up; a host reboot quarantines new admissions for
   one rate window (`boot_quarantine`, with `Retry-After`). Correcting the
   host clock, restarting services, or acknowledging maintenance are each
   **separate, explicitly authorized operations** — the system never does
   them automatically, and no agent should "repair" them silently.

Expired-but-not-retired receipts simply stay `unknown`; the 24h retention
never prunes outstanding or uncertain intents. Stale jobs from before a
rollback cannot execute late: execution-time fences (boot id + monotonic
clock) refuse them regardless of wall-clock edits.

## 13. Troubleshooting (offline)

| Symptom | Cause / fix |
|---|---|
| bot tries to build, or Compose cannot parse `!reset` | use the quick-start base, then the two Discord overlays in §5 order, with Compose v2.26.1 or newer |
| GHCR reports `manifest unknown` for the bot | use an exact version available for both images (such as `1.0.0`); the bot has no `latest` tag |
| entrypoint logs `PALWARDEN_WAKE_ENABLED=true requires PALWARDEN_MODE=embedded` | external mode + wake enabled is refused by design; run embedded or disable |
| entrypoint refuses: socket dir must be `steam:wake-connect 0750` | fresh `palwarden-wake-socket` volume must inherit the image path's ownership; don't `chown -R` it, recreate the *volume* only if it was never seeded |
| bot exits with `configuration refused (config_invalid)` | a §6 name is missing/invalid (e.g. `selected_roles` without role IDs) |
| bot exits with `credential_unusable` / `token_unusable` | secret file missing, wrong owner, group/other bits set, symlinked, or wrong shape (§7) |
| every `/wake` denied | wrong guild installed, or `selected_roles` and the player lacks an allowed role |
| `wake-api` idling with "PALWARDEN_WAKE_ENABLED is not enabled; idling without a listener." | overlay not included on this container's start — expected when the feature is off |
| `/wake` replies "unreachable" | daemon not running or socket volume not shared; check `pw_compose ps` and `pw_compose logs palwarden` |

## 14. Verification status and limits

### Published 1.0.0 images

The [bot backfill](https://github.com/RumenBlack84/palwarden/actions/runs/50716861531/attempts/2)
built the `linux/amd64` bot from the existing `v1.0.0` source tag. Neither
the main image nor the Git tag was changed. Both images are publicly pullable.
The checkout-free Compose check verifies the merged configuration uses the
same version for both images and contains no build directives.

**Live operator verification:** The project maintainer confirmed that `/wake`
was registered with Discord and successfully started a real Palworld server
in his own deployment. That live test is separate from the GHCR pull and
Compose checks. A clean pull-to-wake run of the published pair is not
recorded here.
Run §8 on your own deployment to verify your guild and server configuration.

### Historical pre-release verification checkpoint

The latest executable candidate, **before these documentation-only onboarding
clarifications**, completed the canonical `./tests/run.sh --integration`
run with exit **0** and **62 suite files** (57 unit, 5 Docker integration),
ending `ALL SUITES PASSED`. All 285 public source inputs in that run's
manifest were unchanged at its postflight. The run still explicitly excluded
root-only acknowledgement/ownership cases, the optional jsdom panel tier,
and live-game tests; these exclusions are **not passes**.

The separate **A8 synthetic Docker sidecar qualification passed all 32
required rows and was independently accepted**, including initial/recreated
socket access, management-route negative probes, receipt replay, quota
persistence and owned-resource cleanup. Its tested publication/topology is
not proof of isolation for a different production host or panel binding (§10).

**Limits of this historical checkpoint:** Independent review of the final
teardown-test absence-classifier delta was interrupted without a verdict.
That automated run did not cover live Discord or a real-game wake; the
maintainer's separate live verification is recorded above. No token or
guild-specific private configuration is included in this guide.

### Historical verification ledger

The checkpoints below preserve earlier failures, evidence limits and review
scope. References to an unexecuted gate describe **that historical stage**,
not a reversal of the current results above. Counts overlap across runs and
must not be added into a unique coverage total.

* **Historical baseline, pre-final-repair:** the cited second full-suite
  attempt on the earlier candidate covered 55 suites (50 unit + 5 integration),
  4324 assertions passed / 1 failed combined (unit 3921/1, integration
  403/0; inner and outer rc 1), with one known inherited failure in an
  unrelated restore permission-wording test; all 5 Docker integration
  suites passed, including the negative network probes referenced in §10).
  Those are repository-wide assertion counts for that earlier code state,
  **not** a combined run of the current candidate: four focused
  review-repair segments changed source and test fixtures afterwards — as
  did the RC1–RC4 recheck segments below — and the full combined suite had
  **not yet** been rerun at that checkpoint. The current combined result is
  recorded above.
* **Earlier repair-segment focused evidence (host/stub, on the then-current
  repaired bytes):** each repair segment was checked with focused suites and
  independently reviewed — the wake socket/handler suite (42/0) and the
  admission-store suite (53/0, later re-run as 60/0 after the store changed
  again), the fence/fixture unit suite (70/0), and the integration isolation
  and teardown caller-boundary suites (260/0 and 32/0, rc 0). All ran against
  **fake** game/REST/Discord stand-ins on the host; the real-Docker
  controls inside the isolation/teardown suites were skipped, and the
  changed integration fixture shells were **not** executed under real
  Docker on the repaired bytes. These are **earlier repaired-candidate
  evidence**: they predate the RC1–RC4 recheck below, do not cover the
  latest candidate, and are not a post-recheck combined pass.
* **Earlier recheck focused evidence (RC1–RC4, host/stub; each segment
  independently accepted and separately labelled — the counts overlap and
  are NOT additive):**
  * RC1: native staged run of the corrected-layout suite — intended RED
    2/6, then GREEN 8/0 on the pinned fixture/product bytes. The promoted
    public test copy is byte-identical, but the public default path was
    **not** rerun. Not proof of portable POSIX, byte-cap/flood coverage,
    individual handler joins, or production behavior.
  * RC2: actual public timeout-regression run 59/0 (after RED 53/6) — the
    real producer → machine adapter → persisted job/receipt path exercised
    with synthetic supervisor/game/notify/state, including the truthful
    `unknown` outcome when a supervisor start is uncertain. No claim that
    hosts with shadowing installed helpers pass.
  * RC3: actual public regression 172/0 across 48 cases (after RED 166/6)
    — parser → service enable-guard coverage with recorders. No real s6,
    privilege, or container-boot execution.
  * RC4: actual public F04-only wrapper run 52/0 (after RED 32/20) with
    real caller assertions/control flow. A scratch mutation run (36 pass /
    16 fail) removes the three caller-owned abort sequences together to prove
    the oracle detects that failure class — those 16 failures are intended
    sensitivity evidence,
    **not** 16 product defects. Not a full isolation unit run, a current
    Docker/port test, or per-site mutation coverage.
* **Teardown setup safety recheck (host/stub, earlier stage):** the
  new ordinary public test `tests/unit/test_teardown_setup_safety.sh` ran
  once against the actual public default teardown source: 244/0 across 32
  cases (owned-positive child 0; all 31 refusal/fault cases 1 exactly as
  expected; no missing, timeout or signal statuses; no stub violations),
  with foreign token/marker data preserved in the collision case and both
  idempotent-create adoption cases. The source-bound RED on the original
  source (144/100) had reproduced foreign marker overwrites in those cases;
  one append-fault RED child ended in a 124 timeout and that RED observer
  did not fully validate child timeouts — the qualification stands, no
  rerun (the corresponding GREEN case exited 1 as intended, no timeout).
  One separate source-only run of the existing teardown suite (32/0,
  `RUN_INTEGRATION=0`) explicitly skipped its real-Docker tier. These
  counts overlap the tiers above and are NOT additive — no combined full
  suite, real-Docker fixture confirmation, production, or live
  Discord/game proof. A fresh scoped review accepted this
  repair/regression/host-stub evidence slice only; the final
  whole-candidate review remains pending. The host fake-daemon seam
  differs from real-Docker token/inspect concurrency and promises no
  atomic check-and-mount; one reporting gap remained unrepaired at that
  stage: an owned volume whose inspect errors during finalization could be
  left in place unlisted as retained (a safe leak, never a mis-delete), so
  not every cleanup failure was guaranteed to be reported then. That gap
  is superseded by the identified-retention correction in the next bullet.
* **Identified-retention correction (host/stub, historical tier):** the
  finalization-reporting gap above was repaired in the two teardown test
  files and re-verified at the guarded host-stub tier. Source-bound RED on
  the pre-correction bytes (`c687f09c…`, not the earlier `86a9…`
  generation): 294 passed / 11 failed, the failures exactly the new
  retention properties and source-tier oracles. Then the actual public
  default run of `tests/unit/test_teardown_setup_safety.sh`: 305 passed /
  0 failed across 38 cases — the 32 pre-existing properties preserved plus
  6 new — every case status as expected, no missing, timeout, signal, or
  stub-violation statuses. The extracted finalizer ran for real under the
  unmodified EXIT trap with the real non-aborting logger: an identified
  UNKNOWN candidate with its original witness, and an unwitnessed survivor
  record, are handed off as bounded `TWD_RETENTION`-prefixed rows that
  survive ordinary real-directory `WORK` cleanup in the outer log; an
  unknown volume is never adopted, deleted, or relabelled, and the
  append-fault survivor is reported as `creation-attempted;token-unrecorded`
  with no fabricated token and no diagnostic path pointing only into the
  deleted `WORK`. This is a bounded handoff — it does not promise that all
  identities beyond the row caps are retained, and it proves no Docker
  atomicity. These are explicitly guarded host-stub checks: a per-child
  environment fence validated the pinned fake Docker stub and source
  fragments before each exec with unchanged child argv (38 admissions, 0
  rejections); there is **no** real-Docker pass, and this is not a plain
  unfenced run. Separately, one source-only run of the teardown suite
  (32/0, `RUN_INTEGRATION=0`) again skipped its real-Docker tier. These
  counts overlap the tiers above and are NOT additive — not a current
  combined full-suite run or a unique assertion total. A fresh independent
  review accepted this source/regression/retained-host-stub slice only,
  closing the required retention recheck (SOL-RECHECK3-01) at this tier;
  its optional P5 notes are deferred, not required repairs. No
  whole-feature acceptance was implied: the actual sidecar Docker
  qualification (A8/SOL-RECHECK3-02) was still **required, unverified, and
  unwaived** at that stage. The later accepted A8 and combined results are
  recorded above; live Discord/game and production proof remain separate.
* **Separately accepted lifecycle proof:** a focused proof of the
  unknown-before-refused retire path (root-only retire, DB/service/start
  invariants) was reviewed earlier against fake-game stand-ins. It is
  historical lifecycle evidence — not bot network isolation, and not live
  game or Discord proof.
* **Not executed at that checkpoint:** any live Discord interaction (app creation, install,
  `register`, real Gateway connection, real `/wake`), any real game server
  boot **for this feature**, and any production deployment — an earlier
  unrelated base-stack boot does not transfer. The bot's dependency
  install and `--help` output were checked, but a live install was not
  performed.
* **Carried qualifications:** the inherited restore-test wording mismatch
  above; the historical cause of an early discarded wake attempt and the
  reboot/interface hypothesis remain **unproven**.
* **What the fakes do and do not cover:** the suites exercise the
  implemented boundaries — access policy (guild/role/DM denial, no
  administrator bypass), admission (quotas, coalescing, one outstanding
  wake, interaction freshness, clock-rollback and boot quarantine), the
  receipt state machine and truthful terminal replies, execution fences
  (boot id + monotonic freshness), credential-file validation, the
  socket-only protocol, and the compose isolation wiring. They cannot
  prove Discord's live behavior, real game/REST responses, Docker network
  enforcement, or your guild's configuration. Expect the portal steps (§4)
  and `register` (§8) to be your first live contact with Discord.

---

*Related docs: [Docker README](../docker/README.md) (overlay, volumes,
idle/knock), [runbook §17](palworld-service-runbook.md#17-idle-shutdown-and-knock-wake)
(lifecycle protocol shared by all wake paths), [tools
reference](tools.md) (`palwarden-waked`, `palwarden-discord-bot`),
[architecture](architecture.md).*
