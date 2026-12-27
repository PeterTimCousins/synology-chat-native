import Foundation

struct ChatPollChoice:Decodable,Identifiable,Equatable {
    let id:String
    let text:String
    let count:Int
    let voters:[Int64]?
    init(id:String,text:String,count:Int = 0,voters:[Int64]? = nil) { self.id = id;self.text = text;self.count = count;self.voters = voters }
}
struct ChatPollResult: Identifiable {
    let choice: ChatPollChoice
    let rank: Int?
    var id: String { choice.id }
}
struct ChatPollOptions:Decodable,Equatable {
    var multiple:Bool
    var anonymous:Bool
    var add_option:Bool
    var expire_at:Double
}
struct ChatPoll:Decodable,Equatable {
    let state:String
    let options:ChatPollOptions
    let choices:[ChatPollChoice]
    var totalSelections:Int { choices.reduce(0) { $0 + $1.count } }
    var totalLabel:String { "\(totalSelections) " + (options.multiple ? (totalSelections == 1 ? "selection" : "selections") : (totalSelections == 1 ? "vote" : "votes")) }
    func isOpen(at now:Date = Date())->Bool { state == "open" && (options.expire_at == 0 || options.expire_at > now.timeIntervalSince1970*1000) }
    func selected(by user:Int64)->[String] { choices.filter { $0.voters?.contains(user) == true }.map(\.id) }
    func results(at now: Date) -> [ChatPollResult] {
        if isOpen(at: now) { return choices.map { ChatPollResult(choice: $0, rank: nil) } }
        let sorted = choices.sorted { $0.count > $1.count }
        var previousCount: Int?
        var rank = 0
        return sorted.enumerated().map { index, choice in
            if previousCount != choice.count {
                rank = index + 1
                previousCount = choice.count
            }
            return ChatPollResult(choice: choice, rank: rank)
        }
    }
    func replacingChoices(_ choices:[ChatPollChoice]) throws -> ChatPoll {
        guard choices.count <= 10000,Set(choices.map(\.id)).count == choices.count,
              choices.allSatisfy({ !$0.id.isEmpty && $0.id.utf16.count <= 256 && $0.count >= 0 && $0.count <= 1_000_000 && ($0.voters ?? []).allSatisfy { $0 > 0 } }) else { throw ChatAPIError.invalidResponse }
        return ChatPoll(state:state,options:options,choices:choices)
    }
}
extension ChatPoll {
    private enum CodingKeys: String, CodingKey { case state, options, choices }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        state = try fields.decode(String.self, forKey: .state)
        if state == "delete" {
            choices = []
            options = ChatPollOptions(multiple: false, anonymous: false, add_option: false, expire_at: 0)
        } else {
            choices = try fields.decode([ChatPollChoice].self, forKey: .choices)
            options = try fields.decode(ChatPollOptions.self, forKey: .options)
        }
    }
}

extension ChatPost {
    var isDeletedPoll: Bool { type == "vote" && props?.vote?.state == "delete" }
}

struct ChatPollDetails { let post:ChatPost;let poll:ChatPoll }
struct ChatPollDraftChoice:Identifiable,Equatable {
    let id = UUID()
    var serverID:String?
    var text:String
}
struct ChatPollDraft:Equatable {
    var question = ""
    var choices = [ChatPollDraftChoice(text:""),ChatPollDraftChoice(text:"")]
    var multiple = false
    var anonymous = false
    var allowAdd = false
    var expires = false
    var expiry = ChatScheduleDraft.defaultDate()
    var closingDelay: ChatScheduleDelay?
    init() { }
    init(details:ChatPollDetails) {
        question = details.post.message;choices = details.poll.choices.map { .init(serverID:$0.id,text:$0.text) }
        multiple = details.poll.options.multiple;anonymous = details.poll.options.anonymous;allowAdd = details.poll.options.add_option
        expires = details.poll.options.expire_at > 0
        expiry = expires ? Date(timeIntervalSince1970:details.poll.options.expire_at/1000) : ChatScheduleDraft.defaultDate()
    }
    func validated(at now:Date = Date()) throws -> ChatPollDraft {
        var value = self
        // A question is one line. Text pasted from elsewhere can hold several.
        value.question = question.split(whereSeparator:\.isNewline).map { $0.trimmingCharacters(in:.whitespaces) }.filter { !$0.isEmpty }.joined(separator:" ")
        value.choices = choices.map { .init(serverID:$0.serverID,text:$0.text.trimmingCharacters(in:.whitespacesAndNewlines)) }.filter { !$0.text.isEmpty }
        guard !value.question.isEmpty,value.question.utf16.count <= 120 else { throw ChatPollError("Enter a question of up to 120 characters.") }
        guard value.choices.count >= 2,value.choices.allSatisfy({ $0.text.utf16.count <= 120 }) else { throw ChatPollError("Add at least two options, each up to 120 characters.") }
        guard Set(value.choices.map(\.text)).count == value.choices.count else { throw ChatPollError("Each option must be different.") }
        if expires, let closingDelay { value.expiry = closingDelay.date(from: now) }
        value.closingDelay = nil
        guard !expires || (value.expiry.timeIntervalSince1970.isFinite && value.options.expire_at > now.timeIntervalSince1970 * 1000 && value.expiry < Date.distantFuture) else { throw ChatPollError("Choose a future closing time.") }
        return value
    }
    var options:ChatPollOptions { .init(multiple:multiple,anonymous:anonymous,add_option:allowAdd,expire_at:expires ? (expiry.timeIntervalSince1970*1000).rounded(.down) : 0) }
}
enum ChatPollError: LocalizedError, Equatable {
    case unavailable
    case invalid(String)
    init(_ message: String) { self = .invalid(message) }
    var message: String {
        switch self {
        case .unavailable: return NativeLocalizedStrings.text("This poll is no longer available.")
        case .invalid(let message): return message
        }
    }
    var errorDescription:String? { message }
}
enum ChatPollAction { case vote([String]),addOption(String),close,edit(ChatPollDraft) }
