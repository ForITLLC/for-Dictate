import Foundation
import SwiftData
import XCTest
@testable import VoiceInk

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func read() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ value: Date) {
        lock.lock()
        defer { lock.unlock() }
        self.value = value
    }
}

private actor CorrectionGate {
    struct Call: Equatable, Sendable {
        let text: String
        let terms: [String]
    }

    private(set) var calls: [Call] = []
    private var waiting: (count: Int, continuation: CheckedContinuation<Void, Never>)?
    private var result: CheckedContinuation<String, Never>?

    func correct(_ text: String, terms: [String]) async -> String {
        calls.append(Call(text: text, terms: terms))
        if let waiting, calls.count >= waiting.count {
            self.waiting = nil
            waiting.continuation.resume()
        }
        return await withCheckedContinuation { result = $0 }
    }

    func waitForCall(_ count: Int) async {
        guard calls.count < count else { return }
        await withCheckedContinuation { waiting = (count, $0) }
    }

    func release(_ output: String) {
        let pending = result
        result = nil
        pending?.resume(returning: output)
    }
}

/// Owned snapshots/services and explicit continuation gates only: no singleton,
/// credentials, stores, timers, network, models, OCR or target-app delivery.
@MainActor
final class RecordingVocabularyTests: XCTestCase {
    private let beforeExpiry = Date(timeIntervalSince1970: 2_000_000_000)
    private let expiry = Date(timeIntervalSince1970: 2_000_000_100)

    private func company(_ spelling: String, aliases: [String] = ["synthetic alias"],
                         observed: [String] = []) throws -> CompanyDictionarySnapshot {
        let timestamp = "2026-11-10T00:00:00.000Z"
        let object: [String: Any] = [
            "schemaVersion": 1, "companyId": CompanyDictionarySnapshot.supportCompanyID,
            "version": "\"synthetic-recording\"", "total": 1, "updated_at": timestamp, "canEdit": false,
            "terms": [["term_id": "10000000-0000-0000-0000-000000000001",
                       "canonical_spelling": spelling, "spoken_forms": aliases, "observed_spoken_forms": observed,
                       "meaning": "",
                       "kind": "product", "is_active": true, "revision": 1, "updated_at": timestamp]],
        ]
        return try JSONDecoder().decode(
            CompanyDictionarySnapshot.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private func bound(
        local: [String] = ["Personal"], clock: Clock, lease: CompanyVocabularyLease = CompanyVocabularyLease()
    ) -> RecordingVocabulary {
        var rules = CompanySpellingRules()
        rules.register(form: "Quiet Alias", spelling: "Company")
        return RecordingVocabulary(
            savedSnapshot: .init(
                revision: 1, words: local + ["Company"], omittedCount: 0,
                companyValidUntil: expiry, wordsWithoutCompany: local,
                omittedWithoutCompany: 0, companyLease: lease, companyRules: rules
            ), now: { clock.read() }
        )
    }

    func testExplicitCompanyFormsMatchLongestWithoutChainingOrCrossingAWordBoundary() {
        var rules = CompanySpellingRules()
        rules.register(form: "green", spelling: "ShortName")
        rules.register(form: "green desk", spelling: "LongName")
        rules.register(form: "LongName", spelling: "Unrelated")
        XCTAssertEqual(rules.correct("named green desk, then named green."), "named LongName, then named ShortName.")
        XCTAssertEqual(rules.correct("open evergreen desks"), "open evergreen desks")
        XCTAssertEqual(rules.correct("open green@example.org"), "open green@example.org")
        XCTAssertEqual(rules.correct("open. green desk"), "open. green desk")
    }

    func testOrdinaryOccurrencesAndConflictingOrPersonalSpansArePreserved() {
        assertNamedProductListBoundaries()
        var rules = CompanySpellingRules()
        rules.register(form: "dawn", spelling: "Daytool")
        XCTAssertEqual(rules.correct("we left before dawn"), "we left before dawn")
        rules.register(form: "early light", spelling: "ProjectA")
        rules.register(form: "early light", spelling: "ProjectB")
        XCTAssertEqual(rules.correct("named early light"), "named early light")
        rules.register(form: "winter garden", spelling: "ProjectC")
        rules.registerOrdinary(canonical: "Garden", spelling: "Garden", aliases: [])
        XCTAssertEqual(rules.correct("named winter garden"), "named ProjectC")
        XCTAssertEqual(rules.correct("we planted a garden"), "we planted a garden")
        rules.protect("garden")
        XCTAssertEqual(rules.correct("named winter garden"), "named winter garden")

        rules.register(form: "silver early light", spelling: "ProjectD")
        rules.register(form: "light show", spelling: "ProjectE")
        XCTAssertEqual(rules.correct("named silver early light"), "named ProjectD")
        XCTAssertEqual(rules.correct("named early light show"), "named early light show")
    }

    func testLetterAndNumberFormsAreScopedToKnownCanonicalAndProtectedByContext() {
        var rules = CompanySpellingRules()
        rules.register(form: "PQZ", spelling: "PQZ")
        rules.register(form: "p q z", spelling: "PQZ")
        rules.register(form: "Workshop 8", spelling: "Workshop 8")
        XCTAssertEqual(rules.correct("named workshop eight today"), "named workshop eight today")
        rules.register(form: "workshop eight", spelling: "Workshop 8")
        XCTAssertEqual(rules.correct("use p q z now"), "use PQZ now")
        XCTAssertEqual(rules.correct("named workshop eight today"), "named Workshop 8 today")
        XCTAssertEqual(rules.correct("my workshop eight miles away"), "my workshop eight miles away")
        XCTAssertEqual(rules.correct("use q p z now"), "use q p z now")
    }

    func testSupportProjectionUsesActiveAliasesAndHonorsPersonalSuppression() throws {
        try assertObservedAliasPrecedence()
        let row = try company("SyntheticCo")
        let catalog = SharedVocabularyCatalog(revision: 1, terms: ["Local"])
        let enabled = SharedVocabularyResolver.resolve(catalog: catalog, preferences: .init(), personalWords: [],
            companySnapshot: row, companyValidUntil: .distantFuture)
        let alias = try XCTUnwrap(row.terms.first?.spokenForms.first)
        let phrase = "named " + alias
        XCTAssertEqual(RecordingVocabulary(savedSnapshot: enabled).finalizeCompanySpelling(phrase), "named SyntheticCo")
        let suppressed = SharedVocabularyResolver.resolve(catalog: catalog,
            preferences: .init(suppressed: ["SyntheticCo"]), personalWords: [],
            companySnapshot: row, companyValidUntil: .distantFuture)
        XCTAssertEqual(RecordingVocabulary(savedSnapshot: suppressed).finalizeCompanySpelling(phrase), phrase)
        XCTAssertFalse(RecordingVocabulary(savedSnapshot: suppressed).chatRequest(instructions: "", contextAndTranscript: "").userMessage.contains("SyntheticCo"))
        let choices = try SharedVocabularyPreferences(overrides: ["SyntheticCo": "My Spelling"]).validated()
        let overridden = SharedVocabularyResolver.resolve(catalog: catalog, preferences: choices, personalWords: [],
            companySnapshot: row, companyValidUntil: .distantFuture)
        let prompt = RecordingVocabulary(savedSnapshot: overridden).chatRequest(instructions: "", contextAndTranscript: "").userMessage
        XCTAssertTrue(prompt.contains("My Spelling"))
        XCTAssertFalse(prompt.contains("SyntheticCo"))

        let varied = try company("Example  Studio")
        func resolve(_ preferences: SharedVocabularyPreferences, _ personal: [String] = []) throws -> ResolvedVocabularySnapshot {
            SharedVocabularyResolver.resolve(catalog: catalog, preferences: try preferences.validated(), personalWords: personal,
                                             companySnapshot: varied, companyValidUntil: .distantFuture)
        }
        let hidden = try resolve(.init(suppressed: ["Example Studio"]))
        XCTAssertFalse(hidden.words.contains("Example  Studio"))
        XCTAssertEqual(hidden.companyCoverage.includedTermCount, 0)
        let renamed = try resolve(.init(overrides: ["Example   Studio": "My Studio"]))
        XCTAssertTrue(renamed.words.contains("My Studio"))
        let personal = try resolve(.init(), ["Example Studio"])
        XCTAssertEqual(personal.words.filter { $0.contains("Studio") }, ["Example Studio"])
        XCTAssertEqual(personal.companyCoverage.includedTermCount, 0)
    }

    func testLegacyWhitespaceChoicesAndPersonalTabSurviveCompanyMatching() throws {
        let old = SharedVocabularyPreferences(suppressed: ["Hidden"],
            overrides: ["example studio": "First Choice", "example  studio": "Other Choice", "separate": "Unrelated"])
        let preferences = try JSONDecoder().decode(SharedVocabularyPreferences.self,
                                                     from: JSONEncoder().encode(old)).validated()
        XCTAssertEqual(preferences.overrides, old.overrides)
        let catalog = try SharedVocabularyCatalog(revision: 1,
            terms: ["Example Studio", "Example  Studio", "Separate", "Hidden"]).validated()
        XCTAssertEqual(catalog.terms.count, 4)
        let conflict = SharedVocabularyResolver.resolve(catalog: catalog, preferences: preferences, personalWords: [],
            companySnapshot: try company("Example Studio"), companyValidUntil: .distantFuture)
        XCTAssertEqual(conflict.words, ["Unrelated"])
        let input = ["Personal\tName", "Invalid\u{1}Control"]
        let preferred = SharedVocabularyResolver.resolve(catalog: catalog, preferences: preferences, personalWords: input,
            companySnapshot: try company("PERSONAL NAME"), companyValidUntil: .distantFuture)
        XCTAssertEqual(input.first, "Personal\tName")
        XCTAssertEqual(preferred.providerWords, ["Personal Name", "Unrelated"])
        XCTAssertEqual(preferred.companyCoverage.includedTermCount, 0)
        let rendered = RecordingVocabulary(savedSnapshot: preferred).chatRequest(instructions: "", contextAndTranscript: "")
        XCTAssertTrue(rendered.userMessage.contains("Personal Name"))
        XCTAssertFalse(rendered.userMessage.contains("PERSONAL NAME"))
    }

    func testExactInternalCaseIsRestoredOnlyForDistinctiveCanonicals() {
        var rules = CompanySpellingRules()
        rules.register(form: "QuietDesk", spelling: "QuietDesk")
        XCTAssertEqual(rules.correct("check quietdesk today"), "check QuietDesk today")
        rules.protect("quietdesk!")
        XCTAssertEqual(rules.correct("check quietdesk!"), "check quietdesk!")
    }

    func testNeverInfersWordsFromCapitalBoundariesOrOrdinaryUppercaseHomographs() {
        var rules = CompanySpellingRules()
        rules.register(form: "AtIt", spelling: "AtIt")
        rules.register(form: "CAN", spelling: "CAN")
        rules.register(form: "quiet room", spelling: "QuietDesk")
        XCTAssertEqual(rules.correct("I called at it yesterday"), "I called at it yesterday")
        XCTAssertEqual(rules.correct("we can do this"), "we can do this")
        XCTAssertEqual(rules.correct("open quiet room today"), "open quiet room today")
        XCTAssertEqual(rules.correct("the quiet room team won"), "the quiet room team won")
        XCTAssertEqual(rules.correct("use c a n today"), "use c a n today")
        XCTAssertEqual(rules.correct("named can"), "named can")
        XCTAssertEqual(rules.correct("please check atit"), "please check AtIt")
    }

    func testPlainTitleInTheDirectoryNeverOverridesOrdinaryUseEvenAfterAnActionVerb() throws {
        let row = try company("Records")
        let snapshot = SharedVocabularyResolver.resolve(catalog: .init(revision: 1, terms: []),
            preferences: .init(), personalWords: [], companySnapshot: row, companyValidUntil: .distantFuture)
        let vocabulary = RecordingVocabulary(savedSnapshot: snapshot)
        XCTAssertEqual(vocabulary.finalizeCompanySpelling("please open records from the shelf"),
                       "please open records from the shelf")
        XCTAssertEqual(vocabulary.finalizeCompanySpelling("please open synthetic alias"), "please open synthetic alias")
        XCTAssertEqual(vocabulary.finalizeCompanySpelling("named synthetic alias"), "named Records")

        let qualified = try company("Records", aliases: ["Records Aviation"])
        let qualifiedSnapshot = SharedVocabularyResolver.resolve(catalog: .init(revision: 1, terms: []),
            preferences: .init(), personalWords: [], companySnapshot: qualified, companyValidUntil: .distantFuture)
        let qualifiedWords = RecordingVocabulary(savedSnapshot: qualifiedSnapshot)
        XCTAssertEqual(qualifiedWords.finalizeCompanySpelling("Records Aviation called"), "Records called")
        XCTAssertEqual(qualifiedWords.finalizeCompanySpelling("named records aviation"), "named Records")
        for literal in ["get the records", "open records aviation", "named records aviationist",
                        "named records, aviation", "records aviation reports arrived"] {
            XCTAssertEqual(qualifiedWords.finalizeCompanySpelling(literal), literal)
        }
        let explicitChoice = SharedVocabularyResolver.resolve(catalog: .init(revision: 1, terms: []),
            preferences: .init(), personalWords: ["Aviation"], companySnapshot: qualified, companyValidUntil: .distantFuture)
        XCTAssertEqual(RecordingVocabulary(savedSnapshot: explicitChoice).finalizeCompanySpelling("named records aviation"),
                       "named records aviation")

        let title = try company("Open Field", aliases: ["open field", "openfield", "pasture"])
        let titleSnapshot = SharedVocabularyResolver.resolve(catalog: .init(revision: 1, terms: []),
            preferences: .init(), personalWords: [], companySnapshot: title, companyValidUntil: .distantFuture)
        let titleWords = RecordingVocabulary(savedSnapshot: titleSnapshot)
        XCTAssertEqual(titleWords.finalizeCompanySpelling("named open field"), "named Open Field")
        XCTAssertEqual(titleWords.finalizeCompanySpelling("cross the open field"), "cross the open field")
        XCTAssertEqual(titleWords.finalizeCompanySpelling("Open field ahead"), "Open field ahead")
        XCTAssertEqual(titleWords.finalizeCompanySpelling("named openfield"), "named Open Field")
        XCTAssertEqual(titleWords.finalizeCompanySpelling("named pasture"), "named pasture")
    }

    private func assertObservedAliasPrecedence() throws {
        let row = try company("Ledger", aliases: ["Ledjer", "ledge"], observed: ["Ledjer"])
        let catalog = SharedVocabularyCatalog(revision: 1, terms: [])
        func vocabulary(personal: [String] = [], preferences: SharedVocabularyPreferences = .init()) -> RecordingVocabulary {
            RecordingVocabulary(savedSnapshot: SharedVocabularyResolver.resolve(catalog: catalog,
                preferences: preferences, personalWords: personal, companySnapshot: row, companyValidUntil: .distantFuture))
        }
        XCTAssertEqual(vocabulary().finalizeCompanySpelling("Try Ledjer, twice."), "Try Ledger, twice.")
        for literal in ["try ledjer", "named ledjer", "unLedjer", "Ledjers", "Ledjer@example.org", "on the ledge"] {
            XCTAssertEqual(vocabulary().finalizeCompanySpelling(literal), literal)
        }
        XCTAssertEqual(vocabulary(personal: ["Ledjer"]).finalizeCompanySpelling("Try Ledjer"), "Try Ledjer")
        XCTAssertEqual(vocabulary(preferences: .init(suppressed: ["Ledger"])).finalizeCompanySpelling("Try Ledjer"),
                       "Try Ledjer")
        var rules = CompanySpellingRules()
        rules.registerOrdinary(canonical: "Ledger", spelling: "Ledger", aliases: ["Ledjer"], observed: ["Ledjer"])
        rules.register(form: "LEDJER", spelling: "Different")
        XCTAssertEqual(rules.correct("try Ledjer"), "try Ledjer")
    }

    private func assertNamedProductListBoundaries() {
        var rules = CompanySpellingRules()
        for name in ["Records", "Cards"] {
            rules.registerOrdinary(canonical: name, spelling: name, aliases: [], isProduct: true)
        }
        XCTAssertEqual(rules.correct("applications called records and cards."), "applications called Records and Cards.")
        XCTAssertEqual(rules.correct("an app named records"), "an app named Records")
        for literal in ["called records and cards", "applications called, records and cards",
                        "applications called reports and cards", "look up records and cards"] {
            XCTAssertEqual(rules.correct(literal), literal)
        }
        XCTAssertEqual(rules.correct("apps named records, and cards"), "apps named Records, and cards")
        XCTAssertEqual(rules.correct("apps named records arrived and cards"), "apps named Records arrived and cards")
        rules.protect("records")
        XCTAssertEqual(rules.correct("apps named records and cards"), "apps named records and cards")
    }

    func testPlainSavedTermsKeepPriorityDedupAndCorrection() async throws {
        let vocabulary = RecordingVocabulary(
            savedTerms: ["  OpenAI ", "Personal Name", "Café", ""],
            screenNames: ["openai", " personal\tname ", "Cafe\u{301}", "Screen Name"]
        )
        XCTAssertEqual(vocabulary.terms, ["OpenAI", "Personal Name", "Café", "Screen Name"])
        let output = try await vocabulary.correctTranscription("Open AI")
        XCTAssertEqual(output, "OpenAI", "Exercise the existing production matcher, without an ASR model.")
        let screenOnly = RecordingVocabulary(screenNames: ["Zorblax"])
        let unchanged = try await screenOnly.correctPersonalTranscription("zorblax")
        XCTAssertEqual(unchanged, "zorblax", "A name seen only on screen cannot set capitalization.")
        XCTAssertTrue(RecordingVocabulary(savedTerms: ["A&B <C>"]).refineRequest(instructions: "", transcript: "").systemMessage.contains("A&amp;B &lt;C&gt;"))
    }

    func testEnhancementReceivesEscapedCompanySpellingsAndHistoryKeepsTheSentRequest() async throws {
        let companyName = "Studio & <Co>"
        let escapedName = "Studio &amp; &lt;Co&gt;"
        let source = try company(companyName, aliases: ["studio spoken form"], observed: ["studio spoken form"])
        let snapshot = SharedVocabularyResolver.resolve(catalog: .init(revision: 1, terms: ["Local"]),
            preferences: .init(), personalWords: ["Personal"], companySnapshot: source, companyValidUntil: .distantFuture)
        let vocabulary = RecordingVocabulary(savedSnapshot: snapshot, screenNames: ["Screen Name", "personal"])
        XCTAssertEqual(vocabulary.terms, ["Personal", "Local", "Screen Name"])
        let spokenText = "I used the word <literal> & kept it."
        let userText = try await vocabulary.correctPersonalTranscription(spokenText, using: { text, terms in
            XCTAssertEqual(terms, ["Personal", "Local", "Screen Name"])
            return text
        })
        let instructions = "Tidy the transcript."
        let chat = vocabulary.chatRequest(instructions: instructions, contextAndTranscript: userText)
        XCTAssertTrue(chat.userMessage.hasPrefix("<VOCABULARY>\n"))
        let omitted = vocabulary.chatRequest(instructions: instructions, contextAndTranscript: userText, includeVocabulary: false)
        XCTAssertEqual(omitted.userMessage, userText)
        XCTAssertNil(omitted.companyVocabulary)
        let longList = RecordingVocabulary(screenNames: (1...501).map { "Term-\($0)" })
        let capped = longList.chatRequest(instructions: instructions, contextAndTranscript: userText)
        XCTAssertTrue(capped.userMessage.contains("Term-500\n</VOCABULARY>"))
        XCTAssertFalse(capped.userMessage.contains("Term-501"))
        let refine = vocabulary.refineRequest(instructions: instructions, transcript: userText)
        for payload in [refine.systemMessage, chat.userMessage] {
            XCTAssertTrue(payload.contains(escapedName))
            XCTAssertFalse(payload.contains(companyName))
            XCTAssertFalse(payload.contains("studio spoken form"))
            for name in ["Personal", "Local", "Screen Name"] {
                XCTAssertEqual(payload.components(separatedBy: name).count, 2)
            }
        }
        XCTAssertEqual(chat.systemMessage, instructions)
        XCTAssertTrue(chat.userMessage.hasSuffix(spokenText))
        XCTAssertEqual(refine.userMessage, spokenText)
        let schema = Schema([Transcription.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        let writer = ModelContext(container)
        for request in [chat, refine] {
            let response = EnhancementResponse(request: request, originalText: spokenText, providerText: "Edited.")
            let entry = Transcription(text: spokenText, duration: 1)
            entry.recordEnhancement(response)
            writer.insert(entry)
            try writer.save()
            let id = entry.id
            let query = FetchDescriptor<Transcription>(predicate: #Predicate { $0.id == id })
            let history = try XCTUnwrap(ModelContext(container).fetch(query).first)
            XCTAssertEqual(history.aiRequestSystemMessage, request.systemMessage)
            XCTAssertEqual(history.aiRequestUserMessage, request.userMessage)
            XCTAssertEqual(history.text, spokenText)
        }
    }

    func testCustomCommandKeepsPersonalEnhancementAcrossCompanyWithdrawal() throws {
        let cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        service.setCompanySnapshot(try company("Company Only"), validUntil: .distantFuture)
        let captured = RecordingVocabulary(savedSnapshot: cache.snapshot, screenNames: ["Screen Name"])
        XCTAssertTrue(captured.localCorrectionTerms.contains("Company Only"))
        let command = captured.customCommandVocabulary
        XCTAssertEqual(command.localCorrectionTerms, captured.terms)
        let original = "please send the draft", edited = "Please send the draft."
        let requests = [command.refineRequest(instructions: "edit", transcript: original),
                        command.chatRequest(instructions: "edit", contextAndTranscript: original)]
        let responses = requests.map { EnhancementResponse(request: $0, originalText: original, providerText: edited) }
        for request in requests {
            let prompt = request.systemMessage + request.userMessage
            XCTAssertTrue(prompt.contains("Screen Name"))
            XCTAssertFalse(prompt.contains("Company Only"))
        }
        XCTAssertTrue(responses.allSatisfy { $0.companyFallback == nil && $0.textForDelivery == edited })
        service.setCompanySnapshot(nil, validUntil: nil)
        XCTAssertTrue(responses.allSatisfy { $0.companyFallback == nil && $0.textForDelivery == edited })
    }

    func testSignOutPublicationRevokesCapturedRecordingAndPrompt() async throws {
        let cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        let local = cache.snapshot.words
        service.setCompanySnapshot(try company("Company Only"), validUntil: .distantFuture)
        let captured = RecordingVocabulary(savedSnapshot: cache.snapshot)
        let original = "keep every original word"
        let sent = [captured.refineRequest(instructions: "edit", transcript: original),
                    captured.chatRequest(instructions: "edit", contextAndTranscript: original)]
        let responses = sent.map { EnhancementResponse(request: $0, originalText: original, providerText: "Company Only") }
        XCTAssertTrue(responses.allSatisfy { $0.enhancedText == "Company Only" && $0.companyFallback == original })
        service.setCompanySnapshot(nil, validUntil: nil)
        XCTAssertEqual(captured.localCorrectionTerms, local)
        for response in responses {
            XCTAssertNil(response.enhancedText)
            XCTAssertEqual(response.textForDelivery, original)
            let entry = Transcription(text: original, duration: 1)
            entry.enhancedText = "Prior successful edit"
            entry.aiRequestUserMessage = "Prior request"
            XCTAssertFalse(entry.replaceEnhancement(response))
            XCTAssertEqual(entry.enhancedText, "Prior successful edit")
            XCTAssertEqual(entry.aiRequestUserMessage, "Prior request")
            entry.recordEnhancement(response)
            XCTAssertEqual(entry.text, original)
            XCTAssertNil(entry.enhancedText)
            XCTAssertEqual(entry.aiRequestSystemMessage, response.request?.systemMessage)
            XCTAssertEqual(entry.aiRequestUserMessage, response.request?.userMessage)
        }
        XCTAssertTrue(sent[0].systemMessage.contains("Company Only"))
        XCTAssertTrue(sent[1].userMessage.contains("Company Only"))
        // Withdraw while the first provider call is pending, then simulate an Ollama timeout.
        enum SimulatedTimeout: Error { case expired }
        service.setCompanySnapshot(try company("Next Company"), validUntil: .distantFuture)
        let next = RecordingVocabulary(savedSnapshot: cache.snapshot)
        var omittedAttempts = 0
        _ = try await next.sendChatRequest(instructions: "edit", contextAndTranscript: original,
                                           includeVocabulary: false, retryAfter: { $0 is SimulatedTimeout }) { request in
            omittedAttempts += 1
            XCTAssertEqual(request.userMessage, original)
            XCTAssertNil(request.companyVocabulary)
            if omittedAttempts == 1 { throw SimulatedTimeout.expired }
            return "Edited."
        }
        XCTAssertEqual(omittedAttempts, 2)

        var attempts = 0
        let (reply, retry) = try await next.sendChatRequest(instructions: "edit", contextAndTranscript: original,
                                                            retryAfter: { $0 is SimulatedTimeout }) { request in
            attempts += 1
            if attempts == 1 {
                XCTAssertTrue(request.userMessage.contains("Next Company"))
                service.setCompanySnapshot(nil, validUntil: nil)
                throw SimulatedTimeout.expired
            }
            XCTAssertFalse(request.userMessage.contains("Next Company"))
            return "Edited."
        }
        XCTAssertEqual(attempts, 2)
        let clean = EnhancementResponse(request: retry, originalText: original, providerText: reply)
        XCTAssertNil(clean.companyFallback)
        XCTAssertEqual(clean.textForDelivery, "Edited.")
    }

    func testIdenticalReplacementRevokesOldRecordingButKeepsNewPublication() throws {
        let cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        let local = cache.snapshot.words
        let source = try company("Company Only")
        service.setCompanySnapshot(source, validUntil: .distantFuture)
        let old = RecordingVocabulary(savedSnapshot: cache.snapshot)
        service.setCompanySnapshot(source, validUntil: .distantFuture)
        XCTAssertEqual(old.localCorrectionTerms, local)
        XCTAssertTrue(RecordingVocabulary(savedSnapshot: cache.snapshot).localCorrectionTerms.contains("Company Only"))
    }

    func testDifferentReplacementDoesNotMoveOldRecordingToNewAccount() throws {
        let cache = SharedVocabularyCache()
        let service = SharedVocabularyService(cache: cache)
        let local = cache.snapshot.words
        service.setCompanySnapshot(try company("First Company"), validUntil: .distantFuture)
        let old = RecordingVocabulary(savedSnapshot: cache.snapshot)
        service.setCompanySnapshot(try company("Second Company"), validUntil: .distantFuture)
        let fresh = RecordingVocabulary(savedSnapshot: cache.snapshot)
        XCTAssertEqual(old.localCorrectionTerms, local)
        XCTAssertFalse(old.chatRequest(instructions: "", contextAndTranscript: "").userMessage.contains("First Company"))
        XCTAssertFalse(fresh.chatRequest(instructions: "", contextAndTranscript: "").userMessage.contains("First Company"))
        XCTAssertTrue(fresh.chatRequest(instructions: "", contextAndTranscript: "").userMessage.contains("Second Company"))
        XCTAssertFalse(fresh.localCorrectionTerms.contains("First Company"))
        XCTAssertTrue(fresh.localCorrectionTerms.contains("Second Company"))
    }

    func testExpiryAtBoundaryUsesLocalFallbackAndEmptyPrompt() {
        let clock = Clock(beforeExpiry)
        let vocabulary = bound(clock: clock)
        let companyOnly = bound(local: [], clock: clock)
        XCTAssertEqual(vocabulary.localCorrectionTerms, ["Personal", "Company"])
        XCTAssertTrue(companyOnly.refineRequest(instructions: "", transcript: "").systemMessage.contains("Company"))
        XCTAssertTrue(companyOnly.chatRequest(instructions: "", contextAndTranscript: "").userMessage.contains("Company"))
        let sent = companyOnly.refineRequest(instructions: "edit", transcript: "original")
        let response = EnhancementResponse(request: sent, originalText: "original", providerText: "enhanced")
        let output = response.enhancedText { value in
            clock.set(expiry)
            return value
        }
        XCTAssertNil(output)
        XCTAssertNil(response.enhancedText)
        XCTAssertEqual(response.textForDelivery, "original")
        XCTAssertEqual(vocabulary.terms, ["Personal"])
        XCTAssertTrue(vocabulary.refineRequest(instructions: "", transcript: "").systemMessage.contains("Personal"))
        XCTAssertFalse(vocabulary.refineRequest(instructions: "", transcript: "").systemMessage.contains("Company"))
        XCTAssertEqual(companyOnly.terms, [])
        XCTAssertEqual(companyOnly.refineRequest(instructions: "", transcript: "").systemMessage, "")
        XCTAssertEqual(companyOnly.chatRequest(instructions: "", contextAndTranscript: "transcript").userMessage, "transcript")
        // The existing Whisper prompt consumer wraps the recording's current terms.
        let emptyHints = ResolvedVocabularySnapshot(revision: 0, words: companyOnly.terms, omittedCount: 0)
        XCTAssertNil(emptyHints.whisperPrompt(preserving: nil))
        XCTAssertEqual(emptyHints.whisperPrompt(preserving: "Personal prompt"), "Personal prompt")
        let fallbackHints = ResolvedVocabularySnapshot(revision: 0, words: vocabulary.terms, omittedCount: 0)
        XCTAssertEqual(fallbackHints.whisperPrompt(preserving: nil), "Important vocabulary: Personal")
    }

    func testPreparedScreenNamesKeepLeaseAndSavedPriority() async {
        let lease = CompanyVocabularyLease()
        let preparation = RecordingVocabularyPreparation(savedVocabulary: bound(clock: Clock(beforeExpiry), lease: lease))
        preparation.prepareScreenNames(in: "synthetic", language: nil, extract: { _, _ in
            ["personal", "Screen Name", "screen name"]
        })
        await preparation.waitForPreparation()
        XCTAssertEqual(preparation.current.localCorrectionTerms, ["Personal", "Company", "Screen Name"])
        lease.invalidate()
        XCTAssertEqual(preparation.finish().localCorrectionTerms, ["Personal", "Screen Name"])
        XCTAssertFalse(preparation.current.refineRequest(instructions: "", transcript: "").systemMessage.contains("Company"))
    }

    func testRevocationDuringScreenPreparationCannotRestoreCompanyTerms() async {
        let lease = CompanyVocabularyLease()
        let gate = CorrectionGate()
        let preparation = RecordingVocabularyPreparation(savedVocabulary: bound(clock: Clock(beforeExpiry), lease: lease))
        preparation.prepareScreenNames(in: "synthetic", language: nil, extract: { _, _ in
            _ = await gate.correct("screen extraction", terms: [])
            return ["Screen Name"]
        })
        await gate.waitForCall(1)
        lease.invalidate()
        await gate.release("ready")
        await preparation.waitForPreparation()
        XCTAssertEqual(preparation.finish().localCorrectionTerms, ["Personal", "Screen Name"])
    }

    func testRevocationDuringPersonalCorrectionDropsCompanyResultAtPublication() async throws {
        let lease = CompanyVocabularyLease()
        let vocabulary = bound(clock: Clock(beforeExpiry), lease: lease)
        let gate = CorrectionGate()
        let task = Task { try await vocabulary.correctPersonalTranscription("named Quiet Alias", using: { text, terms in
            await gate.correct(text, terms: terms)
        }) }
        await gate.waitForCall(1)
        lease.invalidate()
        await gate.release("named Quiet Alias")
        let personal = try await task.value
        XCTAssertEqual(vocabulary.finalizeCompanySpelling(personal), personal)
        let calls = await gate.calls
        XCTAssertEqual(calls.map(\.terms), [["Personal"]])
    }

    func testExpiryDuringCleanupLeavesOriginalReadyForDelivery() {
        let clock = Clock(beforeExpiry)
        let vocabulary = bound(clock: clock)
        let personal = "named Quiet Alias"
        XCTAssertEqual(vocabulary.finalizeCompanySpelling(personal), "named Company")
        clock.set(expiry)
        XCTAssertEqual(vocabulary.finalizeCompanySpelling(personal), personal)
    }

    func testRevokedCompanyOnlyCorrectionReturnsOriginal() async throws {
        let lease = CompanyVocabularyLease()
        let vocabulary = bound(local: [], clock: Clock(beforeExpiry), lease: lease)
        lease.invalidate()
        let result = try await vocabulary.correctTranscription("named Quiet Alias")
        XCTAssertEqual(result, "named Quiet Alias")
    }

    func testFreshCompanyOnlyCorrectionUsesSuppliedAliasWithoutProviderTerms() async throws {
        let vocabulary = bound(local: [], clock: Clock(beforeExpiry))
        XCTAssertTrue(vocabulary.terms.isEmpty)
        let result = try await vocabulary.correctTranscription("named Quiet Alias")
        XCTAssertEqual(result, "named Company")
    }

    func testCancellationRejectsLatePersonalCorrectionCallback() async {
        let vocabulary = bound(clock: Clock(beforeExpiry))
        let gate = CorrectionGate()
        let task = Task { try await vocabulary.correctPersonalTranscription("original", using: { text, terms in
            await gate.correct(text, terms: terms)
        }) }
        await gate.waitForCall(1)
        task.cancel()
        await gate.release("late callback")
        do {
            _ = try await task.value
            XCTFail("Cancellation must propagate.")
        } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testPersonalCorrectionNeverReceivesCompanyAliases() async throws {
        let vocabulary = bound(clock: Clock(beforeExpiry))
        let result = try await vocabulary.correctPersonalTranscription("named Quiet Alias", using: { text, terms in
            XCTAssertEqual(terms, ["Personal"])
            return text
        })
        XCTAssertEqual(result, "named Quiet Alias")
        XCTAssertEqual(vocabulary.finalizeCompanySpelling(result), "named Company")
    }

    func testStablePersonalCorrectionPublishesOnceAndEmptyVocabularySkipsWork() async throws {
        let vocabulary = RecordingVocabulary(savedTerms: ["Personal"])
        let gate = CorrectionGate()
        let task = Task { try await vocabulary.correctPersonalTranscription("original", using: { text, terms in
            await gate.correct(text, terms: terms)
        }) }
        await gate.waitForCall(1)
        await gate.release("personal correction")
        let output = try await task.value
        XCTAssertEqual(output, "personal correction")
        let count = await gate.calls.count
        XCTAssertEqual(count, 1)
        let empty = try await RecordingVocabulary().correctPersonalTranscription("original", using: { _, _ in
            XCTFail("Empty vocabulary must not start correction work.")
            return "unexpected"
        })
        XCTAssertEqual(empty, "original")
    }
}
