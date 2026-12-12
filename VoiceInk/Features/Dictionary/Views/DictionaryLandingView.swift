import SwiftUI

enum DictionaryLandingSection: Hashable, CaseIterable {
    case company, spellings, replacements

    static let initial = Self.company

    var title: LocalizedStringKey {
        switch self {
        case .company: "Company terms"
        case .spellings: "Personal vocabulary"
        case .replacements: "Replacements"
        }
    }
}

struct DictionaryLandingView<Company: View, Personal: View, Replacements: View>: View {
    @Binding var selection: DictionaryLandingSection
    @ViewBuilder let company: () -> Company
    @ViewBuilder let personal: () -> Personal
    @ViewBuilder let replacements: () -> Replacements

    var body: some View {
        VStack(spacing: 0) {
            Picker("Dictionary section", selection: $selection) {
                ForEach(DictionaryLandingSection.allCases, id: \.self) { section in
                    Text(section.title).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("dictate.dictionary.section")
            .padding(.horizontal)
            .padding(.bottom, 8)

            switch selection {
            case .company: company()
            case .spellings: personal()
            case .replacements: replacements()
            }
        }
    }
}
