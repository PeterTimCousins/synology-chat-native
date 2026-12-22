import Foundation

/// Search's vendor matcher scores ordered UTF-16 subsequences, not substrings.
/// Larger negative scores rank first; zero means no match and empty query is -1.
/// Iterate UTF-16 after lowercasing to preserve the browser's index arithmetic.
struct ChatSearchMatch {
    private static let caseLocale = Locale(identifier:"en_US_POSIX")
    private let query: [UInt16]
    private let caseSensitive: Bool

    // JavaScript applies contextual lowercase mappings, including Greek final sigma.
    static func lowercase(_ text: String) -> String {
        text.lowercased(with: caseLocale)
    }

    init(query: String, caseSensitive: Bool = false) {
        self.query = Array((caseSensitive ? query : Self.lowercase(query)).utf16)
        self.caseSensitive = caseSensitive
    }

    func score(_ text: String) -> Double {
        guard !text.isEmpty else { return 0 }
        guard !query.isEmpty else { return -1 }
        let text = (caseSensitive ? text : Self.lowercase(text)).utf16
        var matched = 0,last = 0,cost = 1.0
        for (offset,unit) in text.enumerated() {
            if unit == query[matched] {
                if matched == 0 { cost -= 1.0 / Double(offset+2) }
                else { cost += Double(offset-last) }
                last = offset;matched += 1
                if matched == query.count { return -cost }
            }
        }
        return 0
    }

    static func score(_ text: String, query: String, caseSensitive: Bool = false) -> Double {
        Self(query: query, caseSensitive: caseSensitive).score(text)
    }

    /// Input order breaks score ties so each picker can supply its own secondary ordering.
    static func ranked(_ choices: [String], query: String) -> [String] {
        guard !query.isEmpty else { return choices.filter { !$0.isEmpty } }
        let matcher = Self(query: query)
        let matches = choices.compactMap { value -> (value: String, score: Double)? in
            let score = matcher.score(value)
            return score == 0 ? nil : (value, score)
        }
        return matches.sorted { $0.score > $1.score }.map(\.value)
    }
}
