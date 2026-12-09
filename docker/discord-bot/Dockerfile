# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# palwarden Discord wake sidecar: the ONLY job of this image is the
# discord.py Gateway adapter (sbin/palwarden-discord-bot) plus the two
# stdlib modules it needs (palwarden_discord policy/transport,
# palwarden_wake result schema). It deliberately contains NO stores, jobs,
# lifecycle, daemon, admin shell, game or host tools, and NO credentials —
# secrets arrive as read-only files at runtime (see
# docker/discord-bot.env.example).
#
# Base: python:3.13-slim (Debian 13 "trixie"), amd64 manifest digest pinned
# exactly as measured on 2026-11-15 (index digest
# sha256:e48f59cdba69a3cbd9ed2cf0f348d90d45a8d350d98134cf1070bc106ee9ed90 ->
# amd64 manifest sha256:48d884813cf44e927cf64c5529dd630dd3b18338c6dc727991eef9b71e934a20,
# image id sha256:c0e8df9380519cf514d5fbb5aeaa7aa5de5f32c50330badcadc05cdabaae5566,
# CPython 3.13.18 non-freethreading). requirements.txt hashes are for THIS
# platform/interpreter; re-resolve for anything else.
#
# Build context is the repository root:
#   docker build -f docker/discord-bot/Dockerfile .
FROM python:3.13-slim@sha256:48d884813cf44e927cf64c5529dd630dd3b18338c6dc727991eef9b71e934a20

# Fixed identity (spec C3): bot UID/GID 10001:10001, primary group
# wake-connect — the group the wake daemon chowns the socket to, so the bot
# reaches it with group rw and nothing else. Collision-rejecting: if the
# base image ever ships the name or the number, the build FAILS rather than
# silently renumbering the identity the socket group depends on.
RUN set -eu; \
    if getent group wake-connect >/dev/null 2>&1 || getent group 10001 >/dev/null 2>&1 \
       || getent passwd wakebot >/dev/null 2>&1 || getent passwd 10001 >/dev/null 2>&1; then \
      echo "FATAL: wake-connect/10001 or wakebot/10001 already exists in the base image; refusing a colliding identity." >&2; \
      exit 1; \
    fi; \
    groupadd --system -g 10001 wake-connect; \
    useradd --system -u 10001 -g wake-connect -M -N -s /usr/sbin/nologin wakebot

# Hash-pinned, binary-only dependency install (see requirements.txt header).
# Dependency license texts stay in site-packages
# (*.dist-info/licenses/LICENSE* or *.dist-info/LICENSE*) — that is the
# in-image dependency notice; CREDITS.md records the inventory.
COPY docker/discord-bot/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --disable-pip-version-check \
      --require-hashes --only-binary=:all: -r /tmp/requirements.txt \
    && rm /tmp/requirements.txt

# First-party code only: the pure policy/transport modules and the thin
# discord.py adapter. /usr/local/bin + /usr/local/lib is the same layout the
# main image uses, which is what the adapter's sibling-lib import expects.
COPY lib/palwarden_discord.py lib/palwarden_wake.py /usr/local/lib/
COPY sbin/palwarden-discord-bot /usr/local/bin/palwarden-discord-bot
RUN chmod +x /usr/local/bin/palwarden-discord-bot

# Project license + dependency license inventory. The FULL project AGPL-3.0
# text ships here byte-identical to the repository LICENSE as COPYING (an
# owned packaging copy: .dockerignore keeps the root LICENSE/CREDITS.md out
# of every build context, so this file is the in-image license artifact AGPL
# §4 asks us to convey). The full license texts of the installed wheels ship
# inside site-packages (*.dist-info/licenses/LICENSE* or
# *.dist-info/LICENSE*); CREDITS.md records the inventory.
COPY docker/discord-bot/COPYING /usr/share/doc/palwarden-discord-bot/COPYING
COPY docker/discord-bot/NOTICE /usr/share/doc/palwarden-discord-bot/NOTICE

ENV PYTHONPATH=/usr/local/lib \
    PYTHONDONTWRITEBYTECODE=1

USER 10001:10001
ENTRYPOINT ["palwarden-discord-bot"]
CMD ["run"]
