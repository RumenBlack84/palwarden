# Discord player wake — historical implementation plan

This is a public edition of the November 2026 plan for [issue #23](https://github.com/RumenBlack84/palwarden/issues/23), not a reproduction of the reviewed draft. The implementation merged in [PR #24](https://github.com/RumenBlack84/palwarden/pull/24). For deployment and recovery, use the [Discord bot setup guide](../../discord-bot-setup.md). The steps below record the intended implementation and test sequence; they do not certify test results or prescribe new work.

## Goal and design

Let eligible Discord players request that a single embedded Palworld server start without giving players or the bot administrator access. The opt-in sidecar handles guild-scoped `/wake` interactions and replies privately. It uses a dedicated Unix socket and wake-only credential. The service records admission and receipts in SQLite and submits to the existing job worker and lifecycle start path, rather than adding another start controller. See the [design specification](../specs/2026-11-11-discord-player-wake.md) for the detailed contracts.

## Implementation sequence and acceptance targets

| Stage | Planned change | Acceptance target |
| --- | --- | --- |
| S0 — Baseline | Inventory lifecycle callers, fixture inputs, and test coverage before editing. | Separate inherited failures from regressions. Use disposable fixtures and synthetic credentials. |
| S1 — Lifecycle and outcomes | Share versioned boot-ID and elapsed-time fences across the wake job, local helper, and final start decision. Produce bounded, typed outcomes. | Refuse expired, cross-boot, or invalid requests at execution. Preserve maintenance and global cooldown. Do not equate process start or an exit code with verified readiness. |
| S2 — Admission and receipts | Persist replay, quota, immutable intent, and outstanding bot wake state. Publish jobs durably without replacing an existing job. | Exact replay returns the original receipt without another charge. Eligible distinct requests can coalesce after quota checks. Ambiguous publication or completion stays unknown rather than triggering another start. State survives container recreation. |
| S3 — Wake socket | Add a bounded, authenticated service for wake and receipt status only. Define offline operator recovery. | The wake credential does not grant TCP panel or game REST access. Unknown or foreign requests do not disclose receipts. Private input and raw diagnostics stay out of job output and logs. Recovery does not reset quotas or automatically start the server. |
| S4 — Discord adapter | Verify guild, member, and optional selected-role policy before requesting a wake. Acknowledge privately and poll within a deadline. | Unauthorized interactions cause no wake-service call. Uncertain delivery is not retried as a new operation. Cancellation after submission stops local polling, not the server-owned job. |
| S5 — Packaging | Package an opt-in, non-root sidecar with separately mounted scoped credentials and read-only socket-directory sharing. | Verify actual socket permissions and the credential boundary in a disposable deployment. Test disabled and external modes and persistent state across recreation. Separate networking is not proof that every host-published port is unreachable. |
| S6 — Documentation and handoff | Document registration, access policy, rotation, outcomes, safe disablement, and recovery. | Check operator steps against the implementation. Report host tests, Docker fixtures, live Discord checks, and real-game checks separately. |

The planned method was to demonstrate each behavioral failure with a targeted regression before repair, then verify the same acceptance property on the corrected code. Use real persistence and caller boundaries where those are the properties under test. For review refinements and follow-ups, see the [plan review](2026-11-11-discord-player-wake-review.md) and [repair retrospective](2026-11-11-discord-wake-retrospective.md).
