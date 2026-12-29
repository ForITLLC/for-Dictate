# ForIT Dictate

This is the current design, based on `main` at `49a29f86` on December 29, 2026.
It describes the source. See [Not proven](#not-proven) for what still needs evidence.
Update this page when a change makes it inaccurate.

## 1. What it is for and who uses it

ForIT staff use Dictate to talk into a text field on a Mac. Press a shortcut,
speak, then stop. Dictate turns the recording into words, applies the person's
spelling rules and can clean up the wording before typing it into the other app.
The person can open History to copy text or retry a recording. They can also
import an audio file, ask for a response or send text to a command they chose.

This is ForIT's [GPLv3](LICENSE) fork of VoiceInk. The executable and Xcode
project still use the VoiceInk name. The source is public. The signed disk
image for staff contains a private right to read company terms. Keep the image
and that right out of the source repositories.

## 2. What runs where

| Part | Where it runs and what it needs |
| --- | --- |
| [Dictate](VoiceInk/App/VoiceInk.swift) | A SwiftUI and AppKit app on Apple silicon, macOS 15 or later. The window and menu bar share the recording engine and local stores. ForITCommon supplies shared controls and local diagnostics. |
| [Recorder](VoiceInk/Features/Recording/Workflows) | On the Mac. Shortcuts start and stop capture. Core Audio supplies the input. [Audio settings](docs/system-default-input.md) can follow the system input, pin one microphone or use a priority list. |
| [Speech recognition](VoiceInk/Features/ModelLibrary/Models/TranscriptionModelRegistry.swift) | On the Mac with Whisper, FluidAudio (Parakeet), transcribe.cpp or Apple Speech. Some models have additional requirements, including macOS 26 for Apple Speech. Model downloads can use the network, including Hugging Face. |
| [Optional text cleanup](VoiceInk/Features/Enhancement/Workflows/AIEnhancementService.swift) | VoiceInk Refine runs in a separate [XPC service](VoiceInkRefineXPC) inside the app bundle. The alternative is an Ollama server on the same Mac. |
| [Company terms](VoiceInk/Features/Dictionary/Workflows/SupportCompanyDictionary.swift) | The Mac reads a publication from for-Support. Local dictation and personal vocabulary work independently of this feed. |
| [Tinycast](VoiceInk/Features/History/Integrations) | A separate Mac app can search and reuse successful dictations through a local file. Dictate produces the file without waiting for a reader. |

### From microphone to destination

1. `VoiceInkEngine` starts a recording and captures context. When following
   the Mac's default input, a device change can switch microphones within
   one recording. `RecordingDeviceSession` rejects obsolete switch results.
2. [TranscriptionPipeline](VoiceInk/Features/Recording/Workflows/TranscriptionPipeline.swift)
   asks the selected model for text. It filters, corrects personal spellings,
   formats text, applies replacements and optionally asks for enhancement.
   History retries and [file imports](VoiceInk/Features/AudioImport/Workflows)
   have their own entry points.
3. [TranscriptionDelivery](VoiceInk/Features/Recording/Workflows/TranscriptionDelivery.swift)
   can paste, simulate typing, show a response, continue a conversation or
   run a custom command. Clipboard paste checks the text, change count and
   request marker before posting keys. If ownership changes, it stops. A
   successful transcription alone cannot tell us what the other app accepted.
4. The pipeline saves the result after delivery. It has separate paths for
   cancellation, silent input and failure. A canceled transcription can still
   have audio. [History and delivery checks](docs/history-integration-and-delivery.md)
   cover paste, microphone switching and the separate Tinycast consumer.

### Sign-in and rights

**On the Mac.** Dictation has no ForIT sign-in step. The operating system
controls microphone access. Global shortcuts and typing into another app
need [control permission](VoiceInk/Infrastructure/SystemIntegration/Accessibility/ControlPermission.swift).
On macOS 27.3 and later Dictate checks for full access. Choosing individual
apps is insufficient. [Shortcut handling](VoiceInk/Infrastructure/SystemIntegration/Lifecycle/UserSessionInputPolicy.swift)
requires a logged-in console session and rejects a locked screen.

**What the app can read.** Recording can take a copy of clipboard text.
With screen capture permission it can extract text from the screen. Selected
text, clipboard text and screen text can enter a prompt. The switch for names
on screen controls name extraction, independently of screen capture itself.
See [context capture](VoiceInk/Features/Recording/Context/RecordingContextSnapshot.swift)
and [prompt construction](VoiceInk/Features/Enhancement/Workflows/AIEnhancementService.swift).
For website-specific settings, [browser integration](VoiceInk/Infrastructure/SystemIntegration/Context/BrowserURLService.swift)
uses Apple events to request the current address. The optional Restart Audio
action [asks for administrator privileges](VoiceInk/Features/Recording/Workflows/VoiceInkEngine+AudioInputFailure.swift)
because restarting system audio interrupts sound in other apps.

**Who can read company terms.** The private build carries a read grant in
`ForITCompanyDictionaryCapability.plist`. The app checks the format and
company, then uses that grant for a fixed [Support request](VoiceInk/Features/Dictionary/Workflows/CompanyDictionaryTransport.swift),
`GET /api/product/v1/company-dictionary`. This request sends no audio or
transcript. It refuses redirects. A user of that build can search the
publication under [Dictionary](VoiceInk/Features/Dictionary/Views/DictionarySettingsView.swift).
There is no individual staff check on this path. The browser sign-in and
session client still in the source are separate from the client started by
`VoiceInk.swift`.

- The app refreshes at startup, at 15-minute intervals while running and on
  network changes. It also retries temporary errors. One running copy owns
  the cache. A second copy without the lock withdraws its publication.
- A new response must pass [validation](VoiceInk/Features/Dictionary/Workflows/CompanyDictionarySnapshot.swift),
  including the term count, spellings, spoken forms and version. An unchanged
  response needs the matching validator and a still-valid copy. If that copy
  expired in flight, Dictate asks again without the validator.
- Temporary failures allow at most 24 hours from validation. Restoring a
  saved copy requires the same grant and Mac boot, with both wall and
  elapsed time in bounds. A denial, invalid publication or expiry withdraws
  company terms. Personal choices remain.

## 3. Data and what must survive

The release keeps data in the Mac account's `~/Library/Application Support/`
folder. Paths below start in `io.forit.dictate/` unless stated otherwise.
[AppDirectories](VoiceInk/Infrastructure/Persistence/AppDirectories.swift)
separates Debug data and recordings from release data. Model downloads are
shared. The three SwiftData stores in `VoiceInk.swift` have CloudKit disabled.

| Place | Contents and readers |
| --- | --- |
| `default.store` and `Recordings/` | [History](VoiceInk/Infrastructure/Persistence/Models/Transcription.swift) keeps processed text, optional raw and enhanced text, status, timing, model, audio location and optional AI request messages. The audio is a separate file. |
| `dictionary.store` | Personal words and replacements edited or learned on this account. |
| `stats.store` | [Session metrics](VoiceInk/Infrastructure/Persistence/Models/SessionMetric.swift) include word counts, durations, model and optional destination app. Failed or canceled [outcomes](VoiceInk/Infrastructure/Persistence/Models/RecordingOutcome.swift) keep counts available after history deletion. |
| `ForIT/SharedVocabulary/vocabulary-v1.json` directly under Application Support | A catalog for cooperating local apps. Personal overrides and suppressions live separately in `vocabulary-preferences-v1.json` under Dictate. |
| `SupportPublication/` | A replaceable cache bound to the distribution grant. The app requests exclusion from backups. |
| `Integrations/Tinycast/history-v1.json` | Up to 8 MiB of recent successful entries, newest first. Each has an ID, timestamp, duration, preferred text and the pre-enhancement transcript. No prompts or audio paths. |
| Mac preferences | Input device, model, prompts, output and retention choices. Local diagnostic consent has its own domain. |

**Who else can see text.** Access to local history depends on Mac file
permissions. The [Tinycast writer](VoiceInk/Features/History/Integrations/TinycastHistorySnapshotWriter.swift)
creates private files and replaces the snapshot atomically. It refreshes at
launch and after saves, so the file can lag behind a deletion. The clipboard,
destination app, exports and commands can each create further copies.
A [custom command](VoiceInk/Infrastructure/SystemIntegration/Processes/CustomCommandDeliveryRunner.swift)
gets the transcript on standard input and in `VOICEINK_TRANSCRIPT`.
Local model selection does not constrain what the recipient does with text.

**Keep personal work.** An app replacement must preserve history with its audio,
personal words, replacement rules, shared terms and the person's settings.
Do not use the Tinycast file as a backup. It omits records and can be rebuilt.
If the persistent stores fail to open, Dictate warns and tries memory-only
storage. Changes there do not survive quitting. See the cleanup risk in section 5.

**Deletion.** [Transcript cleanup](VoiceInk/Infrastructure/Persistence/Cleanup/TranscriptionAutoCleanupService.swift)
can delete a completed entry immediately or sweep old entries with their audio.
On startup it can also delete unreferenced recordings. When transcript cleanup
is off, [audio cleanup](VoiceInk/Infrastructure/Persistence/Cleanup/AudioCleanupManager.swift)
can remove old audio alone. Neither mechanism promises erasure of copies
already received by other apps.

### Three sources of spelling

- [SharedVocabulary](VoiceInk/Features/Dictionary/Workflows/SharedVocabulary.swift)
  resolves personal words first, then explicit spelling choices, company terms
  and local shared terms. A bounded list can omit terms. If company access
  ends, the independent local list is still available.
- For catalog changes, keep the sibling `vocabulary-v1.json.lock` in place.
  Hold its [exclusive lock](VoiceInk/Features/Dictionary/Workflows/SharedVocabularyCatalogLock.swift)
  across reading, comparing revisions and atomically replacing the file.
  An addition requires an unchanged catalog. A changed import needs a newer
  revision. If busy or unreadable, preserve the file and reload after recovery.
- [RecordingVocabulary](VoiceInk/Features/Dictionary/Workflows/RecordingVocabulary.swift)
  keeps company hints out of the speech provider's word list and the custom
  command's enhancement vocabulary. Eligible company spellings can enter
  local cleanup prompts and final corrections. Withdrawal limits further use.
  It does **not** erase messages already stored by `Transcription.recordEnhancement`.

### Settings worth checking

| Names | Effect |
| --- | --- |
| `audioInputMode`, `selectedAudioDeviceUID`, `prioritizedDevices`, `audioInputChannelsByDeviceUID` | Microphone selection and channel choices in [UserDefaultsManager](VoiceInk/Infrastructure/Persistence/Preferences/UserDefaultsManager.swift). |
| `CurrentTranscriptionModel`, `SelectedLanguage`, `IsVADEnabled`, `ShowLiveTranscript` | Speech engine, language, voice activity detection and live display. |
| `selectedAIProvider`, `ollamaBaseURL`, `ollamaSelectedModel`, `customPrompts` | Enhancement choices. [ForITProviderPolicy](VoiceInk/App/Configuration/ForITProviderPolicy.swift) restricts providers and checks the Ollama host for loopback. |
| `approvedCloudTranscriptionProviders`, `approvedEnhancementProviders`, `allowsCustomCloudEndpoints` | Source policy excludes cloud speech, cloud cleanup, custom cloud endpoints and CLI enhancement. |
| `UseScreenNamesInVocabulary`, `IsAutoLearnDictionaryEnabled`, `AutoLearnDictionaryMinimumCorrections` | Names from screen text and learning from corrections. |
| `pasteMethod`, `restoreClipboardAfterPaste`, `clipboardRestoreDelay` | Delivery method and whether and when to restore the clipboard. |
| `IsTranscriptionCleanupEnabled`, `TranscriptionRetentionMinutes`, `IsAudioCleanupEnabled`, `AudioRetentionPeriod` | History retention in minutes and audio-only retention in days. See [AppDefaults](VoiceInk/App/Configuration/AppDefaults.swift). |
| `KeepDiagnosticEventsLocally`, `ManagedLocalDiagnosticsEnabled` | Local consent and enforced device policy for [diagnostics](VoiceInk/Features/Settings/Diagnostics/DictateLocalDiagnostics.swift). |
| `ForITLaunchAtLoginReleaseIdentifier`, `LaunchAtLoginForITDefaultApplied` | The [login policy](docs/launch-at-login.md) applies the default once to an installed release in an Applications folder, then respects the person's choice. |

## 4. How a release is made and put back

The only Forgejo workflow here is [Project checks](.forgejo/workflows/project-checks.yml).
A merge to `main` publishes nothing through this workflow. The signed release
uses the shared Apple launcher on the Mac mini. Follow the
[release manual](docs/apple-release-adapter.md) for the exact job inputs,
receipts and checks. [Building locally](BUILDING.md) describes a separate build.

1. The manual calls for the reviewed product and private `for-Dictate-build`
   packaging commits, native checks and a reserved build number. The version
   comes from [forit/VERSION](forit/VERSION). Keep product and packaging
   identity separate. Only product source goes to the public fork.
2. The `macos` route calls [forit-mini-release.sh](scripts/forit-mini-release.sh)
   in two phases. Preparation requires a clean checkout and checks that the
   product commit is public. It runs synthetic tests, builds Whisper and the
   app, then checks the bundle identity, version and build. Signing and private
   distribution inputs are excluded from this phase.
3. [Prepared-app verification](scripts/forit-package-dictionary-capability.py)
   binds the job, both commits and the digest of the prepared app. Delivery
   rechecks this before accepting the private dictionary grant. It installs
   the grant and hands off to [signing](scripts/forit-release.sh) without
   compiling again. The sign stage checks that the app and XPC executables
   are arm64 only, then signs nested code first. The app and disk image each
   need Apple notarization and a stapled ticket. The adapter rejects upload
   to TestFlight.
4. Match `release-evidence.log`, the checksum, actual bundle build, both
   Apple results and launcher cleanup to the job before private distribution.
   The manual separates authorized Jamf rollout from an individual
   [installation](README.md#install). Verify the installed and running build
   and compare the publication digest and term count without exposing terms.

[Release inputs](forit/apple-release-adapter.json) include `FORIT_SOURCE_COMMIT`,
`FORIT_GATE_RUN`, `FORIT_DICTATE_RELEASE_PHASE`, `FORIT_DICTATE_RELEASE_WORK`,
`FORIT_DICTATE_RELEASE_JOB_ID`, `FORIT_DICTATE_PACKAGING_COMMIT`,
`FORIT_DICTATE_INPUT_SHA256`, `FORIT_DICTATE_CAPABILITY_READY_FD`,
`FORIT_DICTATE_CAPABILITY_INPUT_FD`, `FORIT_DICTATE_CAPABILITY_FINGERPRINT`,
`FORIT_CODESIGN_KEYCHAIN` and `NOTARY_KEY`.

**If installation fails.** [forit-install.sh](scripts/forit-install.sh) requires
the app closed and checks the adjacent checksum, signatures, team, tickets
and Gatekeeper. It stages a copy and moves the previous app aside. If the swap,
verification or registration fails, it tries to restore the previous app.
If restoration fails, the script reports where it kept the backup.

**After a successful install.** The script leaves the app closed and normally
removes the staging copy of the old app. There is no rollback workflow here.
Replacing the app again requires a previously retained, verified DMG and
matching checksum. The installer changes the bundle only. It does not undo
a data migration. Compatibility with an older version needs separate evidence.

## 5. Tests, diagnostics and open issues

| Check | What it covers |
| --- | --- |
| `Project checks` → `portable-checks` | Same-repository pull requests into `main`. Linux merges the base into the head, checks that base scripts and suites remain, checks shell syntax and runs the Python script suites with an empty home and invented fixtures. |
| `macos-check` | [Synthetic Swift tests](scripts/check-dictate-integrations.py) on the Mini. [The manifest](forit/integration-tests/sources.json) sets the exact count. Tests include clipboard ownership, device changes, history, login and vocabulary. |
| `macos-compile` | [Unsigned full build](scripts/forit-mini-compile.sh) with the pinned packages. The [shared control checks](forit/control-guard/README.md) in the Xcode project are advisory. |
| `macos-ui-check` | [Company dictionary fixture](docs/company-dictionary-native-ui-check.md) exercises search and access states in isolation. See also the [artwork manual](forit/branding/README.md) for menu-bar specimens. |
| [DictateReplay](forit/replay/README.md) | A separate executable for comparing recognition on a fixed corpus. The app does not ship it. |

Dictate shows input failures and company sync status. It logs locally with
OSLog. Local diagnostic events use a separate consent check and can be stopped
by the user. A successful portable check proves neither microphone continuity
nor the contents of a text field after pasting.

**Open data-loss risk.** `VoiceInk.swift` starts cleanup even if the persistent
container failed and the app opened an empty memory store. With transcript
cleanup enabled, `cleanupOrphanAudioFiles` compares that store with the real
Recordings directory. It can then delete files belonging to the unopened
history.

**Two other open issues in the source**

- The [Tinycast exporter](VoiceInk/Features/History/Integrations/TinycastHistoryExporter.swift)
  uses the same file for Debug and Release. Starting Debug can replace the
  release snapshot with a different history, even an empty one.
- Both advisory phases in the [Xcode project](VoiceInk.xcodeproj/project.pbxproj)
  pass an older Common revision than [the package lock](VoiceInk.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)
  and [the app manifest](forit-app.json). A green build alone cannot show that
  the check ran against the dependency in use.

### Not proven

- Which build is installed, whether its Support grant works, or whether the
  installed dictionary matches the current publication.
- Native results for this exact source, actual device switching, light and dark
  appearance, destination paste, Tinycast integration and recognition accuracy.
- A retained previous release, successful downgrade, recovery of user data
  from backup or a fleet rollback procedure.
- Any actual loss of recordings, replacement of a user's Tinycast history
  by Debug or outcome of the advisory checks on the Mini.
- Whether other software copies local text off the Mac, including what an
  Ollama server, a user command or a destination app does after receiving it.

## 6. Decisions that still apply

| Date | Decision | Reason and source |
| --- | --- | --- |
| 2026-12-21 | Build only for Apple silicon | Cohere Metal uses a type unavailable on Intel Macs (`68f104f0`). |
| 2026-12-17 | Export Tinycast history off the main thread | A long history delayed recording shortcuts (`69ea7281`). |
| 2026-12-16 | Apply open at login once | Dictate should return after a restart while leaving later choices to the user (`203d4b50`, item 7985). |
| 2026-12-13 | Separate preparation from delivery | Newly compiled code runs before signing credentials or the private grant are present (`db2c5c17`). |
| 2026-12-12 | Require the same boot for offline restoration | A wall clock alone cannot establish how much time remains (`05dfb9a3`). |
| 2026-11-02 | Lock the catalog throughout an update | Another local writer could otherwise lose its changes (`04131e0f`). |
| 2026-11-01 | Recheck clipboard ownership before paste | Another process can replace the text during the wait (`f81743d1`). |
| 2026-10-16 | Restrict speech and cleanup to local providers | Dictated text should stay on the Mac (`73465269`). |

Earlier designs are in [the archive](docs/archive/), including the old
[sign-in](docs/archive/company-dictionary-sign-in.md),
[vocabulary](docs/archive/shared-vocabulary.md),
[menu icon](docs/archive/menubar-microphone.md) and
[toolbar rollout](docs/archive/canonical-mark/rollout.md).
The [login design](docs/launch-at-login.md) stays in place because the app,
local build configuration and a test name it. The linked manuals remain
with their verification and recovery instructions.
