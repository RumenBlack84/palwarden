# Docker-only Systemd Cleanup Implementation Plan

> **Historical record:** This plan describes the Docker-only cleanup shipped in PR #26. It is not a current installation or migration guide. See the completion record below.

**Goal:** Retire native Palwarden installation, packaging, and host lifecycle support without changing Docker behavior.

**Architecture:** Docker remains the sole Palwarden deployment, with embedded and external modes unchanged. Keep s6 and the in-image `systemctl`/`sudo` adapters: they are Docker dependencies, not native deployment support.

**Tech Stack:** Bash, Python, Docker Compose, s6-overlay, GitHub Actions.

**Basis:** [Reviewed Docker-only migration spec](../specs/2026-11-03-docker-only-migration.md#4-v030-removal-sweep), scoped here to repository cleanup. HEAD `6287b8e` includes the idle/knock and Discord wake merges. Production changes, migration rehearsal, package uninstallation, release tagging, and live tests were outside the implementation scope. Preserve historical specs, previous changelog entries, and original-export records. The spec's release/migration preconditions are separate from this branch's code gate and are not claimed as met here.

---

### 1. Establish baseline and keep Docker coverage

- Audit `tests/run.sh`, the integration fixture ownership/teardown in `tests/lib/integration.sh`, and `.github/workflows/ci.yml`. Record exact commands, exits, and skips. Run the unit baseline in an owned clean source snapshot/scratch, using a private Python cache, integration/live flags off, and a scratch ancestry accepted by the restore guard. The daemon is reachable, but that alone does not approve shared-host fixture allocation; use an audited disposable daemon or authorized CI for Docker runs.
- Preserve tests for the s6 shim fallback, wanted-down vs. crash-backoff, unknown supervision, lifecycle-lock FD inheritance, graceful stop/apply/start ordering, REST readiness and error classification. Add or adapt tests for Docker-only dispatch using owned s6 fixtures, with no `PALWARDEN_CONTAINER` set if removing that switch. Demonstrate that fake host `systemctl` is not queried by the lifecycle state classifier and missing/unknown s6 refuses wake rather than authorizing startup. Do not confuse that with `_start_service`, which still intentionally uses the Docker shim and passes the lock FD. Run the focused tests against the baseline before edits, then against the candidate.

### 2. Remove native distribution and its tests

- Remove `systemd/`, `needrestart/`, `packaging/`, `install.sh`, `tests/unit/test_install_plan.sh`, and `sbin/palworld-launch-watch` (its sole runtime caller is the retired launch-watch unit). Remove only the native-unit assertions from `tests/unit/test_player_stats.sh`; keep functional coverage. Adjust `tests/lint.sh`'s shell inventory to remove the deleted paths. Do not delete `config/` as a unit: backup and parser tests still use templates there. Keep `palworld-api-stop` as an explicit REST command; remove native deployment examples, not the utility or its notify coverage.
- In `.github/workflows/release.yml`, remove the `packages` job, nFPM pins, package artifact download and `dist/*` release arguments. Make `docker` depend on `tests`, and `release` on `tests` and `docker`; preserve the changelog gate, existing image publishing and release tagging behavior. Parse the workflow and verify every `needs` item resolves and no package artifact consumer remains. Do not trigger the release workflow.

### 3. Remove host-specific lifecycle branches, not the Docker adapters

- Keep the s6 implementations in `sbin/palworld-graceful-stop`, `sbin/palworld-graceful-restart`, and `lib/palwarden_lifecycle.py`; remove the native fallback. Preserve external-mode refusal and the existing s6 wait, readiness, lock, maintenance marker, and save behavior. Keep `PALWARDEN_CONTAINER` present until a repository-wide scan verifies no remaining consumer; then remove its Dockerfile setting and stale test flags together. Preserve real test seams such as `PALWARDEN_SYSTEMCTL_BIN` where a consumer uses them. Adapt `tests/unit/test_knock.sh`, `tests/unit/test_api_exit_codes.sh`, `tests/unit/test_graceful_restart.sh`, `tests/unit/test_enrollment.sh` and any lifecycle/wake fixture that currently reaches systemd rather than s6 with the flag unset.
- Keep `docker/shims/{systemctl,sudo}`, their tests, and `palworld-update`, `palworld-restore`, `palworld-status`, `palworld-idle-watch`, `palworld-memory-watch`, `palworld-service-events`, and `palworld-config-snapshot` shim callers. Fix stale wording, not their supervisor contracts. Preserve cgroup/no-container-memory-limit coverage (unlimited Docker still needs host-memory fallback). No s6 service-bundle, Compose mount, credential, state migration, or wake-policy changes in this sweep.

### 4. Rewrite current documentation and preserve migration history

- Lead `README.md` and `docker/README.md` with Compose and the embedded/external distinction. Remove native installation instructions; retain the backup-before-upgrade warning and security notes, matched to actual Compose publication defaults. Update `CLAUDE.md`, `docs/architecture.md`, `docs/tools.md`, `docs/config-tools.md`, `docs/palworld-service-runbook.md`, `docs/backlog.md`, and any remaining active guides found by search. Mark `docs/docker-roadmap.md` historical or remove its status as active guidance. Add the breaking removal to `CHANGELOG.md` under Unreleased; do not invent a version/date.
- Keep the runbook's legacy cutover/rollback instructions clearly labeled as migration-only, using the last native release for native operations; preserve section anchors or repair inbound links when moving sections. Do not treat the historical spec's cutover steps as freshly verified. Verify live paths in public templates/entrypoint before documenting them; do not read real env/credential files. Scan remaining references to removed paths, `systemd`, `systemctl`, and `bare metal`; allow only intentional in-image shim references, historical context, and clearly labeled migration notes.

### 5. Verify before merge

- Run focused tests first, then `./tests/run.sh` and `./tests/lint.sh` using the project's pinned ShellCheck on an isolated fixture; `git diff --check`, relative-link checks of affected docs, static release dependency check, and synthetic Compose renders for embedded, external and Discord overlay. Use unique fixture projects/volumes and inspect effective configuration before allocation. Do not run real-world reset, production maintenance, or Discord registration.
- Require `./tests/run.sh --integration` on an approved disposable daemon or exact-head CI. Check which suites and opt-in paths actually ran: verify embedded/external behavior, saved config/backup persistence, update/apply, Discord wake fencing and recreation, and preserve the idle/knock fixture's explicit `KNOCK_ENABLED=true` seed and persisted-setting assertion. Report skipped suites as skips, not passes. Do not claim real-game or release-workflow verification from these checks. Obtain independent review of this plan before implementation and of the final diff before proposing merge.


### Independent plan review disposition

- Approved with corrections against `6287b8e`. Keep the health report, lifecycle Bash helper and both REST wrappers; preserve §14–18 runbook anchors and the referenced §3 and §11 topics; remove obsolete `.dockerignore` entries and scope GHCR write permission to the image job.
- Keep the legacy migration and release readiness gates visible. Do not merge/tag until the migration/rehearsal and stable-operation prerequisites in the migration spec are confirmed, or the maintainer explicitly accepts early removal. This branch does not establish those facts.
- The final independent source review found no functional regression in tracked diff `76ca85ec818ca046d3b394338cb744a429fac131c533c84a6eeed54026ce4ca4`; its doc/comment findings were applied. It identified two inherited s6 behaviors for separate follow-up: restart can proceed to apply after a failed down wait, and graceful stop has no explicit wait timeout.
- Local unit runner: 54 of 56 suites passed, with both restore suites refused by the same group-writable scratch ancestor observed on unchanged `HEAD`. A separate isolated run passed restore enrollment (14/14), and a paired isolated restore-apply run had identical baseline and candidate results (241/245 each; secondary-group ownership checks failed). These are not full unit acceptance. ShellCheck 0.10.0, Python syntax, release job wiring and embedded/external/Discord Compose renders passed.
- At this stage, clean unit results and full Docker integration were still pending; see the completion record below. Production and the real-game suite are outside this change.

### Restore fixture follow-up

- The restore fixtures now reject untrusted scratch ancestry before creating fixtures, support `PALWARDEN_RESTORE_TEST_TMPDIR`, and use a consistent fixture umask. The sticky-parent test exercises a real sticky directory under the owned test tree and checks that the world was replaced. The native secondary-group assertion is retained; an unmapped overflow GID no longer enters that test case. Restore production code and its guards did not change in this follow-up.
- The initial local scratch root was rejected immediately by both suites, as expected. Both passed in private scratch inside an isolated namespace: restore apply 241 assertions, restore enrollment 14. The namespace did not exercise the foreign-owner, non-root permissions, or secondary-group variants. ShellCheck 0.10.0 and `git diff --check` passed.

### Completion record

[PR #26](https://github.com/RumenBlack84/palwarden/pull/26) merged as `007c5af` after [exact-head CI](https://github.com/RumenBlack84/palwarden/actions/runs/49884077376) passed lint, unit tests, and Docker integration. The maintainer explicitly accepted early removal during prerelease rather than waiting a week. This was a decision to waive that waiting period, not a claim that it had elapsed.

The inherited s6 stop and restart behaviors noted above were addressed separately in [PR #27](https://github.com/RumenBlack84/palwarden/pull/27).
