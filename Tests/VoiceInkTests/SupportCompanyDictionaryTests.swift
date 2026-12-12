import Foundation
import XCTest
@testable import VoiceInk

@MainActor
final class SupportCompanyDictionaryTests: XCTestCase {
    private actor Feed: CompanyDictionaryTransport {
        var answers: [CompanyDictionaryHTTPResponse] = []
        private(set) var requests: [CompanyDictionaryRequest] = []
        func queue(_ response: CompanyDictionaryHTTPResponse) { answers.append(response) }
        func send(_ request: CompanyDictionaryRequest) async throws -> CompanyDictionaryHTTPResponse {
            requests.append(request)
            guard !answers.isEmpty else { throw CompanyDictionaryTransportError.unavailable }
            return answers.removeFirst()
        }
    }

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func response(_ spelling: String, version: String = "first", canEdit: Bool = false,
                          active: Bool = true) throws -> CompanyDictionaryHTTPResponse {
        let etag = "\"" + version + "-read-active\""
        let date = "2026-12-10T00:00:00.000Z"
        let object: [String: Any] = [
            "schemaVersion": 1, "version": etag, "companyId": CompanyDictionarySnapshot.supportCompanyID,
            "terms": [["term_id": "10000000-0000-0000-0000-000000000001", "canonical_spelling": spelling,
                       "spoken_forms": ["sample spelling"], "observed_spoken_forms": ["sample spelling"],
                       "kind": "product", "meaning": "", "revision": 1, "is_active": active, "updated_at": date]],
            "canEdit": canEdit, "total": 1, "updated_at": date
        ]
        return .init(status: 200, headers: ["ETag": etag, "Content-Type": "application/json; charset=utf-8"],
                     body: try JSONSerialization.data(withJSONObject: object))
    }

    func testAuthenticatedRequestUsesFixedReadRouteAndRevalidatesSameRecordingLease() async throws {
        let feed = Feed(), cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        let client = SupportCompanyDictionary(capability: "synthetic-read-only", directory: directory(),
                                              transport: feed, publish: service.setDistributionSnapshot)
        let first = try response("ExampleAgent")
        await feed.queue(first)
        await client.refresh()
        let captured = cache.snapshot
        XCTAssertEqual(client.snapshot?.terms.first?.observedSpokenForms, ["sample spelling"])
        let etag = try XCTUnwrap(client.snapshot?.version)
        await feed.queue(.init(status: 304, headers: ["ETag": etag], body: Data()))
        await client.refresh()
        let requests = await feed.requests
        let request = try XCTUnwrap(requests.last).urlRequest()
        XCTAssertEqual(request.url?.absoluteString, "https://support.forit.io/api/v1/company-dictionary/managed")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), etag)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertTrue(captured.words.contains("ExampleAgent"))
        await feed.queue(try response("NewExample", version: "second"))
        await client.refresh()
        XCTAssertFalse(captured.words.contains("ExampleAgent"))
        XCTAssertEqual(client.snapshot?.terms.first?.canonicalSpelling, "NewExample")
    }

    func testDenialImmediatelyWithdrawsAccessAndErasesOfflineCopy() async throws {
        let directory = directory(), feed = Feed(), cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        let client = SupportCompanyDictionary(capability: "synthetic", directory: directory,
                                              transport: feed, publish: service.setDistributionSnapshot)
        await feed.queue(try response("SyntheticTerm"))
        await client.refresh()
        let captured = cache.snapshot
        await feed.queue(.init(status: 403, headers: [:], body: Data()))
        await client.refresh()
        XCTAssertEqual(client.state, .unavailable)
        XCTAssertNil(client.snapshot)
        XCTAssertFalse(captured.words.contains("SyntheticTerm"))
        let restarted = SupportCompanyDictionary(capability: "synthetic", directory: directory, transport: feed)
        await restarted.refresh()
        XCTAssertNil(restarted.snapshot)
    }

    func testOfflineCacheIsFiniteAndBoundToThisDistributionCredential() async throws {
        let created = Date(), feed = Feed()
        for (capability, elapsed, available) in [
            ("first", 600.0, true), ("first", SupportCompanyDictionary.offlineLifetime, false),
            ("second", 600.0, false), ("first", -60.0, false)
        ] {
            let url = directory()
            let first = SupportCompanyDictionary(capability: "first", directory: url, transport: feed, now: { created })
            await feed.queue(try response("OfflineExample"))
            await first.refresh()
            let next = SupportCompanyDictionary(capability: capability, directory: url, transport: feed,
                                                now: { created.addingTimeInterval(elapsed) })
            await next.refresh()
            XCTAssertEqual(next.state, available ? .offline : .unavailable)
            XCTAssertEqual(next.snapshot != nil, available)
        }
    }

    func testMissingCapabilityCannotUseCacheOrMakeARequest() async throws {
        let url = directory(), feed = Feed()
        let first = SupportCompanyDictionary(capability: "synthetic", directory: url, transport: feed)
        await feed.queue(try response("PrivateExample"))
        await first.refresh()
        let next = SupportCompanyDictionary(capability: nil, directory: url, transport: feed)
        await next.refresh()
        let requests = await feed.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(next.state, .unavailable)
        XCTAssertNil(next.snapshot)
    }

    func testPartialEditableInactiveAndConflictingRepresentationsFailClosed() async throws {
        let feed = Feed()
        for invalid in [
            try response("InvalidExample", canEdit: true), try response("InvalidExample", active: false),
            try response("ChangedContent"), CompanyDictionaryHTTPResponse(status: 304, headers: [:], body: Data()),
            .init(status: 200, headers: [:], body: Data("partial".utf8))
        ] {
            let client = SupportCompanyDictionary(capability: "synthetic", directory: directory(), transport: feed)
            await feed.queue(try response("ValidExample"))
            await client.refresh()
            await feed.queue(invalid)
            await client.refresh()
            XCTAssertNil(client.snapshot)
            XCTAssertEqual(client.state, .unavailable)
        }
    }
}
