import Combine
import Foundation
import ServiceManagement
import os

@MainActor
final class LaunchAtLoginManager: ObservableObject {
    static let shared = LaunchAtLoginManager()

    @Published private(set) var isEnabled = false
    @Published private(set) var isUpdating = false

    private let logger = Logger(subsystem: "io.forit.dictate", category: "LaunchAtLogin")
    private var isRefreshing = false
    private var operationGeneration = 0
    private var pendingEnabledState: Bool?
    private var updateTask: Task<Void, Never>?

    private init() {
        refresh()
    }

    func refresh() {
        guard !isRefreshing, !isUpdating else { return }

        isRefreshing = true
        let generation = operationGeneration

        Task {
            let enabled = await Self.readEnabledStatus()
            isRefreshing = false

            guard generation == operationGeneration else { return }
            isEnabled = enabled
        }
    }

    /// Applies ForIT's open-at-login default once per Mac account. Called at launch.
    func applyForITDefaultIfNeeded() {
        guard !LaunchAtLoginDefault.hasApplied(in: .standard) else { return }

        Task {
            let status = await Self.readStatus()
            // A choice made in the meantime (the toggle or a backup import) wins.
            let decision = LaunchAtLoginDefault.decision(
                bundleIdentifier: Bundle.main.bundleIdentifier,
                isLocalBuild: Self.isLocalBuild,
                alreadyApplied: LaunchAtLoginDefault.hasApplied(in: .standard),
                status: status
            )

            switch decision {
            case .none:
                return
            case .recordApplied:
                LaunchAtLoginDefault.recordApplied(in: .standard)
                logger.notice("Launch at login default kept the existing registration: \(String(describing: status), privacy: .public)")
            case .register:
                requestRegistration(true)
                if let updateTask {
                    await updateTask.value
                }

                let settled = await Self.readStatus()
                if LaunchAtLoginDefault.isSettled(settled) {
                    LaunchAtLoginDefault.recordApplied(in: .standard)
                    logger.notice("Registered to open at login by default: \(String(describing: settled), privacy: .public)")
                } else {
                    logger.error("Open at login default not applied, will retry next launch: \(String(describing: settled), privacy: .public)")
                }
            }
        }
    }

    /// The person's choice, from the toggle or a settings backup. It replaces the
    /// ForIT default for good.
    func setEnabled(_ enabled: Bool) {
        LaunchAtLoginDefault.recordApplied(in: .standard)
        requestRegistration(enabled)
    }

    private func requestRegistration(_ enabled: Bool) {
        operationGeneration += 1
        isEnabled = enabled
        pendingEnabledState = enabled

        guard updateTask == nil else { return }

        isUpdating = true
        updateTask = Task { [weak self] in
            await self?.applyPendingEnabledStates()
        }
    }

    func currentEnabledStatus() async -> Bool {
        operationGeneration += 1

        while true {
            let generation = operationGeneration

            if let updateTask {
                await updateTask.value
                continue
            }

            let enabled = await Self.readEnabledStatus()
            guard generation == operationGeneration, updateTask == nil else {
                continue
            }

            isEnabled = enabled
            return enabled
        }
    }

    private func applyPendingEnabledStates() async {
        while let enabled = pendingEnabledState {
            pendingEnabledState = nil
            let result = await Self.updateRegistration(enabled: enabled)

            if pendingEnabledState == nil {
                isEnabled = result.isEnabled
            }

            if let errorDescription = result.errorDescription {
                logger.error(
                    "Failed to \(enabled ? "enable" : "disable", privacy: .public) launch at login: \(errorDescription, privacy: .public)"
                )
            }
        }

        isUpdating = false
        updateTask = nil
    }

    private nonisolated static func readEnabledStatus() async -> Bool {
        await readStatus() == .enabled
    }

    private nonisolated static func readStatus() async -> LaunchAtLoginDefault.Status {
        await Task.detached(priority: .utility) {
            LaunchAtLoginDefault.Status(SMAppService.mainApp.status)
        }.value
    }

    private nonisolated static var isLocalBuild: Bool {
        #if LOCAL_BUILD
            true
        #else
            false
        #endif
    }

    private nonisolated static func updateRegistration(enabled: Bool) async -> UpdateResult {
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
                return UpdateResult(
                    isEnabled: service.status == .enabled,
                    errorDescription: error.localizedDescription
                )
            }

            return UpdateResult(
                isEnabled: service.status == .enabled,
                errorDescription: nil
            )
        }.value
    }

    private struct UpdateResult: Sendable {
        let isEnabled: Bool
        let errorDescription: String?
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
            self = .notRegistered
        }
    }
}
