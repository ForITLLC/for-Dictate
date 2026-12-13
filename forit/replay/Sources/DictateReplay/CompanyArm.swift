import Foundation

public struct CompanyArm {
    private let vocabulary: RecordingVocabulary
    public let termCount: Int
    public let includedCount: Int
    public var effectiveTerms: [String] { vocabulary.localCorrectionTerms }
    public var providerTerms: [String] { vocabulary.terms }

    /// This isolated fixture models an already-eligible company snapshot. Membership, sign-in,
    /// fetching and publication of a real company dictionary need separate app acceptance.
    public init(baselineData: Data, companyData: Data) throws {
        let local = try SharedVocabularyFiles.decodeCatalog(baselineData)
        let publication = try JSONDecoder().decode(SupportDictionaryPublication.self, from: companyData)
        let resolved = SharedVocabularyResolver.resolve(
            catalog: local, preferences: .init(), personalWords: [],
            company: CompanyVocabularyProjection(publication: publication, validUntil: Date().addingTimeInterval(3600))
        )
        termCount = resolved.companyCoverage.activeTermCount
        includedCount = resolved.companyCoverage.includedTermCount
        vocabulary = RecordingVocabulary(savedSnapshot: resolved)
    }

    // RecordingVocabulary.correctTranscription's shipping composition is checked when staging.
    public func stages(_ input: String) async throws -> (personal: String, final: String) {
        let personal = try await vocabulary.correctPersonalTranscription(input)
        return (personal, vocabulary.finalizeCompanySpelling(personal))
    }

    public func correct(_ text: String) async throws -> String {
        try await vocabulary.correctTranscription(text)
    }
}
