import Foundation
import CoreFoundation
import CryptoKit
import Darwin
import os
import XCTest
@testable import VoiceInk

@MainActor
final class SupportCompanyDictionaryTests: XCTestCase {
    private actor Feed: CompanyDictionaryTransport {
        var answers: [CompanyDictionaryHTTPResponse] = []
        private var holdNext = false
        private var suspended: CheckedContinuation<CompanyDictionaryHTTPResponse, Never>?
        private var signal: CheckedContinuation<Void, Never>?
        func hold() { holdNext = true }
        func waitForRequest() async {
            if suspended != nil { return }
            await withCheckedContinuation { signal = $0 }
        }
        func release(_ answer: CompanyDictionaryHTTPResponse) {
            suspended?.resume(returning: answer)
            suspended = nil
        }
        private(set) var requests: [CompanyDictionaryRequest] = []
        func queue(_ response: CompanyDictionaryHTTPResponse) { answers.append(response) }
        func send(_ request: CompanyDictionaryRequest) async throws -> CompanyDictionaryHTTPResponse {
            requests.append(request)
            if holdNext {
                holdNext = false
                return await withCheckedContinuation {
                    suspended = $0
                    signal?.resume()
                    signal = nil
                }
            }
            guard !answers.isEmpty else { throw CompanyDictionaryTransportError.unavailable }
            return answers.removeFirst()
        }
    }

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lock = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".lock")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: lock)
        }
        return url
    }

    private static func grant(_ label: String) -> String {
        "fspk_" + String(repeating: "x", count: 32) + label
    }

    private func response(_ spelling: String, version: String = "first",
                          metadata: [String: Any] = [:]) throws -> CompanyDictionaryHTTPResponse {
        let digest = SHA256.hash(data: Data(version.utf8)).map { String(format: "%02x", $0) }.joined()
        let etag = "\"" + digest + "\""
        var term: [String: Any] = ["canonical_spelling": spelling, "spoken_forms": ["sample spelling"],
                                   "observed_spoken_forms": ["sample spelling"]]
        term.merge(metadata) { _, next in next }
        let object: [String: Any] = ["schemaVersion": 1, "version": etag, "terms": [term], "total": 1]
        return .init(status: 200, headers: ["ETag": etag, "Content-Type": "application/json; charset=utf-8"],
                     body: try JSONSerialization.data(withJSONObject: object))
    }

    func testAuthenticatedRequestUsesFixedReadRouteAndRevalidatesSameRecordingLease() async throws {
        let feed = Feed(), cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        let originalDate = Date().addingTimeInterval(-60)
        let clock = OSAllocatedUnfairLock(initialState: originalDate)
        let client = SupportCompanyDictionary(capability: Self.grant("synthetic-read-only"), directory: directory(),
                                              transport: feed, now: { clock.withLock { $0 } },
                                              publish: service.setDistributionSnapshot)
        let first = try response("ExampleAgent")
        await feed.queue(first)
        await client.refresh()
        let captured = cache.snapshot
        XCTAssertEqual(client.snapshot?.terms.first?.observedSpokenForms, ["sample spelling"])
        let checked = Date(), start = ContinuousClock().now
        let almostExpired = checked.addingTimeInterval(PublicationValidity.lifetime - 1)
        let window = PublicationValidity(checkedAt: checked, now: almostExpired, instant: start)
        XCTAssertTrue(window.permits(almostExpired, instant: start))
        XCTAssertFalse(window.permits(checked.addingTimeInterval(60), instant: start.advanced(by: .seconds(1))))
        let etag = try XCTUnwrap(client.snapshot?.version)
        clock.withLock { $0.addTimeInterval(30) }
        await feed.queue(.init(status: 304, headers: ["ETag": etag], body: Data()))
        await client.refresh()
        let requests = await feed.requests
        let request = try XCTUnwrap(requests.last).urlRequest()
        XCTAssertEqual(request.url?.absoluteString, "https://support.forit.io/api/product/v1/company-dictionary")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), etag)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertTrue(captured.words.contains("ExampleAgent"))
        XCTAssertTrue(service.includesCompanySpelling("exampleagent"))
        let boundary = originalDate.addingTimeInterval(PublicationValidity.lifetime)
        XCTAssertFalse(captured.words(at: boundary).contains("ExampleAgent"))
        XCTAssertFalse(captured.words.contains("ExampleAgent"))
        let renewed = cache.snapshot
        XCTAssertTrue(renewed.words(at: boundary).contains("ExampleAgent"))
        await feed.queue(try response("NewExample", version: "second"))
        await client.refresh()
        XCTAssertFalse(renewed.words.contains("ExampleAgent"))
        XCTAssertFalse(captured.words.contains("ExampleAgent"))
        XCTAssertFalse(service.includesCompanySpelling("ExampleAgent"))
        XCTAssertEqual(client.snapshot?.terms.first?.canonicalSpelling, "NewExample")
        let current = cache.snapshot
        service.setDistributionSnapshot(client.snapshot, validity: nil)
        XCTAssertFalse(current.words.contains("NewExample"))
    }

    func testDenialImmediatelyWithdrawsAccessAndErasesOfflineCopy() async throws {
        let directory = directory(), feed = Feed(), cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        do {
            let client = SupportCompanyDictionary(capability: Self.grant("synthetic"), directory: directory,
                                                  transport: feed, publish: service.setDistributionSnapshot)
            await feed.queue(try response("SyntheticTerm"))
            await client.refresh()
            let captured = cache.snapshot
            await feed.queue(.init(status: 403, headers: [:], body: Data()))
            await client.refresh()
            XCTAssertEqual(client.state, .unavailable)
            XCTAssertNil(client.snapshot)
            XCTAssertFalse(captured.words.contains("SyntheticTerm"))
        }
        let restarted = SupportCompanyDictionary(capability: Self.grant("synthetic"), directory: directory, transport: feed)
        await restarted.refresh()
        XCTAssertNil(restarted.snapshot)
        let attempts = await feed.requests
        XCTAssertEqual(attempts.count, 3)
    }

    func testOfflineCacheIsFiniteAndBoundToThisDistributionCredential() async throws {
        let created = Date(), feed = Feed()
        for (capability, elapsed, available) in [
            ("first", 600.0, true), ("first", SupportCompanyDictionary.offlineLifetime, false),
            ("second", 600.0, false), ("first", -60.0, false)
        ] {
            let url = directory()
            let before = await feed.requests.count
            do {
                let first = SupportCompanyDictionary(capability: Self.grant("first"), directory: url, transport: feed, now: { created })
                await feed.queue(try response("OfflineExample"))
                await first.refresh()
                let contender = SupportCompanyDictionary(capability: Self.grant("first"), directory: url, transport: feed)
                await contender.refresh()
                XCTAssertEqual(contender.state, .unavailable)
                XCTAssertNil(contender.snapshot)
                XCTAssertEqual(first.state, .ready)
            }
            let next = SupportCompanyDictionary(capability: Self.grant(capability), directory: url, transport: feed,
                                                now: { created.addingTimeInterval(elapsed) })
            await next.refresh()
            XCTAssertEqual(next.state, available ? .offline : .unavailable)
            XCTAssertEqual(next.snapshot != nil, available)
            let after = await feed.requests.count
            XCTAssertEqual(after - before, 2, "Only the original owner and its successor may probe")
        }
    }

    func testRestartRequiresSameBootAndBothClocksWithinAllowance() async throws {
        let session = UUID(), created = Date(), grant = Self.grant("boot")
        let sample = ContinuousClock().now
        let wall = created.addingTimeInterval(2 * 3600)
        let restored = PublicationValidity(checkedAt: created, now: wall, elapsed: 23 * 3600, instant: sample)
        XCTAssertTrue(restored.permits(wall, instant: sample.advanced(by: .seconds(3599))))
        XCTAssertFalse(restored.permits(wall, instant: sample.advanced(by: .seconds(3600))))
        // A suspended restore with one minute left may no longer publish two minutes later.
        let delayed = PublicationValidity(checkedAt: created, now: wall, elapsed: PublicationValidity.lifetime - 60,
                                          instant: sample)
        XCTAssertFalse(delayed.permits(wall.addingTimeInterval(120), instant: sample.advanced(by: .seconds(120))))
        let original = SupportBootTime(session: session, seconds: 100)
        let cases: [(SupportBootTime?, Bool)] = [
            (.init(session: session, seconds: 100 + 25 * 3600), false),
            (.init(session: UUID(), seconds: 200), false),
            (.init(session: session, seconds: 99), false),
            (nil, false),
            (.init(session: session, seconds: 100 + 23 * 3600), true)
        ]
        for (reading, expected) in cases {
            let url = directory(), feed = Feed()
            do {
                let first = SupportCompanyDictionary(capability: grant, directory: url, transport: feed,
                    now: { created }, bootTime: { original })
                await feed.queue(try response("RestartExample"))
                await first.refresh()
                XCTAssertEqual(first.state, .ready)
            }
            let restarted = SupportCompanyDictionary(capability: grant, directory: url, transport: feed,
                now: { created.addingTimeInterval(2 * 3600) }, bootTime: { reading })
            await restarted.refresh()
            XCTAssertEqual(restarted.snapshot != nil, expected)
            let attempts = await feed.requests
            XCTAssertEqual(attempts.count, 2)
            XCTAssertEqual(attempts.last?.etag != nil, expected)
        }
        for status in [200, 304] {
            try await assertValidationDelayCountsAfterRestart(status: status)
        }
    }

    private func assertValidationDelayCountsAfterRestart(status: Int) async throws {
        let session = UUID(), created = Date(), grant = Self.grant("sampling")
        let url = directory(), feed = Feed()
        let clock = OSAllocatedUnfairLock(initialState: (armed: false, seconds: 100.0))
        do {
            let client = SupportCompanyDictionary(capability: grant, directory: url, transport: feed,
                now: {
                    // Simulate a pause during the validation wall-clock read.
                    clock.withLock { state in
                        if state.armed {
                            state.seconds += 120
                            state.armed = false
                        }
                    }
                    return created
                }, bootTime: { SupportBootTime(session: session, seconds: clock.withLock { $0.seconds }) })
            let body = try response("SampleExample")
            if status == 304 {
                await feed.queue(body)
                await client.refresh()
                XCTAssertEqual(client.state, .ready)
            }
            await feed.hold()
            let pending = Task { await client.refresh() }
            await feed.waitForRequest()
            clock.withLock { $0.armed = true }
            await feed.release(status == 200 ? body : .init(status: 304, headers: body.headers, body: Data()))
            await pending.value
            XCTAssertEqual(client.state, .ready)
            XCTAssertEqual(clock.withLock { $0.seconds }, 220)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathComponent("active-publication.plist").path))
        }
        // A late boot sample would grant one more minute even though the
        // original allowance has already expired by a minute.
        let elapsed = SupportCompanyDictionary.offlineLifetime + 60
        let restarted = SupportCompanyDictionary(capability: grant, directory: url, transport: feed,
            now: { created.addingTimeInterval(7200) },
            bootTime: { SupportBootTime(session: session, seconds: 100 + elapsed) })
        await restarted.refresh()
        XCTAssertNil(restarted.snapshot)
        let attempts = await feed.requests
        XCTAssertEqual(attempts.count, status == 200 ? 2 : 3)
        XCTAssertNil(attempts.last?.etag)
    }

    func testObservedClockWithdrawalCannotReverseWhenTimeReturns() async throws {
        for offset in [-60.0, SupportCompanyDictionary.offlineLifetime, SupportCompanyDictionary.offlineLifetime + 60] {
            let clock = OSAllocatedUnfairLock(initialState: Date())
            let feed = Feed(), cache = SharedVocabularyCache()
            let service = SharedVocabularyService(cache: cache)
            let client = SupportCompanyDictionary(capability: Self.grant("observed"), directory: directory(),
                transport: feed, now: { clock.withLock { $0 } }, publish: service.setDistributionSnapshot)
            await feed.queue(try response("WindowExample"))
            await client.refresh()
            let captured = cache.snapshot
            XCTAssertTrue(captured.words.contains("WindowExample"))
            clock.withLock { $0.addTimeInterval(offset) }
            let changed = clock.withLock { $0 }
            XCTAssertFalse(captured.words(at: changed).contains("WindowExample"))
            XCTAssertFalse(captured.words.contains("WindowExample"))
            await client.networkChanged(isSatisfied: false)
            XCTAssertNil(client.snapshot)
            XCTAssertEqual(client.state, .unavailable)
            clock.withLock { $0 = Date() }
            await client.refresh()
            XCTAssertNil(client.snapshot)
            XCTAssertFalse(captured.words.contains("WindowExample"))
        }
    }

    func testDirectoryReplacementWithdrawsOldOwnerWithoutTouchingSuccessor() async throws {
        let url = directory(), moved = directory(), feed = Feed(), grant = Self.grant("moved")
        func excludedFromBackup() throws -> Bool? {
            let current = URL(fileURLWithPath: url.path, isDirectory: true)
            return try current.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        let first = SupportCompanyDictionary(capability: grant, directory: url, transport: feed)
        let other = SupportCompanyDictionary(capability: grant, directory: url, transport: feed)
        await feed.queue(try response("FirstExample"))
        await first.refresh()
        await feed.hold()
        let request = Task { await first.refresh() }
        await feed.waitForRequest()
        try FileManager.default.moveItem(at: url, to: moved)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let originalExclusion = try excludedFromBackup()
        await other.refresh()
        XCTAssertNil(other.snapshot)
        await feed.release(try response("LateExample", version: "late"))
        await request.value
        XCTAssertNil(first.snapshot)
        XCTAssertEqual(try excludedFromBackup(), originalExclusion)
        await feed.queue(try response("SuccessorExample", version: "next"))
        await other.refresh()
        XCTAssertEqual(other.state, .ready)
        XCTAssertEqual(try excludedFromBackup(), true)
        let file = url.appendingPathComponent("active-publication.plist")
        let saved = try Data(contentsOf: file)
        await first.refresh()
        XCTAssertNil(first.snapshot)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        let attempts = await feed.requests
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(other.snapshot?.terms.first?.canonicalSpelling, "SuccessorExample")
        try assertBackupTargetsOnlyTheHeldFolder()
    }

    private func assertBackupTargetsOnlyTheHeldFolder() throws {
        let manager = FileManager.default
        let path = directory(), moved = directory(), replacement = directory(), witness = directory()
        for url in [path, replacement, witness] {
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let fd = Darwin.open(path.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return XCTFail("Could not open the synthetic cache directory") }
        defer { _ = Darwin.close(fd) }
        func exclusion(_ url: URL) throws -> Bool? {
            try URL(fileURLWithPath: url.path, isDirectory: true)
                .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        // A reused URL keeps the file identity it first read. Resolve each
        // reference from a new URL so it names what is at the path now.
        func reference(_ url: URL) throws -> CFURL {
            let current = URL(fileURLWithPath: url.path, isDirectory: true)
            return try XCTUnwrap(CFURLCreateFileReferenceURL(nil, current as CFURL, nil)?.takeRetainedValue())
        }
        let original = try exclusion(replacement)
        // Resolve a reference to the substitute, then restore the original path.
        try manager.moveItem(at: path, to: moved)
        try manager.moveItem(at: replacement, to: path)
        let substitute = try reference(path)
        try manager.moveItem(at: path, to: replacement)
        try manager.moveItem(at: moved, to: path)
        XCTAssertThrowsError(try PublicationBackup.exclude(substitute, folder: fd, sibling: witness))
        XCTAssertEqual(try exclusion(replacement), original)
        // A reference to the held object still targets it after a rename.
        let owned = try reference(path)
        try manager.moveItem(at: path, to: moved)
        try manager.moveItem(at: replacement, to: path)
        try PublicationBackup.exclude(owned, folder: fd, sibling: witness)
        XCTAssertEqual(try exclusion(moved), true)
        XCTAssertEqual(try exclusion(path), original)
    }

    func testMissingCapabilityCannotUseCacheOrMakeARequest() async throws {
        let url = directory(), feed = Feed()
        do {
            let first = SupportCompanyDictionary(capability: Self.grant("synthetic"), directory: url, transport: feed)
            await feed.queue(try response("PrivateExample"))
            await first.refresh()
        }
        for invalid in [nil, "fspk_short", "fsak_" + String(repeating: "x", count: 32),
                        Self.grant("bad+suffix"), "fspk_" + String(repeating: "x", count: 252)] {
            let next = SupportCompanyDictionary(capability: invalid, directory: url, transport: feed)
            await next.refresh()
            XCTAssertEqual(next.state, .unavailable)
            XCTAssertNil(next.snapshot)
        }
        let requests = await feed.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("active-publication.plist").path))
    }

    func testPartialEditableInactiveAndConflictingRepresentationsFailClosed() async throws {
        let feed = Feed()
        for invalid in [
            try response("InvalidExample", metadata: ["meaning": "note"]), try response("InvalidExample", metadata: ["is_active": false]),
            try response("ChangedContent"), CompanyDictionaryHTTPResponse(status: 304, headers: [:], body: Data()),
            .init(status: 200, headers: [:], body: Data("partial".utf8))
        ] {
            let client = SupportCompanyDictionary(capability: Self.grant("synthetic"), directory: directory(), transport: feed)
            await feed.queue(try response("ValidExample"))
            await client.refresh()
            await feed.queue(invalid)
            await client.refresh()
            XCTAssertNil(client.snapshot)
            XCTAssertEqual(client.state, .unavailable)
        }
    }

    func testInaccessiblePermitBlocksProbeUntilItCanBeConsumed() async throws {
        let url = directory(), feed = Feed(), grant = Self.grant("lookup")
        do {
            let client = SupportCompanyDictionary(capability: grant, directory: url, transport: feed)
            await feed.queue(try response("PriorExample"))
            await client.refresh()
            XCTAssertEqual(client.state, .ready)
            await feed.queue(.init(status: 403, headers: [:], body: Data()))
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
            await client.refresh()
            let blocked = await feed.requests
            XCTAssertEqual(blocked.count, 1)
            XCTAssertNil(client.snapshot)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            await client.refresh()
            let denied = await feed.requests
            XCTAssertEqual(denied.count, 2)
            XCTAssertNil(client.snapshot)
        }
        let next = SupportCompanyDictionary(capability: grant, directory: url, transport: feed)
        await next.refresh()
        XCTAssertNil(next.snapshot)
        let attempts = await feed.requests
        XCTAssertEqual(attempts.count, 3)
    }

    func testExpiryDuringRevalidationRetriesOnceWithoutRevivingTheRecording() async throws {
        for succeeds in [true, false] {
            let clock = OSAllocatedUnfairLock(initialState: Date())
            let feed = Feed(), cache = SharedVocabularyCache()
            let service = SharedVocabularyService(cache: cache)
            let client = SupportCompanyDictionary(capability: Self.grant("expiry"), directory: directory(),
                transport: feed, now: { clock.withLock { $0 } }, publish: service.setDistributionSnapshot)
            let body = try response("LeaseExample")
            await feed.queue(body)
            await client.refresh()
            let captured = cache.snapshot
            XCTAssertTrue(captured.words.contains("LeaseExample"))
            let etag = try XCTUnwrap(client.snapshot?.version)
            let unchanged = CompanyDictionaryHTTPResponse(status: 304, headers: ["ETag": etag], body: Data())
            await feed.hold()
            let pending = Task { await client.refresh() }
            await feed.waitForRequest()
            let lifetime = SupportCompanyDictionary.offlineLifetime
            clock.withLock { $0.addTimeInterval(lifetime) }
            if succeeds {
                // Simulate the expiry timer firing before the network callback.
                await client.expireIfNeeded()
                XCTAssertNil(client.snapshot)
                XCTAssertFalse(captured.words.contains("LeaseExample"))
                clock.withLock { $0 = Date() }
            }
            await feed.queue(succeeds ? body : unchanged)
            await feed.release(unchanged)
            await pending.value
            let requests = await feed.requests
            XCTAssertEqual(requests.map(\.etag), [nil, etag, nil])
            XCTAssertEqual(client.state, succeeds ? .ready : .unavailable)
            let simulatedNow = clock.withLock { $0 }
            XCTAssertEqual(cache.snapshot.words(at: simulatedNow).contains("LeaseExample"), succeeds)
            XCTAssertFalse(captured.words.contains("LeaseExample"))
        }
    }

    func testOfflinePermitIsConsumedBeforeDenialCanLeaveAnUnwritableCache() async throws {
        let url = directory(), feed = Feed(), grant = Self.grant("cache")
        do {
            let client = SupportCompanyDictionary(capability: grant, directory: url, transport: feed)
            await feed.queue(try response("TransientExample"))
            await client.refresh()
            let file = url.appendingPathComponent("active-publication.plist")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            await feed.hold()
            let request = Task { await client.refresh() }
            await feed.waitForRequest()
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: url.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
            await feed.release(.init(status: 403, headers: [:], body: Data()))
            await request.value
        }
        let next = SupportCompanyDictionary(capability: grant, directory: url, transport: feed)
        await next.refresh()
        XCTAssertNil(next.snapshot)
        XCTAssertEqual(next.state, .unavailable)
        let attempts = await feed.requests
        XCTAssertEqual(attempts.count, 3)
    }

    func testNetworkChangesDuringFlightQueueOneImmediateRecheck() async throws {
        let feed = Feed(), client = SupportCompanyDictionary(capability: Self.grant("network"),
                                                             directory: directory(), transport: feed)
        await feed.queue(try response("PriorExample"))
        await client.refresh()
        await feed.hold()
        let first = Task { await client.refresh() }
        await feed.waitForRequest()
        await client.networkChanged(isSatisfied: false)
        XCTAssertEqual(client.state, .offline)
        await feed.queue(try response("RenewedExample", version: "new"))
        await client.networkChanged(isSatisfied: true)
        await feed.release(.init(status: 503, headers: [:], body: Data()))
        await first.value
        let requests = await feed.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(client.state, .ready)
        XCTAssertEqual(client.snapshot?.terms.first?.canonicalSpelling, "RenewedExample")

        for status in [200, 304] {
            let changing = Feed()
            let reading = SupportCompanyDictionary(capability: Self.grant("path"), directory: directory(), transport: changing)
            let initial = try response("CurrentExample")
            await changing.queue(initial)
            await reading.networkChanged(isSatisfied: true)
            await changing.hold()
            let active = Task { await reading.refresh() }
            await changing.waitForRequest()
            await changing.queue(.init(status: 403, headers: [:], body: Data()))
            for _ in 0..<3 { await reading.networkChanged(isSatisfied: true) }
            await changing.release(status == 200 ? initial : .init(status: 304, headers: initial.headers, body: Data()))
            await active.value
            let records = await changing.requests
            XCTAssertEqual(records.count, 3)
            XCTAssertEqual(reading.state, .unavailable)
            XCTAssertNil(reading.snapshot)
        }
    }

    func testCompanySearchKeepsAllMatchesAndPrioritizesTheExactSpelling() throws {
        let base = try response("Zeno")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: base.body) as? [String: Any])
        let names = (0..<100).map { "A\($0) Zeno" } + ["Zeno"]
        object["total"] = names.count
        object["terms"] = names.map { name -> [String: Any] in
            ["canonical_spelling": name, "spoken_forms": [String](), "observed_spoken_forms": [String]()]
        }
        let publication = try JSONDecoder().decode(SupportDictionaryPublication.self,
                                                    from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(publication.matchingTerms("").last?.canonicalSpelling, "Zeno")
        XCTAssertEqual(publication.matchingTerms("zen").count, 101)
        XCTAssertEqual(publication.matchingTerms("zeno").first?.canonicalSpelling, "Zeno")
    }

    func testCompactProjectionIdentityAndLimitsAreIndependentOfArrayOrderAndAliases() throws {
        let first = try JSONDecoder().decode(SupportDictionaryPublication.self, from: response("ReportRoom").body)
        let other = try JSONDecoder().decode(SupportDictionaryPublication.self, from: response("reportroom",
            version: "updated", metadata: ["spoken_forms": [], "observed_spoken_forms": []]).body)
        XCTAssertEqual(first.terms.first?.id, other.terms.first?.id)
        let tooLong = try JSONDecoder().decode(SupportDictionaryPublication.self,
                                               from: response(String(repeating: "名", count: 100)).body)
        XCTAssertFalse(try XCTUnwrap(tooLong.terms.first).supportsLocalSpelling)
        XCTAssertThrowsError(try JSONDecoder().decode(SupportDictionaryPublication.self,
            from: response("Example", metadata: ["observed_spoken_forms": ["unregistered"]]).body))
        let projection = try XCTUnwrap(CompanyVocabularyProjection(publication: first, validUntil: .distantFuture))
        XCTAssertNil(projection.terms.first?.kind)
    }

    private func companyRules(_ spelling: String, kind: Any?) throws -> CompanySpellingRules {
        let publication = try JSONDecoder().decode(SupportDictionaryPublication.self,
            from: response(spelling, metadata: kind.map { ["kind": $0] } ?? [:]).body)
        let company = try XCTUnwrap(CompanyVocabularyProjection(publication: publication, validUntil: .distantFuture))
        return SharedVocabularyResolver.resolve(catalog: try SharedVocabularyCatalog(revision: 1, terms: []),
                                                preferences: .init(), personalWords: [], company: company)
            .companyRules(at: Date())
    }

    func testProductKindEnablesOnlyExplicitApplicationNaming() throws {
        let rules = try companyRules("Blorptask", kind: "product")
        XCTAssertEqual(rules.correct("Open the app called blorptask."), "Open the app called Blorptask.")
        XCTAssertEqual(rules.correct("We should blorptask later."), "We should blorptask later.")
    }

    func testTermPersonMissingAndUnknownKindsKeepTheSameSpellingRules() throws {
        for spelling in ["Blorptask", "Quillan Vexley", "ZorbNet"] {
            let missing = try companyRules(spelling, kind: nil)
            for kind: Any in ["term", "person", "PRODUCT", "gadget", "", 7, NSNull()] {
                XCTAssertEqual(try companyRules(spelling, kind: kind), missing, "\(kind)")
            }
            XCTAssertNotEqual(try companyRules(spelling, kind: "product"), missing)
        }
        XCTAssertEqual(try companyRules("Blorptask", kind: nil).correct("Open the app called blorptask."),
                       "Open the app called blorptask.")
    }
}
