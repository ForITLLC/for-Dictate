import Foundation

/// The registration calls behind Launch at Login. `LaunchAtLoginManager` supplies
/// `SMAppService.mainApp`; the tests supply a scripted backend.
@MainActor
protocol LaunchAtLoginBackend: AnyObject {
    func readStatus() async -> LaunchAtLoginDefault.Status
    /// The person's choice from the toggle or a settings backup.
    func update(enabled: Bool) async -> LaunchAtLoginUpdate
    /// The ForIT default's write: `LaunchAtLoginDefault.registerAutomatically`.
    func registerAutomatically() async -> LaunchAtLoginDefault.WriteObservation
}

struct LaunchAtLoginUpdate: Equatable, Sendable {
    let isEnabled: Bool
    let errorDescription: String?
}

/// Launch at Login state and its single serial queue of registration changes.
///
/// Every queued change advances `operationGeneration`, so a status read that
/// started before it can never publish over its result. The ForIT default runs in
/// the same queue as the person's choices, after any change in flight.
/// Design: docs/launch-at-login.md.
@MainActor
final class LaunchAtLoginController {
    private(set) var isEnabled = false {
        didSet { if isEnabled != oldValue { onChange?() } }
    }
    private(set) var isUpdating = false {
        didSet { if isUpdating != oldValue { onChange?() } }
    }
    private(set) var isRefreshing = false

    var onChange: (() -> Void)?
    var log: ((String) -> Void)?

    private let backend: LaunchAtLoginBackend
    private let defaults: UserDefaults
    private let isEligibleInstall: Bool
    private var operationGeneration = 0
    private var pendingRequest: Request?
    private var updateTask: Task<Void, Never>?
    private var automaticObservation: LaunchAtLoginDefault.WriteObservation?

    /// In an XCTest host nothing reads the login item status at launch.
    init(backend: LaunchAtLoginBackend, defaults: UserDefaults, isEligibleInstall: Bool, isTestHost: Bool) {
        self.backend = backend
        self.defaults = defaults
        self.isEligibleInstall = isEligibleInstall

        if !isTestHost {
            refresh()
        }
    }

    func refresh() {
        guard !isRefreshing, !isUpdating else { return }

        isRefreshing = true
        let generation = operationGeneration

        Task {
            let status = await backend.readStatus()
            isRefreshing = false

            guard generation == operationGeneration else { return }
            isEnabled = status == .enabled
        }
    }

    /// Applies ForIT's open-at-login default once per Mac account.
    @discardableResult
    func applyDefault() async -> LaunchAtLoginDefault.Outcome {
        guard isEligibleInstall, LaunchAtLoginDefault.appliedState(in: defaults) == .absent else { return .skipped }

        return await LaunchAtLoginDefault.apply(
            isEligibleInstall: isEligibleInstall,
            defaults: defaults,
            readStatus: { await self.backend.readStatus() },
            registerAutomatically: { await self.requestAutomaticRegistration() }
        )
    }

    /// The person's choice, from the toggle or a settings backup. It replaces the
    /// ForIT default for good.
    func setEnabled(_ enabled: Bool) {
        LaunchAtLoginDefault.recordApplied(in: defaults)
        isEnabled = enabled
        enqueue(.person(enabled))
    }

    func currentEnabledStatus() async -> Bool {
        operationGeneration += 1

        while true {
            let generation = operationGeneration

            if let updateTask {
                await updateTask.value
                continue
            }

            let enabled = await backend.readStatus() == .enabled
            guard generation == operationGeneration, updateTask == nil else {
                continue
            }

            isEnabled = enabled
            return enabled
        }
    }

    /// Runs the default's write in the person's queue, after any change in
    /// flight, and returns what the write itself observed.
    private func requestAutomaticRegistration() async -> LaunchAtLoginDefault.WriteObservation {
        while let task = updateTask {
            await task.value
        }

        guard LaunchAtLoginDefault.appliedState(in: defaults) == .absent else { return .superseded }

        automaticObservation = nil
        enqueue(.automaticDefault)
        if let task = updateTask {
            await task.value
        }

        let observation = automaticObservation ?? .superseded
        automaticObservation = nil
        return observation
    }

    private func enqueue(_ request: Request) {
        operationGeneration += 1
        pendingRequest = request

        guard updateTask == nil else { return }

        isUpdating = true
        updateTask = Task { [weak self] in
            await self?.applyPendingRequests()
        }
    }

    private func applyPendingRequests() async {
        while let request = pendingRequest {
            pendingRequest = nil
            let update: LaunchAtLoginUpdate
            switch request {
            case .person(let enabled):
                update = await backend.update(enabled: enabled)
            case .automaticDefault:
                let observation = await backend.registerAutomatically()
                automaticObservation = observation
                update = Self.update(from: observation)
            }

            if pendingRequest == nil {
                isEnabled = update.isEnabled
            }

            if let errorDescription = update.errorDescription {
                log?("Failed to \(request.logDescription) launch at login: \(errorDescription)")
            }
        }

        isUpdating = false
        updateTask = nil
    }

    private static func update(from observation: LaunchAtLoginDefault.WriteObservation) -> LaunchAtLoginUpdate {
        switch observation {
        case .registered(let status, let errorDescription):
            LaunchAtLoginUpdate(isEnabled: status == .enabled, errorDescription: errorDescription)
        case .declined(let status):
            LaunchAtLoginUpdate(isEnabled: status == .enabled, errorDescription: nil)
        case .superseded:
            LaunchAtLoginUpdate(isEnabled: false, errorDescription: nil)
        }
    }

    private enum Request {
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
}
