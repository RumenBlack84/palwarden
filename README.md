# palwarden

[![CI](https://github.com/RumenBlack84/palwarden/actions/workflows/ci.yml/badge.svg)](https://github.com/RumenBlack84/palwarden/actions/workflows/ci.yml)  
[![Release](https://github.com/RumenBlack84/palwarden/actions/workflows/release.yml/badge.svg)](https://github.com/RumenBlack84/palwarden/actions/workflows/release.yml)  
[![Latest release](https://img.shields.io/github/v/release/RumenBlack84/palwarden?sort=semver)](https://github.com/RumenBlack84/palwarden/releases)  
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)

> [!WARNING]
> **Under active development — not complete or stable.**
> `palwarden` is still being built and its interfaces, file layouts and defaults
> can change without notice. It has not been proven across a wide range of hosts
> or Palworld versions. Test it against a server you can afford to break — take
> backups first, and use it at your own risk. This notice will be removed once the
> project is closer to done.

Docker-based operational tooling for a self-hosted **Palworld dedicated server**.

- **Embedded** runs the game under s6 with a local web control plane, graceful
  save-aware lifecycle operations, backups and restore, config editing,
  telemetry, and optional automatic updates, idle shutdown, and Discord wake.
- **External** monitors an existing server using its REST API without taking
  control of its process or world files.

## Quick start

Install Docker Engine and Docker Compose v2. From a checkout:

```bash
cd docker
cp .env.example .env  # fresh installs only; keep an existing .env
# Edit .env: set ADMIN_PASSWORD and any other settings you need.
docker compose --profile embedded up -d --build
docker compose logs -f palwarden
```

Use `--profile external` with `PALWORLD_TARGET_HOST` and the target's REST
admin password for monitoring only. See the [Docker guide](docker/README.md)
for both modes, ports, volumes, and configuration. Set `WEBUI_USER`, `WEBUI_PASSWORD`, and
`WEBUI_TOKEN` in `docker/.env` if you want stable web credentials across
recreation; keep that file private and out of version control.

> [!WARNING]
> Upgrading from an image that predates the backup volumes? [Copy the archives
> out of the old container before recreating it](docker/README.md#upgrading-from-a-pre-volume-image-do-this-before-the-first-up).
> If migrating an older native install, use the [legacy cutover guide](docs/palworld-service-runbook.md#18-migrating-a-bare-metal-server-to-the-container-cutover-procedure).

## Repository layout

| Path | Contents |
|------|----------|
| `docker/` | Image, Compose stack, configuration template, and s6 services. |
| `sbin/`, `bin/`, `lib/` | Admin commands, settings parser, and shared helpers installed in the image. |
| `webui/` | Management dashboard and live config editors. |
| `docs/` | [Architecture](docs/architecture.md), [tool reference](docs/tools.md), [runbook](docs/palworld-service-runbook.md), and [Discord wake setup](docs/discord-bot-setup.md). |
| `tests/` | Unit, Docker integration, and disposable real-game [test tiers](docs/tools.md#test-tiers). |

## Security notes

- **Never expose the REST API (`8212`) or RCON directly to the Internet.** They
  Keep REST private to the container or a trusted network; do not publish it publicly.
- Compose publishes the web UI at `127.0.0.1:8088` by default. Reach it
  with a tunnel: `ssh -L 8088:127.0.0.1:8088 <host>`. HTTP Basic auth is required
  on **every** path; it is acceptable over plain HTTP only because the listener is
  loopback-bound and the tunnel supplies the encryption.
- **`/opt/palworld/restore-scratch` must stay `root:root` 0700, under the
  root-owned `/opt/palworld`.** `palworld-restore` copies an archive there and
  validates the copy, because archives in `/opt/palworld/backups` are chowned to
  the service account and are therefore writable by the unprivileged web process.
  Moving it under `/var/lib/palworld` (which that account owns) would let a
  substituted archive be restored while reporting success. The image and entrypoint create
  it correctly; the tool checks the directory **and every ancestor** and refuses
  otherwise — which is why `/opt/palworld` itself must stay `root:root`, and why a
  `chown -R` over it breaks every restore
  ([runbook](docs/palworld-service-runbook.md) §3 and §15).
- Rotate the web password and token together through Compose configuration, then
  reload the tab. See [credential recovery](docs/palworld-service-runbook.md#lost-or-rotating-web-ui-credentials).
- Mutating API requests need `WEBUI_TOKEN` in the **`X-Palwarden-Token`** header
  in addition to Basic auth; Basic alone in the header is refused with `403` by
  design. That header is a **CSRF defence, not a second factor**: any
  Basic-authenticated caller — the UI, or your script — can fetch the value from
  `GET /api/token`, so whoever holds `WEBUI_PASSWORD` can mutate. Nobody is ever
  prompted to type a token. See
  [`docs/tools.md`](docs/tools.md#web-ui-control-plane).
- **Web UI access is not a boundary against the server's own secrets.** The
  editors preload the live config, so anyone who can log in can read
  `AdminPassword` in cleartext. The separate `webui.env` credentials limit blast
  radius in the *other* direction: an in-game admin does not get shell-level
  control.
- Keep deployment credentials and generated config private. Use redacted
  reports and snapshots when sharing diagnostics.
- `notes/` (now under `docs/original-export/`) contains the secret-scan results
  from the original export; review before publishing anywhere new.

---

## Credits & inspiration

`palwarden` builds on two upstream projects; full attribution and license
mapping is in [`CREDITS.md`](CREDITS.md):

- **pelican-eggs/Palworld-Config-Parser-Tool** (AGPL-3.0) — established the
  interface for our config-apply flow. Its prebuilt binary has since been
  replaced by our own Python implementation, so no third-party executable ships
  here.
- **BlinkZer0/Palworld-Dedicated-Server-Config-Creator** (MIT) — forked as
  `webui/PalWorldSettingsEditor.html` with the palwarden live control plane
  integrated (see `CREDITS.md`); its MIT notice is retained at
  `webui/LICENSE.upstream-mit`. The Engine.ini editor and the dashboard are
  first-party AGPL, with only the page shell and form idiom of the former
  derived from that upstream.

Palworld is a trademark of Pocketpair. This tooling is unofficial and not
affiliated with or endorsed by Pocketpair.

---

## License

`palwarden` is licensed under the **GNU Affero General Public License v3.0 or
later** (`AGPL-3.0-or-later`) — see [`LICENSE`](LICENSE). In short: it's free and
open source, you may use, study, modify, and share it, and any distributed or
network-served derivative must stay open under the same license with notices
intact. Bundled upstream components keep their own licenses as noted in
[`CREDITS.md`](CREDITS.md).

Copyright (C) 2026 Brian Grant

---

See the [backlog](docs/backlog.md) for planned improvements.
