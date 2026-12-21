import AppKit
import Combine
import CryptoKit
import ForITCommon
import Foundation
import SwiftUI

/// Closed failure vocabulary. `fixture-failure.json` carries one phase and one
/// reason from these lists and no free text. forit/company-ui-check-contract.json
/// is the contract: it lists the same codes in the same order, and the portable
/// tests fail when this file and the contract differ.
private enum FixturePhase: String {
    case input = "input"
    case preflight = "model_preflight"
    case window = "window"
    case interface = "interface"
    case refresh = "model_refresh"
    case capture = "capture"
}

private enum FixtureReason: String, Error {
    case invalidInput = "invalid_input"
    case outputDirectory = "output_directory"
    case captureDirectory = "capture_directory"
    case syntheticData = "synthetic_data"
    case unexpectedRequest = "unexpected_request"
    case modelState = "model_state"
    case modelPublication = "model_publication"
    case modelTermCount = "model_term_count"
    case modelActiveCount = "model_active_count"
    case modelIncludedCount = "model_included_count"
    case modelExclusion = "model_exclusion"
    case modelWithdrawal = "model_withdrawal"
    case surfaceNotOrdinary = "surface_not_ordinary"
    case initialSurfaceTimeout = "initial_surface_timeout"
    case statusTimeout = "status_timeout"
    case coverageTimeout = "coverage_timeout"
    case termTimeout = "term_timeout"
    case emptyListTimeout = "empty_list_timeout"
    case previousTermTimeout = "previous_term_timeout"
    case updatedTermTimeout = "updated_term_timeout"
    case searchUnavailable = "search_unavailable"
    case keyWindowMissing = "key_window_missing"
    case keyEventUnavailable = "key_event_unavailable"
    case searchTimeout = "search_timeout"
    case exclusionTimeout = "exclusion_timeout"
    case sectionUnavailable = "section_unavailable"
    case pressUnavailable = "press_unavailable"
    case sectionTimeout = "section_timeout"
    case accountInterface = "account_interface_present"
    case finalSurfaceTimeout = "final_surface_timeout"
    case resultWrite = "result_write"
    case harnessArguments = "harness_arguments"
    case harnessFixture = "harness_fixture"
    case harnessSurface = "harness_surface"
    case harnessWindow = "harness_window"
    case harnessDirectory = "harness_directory"
    case harnessOutputExists = "harness_output_exists"
    case harnessWrite = "harness_write"
    case harnessOther = "harness_other"
    case harnessUnhandled = "harness_unhandled"
    case otherError = "other_error"

    /// The shared capture harness reports payload-free cases; only their names are read.
    static func harness(_ error: Error) -> FixtureReason {
        switch String(describing: error) {
        case "invalidArguments": return .harnessArguments
        case "unknownFixture": return .harnessFixture
        case "wrongSurface": return .harnessSurface
        case "invalidWindow": return .harnessWindow
        case "invalidOutputDirectory": return .harnessDirectory
        case "outputExists": return .harnessOutputExists
        case "outputWriteFailed": return .harnessWrite
        default: return .harnessOther
        }
    }
}

/// Model facts a caller can compare without reading any interface text.
private struct ModelState: Equatable {
    let state: String
    let terms: Int
    let active: Int
    let included: Int

    var record: [String: Any] {
        ["state": state, "termCount": terms, "activeTermCount": active, "includedTermCount": included]
    }

    static func name(_ state: SupportCompanyDictionary.State) -> String {
        switch state {
        case .loading: return "loading"
        case .unavailable: return "unavailable"
        case .offline: return "offline"
        case .ready: return "ready"
        }
    }
}

/// The state each synthetic response sequence must produce. One row per line:
/// the portable tests read these rows and compare them with the contract.
private enum FixtureModel {
    /// Before any window exists.
    static let initial: [String: ModelState] = [
        "full": .init(state: "ready", terms: 3, active: 3, included: 3),
        "loading": .init(state: "loading", terms: 0, active: 0, included: 0),
        "unavailable": .init(state: "unavailable", terms: 0, active: 0, included: 0),
        "offline": .init(state: "offline", terms: 3, active: 3, included: 3),
        "empty": .init(state: "ready", terms: 0, active: 0, included: 0),
        "search": .init(state: "ready", terms: 3, active: 3, included: 3),
        "observed-search": .init(state: "ready", terms: 3, active: 3, included: 3),
        "longnames": .init(state: "ready", terms: 1, active: 1, included: 0),
        "term-budget": .init(state: "ready", terms: 280, active: 280, included: 256),
        "byte-budget": .init(state: "ready", terms: 55, active: 55, included: 41),
        "updated": .init(state: "ready", terms: 3, active: 3, included: 3),
        "withdrawn": .init(state: "ready", terms: 3, active: 3, included: 3),
        "navigation": .init(state: "ready", terms: 3, active: 3, included: 3),
    ]
    /// After the second synthetic response reaches the open Dictionary. A
    /// withdrawal leaves no company term held, active or included.
    static let refreshed: [String: ModelState] = [
        "updated": .init(state: "ready", terms: 1, active: 1, included: 1),
        "withdrawn": .init(state: "unavailable", terms: 0, active: 0, included: 0),
    ]
}

@MainActor
private struct FixtureHost: View {
    @ObservedObject var dictionary: SupportCompanyDictionary
    @ObservedObject var vocabulary: SharedVocabularyService
    let reportAccessibility: (Bool) -> Void
    @Environment(\.accessibilityEnabled) private var accessibilityEnabled
    @State private var selection = DictionaryLandingSection.initial

    var body: some View {
        DictionaryLandingView(selection: $selection) {
            CompanyDictionaryView(dictionary: dictionary, vocabulary: vocabulary)
        } personal: {
            Text("Personal vocabulary fixture").accessibilityIdentifier("fixture.personal")
        } replacements: {
            Text("Replacements fixture").accessibilityIdentifier("fixture.replacements")
        }
        .onChange(of: accessibilityEnabled, initial: true) { _, enabled in
            reportAccessibility(enabled)
        }
    }
}

private actor FixtureTransport: CompanyDictionaryTransport {
    private var responses: [CompanyDictionaryHTTPResponse]
    private(set) var requests = 0
    private(set) var unexpected = 0
    init(_ responses: [CompanyDictionaryHTTPResponse]) { self.responses = responses }
    func send(_ request: CompanyDictionaryRequest) async throws -> CompanyDictionaryHTTPResponse {
        guard case .distribution = request.endpoint, !responses.isEmpty else {
            // The client absorbs this error; the count lets the model check name it.
            unexpected += 1
            throw FixtureReason.unexpectedRequest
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
        var value: [String: Any] = ["window": window, "class": OwnUI.className(element),
                                    "role": String(role.prefix(80)), "label": String(label.prefix(512)),
                                    "title": String(title.prefix(512)), "identifier": String(identifier.prefix(256)),
                                    "inDialog": inDialog]
        if let frame, [frame.origin.x, frame.origin.y, frame.width, frame.height].allSatisfy(\.isFinite) {
            value["framePoints"] = [Double(frame.origin.x), Double(frame.origin.y), Double(frame.width), Double(frame.height)]
        } else { value["framePointsUnavailable"] = true }
        return value
    }
}

/// Only the fixture process's objects are inspected; there is no system-wide AX
/// connection, desktop capture, global event injection or permission request.
@MainActor
private enum OwnUI {
    static func className(_ element: NSObject) -> String {
        String(String(describing: type(of: element)).prefix(128))
    }

    static func object(_ element: NSObject, _ selectorName: String) -> AnyObject? {
        let selector = NSSelectorFromString(selectorName)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }
    // A hosting view can expose a different set in navigation order. Read
    // each path independently, keeping nil distinct from an empty collection.
    static func hostPaths(_ host: NSView) -> [(String, [Any]?)] {
        [
            ("children", host.accessibilityChildren()),
            ("navigation", host.accessibilityChildrenInNavigationOrder()?.map { $0 as Any }),
            ("visible", host.accessibilityVisibleChildren()),
            ("attribute", host.accessibilityAttributeValue(.children) as? [Any]),
            ("unignored", NSAccessibility.unignoredChildren(from: host.subviews.filter { !$0.isHidden })),
        ]
    }

    static func nodes() -> [AXNode] {
        var result: [AXNode] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject, window: NSWindow, depth: Int, dialog: Bool) {
            guard depth < 30, result.count < 4_000, visited.insert(ObjectIdentifier(element)).inserted else { return }
            let role = object(element, "accessibilityRole") as? String ?? ""
            let isDialog = dialog || ["AXSheet", "AXDialog", "AXAlert"].contains(role)
            result.append(.init(element: element, window: window.windowNumber, role: role,
                                label: object(element, "accessibilityLabel") as? String ?? "",
                                title: object(element, "accessibilityTitle") as? String ?? "",
                                identifier: object(element, "accessibilityIdentifier") as? String ?? "",
                                inDialog: isDialog))
            func descend(_ children: [Any]?) {
                for case let child as NSObject in (children ?? []).prefix(4_000) {
                    visit(child, window: window, depth: depth + 1, dialog: isDialog)
                }
            }
            if let content = window.contentView, element === content {
                for (_, children) in hostPaths(content) { descend(children) }
            } else {
                for name in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder", "accessibilityVisibleChildren"] {
                    descend(object(element, name) as? [Any])
                }
            }
        }
        for window in NSApp.windows where window.isVisible {
            visit(window, window: window, depth: 0, dialog: window.sheetParent != nil)
            // The window can flatten or omit the hosting view. Start there
            // directly too, sharing the identity set with the window walk.
            if let content = window.contentView {
                visit(content, window: window, depth: 0, dialog: window.sheetParent != nil)
            }
        }
        return result
    }
    // The accessible object can be the field's cell. Only edit its own
    // control, with a frame match for proxies that don't expose a control.
    static func searchControl(_ node: AXNode, in window: NSWindow) -> NSTextField? {
        if let field = (node.element as? NSTextField) ?? ((node.element as? NSCell)?.controlView as? NSTextField),
           field.window === window, field.isEditable { return field }
        guard let frame = node.frame, !frame.isEmpty, let root = window.contentView else { return nil }
        let center = NSPoint(x: frame.midX, y: frame.midY)
        func find(_ view: NSView) -> NSTextField? {
            guard !view.isHidden else { return nil }
            if let field = view as? NSTextField, field.isEditable,
               window.convertToScreen(field.convert(field.bounds, to: nil)).contains(center) { return field }
            for child in view.subviews {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(root)
    }

    // US virtual key codes for the four synthetic queries.
    static let keyCodes: [String: UInt16] = [
        "a": 0, "s": 1, "f": 3, "h": 4, "g": 5, "b": 11, "w": 13, "e": 14, "r": 15,
        "2": 19, "4": 21, "5": 23, "9": 25, "7": 26, "0": 29, "o": 31, "i": 34,
        "l": 37, "n": 45, "m": 46, " ": 49,
    ]
    static func key(_ character: Character, in window: NSWindow, editor: NSTextView) throws {
        guard NSApp.keyWindow === window, window.firstResponder === editor, editor.window === window else {
            throw FixtureReason.keyWindowMissing
        }
        let characters = String(character)
        guard let code = keyCodes[characters.lowercased()] else { throw FixtureReason.keyEventUnavailable }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: character.isUppercase ? .shift : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code) else { throw FixtureReason.keyEventUnavailable }
            NSApp.sendEvent(event)
        }
    }
    /// A bounded wait names its own closed reason; no transition text is composed.
    static func wait(_ reason: FixtureReason, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw reason }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

@MainActor
private final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var interactions: [[String: String]] = []
    private var ownedOutput: URL?
    private var phase = FixturePhase.input
    private var fixtureName: String?
    private var expectedModel: ModelState?
    private var observedModel: ModelState?
    private var surfaceDetail: [String: Any]?
    private var environmentEnabled: Bool?
    private var attempts: [[String: Any]] = []
    private var searchAttempts: [[String: Any]] = []
    private var navigationAttempts: [[String: Any]] = []

    /// Reacquire the cell on each attempt. SwiftUI can replace it while
    /// filtering. Never direct input to an unrelated first responder.
    private func search(_ query: String, in window: NSWindow, expectedRow: String) async throws {
        func responder() -> String {
            guard let current = window.firstResponder else { return "none" }
            return OwnUI.className(current)
        }
        func field(_ node: AXNode) -> Bool {
            node.window == window.windowNumber && node.identifier == "dictate.companyDictionary.search"
                && node.role == "AXTextField"
        }
        for method in ["keys", "fieldEditor", "accessibilityValue"] {
            var facts: [String: Any] = ["method": method, "query": query, "beforeFocus": responder(),
                                        "expectedRow": expectedRow, "entered": false, "filtered": false]
            defer { searchAttempts.append(facts) }
            guard let node = OwnUI.nodes().first(where: field) else { throw FixtureReason.searchUnavailable }
            var control = OwnUI.searchControl(node, in: window)
            if let control {
                facts["controlClass"] = OwnUI.className(control)
                facts["madeFirstResponder"] = window.makeFirstResponder(control)
                control.selectText(nil)
            }
            if control?.currentEditor() == nil {
                (node.element as? NSAccessibilityProtocol)?.setAccessibilityFocused(true)
            }
            try await Task.sleep(for: .milliseconds(75))
            facts["afterFocus"] = responder()
            if let current = OwnUI.nodes().first(where: field) {
                control = OwnUI.searchControl(current, in: window) ?? control
            }
            let editor = control?.currentEditor() as? NSTextView
            let focused = editor != nil && window.firstResponder === editor && editor?.window === window
            facts["ownsEditor"] = focused
            if method == "accessibilityValue" {
                // End any preceding edit before setting the whole value. An
                // active field editor can otherwise overwrite the assignment.
                if focused { window.makeFirstResponder(nil) }
                if let current = OwnUI.nodes().first(where: field),
                   current.element.accessibilityIsAttributeSettable(.value) {
                    current.element.accessibilitySetValue(query, forAttribute: .value)
                    facts["entered"] = true
                }
            } else if let editor, focused {
                if method == "keys" {
                    editor.selectAll(nil)
                    do {
                        for character in query { try OwnUI.key(character, in: window, editor: editor) }
                        facts["entered"] = true
                    } catch let reason as FixtureReason {
                        facts["keyFailure"] = reason.rawValue
                    }
                } else {
                    editor.insertText(query, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                    facts["entered"] = true
                }
            }
            // A value change alone does not prove that SwiftUI received the
            // edit. Check the exact query and the single expected row together.
            func filtered() -> Bool {
                let nodes = OwnUI.nodes().filter { $0.window == window.windowNumber }
                let rows = Set(nodes.map(\.identifier).filter { $0.hasPrefix("dictate.companyDictionary.term.") })
                let value = nodes.first(where: field).flatMap { OwnUI.object($0.element, "accessibilityValue") as? String }
                let editing = (control?.currentEditor() as? NSTextView)?.string
                facts["afterInput"] = responder()
                facts["accessibilityValue"] = value.map { String($0.prefix(64)) } ?? "unavailable"
                facts["editorValue"] = editing.map { String($0.prefix(64)) } ?? "unavailable"
                facts["rowCount"] = rows.count
                facts["expectedRowFound"] = rows.contains(expectedRow)
                return (value == query || editing == query) && rows == [expectedRow]
            }
            guard facts["entered"] as? Bool == true else {
                _ = filtered()
                continue
            }
            do {
                try await OwnUI.wait(.searchTimeout, filtered)
                facts["filtered"] = true
                return
            } catch FixtureReason.searchTimeout { continue }
        }
        throw FixtureReason.searchTimeout
    }

    private func selectSection(_ title: String, in window: NSWindow, destination: String) async throws {
        let segments = OwnUI.nodes().filter {
            $0.window == window.windowNumber && $0.text.contains(title) && ["AXRadioButton", "AXButton"].contains($0.role)
        }
        // AppKit can return two proxies for the same radio button. Stop
        // after one accepted press and verify the destination independently.
        var facts: [String: Any] = ["title": title, "matches": segments.count, "arrived": false]
        defer { navigationAttempts.append(facts) }
        guard !segments.isEmpty else { throw FixtureReason.sectionUnavailable }
        for segment in segments.prefix(2) {
            if (segment.element as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true {
                facts["method"] = "press"
            } else if segment.element.accessibilityActionNames().contains(.press) {
                segment.element.accessibilityPerformAction(.press)
                facts["method"] = "action"
            } else { continue }
            try await OwnUI.wait(.sectionTimeout) {
                OwnUI.nodes().contains { $0.window == window.windowNumber && $0.identifier == destination }
            }
            facts["arrived"] = true
            return
        }
        throw FixtureReason.pressUnavailable
    }

    private func probe(_ window: NSWindow, step: String, nodes: [AXNode]) -> [String: Any] {
        let own = nodes.filter { $0.window == window.windowNumber }
        var result: [String: Any] = [
            "step": step,
            "identifiedNodes": own.filter { $0.identifier.hasPrefix("dictate.") || $0.identifier.hasPrefix("fixture.") }.count,
            "statusFound": own.contains { $0.identifier == "dictate.companyDictionary.status" },
        ]
        if let environmentEnabled { result["environmentEnabled"] = environmentEnabled }
        if let host = window.contentView {
            result["hostClass"] = OwnUI.className(host)
            result["hostInWalk"] = own.contains { $0.element === host }
            result["subviewCount"] = host.subviews.count
            for (name, children) in OwnUI.hostPaths(host) {
                // -1 is nil, 0 is an actual empty array.
                result[name] = children?.count ?? -1
                result[name + "Classes"] = children?.prefix(4).compactMap { ($0 as? NSObject).map(OwnUI.className) } ?? []
            }
        }
        return result
    }

    /// One process per cell. Try only local activation before any interaction,
    /// without modifying a user's accessibility preferences or asking for trust.
    private func activateAccessibility(_ window: NSWindow, surface: FixtureHost, size: CGSize) async throws {
        for step in ["baseline", "swiftUI", "hitTest", "enhancedUI"] {
            var facts: [String: Any] = [:]
            switch step {
            case "swiftUI":
                environmentEnabled = nil
                window.contentView = NSHostingView(rootView: surface.environment(\.accessibilityEnabled, true))
                window.setContentSize(size)
            case "hitTest":
                if let host = window.contentView {
                    let center = NSPoint(x: host.bounds.midX, y: host.bounds.midY)
                    let point = window.convertPoint(toScreen: host.convert(center, to: nil))
                    let hit = host.accessibilityHitTest(point) as? NSObject
                    facts["hitClass"] = hit.map(OwnUI.className) ?? "none"
                }
            case "enhancedUI":
                let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
                let supported = NSApp.accessibilityIsAttributeSettable(attribute)
                facts["settable"] = supported
                if supported {
                    NSApp.accessibilitySetValue(NSNumber(value: true), forAttribute: attribute)
                    facts["enabled"] = NSApp.accessibilityAttributeValue(attribute) as? Bool
                }
            default: break
            }
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if step != "baseline" { try await Task.sleep(for: .milliseconds(150)) }
            let sample = probe(window, step: step, nodes: OwnUI.nodes())
            attempts.append(sample.merging(facts) { first, _ in first })
            if sample["statusFound"] as? Bool == true { break }
        }
    }

    private func accessibilityDetail(_ nodes: [AXNode]) -> [String: Any] {
        var samples = attempts
        if let window { samples.append(probe(window, step: "final", nodes: nodes)) }
        let first = samples.first { ($0["identifiedNodes"] as? Int ?? 0) > 0 }
        return ["firstIdentified": first?["step"] as? String ?? "none", "samples": samples]
    }

    /// Compare the model with its expected synthetic state before the interface
    /// is driven, so a model fault is never reported as an interface timeout.
    private func verifyModel(_ expected: ModelState, version: String?, dictionary: SupportCompanyDictionary,
                             vocabulary: SharedVocabularyService, transport: FixtureTransport) async throws {
        let coverage = vocabulary.companyCoverage
        let observed = ModelState(state: ModelState.name(dictionary.state),
                                  terms: dictionary.snapshot?.terms.count ?? 0,
                                  active: coverage.activeTermCount, included: coverage.includedTermCount)
        expectedModel = expected
        observedModel = observed
        let unexpected = await transport.unexpected
        guard unexpected == 0 else { throw FixtureReason.unexpectedRequest }
        guard observed.state == expected.state else { throw FixtureReason.modelState }
        guard dictionary.snapshot?.version == version else { throw FixtureReason.modelPublication }
        guard observed.terms == expected.terms else { throw FixtureReason.modelTermCount }
        guard observed.active == expected.active else { throw FixtureReason.modelActiveCount }
        guard observed.included == expected.included else { throw FixtureReason.modelIncludedCount }
    }

    private func prepareSurface(parent: NSWindow, size: CGSize, appearance: NSAppearance,
                                dark: Bool, reason: FixtureReason) async throws -> NSWindow {
        let target = parent.sheets.last(where: \.isVisible) ?? parent
        guard target.level == .normal, NSApp.windows.contains(where: { $0 === target }) else {
            throw FixtureReason.surfaceNotOrdinary
        }
        target.appearance = appearance
        target.setContentSize(size)
        target.makeKeyAndOrderFront(nil)
        var lastResize = ContinuousClock.now
        var resizeRequests = 1
        var matchingSince: ContinuousClock.Instant?
        defer {
            // Numbers and flags only, kept beside the closed record for a reviewer.
            let actual = target.contentView?.frame.size ?? .zero
            surfaceDetail = [
                "windowNumber": target.windowNumber, "parentWindowNumber": parent.windowNumber,
                "isSheet": target.sheetParent != nil, "isVisible": target.isVisible, "isKey": target.isKeyWindow,
                "contentWidthPoints": Double(actual.width), "contentHeightPoints": Double(actual.height),
                "requestedWidthPoints": Double(size.width), "requestedHeightPoints": Double(size.height),
                "resizeRequests": resizeRequests, "requestedDark": dark,
                "effectiveDark": target.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == NSAppearance.Name.darkAqua,
            ]
        }
        try await OwnUI.wait(reason) {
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
              captureText.hasPrefix("/") else { throw FixtureReason.invalidInput }
        let keys: Set<String> = ["-forit-fixture", "-forit-shot", "-forit-appearance", "-forit-window", "-forit-settle"]
        var options: [String: String] = [:]
        for index in stride(from: 1, to: args.count, by: 2) {
            guard keys.contains(args[index]), options[args[index]] == nil else { throw FixtureReason.invalidInput }
            options[args[index]] = args[index + 1]
        }
        guard let fixture = options["-forit-fixture"], let look = options["-forit-appearance"],
              ["light", "dark"].contains(look), let sizeText = options["-forit-window"],
              ["900x600", "1600x1000"].contains(sizeText), options["-forit-shot"] == "screen.png",
              options["-forit-settle"] == "3" else { throw FixtureReason.invalidInput }
        let output = URL(fileURLWithPath: outputText, isDirectory: true)
        guard output.path == outputText,
              output.resolvingSymlinksInPath().path == outputText,
              (try? output.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            throw FixtureReason.outputDirectory
        }
        ownedOutput = output
        let capture = output.appendingPathComponent("native", isDirectory: true)
        guard capture.path == captureText,
              capture.resolvingSymlinksInPath().path == captureText,
              (try? capture.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            throw FixtureReason.captureDirectory
        }
        let dimensions = sizeText.split(separator: "x").compactMap { Double($0) }
        let requestedSize = CGSize(width: dimensions[0], height: dimensions[1])
        guard let appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) else {
            throw FixtureReason.invalidInput
        }
        NSApp.appearance = appearance // Before constructing views or exercising controls.
        let allowed = ["full", "loading", "unavailable", "offline", "empty", "search", "observed-search", "longnames", "term-budget", "byte-budget", "updated", "withdrawn", "navigation"]
        guard allowed.contains(fixture), let initial = FixtureModel.initial[fixture] else {
            throw FixtureReason.invalidInput
        }
        fixtureName = fixture // Recorded only once it is one of the finite names above.
        let body: Data
        let snapshot: SupportDictionaryPublication
        let updated: Data
        let replacement: SupportDictionaryPublication
        do {
            body = try FixtureData.body(fixture: fixture)
            snapshot = try JSONDecoder().decode(SupportDictionaryPublication.self, from: body)
            updated = try FixtureData.body(fixture: fixture, replacement: true)
            replacement = try JSONDecoder().decode(SupportDictionaryPublication.self, from: updated)
        } catch { throw FixtureReason.syntheticData }
        phase = .preflight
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
        if fixture == "offline" { await dictionary.refresh() } // A 503 after a current publication.
        // Every expected count, the held publication and the exclusion are compared
        // here, before any window exists and before the interface is driven.
        let held = initial.state == "ready" || initial.state == "offline"
        try await verifyModel(initial, version: held ? snapshot.version : nil, dictionary: dictionary,
                              vocabulary: vocabulary, transport: transport)
        if ["longnames", "term-budget", "byte-budget"].contains(fixture) {
            guard let excluded = snapshot.terms.last,
                  !vocabulary.includesCompanySpelling(excluded.canonicalSpelling),
                  vocabulary.companyCoverage.omittedTermCount > 0 else {
                throw FixtureReason.modelExclusion
            }
        }
        interactions.append(["name": "synthetic model state verified before any window exists", "status": "observed"])
        phase = .window
        let surface = FixtureHost(dictionary: dictionary, vocabulary: vocabulary) { [weak self] enabled in
            self?.environmentEnabled = enabled
        }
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
                                     dark: look == "dark", reason: .initialSurfaceTimeout)
        phase = .interface
        try await activateAccessibility(window, surface: surface, size: requestedSize)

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
        /// The interface must show the model state that was already verified.
        func verifySummary(_ state: SupportCompanyDictionary.State, model: ModelState) async throws {
            let expected: String
            switch state {
            case .loading: expected = "Checking ForIT Support for company terms…"
            case .unavailable: expected = "Company terms are unavailable. Dictate will check ForIT Support again automatically."
            case .offline: expected = "Using the saved company terms. They may be out of date until ForIT Support is available."
            case .ready: expected = "Synced with ForIT Support"
            }
            try await OwnUI.wait(.statusTimeout) {
                dictionary.state == state && reads("dictate.companyDictionary.status", expected)
            }
            if model.terms > 0 {
                let coverage = "\(model.included) of \(model.terms) company terms included in your vocabulary"
                try await OwnUI.wait(.coverageTimeout) {
                    reads("dictate.companyDictionary.coverage", coverage)
                }
            }
            interactions.append(["name": "verified accessible status and coverage for \(state)", "status": "observed"])
        }
        var currentModel = initial
        var currentVersion: String? = held ? snapshot.version : nil
        switch fixture {
        case "loading": try await verifySummary(.loading, model: initial)
        case "unavailable": try await verifySummary(.unavailable, model: initial)
        case "offline": try await verifySummary(.offline, model: initial)
        default: try await verifySummary(.ready, model: initial)
        }
        if ["full", "offline", "search", "observed-search", "longnames", "updated", "withdrawn", "navigation"].contains(fixture) {
            try await OwnUI.wait(.termTimeout) { visible(originalID) }
            interactions.append(["name": "canonical spelling present on initial Dictionary section", "status": "observed"])
        }
        if fixture == "empty" {
            try await OwnUI.wait(.emptyListTimeout) { visible("dictate.companyDictionary.empty") }
        }
        if fixture == "updated" || fixture == "withdrawn" {
            guard let refreshed = FixtureModel.refreshed[fixture] else { throw FixtureReason.invalidInput }
            phase = .refresh
            await dictionary.refresh()
            // Compare the model first; the interface waits below then show only rendering.
            currentModel = refreshed
            currentVersion = fixture == "updated" ? replacement.version : nil
            try await verifyModel(refreshed, version: currentVersion, dictionary: dictionary,
                                  vocabulary: vocabulary, transport: transport)
            if fixture == "withdrawn", let first = snapshot.terms.first {
                // Ended access must leave no company spelling in the vocabulary.
                guard !vocabulary.includesCompanySpelling(first.canonicalSpelling) else {
                    throw FixtureReason.modelWithdrawal
                }
            }
            interactions.append(["name": "synthetic model state verified after the second response", "status": "observed"])
            phase = .interface
            try await OwnUI.wait(.previousTermTimeout) { !visible(originalID) }
            try await verifySummary(fixture == "updated" ? .ready : .unavailable, model: refreshed)
            if fixture == "updated" {
                try await OwnUI.wait(.updatedTermTimeout) { visible(changedID) }
            }
            interactions.append(["name": "cloud revision or withdrawal updates the open Dictionary", "status": "observed"])
        }
        if fixture == "search" || fixture == "observed-search" {
            try await search(fixture == "search" ? "ember wash" : "amber wosh",
                             in: window, expectedRow: rowPrefix + snapshot.terms[1].id)
            interactions.append(["name": "search field matches a spoken form", "status": "observed"])
        }
        if ["longnames", "term-budget", "byte-budget"].contains(fixture) {
            guard let excluded = snapshot.terms.last else { throw FixtureReason.modelExclusion }
            if fixture != "longnames" {
                let query = fixture == "term-budget" ? "Fablegrain 279" : "Fablegrain 054"
                try await search(query, in: window, expectedRow: rowPrefix + excluded.id)
            }
            try await OwnUI.wait(.exclusionTimeout) {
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
                try await selectSection(title, in: window, destination: id)
            }
            interactions.append(["name": "native sections switch and return to company terms", "status": "observed"])
        }
        let nodes = OwnUI.nodes()
        let forbidden = ["connect company dictionary", "sign in", "sign out", "connect account"]
        guard window.attachedSheet == nil, !nodes.contains(where: { $0.text.contains { forbidden.contains($0.lowercased()) } }) else {
            throw FixtureReason.accountInterface
        }
        interactions.append(["name": "no account action or sign-in prompt", "status": "observed"])
        phase = .capture
        let capturedSurface = try await prepareSurface(parent: window, size: requestedSize,
                                                       appearance: appearance, dark: look == "dark",
                                                       reason: .finalSurfaceTimeout)
        // The recorded model is the one last compared, not a later reading.
        try await verifyModel(currentModel, version: currentVersion, dictionary: dictionary,
                              vocabulary: vocabulary, transport: transport)
        let finalNodes = OwnUI.nodes()
        let evidence: [String: Any] = [
            "schema": "forit.dictate.company-ui-fixture.v4", "fixture": fixture,
            "fixtureVersion": "synthetic-support-feed-4",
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
            "modelState": (observedModel ?? currentModel).record, "expectedModelState": currentModel.record,
            "interactions": interactions, "hierarchy": finalNodes.map(\.record),
            "accessibility": accessibilityDetail(finalNodes),
            "searchAttempts": searchAttempts, "navigationAttempts": navigationAttempts,
            "capture": "pending shared own-window-server receipt",
            "unexercised": ["full app window chrome and sidebar", "VoiceOver operation", "full Tab order", "production network"],
        ]
        do {
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("fixture-result.json"), options: .atomic)
        } catch { throw FixtureReason.resultWrite }
        let fixtures = Dictionary(uniqueKeysWithValues: allowed.map { ($0, ForITStandaloneMacHarness.SurfaceKind.ordinaryWindow) })
        let handled: Bool
        do {
            handled = try ForITStandaloneMacHarness.runIfRequested(allowedFixtures: fixtures, outputDirectory: capture,
                makeSurface: { _ in .ordinaryWindow(capturedSurface) })
        } catch { throw FixtureReason.harness(error) }
        guard handled else { throw FixtureReason.harnessUnhandled }
    }

    /// The closed record is written first and alone. Review detail, which holds
    /// only synthetic interface text, goes to a separate file a caller need not read.
    private func writeFailure(_ error: Error) {
        fputs("Company UI fixture failed; inspect retained fixture-failure.json.\n", stderr)
        guard let ownedOutput else { return }
        let reason = (error as? FixtureReason) ?? .otherError
        var value: [String: Any] = ["schema": "forit.dictate.company-ui-fixture-failure.v2", "status": "FAIL",
                                    "phase": phase.rawValue, "reason": reason.rawValue,
                                    "interactionCount": interactions.count]
        if let fixtureName { value["fixture"] = fixtureName }
        if let expectedModel, let observedModel {
            value["expectedModelState"] = expectedModel.record
            value["modelState"] = observedModel.record
        }
        if let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
            try? bytes.write(to: ownedOutput.appendingPathComponent("fixture-failure.json"), options: .atomic)
        }
        let nodes = OwnUI.nodes()
        var detail: [String: Any] = ["hierarchy": nodes.map(\.record), "interactions": interactions,
                                     "searchAttempts": searchAttempts, "navigationAttempts": navigationAttempts,
                                     "accessibility": accessibilityDetail(nodes)]
        if let surfaceDetail { detail["surface"] = surfaceDetail }
        if let bytes = try? JSONSerialization.data(withJSONObject: detail, options: [.prettyPrinted, .sortedKeys]) {
            try? bytes.write(to: ownedOutput.appendingPathComponent("fixture-failure-detail.json"), options: .atomic)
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
