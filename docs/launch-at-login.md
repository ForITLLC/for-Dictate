# Open at login by default

Item 7985. ForIT Dictate should be running again after a restart on every ForIT Mac.
The installed release therefore registers itself with `SMAppService.mainApp` the
first time it launches on a Mac account. The person can still turn it off.

## Policy

- **Who:** only the installed release. That means the production bundle ID
  `io.forit.dictate`, not a `make local` build (`LOCAL_BUILD`), running from
  `/Applications` or `~/Applications`, and not in an XCTest host. The scheme's test
  action builds Release, so the test host has the production ID. It runs from
  DerivedData under XCTest, so it never qualifies.
- **When:** at launch, from `VoiceInk.swift`, once per Mac account. The applied marker
  `LaunchAtLoginForITDefaultApplied` in the app's preferences records that the
  default, or the person's choice, has been applied.
- **What:**

  | Status at launch | Action |
  | --- | --- |
  | `notRegistered`, `notFound` | register |
  | `enabled` | keep it, record the marker |
  | `requiresApproval` (switched off in System Settings) | leave it off, record the marker |
  | unknown | nothing, no marker |

- **Afterwards:** Launch at Login in Settings or the menu bar, a settings backup
  import, or the app's switch in System Settings decides. Dictate never turns it
  back on by itself.
- **Failures:** a registration that does not settle (`enabled` or `requiresApproval`)
  records nothing, so the next launch tries again.
- **Unreadable marker:** a marker that is present but not `true` means Dictate cannot
  tell what happened. It makes no automatic write and leaves the value alone. The
  person's own choice overwrites it.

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
  real write-time check and a scripted backend for the queue. They do not touch
  `SMAppService` or the app's preferences.
