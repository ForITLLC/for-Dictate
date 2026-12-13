import Foundation

struct Fixture: Decodable {
    let id, kind, spoken, reference, alias: String
}

let snapshot = try JSONDecoder().decode(SupportDictionaryPublication.self, from: Data(contentsOf: URL(fileURLWithPath: "snapshot.json")))
let rows = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: URL(fileURLWithPath: "cases.json")))
let source = CompanyVocabularyProjection(publication: snapshot, validUntil: .distantFuture)
let catalog = try SharedVocabularyCatalog(revision: 1, terms: [])
func resolver(protected values: [String]) -> CompanySpellingRules {
    SharedVocabularyResolver.resolve(catalog: catalog, preferences: .init(), personalWords: [],
                                     company: source, replacementLiterals: values).companyRules(at: Date())
}
let effective = resolver(protected: [])
var result: [String: Bool] = [:]
for row in rows {
    if row.kind == "alias-positive" {
        result[row.id] = effective.correct(row.spoken) == row.reference
        result[row.id + "-protected"] = resolver(protected: [row.alias]).correct(row.spoken) == row.spoken
    } else {
        result[row.id] = effective.correct(row.spoken) == row.reference
    }
}
let encoded = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
print(String(decoding: encoded, as: UTF8.self))
