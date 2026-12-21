# Shorten CI without weakening lifecycle coverage

## Baseline

At `d45e5e2255877bb97f31e754b527e911ea635fd2`, twelve recent hosted CI runs had medians: lint 26 s, units 275 s, Docker job 1122 s. PR #36 and its merge run repeated units in the Docker job (284/247 s) and then ran Discord wake (444/418 s), core Docker (93/84 s), idle/knock (219/207 s), persistence (39/32 s), and update/apply (31/24 s). Treat runner queue, image builds, and suite execution separately. No projected runtime is a measured result.

## Changes

1. Preserve `Unit tests`, `Lint (shellcheck + python)` and `Integration tests (Docker)` required check names. Run Discord wake, idle/knock and core Docker (the remaining three suites) on distinct runners in parallel. The original integration check becomes an always-evaluated gate that fails on any shard failure, cancellation or unexpected skip. Preserve existing local runner behavior; add explicit integration-only selection and a test that all current integration suites run exactly once across shards and a newly discovered suite cannot disappear silently. Tagged releases run equivalent full coverage on the exact tagged commit before any package write; preserve publication, latest-promotion, and GitHub release ordering. Avoid glob-based docs-only skipping, cache policy changes and runtime production changes in this pass.
2. Replace fixed readiness waits with bounded checks of the event actually needed by the next assertion, or trigger that event with existing fixture controls. Assert observed completion and emit targeted diagnostics on timeout; never treat a timeout as a pass. For the Discord concurrency matrix, a terminal receipt covers only its own work: prove all participating controller/queue and UDP paths have settled before asserting exact start counts; retain the wait if an equivalent completion barrier cannot be observed. Use smaller cooldown values only in isolated fixtures where cooldown duration is not the tested property and preserve distinctions between first boot, recreation, expiry and replay. Preserve the paused-publication expiry race with real elapsed time and explicit synchronization; do not substitute a pre-aged receipt for that race. No global clock spoofing, production timing changes or secret use.
3. Replace the idle suite's 70-second stale-sampler wait by pre-aging a valid row only in the assignment-owned fixture DB after confirming the sampler is stopped; preserve validity, a coherent empty interval, and the current run identity. Prove the relevant endpoint is still healthy, the real idle watcher specifically reports stale evidence, and the service stays up. Preserve a separate genuine elapsed idle eligibility case, including no premature stop, final polling, and host-published UDP wake. Do not modify the shared Docker daemon's time or use production state. Other sleeps proving a negative over an actual lease/permission/race interval must remain or be replaced by equivalent stimulus plus observable processing, not a one-shot check.

## Acceptance

- Map every removed wait to its equivalent stimulus and observable; list retained safety windows with rationale. No scenario deletion, lowered production defaults, weakening of guards or fallback to mocks for the actual Docker lifecycle assertions.
- Verify job selection and aggregate behavior on failure/cancellation/skips without publishing. Run real Docker suites on isolated/approved runners; reproduce the stale and wake-race assertions and preserve the existing fixture custody checks. Publish no tags and do not touch real worlds or Discord.
- Compare before/after per-scenario and per-job elapsed time and total runner time across comparable CI runs. Report point measurements separately from projections and do not claim a speedup before runtime evidence. Report any blocked check explicitly.

## Review

Independent spec review pending before deriving and independently reviewing an implementation plan. A docs-only fast path and caching may follow independently once the split and timing deltas are proven.
