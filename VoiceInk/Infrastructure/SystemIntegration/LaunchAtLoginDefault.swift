import Foundation

/// ForIT Dictate opens at login on every ForIT Mac unless the person turns it off.
///
/// The default is applied once per Mac account, on the first launch of an installed
/// release that carries it. After that, Launch at Login in Dictate's settings or menu,
/// or the app's switch in System Settings > General > Login Items, decides, and
/// Dictate never turns it back on by itself. A registration that fails is tried again
/// on the next launch, because the default has not been applied yet.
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

    enum Decision: Equatable, Sendable {
        /// Register the app to open at login. Record the default as applied only
        /// if the registration settles (see `isSettled(_:)`).
        case register
        /// Leave the registration as it is and record the default as applied.
        case recordApplied
        /// Do nothing.
        case none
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
        guard !testHostEnvironmentKeys.contains(where: { environment[$0] != nil }) else { return false }

        let folder = bundleURL.standardizedFileURL.deletingLastPathComponent().path
        let applicationFolders = [
            "/Applications",
            homeDirectory.standardizedFileURL.appendingPathComponent("Applications").path,
        ]
        return applicationFolders.contains(folder)
    }

    static func decision(isEligibleInstall: Bool, alreadyApplied: Bool, status: Status) -> Decision {
        guard isEligibleInstall, !alreadyApplied else { return .none }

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
    /// The status is read again there, so a switch-off in System Settings between
    /// the launch check and the write still stands.
    static func mayRegisterAutomatically(_ status: Status) -> Bool {
        status == .notRegistered || status == .notFound
    }

    /// Whether the registration status after an attempt settles the default.
    static func isSettled(_ status: Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }

    enum Outcome: Equatable, Sendable {
        /// Not an installed release, already applied, or an unknown status:
        /// nothing was registered and nothing was recorded.
        case skipped
        /// The existing registration was kept and the default recorded.
        case keptExisting(Status)
        /// Registered and recorded.
        case registered(Status)
        /// The registration did not settle. Nothing was recorded, so the next
        /// launch tries again.
        case notApplied(Status)
    }

    /// Applies the default once. `registerAutomatically` reads the status again
    /// at the write, registers only if `mayRegisterAutomatically` still holds and
    /// the default is still unapplied, and returns the status after the attempt.
    static func apply(
        isEligibleInstall: Bool,
        defaults: UserDefaults,
        readStatus: () async -> Status,
        registerAutomatically: () async -> Status
    ) async -> Outcome {
        guard isEligibleInstall, !hasApplied(in: defaults) else { return .skipped }

        let status = await readStatus()
        // A choice made in the meantime (the toggle or a backup import) wins.
        switch decision(isEligibleInstall: isEligibleInstall, alreadyApplied: hasApplied(in: defaults), status: status) {
        case .none:
            return .skipped
        case .recordApplied:
            recordApplied(in: defaults)
            return .keptExisting(status)
        case .register:
            let settled = await registerAutomatically()
            guard isSettled(settled) else { return .notApplied(settled) }
            recordApplied(in: defaults)
            return .registered(settled)
        }
    }

    static func hasApplied(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: appliedKey)
    }

    static func recordApplied(in defaults: UserDefaults) {
        defaults.set(true, forKey: appliedKey)
    }
}
