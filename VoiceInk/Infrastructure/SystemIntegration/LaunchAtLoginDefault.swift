import Foundation

/// The login item calls the write-time check needs: `SMAppService.mainApp` in the
/// app, a spy in the tests.
protocol LaunchAtLoginService {
    var status: LaunchAtLoginDefault.Status { get }
    func register() throws
}

/// ForIT Dictate opens at login on every ForIT Mac unless the person turns it off.
///
/// The default is applied once per Mac account, on the first launch of an installed
/// release that carries it. After that, Launch at Login in Dictate's settings or menu,
/// or the app's switch in System Settings > General > Login Items, decides, and
/// Dictate never turns it back on by itself. A registration that fails is tried again
/// on the next launch, because the default has not been applied yet.
///
/// Design: docs/launch-at-login.md.
enum LaunchAtLoginDefault {
    static let releaseBundleIdentifier = "io.forit.dictate"
    static let appliedKey = "LaunchAtLoginForITDefaultApplied"

    /// Environment keys Xcode sets in an XCTest host process.
    static let testHostEnvironmentKeys = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]

    /// The app's login item registration, as `SMAppService.Status` reports it.
    enum Status: Equatable, Sendable {
        case enabled
        case notRegistered
        /// Registered, but switched off in System Settings, by the person or by
        /// device management. That choice stands.
        case requiresApproval
        case notFound
        /// A status this build does not know. Nothing is registered or recorded.
        case unknown
    }

    /// The applied marker in the app's preferences.
    enum AppliedState: Equatable, Sendable {
        /// Never written: the default has not been applied on this Mac account.
        case absent
        /// `true`: the default or the person's choice has been recorded.
        case applied
        /// Anything else. Dictate cannot tell what happened, so it writes nothing
        /// automatically and leaves the value as it is.
        case invalid
    }

    enum Decision: Equatable, Sendable {
        /// Register the app to open at login. Record the default as applied only
        /// if the registration settles (see `isSettled(_:)`).
        case register
        /// Leave the registration as it is and record the default as applied.
        case recordApplied
        /// Do nothing.
        case none
    }

    /// What the automatic registration saw and did at the moment of writing.
    enum WriteObservation: Equatable, Sendable {
        /// `register()` was called. The status is the one read right after it.
        case registered(Status, errorDescription: String?)
        /// The write-time check left the registration alone. The status is the
        /// one it read.
        case declined(Status)
        /// The person's choice replaced the request before it ran.
        case superseded
    }

    enum Outcome: Equatable, Sendable {
        /// Not an installed release, already applied, an unreadable marker, an
        /// unknown status, or superseded by the person's choice: nothing was
        /// registered and nothing was recorded.
        case skipped
        /// The existing registration was kept and the default recorded.
        case keptExisting(Status)
        /// Registered and recorded.
        case registered(Status)
        /// The registration did not settle. Nothing was recorded, so the next
        /// launch tries again.
        case notApplied(Status)
    }

    /// Whether this process runs inside an XCTest host.
    static func isTestHost(environment: [String: String]) -> Bool {
        testHostEnvironmentKeys.contains { environment[$0] != nil }
    }

    /// Only the installed release takes the default: the production bundle ID, in
    /// /Applications or ~/Applications, not a `make local` build and not an XCTest
    /// host. The scheme's Release test action and copies run from DerivedData or
    /// Downloads carry the production ID too, so the ID alone is not enough.
    static func isEligibleInstall(
        bundleIdentifier: String?,
        bundleURL: URL,
        homeDirectory: URL,
        environment: [String: String],
        isLocalBuild: Bool
    ) -> Bool {
        guard bundleIdentifier == releaseBundleIdentifier, !isLocalBuild else { return false }
        guard !isTestHost(environment: environment) else { return false }

        let folder = bundleURL.standardizedFileURL.deletingLastPathComponent().path
        let applicationFolders = [
            "/Applications",
            homeDirectory.standardizedFileURL.appendingPathComponent("Applications").path,
        ]
        return applicationFolders.contains(folder)
    }

    static func decision(isEligibleInstall: Bool, appliedState: AppliedState, status: Status) -> Decision {
        guard isEligibleInstall, appliedState == .absent else { return .none }

        switch status {
        case .enabled, .requiresApproval:
            return .recordApplied
        case .notRegistered, .notFound:
            return .register
        case .unknown:
            return .none
        }
    }

    /// Whether an automatic registration may go ahead at the moment of writing.
    static func mayRegisterAutomatically(_ status: Status) -> Bool {
        status == .notRegistered || status == .notFound
    }

    /// Whether the registration status after an attempt settles the default.
    static func isSettled(_ status: Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }

    /// The automatic write. It reads the status and the applied marker again at
    /// the write, so a switch-off in System Settings (`requiresApproval`), a
    /// recorded choice or an unreadable marker since the launch check still
    /// stands. It never writes the marker.
    static func registerAutomatically(service: LaunchAtLoginService, defaults: UserDefaults) -> WriteObservation {
        let status = service.status
        guard mayRegisterAutomatically(status), appliedState(in: defaults) == .absent else {
            return .declined(status)
        }

        do {
            try service.register()
        } catch {
            return .registered(service.status, errorDescription: error.localizedDescription)
        }
        return .registered(service.status, errorDescription: nil)
    }

    /// Applies the default once. The record is based on what the write itself
    /// observed, never on a later read, so a change after the write cannot leave
    /// the marker absent and turn Launch at Login back on at the next launch.
    static func apply(
        isEligibleInstall: Bool,
        defaults: UserDefaults,
        readStatus: () async -> Status,
        registerAutomatically: () async -> WriteObservation
    ) async -> Outcome {
        guard isEligibleInstall, appliedState(in: defaults) == .absent else { return .skipped }

        let status = await readStatus()
        // A choice made in the meantime (the toggle or a backup import) wins.
        switch decision(isEligibleInstall: isEligibleInstall, appliedState: appliedState(in: defaults), status: status) {
        case .none:
            return .skipped
        case .recordApplied:
            recordApplied(in: defaults)
            return .keptExisting(status)
        case .register:
            switch await registerAutomatically() {
            case .superseded:
                return .skipped
            case .declined(let observed):
                guard isSettled(observed), appliedState(in: defaults) == .absent else { return .skipped }
                recordApplied(in: defaults)
                return .keptExisting(observed)
            case .registered(let observed, _):
                guard isSettled(observed) else { return .notApplied(observed) }
                if appliedState(in: defaults) == .absent {
                    recordApplied(in: defaults)
                }
                return .registered(observed)
            }
        }
    }

    static func appliedState(in defaults: UserDefaults) -> AppliedState {
        guard let value = defaults.object(forKey: appliedKey) else { return .absent }
        return (value as? Bool) == true ? .applied : .invalid
    }

    static func recordApplied(in defaults: UserDefaults) {
        defaults.set(true, forKey: appliedKey)
    }
}
