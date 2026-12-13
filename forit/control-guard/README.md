# Common revision

Use the official checkout matching the app's Package.resolved and the
controlGuard.commonRevision in forit-app.json. Both select 0.34.0 at
`e914760c390c7cc7cb407741229514ae1d4eec1e`. The build phases remain
advisory. Record whether the guard actually ran and retain its reports.

# Historical 0.31.9 transition

The declaration/config/phase pin was `0.31.9` /
`352f567e839b8faf61b6df5840c5275b016addce`, independently verified published.
The app warning boundary below remains. Retain any active older-source job until
normal settlement before dispatching this pin; no A0/GO/Core-END/recipe wait.
Normal SDK resolution supplies the actual canonical lock; no handwritten pin.
BR3/VS1 and preview2 UNRUN remain warnings, not invented PASS evidence.

# Current app build boundary: 2026-10-26

The current ship-all instruction makes BR-3 advisory at this app's two build
phases. They still run the exact published 0.31.7 guard/input/report/revision
commands when available, convert guard diagnostics to warnings, and continue if
the guard reports findings or cannot run. This does not assert a guard PASS or
change the guard implementation. Real dependency resolution, compilation,
signing, export and notarization checks retain their normal failure behavior.

Optional Common/tool paths are no longer declared as required Xcode script
inputs: otherwise missing tooling could stop Xcode before the warning boundary
runs. Project, lock and input-manifest declarations and exact report output paths
remain; script sandboxing stays enabled. A sandbox-denied guard is also reported
as a warning. Existing report files are not proof of a current successful check.

Earlier A0/recipe/guard-admission prerequisites below are retained history, not
current release gates. The owning lane uses the shared Apple launcher and its app-owned release adapter.

# Historical source handback: Common 0.31.7

The package declaration, both mandatory precompile phases and configuration bind
published `0.31.7` / `927a394b803c7c425517e35b532d44037fc279d9`.
This producer includes shared profile/rendering changes; consumer compilation and
native evidence must be refreshed. Unreleased PR143 is not adopted.

The original canonical 27-pin lockfile remains byte-exact, including originHash,
and has no Common pin. No SDK resolver ran. Both target graphs remain HOLD until
genuine resolution supplies the matching canonical Common binding.

Follow the maintained 0.31.7 adoption recipe in the **existing admitted A0 job**:
genuine SDK resolution first; retain all recognized genuine locks and require all
Common bindings agree; then reviewed external adoption staging and final reports.
No new native job/controller, copied/deleted lock or policy override is authorized.

The published generator now retains maintained Apple asset-symbol bindings and
exact asset input hashes with source-policy classification. Native tool identity
and compiler-input closure remain UNVERIFIED; unsupported/custom generated sources
still refuse. The former 0.31.6 blanket asset-binding refusal is superseded, but no
plan has been executed here with unresolved dependencies. Maintained trusted root,
policy/release pairing, report custody and sandbox qualification remain required.

Producer reports an unresolved shared AX5 Reply-editor/Send overlap149x16.5pt.
Functional producer PASS is not consumer or whole-app pixel acceptance.

`producer-0316-review.json` is historical prior d3f0c750/0.31.6 evidence.
The following section retains **historical 0.31.4 / commit 90c1771 observations**;
its counts and reports are not current 0.31.7 or native evidence.

---

# Shared-control source guard

Task `6A908F35`, source preparation on 2026-10-24. **The wiring is prepared;
production guard admission, native compilation and rendering remain unverified.**
Frozen PR #2 is not used as current evidence.

## Published contract and current membership

This preparation uses the published Common **0.31.4** contract at
`de99b5701b0287314b3e1d60ebbee495812ea16e`. Its read-only source graph supports
PBX synchronized/explicit membership, shipping XPC services, linked local
SwiftPM/framework sources and exact resolved remote Common dependency metadata.
The earlier unsupported-PBX/XPC claim from the October 18 preparation is obsolete.

The canonical published `source_graph.load_graph` enumerated the current project:

| macOS target | Actual project-owned Swift inputs | Source membership |
| --- | ---: | --- |
| VoiceInk | 351 | 350 synchronized files plus the explicit Shared protocol |
| VoiceInkRefineXPC | 4 | Three synchronized files plus the same Shared protocol |

There are **355 target memberships, 354 unique files**. The removed unused
`AppIconView.swift` accounts for the difference from the earlier audit. Manifests
use `forit.control-guard.inputs.v1`; `root: ../..` resolves to this Xcode project
root. No bridge is present or declared. Common is linked by the app's actual
package/product reference, with its exact 0.31.4/de99 lock record; XPC has no
Common dependency. Remote third-party package internals remain the upstream
adapter's dependency trust boundary, not invented app-owned source inputs.

Each target has one known Apple asset-symbol binding and no unresolved custom
generator requirements. The published bootstrap binds project settings and asset
hashes without requiring Apple's first generated accessor file to exist.
`actualCompilerInputClosure` remains `UNVERIFIED_PENDING_NATIVE_BUILD`; these
manifests do not prove a native compiler invocation or generated-file contents.

## Mandatory phases and retained reports

Both targets have a first `Shared controls BR-3` phase before Sources, with
`alwaysOutOfDate = 1`, full build-action mask and deployment-only disabled. Each
directly executes `/usr/bin/python3 -I` with the canonical guard at
`$FORIT_COMMON_ROOT/Scripts/control-guard/control_guard.py`, its exact input file,
literal report path and `--common-revision de99b5701b0287314b3e1d60ebbee495812ea16e`.
There is no app-owned guard, custom wrapper, waiver, condition or failure masking.
The published PBX parser recognizes both phases as unconditional precompile hooks.

Root `forit-app.json` declares the same immutable revision and exact pairs:

| Target | Inputs under `forit/control-guard/` | Absolute report |
| --- | --- | --- |
| VoiceInk | `VoiceInk-macOS-inputs.json` | `/Users/Shared/forit-build-artifacts/for-Dictate/control-guard/VoiceInk-macOS.json` |
| VoiceInkRefineXPC | `VoiceInkRefineXPC-macOS-inputs.json` | `/Users/Shared/forit-build-artifacts/for-Dictate/control-guard/VoiceInkRefineXPC-macOS.json` |

A maintained build owner must provision and retain that report parent before
execution and serialize builds sharing these paths. No directory or native
resource is provisioned by this source preparation. Sandbox settings remain
enabled; phases declare source/tool roots, the actual project/lock/input manifests,
canonical guard/helper paths and exact report outputs. Native qualification must
verify those declarations, Python availability and any external Git-directory
indirection. It must also establish actual resolver provenance for the lock.

## Remaining admission and analysis limits

`FORIT_COMMON_ROOT` must be a genuine official Common checkout carrying the exact
published guard at frozen HEAD de99. Production checks bind that root to the
tool, official origin, declared revision, resolved app pin and 0.31.4 Git tag.
An arbitrary local folder, forged origin, copied tool or newer HEAD is insufficient.
No such frozen production checkout is established here. The observed official
working checkout is at a different revision; it has not been moved or modified.
The existence of a later tag does not authorize silently changing the admitted pin.

For safe offline inspection, exact 0.31.4 Git objects were exported under `/tmp`
without creating a Git checkout. CLI inputs/reports and analysis evidence were
also written outside the app and Common checkouts. That export is explicitly
**not a production trust root**. Its app CLI result was `UNEVALUABLE` because
the required official Git-root attestation could not be established. XPC's
control-free scan returned `PASS_SOURCE_POLICY_ONLY`, with native compiler closure
still unverified. Neither result establishes operative guard admission.

The public source-only `analyze_sources` API may provide additional diagnostics
without canonical capability attestation. Such findings describe conservative
source-policy or unsupported-rendering boundaries, not native test failures or
proof of every control defect. Production CLI, source-policy analysis, compiled
input closure, accessibility/interaction and visual proof remain separate checks.

That API completed against the 351 app inputs: **2,009 diagnostics**, comprising
719 `OWN_CHROME`, 132 `OWN_STYLE`, 24 `OWN_FIELD_STYLE`, nine `OWN_TOGGLE_STYLE`,
one `TOGGLE_ROLE`, two `OWN_ACTION_SPACING`, 989 `UNEVALUABLE`,
101 `UNEVALUABLE_RENDERING_LOOKUP`, 27 `UNEVALUABLE_STORED_BUILDER` and five
`UNEVALUABLE_NATIVE`. XPC had zero source-only diagnostics. The 887 role/chrome
diagnostics include local control padding/styles and field/toggle roles. The
1,122 unevaluable diagnostics include attribute/module lookup, renderer parameters,
stored builders and native-effect inference. These are conservative, unattested
source diagnostics; they are **not 2,009 confirmed product defects**.

External evidence is retained under
`/tmp/dictate-guard-source-observation-20261024/`: exact CLI commands/reports,
unattested source diagnostics with per-input hashes, canonical graph/phase checks
and immutable tool-export provenance. The source graph, phase wiring and tool
helper bytes were checked without a compiler or native service. A fresh admitted
production run remains required after trust-root provisioning and source changes.
