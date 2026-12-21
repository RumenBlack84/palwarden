# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Exercise the public Compose install without a source checkout or credentials."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]

BASE = ["docker", "compose", "-p", "palwarden-release-check", "-f", "compose.yaml"]
OVERLAYS = ["-f", "compose.discord.yaml", "-f", "compose.discord.release.yaml"]


def render(path, *overlays):
    return subprocess.run(
        BASE + list(overlays) + ["config", "--format", "json"],
        cwd=path,
        env={"PATH": os.environ["PATH"], "HOME": str(path)},
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )


def services(result):
    if result.returncode:
        raise RuntimeError(result.stderr)
    return json.loads(result.stdout)["services"]


def mounts(service):
    return {item["target"]: (item["source"], item.get("read_only", False))
            for item in service["volumes"]}


def check(directory, overlay, version):
    shutil.copyfile(ROOT / "docker/quickstart.compose.yaml", directory / "compose.yaml")
    shutil.copyfile(ROOT / "docker/compose.discord.yaml", directory / "compose.discord.yaml")
    shutil.copyfile(overlay, directory / "compose.discord.release.yaml")
    env_file = directory / ".env"
    sample = "PALWARDEN_MODE=embedded\nPALWARDEN_WAKE_GUILD_ID=123456789012345678\n"
    for pin in ("", "PALWARDEN_VERSION=\n"):
        env_file.write_text(sample + pin)
        refused = render(directory, *OVERLAYS)
        assert refused.returncode and "PALWARDEN_VERSION" in refused.stderr
    env_file.write_text(sample + f"PALWARDEN_VERSION={version}\n")
    base = services(render(directory))
    assert set(base) == {"palwarden"}
    assert base["palwarden"]["image"] == "ghcr.io/rumenblack84/palwarden:latest"
    assert "PALWARDEN_WAKE_ENABLED" not in base["palwarden"]["environment"]
    merged = services(render(directory, *OVERLAYS))
    assert set(merged) == {"palwarden", "wake-bot"}
    main, bot = merged["palwarden"], merged["wake-bot"]
    assert "build" not in main and "build" not in bot, "pull-only stack must not build"
    assert main["image"] == f"ghcr.io/rumenblack84/palwarden:{version}"
    assert bot["image"] == f"ghcr.io/rumenblack84/palwarden-discord-bot:{version}"
    assert main["environment"]["PALWARDEN_WAKE_ENABLED"] == "true"
    assert main["environment"]["PALWARDEN_WAKE_GUILD_ID"] == bot["environment"]["PALWARDEN_WAKE_GUILD_ID"]
    assert main["ports"] == base["palwarden"]["ports"]
    socket = "/run/palwarden-wake"
    assert mounts(main)[socket] == ("palwarden-wake-socket", False)
    assert mounts(bot)[socket] == ("palwarden-wake-socket", True)
    assert mounts(main)["/run/secrets"] == ("palwarden-wake-secret", True)
    assert mounts(bot)["/run/secrets"] == ("palwarden-bot-secret", True)
    assert all(mounts(main)[key] == value for key, value in mounts(base["palwarden"]).items())
    assert bot["user"] == "10001:10001" and bot["read_only"] and bot["cap_drop"] == ["ALL"]
    assert "no-new-privileges:true" in bot["security_opt"]
    assert not bot.get("ports") and not bot.get("env_file")
    assert "PALWARDEN_MODE" not in bot["environment"]
    assert set(bot["networks"]) == {"wake-egress"} and "wake-egress" not in main["networks"]


def main():
    overlay = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "docker/compose.discord.release.yaml"
    with tempfile.TemporaryDirectory(prefix="palwarden-compose-") as temp:
        for version in ("1.0.0", "latest"):
            check(Path(temp), overlay, version)
    print("Default and checkout-free Discord Compose renders passed.")


if __name__ == "__main__":
    main()
