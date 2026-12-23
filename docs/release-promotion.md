# Numbered publication and stable promotion

Ordinary PR CI never publishes packages or creates releases. A review, PR
approval, or successful CI run is **not** permission to publish or promote.
Numbered publication and stable promotion each need separate maintainer authority.

## 1. Publish numbered images

Prepare the dated `CHANGELOG.md` entry before creating an authorized canonical
`vX.Y.Z` tag. The Release workflow tests that exact source (unit tests and all
three Docker integration shards), then builds and anonymously verifies only:

- `ghcr.io/rumenblack84/palwarden:X.Y.Z`
- `ghcr.io/rumenblack84/palwarden-discord-bot:X.Y.Z`

It refuses existing numbered tags. It does **not** move `latest` or announce a
GitHub Release. After both digest readbacks, it atomically creates a mode-0600
`release-receipt.json` and uploads an immutable artifact named
`release-receipt-RUN_ID-ATTEMPT`. The public receipt contains only schema version,
repository, tag ref, source commit, version, run identity and package/digest pair.
Record the successful run ID, attempt and artifact ID; preserve the receipt.

If either numbered push succeeded but receipt creation/upload or the attempt
failed, stop. Those numbered tags remain immutable. Do not reconstruct a receipt
manually or rerun a publisher to overwrite them. That attempt is ineligible for
promotion; obtain separate operator remediation authority or use a fresh version.
Expired/deleted artifacts are not reconstructed either.

## 2. Qualify the distributed pair separately

Keep the prior stable pair while rehearsing the new numbered images. On approved,
disposable infrastructure, pull **both images by their registry manifest digest**
and exercise the distributed pair, including the intended server/bot setup,
health, configuration and persistence/lifecycle behavior relevant to the release.
Retain the exact tag, source commit, two manifest digests, run/attempt/artifact
identity, commands, results and operator approval in your qualification record.
Do not put credentials or private infrastructure/evidence paths in public notes.
A manifest digest is neither a Docker configuration image ID nor a Git commit.

The promotion confirmation is a human attestation of this rehearsal, not an
automated claim that the workflow ran real-world qualification.

## 3. Promote only with explicit authority

Invoke **Promote verified release** manually on protected `master`, which must
still be the repository's current default branch. Missing protection evidence,
changed default branch or a fork fails closed. No protection-setting changes are
performed. All ten dispatch inputs are required:

1. Successful numbered Release run ID.
2. Exact successful run attempt.
3. Receipt artifact ID.
4. Target tag `vX.Y.Z`.
5. Qualified main manifest `sha256:…` digest.
6. Qualified bot manifest `sha256:…` digest.
7. Known predecessor numbered version `X.Y.Z`, numerically below the target.
8. Predecessor main manifest digest.
9. Predecessor bot manifest digest.
10. Qualification confirmation, exactly `tag main_digest bot_digest` with single
    spaces and full values, for example `vX.Y.Z sha256:… sha256:…` (not abbreviations).

Preflight checks the canonical successful tag workflow attempt, workflow identity,
current tag commit (including annotated tags), immutable artifact association,
bounded receipt ZIP, exact receipt fields and anonymous numbered digest readbacks.
The alias publisher independently repeats those checks before writing. The release
job has contents-write but no packages-write permission; the alias publisher has
packages-write but no contents-write permission. Shared workflow-level concurrency
serializes ordinary numbered publication and promotion, not unrelated external
registry writers. Out-of-band drift is a refusal, not authority to overwrite it.

## Partial promotion and retries

GHCR's two alias updates are **not atomic**. The bot alias moves first, with pair
readback after each update. Allowed observed pairs, with unchanged predecessor and
target inputs, are only `(prior main, prior bot)`, `(prior main, target bot)`, or
`(target main, target bot)`. Missing aliases, unrelated drift and reverse partial
state refuse without alias writes. There is no implicit first-release bootstrap.

After a failed alias write/readback, retain the exact inputs and receipt, inspect
the actual pair, and obtain retry authority. A retry with the **same** inputs
revalidates provenance, skips correct aliases, and completes only the missing
transition. Do not rebuild or move a numbered tag. After complete-pair verification,
the dependent announcement job rechecks source, protection and the pair before
creating release notes. If announcement failed, retry unchanged inputs: an existing
same-tag non-draft/non-prerelease release is verified rather than recreated.
Unexpected drafts/prereleases are not silently edited.

Existing bootstrap/backfill workflows remain special-purpose tools requiring their
own authorization. They are not an alternative promotion path for ordinary versions.
Local tests substitute all external boundaries; hosted ordinary PR CI, independent
final-delta review and separately authorized disposable qualification remain gates.
