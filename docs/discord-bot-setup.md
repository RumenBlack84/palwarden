# Set up Discord `/wake`

## Why use it?

When your self-hosted Palworld server shuts down from idleness, friends can
run **`/wake`** in Discord to start the game without waiting for you or needing
admin access. The bot replies privately with the result. It’s optional and
separate from the Discord webhook for reports.

The host and both containers must stay online; only the **game** sleeps.
Discord wake requires **embedded** mode and replaces UDP knock while enabled.
The published images require Linux `amd64` and Docker Compose v2.26.1 or newer.

## Create and invite your bot

1. In the [Discord Developer Portal](https://discord.com/developers/applications),
   create an application, for example **Palwarden Wake**. On **Bot**, generate
   or reset its token and save it in your password manager. Leave all
   **Privileged Gateway Intents** off.
2. On **Installation**, enable **Guild Install** only, set **Install Link** to
   **None**, and save. Then on **Bot**, turn **Public Bot** off and leave
   **Requires OAuth2 Code Grant** off. Save again.
3. In **OAuth2 → URL Generator**, select **`bot`** and **`applications.commands`**.
   Leave all **Bot Permissions** unchecked (`permissions=0`). Open the
   generated URL as the application owner and authorize the install in your
   Discord server. Your account must have permission to add apps there.
   The bot will appear offline until you start its container.
4. In Discord, enable **Developer Mode** under **User Settings → Advanced**.
   Right-click your server and choose **Copy Server ID**. Copy role IDs too
   if you want to restrict `/wake` by role.

[Help with Discord’s portal and permissions](discord-bot-operations.md#private-bot-portal-troubleshooting)

### Recommended bot artwork (optional)

Upload the [avatar](assets/discord-wake-bot/avatar.png) and
[banner](assets/discord-wake-bot/banner.png) in the Developer Portal where
those fields are available. Check Discord’s crop preview.

<img src="assets/discord-wake-bot/avatar.png" width="160" alt="Sleepy feline in a purple-and-gold Egyptian headdress">
<img src="assets/discord-wake-bot/banner.png" width="400" alt="Sleepy feline reclining on gold cushions beneath a crescent moon">

[Artwork notes and provenance](assets/discord-wake-bot/README.md)

## Add the bot to Docker Compose

### Pull-only setup from the quick start

1. Alongside `compose.yaml` and `.env` from the [Palwarden quick start](../README.md#quick-start-host-a-server),
   download [`compose.discord.yaml`](../docker/compose.discord.yaml) and
   [`compose.discord.release.yaml`](../docker/compose.discord.release.yaml).
   Use the linked files, not the `v1.0.0` source archive: the release overlay
   was added after that tag. Both `1.0.0` images are public on GHCR; no login,
   checkout, or image build is needed. If you use the checkout’s `docker/compose.yaml`,
   follow the [source-build instructions](discord-bot-operations.md#build-from-a-source-checkout-development)
   instead. Preserve your existing project, `.env`, and any Compose overrides.
2. Add these **non-secret** settings to `.env`, replacing the example server ID:

   ```dotenv
   PALWARDEN_VERSION=latest
   PALWARDEN_WAKE_GUILD_ID=123456789012345678
   ```

   By default, guild members who can use slash commands can use `/wake`.
   To restrict access, set `DISCORD_ACCESS_MODE=selected_roles` and set
   `DISCORD_ALLOWED_ROLE_IDS` to comma-separated role IDs. Keep secrets out of
   `.env`, keep the panel restricted to trusted clients, and leave game REST
   unpublished. See the [network boundary](discord-bot-operations.md#10-trust-boundaries-and-limits--read-before-relying-on-this).
3. In Bash, use your existing Compose project name to retain its volumes.
   Add any existing overrides, including `compose.override.yaml` if you use
   one, to the file list (`-f` disables automatic discovery). Keep the
   release overlay last so both images stay pinned. Use this
   function for the rest of the setup:

   ```bash
   project=palwarden  # replace with your existing Compose project name
   pw_compose() {
     docker compose -p "$project" -f compose.yaml -f compose.discord.yaml \
       -f compose.discord.release.yaml "$@"
   }
   pw_compose pull
   ```

4. Once both pulls succeed, prepare the stack in a maintenance window if it
   is already running: this can stop and recreate the main container.

   ```bash
   pw_compose up --no-start --no-build --pull never
   ```

   Follow the [one-time secret seeding instructions](discord-bot-operations.md#deployed-secret-files)
   using the same `$project`. You’ll need your Discord token and a generated
   wake secret. Don’t start until you see `Secret files provisioned.` Do not
   use `down -v`; it deletes your volumes.

   ```bash
   pw_compose up -d --no-build --pull never
   pw_compose ps
   ```

## Register and use `/wake`

Once both containers are running, register the command. Startup does not
register it automatically:

```bash
pw_compose exec wake-bot palwarden-discord-bot register
```

- Run `/wake` in your Discord server while the game is up. Expect a private
  **already running** reply.
- Let the game shut down from idleness, or stop **only the game service**
  gracefully. After cooldown clears, try `/wake` again. The bot reports when
  the game is ready or tells you if it could not verify the result. Leave
  both containers running for this test.
- If the bot is offline or `/wake` is missing, check `pw_compose ps` and
  `pw_compose logs wake-bot`. See the [troubleshooting table](discord-bot-operations.md#13-troubleshooting-offline).
- To pause the bot without stopping the game, run `pw_compose stop wake-bot`.
  To bring it back, run `pw_compose start wake-bot`.

## Optional reading

- [Operations reference](discord-bot-operations.md): source builds, settings,
  reply meanings, network boundaries, upgrades, secret rotation, disabling
  the bot, rollback, and recovery.
- [Verification history](discord-bot-verification.md): published-image checks,
  the maintainer’s successful live `/wake` test, and test coverage limits.
