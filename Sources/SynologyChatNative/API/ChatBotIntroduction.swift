import Foundation

/// The part of a chatbot's public record that is meant for the people talking to it.
/// Malformed optional text must never hide the bot itself.
struct ChatBotIntroduction: Decodable {
    let welcome_note: String?
    let purpose: String?

    enum CodingKeys: String, CodingKey { case welcome_note, purpose }
    init(from decoder: Decoder) throws {
        welcome_note = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .welcome_note)
        purpose = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .purpose)
    }

    var purposeText: String? {
        guard let purpose = purpose?.trimmingCharacters(in: .whitespacesAndNewlines), !purpose.isEmpty else { return nil }
        return purpose
    }

    var note: String? {
        guard let note = welcome_note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { return nil }
        return note
    }
}
