import SwiftUI

@MainActor
struct CompanyDictionaryView: View {
    @ObservedObject var dictionary: SupportCompanyDictionary
    @State private var search = ""

    private var matches: [CompanyDictionarySnapshot.Term] {
        (dictionary.snapshot?.terms ?? []).filter { term in
            search.isEmpty || ([term.canonicalSpelling, term.meaning] + term.spokenForms)
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }.sorted {
            let order = $0.canonicalSpelling.localizedStandardCompare($1.canonicalSpelling)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var body: some View {
        Form {
            Section {
                Text("Dictate uses company spellings for transcription and includes them as context when AI enhancement is enabled.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                syncStatus
                    .accessibilityIdentifier("dictate.companyDictionary.status")
            }

            if let snapshot = dictionary.snapshot {
                Section {
                    if snapshot.terms.isEmpty {
                        Text("There are no company terms yet.")
                            .accessibilityIdentifier("dictate.companyDictionary.empty")
                    } else {
                        TextField("Search names, aliases and meanings", text: $search)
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
                                if !term.spokenForms.isEmpty {
                                    Text("Also spoken as: \(term.spokenForms.joined(separator: ", "))")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                if !term.meaning.isEmpty { Text(term.meaning).foregroundStyle(.secondary) }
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

    @ViewBuilder
    private var syncStatus: some View {
        switch dictionary.state {
        case .loading:
            HStack { ProgressView().controlSize(.small); Text("Checking ForIT Support for company terms…") }
        case .unavailable:
            Label("Company terms are unavailable. Dictate will check ForIT Support again automatically.", systemImage: "icloud.slash")
        case .offline:
            Label("Using the saved company terms. They may be out of date until ForIT Support is available.", systemImage: "icloud.slash")
        case .ready:
            Label("Synced with ForIT Support", systemImage: "checkmark.icloud")
        }
    }
}
