import Foundation
import NaturalLanguage
import os

/// The exact pair submitted to the provider. Authorization gates derived output, not the request history.
struct PreparedEnhancementRequest: Sendable {
    let systemMessage: String
    let userMessage: String
    let companyVocabulary: RecordingVocabulary?

    var permitsOutput: Bool { companyVocabulary?.permitsCompanyCorrection ?? true }
}

struct EnhancementResponse: Sendable {
    let request: PreparedEnhancementRequest?
    let originalText: String
    private let providerText: String

    init(request: PreparedEnhancementRequest?, originalText: String, providerText: String) {
        self.request = request
        self.originalText = originalText
        self.providerText = providerText
    }

    func enhancedText(applying correction: (String) -> String) -> String? {
        guard request?.permitsOutput != false else { return nil }
        let corrected = correction(providerText)
        return request?.permitsOutput == false ? nil : corrected
    }

    var enhancedText: String? { enhancedText(applying: { $0 }) }
    var textForDelivery: String { enhancedText ?? originalText }
    var companyFallback: String? { request?.companyVocabulary == nil ? nil : originalText }
}

/// Captured local vocabulary and revocable company eligibility for one recording.
struct RecordingVocabulary: Sendable {
    private static let logger = Logger(subsystem: "io.forit.dictate", category: "VocabularyCorrection")

    private let savedSnapshot: ResolvedVocabularySnapshot
    private let screenTerms: [String]
    private let now: @Sendable () -> Date

    init(savedTerms: [String] = [], screenNames: [String] = []) {
        self.init(savedSnapshot: .init(revision: 0, words: savedTerms, omittedCount: 0), screenNames: screenNames)
    }

    init(
        savedSnapshot: ResolvedVocabularySnapshot, screenNames: [String] = [],
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.savedSnapshot = savedSnapshot
        screenTerms = screenNames
        self.now = now
    }

    /// Speech providers and the personal phonetic matcher receive personal/local and screen terms.
    var terms: [String] { includingScreenNames(savedSnapshot.providerWords).all }

    /// An external executable can receive enhanced text, but its provider request
    /// must be independent of the company grant and any later withdrawal.
    var customCommandVocabulary: RecordingVocabulary {
        RecordingVocabulary(savedTerms: savedSnapshot.providerWords, screenNames: screenTerms)
    }

    /// Resolved spellings for enhancement and local correction, subject to the captured company lease.
    var localCorrectionTerms: [String] { includingScreenNames(savedSnapshot.words(at: now())).all }

    private func includingScreenNames(_ savedTerms: [String]) -> (all: [String], savedCount: Int) {
        var seen = Set<String>()
        func unique(_ value: String) -> String? {
            let term = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let key = term.precomposedStringWithCanonicalMapping.lowercased()
            guard !term.isEmpty, seen.insert(key).inserted else { return nil }
            return term
        }
        let saved = savedTerms.compactMap(unique)
        return (saved + screenTerms.compactMap(unique), saved.count)
    }

    func addingScreenNames(_ names: [String]) -> RecordingVocabulary {
        RecordingVocabulary(savedSnapshot: savedSnapshot, screenNames: screenTerms + names, now: now)
    }

    private func preparedRequest(instructions: String, userMessage: String, forRefine: Bool) -> PreparedEnhancementRequest {
        // Match the chat provider's limit without truncating the local Refine request.
        let limit = forRefine ? Int.max : 500
        let spellings = localCorrectionTerms.prefix(limit)
        let entries = spellings.map {
            $0.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }.joined(separator: "\n")
        var system = instructions
        var user = userMessage
        if !entries.isEmpty {
            if forRefine {
                let block = """
                Use these entries as preferred spellings for clearly matching words, names, and phonetic transcription mistakes.
                <CUSTOM_VOCABULARY>
                Important Vocabulary:
                \(entries)
                </CUSTOM_VOCABULARY>
                """
                system = [instructions, block].filter { !$0.isEmpty }.joined(separator: "\n\n")
            } else {
                let block = """
                <VOCABULARY>
                \(entries)
                </VOCABULARY>
                """
                user = [block, userMessage].filter { !$0.isEmpty }.joined(separator: "\n\n")
            }
        }
        // Compare the exact rendered list to the independent personal/local fallback.
        // The lease may be withdrawn immediately after this read; retain it with this request.
        return PreparedEnhancementRequest(systemMessage: system, userMessage: user,
                                          companyVocabulary: spellings == terms.prefix(limit) ? nil : self)
    }

    func chatRequest(instructions: String, contextAndTranscript: String, includeVocabulary: Bool = true) -> PreparedEnhancementRequest {
        guard includeVocabulary else {
            return PreparedEnhancementRequest(systemMessage: instructions, userMessage: contextAndTranscript, companyVocabulary: nil)
        }
        return preparedRequest(instructions: instructions, userMessage: contextAndTranscript, forRefine: false)
    }

    /// Each transmission, including a timeout retry, gets a newly authorized request.
    @MainActor
    func sendChatRequest<Reply>(
        instructions: String, contextAndTranscript: String, includeVocabulary: Bool = true, retryAfter: (Error) -> Bool,
        send: (PreparedEnhancementRequest) async throws -> Reply
    ) async throws -> (Reply, PreparedEnhancementRequest) {
        func attempt() async throws -> (Reply, PreparedEnhancementRequest) {
            let request = chatRequest(instructions: instructions, contextAndTranscript: contextAndTranscript,
                                      includeVocabulary: includeVocabulary)
            return (try await send(request), request)
        }
        do {
            return try await attempt()
        } catch {
            guard retryAfter(error) else { throw error }
            try Task.checkCancellation()
            return try await attempt()
        }
    }

    func refineRequest(instructions: String, transcript: String) -> PreparedEnhancementRequest {
        preparedRequest(instructions: instructions, userMessage: transcript, forRefine: true)
    }

    /// File replay and other immediate consumers use the same two steps as recording and import.
    func correctTranscription(_ text: String) async throws -> String {
        let personalText = try await correctPersonalTranscription(text)
        return finalizeCompanySpelling(personalText)
    }

    func correctPersonalTranscription(
        _ text: String,
        using correct: (@Sendable (String, [String]) async throws -> String)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let (local, savedCount) = includingScreenNames(savedSnapshot.providerWords)
        guard !text.isEmpty, !local.isEmpty else { return text }
        let output: String
        if let correct {
            output = try await correct(text, local)
        } else {
            output = try await Self.correctOffMainActor(text, vocabulary: local, savedCount: savedCount)
        }
        try Task.checkCancellation()
        return output
    }

    var permitsCompanyCorrection: Bool { savedSnapshot.permitsCompanyCorrection(at: now()) }

    /// Read the captured lease at delivery, after asynchronous correction and optional cleanup.
    func finalizeCompanySpelling(_ text: String) -> String {
        let rules = savedSnapshot.companyRules(at: now())
        let output = rules.correct(text)
        return output == text || rules == savedSnapshot.companyRules(at: now()) ? output : text
    }

    private static func correctOffMainActor(_ text: String, vocabulary: [String], savedCount: Int) async throws -> String {
        let correction = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let started = Date()
            let output = PhoneticVocabularyMatcher(
                vocabulary: Array(vocabulary.prefix(savedCount)),
                screenNames: Array(vocabulary.dropFirst(savedCount))
            ).correct(text)
            try Task.checkCancellation()
            Self.logger.debug(
                "Phonetic correction changed=\(output != text, privacy: .public) terms=\(vocabulary.count, privacy: .public) elapsed=\(Date().timeIntervalSince(started), format: .fixed(precision: 3), privacy: .public)s"
            )
            return output
        }
        let output = try await withTaskCancellationHandler {
            try await correction.value
        } onCancel: {
            correction.cancel()
        }
        try Task.checkCancellation()
        return output
    }

    /// Uses only the system name tagger; no downloaded model or custom name rules.
    static func screenNames(in text: String, language: String?) -> [String] {
        guard !text.isEmpty else { return [] }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        if let language, !language.isEmpty, language != "auto",
            let code = Locale(identifier: language).language.languageCode?.identifier
        {
            let tagLanguage = NLLanguage(rawValue: code)
            if NLTagger.availableTagSchemes(for: .word, language: tagLanguage).contains(.nameType) {
                tagger.setLanguage(tagLanguage, range: text.startIndex..<text.endIndex)
            }
        }
        var names: [String] = []
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
            options: [.omitWhitespace, .omitPunctuation, .joinNames]
        ) { tag, range in
            guard !Task.isCancelled else { return false }
            if tag == .personalName || tag == .organizationName || tag == .placeName {
                names.append(String(text[range]))
            }
            return true
        }
        return names
    }
}
