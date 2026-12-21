# Discord wake — verification history

For installation, see the [setup guide](discord-bot-setup.md). Numbered setup and topology references in historical records refer to the [operations reference](discord-bot-operations.md).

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