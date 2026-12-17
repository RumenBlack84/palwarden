# Verified Palwarden updates

## Scope

Correct two release-blocking behaviors on `master` at `1483458`: the managed updater can report success after REST readiness timed out; embedded boot can fall through after every SteamCMD attempt failed if an old launcher exists. Keep Docker defaults, retries, Compose layout, scheduled update opt-in, standalone REST API, and existing lifecycle serialization. This change does not run SteamCMD or restart anything in production, publish a release, or change public images.

## Managed update

- Preserve the read-only `--check` contract (0 current, 10 available, failure for metadata error) and no-op path. Keep SteamCMD as the existing service account and do not recursively change volume ownership. Before any installation or start, use the existing lifecycle lock and confirmed-down contract. Keep a sleeping game down after installation.
- A successful install requires SteamCMD success and a readable local app manifest for app 2394010 reporting the expected positive build ID and a completed install, plus the expected launcher and game binary. Use the same narrow validator at bootstrap and after managed installs. Confirm the Steam manifest shape/flags against known source or real fixture evidence before fixing the contract; never infer a complete install from an old executable, a nonempty file, a SteamCMD success-looking log line, or a build ID alone. Treat unexpected post-update builds (including a depot change mid-run) as unverified, not success. Keep metadata parsing for check-only compatible with supported installs.
- If SteamCMD was allowed to mutate the install and then failed or produced unverified output, report the detected failure, leave the server down and wake fenced. An in-place SteamCMD failure is not a demonstrated rollback; do not auto-start potentially partial binaries. Provide safe operator recovery steps, including retry against known-good files or restoring an offline copy, without suggesting that bypassing the startup update check repairs a partial install.
- When the game was running before update, reuse the supervised startup/readiness contract introduced by #27, not a second readiness loop. Confirm process then configured local REST within a bounded startup budget. Explicit REST-disabled is a quick, truthful `readiness unverified` outcome, not a healthy assertion. Configured REST timeout or rejected/unconfirmed process start is nonzero, records no completion/success marker, and leaves wake fenced. If a game process started but readiness failed, leave it alone for diagnosis (no retry, stop, or force kill). Any retained metadata is sanitized and separates installed build from game readiness.

## Embedded boot update

- `UPDATE_ON_START=true`: keep the three attempts allowing for SteamCMD's first-run self-update, but an attempt only counts if the result and validated installed postcondition both pass. After exhaustion exit nonzero before seeding game config or selecting s6 services. An old launcher is not a bypass. Recovery is actionable and does not claim a known-good install without evidence.
- `UPDATE_ON_START=false`: retain the no-SteamCMD path and support preseeded fixtures/installs; document that disabling startup updates skips install verification by SteamCMD and is appropriate only for a known-good mounted install. Do not alter external mode.

## Evidence

- Red-to-green tests: apply success at desired build, stale/wrong/missing/non-complete manifest or missing binary despite rc 0, nonzero SteamCMD with partially changed existing tree, sleeping update stays down, running update with healthy/disabled/unready REST, and preservation of no writes after unconfirmed stop. Assert start counts, lifecycle marker and distinct success/failure output, not just calls.
- Bootstrap: owned fresh install and preseeded old install both fail before service selection on exhausted attempts; a retry can recover; exit 0 with stale/partial files alone is not enough; `UPDATE_ON_START=false` never invokes SteamCMD. Use disposable fake SteamCMD with no game download.
- Exercise ShellCheck, unit and Docker fixture integration. Label real-game/real-SteamCMD checks separately; run only in an approved disposable testbed. Independent spec review before implementation planning, independent plan review before code, independent final diff review. No production operations, git publication, tagging or merging are implied by this request.

## Independent spec review disposition

Independent review confirmed both false-success paths and the ability to reuse the #27 startup contract without changing the lifecycle lock. Adopt these resolutions:

- Validate immediate scalar keys under a unique `AppState` root, not nested matches. After SteamCMD, require `appid=2394010`, a positive decimal `buildid`, and `StateFlags=4` (the fully-installed flag alone; a combined mask may still signal incomplete work). The [Steam state enumeration](https://github.com/emily33901/SteamStructs/blob/master/EAppState.h) documents the flags; real SteamCMD acceptance stays a separate gate. Fail malformed, duplicated contract fields, unsafe reads, missing executables and unexpected builds. Managed apply compares with the observed remote build; startup has no captured target and accepts any validated installed build. Preserve metadata-only check behavior when no local manifest exists.
- Update the fake writer to emit a structured manifest and support silent failure modes. Test nested keys, duplicate keys, wrong app ID, invalid build ID, and non-complete or combined flags. No new third-party dependency.
- When startup succeeds with REST explicitly unconfigured, the managed updater returns 0 with a distinct readiness-unverified outcome. On a previously asleep game it returns 0 for a verified install without starting or probing the game. Never conflate either case with healthy REST.
- Exercise the boot decision through the actual entrypoint in a disposable Docker fixture with fake SteamCMD for fresh and existing volumes. Keep the production bootstrap path simple; do not introduce a test-only bypass for the validator.
