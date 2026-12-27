import Foundation

/// How every "find" field in the app compares a name with what was typed.
extension String {
    /// Most names have none, and a large directory is searched on every key.
    var withoutAccents: String { utf8.allSatisfy { $0 < 0x80 } ? self : folding(options: .diacriticInsensitive, locale: nil) }

    /// "jose" finds "José Núñez", and "cafe" finds "Café".
    func matchesName(_ query: String) -> Bool {
        range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
    }
}
