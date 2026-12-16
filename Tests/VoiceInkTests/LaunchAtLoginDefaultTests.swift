import Foundation
import XCTest
@testable import VoiceInk

final class LaunchAtLoginDefaultTests: XCTestCase {
    private let release = LaunchAtLoginDefault.releaseBundleIdentifier

    func testFirstLaunchOfTheReleaseRegistersToOpenAtLogin() {
        for status in [LaunchAtLoginDefault.Status.notRegistered, .notFound] {
            XCTAssertEqual(decide(status: status), .register, "\(status)")
        }
    }

    func testAnAppAlreadyOpeningAtLoginIsRecordedWithoutRegisteringAgain() {
        XCTAssertEqual(decide(status: .enabled), .recordApplied)
    }

    func testSwitchedOffInSystemSettingsStaysOff() {
        XCTAssertEqual(decide(status: .requiresApproval), .recordApplied)
        XCTAssertTrue(LaunchAtLoginDefault.isSettled(.requiresApproval))
    }

    func testOnceAppliedTheDefaultNeverTurnsLaunchAtLoginBackOn() {
        for status in [LaunchAtLoginDefault.Status.enabled, .notRegistered, .requiresApproval, .notFound] {
            XCTAssertEqual(decide(alreadyApplied: true, status: status), .none, "\(status)")
        }
    }

    func testDevTestAndLocalBuildsLeaveLoginItemsAlone() {
        for identifier in ["io.forit.dictate.dev", "io.forit.dictate.tests", "com.prakashjoshipax.VoiceInk", nil] {
            XCTAssertEqual(decide(bundleIdentifier: identifier, status: .notRegistered), .none, "\(identifier ?? "nil")")
        }
        XCTAssertEqual(decide(isLocalBuild: true, status: .notRegistered), .none)
    }

    func testAFailedRegistrationIsTriedAgainOnTheNextLaunch() {
        XCTAssertTrue(LaunchAtLoginDefault.isSettled(.enabled))
        for status in [LaunchAtLoginDefault.Status.notRegistered, .notFound] {
            XCTAssertFalse(LaunchAtLoginDefault.isSettled(status), "\(status)")
            XCTAssertEqual(decide(alreadyApplied: false, status: status), .register, "\(status)")
        }
    }

    func testTheAppliedDefaultIsKeptInTheAppPreferences() throws {
        let suite = "io.forit.dictate.tests.launch-at-login.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(LaunchAtLoginDefault.hasApplied(in: defaults))
        LaunchAtLoginDefault.recordApplied(in: defaults)
        XCTAssertTrue(LaunchAtLoginDefault.hasApplied(in: defaults))
        XCTAssertTrue(defaults.bool(forKey: "LaunchAtLoginForITDefaultApplied"))
    }

    private func decide(
        bundleIdentifier: String?? = .none,
        isLocalBuild: Bool = false,
        alreadyApplied: Bool = false,
        status: LaunchAtLoginDefault.Status
    ) -> LaunchAtLoginDefault.Decision {
        LaunchAtLoginDefault.decision(
            bundleIdentifier: bundleIdentifier ?? release,
            isLocalBuild: isLocalBuild,
            alreadyApplied: alreadyApplied,
            status: status
        )
    }
}
