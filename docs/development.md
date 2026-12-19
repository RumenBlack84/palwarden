# How Palwarden is developed and tested

Palwarden is developed with AI assistance. Assistants help explore designs,
draft implementation plans, write and revise code and tests, investigate
failures, review changes, and write documentation. The maintainer sets the
project direction, decides what trade-offs to accept, and makes release and
production deployment decisions.

## How we check the work

- **Design and review.** For substantial changes, we write a specification
  before implementation, then review the specification and implementation
  plan in separate sessions. Reviewers check claims against the source and
  record what was fixed and which checks remain open. Review is not a
  substitute for running the code.
- **Repeatable checks in CI.** Lint, unit tests, and Docker integration tests
  cover different failure modes. Integration tests use real containers with
  fixture servers; a passing run does not mean the real game was exercised.
- **Real-game checks where they matter.** The opt-in live tier runs on
  disposable data. It checks behaviors such as reopening a restored world and
  preserving saves through shutdown, which a fixture server cannot prove.
  Skipped or unrun checks are not counted as passes.

See the [test tiers and commands](tools.md#test-tiers). For examples of how
review findings become tests and fixes, see the
[verified updates plan](superpowers/plans/2026-12-16-verified-updates.md) and
[Docker release blocker plan](superpowers/plans/2026-12-17-docker-release-blockers.md).
