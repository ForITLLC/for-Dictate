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
file writes. `BUILD --check-only` runs the synthetic Swift checks, exactly as many as
`expectedTestCount` in `forit/integration-tests/sources.json`, through the same
inherited native job. `--upload` is rejected: Dictate's established channel
is a Developer ID signed, notarized DMG, not TestFlight or an App Store upload.

The app is built from this repository, `for-Dictate`. The launcher checks out the
reviewed commit of its main branch and passes that commit as `FORIT_SOURCE_COMMIT`.
The public-source check reads that same commit on the public fork before
anything is built, so a shipped app always names a commit a recipient can fetch.
The private packaging repository `for-Dictate-build` signs the replay tool and
serves private delivery only. Its commits are never an app's source commit and
nothing from it is pushed to the public fork. Keep the private DMG out of both
repositories.

Plan each job first. Open a pull request and wait for the project's Forgejo
checks to pass before merging it into `main`. After the merge, run the native
check on the current Forgejo `main` tips of `for-Dictate` and `for-Dictate-build`.
If the check fails, fix it in another pull request. Once it passes, use the
full SHA of the checked `for-Dictate` commit for release. Neither a plan nor
an unsigned check authorizes signing or delivery. Supply the intended positive
build number even for the unsigned check. The check reserves no number.

```sh
forit-build-submit apple --app for-Dictate --platform macos-compile --commit "$PRODUCT_MAIN" --packaging-commit "$PACKAGING_MAIN"
forit-build-submit apple --app for-Dictate --platform macos-check --build "$BUILD" --commit "$PRODUCT_MAIN" --packaging-commit "$PACKAGING_MAIN"
forit-build-submit apple --app for-Dictate --platform macos-ui-check --commit "$PRODUCT_MAIN" --packaging-commit "$PACKAGING_MAIN"
forit-build-submit apple --app for-Dictate --platform macos --build "$BUILD" --commit "$PRODUCT_MAIN" --packaging-commit "$PACKAGING_MAIN" --receipt-reference "$OWNER_REQUEST" --capability-fingerprint "$SUPPORT_SHA256_12"
```

Verify the plan's source, adapter and inputs. A refused plan stops that job.
For each qualified plan append `--execute` once and preserve the returned job ID.
Require the native checks, installed light and dark captures, independent
review and fixed-corpus comparison before release.

## Release phases

A release is two launcher calls of the entry point in the same checkout, with no
fetch or checkout between them. `FORIT_DICTATE_RELEASE_PHASE` chooses the phase
and both calls carry the same `FORIT_DICTATE_RELEASE_WORK`. The manifest
`forit/apple-release-adapter.json` lists the phases under `releasePhases`, and
`BUILD --plan` prints the same list with the environment of each phase.

`FORIT_DICTATE_RELEASE_WORK` is
`<checkout>/build/.forit-distribution.<name>/payload`. The launcher only chooses
`<name>`, one or more of `a-z`, `A-Z`, `0-9`, `_` and `-`.

| Phase | Needs | Refuses to start when it sees |
| --- | --- | --- |
| `prepare` | `FORIT_GATE_RUN`, the slot-aware `xcodebuild` wrapper, network for the public-source check | `FORIT_CODESIGN_KEYCHAIN`, `NOTARY_KEY`, either private input descriptor, the fingerprint, `FORIT_DICTATE_INPUT_SHA256` |
| `deliver` | `FORIT_GATE_RUN`, `FORIT_SOURCE_COMMIT`, `FORIT_CODESIGN_KEYCHAIN`, both private input descriptors, the fingerprint, `FORIT_DICTATE_RELEASE_JOB_ID`, `FORIT_DICTATE_PACKAGING_COMMIT`, `FORIT_DICTATE_INPUT_SHA256` | staging that prepare did not leave for this commit, or a prepared app that is not the one the launcher hashed |

Prepare compiles and runs fresh code, so it runs before any signing custody
exists. It creates the staging directory and `payload` itself, both mode 0700,
and refuses if the name already exists. It checks the clean tree and the public
commit, runs the synthetic checks, builds, verifies the app and writes
`payload/prepared` with the commit and the version. It sets no signing identity
or notary default and skips the identity, keychain and notary checks. When it
ends, `payload/image` holds `ForIT Dictate.app` and nothing else.

Deliver never compiles. The supervisor checks that the staging directory and
`payload` are real directories of the job user with mode 0700, reads `prepared`,
and refuses unless its commit equals both the checkout's HEAD and
`FORIT_SOURCE_COMMIT`. It then repeats the whole prepared-app check below. Only
then does it ask for the private input, install it and run the sign stage. The
sign stage refuses a tree or package lock that changed after prepare, and
refuses to start without the three bindings.

The staging directory is removed whole when prepare fails and on every exit of
deliver. If the launcher stops between the two calls, the launcher removes it.
A call with the private input and no phase, the former single call, is refused
before any command runs. So is a release call with no phase.

## Prepared-app proof

Between the two calls the launcher hashes the prepared app and binds it to its
job. It then runs this check before it creates or opens any keychain:

```sh
/usr/bin/python3 -I -B scripts/forit-package-dictionary-capability.py --verify-prepared BUILD
```

The check needs `FORIT_DICTATE_RELEASE_WORK`, `FORIT_SOURCE_COMMIT`,
`FORIT_GATE_RUN` and the three bindings:

| Variable | Value |
| --- | --- |
| `FORIT_DICTATE_RELEASE_JOB_ID` | `apple-for-Dictate-<first 12 of the product commit>-<12 lowercase hex>` |
| `FORIT_DICTATE_PACKAGING_COMMIT` | 40 lowercase hex, the packaging commit of this job |
| `FORIT_DICTATE_INPUT_SHA256` | 64 lowercase hex, the digest of `payload/image` defined below |

It refuses where `FORIT_DICTATE_RELEASE_PHASE`, `FORIT_CODESIGN_KEYCHAIN`,
`NOTARY_KEY` or any of the three private input variables is set, even to an
empty value. It takes no pipe, asks for nothing and changes nothing.

It accepts only when all of this holds:

- the gate run has its `lane` marker, `BUILD` is a positive integer and the
  bindings have the forms above, the job named for this product commit;
- the staging directory and `payload` are real directories of the job user with
  mode 0700 and `prepared` is a regular file;
- the commit in `prepared` equals `FORIT_SOURCE_COMMIT` and the checkout's HEAD;
- `payload/image` is a real directory that holds the real directory
  `ForIT Dictate.app` and no other entry;
- the digest of `payload/image` equals `FORIT_DICTATE_INPUT_SHA256`;
- `Contents/Info.plist` is a regular file reached through no link, its bundle
  identifier is `io.forit.dictate`, its `CFBundleVersion` equals `BUILD` and
  its short version equals the version in `prepared`.

On success it prints one line of JSON and nothing else, and exits 0:

```json
{"status": "READY", "jobID": "...", "productCommit": "...", "packagingCommit": "...", "inputSHA256": "..."}
```

On any refusal it prints nothing on standard output, one line on standard
error, exits non-zero and leaves the staging as it is. The launcher removes it.

Deliver runs the same check with the same variables before it signals for the
private input. It refuses without any one of the three bindings. Prepare
refuses `FORIT_DICTATE_INPUT_SHA256`, because no digest can exist before the
app is built, and does not read the other two.

### Digest of the prepared image

The digest is the SHA-256 of one JSON text. Both sides must produce the same
bytes.

- One row per entry below `payload/image`, at any depth. The image directory
  itself has no row, so the first row is `ForIT Dictate.app`.
- A row is `[path, kind, mode, value]`.
- `path` is relative to the image, its parts joined with `/`, exactly as the
  file system returns the names. No Unicode normalisation is applied.
- `kind` is `"file"`, `"dir"` or `"link"`. Any other kind of entry refuses.
- `mode` is the entry's own permission bits as a number, `st_mode & 0o7777`
  from `lstat`. A link's mode is the link's, not its target's.
- `value` is the lowercase hex SHA-256 of a file's bytes, the exact link text
  of a link, and the empty string for a directory.
- No link is followed, neither to list a directory nor to read a file.
- Rows are sorted by `path` in Unicode code point order.
- The text is the JSON array of rows with `,` and `:` as the only separators,
  no spaces and no final newline, every non-ASCII character written as a
  `\uXXXX` escape (a character above U+FFFF as its surrogate pair), encoded
  as ASCII.

In Python this is
`json.dumps(rows, ensure_ascii=True, separators=(",", ":")).encode("ascii")`.
Owner, group, times and extended attributes are not part of the digest.

## Replay builder

The launcher builds the replay tool from this repository before any signing
keychain exists:

```sh
/bin/bash scripts/forit-build-replay.sh OUTPUT
```

`OUTPUT` is an absolute, empty, private directory. `FORIT_SOURCE_COMMIT` is the
full commit of this checkout. The builder writes exactly one file there, the
unsigned arm64 executable `DictateReplay`, after it passed its own checks in a
work directory. Any refusal exits non-zero and leaves `OUTPUT` empty. Signing
happens later, in the private packaging repository, on the binary the launcher
staged in the same job. `DictateReplay` is never shipped in the app or its DMG.

The work directory is a new directory `.replay-<random>` with mode 0700 beside
`OUTPUT`, in the same parent directory, which the job user must be able to
write. The qualified executable reaches `OUTPUT` by a rename. If the rename
fails, for example across file systems, the builder refuses and never copies.
The work directory is removed before every exit. SIGTERM, SIGHUP and SIGINT
are only noted when they arrive: the builder stops at its next step, or within
a fraction of a second while a tool runs, ends that tool together with
everything it started, removes the work directory, leaves `OUTPUT` empty and
exits with 128 plus the signal number. Each tool runs in a process group of
its own for that purpose. SIGKILL cannot be handled; after it the launcher
removes the parent directory.

The alignment anchors are not in this repository. The launcher supplies the
file in `FORIT_REPLAY_ANCHORS`, an absolute path to a regular file. The builder
copies it to its private work directory and refuses unless the SHA-256 of the
copy equals `forit/replay/anchors.sha256`. Changing the anchors needs a change
of that pin here and of the file in the packaging repository.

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

The launcher supplies `FORIT_CODESIGN_KEYCHAIN` for the deliver call of this job
only. Do not pass a caller-selected path. The sign stage checks the identity with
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
The checked commit is this checkout's HEAD, the product commit the launcher
admitted. The check runs in prepare, before the build, and stops the release
unless the public fork answers 200 for that commit.
This public-source API read does not schedule builds through GitHub Actions.

## Private distribution input

In the deliver call the launcher passes two pipe descriptors in
`FORIT_DICTATE_CAPABILITY_READY_FD` and `FORIT_DICTATE_CAPABILITY_INPUT_FD` and
pins the first 12 lowercase SHA-256 digits in
`FORIT_DICTATE_CAPABILITY_FINGERPRINT`. The adapter transfers control to its
Python supervisor before the first host command. The supervisor removes all
three variables, disables core dumps and keeps the pipes out of child
processes. Prepare, planning and standalone checks take no private input.

The prepare call must have finished the build and verified the app, and the
supervisor must have matched `prepared` to the admitted commit, before it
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

The release keeps this sequence: exact manifest count of synthetic tests and a genuine producer
fixture; pinned Whisper framework build; SDK package resolution and genuine
`Package.resolved`; frozen package versions during the app build; zero compiler
exit plus build-success marker; actual app bundle/version/build and no upstream
Sparkle feed; deepest-first nested signing followed by hardened-runtime app
signing; strict signature/team and entitlements; app notarization Accepted,
stapling/validation and Gatekeeper assessment; signed DMG with the same independent
notarization/stapling/assessment; final DMG SHA-256 and public source attribution.
Before signing, the release script checks that `lipo -archs` reports only
`arm64` for both the app and VoiceInkRefineXPC. The receipt retains both
results in `SOURCE.txt`.
The native checks use the same ForITCommon revision as the app package lock.

The core's exit trap emits `build/forit-release/release-evidence.log`: a structured
receipt containing the selected raw test, fixture, genuine resolver, actual
bundle, signing, entitlements, Apple notary and assessment records with hashes.
At its top level it carries `status` and the bindings of the prepared-app proof:
`jobID`, `productCommit`, `packagingCommit` and `inputSHA256`. A `PASS` requires
all four. A `FAIL` carries those that were known: the product commit always,
the other three once deliver verified the prepared app. The schema stays
`forit.dictate.release-evidence.v1`, with `request`, `evidenceComplete` and the
DMG `path`, `byteCount` and `sha256` as before.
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
the existing slot/Common job, using Xcode 27.2 Release, the committed package
lock/netrc resolver and the pinned Whisper helper. ForIT Dictate builds only
for Apple silicon (`arm64`) because Cohere Metal uses `Float16`, which Swift
does not support on Intel Macs.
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
