import AppKit

/// Copied text shows people's names. Beside it, for this app only, goes the text with the exact people, so that
/// cutting and pasting "@Alex" cannot turn into someone else of that name.
struct NativeDraftPasteboard: Codable {
    static let type = NSPasteboard.PasteboardType("org.synologychatnative.draft-text")
    let source: String
    let names: [String: String]

    /// Nil when the text names nobody.
    init?(source: String, names: [Int64: String]) {
        var found: [String: String] = [:]
        ChatMentions.forEachPerson(in: source) { id, _ in found[String(id)] = names[id] }
        guard !found.isEmpty else { return nil }
        self.source = source; self.names = found
    }

    static func write(_ source: String, names: [Int64: String], to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        guard pasteboard.setString(ChatMentions.named(source, names: names), forType: .string) else { return false }
        if let copy = Self(source: source, names: names) { copy.write(to: pasteboard) }
        return true
    }
    @discardableResult func write(to pasteboard: NSPasteboard) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        return pasteboard.setData(data, forType: Self.type)
    }

    /// The numbers mean other people on another server. They are used only while every name still agrees.
    static func read(from pasteboard: NSPasteboard, names: [Int64: String]) -> String? {
        guard let data = pasteboard.data(forType: type), let copy = try? JSONDecoder().decode(Self.self, from: data),
              copy.names.allSatisfy({ id, name in Int64(id).flatMap { names[$0] } == name }) else { return nil }
        return copy.source
    }
}

extension ChatMentions {
    static func forEachPerson(in text: String, _ body: (Int64, NSRange) -> Void) {
        guard text.contains("@u:") else { return }
        for range in ChatComposerFormatContext.parse(text).people {
            if let id = Int64((text as NSString).substring(with: range).dropFirst(3)) { body(id, range) }
        }
    }

    /// The text with "@Alex" for "@u:12", wherever it leaves the message that would show the name itself.
    /// Everything else stays as it was written, including a number nobody is known by.
    static func named(_ text: String, names: [Int64: String]) -> String {
        naming(text, names: names).text
    }
    /// Also moves a selection along.
    static func naming(_ text: String, names: [Int64: String], selection: NSRange = NSRange(location: 0, length: 0)) -> (text: String, selection: NSRange) {
        var edits: [(NSRange, String)] = []
        forEachPerson(in: text) { id, range in
            if let name = names[id], !name.isEmpty { edits.append((range, "@" + name)) }
        }
        guard !edits.isEmpty else { return (text, selection) }
        func moved(_ position: Int) -> Int {
            edits.reduce(position) { result, edit in
                let (range, name) = edit
                if range.location >= position { return result }
                let change = name.utf16.count - range.length
                return NSMaxRange(range) <= position ? result + change : result + (NSMaxRange(range) - position) + change
            }
        }
        let result = NSMutableString(string: text)
        for (range, name) in edits.sorted(by: { $0.0.location > $1.0.location }) { result.replaceCharacters(in: range, with: name) }
        let start = moved(selection.location)
        return (result as String, NSRange(location: start, length: max(0, moved(NSMaxRange(selection)) - start)))
    }
}
