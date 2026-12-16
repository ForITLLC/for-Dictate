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
    private var pendingRequest: RegistrationRequest?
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
        let isEligibleInstall = LaunchAtLoginDefault.isEligibleInstall(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            bundleURL: Bundle.main.bundleURL,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            environment: ProcessInfo.processInfo.environment,
            isLocalBuild: Self.isLocalBuild
        )
        guard isEligibleInstall, !LaunchAtLoginDefault.hasApplied(in: .standard) else { return }

        Task {
            let outcome = await LaunchAtLoginDefault.apply(
                isEligibleInstall: isEligibleInstall,
                defaults: .standard,
                readStatus: { await Self.readStatus() },
                registerAutomatically: { await self.requestAutomaticRegistration() }
            )

            switch outcome {
            case .skipped:
                break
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
        LaunchAtLoginDefault.recordApplied(in: .standard)
        operationGeneration += 1
        isEnabled = enabled
        enqueue(.person(enabled))
    }

    /// Runs the default's registration in the same queue as the person's
    /// choices, after any change in flight, and returns the status afterwards.
    private func requestAutomaticRegistration() async -> LaunchAtLoginDefault.Status {
        while let task = updateTask {
            await task.value
        }

        if !LaunchAtLoginDefault.hasApplied(in: .standard) {
            enqueue(.automaticDefault)
            if let task = updateTask {
                await task.value
            }
        }

        return await Self.readStatus()
    }

    private func enqueue(_ request: RegistrationRequest) {
        pendingRequest = request

        guard updateTask == nil else { return }

        isUpdating = true
        updateTask = Task { [weak self] in
            await self?.applyPendingRequests()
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

    private func applyPendingRequests() async {
        while let request = pendingRequest {
            pendingRequest = nil
            let result: UpdateResult
            switch request {
            case .person(let enabled):
                result = await Self.updateRegistration(enabled: enabled)
            case .automaticDefault:
                result = await Self.registerForITDefault()
            }

            if pendingRequest == nil {
                isEnabled = result.isEnabled
            }

            if let errorDescription = result.errorDescription {
                logger.error(
                    "Failed to \(request.logDescription, privacy: .public) launch at login: \(errorDescription, privacy: .public)"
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

    /// Registers for the ForIT default only if the status read at the write still
    /// allows it and no choice has been recorded since the launch check. A switch-off
    /// in System Settings (requiresApproval) or an unknown status is left alone.
    private nonisolated static func registerForITDefault() async -> UpdateResult {
        await Task.detached(priority: .utility) {
            let service = SMAppService.mainApp
            let status = LaunchAtLoginDefault.Status(service.status)

            guard LaunchAtLoginDefault.mayRegisterAutomatically(status),
                  !LaunchAtLoginDefault.hasApplied(in: .standard)
            else {
                return UpdateResult(isEnabled: status == .enabled, errorDescription: nil)
            }

            do {
                try service.register()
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

    private enum RegistrationRequest {
        case person(Bool)
        case automaticDefault

        var logDescription: String {
            switch self {
            case .person(let enabled):
                enabled ? "enable" : "disable"
            case .automaticDefault:
                "apply the ForIT default for"
            }
        }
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
            self = .unknown
        }
    }
}
