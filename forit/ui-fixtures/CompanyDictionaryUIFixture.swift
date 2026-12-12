import AppKit
import Combine
import CryptoKit
import ForITCommon
import Foundation
import SwiftUI

private enum FixtureFailure: Error { case invalidInput, assertion(String), actionUnavailable(String) }

@MainActor
private struct FixtureHost: View {
    @ObservedObject var dictionary: SupportCompanyDictionary
    @ObservedObject var vocabulary: SharedVocabularyService
    @State private var selection = DictionaryLandingSection.initial

    var body: some View {
        DictionaryLandingView(selection: $selection) {
            CompanyDictionaryView(dictionary: dictionary, vocabulary: vocabulary)
        } personal: {
            Text("Personal vocabulary fixture").accessibilityIdentifier("fixture.personal")
        } replacements: {
            Text("Replacements fixture").accessibilityIdentifier("fixture.replacements")
        }
    }
}

private actor FixtureTransport: CompanyDictionaryTransport {
    private var responses: [CompanyDictionaryHTTPResponse]
    private(set) var requests = 0
    init(_ responses: [CompanyDictionaryHTTPResponse]) { self.responses = responses }
    func send(_ request: CompanyDictionaryRequest) async throws -> CompanyDictionaryHTTPResponse {
        guard case .distribution = request.endpoint, !responses.isEmpty else {
            throw FixtureFailure.assertion("Unexpected synthetic distribution request")
        }
        requests += 1
        return responses.removeFirst()
    }
}

private enum FixtureData {
    static func body(fixture: String, replacement: Bool = false) throws -> Data {
        let spellings: [String]
        if replacement {
            spellings = ["Tallowfern"]
        } else {
            switch fixture {
            case "empty": spellings = []
            case "longnames": spellings = [String(repeating: "葉", count: 65)]
            case "term-budget": spellings = (0..<280).map { String(format: "Fablegrain %03d", $0) }
            case "byte-budget": spellings = (0..<55).map { String(format: "Fablegrain %03d ", $0) + String(repeating: "葉", count: 43) }
            default: spellings = ["Brindlevane", "Emberwash", "Wispfen"]
            }
        }
        let rows: [[String: Any]] = spellings.map { word in
            ["canonical_spelling": word,
             "spoken_forms": word == "Emberwash" ? ["ember wash", "amber wosh"] : [],
             "observed_spoken_forms": word == "Emberwash" ? ["amber wosh"] : []]
        }
        let tagInput = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        let digest = SHA256.hash(data: tagInput).map { String(format: "%02x", $0) }.joined()
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "version": "\"" + digest + "\"", "terms": rows, "total": rows.count
        ])
    }
}

@MainActor
private struct AXNode {
    let element: NSObject
    let window: Int
    let role: String
    let label: String
    let title: String
    var text: [String] {
        [label, title, OwnUI.object(element, "accessibilityValue") as? String ?? ""].filter { !$0.isEmpty }
    }
    let identifier: String
    let inDialog: Bool
    var frame: NSRect? {
        guard element.responds(to: NSSelectorFromString("accessibilityFrame")),
              let boxed = element.value(forKey: "accessibilityFrame") as? NSValue else { return nil }
        return boxed.rectValue
    }
    var record: [String: Any] {
        var value: [String: Any] = ["window": window, "role": role, "label": String(label.prefix(512)), "title": String(title.prefix(512)),
                                    "identifier": identifier, "inDialog": inDialog]
        if let frame {
            value["framePoints"] = [Double(frame.origin.x), Double(frame.origin.y), Double(frame.width), Double(frame.height)]
        } else { value["framePointsUnavailable"] = true }
        return value
    }
}

/// Only the fixture process's objects are inspected; there is no system-wide AX
/// connection, desktop capture, global event injection or permission request.
@MainActor
private enum OwnUI {
    static func object(_ element: NSObject, _ selectorName: String) -> AnyObject? {
        let selector = NSSelectorFromString(selectorName)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }
    static func nodes() -> [AXNode] {
        var result: [AXNode] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject, window: Int, depth: Int, dialog: Bool) {
            guard depth < 30, result.count < 4_000, visited.insert(ObjectIdentifier(element)).inserted else { return }
            let role = object(element, "accessibilityRole") as? String ?? ""
            let isDialog = dialog || ["AXSheet", "AXDialog", "AXAlert"].contains(role)
            result.append(.init(element: element, window: window, role: role,
                                label: object(element, "accessibilityLabel") as? String ?? "",
                                title: object(element, "accessibilityTitle") as? String ?? "",
                                identifier: object(element, "accessibilityIdentifier") as? String ?? "",
                                inDialog: isDialog))
            if let children = object(element, "accessibilityChildren") as? [AnyObject] {
                for child in children {
                    if let child = child as? NSObject { visit(child, window: window, depth: depth + 1, dialog: isDialog) }
                }
            }
        }
        for window in NSApp.windows where window.isVisible {
            visit(window, window: window.windowNumber, depth: 0, dialog: window.sheetParent != nil)
        }
        return result
    }
    static func press(_ node: AXNode) throws {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard node.element.responds(to: selector), let implementation = node.element.method(for: selector) else {
            throw FixtureFailure.actionUnavailable(node.identifier.isEmpty ? node.label : node.identifier)
        }
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let action = unsafeBitCast(implementation, to: Action.self)
        guard action(node.element, selector) else { throw FixtureFailure.actionUnavailable(node.label) }
    }
    static func press(identifier: String) throws {
        guard let node = nodes().first(where: { $0.identifier == identifier }) else {
            throw FixtureFailure.actionUnavailable(identifier)
        }
        try press(node)
    }
    static func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        guard let window = NSApp.keyWindow, NSApp.windows.contains(where: { $0 === window }) else {
            throw FixtureFailure.actionUnavailable("fixture key window")
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code) else { throw FixtureFailure.invalidInput }
            NSApp.sendEvent(event)
        }
    }
    static func search(_ text: String) throws {
        guard let field = nodes().first(where: { $0.identifier == "dictate.companyDictionary.search" }) else {
            throw FixtureFailure.actionUnavailable("search")
        }
        let selector = NSSelectorFromString("setAccessibilityFocused:")
        guard field.element.responds(to: selector), let implementation = field.element.method(for: selector) else {
            throw FixtureFailure.actionUnavailable("search focus")
        }
        typealias Focus = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(implementation, to: Focus.self)(field.element, selector, true)
        try key("a", code: 0, modifiers: .command)
        for character in text { try key(String(character), code: 0) }
    }
    static func wait(_ transition: String, details: (() -> String)? = nil,
                     _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                let detail = details.map { ": " + $0() } ?? ""
                throw FixtureFailure.assertion("UI transition timed out while waiting for " + transition + detail)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

@MainActor
private final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var interactions: [[String: String]] = []
    private var ownedOutput: URL?

    private func prepareSurface(parent: NSWindow, size: CGSize, appearance: NSAppearance,
                                dark: Bool, phase: String) async throws -> NSWindow {
        let target = parent.sheets.last(where: \.isVisible) ?? parent
        guard target.level == .normal, NSApp.windows.contains(where: { $0 === target }) else {
            throw FixtureFailure.assertion("Actual own window/sheet is not a supported ordinary surface")
        }
        target.appearance = appearance
        target.setContentSize(size)
        target.makeKeyAndOrderFront(nil)
        var lastResize = ContinuousClock.now
        var resizeRequests = 1
        var matchingSince: ContinuousClock.Instant?
        try await OwnUI.wait(phase, details: {
            let actualSize = target.contentView?.frame.size
            let actualTheme = target.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? "none"
            return "window \(target.windowNumber), parent \(parent.windowNumber), "
                + "sheet \(target.sheetParent != nil), visible \(target.isVisible), key \(target.isKeyWindow), "
                + "content \(String(describing: actualSize)), requested \(size), resize requests \(resizeRequests), "
                + "appearance \(actualTheme), requested \(appearance.name.rawValue)"
        }) {
            let now = ContinuousClock.now
            let actualSize = target.contentView?.frame.size
            if actualSize != size {
                matchingSince = nil
                // SwiftUI may resize its host after the content is first laid out.
                // Reapply only while the bounded wait is active and the size differs.
                if lastResize.duration(to: now) >= .milliseconds(100) {
                    target.setContentSize(size)
                    lastResize = now
                    resizeRequests += 1
                }
                return false
            }
            guard target.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == (dark ? .darkAqua : .aqua) else {
                matchingSince = nil
                return false
            }
            if let matchingSince {
                return matchingSince.duration(to: now) >= .milliseconds(100)
            }
            matchingSince = now
            return false
        }
        return target
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do { try await run() }
            catch {
                writeFailure(error)
                exit(1)
            }
        }
    }

    private func run() async throws {
        let args = ProcessInfo.processInfo.arguments
        guard args.count == 11,
              Bundle.main.bundleIdentifier == "io.forit.dictate.ui-fixture",
              let outputText = ProcessInfo.processInfo.environment["FORIT_COMPANY_UI_OUTPUT"],
              outputText.hasPrefix("/"),
              let captureText = ProcessInfo.processInfo.environment["FORIT_COMPANY_UI_CAPTURE"],
              captureText.hasPrefix("/") else { throw FixtureFailure.invalidInput }
        let keys: Set<String> = ["-forit-fixture", "-forit-shot", "-forit-appearance", "-forit-window", "-forit-settle"]
        var options: [String: String] = [:]
        for index in stride(from: 1, to: args.count, by: 2) {
            guard keys.contains(args[index]), options[args[index]] == nil else { throw FixtureFailure.invalidInput }
            options[args[index]] = args[index + 1]
        }
        guard let fixture = options["-forit-fixture"], let look = options["-forit-appearance"],
              ["light", "dark"].contains(look), let sizeText = options["-forit-window"],
              ["900x600", "1600x1000"].contains(sizeText), options["-forit-shot"] == "screen.png",
              options["-forit-settle"] == "3" else { throw FixtureFailure.invalidInput }
        let output = URL(fileURLWithPath: outputText, isDirectory: true)
        guard output.path == outputText,
              output.resolvingSymlinksInPath().path == outputText,
              try output.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw FixtureFailure.assertion("Fixture output must be an existing canonical cell directory")
        }
        ownedOutput = output
        let capture = output.appendingPathComponent("native", isDirectory: true)
        guard capture.path == captureText,
              capture.resolvingSymlinksInPath().path == captureText,
              try capture.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw FixtureFailure.assertion("Native capture must be the owned cell's canonical native directory")
        }
        let dimensions = sizeText.split(separator: "x").compactMap { Double($0) }
        let requestedSize = CGSize(width: dimensions[0], height: dimensions[1])
        guard let appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) else {
            throw FixtureFailure.invalidInput
        }
        NSApp.appearance = appearance // Before constructing views or exercising controls.
        let allowed = ["full", "loading", "unavailable", "offline", "empty", "search", "observed-search", "longnames", "term-budget", "byte-budget", "updated", "withdrawn", "navigation"]
        guard allowed.contains(fixture) else { throw FixtureFailure.invalidInput }
        let body = try FixtureData.body(fixture: fixture)
        let snapshot = try JSONDecoder().decode(SupportDictionaryPublication.self, from: body)
        let updated = try FixtureData.body(fixture: fixture, replacement: true)
        let replacement = try JSONDecoder().decode(SupportDictionaryPublication.self, from: updated)
        func ok(_ bytes: Data, _ version: String) -> CompanyDictionaryHTTPResponse {
            .init(status: 200, headers: ["ETag": version, "Content-Type": "application/json"], body: bytes)
        }
        let unavailable = CompanyDictionaryHTTPResponse(status: 503, headers: [:], body: Data())
        let withdrawal = CompanyDictionaryHTTPResponse(status: 403, headers: [:], body: Data())
        let second: CompanyDictionaryHTTPResponse
        switch fixture {
        case "offline": second = unavailable
        case "withdrawn": second = withdrawal
        default: second = ok(updated, replacement.version)
        }
        let transport = FixtureTransport([fixture == "unavailable" ? unavailable : ok(body, snapshot.version), second])
        let directory = output.appendingPathComponent("isolated", isDirectory: true)
        let vocabulary = SharedVocabularyService(files: .init(catalogURL: directory.appendingPathComponent("catalog.json"),
                                                              preferencesURL: directory.appendingPathComponent("preferences.json")),
                                                 cache: SharedVocabularyCache())
        let dictionary = SupportCompanyDictionary(capability: "fspk_" + String(repeating: "x", count: 40),
                                                 directory: directory.appendingPathComponent("distribution"), transport: transport) { value, expiry in
            vocabulary.setDistributionSnapshot(value, validity: expiry)
        }
        if fixture != "loading" { await dictionary.refresh() }
        if fixture == "offline" {
            await dictionary.refresh()
            guard dictionary.state == .offline, dictionary.snapshot?.version == snapshot.version else {
                throw FixtureFailure.assertion("503 after a current publication did not show the offline copy")
            }
        }
        let surface = FixtureHost(dictionary: dictionary, vocabulary: vocabulary)
        let hosting = NSHostingView(rootView: surface)
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 100, y: 100), size: requestedSize),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "ForIT Dictate — Dictionary"
        window.appearance = appearance
        window.contentView = hosting
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(250))
        _ = try await prepareSurface(parent: window, size: requestedSize, appearance: appearance,
                                     dark: look == "dark", phase: "initial dictionary window geometry and appearance")

        let rowPrefix = "dictate.companyDictionary.term."
        let excludedPrefix = "dictate.companyDictionary.excluded."
        let originalID = rowPrefix + (snapshot.terms.first?.id ?? "")
        let changedID = rowPrefix + replacement.terms[0].id
        func visible(_ id: String) -> Bool { OwnUI.nodes().contains { $0.identifier == id } }
        func reads(_ id: String, _ expected: String, inWindow: Bool = false) -> Bool {
            OwnUI.nodes().contains { node in
                guard node.identifier == id, node.text.contains(expected) else { return false }
                guard inWindow else { return true }
                guard node.window == window.windowNumber, let frame = node.frame, !frame.isEmpty else { return false }
                return window.frame.contains(frame)
            }
        }
        func verifySummary(_ state: SupportCompanyDictionary.State) async throws {
            let expected: String
            switch state {
            case .loading: expected = "Checking ForIT Support for company terms…"
            case .unavailable: expected = "Company terms are unavailable. Dictate will check ForIT Support again automatically."
            case .offline: expected = "Using the saved company terms. They may be out of date until ForIT Support is available."
            case .ready: expected = "Synced with ForIT Support"
            }
            try await OwnUI.wait("accessible dictionary status matches the expected state") {
                dictionary.state == state && reads("dictate.companyDictionary.status", expected)
            }
            if let total = dictionary.snapshot?.terms.count, total > 0 {
                let expectedCounts: (Int, Int)
                switch fixture {
                case "longnames": expectedCounts = (0, 1)
                case "term-budget": expectedCounts = (256, 280)
                case "byte-budget": expectedCounts = (41, 55) // 144 UTF-8 bytes plus two separator bytes
                case "updated" where dictionary.snapshot?.version == replacement.version: expectedCounts = (1, 1)
                default: expectedCounts = (3, 3)
                }
                let (count, published) = expectedCounts
                guard total == published, vocabulary.companyCoverage.includedTermCount == count else {
                    throw FixtureFailure.assertion("Unexpected synthetic coverage")
                }
                let coverage = "\(count) of \(total) company terms included in your vocabulary"
                try await OwnUI.wait("accessible coverage matches the resolved vocabulary") {
                    reads("dictate.companyDictionary.coverage", coverage)
                }
            }
            interactions.append(["name": "verified accessible status and coverage for \(state)", "status": "observed"])
        }
        switch fixture {
        case "loading": try await verifySummary(.loading)
        case "unavailable": try await verifySummary(.unavailable)
        case "offline": try await verifySummary(.offline)
        default: try await verifySummary(.ready)
        }
        if ["full", "offline", "search", "observed-search", "longnames", "updated", "withdrawn", "navigation"].contains(fixture) {
            try await OwnUI.wait("company canonical spelling appears directly") { visible(originalID) }
            interactions.append(["name": "canonical spelling present on initial Dictionary section", "status": "observed"])
        }
        if fixture == "empty" {
            try await OwnUI.wait("empty company list") { visible("dictate.companyDictionary.empty") }
        }
        if fixture == "updated" || fixture == "withdrawn" {
            await dictionary.refresh()
            try await OwnUI.wait("previous spelling leaves after a new distribution response") { !visible(originalID) }
            try await verifySummary(fixture == "updated" ? .ready : .unavailable)
            if fixture == "updated" {
                try await OwnUI.wait("updated canonical spelling appears") { visible(changedID) }
            } else {
                guard dictionary.snapshot == nil else { throw FixtureFailure.assertion("withdrawn terms retained") }
            }
            interactions.append(["name": "cloud revision or withdrawal updates the open Dictionary", "status": "observed"])
        }
        if fixture == "search" || fixture == "observed-search" {
            try OwnUI.search(fixture == "search" ? "ember wash" : "amber wosh")
            try await OwnUI.wait("keyboard alias search filters terms") {
                visible(rowPrefix + snapshot.terms[1].id) && !visible(originalID)
            }
            interactions.append(["name": "keyboard search matches a spoken form", "status": "observed"])
        }
        if ["longnames", "term-budget", "byte-budget"].contains(fixture) {
            guard let excluded = snapshot.terms.last,
                  !vocabulary.includesCompanySpelling(excluded.canonicalSpelling),
                  vocabulary.companyCoverage.omittedTermCount > 0 else {
                throw FixtureFailure.assertion("Synthetic term was expected to exceed a local limit")
            }
            if fixture != "longnames" {
                let query = fixture == "term-budget" ? "Fablegrain 279" : "Fablegrain 054"
                try OwnUI.search(query)
            }
            try await OwnUI.wait("read-only source spelling and exclusion both visible") {
                let reason = fixture == "longnames"
                    ? "Read only. This spelling exceeds the limits for local correction and enhancement."
                    : "Read only. Excluded by your vocabulary choices or the combined vocabulary limit."
                return (fixture == "longnames" || !visible(originalID))
                    && reads(rowPrefix + excluded.id, excluded.canonicalSpelling, inWindow: true)
                    && reads(excludedPrefix + excluded.id, reason, inWindow: true)
            }
            interactions.append(["name": "ineligible source spelling has a read-only reason and resolved coverage", "status": "observed"])
        }
        if fixture == "navigation" {
            for (title, id) in [("Personal vocabulary", "fixture.personal"), ("Replacements", "fixture.replacements"),
                                ("Company terms", originalID)] {
                guard let segment = OwnUI.nodes().first(where: { $0.text.contains(title) && ($0.role == "AXRadioButton" || $0.role == "AXButton") })
                else { throw FixtureFailure.actionUnavailable(title) }
                try OwnUI.press(segment)
                try await OwnUI.wait("switch to " + title) { visible(id) }
            }
            interactions.append(["name": "native sections switch and return to company terms", "status": "observed"])
        }
        let nodes = OwnUI.nodes()
        let forbidden = ["connect company dictionary", "sign in", "sign out", "connect account"]
        guard window.attachedSheet == nil, !nodes.contains(where: { $0.text.contains { forbidden.contains($0.lowercased()) } }) else {
            throw FixtureFailure.assertion("Unexpected account setup UI")
        }
        interactions.append(["name": "no account action or sign-in prompt", "status": "observed"])
        let capturedSurface = try await prepareSurface(parent: window, size: requestedSize,
                                                       appearance: appearance, dark: look == "dark",
                                                       phase: "final capture window geometry and appearance")
        let evidence: [String: Any] = [
            "schema": "forit.dictate.company-ui-fixture.v1", "fixture": fixture,
            "sourceCommit": ProcessInfo.processInfo.environment["FORIT_SOURCE_COMMIT"] ?? "",
            "commonRevision": "e914760c390c7cc7cb407741229514ae1d4eec1e", "pid": ProcessInfo.processInfo.processIdentifier,
            "windowNumber": capturedSurface.windowNumber, "parentWindowNumber": window.windowNumber,
            "surfaceIsAttachedSheet": capturedSurface.sheetParent != nil, "productionView": "DictionaryLandingView/CompanyDictionaryView",
            "requestedWindow": sizeText, "appearance": look,
            "contentWidthPoints": Double(capturedSurface.contentView?.frame.width ?? 0),
            "contentHeightPoints": Double(capturedSurface.contentView?.frame.height ?? 0),
            "nativeCaptureDirectory": capture.path,
            "syntheticOnly": true, "syntheticCloudRequests": await transport.requests,
            "hostKeychainAdapter": "not in fixture", "credentialInput": "synthetic fixture only",
            "termCount": dictionary.snapshot?.terms.count ?? 0,
            "interactions": interactions, "hierarchy": OwnUI.nodes().map(\.record),
            "capture": "pending shared own-window-server receipt",
            "unexercised": ["full app window chrome and sidebar", "VoiceOver operation", "full Tab order", "production network"],
        ]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("fixture-result.json"), options: .atomic)
        let fixtures = Dictionary(uniqueKeysWithValues: allowed.map { ($0, ForITStandaloneMacHarness.SurfaceKind.ordinaryWindow) })
        guard try ForITStandaloneMacHarness.runIfRequested(allowedFixtures: fixtures, outputDirectory: capture,
            makeSurface: { _ in .ordinaryWindow(capturedSurface) }) else {
            throw FixtureFailure.assertion("Published Debug harness did not handle the finite request")
        }
    }

    private func writeFailure(_ error: Error) {
        fputs("Company UI fixture failed; inspect retained fixture-failure.json.\n", stderr)
        guard let ownedOutput else { return }
        let value: [String: Any] = ["error": String(describing: error), "hierarchy": OwnUI.nodes().map(\.record),
                                    "interactions": interactions]
        if let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
            try? bytes.write(to: ownedOutput.appendingPathComponent("fixture-failure.json"), options: .atomic)
        }
    }
}

@main
@MainActor
private enum CompanyDictionaryUIFixtureMain {
    static func main() {
        guard Bundle.main.bundleIdentifier == "io.forit.dictate.ui-fixture" else { exit(64) }
        // Volatile process preferences only; production io.forit.dictate is never opened.
        UserDefaults.standard.setVolatileDomain(["AppleLanguages": ["en"], "AppleLocale": "en_US"], forName: UserDefaults.argumentDomain)
        let app = NSApplication.shared
        let delegate = FixtureDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
