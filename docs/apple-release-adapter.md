# Dictate Apple release adapter

Dictate runs the installed Apple launcher on the Mini. The project owns
qualification, publication and readback. GitHub Actions are retired for Apple builds.

## Entry point

The app-owned command is:

```sh
/bin/bash scripts/forit-mini-release.sh BUILD
```

`BUILD` is a required positive integer. `BUILD --plan` reads source metadata and
prints a plan without native commands, network requests, credential probes or
file writes. `BUILD --check-only` runs the 196 synthetic Swift checks through the
same inherited native job. `--upload` is rejected: Dictate's established channel
is a Developer ID signed, notarized DMG, not TestFlight or an App Store upload.

The registered source repository is `for-Dictate-build`. Push the exact reviewed
source there. Verify that the GPL public fork has the same release SHA before
signing. Keep the private DMG out of both repositories.

Plan each job first. Use the exact PR head for qualification, then verify the
merged source and use its full SHA for release. Supply the intended positive
build number even for the unsigned check. The check reserves no number.

```sh
forit-build-submit apple --app for-Dictate --commit "$HEAD_SHA" --platform macos-check --build "$BUILD"
forit-build-submit apple --app for-Dictate --commit "$HEAD_SHA" --platform macos-ui-check --mini-gui-guest
forit-build-submit apple --app for-Dictate --commit "$MERGE_SHA" --platform macos --build "$BUILD" --receipt-reference "$ITEM"
```

Verify the plan's source, adapter and inputs. A refused plan stops that job.
For each qualified plan append `--execute` once and preserve the returned job ID.
Require the native checks, installed light and dark captures, independent
review and fixed-corpus comparison before release. For replay signing check
that the registered input matches the new unsigned binary by path, size and
SHA-256. Never sign a previous run's input.

## Existing host and identity contract

The outer launcher acquires `/Users/Shared/ci-runner/ci-runner-job-slot.sh`, begins
`/Users/Shared/forit-gate/mini-gate.sh`, and supplies `FORIT_GATE_RUN`. Its run must
have the installed `lane` marker. The app joins that run and does not begin/end
another one. `~/bin/xcodebuild` remains the installed slot-aware compiler wrapper.
The outer job owns final process-group cleanup, Common end, artifact copy and
source cleanup. The app and its Swift test child keep the inherited process group.
On timeout the app fails, retains compiler inputs under its output, and leaves
verified owned-process cleanup to that outer owner; it never signals guessed PIDs.

The adapter supplies the established Developer ID identity name, team
`UUSSWWML2A`, notary key ID `78ND83SSBB`, issuer
`b21bbf92-e667-43f9-b358-29908a814489` and existing local key path
`~/AppleCerts/AuthKey_78ND83SSBB.p8`. Values can be supplied by the approved host
environment; key contents never appear in source or receipts.

The launcher supplies `FORIT_CODESIGN_KEYCHAIN` for this job only. Do not
pass a caller-selected path. The core checks the identity with
`security find-identity`. Missing signing material stops the release.

## Build numbers and exact source

The outer launcher fetches a depth-one checkout, so commit count is not a build
number. The explicit argument becomes `FORIT_BUILD_NUMBER`, Xcode's
`CURRENT_PROJECT_VERSION`, the DMG name and the receipt. The built app's actual
`CFBundleVersion`, bundle identifier and version must match before signing.
No Actions run number or shallow-history count is used.

Read the latest signed release and installed app receipts, then choose a
higher build number. This channel has no App Store build allocator.

The core requires a clean checkout including untracked source, checks the exact
staged HEAD, and retains the public-commit HTTP check formerly in the workflow.
This public-source API read does not schedule builds through GitHub Actions.

## Private distribution input

The launcher passes two pipe descriptors in `FORIT_DICTATE_CAPABILITY_READY_FD`
and `FORIT_DICTATE_CAPABILITY_INPUT_FD` and pins the first 12 lowercase SHA-256
digits in `FORIT_DICTATE_CAPABILITY_FINGERPRINT`. The adapter transfers control
to its Python supervisor before the first host command. The supervisor removes
all three variables, disables core dumps and keeps the pipes out of child
processes. Planning and standalone checks take no private input.

The prepare stage must finish the build and verify the app before the supervisor
writes `DICTATE-CAPABILITY-READY-1` plus LF and closes the ready pipe. The
launcher has 90 seconds to deliver one frame with a four-byte big-endian length,
32 to 256 ASCII bytes and EOF. The supervisor verifies the product key format
and pinned digest, closes the input and writes the grant directly into the
staged app's Resources. The signing stage runs only after that succeeds.
Failure ends this attempt. There is no host-file or key-value fallback.

The resulting DMG contains a revocable dictionary-only grant. Keep it in the
private distribution channel. Retained evidence excludes the app resource,
raw private input and temporary notarization archive.

## Required checks and retained evidence

The release keeps this sequence: exact 196 synthetic tests and a genuine producer
fixture; pinned Whisper framework build; SDK package resolution and genuine
`Package.resolved`; frozen package versions during the app build; zero compiler
exit plus build-success marker; actual app bundle/version/build and no upstream
Sparkle feed; deepest-first nested signing followed by hardened-runtime app
signing; strict signature/team and entitlements; app notarization Accepted,
stapling/validation and Gatekeeper assessment; signed DMG with the same independent
notarization/stapling/assessment; final DMG SHA-256 and public source attribution.
The native checks use the same ForITCommon revision as the app package lock.

The core's exit trap emits `build/forit-release/release-evidence.log`: a structured
receipt containing the selected raw test, fixture, genuine resolver, actual
bundle, signing, entitlements, Apple notary and assessment records with hashes.
This file uses `.log` because the common launcher's current collector only keeps
`.log`, `.dmg`, `.sha256`, `.ipa` and `.pkg`. The DMG, checksum, compiler/test,
toolchain and stapler logs are also retained separately. No credential files are
in the collector's allowlist. A missing required record makes a nominally
successful core fail; partial failure records never claim a shipped release.

Later acceptance requires the common receipt's exact app/commit/platform/build/
upload/job tuple, successful adapter, verified process and gate cleanup, complete
artifact copy and source cleanup, followed by app-owner verification of the DMG
hash, actual bundle build and both Apple Accepted receipts. An exit code alone
is not migration proof. Do not retry an unknown notarization/job without reading
its existing submission and cleanup state.

## Private distribution

Check the launcher result for a zero remote exit and
`adapter_and_cleanup_verified`. Match the release receipt to the merge SHA,
build, bundle ID and verified DMG checksum. Use the Jamf auto-update route
only for an authorized fleet release. Check the installed and running build
on each target Mac and compare the current publication digest and aggregate
term count with Support. Keep publication contents private.

## Unsigned full-app compile

`/bin/bash scripts/forit-mini-compile.sh` (or `--plan`) only prints a plan. The
registered, exact-source `macos-compile` route runs it with `--execute` in
the existing slot/Common job, using Xcode 27.2 Release, both arm64 and x86_64,
the committed package lock/netrc resolver and existing pinned Whisper helper.
It allocates no build number and performs no signing, packaging, install or app
launch. It requests error continuation with the installed IDEFoundation setting
`-IDEBuildingContinueBuildingAfterErrors=YES`; a read-only Xcode27.2/27B52 probe
found that key and accepted its argument, while the similarly named
`-continueBuildingAfterErrors` option was rejected. Actual continuation after a
compiler failure is unrun, and dependency failures can prevent later diagnostics.
Full logs and `build/forit-compile/receipt.json` retain actual exits, all observed
error lines, exact source/pin hashes and genuine `lipo` architecture output.
Missing evidence, any error or nonzero exit fails; timeout leaves process exit
unknown and cleanup to the shared launcher. Check the plan against the commit, adapter, evidence helper and
`scripts/forit-whisper.sh` hashes before execution.
