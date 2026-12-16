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
/// or Open at Login in System Settings > General > Login Items, decides, and Dictate
/// never turns it back on by itself. A registration that fails is tried again on the
/// next launch, because the default has not been applied yet.
///
/// Design: docs/launch-at-login.md.
enum LaunchAtLoginDefault {
    /// The Info.plist key that names the release build. VoiceInk/Info.plist sets it to
    /// `$(FORIT_RELEASE_BUNDLE_IDENTIFIER)`, which only the app's Release configuration
    /// defines, as `$(PRODUCT_BUNDLE_IDENTIFIER)`. Debug and `make local` builds leave
    /// it empty.
    static let releaseIdentifierInfoKey = "ForITLaunchAtLoginReleaseIdentifier"
    static let appliedKey = "LaunchAtLoginForITDefaultApplied"

    /// Environment keys Xcode sets in an XCTest host process.
    static let testHostEnvironmentKeys = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]

    /// The app's login item registration, as `SMAppService.Status` reports it.
    enum Status: Equatable, Sendable {
        case enabled
        case notRegistered
        /// Registered, but not allowed to open at login until it is approved in
        /// System Settings > General > Login Items, for example because device
        /// management or the person turned it off there. That stands.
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
        /// Not an installed release, already applied, or superseded by the
        /// person's choice: nothing was registered and nothing was recorded.
        case skipped
        /// The applied marker holds something other than `true`. Nothing was
        /// registered and the value was left as it is, so the default stays off
        /// until the person sets Launch at Login.
        case markerUnreadable
        /// `SMAppService` reported a status this build does not know. Nothing was
        /// registered or recorded, so the next launch checks again.
        case statusUnknown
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

    /// The bundle ID the build declares as the release (see `releaseIdentifierInfoKey`),
    /// or nil for a build that declares none.
    static func releaseBundleIdentifier(infoDictionary: [String: Any]?) -> String? {
        guard let value = infoDictionary?[releaseIdentifierInfoKey] as? String else { return nil }
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unexpanded build setting is not a declaration.
        guard !identifier.isEmpty, !identifier.contains("$(") else { return nil }
        return identifier
    }

    /// The Applications folders an installed app runs from: /Applications and
    /// ~/Applications on macOS.
    static func applicationFolders(fileManager: FileManager = .default) -> [URL] {
        fileManager.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
    }

    /// Only the installed release takes the default: a build whose bundle ID is the
    /// release ID its build configuration declares, directly in an Applications
    /// folder, not a `make local` build and not an XCTest host. The scheme's Release
    /// test action and copies run from DerivedData or Downloads carry the release ID
    /// too, so the ID alone is not enough.
    static func isEligibleInstall(
        bundleIdentifier: String?,
        releaseBundleIdentifier: String?,
        bundleURL: URL,
        applicationFolders: [URL],
        environment: [String: String],
        isLocalBuild: Bool
    ) -> Bool {
        guard let releaseBundleIdentifier, bundleIdentifier == releaseBundleIdentifier, !isLocalBuild else {
            return false
        }
        guard !isTestHost(environment: environment) else { return false }

        let folder = bundleURL.standardizedFileURL.deletingLastPathComponent().path
        return applicationFolders.contains { $0.standardizedFileURL.path == folder }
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
    /// the write, so an item now waiting for approval (`requiresApproval`), a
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
        guard isEligibleInstall else { return .skipped }
        let markerAtLaunch = appliedState(in: defaults)
        guard markerAtLaunch == .absent else { return notApplied(marker: markerAtLaunch, status: nil) }

        let status = await readStatus()
        // A choice made in the meantime (the toggle or a backup import) wins.
        let marker = appliedState(in: defaults)
        switch decision(isEligibleInstall: isEligibleInstall, appliedState: marker, status: status) {
        case .none:
            return notApplied(marker: marker, status: status)
        case .recordApplied:
            recordApplied(in: defaults)
            return .keptExisting(status)
        case .register:
            switch await registerAutomatically() {
            case .superseded:
                return notApplied(marker: appliedState(in: defaults), status: nil)
            case .declined(let observed):
                let marker = appliedState(in: defaults)
                guard isSettled(observed), marker == .absent else { return notApplied(marker: marker, status: observed) }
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

    /// Why nothing was registered or recorded: an unreadable marker, an unknown
    /// status, or (otherwise) a choice already recorded.
    private static func notApplied(marker: AppliedState, status: Status?) -> Outcome {
        switch marker {
        case .invalid:
            return .markerUnreadable
        case .applied:
            return .skipped
        case .absent:
            return status == .unknown ? .statusUnknown : .skipped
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
