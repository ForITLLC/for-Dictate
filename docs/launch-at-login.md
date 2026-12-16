# Open at login by default

Item 7985. ForIT Dictate should be running again after a restart on every ForIT Mac.
The installed release therefore registers itself with `SMAppService.mainApp` the
first time it launches on a Mac account. The person can still turn it off.

## Policy

- **Who:** only the installed release:
  - The build declares itself the release. `VoiceInk/Info.plist` has the key
    `ForITLaunchAtLoginReleaseIdentifier` set to `$(FORIT_RELEASE_BUNDLE_IDENTIFIER)`.
    Only the app's Release configuration defines that setting, as its own
    `$(PRODUCT_BUNDLE_IDENTIFIER)`. Debug leaves it undefined, and
    `LocalBuild.xcconfig` empties it for `make local` (which also sets `LOCAL_BUILD`).
    The running app's bundle ID must equal the declared one, and
    `scripts/forit-release.sh` refuses a release build that doesn't declare it.
  - The app runs directly in an Applications folder, as
    `FileManager.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])`
    reports them: `/Applications` and `~/Applications`.
  - It is not running in an XCTest host. The scheme's test action builds Release, so
    the test host declares the release ID. It runs from DerivedData under XCTest,
    so it never qualifies.
- **When:** at launch, from `VoiceInk.swift`, once per Mac account. The applied marker
  `LaunchAtLoginForITDefaultApplied` in the app's preferences records that the
  default, or the person's choice, has been applied.
- **What:**

  | Status at launch | Action |
  | --- | --- |
  | `notRegistered`, `notFound` | register |
  | `enabled` | keep it, record the marker |
  | `requiresApproval` (registered, waiting for approval in Login Items) | leave it as it is, record the marker |
  | unknown | nothing, no marker, logged (`statusUnknown`) |

  The person sees Dictate listed under **Open at Login** in System Settings >
  General > Login Items. If they remove it there with the minus button, the status
  becomes `notRegistered`. `requiresApproval` means the item is registered but is
  not allowed to open until it is approved in Login Items, for example because
  device management blocks it.
- **Afterwards:** Launch at Login in Settings or the menu bar, a settings backup
  import, or removing Dictate from Open at Login decides. Dictate never adds itself
  back.
- **Turned off in an earlier release:** someone who turned Launch at Login off
  before this release has no marker, because earlier releases didn't write one.
  The first launch of this release therefore turns it on once. That is intended:
  Dictate should be running after every restart. From then on the person's choice
  stands.
- **Failures:** a registration that does not settle (`enabled` or `requiresApproval`)
  records nothing, so the next launch tries again.
- **Unreadable marker:** a marker that is present but not `true` means Dictate cannot
  tell what happened. It makes no automatic write, leaves the value alone and logs
  it (`markerUnreadable`). The person's own choice overwrites it.

## How the write stays safe

`LaunchAtLoginController` keeps one serial queue for registration changes. Both the
person's choices and the default's write go through it, and the default waits
behind any change already in flight. Every queued change advances the operation
generation, so a status read that started earlier cannot publish over the result.

At the write, `LaunchAtLoginDefault.registerAutomatically` reads the status and the
marker again. It calls `register()` only if the status is still `notRegistered` or
`notFound` and the marker is still absent. The marker is recorded from what that
write observed, not from a later read. A change after the write therefore cannot
leave the marker absent and turn Launch at Login back on at the next launch.

In an XCTest host nothing reads the login item status at launch.

## Code and tests

- Policy: `VoiceInk/Infrastructure/SystemIntegration/LaunchAtLoginDefault.swift`
- Queue: `VoiceInk/Infrastructure/SystemIntegration/LaunchAtLoginController.swift`
- `SMAppService` wiring: `VoiceInk/Infrastructure/SystemIntegration/LaunchAtLoginManager.swift`
- Tests: `Tests/VoiceInkTests/LaunchAtLoginDefaultTests.swift` and
  `Tests/VoiceInkTests/LaunchAtLoginControllerTests.swift`, part of the synthetic
  release suite (`forit/integration-tests/sources.json`). The tests use a spy at the
  real write-time check and a scripted backend for the queue, and read the release
  ID and Applications folders through the same lookups as the app. They do not
  touch `SMAppService` or the app's preferences.
- Build configuration: `scripts/test_forit_launch_at_login_config.py` checks that the
  Info.plist key, the Release-only setting, `LocalBuild.xcconfig` and the release
  script agree with the key the code reads.
