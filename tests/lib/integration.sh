#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# Shared isolation helpers for tests/integration/* suites (S5c).
#
# The class of risk these fix: integration suites that share tags/names with
# each other or with a real deployment, "clean up" by deleting whatever
# already sits at a fixed name, and write into the repository through
# writable fixture mounts. The rules here are the contract:
#
#   * every resource name carries a fresh random identity (itest_id);
#   * collision checks happen BEFORE any mutation — a taken name is a setup
#     FAILURE, never an adoption, reuse, or removal of the pre-existing
#     resource (itest_reserve_*);
#   * ownership comes from CREATION PROVENANCE recorded in the scratch
#     registry (itest_track_*), and cleanup re-verifies the SAME incarnation
#     before removing anything (itest_cleanup). Containers and networks are
#     proven by their Docker IDs (unique per incarnation). Volumes have no
#     ID and their Mountpoint is name-derived — a same-name replacement is
#     indistinguishable by Mountpoint — so volume ownership is a creation-
#     time token in the label `pw-itest.owner`, written by the creating
#     `docker volume create` invocation itself (itest_create_volume /
#     itest_track_volume). A volume that does not carry the recorded token —
#     pre-existing, replaced, or adopted by an idempotent create — is NOT
#     ours and is left alone. `docker volume create` on an existing name
#     succeeds WITHOUT relabelling (measured on Docker 26.1.5), so adoption
#     can never forge a token; there is no destructive adoption/relabelling.
#   * a compose project reservation (itest_track_project) is bookkeeping
#     ONLY. Cleanup NEVER scans live project labels for deletion authority:
#     a resource added after the reservation can carry the same label
#     without this run having created it. Every compose-created resource
#     must be registered individually with its verified identity
#     (network/container ID, volume token) by the suite that creates it.
#   * a NETWORK's provenance is the FULL Docker ID printed by the creating
#     call (itest_create_network), never a live ID re-read at registration
#     or cleanup — re-reading adopts whatever currently occupies the name.
#     Compose attaches external networks BY NAME and cannot enforce WHICH
#     incarnation answers, so every compose up is preceded by the pre-up
#     gate (itest_ensure_network / itest_verify_network, SOLI-02 RC-2), and
#     removal targets the recorded ID, not the name;
#   * a destructive `compose down` selects containers by MEMBERSHIP labels,
#     so it may run only while every live project member is a recorded
#     creation (itest_project_members_registered, SOLI-02 RC-1): one
#     unregistered member refuses the down and SURVIVES; own resources
#     still go through the registry.
#   * unknown, mismatched or unregistered resources are left alone; images
#     are only ever untagged, never force-removed;
#   * scratch lives under a configured TMPDIR (host /tmp is refused), is a
#     fresh 0700 directory shorter than the 108-byte AF_UNIX budget, and
#     exports PYTHONPYCACHEPREFIX so host-side python never writes bytecode
#     into the repository;
#   * committed fixtures are copied into scratch before any container may
#     write through a bind mount (itest_copy_fixture).
#
# Tested limits (stated honestly): the token proves "created through this
# registration path", not security against a malicious Docker-root actor who
# can read labels and recreate objects; Docker offers no atomic
# compare-and-delete, so a replacement landing between a cleanup identity
# check and its `rm` is a residual (tiny) race for every kind. Reservation +
# label membership is deliberately NOT treated as creation proof.
#
# Cleanup is bounded and never masks the suite's primary exit code: source
# this, call `trap itest_cleanup EXIT`, and let the suite exit normally.
#
# Env semantics (documented deliberately):
#   TMPDIR              REQUIRED, non-empty, for itest_scratch. An unset or
#                       empty TMPDIR is a setup failure (host /tmp forbidden).
#   ITEST_SCRATCH       set by itest_scratch to the fresh scratch directory
#                       (also printed on stdout).
#   ITEST_OWNED         registry file path (kind<TAB>name<TAB>identity lines;
#                       identity = container/network Docker ID, volume
#                       ownership token, or the literal 'tag'/'project').

itest_scratch() { # <prefix> -> scratch path on stdout
  local prefix="${1:-pw-itest}"
  if [ -z "${TMPDIR:-}" ]; then
    echo "itest: TMPDIR must be set to a private scratch root (host /tmp is not used)" >&2
    return 1
  fi
  ITEST_SCRATCH="$(mktemp -d "${TMPDIR%/}/${prefix}.XXXXXX")" || return 1
  chmod 700 "$ITEST_SCRATCH" || return 1
  if [ "${#ITEST_SCRATCH}" -ge 108 ]; then
    echo "itest: scratch path exceeds the 108-byte AF_UNIX budget: $ITEST_SCRATCH" >&2
    return 1
  fi
  ITEST_OWNED="$ITEST_SCRATCH/owned.tsv"
  : > "$ITEST_OWNED"
  export PYTHONPYCACHEPREFIX="$ITEST_SCRATCH/pycache"
  printf '%s\n' "$ITEST_SCRATCH"
}

itest_id() { # fresh random identity: epoch + pid + 32 bits of urandom
  printf '%s-%s-%s' "$(date +%s)" "$$" \
    "$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
}

# --- collision checks (call BEFORE any mutation; nonzero = taken) --------------
itest_reserve_container() { ! docker inspect --type container -f '{{.Id}}' "$1" >/dev/null 2>&1; }
itest_reserve_volume()    { ! docker volume inspect "$1" >/dev/null 2>&1; }
itest_reserve_network()   { ! docker network inspect -f '{{.Id}}' "$1" >/dev/null 2>&1; }
itest_reserve_image()     { ! docker image inspect "$1" >/dev/null 2>&1; }
itest_reserve_project() { # a compose project is free only with no labeled
  local p="$1"                # containers, no <project>_* volumes, AND no
                              # <project>_* networks (compose adopts them)
  [ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$p" 2>/dev/null)" ] || return 1
  [ -z "$(docker volume ls -q --filter "name=^${p}_" 2>/dev/null)" ] || return 1
  [ -z "$(docker network ls -q --filter "name=^${p}_" 2>/dev/null)" ] || return 1
  return 0
}

# --- ownership registry (creation provenance recorded at creation) --------------
itest_track() { # <kind> <name> <identity>
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$ITEST_OWNED"
}
itest_track_container() {
  local id; id="$(docker inspect --type container -f '{{.Id}}' "$1" 2>/dev/null)" || return 1
  itest_track container "$1" "$id"
}
itest_track_image() { itest_track image "$1" tag; }   # cleanup untags, never forces
itest_track_project() { # reservation bookkeeping ONLY — grants NO deletion
  itest_track project "$1" project; }                 # authority (see header)

# --- networks: creation-boundary full ID + pre-up incarnation gate (SOLI-02) ----
# Compose attaches EXTERNAL networks BY NAME and cannot enforce WHICH
# incarnation answers to that name. So a fixture network is created through
# itest_create_network (the creating call's FULL returned Docker ID is the
# provenance), verified before every attach with itest_verify_network, and
# removed only by that recorded ID. Re-reading the live ID at registration or
# cleanup would adopt whatever currently occupies the name — never do that.
itest_create_network() { # <name> [extra network-create args...] -> full ID on stdout
  local name="$1"; shift
  itest_reserve_network "$name" || {
    echo "itest: network name already exists (refusing to adopt or remove it): $name" >&2
    return 1
  }
  local id
  id="$(docker network create "$@" "$name")" || return 1
  if [ -z "$id" ]; then
    echo "itest: network create printed no ID for $name — provenance cannot be recorded" >&2
    return 1
  fi
  # A failed provenance record fails CLOSED (SOL-FINAL-04 / PLAN-FR-05): the
  # network stays UNREGISTERED, so identity-checked cleanup will not remove it
  # (a deliberate fail-closed leak). Report the retained creation ID for
  # operator recovery; never delete by name here — the name may already
  # answer to a different incarnation.
  itest_track network "$name" "$id" || {
    echo "itest: FAILED to record provenance for network $name — it is UNREGISTERED and cleanup will not remove it; operator recovery: docker network rm $id" >&2
    return 1
  }
  printf '%s\n' "$id"
}
itest_verify_network() { # <name>: live full ID must equal the creation-recorded ID.
                         # Unregistered, missing, unreadable or replaced => rc1
                         # (loud). Never adopts the current occupant.
  local name="$1" tok cur
  if [ -z "${ITEST_OWNED:-}" ] || [ ! -f "${ITEST_OWNED:-/nonexistent}" ]; then
    echo "itest: no registry; cannot verify network $name" >&2
    return 1
  fi
  tok="$(awk -F'\t' -v n="$name" '$1=="network" && $2==n {t=$3} END{print t}' "$ITEST_OWNED")"
  [ -n "$tok" ] || {
    echo "itest: network $name is not a recorded creation of this run (never adopted)" >&2
    return 1
  }
  cur="$(docker network inspect -f '{{.Id}}' "$name" 2>/dev/null)" || {
    echo "itest: network $name is missing; recreate it through the creation boundary before up" >&2
    return 1
  }
  [ "$cur" = "$tok" ] || {
    echo "itest: network $name is occupied by a DIFFERENT incarnation — refusing to attach; the unknown occupant SURVIVES" >&2
    return 1
  }
}
itest_ensure_network() { # <name> [create args...]: the pre-up gate (RC-2).
                        # Absent => create+record through the collision-refusing
                        # boundary. Present => must already BE this run's recorded
                        # incarnation; anything else fails loudly BEFORE compose
                        # can attach to it by name. Never adopts an occupant.
  local name="$1"; shift
  if itest_reserve_network "$name"; then
    itest_create_network "$name" "$@" >/dev/null || return 1
    itest_verify_network "$name"
  else
    itest_verify_network "$name"
  fi
}

# --- destructive compose down: membership audit gate (SOLI-02 / RC-1) -----------
# `compose down` selects containers by PROJECT-MEMBERSHIP labels, not by any
# registry — a same-name replacement carrying the same full labels (a different
# Docker ID this run never created) would be deleted by it. So a destructive
# down may run ONLY while every live member is a recorded creation; one
# unregistered member refuses the down (rc1): the unknown SURVIVES and own
# resources still go through the registry (itest_cleanup). The audit grants
# visibility, never deletion authority — deletion authority stays in the
# registry. A replacement landing between this audit and the down is the
# accepted narrow Docker check/delete race (no atomic compare-and-delete).
itest_project_members_registered() { # <project>
  local p="$1" cid rc=0
  if [ -z "${ITEST_OWNED:-}" ] || [ ! -f "${ITEST_OWNED:-/nonexistent}" ]; then
    echo "itest: no registry; refusing destructive down for project $p" >&2
    return 1
  fi
  while IFS= read -r cid; do
    [ -n "$cid" ] || continue
    if ! awk -F'\t' -v id="$cid" '$1=="container" && $3==id {f=1} END{exit !f}' "$ITEST_OWNED"; then
      echo "itest: container $cid carries project $p membership but is not a recorded creation — refusing compose down (it SURVIVES; own resources go through the registry)" >&2
      rc=1
    fi
  done < <(docker ps -aq --no-trunc --filter "label=com.docker.compose.project=$p" 2>/dev/null)
  return "$rc"
}

# --- volumes: creation-time ownership token (S5C-01) ----------------------------
# The Mountpoint is derived from the name, so it cannot distinguish a
# same-name replacement. The ownership proof is a fresh per-volume token in
# the label `pw-itest.owner`, written by the creating `docker volume create`
# invocation itself.
ITEST_VOL_LABEL="pw-itest.owner"
itest_vol_token() { # <name> -> live ownership token (empty if none); rc1 if absent
  docker volume inspect -f "{{index .Labels \"$ITEST_VOL_LABEL\"}}" "$1" 2>/dev/null
}
itest_create_volume() { # <name>: reserve, create WITH a fresh token, verify, track
  local name="$1" token have
  itest_reserve_volume "$name" || {
    echo "itest: volume already exists (refusing to adopt or remove it): $name" >&2
    return 1
  }
  token="$(itest_id)"
  docker volume create --label "$ITEST_VOL_LABEL=$token" "$name" >/dev/null || return 1
  # `docker volume create` is idempotent: if a racer created the name between
  # the reserve and the create, the create SUCCEEDS but does NOT relabel the
  # pre-existing volume (measured on Docker 26.1.5). Verify the token actually
  # landed — otherwise this is adoption, not ownership: fail closed, leave it.
  have="$(itest_vol_token "$name")" || {
    echo "itest: volume vanished immediately after create: $name" >&2; return 1; }
  if [ "$have" != "$token" ]; then
    echo "itest: volume create adopted a pre-existing volume (no ownership token): $name" >&2
    return 1
  fi
  itest_track volume "$name" "$token"
}
itest_track_volume() { # <name> <token>: register a volume THIS run created
                       # elsewhere (e.g. compose with the token in its labels).
                       # Verifies the live incarnation carries the token;
                       # missing/mismatched token = not ours = refuse (rc1).
  local name="$1" token="${2:-}" have
  if [ -z "$token" ]; then
    echo "itest: itest_track_volume requires the creation token for $name (unknown provenance is never adopted)" >&2
    return 1
  fi
  have="$(itest_vol_token "$name")" || return 1
  if [ "$have" != "$token" ]; then
    echo "itest: volume $name does not carry the recorded ownership token — not this run's creation; leaving it alone" >&2
    return 1
  fi
  itest_track volume "$name" "$token"
}
itest_remove_volume() { # <name>: mid-suite removal of a TRACKED volume, only
                        # while its live token still matches the registry.
  local name="$1" tok cur
  if [ -z "${ITEST_OWNED:-}" ] || [ ! -f "${ITEST_OWNED:-/nonexistent}" ]; then
    echo "itest: no registry; refusing to remove $name" >&2
    return 1
  fi
  tok="$(awk -F'\t' -v n="$name" '$1=="volume" && $2==n {t=$3} END{print t}' "$ITEST_OWNED")"
  [ -n "$tok" ] || { echo "itest: refusing to remove untracked volume $name" >&2; return 1; }
  cur="$(itest_vol_token "$name")" || return 1
  [ "$cur" = "$tok" ] || {
    echo "itest: refusing to remove volume $name (identity no longer matches)" >&2
    return 1
  }
  docker volume rm "$name" >/dev/null
}

# --- containers: mid-suite removal with the same provenance gate (S5CO-03) ------
# The registry must hold a recorded ID for <name> AND the live container must
# still carry that exact ID. An unknown, unregistered or replaced container
# survives with a loud refusal — a name is not ownership proof.
itest_remove_container() { # <name>: only while the live ID matches the record
  local name="$1" tok cur
  if [ -z "${ITEST_OWNED:-}" ] || [ ! -f "${ITEST_OWNED:-/nonexistent}" ]; then
    echo "itest: no registry; refusing to remove $name" >&2
    return 1
  fi
  tok="$(awk -F'\t' -v n="$name" '$1=="container" && $2==n {t=$3} END{print t}' "$ITEST_OWNED")"
  [ -n "$tok" ] || { echo "itest: refusing to remove untracked container $name" >&2; return 1; }
  cur="$(docker inspect --type container -f '{{.Id}}' "$name" 2>/dev/null)" || {
    echo "itest: container $name is gone; nothing to remove" >&2
    return 1
  }
  [ "$cur" = "$tok" ] || {
    echo "itest: refusing to remove container $name (identity no longer matches)" >&2
    return 1
  }
  # Remove by the verified RECORDED ID, never by name (SOLI-02): a replacement
  # landing between the check and the rm makes the ID-targeted rm fail
  # (leak) instead of deleting the unknown occupant.
  docker rm -f "$tok" >/dev/null
}

# --- run: reserve, launch, record the ACTUAL id ---------------------------------
itest_run() { # <name> <docker run args...> -> created container id on stdout
  local name="$1"; shift
  itest_reserve_container "$name" || {
    echo "itest: container name already exists (refusing to adopt or remove it): $name" >&2
    return 1
  }
  local id
  id="$(docker run -d --name "$name" "$@")" || return 1
  [ -n "$id" ] || return 1
  itest_track container "$name" "$id"
  printf '%s\n' "$id"
}

# --- scratch fixture copy (committed source stays read-only to the test) --------
itest_copy_fixture() { # <committed-fixture> <dest-under-scratch>
  case "$2" in
    "$ITEST_SCRATCH"/*) ;;
    *) echo "itest: fixture copy destination must live under scratch: $2" >&2; return 1 ;;
  esac
  cp -a "$1" "$2" && chmod -R u+w "$2"
}

# --- a genuinely free host loopback port -----------------------------------------
# Binds 127.0.0.1:0 and reports the allocated port. A later bind race is a
# SETUP failure (docker run/compose up fails loudly), never a silent pass.
itest_free_port() {
  python3 -c 'import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()'
}

# --- registry-driven cleanup ------------------------------------------------------
# Removes ONLY recorded resources whose live identity still matches the
# creation provenance recorded for them: container/network Docker IDs, volume
# ownership tokens. There is deliberately NO project label scan: a live
# `label=com.docker.compose.project=<p>` match is membership, not creation
# proof, and must never grant deletion authority (S5C-02). Anything else —
# pre-existing, replaced, hijacked names, unknown or empty identities — is
# left exactly where it is. Never prunes, never globs, never forces.
itest_cleanup() {
  [ -n "${ITEST_OWNED:-}" ] && [ -f "${ITEST_OWNED:-/nonexistent}" ] || return 0
  local kind name ident cur rc=0
  # Containers first (they hold volumes/networks), then the rest. Registry
  # order is creation order, so filter by kind per pass. 'project' entries
  # are reservation markers only — no pass, no deletions, by design.
  for pass_kind in container volume network image; do
    while IFS=$'\t' read -r kind name ident; do
      [ "$kind" = "$pass_kind" ] || continue
      case "$kind" in
        container)
          # Remove by the RECORDED ID, never by name: if the name were
          # re-occupied between the identity check and the rm, the ID-targeted
          # rm fails (leak) instead of deleting the unknown occupant.
          cur="$(docker inspect --type container -f '{{.Id}}' "$name" 2>/dev/null)" || continue
          [ "$cur" = "$ident" ] || continue
          docker rm -f "$ident" >/dev/null 2>&1 || rc=1 ;;
        volume)
          # identity = creation-time ownership token. A same-name replacement
          # cannot carry it; an empty recorded token fails closed.
          [ -n "$ident" ] || continue
          cur="$(itest_vol_token "$name")" || continue
          if [ -z "$cur" ] || [ "$cur" != "$ident" ]; then continue; fi
          docker volume rm "$name" >/dev/null 2>&1 || rc=1 ;;
        network)
          # Same ID-targeted removal as containers (SOLI-02).
          cur="$(docker network inspect -f '{{.Id}}' "$name" 2>/dev/null)" || continue
          [ "$cur" = "$ident" ] || continue
          docker network rm "$ident" >/dev/null 2>&1 || rc=1 ;;
        image)
          docker rmi "$name" >/dev/null 2>&1 || true ;;
      esac
    done < "$ITEST_OWNED"
  done
  return "$rc"
}
