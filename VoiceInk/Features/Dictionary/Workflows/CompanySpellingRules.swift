import Foundation

/// An in-memory lookup for one authenticated, bounded company publication.
struct CompanySpellingRules: Equatable, Sendable {
    private var forms: [String: String] = [:]
    private var contextualForms: Set<String> = []
    private var productNames: Set<String> = []
    private var protectedForms: Set<String> = []
    private var protectedWholeForms: Set<String> = []
    private var qualifiedAliasSpellings: Set<String> = []
    private var longest = 0

    mutating func protect(_ value: String, includingOverlaps: Bool = true) {
        let tokens = Self.tokens(value.trimmingCharacters(in: Self.punctuation))
        guard !tokens.isEmpty else { return }
        let key = tokens.joined(separator: " ")
        if includingOverlaps {
            protectedForms.insert(key)
        } else {
            protectedWholeForms.insert(key)
        }
        longest = max(longest, tokens.count)
    }

    /// Ordinary single words stay literal. A published multiword name or a qualified
    /// alias still needs positive naming evidence in the transcript.
    mutating func registerOrdinary(canonical: String, spelling: String, aliases: [String],
                                   observed: Set<String> = [], isProduct: Bool = false) {
        let name = Self.tokens(canonical)
        guard !name.isEmpty else {
            for alias in aliases { protect(alias, includingOverlaps: false) }
            return
        }
        if name.count > 1 || isProduct {
            register(form: canonical, spelling: spelling, allowsContext: name.count > 1, isProductName: isProduct)
        } else {
            protect(canonical, includingOverlaps: false)
        }
        for alias in aliases {
            let words = Self.tokens(alias)
            guard words != name else { continue }
            let joinedName = name.count > 1 && words == [name.joined()]
            let allowsContext = words.count > 1 || joinedName
            if allowsContext || observed.contains(alias) {
                register(form: alias, spelling: spelling, allowsContext: allowsContext, isObserved: observed.contains(alias))
                let parts = alias.split(whereSeparator: { $0.isWhitespace })
                if parts.filter({ $0.first?.isUppercase == true }).count >= 2 {
                    qualifiedAliasSpellings.insert(alias)
                }
            } else {
                protect(alias, includingOverlaps: false)
            }
        }
    }

    static func hasDistinctiveSpelling(_ value: String) -> Bool {
        let letters = Array(value)
        return letters.contains(where: { $0.isNumber }) ||
            zip(letters, letters.dropFirst()).contains(where: { $0.0.isLowercase && $0.1.isUppercase }) ||
            (letters.count >= 2 && letters.allSatisfy { $0.isUppercase })
    }

    mutating func register(form: String, spelling: String, allowsContext: Bool = true,
                           isObserved: Bool = false, isProductName: Bool = false) {
        let tokens = Self.tokens(form)
        guard !tokens.isEmpty else { return }
        let key = tokens.joined(separator: " ")
        if let previous = forms[key], previous != spelling { protectedWholeForms.insert(key) }
        forms[key] = spelling
        if allowsContext { contextualForms.insert(key) }
        if isObserved { qualifiedAliasSpellings.insert(form) }
        if isProductName { productNames.insert(key) }
        longest = max(longest, tokens.count)
    }

    private static func tokens(_ value: String) -> [String] {
        let tokens = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !tokens.isEmpty, tokens.allSatisfy({ token in
            token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" || $0 == "-" }
        }) else { return [] }
        return tokens.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }

    /// Identical spellings, initials spoken one letter at a time and a supplied name context
    /// are positive evidence. Bare ordinary phrases and homophones retain the speaker's words.
    private static func supportsChange(_ range: NSRange, words: [String], source: NSString,
                                       context: String) -> Bool {
        let raw = source.substring(with: range)
        if words.count > 1 && words.allSatisfy({ $0.count == 1 }) { return true }
        if raw.contains(where: { $0.isUppercase }) && range.location > 0 {
            let parts = raw.split(whereSeparator: { $0.isWhitespace })
            if parts.contains(where: { $0.dropFirst().contains(where: { $0.isUppercase }) }) { return true }
            // Two capitalized components inside a sentence provide proper-name evidence.
            if parts.filter({ $0.first?.isUppercase == true }).count >= 2 { return true }
        }
        return context == "named" || context == "called"
    }

    private static let lexemes = try! NSRegularExpression(pattern: #"[^\s]+"#)
    private static let punctuation = CharacterSet(charactersIn: ".,!?;:\"“”‘’()[]")
    private struct Token {
        var range: NSRange
        var word: String
    }

    private func areAdjacent(_ left: Token, _ right: Token, source: NSString) -> Bool {
        let end = NSMaxRange(left.range)
        let gap = source.substring(with: NSRange(location: end, length: right.range.location - end))
        return !gap.isEmpty && gap.allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// Apply the longest authorized whole form once, preserving source punctuation.
    func correct(_ input: String) -> String {
        guard !forms.isEmpty, !input.isEmpty else { return input }
        let source = input as NSString
        let tokens: [Token] = Self.lexemes.matches(in: input, range: NSRange(location: 0, length: source.length)).map {
            let raw = source.substring(with: $0.range)
            let stripped = raw.trimmingCharacters(in: Self.punctuation)
            let prefix = (raw as NSString).range(of: stripped)
            let key = Self.tokens(stripped)
            guard prefix.location != NSNotFound, key.count == 1 else { return Token(range: $0.range, word: "") }
            return Token(range: NSRange(location: $0.range.location + prefix.location, length: prefix.length), word: key[0])
        }
        // Personal choices reserve every token. An ordinary or conflicting company
        // form reserves its interior boundaries, so only a complete enclosing form may win.
        var reserved = IndexSet()
        var interiorBoundaries = IndexSet()
        for start in tokens.indices where !tokens[start].word.isEmpty {
            var probe = ""
            for end in start..<min(tokens.count, start + longest) {
                let word = tokens[end].word
                guard !word.isEmpty else { break }
                if end > start {
                    guard areAdjacent(tokens[end - 1], tokens[end], source: source) else { break }
                    probe += " "
                }
                probe += word
                if protectedForms.contains(probe) { reserved.insert(integersIn: start...end) }
                if start < end && protectedWholeForms.contains(probe) {
                    interiorBoundaries.insert(integersIn: (start + 1)...end)
                }
            }
        }
        var result = ""
        var copied = 0
        var index = 0
        var namedProductEnd: Int?
        while index < tokens.count {
            guard !tokens[index].word.isEmpty, !interiorBoundaries.contains(index) else { index += 1; continue }
            // A directly introduced product list may continue through an adjacent "and".
            // Punctuation, an unrelated word or a protected member breaks the chain.
            let before = index > 0 && areAdjacent(tokens[index - 1], tokens[index], source: source)
                ? tokens[index - 1].word : ""
            let joinedBefore = index >= 2 && areAdjacent(tokens[index - 2], tokens[index - 1], source: source)
            let startsProductList = joinedBefore && (before == "named" || before == "called") &&
                ["app", "apps", "application", "applications"].contains(tokens[index - 2].word)
            let inProductList = startsProductList || (joinedBefore && before == "and" && namedProductEnd == index - 1)
            var words: [String] = []
            var match: (end: Int, range: NSRange, value: String?, namedProduct: Bool)?
            for last in index..<min(tokens.count, index + longest) {
                let token = tokens[last]
                guard !token.word.isEmpty, !reserved.contains(last) else { break }
                if last > index, !areAdjacent(tokens[last - 1], token, source: source) { break }
                words.append(token.word)
                if interiorBoundaries.contains(last + 1) { continue }
                let key = words.joined(separator: " ")
                let range = NSUnionRange(tokens[index].range, token.range)
                let literal = source.substring(with: range)
                // A user spelling, an ambiguity, or an ordinary unanchored occurrence remains literal.
                if protectedWholeForms.contains(key) {
                    match = (last + 1, range, nil, false)
                } else if let spelling = forms[key] {
                    let distinctiveCase = !literal.contains(where: { $0.isWhitespace })
                        && literal.lowercased() == spelling.lowercased() && Self.hasDistinctiveSpelling(spelling)
                        && !spelling.allSatisfy(\.isUppercase)
                    let ambiguousAcronym = spelling.allSatisfy(\.isUppercase)
                        && literal.lowercased() == spelling.lowercased()
                    let namedProduct = inProductList && productNames.contains(key)
                    let contextual = contextualForms.contains(key) &&
                        (distinctiveCase || (!ambiguousAcronym &&
                         Self.supportsChange(range, words: words, source: source, context: before)))
                    let replace = namedProduct || literal == spelling || contextual ||
                        (!ambiguousAcronym && qualifiedAliasSpellings.contains(literal))
                    match = (last + 1, range, replace ? spelling : nil, namedProduct)
                }
            }
            guard let match else { index += 1; continue }
            let preceding = NSRange(location: copied, length: match.range.location - copied)
            if preceding.length > 0 { result += source.substring(with: preceding) }
            let literal = source.substring(with: match.range)
            result += match.value ?? literal
            copied = NSMaxRange(match.range)
            namedProductEnd = match.namedProduct ? match.end : nil
            index = match.end
        }
        if copied == 0 { return input }
        if copied < source.length { result += source.substring(from: copied) }
        return result
    }
}
