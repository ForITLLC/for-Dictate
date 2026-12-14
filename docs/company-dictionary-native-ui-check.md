# Company terms in the main Dictionary

The Dictionary opens to Company terms. Personal vocabulary and Replacements remain available in the section picker. Dictate gets company terms from ForIT Support and keeps an eligible private offline copy. The screen requires no person to connect an account.

Company terms remain eligible for up to 24 hours after a successful check. Dictate
uses the shorter allowance from the wall clock and elapsed time including sleep.
Relaunching on the same boot preserves that limit. After a reboot or loss of
clock continuity the app waits for its next successful automatic check. Only one
running copy owns the cache. Personal vocabulary remains available independently.

## Native acceptance

Run `bash scripts/forit-mini-ui-check.sh --plan` to print the source, fixture states and capture bounds. The isolated Mini GUI guest runs the actual SwiftUI Dictionary section picker and company list with synthetic data. The fixture uses the production read client with an injected transport and a private cache directory to exercise initial delivery, a changed revision and withdrawal. The loading capture uses the client’s initial state. A 503 without cached data produces the unavailable state. A 503 after a successful fetch preserves the cached terms. Synthetic payloads contain only canonical, spoken and observed forms. Separate cells search both forms and show exclusions caused by the spelling, total count and combined byte limits. Navigation checks switch to fixture destinations for the two pre-existing sections, then return to the production company list.

The standard window is 900 × 600 points. All thirteen states run in light and dark appearances. Full and long-name states also run at 1600 × 1000 points, for 30 cells. The own-window native capture includes the rendered PNG, window/pixel metadata and application-local accessibility evidence. The driver checks the source, isolated destination, actual window identity and screenshot dimensions.

Use the existing `forit-build-submit apple` route for `for-Dictate`, platform `macos-ui-check`, with the admitted commit and `--mini-gui-guest`. Confirm that the launcher supplies a clean product checkout, the official Common 0.34.0 checkout at `e914760c390c7cc7cb407741229514ae1d4eec1e`, and the existing gate. The app adapter only executes with `--execute`.

The retained artifacts are `build/forit-ui-check/receipt.json` and `build/forit-ui-check/evidence.zip`. Each successful cell supplies its original screenshot and interaction result. The reviewer inspects actual light and dark images and the observed transitions before accepting the change. This fixture exercises the views in isolation. Before shipping, also validate light and dark captures of the installed app, obtain an independent review of the same revision, and verify fixed-corpus accuracy. Record the signed app and target-Mac readbacks separately.

## Failure record

Each fixture process compares its model with a fixed table before it creates a window: the state, the number of terms held, the number of active terms and the number included in the vocabulary. The `updated` and `withdrawn` states are compared again after the second synthetic response and before the interface is read. Withdrawal is the state in which access has ended. The model must then be `unavailable` with no term held, active or included, and no company spelling may remain in the vocabulary. The screen has no account action, so the check has no sign-in or sign-out step.

A fixture process that fails writes `fixture-failure.json` with schema `forit.dictate.company-ui-fixture-failure.v2`. The record names the first unmet state with one phase and one reason. Both come from fixed lists and the record holds no free text. When a model comparison has run, the record also holds the expected and the observed counts. Interface detail for a reviewer goes to a separate `fixture-failure-detail.json`, which holds synthetic text only.

The driver copies the reason into `receipt.json` as `failureCell`, `failureReason` and `failurePhase`. It accepts only values from the fixed lists. A record in any other form becomes `invalid_failure_record`. A process that ends after its result is written and leaves no record becomes `capture_failed`, or the harness reason its status line names. `--plan` prints the lists and the expected model state of every fixture, so a caller needs no copy of them. `scripts/test_forit_company_ui_check.py` compares the lists and tables in the Swift fixture with the driver on any platform.
