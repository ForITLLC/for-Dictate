import Foundation

/// ForIT Dictate opens at login on every ForIT Mac unless the person turns it off.
///
/// The default is applied once per Mac account, on the first launch of a build that
/// carries it. After that, Launch at Login in Dictate's settings or menu, or the
/// app's switch in System Settings > General > Login Items, decides, and Dictate
/// never turns it back on by itself. A registration that fails is tried again on
/// the next launch, because the default has not been applied yet.
enum LaunchAtLoginDefault {
    /// Only the signed release registers. The Debug app (`io.forit.dictate.dev`),
    /// test hosts and `make local` builds leave the Mac's login items alone.
    static let releaseBundleIdentifier = "io.forit.dictate"
    static let appliedKey = "LaunchAtLoginForITDefaultApplied"

    /// The app's login item registration, as `SMAppService.Status` reports it.
    enum Status: Equatable, Sendable {
        case enabled
        case notRegistered
        /// Registered, but switched off in System Settings, by the person or by
        /// device management. That choice stands.
        case requiresApproval
        case notFound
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

    static func decision(
        bundleIdentifier: String?,
        isLocalBuild: Bool,
        alreadyApplied: Bool,
        status: Status
    ) -> Decision {
        guard bundleIdentifier == releaseBundleIdentifier, !isLocalBuild, !alreadyApplied else {
            return .none
        }

        switch status {
        case .enabled, .requiresApproval:
            return .recordApplied
        case .notRegistered, .notFound:
            return .register
        }
    }

    /// Whether the registration status after an attempt settles the default.
    static func isSettled(_ status: Status) -> Bool {
        switch status {
        case .enabled, .requiresApproval:
            return true
        case .notRegistered, .notFound:
            return false
        }
    }

    static func hasApplied(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: appliedKey)
    }

    static func recordApplied(in defaults: UserDefaults) {
        defaults.set(true, forKey: appliedKey)
    }
}
