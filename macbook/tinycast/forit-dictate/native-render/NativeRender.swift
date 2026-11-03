import AppKit
import CryptoKit
import Foundation
import JavaScriptCore
import SwiftUI
import XCTest

enum ProofFailure: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        if case .invalid(let reason) = self { return reason }
        return nil
    }
}

struct FixtureScreen {
    let isLoading: Bool
    let emptyView: RenderNode?
}

private struct RuntimeResult {
    let tree: RenderTree
    let rawTree: String
    let root: RenderNode
    let rows: [RenderNode]
    let sections: [RenderNode]
    let renderCount: Int
    let missing: Bool
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func encoded(_ object: Any) throws -> String {
    String(data: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
}

private func quoted(_ value: String) throws -> String {
    let array = try encoded([value])
    return String(array.dropFirst().dropLast())
}

private func find(_ node: RenderNode, type: String) -> [RenderNode] {
    (node.type == type ? [node] : []) + node.children.flatMap { find($0, type: type) }
}

private func runConsumer(inputs: URL, missing: Bool) throws -> RuntimeResult {
    let fixture = try Data(contentsOf: inputs.appendingPathComponent("history-fixture.json"))
    guard let context = JSContext() else { throw ProofFailure.invalid("JavaScriptCore context unavailable") }
    func evaluate(_ script: String) throws -> JSValue {
        context.exception = nil
        guard let value = context.evaluateScript(script), context.exception == nil else {
            throw ProofFailure.invalid("Fixture JavaScriptCore evaluation failed: \(context.exception?.toString() ?? "unknown")")
        }
        return value
    }
    _ = try evaluate("globalThis.__fixtureBase64=\(quoted(fixture.base64EncodedString()));globalThis.__fixtureByteCount=\(fixture.count);globalThis.__fixtureMissing=\(missing ? "true" : "false");")
    _ = try evaluate(String(contentsOf: inputs.appendingPathComponent("fixture-host.js"), encoding: .utf8))
    let runtime = try Data(contentsOf: inputs.appendingPathComponent("vendor/RaycastRuntime.generated.js"))
    let command = try Data(contentsOf: inputs.appendingPathComponent("vendor/search-history.js"))
    let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: inputs.appendingPathComponent("source-manifest.json"))) as! [String: Any]
    guard digest(runtime) == manifest["runtimeSHA256"] as? String,
          digest(command) == manifest["commandSHA256"] as? String else {
        throw ProofFailure.invalid("Runtime or repaired command does not match retained provenance")
    }
    _ = try evaluate(String(decoding: runtime, as: UTF8.self))
    let boot: [String: Any] = ["node": ["homedir": "/synthetic-home", "cwd": "/synthetic-command", "tmpdir": "/synthetic-temp", "arch": "arm64", "hostname": "synthetic-fixture", "username": "synthetic", "env": [:], "execPath": ""]]
    _ = try evaluate("__tinycast.boot(\(quoted(encoded(boot))));")
    let config: [String: Any] = ["environment": ["extensionName": "forit-dictate", "commandName": "search-history", "commandMode": "view", "assetsPath": "/synthetic-command/assets", "supportPath": "/synthetic-support", "isDevelopment": false, "appearance": "light"], "preferences": [:], "caches": [:], "launchProps": ["arguments": [:]]]
    let args: [Any] = ["history", String(decoding: command, as: UTF8.self), "/synthetic-command/search-history.js", "/synthetic-command", "view", try encoded(config)]
    _ = try evaluate("__tinycast.start.apply(null,\(encoded(args)));")
    var idle = 0
    for _ in 0..<512 {
        let pumped = try evaluate("__proofPump()").toBool()
        idle = pumped ? 0 : idle + 1
        if idle >= 3 { break }
    }
    let failureCount = try evaluate("__proof.failures.length + __proof.asyncCalls").toInt32()
    guard failureCount == 0,
          let rawTree = try evaluate("__proof.latest").toString(),
          let tree = RenderTree(json: rawTree), let root = tree.activeRoot,
          root.type == "List", root.bool("isLoading") != true else {
        throw ProofFailure.invalid("The repaired consumer did not produce a settled native List tree")
    }
    let rows = find(root, type: "List.Item")
    let empty = find(root, type: "List.EmptyView").first
    let fixtureObject = try JSONSerialization.jsonObject(with: fixture) as! [String: Any]
    let expectedCount = (fixtureObject["entries"] as? [Any])?.count ?? -1
    guard missing ? (rows.isEmpty && empty?.string("title") == "History Unavailable") : rows.count == expectedCount else {
        throw ProofFailure.invalid("Actual runtime rows/error differ from the declared synthetic case")
    }
    // The static native slice includes the exact production symbol paths. It
    // does not claim file/remote/animated-image or hover-interaction coverage.
    for node in rows + [empty].compactMap({ $0 }) {
        guard let icon = ExtensionImage.resolve(node.props["icon"], assetsPath: nil, isDark: false) else {
            throw ProofFailure.invalid("The synthetic case has no supported production icon")
        }
        switch icon.source {
        case .symbol, .glyph: break
        default: throw ProofFailure.invalid("This component specimen does not load non-symbol images")
        }
    }
    return RuntimeResult(tree: tree, rawTree: rawTree, root: root, rows: rows,
                         sections: find(root, type: "List.Section"),
                         renderCount: Int(try evaluate("__proof.renders").toInt32()), missing: missing)
}

private struct NativeHistorySpecimen: View {
    @Environment(\.metrics) private var metrics
    let result: RuntimeResult

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tinycast native history components").font(.headline)
            Text("Nonprivate synthetic fixture • \(ProcessInfo.processInfo.hostName)")
                .font(.caption).foregroundStyle(.secondary)
            if result.missing {
                NativeEmptyComponent(screen: FixtureScreen(
                    isLoading: result.root.bool("isLoading") ?? false,
                    emptyView: result.root.firstDescendant(ofType: "List.EmptyView")))
                    .frame(width: 650, height: 220)
            } else {
                VStack(spacing: 0) {
                    ForEach(result.sections) { section in
                        SectionHeader(title: [section.string("title"), section.string("subtitle")]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  "),
                            isFirst: section.id == result.sections.first?.id)
                        ForEach(section.children.filter { $0.type == "List.Item" }) { node in
                            ExtensionItemRow(node: node, selected: node.id == result.rows.first?.id,
                                             assetsPath: nil, compact: result.root.bool("isShowingDetail") ?? false)
                        }
                    }
                }
                .padding(.horizontal, metrics.spacing.md)
                .padding(.top, metrics.spacing.xs)
                .padding(.bottom, metrics.spacing.md)
                .frame(width: metrics.scaled(290))
            }
            Text("Original native row/error styling; full palette, detail pane, scrolling and desktop are outside this specimen.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Actual runtime rows: \(result.rows.count) • Ben live Mac acceptance: unproved")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 750, alignment: .topLeading)
        .background(Theme.Colors.windowSurface)
    }
}

final class TinycastHistoryNativeProofTests: XCTestCase {
    func testRenderHistory() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let inputPath = environment["FORIT_HISTORY_RENDER_INPUTS"],
              let outputPath = environment["FORIT_HISTORY_RENDER_OUTPUT"] else {
            throw ProofFailure.invalid("Supply FORIT_HISTORY_RENDER_INPUTS and FORIT_HISTORY_RENDER_OUTPUT through the native adapter")
        }
        try await MainActor.run {
            try TinycastHistoryNativeProof.execute(
                inputs: URL(fileURLWithPath: inputPath, isDirectory: true),
                output: URL(fileURLWithPath: outputPath, isDirectory: true))
        }
    }
}

@MainActor
private enum TinycastHistoryNativeProof {
    static func execute(inputs: URL, output: URL) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let provenance = try JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("source-provenance.json"))) as! [String: Any]
        var images: [[String: Any]] = []
        for (missing, name) in [(false, "history"), (true, "history-error")] {
            let result = try runConsumer(inputs: inputs, missing: missing)
            let started = ISO8601DateFormatter().string(from: Date())
            guard let appearance = NSAppearance(named: .aqua) else {
                throw ProofFailure.invalid("Native light drawing appearance unavailable")
            }
            var bitmap: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                let renderer = ImageRenderer(content: NativeHistorySpecimen(result: result).environment(\.colorScheme, .light))
                renderer.scale = 2
                renderer.isOpaque = true
                bitmap = renderer.cgImage
            }
            guard let bitmap, bitmap.width > 0, bitmap.height > 0,
                  let png = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:]) else {
                throw ProofFailure.invalid("ImageRenderer did not produce native PNG pixels")
            }
            let filename = name + ".png"
            try png.write(to: output.appendingPathComponent(filename), options: .atomic)
            try Data(result.rawTree.utf8).write(to: output.appendingPathComponent(name + "-runtime-tree.json"), options: .atomic)
            images.append([
                "file": filename, "sha256": digest(png), "bytes": png.count,
                "widthPixels": bitmap.width, "heightPixels": bitmap.height, "scale": 2,
                "appearance": "light", "captureUTC": started,
                "completedUTC": ISO8601DateFormatter().string(from: Date()),
                "runtimeTreeFile": name + "-runtime-tree.json",
                "runtimeTreeSHA256": digest(Data(result.rawTree.utf8)),
                "actualRows": result.rows.count, "runtimeRenderCount": result.renderCount,
                "error": missing ? (result.root.firstDescendant(ofType: "List.EmptyView")?.string("title") ?? "") : "",
                "case": missing ? "synthetic missing-feed error" : "synthetic schemaVersion1 rows",
                "fixtureOrigin": "nonprivate synthetic", "liveBenMacAcceptance": false,
            ])
        }
        let info = ProcessInfo.processInfo
        let receipt: [String: Any] = [
            "schemaVersion": 1, "status": "RENDERED_COMPONENTS_AWAITING_VISUAL_REVIEW",
            "attemptID": provenance["attemptID"] ?? "UNKNOWN",
            "realHost": info.hostName, "OS": info.operatingSystemVersionString, "PID": info.processIdentifier,
            "captureUTC": ISO8601DateFormatter().string(from: Date()),
            "rendererSourceSHA": provenance["rendererSourceSHA"] ?? "UNKNOWN",
            "upstreamCommit": provenance["upstreamCommit"] ?? "UNKNOWN",
            "runtimeSHA": provenance["runtimeSHA"] ?? "UNKNOWN",
            "consumerSourceSHA": provenance["consumerSourceSHA"] ?? "UNKNOWN",
            "commandSHA": provenance["commandSHA"] ?? "UNKNOWN",
            "fixtureSHA256": provenance["fixtureSHA256"] ?? "UNKNOWN",
            "fixtureHostSHA256": provenance["fixtureHostSHA256"] ?? "UNKNOWN",
            "fixtureOrigin": "nonprivate synthetic",
            "nativeUIImplementation": "Source-extracted Tinycast124 ExtensionItemRow/ExtensionAccessoriesView/emptyState, original tokens/metrics and synchronous symbol branch; SwiftUI.ImageRenderer",
            "actualRows": images.first?["actualRows"] ?? 0, "error": "",
            "imageFile": "history.png", "imageSHA256": images.first?["sha256"] ?? "",
            "images": images, "liveBenMacAcceptance": false, "visualReviewPerformed": false,
            "desktopCapturePerformed": false, "windowCreated": false, "installedTinycastStarted": false,
            "privateFeedReadOrExported": false,
            "limitations": ["Component specimen, not the complete Tinycast palette or live device window.",
                            "Detail pane, scrolling, pointer hover and non-symbol image loaders are not rendered.",
                            "Synthetic missing-feed error is not Ben MacBook history state.",
                            "Native compilation, image generation and visual review must be reported separately."],
        ]
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("native-history-receipt.json"), options: .atomic)
        print("Wrote native history row/error component specimens with declared synthetic origin; visual review remains.")
    }
}
