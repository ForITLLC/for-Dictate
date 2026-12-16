import Foundation
import XCTest
@testable import VoiceInk

final class LaunchAtLoginDefaultTests: XCTestCase {
    private let release = LaunchAtLoginDefault.releaseBundleIdentifier
    private let home = URL(fileURLWithPath: "/Users/person", isDirectory: true)
    private let installed = URL(fileURLWithPath: "/Applications/ForIT Dictate.app", isDirectory: true)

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
        XCTAssertFalse(LaunchAtLoginDefault.mayRegisterAutomatically(.requiresApproval))
    }

    func testOnceAppliedTheDefaultNeverTurnsLaunchAtLoginBackOn() {
        for status in [LaunchAtLoginDefault.Status.enabled, .notRegistered, .requiresApproval, .notFound, .unknown] {
            XCTAssertEqual(decide(alreadyApplied: true, status: status), .none, "\(status)")
        }
    }

    func testAnUnknownStatusRegistersNothingAndRecordsNothing() {
        XCTAssertEqual(decide(status: .unknown), .none)
        XCTAssertFalse(LaunchAtLoginDefault.isSettled(.unknown))
        XCTAssertFalse(LaunchAtLoginDefault.mayRegisterAutomatically(.unknown))
    }

    func testOnlyTheInstalledReleaseIsEligible() {
        XCTAssertTrue(eligible())
        XCTAssertEqual(
            LaunchAtLoginDefault.decision(isEligibleInstall: false, alreadyApplied: false, status: .notRegistered),
            .none
        )
        XCTAssertTrue(eligible(bundleURL: home.appendingPathComponent("Applications/ForIT Dictate.app")))
        XCTAssertTrue(eligible(bundleURL: URL(fileURLWithPath: "/Applications/../Applications/ForIT Dictate.app")))

        for identifier in ["io.forit.dictate.dev", "io.forit.dictate.tests", "com.prakashjoshipax.VoiceInk", nil] {
            XCTAssertFalse(eligible(bundleIdentifier: identifier), "\(identifier ?? "nil")")
        }
        XCTAssertFalse(eligible(isLocalBuild: true))

        for path in [
            "/Users/person/Library/Developer/Xcode/DerivedData/VoiceInk-abc/Build/Products/Release/VoiceInk.app",
            "/Users/person/Downloads/ForIT Dictate.app",
            "/Volumes/ForIT Dictate/ForIT Dictate.app",
            "/Applications/Utilities/ForIT Dictate.app",
            "/private/var/folders/xy/T/AppTranslocation/1234/d/ForIT Dictate.app",
        ] {
            XCTAssertFalse(eligible(bundleURL: URL(fileURLWithPath: path)), path)
        }

        for key in LaunchAtLoginDefault.testHostEnvironmentKeys {
            XCTAssertFalse(eligible(environment: [key: "/tmp/x"]), key)
        }
    }

    func testTheReleaseTestHostRegistersNothingAndWritesNoPreference() async throws {
        // The scheme's test action builds Release, so the host app carries the
        // production bundle ID, runs from DerivedData and has XCTest's environment.
        let defaults = try makeDefaults()
        let isEligibleInstall = LaunchAtLoginDefault.isEligibleInstall(
            bundleIdentifier: release,
            bundleURL: URL(fileURLWithPath: "/Users/person/Library/Developer/Xcode/DerivedData/VoiceInk-abc/Build/Products/Release/VoiceInk.app"),
            homeDirectory: home,
            environment: ["XCTestConfigurationFilePath": "/tmp/session.xctestconfiguration"],
            isLocalBuild: false
        )
        var reads = 0
        var registrations = 0

        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: isEligibleInstall,
            defaults: defaults,
            readStatus: { reads += 1; return .notRegistered },
            registerAutomatically: { registrations += 1; return .enabled }
        )

        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(registrations, 0)
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey))
    }

    func testTheInstalledReleaseRegistersOnceAndRecordsIt() async throws {
        let defaults = try makeDefaults()
        var registrations = 0

        let first = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { .notRegistered },
            registerAutomatically: { registrations += 1; return .enabled }
        )
        let second = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { .notRegistered },
            registerAutomatically: { registrations += 1; return .enabled }
        )

        XCTAssertEqual(first, .registered(.enabled))
        XCTAssertEqual(second, .skipped)
        XCTAssertEqual(registrations, 1)
        XCTAssertTrue(LaunchAtLoginDefault.hasApplied(in: defaults))
    }

    func testASwitchOffBetweenTheCheckAndTheWriteStands() async throws {
        // The launch check saw no registration; by the write the person had
        // switched Dictate off in System Settings, so the write registers nothing.
        let defaults = try makeDefaults()
        let statusAtWrite = LaunchAtLoginDefault.Status.requiresApproval
        XCTAssertFalse(LaunchAtLoginDefault.mayRegisterAutomatically(statusAtWrite))

        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { .notRegistered },
            registerAutomatically: { statusAtWrite }
        )

        XCTAssertEqual(outcome, .registered(.requiresApproval))
        XCTAssertTrue(LaunchAtLoginDefault.hasApplied(in: defaults))
    }

    func testAnUnknownStatusAtLaunchLeavesThePreferenceUnwritten() async throws {
        let defaults = try makeDefaults()
        var registrations = 0

        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { .unknown },
            registerAutomatically: { registrations += 1; return .enabled }
        )

        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(registrations, 0)
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey))
    }

    func testAFailedRegistrationIsTriedAgainOnTheNextLaunch() async throws {
        let defaults = try makeDefaults()
        XCTAssertTrue(LaunchAtLoginDefault.isSettled(.enabled))

        for status in [LaunchAtLoginDefault.Status.notRegistered, .notFound, .unknown] {
            XCTAssertFalse(LaunchAtLoginDefault.isSettled(status), "\(status)")
            let outcome = await LaunchAtLoginDefault.apply(
                isEligibleInstall: true,
                defaults: defaults,
                readStatus: { .notRegistered },
                registerAutomatically: { status }
            )
            XCTAssertEqual(outcome, .notApplied(status), "\(status)")
            XCTAssertFalse(LaunchAtLoginDefault.hasApplied(in: defaults), "\(status)")
        }
    }

    func testTheAppliedDefaultIsKeptInTheAppPreferences() throws {
        let defaults = try makeDefaults()

        XCTAssertFalse(LaunchAtLoginDefault.hasApplied(in: defaults))
        LaunchAtLoginDefault.recordApplied(in: defaults)
        XCTAssertTrue(LaunchAtLoginDefault.hasApplied(in: defaults))
        XCTAssertTrue(defaults.bool(forKey: "LaunchAtLoginForITDefaultApplied"))
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "io.forit.dictate.tests.launch-at-login.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func eligible(
        bundleIdentifier: String?? = .none,
        bundleURL: URL? = nil,
        environment: [String: String] = [:],
        isLocalBuild: Bool = false
    ) -> Bool {
        LaunchAtLoginDefault.isEligibleInstall(
            bundleIdentifier: bundleIdentifier ?? release,
            bundleURL: bundleURL ?? installed,
            homeDirectory: home,
            environment: environment,
            isLocalBuild: isLocalBuild
        )
    }

    private func decide(
        alreadyApplied: Bool = false,
        status: LaunchAtLoginDefault.Status
    ) -> LaunchAtLoginDefault.Decision {
        LaunchAtLoginDefault.decision(isEligibleInstall: true, alreadyApplied: alreadyApplied, status: status)
    }
}
