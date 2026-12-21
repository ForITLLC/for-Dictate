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

Before interacting, the fixture reads the window and the hosting view directly. If the status identifier is missing, it enables SwiftUI accessibility on the fixture root, tries an accessibility hit test at the center of its own view, then requests enhanced accessibility on its own application if AppKit supports setting it. It stops at the first step that exposes the status. The usual checks still read the status text and exercise the controls. The driver requires the status identifier in the captured window’s final hierarchy.

The four search cases focus the text control that owns the accessible cell. The fixture first sends local key events to the focused field editor. If that fails, it tries replacing the editor contents and then setting the field’s accessibility value. Each method must produce both the exact query and only the expected term. The budget cases also check the visible exclusion reason. For navigation, the fixture checks the destination after one accepted press even when the same segment appears twice.

Use the existing `forit-build-submit apple` route for `for-Dictate`, platform `macos-ui-check`, with the admitted commit and `--mini-gui-guest`. Confirm that the launcher supplies a clean product checkout, the official Common 0.34.0 checkout at `e914760c390c7cc7cb407741229514ae1d4eec1e`, and the existing gate. The app adapter only executes with `--execute`.

The retained artifacts are `build/forit-ui-check/receipt.json` and `build/forit-ui-check/evidence.zip`. Each successful cell supplies its original screenshot and interaction result. The reviewer inspects actual light and dark images and the observed transitions before accepting the change. This fixture exercises the views in isolation. Before shipping, also validate light and dark captures of the installed app, obtain an independent review of the same revision, and verify fixed-corpus accuracy. Record the signed app and target-Mac readbacks separately.

## Contract

`forit/company-ui-check-contract.json` is the contract of this check. It lists what a caller must know to run the check and read its results:

- the modes the fixture offers, with one line on what each means, and under `accessModes` the two that show access delivered (`full`) and access ended (`withdrawn`);
- the entry points: the script the route runs, the driver and the `--plan` call, and under `entryPoints.requiredEnvironment` the three environment names the route requires of its caller: the commit of the checkout, the caller's gate run directory and the Common checkout;
- the fixture process: its sources, product name, bundle identifier, arguments and environment names;
- what it takes to compile and start the fixture straight from `fixture.sources`: the Swift tools version, platform floor, language mode and Common product under `fixture.package`, the `LSUIElement` setting under `fixture.infoPlist`, and `fixture.captureDirectory` with its rule;
- the result file names and their schema ids;
- the receipt under `results.receipt`: the key that holds the status, the one status that means success, the key that holds the captured cells and the keys of each entry;
- the archive under `results.archive`: the folder of each cell, which result files it may hold for a cell, and the name of the cell list;
- the ways a run ends under `outcomes`, each with its receipt status and exit code;
- the model state keys every successful cell carries and the expected value of each per mode, before any window exists (`initialModelState`) and in the result (`modelState`);
- the failure record: its schema id, its required and optional keys and the closed lists of phases and reasons;
- the fixture version text, which the fixture source holds and every result carries as `fixtureVersion`;
- the Common commit the fixture is built against.

The driver reads the manifest and holds no second copy. `--plan` prints the manifest unchanged under `contract`, with its path and SHA-256. The Swift fixture is compiled from fixed sources, so it states its own lists and tables. `scripts/test_forit_company_ui_check.py` fails on any platform when the manifest, the Swift fixture and the driver disagree on a mode, key, phase, reason, schema id or expected value.

A caller reads the manifest at the commit it runs and adapts to it. It keeps no list of its own. A change to anything the manifest lists raises its `version`. The tests hold one SHA-256 of the file per version. It is the digest `--plan` prints as `contractSHA256`, so no edit of the file passes under an unchanged version, not even one of spacing. A change to the shape of the manifest changes its schema id. The schema is `CONTRACT_SHAPE` in the driver, and the tests hold one digest of it per schema id. A manifest with a key outside the schema, or a value that breaks one of its rules, is refused: the driver prints one line and ends with the `refused` exit code.

## Reading a run

A run ends in one of the ways `outcomes` lists. Only the exit code and status of `captured` mean success. The receipt holds the status under the key `results.receipt.statusKey` names. A run that was refused writes no receipt, so a caller checks the exit code first and trusts a receipt only from a run that was not refused. A run that timed out or was interrupted writes a receipt and no archive.

On success the receipt holds one entry per cell under the key `results.receipt.cellsKey` names, in the order the cells ran, each with the keys in `results.receipt.cellKeys`. `png` is the path of the screenshot relative to the artifact folder, which is also its path inside the archive. `sha256` and `byteCount` are those of that file. `modelState` is the state the contract expects for the mode, which the cell reported.

The archive holds one folder per cell, named by `results.archive.cellDirectory` with the mode, appearance and window size filled in. A folder holds those files of `results.archive.cellMembers` that exist: each member names an entry of `results`. The file `results.archive.cellList` names holds the same cell entries as the receipt. After a failure the archive holds what the cells wrote up to that point.

## Compiling the fixture directly

A caller that does not use the route compiles `fixture.sources` as one executable target named `fixture.product` that depends on the product `fixture.package.commonProduct` of Common at `commonRevision`, with the tools version, platform floor and language mode `fixture.package` gives. The driver writes exactly that package. The executable runs from an application bundle with the identifier `fixture.bundleIdentifier` and the `fixture.infoPlist` settings.

The process takes `fixture.arguments` and three environment values. The output value is the canonical absolute path of an existing directory. The capture value is that path followed by `fixture.captureDirectory`, and that directory exists before the process starts. Neither may be a link or lie behind one. The fixture refuses anything else with the reasons `output_directory` and `capture_directory`.

## Failure record

Each fixture process compares its model with the table in the contract before it creates a window: the state, the number of terms held, the number of active terms and the number included in the vocabulary. The `updated` and `withdrawn` modes are compared again after the second synthetic response and before the interface is read. Withdrawal is the state in which access has ended. The model must then be `unavailable` with no term held, active or included, and no company spelling may remain in the vocabulary. The screen has no account action, so the check has no sign-in or sign-out step.

A fixture process that fails writes `fixture-failure.json`. The record names the first unmet state with one phase and one reason. Both come from the lists in the contract and the record holds no free text. When a model comparison has run, the record also holds the expected and the observed counts, always both. Interface detail for a reviewer goes to a separate `fixture-failure-detail.json`, which holds synthetic text only.

Both the detail file and a successful cell’s result include a class name for each hierarchy node. In the `accessibility` section, `firstIdentified` names the first sample with a Dictionary or fixture identifier, or `none`. Read `samples` in order to see when the status appeared, whether SwiftUI observed the environment setting and which paths returned children. The host counts cover ordinary children, navigation order, visible children, the AppKit children attribute and unignored subviews. A count of −1 means there was no array. Zero means the array was empty. Each path lists up to four child classes. The `final` sample records the state at result or failure time.

The same files retain up to three `searchAttempts`. Each records the input method, responder classes before and after focus, field editor ownership, the accessible and editor values (up to 64 characters), and the resulting row count. The first attempt with `filtered` set to true ends the search. The `navigationAttempts` entries record how many segments matched, the press method and whether the expected destination appeared.

The driver copies the reason into `receipt.json` as `failureCell`, `failureReason` and `failurePhase`. It accepts only values the contract lists. A record in any other form becomes `invalid_failure_record`, and so does one that cannot be read. A process that ends after its result is written and leaves no record becomes `capture_failed`, or the reason the contract gives for the case its status line names. A cell log that is too large or cannot be read names no case and leaves `capture_failed` standing. These driver reasons are listed in the contract under `driverReasons`.
