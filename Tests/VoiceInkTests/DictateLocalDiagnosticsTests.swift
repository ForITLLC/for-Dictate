import ForITCommon
import XCTest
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

    @MainActor private func controller() throws -> DictateLocalDiagnostics {
        let preference = consent
        let ring = try XCTUnwrap(ForITLocalDiagnostics(bundleIdentifier: "io.forit.fixture", applicationSupport: root) {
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
}
