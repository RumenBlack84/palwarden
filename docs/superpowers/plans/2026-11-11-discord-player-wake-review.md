# Discord player wake — historical implementation plan review

An independent review accepted a specific pre-merge draft of the implementation plan with no blockers and three non-blocking refinements. This is a public summary, not the original review record. The review applied to the draft snapshots, not the edited public documents or the code that later merged in [PR #24](https://github.com/RumenBlack84/palwarden/pull/24).

The reviewer accepted the planned lifecycle, job and receipt persistence, CLI, sidecar, and Docker verification sequence. They checked the proposed dependency pins against package metadata and adapter source references; this was not an installed-dependency, image, or advisory audit.

| ID | Review refinement | Expected evidence |
| --- | --- | --- |
| SUG-01 | Keep wake credentials out of TCP panel authentication. | A credential accepted at the Unix wake socket cannot read panel, configuration, token, or job routes over TCP. Existing panel authentication and request protections still work. |
| SUG-02 | Protect the daemon's lifetime lock separately from its socket. | The bot UID can connect to the socket but cannot open, lock, or replace the daemon's private lifetime lock. The daemon can restart normally. |
| SUG-03 | Reset service enablement before evaluating configuration. | Enabling and then disabling wake across a restart leaves no stale service marker or listener; disabled and external configurations stay off. |

These were acceptance criteria, not recorded test passes. The underlying review did not execute unit, Docker, Discord, or real-game checks. See the [historical plan](2026-11-11-discord-player-wake.md) and [current setup guide](../../discord-bot-setup.md).
