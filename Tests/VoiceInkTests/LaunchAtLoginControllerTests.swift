import Foundation
import XCTest
@testable import VoiceInk

/// A backend whose reads the test can hold back, with the real write-time check
/// (`LaunchAtLoginDefault.registerAutomatically`) running against a spy item.
@MainActor
final class ScriptedLaunchAtLoginBackend: LaunchAtLoginBackend {
    let item: LoginItemSpy
    let defaults: UserDefaults
    /// The item is removed or changed right after the default's write.
    var statusAfterAutomaticWrite: LaunchAtLoginDefault.Status?
    var holdNextRead = false
    private(set) var reads = 0
    private(set) var updates: [Bool] = []
    private(set) var automaticWrites = 0
    private var heldReads: [CheckedContinuation<LaunchAtLoginDefault.Status, Never>] = []

    var heldReadCount: Int { heldReads.count }

    init(item: LoginItemSpy, defaults: UserDefaults) {
        self.item = item
        self.defaults = defaults
    }

    func readStatus() async -> LaunchAtLoginDefault.Status {
        reads += 1
        guard holdNextRead else { return item.current }
        holdNextRead = false
        return await withCheckedContinuation { heldReads.append($0) }
    }

    /// Finishes the oldest held read with a status sampled before later changes.
    func finishHeldRead(with status: LaunchAtLoginDefault.Status) {
        heldReads.removeFirst().resume(returning: status)
    }

    func update(enabled: Bool) async -> LaunchAtLoginUpdate {
        updates.append(enabled)
        item.current = enabled ? .enabled : .notRegistered
        return LaunchAtLoginUpdate(isEnabled: enabled, errorDescription: nil)
    }

    func registerAutomatically() async -> LaunchAtLoginDefault.WriteObservation {
        automaticWrites += 1
        let observation = LaunchAtLoginDefault.registerAutomatically(service: item, defaults: defaults)
        if let statusAfterAutomaticWrite {
            item.current = statusAfterAutomaticWrite
        }
        return observation
    }
}

@MainActor
final class LaunchAtLoginControllerTests: XCTestCase {
    func testAnXCTestHostReadsNoStatusAtLaunch() async throws {
        let defaults = try makeDefaults()
        let backend = ScriptedLaunchAtLoginBackend(item: LoginItemSpy(.notRegistered), defaults: defaults)

        // What LaunchAtLoginManager builds inside the Release test host.
        let controller = LaunchAtLoginController(
            backend: backend,
            defaults: defaults,
            isEligibleInstall: false,
            isTestHost: true
        )
        let outcome = await controller.applyDefault()
        await settle()

        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(backend.reads, 0)
        XCTAssertEqual(backend.item.statusReads, 0)
        XCTAssertEqual(backend.automaticWrites, 0)
        XCTAssertEqual(backend.updates, [])
        XCTAssertNil(defaults.object(forKey: LaunchAtLoginDefault.appliedKey))

        // Outside a test host the same launch does read, so the count above is real.
        let app = LaunchAtLoginController(backend: backend, defaults: defaults, isEligibleInstall: false, isTestHost: false)
        await waitUntil { !app.isRefreshing }
        XCTAssertEqual(backend.reads, 1)
    }

    func testARefreshStartedBeforeTheDefaultCannotPublishOverIt() async throws {
        let defaults = try makeDefaults()
        let backend = ScriptedLaunchAtLoginBackend(item: LoginItemSpy(.notRegistered), defaults: defaults)
        backend.holdNextRead = true

        let controller = makeLaunchedController(backend: backend, defaults: defaults)
        await waitUntil { backend.heldReadCount == 1 }

        let outcome = await controller.applyDefault()
        XCTAssertEqual(outcome, .registered(.enabled))
        XCTAssertTrue(controller.isEnabled)

        // The launch refresh read `notRegistered` before the write and finishes now.
        backend.finishHeldRead(with: .notRegistered)
        await waitUntil { !controller.isRefreshing }

        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(backend.item.current, .enabled)
    }

    func testABackupReadStartedBeforeTheDefaultReportsTheResult() async throws {
        let defaults = try makeDefaults()
        let backend = ScriptedLaunchAtLoginBackend(item: LoginItemSpy(.notRegistered), defaults: defaults)
        let controller = makeLaunchedController(backend: backend, defaults: defaults)
        await waitUntil { !controller.isRefreshing }

        backend.holdNextRead = true
        let export = Task { await controller.currentEnabledStatus() }
        await waitUntil { backend.heldReadCount == 1 }

        let outcome = await controller.applyDefault()
        XCTAssertEqual(outcome, .registered(.enabled))
        backend.finishHeldRead(with: .notRegistered)

        let exported = await export.value
        XCTAssertTrue(exported)
        XCTAssertTrue(controller.isEnabled)
    }

    func testTheDefaultKeepsWhatItsWriteObserved() async throws {
        // The item is removed right after the write and before any later read.
        let defaults = try makeDefaults()
        let backend = ScriptedLaunchAtLoginBackend(item: LoginItemSpy(.notRegistered), defaults: defaults)
        backend.statusAfterAutomaticWrite = .notRegistered
        let controller = makeLaunchedController(backend: backend, defaults: defaults)
        await waitUntil { !controller.isRefreshing }
        let readsBefore = backend.reads

        let outcome = await controller.applyDefault()

        XCTAssertEqual(outcome, .registered(.enabled))
        XCTAssertEqual(backend.reads - readsBefore, 1, "only the launch check reads; the write's own observation decides")
        XCTAssertEqual(backend.automaticWrites, 1)
        XCTAssertEqual(LaunchAtLoginDefault.appliedState(in: defaults), .applied)

        // The next launch does not register again.
        let again = await controller.applyDefault()
        XCTAssertEqual(again, .skipped)
        XCTAssertEqual(backend.automaticWrites, 1)
        XCTAssertEqual(backend.item.registerCalls, 1)
    }

    func testThePersonsChoiceRecordsTheMarkerAndTheDefaultThenStaysAway() async throws {
        let defaults = try makeDefaults()
        let backend = ScriptedLaunchAtLoginBackend(item: LoginItemSpy(.notRegistered), defaults: defaults)
        let controller = makeLaunchedController(backend: backend, defaults: defaults)
        await waitUntil { !controller.isRefreshing }

        controller.setEnabled(false)
        await waitUntil { !controller.isUpdating }

        let outcome = await controller.applyDefault()
        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(backend.updates, [false])
        XCTAssertEqual(backend.automaticWrites, 0)
        XCTAssertEqual(backend.item.registerCalls, 0)
        XCTAssertFalse(controller.isEnabled)
    }

    func testAnUnreadableMarkerIsReportedWithoutAnyReadOrWrite() async throws {
        let defaults = try makeDefaults()
        defaults.set(Data([1]), forKey: LaunchAtLoginDefault.appliedKey)
        let backend = ScriptedLaunchAtLoginBackend(item: LoginItemSpy(.notRegistered), defaults: defaults)
        let controller = LaunchAtLoginController(backend: backend, defaults: defaults, isEligibleInstall: true, isTestHost: true)

        let outcome = await controller.applyDefault()

        XCTAssertEqual(outcome, .markerUnreadable)
        XCTAssertEqual(backend.reads, 0)
        XCTAssertEqual(backend.automaticWrites, 0)
        XCTAssertEqual(backend.item.registerCalls, 0)
        XCTAssertEqual(defaults.data(forKey: LaunchAtLoginDefault.appliedKey), Data([1]))
    }

    private func makeLaunchedController(
        backend: ScriptedLaunchAtLoginBackend,
        defaults: UserDefaults
    ) -> LaunchAtLoginController {
        LaunchAtLoginController(backend: backend, defaults: defaults, isEligibleInstall: true, isTestHost: false)
    }

    private func settle() async {
        for _ in 0..<50 {
            await Task.yield()
        }
    }

    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "io.forit.dictate.tests.launch-at-login-controller.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
}
