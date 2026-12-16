import Foundation
import XCTest
@testable import VoiceInk

/// A login item whose status the test sets, counting `register()` calls.
final class LoginItemSpy: LaunchAtLoginService {
    var current: LaunchAtLoginDefault.Status
    var statusAfterRegister: LaunchAtLoginDefault.Status = .enabled
    var registerError: Error?
    private(set) var registerCalls = 0
    private(set) var statusReads = 0

    init(_ current: LaunchAtLoginDefault.Status) {
        self.current = current
    }

    var status: LaunchAtLoginDefault.Status {
        statusReads += 1
        return current
    }

    func register() throws {
        registerCalls += 1
        if let registerError {
            throw registerError
        }
        current = statusAfterRegister
    }
}

final class LaunchAtLoginDefaultTests: XCTestCase {
    /// A release ID read through the same Info.plist lookup the app uses.
    private let release = LaunchAtLoginDefault.releaseBundleIdentifier(
        infoDictionary: [LaunchAtLoginDefault.releaseIdentifierInfoKey: "example.dictate.release"]
    )
    /// The system's Applications folders (empty where the platform has none), plus
    /// one injected folder so the rule is exercised on every platform.
    private let lookedUpFolders = LaunchAtLoginDefault.applicationFolders()
    private let injectedFolder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("Applications-\(UUID().uuidString)", isDirectory: true)
    private var applicationFolders: [URL] { lookedUpFolders + [injectedFolder] }
    private var installed: URL { injectedFolder.appendingPathComponent("ForIT Dictate.app", isDirectory: true) }

    func testFirstLaunchOfTheReleaseRegistersToOpenAtLogin() {
        for status in [LaunchAtLoginDefault.Status.notRegistered, .notFound] {
            XCTAssertEqual(decide(status: status), .register, "\(status)")
        }
    }

    func testAnAppAlreadyOpeningAtLoginIsRecordedWithoutRegisteringAgain() {
        XCTAssertEqual(decide(status: .enabled), .recordApplied)
    }

    func testAnItemAwaitingApprovalIsLeftAsItIs() {
        XCTAssertEqual(decide(status: .requiresApproval), .recordApplied)
        XCTAssertTrue(LaunchAtLoginDefault.isSettled(.requiresApproval))
        XCTAssertFalse(LaunchAtLoginDefault.mayRegisterAutomatically(.requiresApproval))
    }

    func testOnceAppliedOrUnreadableTheDefaultNeverTurnsLaunchAtLoginBackOn() {
        for state in [LaunchAtLoginDefault.AppliedState.applied, .invalid] {
            for status in [LaunchAtLoginDefault.Status.enabled, .notRegistered, .requiresApproval, .notFound, .unknown] {
                XCTAssertEqual(decide(appliedState: state, status: status), .none, "\(state) \(status)")
            }
        }
    }

    func testAnUnknownStatusRegistersNothingAndRecordsNothing() {
        XCTAssertEqual(decide(status: .unknown), .none)
        XCTAssertFalse(LaunchAtLoginDefault.isSettled(.unknown))
        XCTAssertFalse(LaunchAtLoginDefault.mayRegisterAutomatically(.unknown))
    }

    func testTheReleaseIdentityComesFromTheBuildConfiguration() throws {
        let key = LaunchAtLoginDefault.releaseIdentifierInfoKey
        XCTAssertEqual(LaunchAtLoginDefault.releaseBundleIdentifier(infoDictionary: [key: "example.release"]), "example.release")
        XCTAssertEqual(LaunchAtLoginDefault.releaseBundleIdentifier(infoDictionary: [key: " example.release\n"]), "example.release")

        // Debug leaves the setting undefined and `make local` empties it.
        let undeclared: [[String: Any]?] = [
            nil, [:], [key: ""], [key: "  "], [key: "$(FORIT_RELEASE_BUNDLE_IDENTIFIER)"], [key: 1],
        ]
        for info in undeclared {
            XCTAssertNil(LaunchAtLoginDefault.releaseBundleIdentifier(infoDictionary: info), "\(String(describing: info))")
        }

        // A build that declares no release is never eligible, whatever its ID.
        let release = try XCTUnwrap(release)
        for identifier in [release, "example.other", nil] {
            XCTAssertFalse(
                LaunchAtLoginDefault.isEligibleInstall(
                    bundleIdentifier: identifier,
                    releaseBundleIdentifier: nil,
                    bundleURL: installed,
                    applicationFolders: applicationFolders,
                    environment: [:],
                    isLocalBuild: false
                ),
                identifier ?? "nil"
            )
        }
    }

    func testTheApplicationFoldersComeFromTheSystemLookup() {
        XCTAssertEqual(
            lookedUpFolders,
            FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        )
        #if os(macOS)
            XCTAssertFalse(lookedUpFolders.isEmpty)
        #endif
        for folder in lookedUpFolders {
            XCTAssertTrue(eligible(bundleURL: folder.appendingPathComponent("ForIT Dictate.app")), folder.path)
            XCTAssertFalse(eligible(bundleURL: folder.appendingPathComponent("Utilities/ForIT Dictate.app")), folder.path)
        }
    }

    func testOnlyTheInstalledReleaseIsEligible() {
        XCTAssertNotNil(release)
        XCTAssertTrue(eligible())
        XCTAssertEqual(
            LaunchAtLoginDefault.decision(isEligibleInstall: false, appliedState: .absent, status: .notRegistered),
            .none
        )
        XCTAssertTrue(eligible(bundleURL: injectedFolder.appendingPathComponent("../\(injectedFolder.lastPathComponent)/ForIT Dictate.app")))

        for identifier in [(release ?? "") + ".dev", "example.other", nil] {
            XCTAssertFalse(eligible(bundleIdentifier: identifier), "\(identifier ?? "nil")")
        }
        XCTAssertFalse(eligible(isLocalBuild: true))

        for url in [
            URL(fileURLWithPath: "/Users/person/Library/Developer/Xcode/DerivedData/VoiceInk-abc/Build/Products/Release/VoiceInk.app"),
            URL(fileURLWithPath: "/Users/person/Downloads/ForIT Dictate.app"),
            URL(fileURLWithPath: "/Volumes/ForIT Dictate/ForIT Dictate.app"),
            URL(fileURLWithPath: "/private/var/folders/xy/T/AppTranslocation/1234/d/ForIT Dictate.app"),
            injectedFolder.appendingPathComponent("Utilities/ForIT Dictate.app"),
            injectedFolder.deletingLastPathComponent().appendingPathComponent("ForIT Dictate.app"),
        ] {
            XCTAssertFalse(eligible(bundleURL: url), url.path)
        }
        XCTAssertFalse(eligible(applicationFolders: []))

        for key in LaunchAtLoginDefault.testHostEnvironmentKeys {
            XCTAssertFalse(eligible(environment: [key: "/tmp/x"]), key)
            XCTAssertTrue(LaunchAtLoginDefault.isTestHost(environment: [key: "/tmp/x"]), key)
        }
        XCTAssertFalse(LaunchAtLoginDefault.isTestHost(environment: [:]))
    }

    func testTheReleaseTestHostRegistersNothingAndWritesNoPreference() async throws {
        // The scheme's test action builds Release, so the host app declares the
        // release ID, runs from DerivedData and has XCTest's environment.
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.notRegistered)
        let isEligibleInstall = LaunchAtLoginDefault.isEligibleInstall(
            bundleIdentifier: release,
            releaseBundleIdentifier: release,
            bundleURL: URL(fileURLWithPath: "/Users/person/Library/Developer/Xcode/DerivedData/VoiceInk-abc/Build/Products/Release/VoiceInk.app"),
            applicationFolders: applicationFolders,
            environment: ["XCTestConfigurationFilePath": "/tmp/session.xctestconfiguration"],
            isLocalBuild: false
        )

        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: isEligibleInstall,
            defaults: defaults,
            readStatus: { spy.status },
            registerAutomatically: { LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults) }
        )

        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(spy.statusReads, 0)
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey))
    }

    func testTheInstalledReleaseRegistersOnceAndRecordsIt() async throws {
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.notRegistered)

        let first = await applyWithRealWrite(spy: spy, defaults: defaults)
        // The person removes Dictate from Open at Login in System Settings.
        spy.current = .notRegistered
        let second = await applyWithRealWrite(spy: spy, defaults: defaults)

        XCTAssertEqual(first, .registered(.enabled))
        XCTAssertEqual(second, .skipped)
        XCTAssertEqual(spy.registerCalls, 1)
        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .applied)
    }

    func testTheWriteLeavesAnItemAwaitingApprovalAlone() async throws {
        // The launch check saw no registration; by the write the item was
        // registered but awaiting approval in Login Items.
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.requiresApproval)

        XCTAssertEqual(
            LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults),
            .declined(.requiresApproval)
        )
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertEqual(spy.current, .requiresApproval)
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey), "the write never writes the marker")

        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { .notRegistered },
            registerAutomatically: { LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults) }
        )

        XCTAssertEqual(outcome, .keptExisting(.requiresApproval))
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertEqual(spy.current, .requiresApproval)
        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .applied)
    }

    func testTheWriteLeavesAChoiceRecordedSinceTheCheckAlone() throws {
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.notRegistered)
        LaunchAtLoginDefault.recordApplied(in: defaults)

        XCTAssertEqual(
            LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults),
            .declined(.notRegistered)
        )
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertEqual(spy.current, .notRegistered)
    }

    func testAnUnreadableMarkerFailsClosedAndIsLeftAsItIs() async throws {
        let malformed: [Any] = [false, "true", Data([1]), ["applied": true]]
        for value in malformed {
            let defaults = try makeDefaults()
            defaults.set(value, forKey: LaunchAtLoginDefault.appliedKey)
            let spy = LoginItemSpy(.notRegistered)

            XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .invalid, "\(value)")
            XCTAssertEqual(
                LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults),
                .declined(.notRegistered),
                "\(value)"
            )
            let outcome = await LaunchAtLoginDefault.apply(
                isEligibleInstall: true,
                defaults: defaults,
                readStatus: { spy.status },
                registerAutomatically: { LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults) }
            )

            XCTAssertEqual(outcome, .markerUnreadable, "\(value)")
            XCTAssertEqual(spy.statusReads, 1, "only the direct write-time check above read the status")
            XCTAssertEqual(spy.registerCalls, 0, "\(value)")
            XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .invalid, "\(value)")
        }

        // The marker turns unreadable between the launch check and the write.
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.notRegistered)
        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { spy.status },
            registerAutomatically: {
                defaults.set("applied", forKey: LaunchAtLoginDefault.appliedKey)
                return LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults)
            }
        )
        XCTAssertEqual(outcome, .markerUnreadable)
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertEqual(defaults.string(forKey: LaunchAtLoginDefault.appliedKey), "applied")
    }

    func testTheRecordUsesWhatTheWriteObservedNotALaterRead() async throws {
        // The write saw `enabled`; the item is removed before any later read.
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.notRegistered)
        var launchReads = 0

        let outcome = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { launchReads += 1; return spy.status },
            registerAutomatically: {
                let observation = LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults)
                spy.current = .notRegistered
                return observation
            }
        )

        XCTAssertEqual(outcome, .registered(.enabled))
        XCTAssertEqual(launchReads, 1)
        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .applied)
    }

    func testAnUnknownStatusIsReportedAndLeavesThePreferenceUnwritten() async throws {
        // At the launch check.
        let defaults = try makeDefaults()
        let spy = LoginItemSpy(.unknown)

        let outcome = await applyWithRealWrite(spy: spy, defaults: defaults)

        XCTAssertEqual(outcome, .statusUnknown)
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey))

        // At the write.
        let atWrite = await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { .notRegistered },
            registerAutomatically: { LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults) }
        )

        XCTAssertEqual(atWrite, .statusUnknown)
        XCTAssertEqual(spy.registerCalls, 0)
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey))

        // Not eligible or already applied stays a plain skip.
        let ineligible = await LaunchAtLoginDefault.apply(
            isEligibleInstall: false,
            defaults: defaults,
            readStatus: { spy.status },
            registerAutomatically: { LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults) }
        )
        XCTAssertEqual(ineligible, .skipped)
        LaunchAtLoginDefault.recordApplied(in: defaults)
        let applied = await applyWithRealWrite(spy: spy, defaults: defaults)
        XCTAssertEqual(applied, .skipped)
    }

    func testAFailedRegistrationIsTriedAgainOnTheNextLaunch() async throws {
        struct Refused: Error {}
        let defaults = try makeDefaults()
        XCTAssertTrue(LaunchAtLoginDefault.isSettled(.enabled))

        for status in [LaunchAtLoginDefault.Status.notRegistered, .notFound, .unknown] {
            XCTAssertFalse(LaunchAtLoginDefault.isSettled(status), "\(status)")
            let spy = LoginItemSpy(.notRegistered)
            spy.statusAfterRegister = status
            let outcome = await applyWithRealWrite(spy: spy, defaults: defaults)
            XCTAssertEqual(outcome, .notApplied(status), "\(status)")
            XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .absent, "\(status)")
        }

        let spy = LoginItemSpy(.notRegistered)
        spy.registerError = Refused()
        let outcome = await applyWithRealWrite(spy: spy, defaults: defaults)
        XCTAssertEqual(outcome, .notApplied(.notRegistered))
        XCTAssertEqual(spy.registerCalls, 1)
        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .absent)
    }

    func testTheAppliedDefaultIsKeptInTheAppPreferences() throws {
        let defaults = try makeDefaults()

        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .absent)
        LaunchAtLoginDefault.recordApplied(in: defaults)
        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .applied)
        XCTAssertTrue(defaults.bool(forKey: "LaunchAtLoginForITDefaultApplied"))
    }

    private func applyWithRealWrite(spy: LoginItemSpy, defaults: UserDefaults) async -> LaunchAtLoginDefault.Outcome {
        await LaunchAtLoginDefault.apply(
            isEligibleInstall: true,
            defaults: defaults,
            readStatus: { spy.status },
            registerAutomatically: { LaunchAtLoginDefault.registerAutomatically(service: spy, defaults: defaults) }
        )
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
        applicationFolders folders: [URL]? = nil,
        environment: [String: String] = [:],
        isLocalBuild: Bool = false
    ) -> Bool {
        LaunchAtLoginDefault.isEligibleInstall(
            bundleIdentifier: bundleIdentifier ?? release,
            releaseBundleIdentifier: release,
            bundleURL: bundleURL ?? installed,
            applicationFolders: folders ?? applicationFolders,
            environment: environment,
            isLocalBuild: isLocalBuild
        )
    }

    private func decide(
        appliedState: LaunchAtLoginDefault.AppliedState = .absent,
        status: LaunchAtLoginDefault.Status
    ) -> LaunchAtLoginDefault.Decision {
        LaunchAtLoginDefault.decision(isEligibleInstall: true, appliedState: appliedState, status: status)
    }
}
