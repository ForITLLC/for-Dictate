import ForITCommon
import SwiftUI
import XCTest
import os
@testable import VoiceInk

final class DictateLocalDiagnosticsTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let consent = DictateDiagnosticsConsent(domain: "io.forit.fixture." + UUID().uuidString)

    override func tearDownWithError() throws {
        try consent.write(false)
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    @MainActor private func controller(using override: DictateDiagnosticsConsent? = nil, directory: URL? = nil) throws -> DictateLocalDiagnostics {
        let preference = override ?? consent
        let ring = try XCTUnwrap(ForITLocalDiagnostics(bundleIdentifier: "io.forit.fixture", applicationSupport: directory ?? root) {
            try preference.read()
        })
        return DictateLocalDiagnostics(ring: ring, consent: preference)
    }

    @MainActor func testRecordingRequiresOptInAndReadbackUsesCurrentConsentPeriod() async throws {
        let model = try controller()
        XCTAssertFalse(model.enabled)
        model.recordSilentInput()
        XCTAssertNil(model.latestSilentInput)
        model.setEnabled(true)
        XCTAssertTrue(try consent.read())
        let start = model.observationStart
        model.recordSilentInput()
        model.refreshEvidence()
        let observed = try XCTUnwrap(model.latestSilentInput)
        XCTAssertGreaterThan(observed, start)
        XCTAssertLessThanOrEqual(observed, Date())
        model.setEnabled(false)
        XCTAssertFalse(try consent.read())
        XCTAssertNil(model.latestSilentInput)
        model.setEnabled(true)
        XCTAssertNil(model.latestSilentInput)
        // The same opt-in contract also applies when management changes under a live app.
        try verifyManagedObservationLifecycle()
        try verifyUserCanStopManagedObservation()
    }

    @MainActor private func verifyManagedObservationLifecycle() throws {
        // Use a second fixture directory: the ordinary controller owns its ring lock.
        let unmanaged = DictateDiagnosticsConsent(domain: consent.domain + ".unforced")
        CFPreferencesSetAppValue(DictateDiagnosticsConsent.managedKey as CFString, kCFBooleanTrue,
                                 unmanaged.domain as CFString)
        defer {
            CFPreferencesSetAppValue(DictateDiagnosticsConsent.managedKey as CFString, nil, unmanaged.domain as CFString)
            CFPreferencesAppSynchronize(unmanaged.domain as CFString)
        }
        XCTAssertTrue(CFPreferencesAppSynchronize(unmanaged.domain as CFString))
        XCTAssertNil(try unmanaged.managedValue(unmanaged.domain))
        XCTAssertFalse(try unmanaged.read())

        let directory = root.appendingPathComponent("managed")
        let policy = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let preference = DictateDiagnosticsConsent(domain: consent.domain + ".managed",
                                                  managedValue: { _ in policy.withLock { $0 } })
        defer {
            try? preference.write(false)
            try? preference.saveManagedStart(nil)
        }
        let start: Date
        let event: Date
        do {
            let first = try controller(using: preference, directory: directory)
            XCTAssertFalse(first.enabled)
            policy.withLock { $0 = true }
            first.refreshPolicy()
            start = first.observationStart
            XCTAssertEqual(try preference.managedStart(), start.timeIntervalSince1970)
            first.recordSilentInput()
            event = try XCTUnwrap(first.latestSilentInput)
            first.refreshPolicy()
            XCTAssertEqual(first.observationStart, start)
        }
        let model = try controller(using: preference, directory: directory)
        XCTAssertEqual(model.observationStart.timeIntervalSince1970, start.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertEqual(model.latestSilentInput, event)

        policy.withLock { $0 = nil }
        model.refreshPolicy()
        XCTAssertFalse(model.enabled)
        XCTAssertNil(model.latestSilentInput)
        XCTAssertNil(try preference.managedStart())
        XCTAssertFalse(try preference.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("io.forit.fixture/Diagnostics/ring.json").path))

        model.setEnabled(true)
        policy.withLock { $0 = false }
        model.recordSilentInput()
        XCTAssertFalse(model.enabled)
        XCTAssertNil(model.latestSilentInput)
        XCTAssertEqual(try preference.managedStart(), 0)
        policy.withLock { $0 = nil }
        model.refreshPolicy()
        XCTAssertTrue(model.enabled)
        XCTAssertNil(model.latestSilentInput)
        XCTAssertNil(try preference.managedStart())
    }

    @MainActor private func verifyUserCanStopManagedObservation() throws {
        let policy = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let preference = DictateDiagnosticsConsent(domain: consent.domain + ".stop",
                                                  managedValue: { _ in policy.withLock { $0 } })
        defer {
            try? preference.write(false)
            try? preference.saveManagedStart(nil)
        }
        let directory = root.appendingPathComponent("stop")
        do {
            let model = try controller(using: preference, directory: directory)
            model.setEnabled(true)
            policy.withLock { $0 = true }
            model.recordSilentInput()
            XCTAssertNotNil(model.latestSilentInput)
            model.setEnabled(false)
            XCTAssertFalse(model.enabled)
            XCTAssertFalse(try preference.read())
            XCTAssertEqual(try preference.managedStart(), DictateDiagnosticsConsent.stoppedByUser)
            XCTAssertNil(model.latestSilentInput)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("io.forit.fixture/Diagnostics/ring.json").path))
        }
        let relaunched = try controller(using: preference, directory: directory)
        for applied in [true, false, true] {
            policy.withLock { $0 = applied }
            relaunched.recordSilentInput()
            XCTAssertFalse(relaunched.enabled)
            XCTAssertNil(relaunched.latestSilentInput)
            XCTAssertEqual(try preference.managedStart(), DictateDiagnosticsConsent.stoppedByUser)
        }
        policy.withLock { $0 = nil }
        relaunched.refreshPolicy()
        XCTAssertFalse(relaunched.enabled)
        XCTAssertNil(try preference.managedStart())
    }

    @MainActor func testCompetingWriterCanRetryWhenOwnerExits() async throws {
        var first: DictateLocalDiagnostics? = try controller()
        first?.setEnabled(true)
        let second = try controller()
        XCTAssertEqual(second.failure, .unavailable)
        XCTAssertFalse(second.enabled)
        first = nil
        second.retry()
        XCTAssertNil(second.failure)
        XCTAssertTrue(second.enabled)
    }

    @MainActor func testRevocationSurvivesErasureFailureAndRetry() async throws {
        let model = try controller()
        model.setEnabled(true)
        let file = root.appendingPathComponent("io.forit.fixture/Diagnostics/ring.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        model.setEnabled(false)
        XCTAssertFalse(try consent.read())
        XCTAssertFalse(model.enabled)
        XCTAssertEqual(model.failure, .erase)
        try FileManager.default.removeItem(at: file)
        model.retry()
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.enabled)
    }
    @MainActor func testCorruptRingOnLaunchCanStillBeRevokedAndErased() async throws {
        var initial: DictateLocalDiagnostics? = try controller()
        initial?.setEnabled(true)
        initial = nil
        let file = root.appendingPathComponent("io.forit.fixture/Diagnostics/ring.json")
        try Data("malformed".utf8).write(to: file)
        let model = try controller()
        XCTAssertEqual(model.failure, .resume)
        model.setEnabled(false)
        XCTAssertFalse(try consent.read())
        XCTAssertNil(model.failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor func testSettingsRowsRenderBeforeAndAfterOptIn() async throws {
        let model = try controller()
        func preview() throws -> Data {
            let view = Form {
                Section("Diagnostics") { LocalDiagnosticsSettingsRows(diagnostics: model) }
            }
            .formStyle(.grouped)
            .frame(width: 540, height: 240)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .aqua)
            host.frame.size = CGSize(width: 540, height: 240)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let off = try preview()
        model.setEnabled(true)
        model.recordSilentInput()
        let on = try preview()
        XCTAssertNotEqual(off, on)
        if let path = ProcessInfo.processInfo.environment["FORIT_DIAGNOSTICS_PREVIEWS"] {
            let samples = ["off": off.base64EncodedString(), "on": on.base64EncodedString()]
            try JSONEncoder().encode(samples).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
