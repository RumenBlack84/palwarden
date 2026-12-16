# Discord player wake — review and repair retrospective

This summarizes the durable lessons from the review and repair drafts for [PR #24](https://github.com/RumenBlack84/palwarden/pull/24). It is not an open repair plan or an independent verification report.

- **Separate replay from new admission.** An exact replay should return the existing receipt without charging quota or re-running mutable admission checks. Before coalescing a new request, reconcile any authoritative terminal evidence for the outstanding wake. If the supervisor may have accepted a request before timing out, preserve the unknown result rather than retrying or reporting a definite refusal.
- **Bound the service where it owns resources.** Use an overall shutdown deadline and enforce resource limits at acquisition. Keep boolean flag parsing consistent between the entrypoint and service so they agree about whether the service should run.
- **Test the actual caller boundary.** A logged assertion failure is not a control-flow barrier. Exercise the actual refusal path and show that a refused precondition never reaches the protected operation, while a valid precondition reaches it. Use fixtures that satisfy unrelated prerequisites, including valid wake fences, so a test cannot pass by refusing for the wrong reason.
- **Prove fixture ownership before use and cleanup.** A Docker name or project label is not a creation identity. Track the identity of resources created by the fixture, check it again before attaching or removing them, and do not adopt replacements. Verify ordinary process exit as well as isolated cleanup helpers: when inspection is inconclusive and a resource is retained, its name and available ownership evidence must remain accessible after scratch cleanup.

Keep host/stub checks, disposable Docker runs, real Discord interactions, and real-game readiness distinct. Evidence at one tier does not establish a result at another.
