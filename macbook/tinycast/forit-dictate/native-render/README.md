# Tinycast history native component proof

This is a separate native render adapter for the MacBook-owned Dictate history
consumer. It executes the retained repaired command in macOS JavaScriptCore
using Tinycast 0.12.1 (124)'s exact runtime. Its only host input is the checked-in
nonprivate, schemaVersion 1 synthetic fixture. It never reads an installed app,
personal history, clipboard, preferences or account.

The resulting runtime tree feeds extracted **production native row and
empty/error components** from upstream commit
`ead1f770401b34f69065e279704a119d04609986`, retaining its native tokens, metrics,
symbol resolution and drawing. This is a narrower component specimen: it does
not render the complete Tinycast palette, detail pane, scrolling, hover,
non-symbol images or desktop materials. It does not establish Ben's live Mac
appearance. Preparation records every extraction and source digest.

Run on the supported non-Ben macOS native execution host, from this repository:

```sh
bash macbook/tinycast/forit-dictate/native-render/render-history.sh --execute
```

The wrapper stages a standalone Swift package (macOS 15+, Swift 6 toolchain;
Swift 5 language mode) and runs its one headless XCTest render method, matching
Dictate's source-reviewed execution contract. It uses SwiftUI `ImageRenderer`. No product
app is launched or installed and no window is created. for-dev owns job
registration, existing execution checks, actual host allocation and collection.
No build, preparation, compile, test or render command has been run on the
fleet VM. Source review here is not native execution proof.

Each execution has a fresh UUID directory under
`build/tinycast-native-history/runs/<uuid>/`. Earlier failed, partial and
completed attempts remain there. The current `attempt.json`, `receipt.json`
and `evidence.zip` at `build/tinycast-native-history/` identify the latest
attempt; a new attempt immediately projects an in-progress receipt. EXIT
collection is installed before preparation, so preparation failure also
produces a current failed receipt and archive.
The shell allocates the UUID before initialization. Initialization claims it
before creating attempt artifacts, so EXIT collection still has its identity
after an early failure. A short kernel file lock serializes the ownership
check and every projection write; an older collector cannot replace a newer
attempt's aliases. The lock is held only during artifact publication and is
released when the operation exits; it adds no service or fleet control.

Outputs within each attempt:

- The history image: `history.png`, actual runtime rows from the synthetic feed.
- The history error: `history-error.png`, the actual repaired consumer's result
  for an explicitly missing synthetic feed.
- The native receipt: `history-receipt.json`, schemaVersion 1, actual host/OS/PID,
  times, source/runtime/consumer pins, row/error result, original PNG hashes and
  dimensions, and `liveBenMacAcceptance: false`.
- The source record: `source-provenance.json`, exact retained/generated source
  digests and transformations.
- The evidence bundle: `history-evidence.zip`, original outputs and build log.

The collector's compatible `receipt.json` and `evidence.zip` aliases contain
the same verified bytes as the history-named files. Collection validates the
attempt, current committed source, retained runtime/command/fixture, generated
Swift/package bytes and PNG hashes/dimensions/times. Invalid or malformed
native metadata produces a retained failed receipt. The raw native receipt
is retained separately as `native-history-receipt.json`.

The archive includes exact committed input snapshots (runtime, command,
fixture, host adapter and consumer source), all generated Swift/package
inputs, original PNGs/runtime trees and preparation/build logs, including
partial inputs after failure. The native render reads this attempt's input
snapshot rather than mutable files from the checkout. Collection publishes
top-level aliases only while this attempt remains current.

The retained command SHA is
`111a0e8cd64146c25f09442b87afadc696f0577c909aa929dfc422d8404e6513`;
the runtime SHA is
`75b049b83faf561a346b52147aa7560fa2a704b8d833d51f1df21ca2ceb6480a`.
The older device-bound 887-row diagnostic is neither used nor weakened.

No existing user interaction changes: the source adapter adds zero user steps
and performs no data mutation. Native light/dark, font-size, interaction and
pixel checks remain unrun until the proper native host executes and reviews
the results. Full-palette acceptance requires Tinycast's owning native screen,
window environment and detail/scroll/image services, beyond this component.
