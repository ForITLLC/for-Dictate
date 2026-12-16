import Combine
import Foundation
import ServiceManagement
import os

/// Launch at Login for the app's settings, menu bar and launch hook. The policy
/// and its queue live in `LaunchAtLoginDefault` and `LaunchAtLoginController`.
/// Design: docs/launch-at-login.md.
@MainActor
final class LaunchAtLoginManager: ObservableObject {
    static let shared = LaunchAtLoginManager()

    @Published private(set) var isEnabled = false
    @Published private(set) var isUpdating = false

    private let logger = Logger(subsystem: "io.forit.dictate", category: "LaunchAtLogin")
    private let controller: LaunchAtLoginController

    private init() {
        let environment = ProcessInfo.processInfo.environment
        controller = LaunchAtLoginController(
            backend: MainAppLaunchAtLoginBackend(),
            defaults: .standard,
            isEligibleInstall: LaunchAtLoginDefault.isEligibleInstall(
                bundleIdentifier: Bundle.main.bundleIdentifier,
                releaseBundleIdentifier: LaunchAtLoginDefault.releaseBundleIdentifier(infoDictionary: Bundle.main.infoDictionary),
                bundleURL: Bundle.main.bundleURL,
                applicationFolders: LaunchAtLoginDefault.applicationFolders(),
                environment: environment,
                isLocalBuild: Self.isLocalBuild
            ),
            isTestHost: LaunchAtLoginDefault.isTestHost(environment: environment)
        )
        controller.onChange = { [weak self] in
            guard let self else { return }
            isEnabled = controller.isEnabled
            isUpdating = controller.isUpdating
        }
        controller.log = { [logger] message in
            logger.error("\(message, privacy: .public)")
        }
    }

    func refresh() {
        controller.refresh()
    }

    /// Applies ForIT's open-at-login default once per Mac account. Called at launch.
    func applyForITDefaultIfNeeded() {
        Task {
            switch await controller.applyDefault() {
            case .skipped:
                break
            case .markerUnreadable:
                logger.error("Open at login default not applied: the applied marker \(LaunchAtLoginDefault.appliedKey, privacy: .public) in the app's preferences is not true. Launch at Login in Settings replaces it.")
            case .statusUnknown:
                logger.error("Open at login default not applied: the login item status is one this build does not know. Will check again next launch.")
            case .keptExisting(let status):
                logger.notice("Launch at login default kept the existing registration: \(String(describing: status), privacy: .public)")
            case .registered(let status):
                logger.notice("Registered to open at login by default: \(String(describing: status), privacy: .public)")
            case .notApplied(let status):
                logger.error("Open at login default not applied, will retry next launch: \(String(describing: status), privacy: .public)")
            }
        }
    }

    /// The person's choice, from the toggle or a settings backup. It replaces the
    /// ForIT default for good.
    func setEnabled(_ enabled: Bool) {
        controller.setEnabled(enabled)
    }

    func currentEnabledStatus() async -> Bool {
        await controller.currentEnabledStatus()
    }

    private nonisolated static var isLocalBuild: Bool {
        #if LOCAL_BUILD
            true
        #else
            false
        #endif
    }
}

/// `SMAppService.mainApp`, called off the main actor.
@MainActor
private final class MainAppLaunchAtLoginBackend: LaunchAtLoginBackend {
    func readStatus() async -> LaunchAtLoginDefault.Status {
        await Task.detached(priority: .utility) {
            MainAppLoginItem().status
        }.value
    }

    func update(enabled: Bool) async -> LaunchAtLoginUpdate {
        await Task.detached(priority: .utility) {
            let service = SMAppService.mainApp

            do {
                if enabled {
                    if service.status != .enabled {
                        try service.register()
                    }
                } else if service.status != .notRegistered {
                    try service.unregister()
                }
            } catch {
                return LaunchAtLoginUpdate(
                    isEnabled: service.status == .enabled,
                    errorDescription: error.localizedDescription
                )
            }

            return LaunchAtLoginUpdate(isEnabled: service.status == .enabled, errorDescription: nil)
        }.value
    }

    func registerAutomatically() async -> LaunchAtLoginDefault.WriteObservation {
        await Task.detached(priority: .utility) {
            LaunchAtLoginDefault.registerAutomatically(service: MainAppLoginItem(), defaults: .standard)
        }.value
    }
}

private struct MainAppLoginItem: LaunchAtLoginService {
    var status: LaunchAtLoginDefault.Status {
        LaunchAtLoginDefault.Status(SMAppService.mainApp.status)
    }

    func register() throws {
        try SMAppService.mainApp.register()
    }
}

extension LaunchAtLoginDefault.Status {
    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled:
            self = .enabled
        case .requiresApproval:
            self = .requiresApproval
        case .notFound:
            self = .notFound
        case .notRegistered:
            self = .notRegistered
        @unknown default:
            self = .unknown
        }
    }
}
