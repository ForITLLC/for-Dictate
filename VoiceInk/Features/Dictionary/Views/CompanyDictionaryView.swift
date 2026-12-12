import SwiftUI

@MainActor
struct CompanyDictionaryView: View {
    @ObservedObject var dictionary: SupportCompanyDictionary
    @ObservedObject var vocabulary: SharedVocabularyService
    @State private var search = ""

    private var matches: [SupportDictionaryPublication.Term] {
        (dictionary.snapshot?.terms ?? []).filter { term in
            search.isEmpty || ([term.canonicalSpelling] + term.spokenForms + term.observedSpokenForms)
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }.sorted {
            let order = $0.canonicalSpelling.localizedStandardCompare($1.canonicalSpelling)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var body: some View {
        Form {
            Section {
                Text("Eligible company spellings help correct dictation and provide context when AI enhancement is enabled.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                syncStatus
                    .accessibilityIdentifier("dictate.companyDictionary.status")
            }

            if let snapshot = dictionary.snapshot {
                Section {
                    if !snapshot.terms.isEmpty {
                        Text("\(vocabulary.companyCoverage.includedTermCount) of \(snapshot.terms.count) company terms included in your vocabulary")
                            .accessibilityIdentifier("dictate.companyDictionary.coverage")
                        if vocabulary.companyCoverage.budgetOmittedTermCount > 0 {
                            Text("Your combined vocabulary holds up to \(SharedVocabularyLimits.resolvedTerms) spellings and \(SharedVocabularyLimits.resolvedBytes) UTF-8 bytes.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if snapshot.terms.isEmpty {
                        Text("There are no company terms yet.")
                            .accessibilityIdentifier("dictate.companyDictionary.empty")
                    } else {
                        TextField("Search spellings and spoken forms", text: $search)
                            .accessibilityLabel("Search company terms")
                            .accessibilityIdentifier("dictate.companyDictionary.search")
                        let terms = matches
                        if terms.isEmpty {
                            Text("No matching company terms.")
                        }
                        ForEach(terms.prefix(100), id: \.id) { term in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(term.canonicalSpelling)
                                    .font(.body.weight(.medium))
                                    .accessibilityIdentifier("dictate.companyDictionary.term." + term.id)
                                let spoken = term.spokenForms.filter { !term.observedSpokenForms.contains($0) }
                                if !spoken.isEmpty {
                                    Text("Also spoken as: \(spoken.joined(separator: ", "))")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                if !term.observedSpokenForms.isEmpty {
                                    Text("Recognized as: \(term.observedSpokenForms.joined(separator: ", "))")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                if !vocabulary.includesCompanySpelling(term.canonicalSpelling) {
                                    Text(exclusionReason(for: term))
                                        .font(.callout)
                                        .accessibilityIdentifier("dictate.companyDictionary.excluded." + term.id)
                                }
                            }
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        if terms.count > 100 {
                            Text("Showing the first 100 matches. Search to find any company term.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    HStack {
                        Text("Company terms")
                        Text(verbatim: String(snapshot.terms.count)).monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func exclusionReason(for term: SupportDictionaryPublication.Term) -> LocalizedStringKey {
        if !term.supportsLocalSpelling {
            return "Read only. This spelling exceeds the limits for local correction and enhancement."
        }
        if vocabulary.companyCoverage.activeTermCount == 0 {
            return "Read only. Company vocabulary is currently inactive on this Mac."
        }
        return "Read only. Excluded by your vocabulary choices or the combined vocabulary limit."
    }

    @ViewBuilder
    private var syncStatus: some View {
        switch dictionary.state {
        case .loading:
            HStack {
                ProgressView().controlSize(.small)
                Text("Checking ForIT Support for company terms…")
            }
        case .unavailable:
            Label("Company terms are unavailable. Dictate will check ForIT Support again automatically.", systemImage: "icloud.slash")
        case .offline:
            Label("Using the saved company terms. They may be out of date until ForIT Support is available.", systemImage: "icloud.slash")
        case .ready:
            Label("Synced with ForIT Support", systemImage: "checkmark.icloud")
        }
    }
}
