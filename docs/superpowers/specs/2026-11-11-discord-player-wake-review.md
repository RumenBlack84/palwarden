# Discord player wake — historical design review

The first independent review requested changes. A later independent review accepted the revised design for SPEC-01 through SPEC-04 and recorded the additional clarifications below. This is a summary of historical findings, not an attestation that the current specification is byte-identical to a reviewed draft or that deployment tests ran.

| ID | Finding | Design disposition |
| --- | --- | --- |
| SPEC-01 | Shared networking weakened the separation between the bot and game REST management. | Separate the bot's network namespace, keep game REST unpublished, and give the bot a narrowly scoped Unix wake socket and credential. This does not imply that a host-published and independently authenticated WebUI is unreachable. |
| SPEC-02 | Wall-clock changes could undermine freshness checks. | Bind persisted wake jobs to a boot ID and an elapsed-time deadline. Check freshness at worker execution and again at the final start boundary. |
| SPEC-03 | Publication and recovery ordering needed an explicit contract. | Use shared exclusion and immutable intent, publish without overwriting an existing job, and preserve unknown outcomes when authoritative evidence is missing. |
| SPEC-04 | The outstanding wake slot's scope was ambiguous. | Coalesce eligible bot wakes only; do not adopt or disclose administrative jobs. Preserve exact replay and per-player/aggregate quota semantics. |
| SPEC-05 | Structured responses alone did not cover raw job-output storage. | Require safe structured results and fixed codes across success, failure, and orphan handling. |
| SPEC-06 | Socket group inheritance was not sufficient evidence of access. | Set and verify socket ownership and mode explicitly, and test connection as the actual non-root bot user. |
| SPEC-07 | Lost-job and clock-related recovery needed an operator boundary. | Document offline recovery that does not reset quotas, acknowledge maintenance, or automatically start or stop the server. |
| SPEC-08 | The bot boundary did not imply isolation from same-UID processes inside the main container. | Document that limitation separately from the sidecar's credential restrictions. |

The design review established requirements, not runtime or production acceptance. See the [specification](2026-11-11-discord-player-wake.md), [plan review](../plans/2026-11-11-discord-player-wake-review.md), and merged [PR #24](https://github.com/RumenBlack84/palwarden/pull/24).
