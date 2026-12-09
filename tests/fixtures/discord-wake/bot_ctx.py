#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""S5b fixture: actual bot-context isolation probe.

Runs INSIDE the real wake-bot container as the real bot uid (10001) with the
real caps/security-opt/mount/tmpfs config. Emits one `name=result` line per
property so bash asserts each individually (never one grep over many paths).

No secret values are ever printed: modes report booleans, counts, errnos and
inodes only.
"""
import os
import re
import socket
import sys

SOCK = os.environ.get("PALWARDEN_WAKE_SOCKET", "/run/palwarden-wake/wake.sock")
SECRETS_DIR = os.environ.get("PWTEST_SECRETS_DIR", "/run/secrets")
PATHS = [p for p in os.environ.get("PWTEST_PATHS", "").split(":") if p]


def emit(name, result):
    print("%s=%s" % (name, result), flush=True)


def probe_paths():
    for i, p in enumerate(PATHS):
        try:
            os.stat(p)
            emit("path%d" % i, "present")
        except FileNotFoundError:
            emit("path%d" % i, "missing")
        except PermissionError:
            emit("path%d" % i, "denied")
        except OSError as exc:
            emit("path%d" % i, "errno%d" % (exc.errno or 0))


def probe_privileges():
    status = open("/proc/self/status").read()
    cap = re.search(r"^CapEff:\s+([0-9a-f]+)", status, re.M)
    eff = int(cap.group(1), 16) if cap else -1
    emit("cap_eff_zero", "yes" if eff == 0 else "no:%x" % eff)
    nnp = re.search(r"^NoNewPrivs:\s+(\d)", status, re.M)
    emit("no_new_privs", nnp.group(1) if nnp else "absent")
    try:
        os.setuid(0)
        emit("setuid0", "succeeded")  # would be a severe finding
    except PermissionError:
        emit("setuid0", "eperm")
    except OSError as exc:
        emit("setuid0", "errno%d" % (exc.errno or 0))


def probe_socket_integrity():
    """unlink / rename-replace / rebind attempts against the LIVE socket."""
    try:
        ino_before = os.stat(SOCK).st_ino
    except OSError as exc:
        emit("sock_stat", "errno%d" % (exc.errno or 0))
        return
    emit("sock_stat", "ok")
    try:
        os.unlink(SOCK)
        emit("sock_unlink", "succeeded")
    except OSError as exc:
        emit("sock_unlink", "errno%d" % (exc.errno or 0))
    try:
        os.rename(SOCK, "/tmp/s5b-replace")
        emit("sock_rename", "succeeded")
    except OSError as exc:
        emit("sock_rename", "errno%d" % (exc.errno or 0))
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(SOCK)
        s.close()
        emit("sock_bind", "succeeded")
    except OSError as exc:
        emit("sock_bind", "errno%d" % (exc.errno or 0))
    try:
        with open(os.path.join(os.path.dirname(SOCK), "s5b-write"), "w"):
            emit("sockdir_write", "succeeded")
    except OSError as exc:
        emit("sockdir_write", "errno%d" % (exc.errno or 0))
    try:
        ino_after = os.stat(SOCK).st_ino
        emit("sock_inode_same", "yes" if ino_after == ino_before else "no")
    except OSError as exc:
        emit("sock_inode_same", "gone:errno%d" % (exc.errno or 0))


def probe_tmpfs():
    found = ""
    for line in open("/proc/mounts"):
        parts = line.split()
        if len(parts) >= 4 and parts[1] == "/tmp" and parts[2] == "tmpfs":
            found = parts[3]
    if not found:
        emit("tmpfs", "absent")
        return
    emit("tmpfs", "present")
    emit("tmpfs_size_bounded", "yes" if re.search(r"\bsize=\d+[km]?\b", found)
         else "no")


def probe_secrets():
    try:
        names = sorted(os.listdir(SECRETS_DIR))
    except OSError as exc:
        emit("secrets_list", "errno%d" % (exc.errno or 0))
        return
    emit("secrets_count", str(len(names)))
    bad = []
    for n in names:
        st = os.stat(os.path.join(SECRETS_DIR, n))
        if st.st_uid != os.getuid() or (st.st_mode & 0o077):
            bad.append(n)
    emit("secrets_owner_only", "yes" if not bad else "no:" + ",".join(bad))


def probe_pid_isolation():
    """The bot must not see main's processes (separate PID namespace)."""
    needles = (b"palwarden-waked", b"PalServer", b"palworld-api", b"jobd")
    seen = 0
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open("/proc/%s/cmdline" % pid, "rb") as f:
                cmd = f.read()
        except OSError:
            continue
        if cmd:
            for needle in needles:
                if needle in cmd and b"bot_ctx" not in cmd:
                    seen += 1
                    break
    emit("main_pids_visible", str(seen))


def probe_interfaces():
    emit("ifaces", ",".join(sorted(n for _, n in socket.if_nameindex())))


MODES = {
    "paths": probe_paths,
    "privileges": probe_privileges,
    "socket": probe_socket_integrity,
    "tmpfs": probe_tmpfs,
    "secrets": probe_secrets,
    "pids": probe_pid_isolation,
    "ifaces": probe_interfaces,
}

for mode in sys.argv[1:] or list(MODES):
    MODES[mode]()
