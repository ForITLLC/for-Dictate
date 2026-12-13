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
