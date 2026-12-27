import SwiftUI

extension ChatArchiveCollection {
    /// Adds typed operators to what this tab already asks for, without dropping either.
    func parameters(adding filters:ChatSearchFilters) throws -> [String:ChatParameter] {
        guard filters.channelIDs.isEmpty else { throw ChatAPIError.invalidResponse }
        // One message has one type, so asking for a second type would widen the Files tab.
        if self == .files,filters.content == .vote || filters.contents.contains(.vote) {
            throw ChatTransferError(interfaceKey:"The Files tab shows files only. Choose Messages to search for polls.")
        }
        var result = parameters
        for (key,value) in try filters.parameters() {
            guard case .array(let added) = value,case .array(let base)? = result[key] else { result[key] = value;continue }
            func text(_ item:ChatParameter)->String? { if case .string(let text) = item { return text };return nil }
            let known = Set(base.compactMap(text))
            result[key] = .array(base + added.filter { text($0).map { !known.contains($0) } ?? true })
        }
        return result
    }
}

extension ChatSearchQuery {
    static func archive(_ text:String,users:[ChatSearchEntity]) throws -> Self {
        let parsed = try parse(text,users:users,channels:[],allowsConversations:false)
        guard parsed.keyword.utf16.count <= 1000 else { throw ChatTransferError(interfaceKey:"Choose a readable archive period and a search of up to 1,000 characters.") }
        return parsed
    }
    static func archiveSuggestions(token:String,users:[ChatSearchEntity]) -> [Suggestion] {
        suggestions(token:token,users:users,channels:[]).filter { $0.id != "in:" }
    }
}

/// The same operators, suggestions and keys as message search, without conversations.
struct NativeArchiveSearchField:View {
    @ObservedObject var model:NativeChatPreviewModel
    @Binding var query:String
    let submit:()->Void
    let cancel:()->Void
    /// Tells the window that Escape belongs to the field and its suggestions.
    var focusChanged:(Bool)->Void = { _ in }
    @State private var selection = NSRange(location:0,length:0)
    @State private var focused = false
    @State private var highlighted:ChatSearchQuery.Suggestion?
    @State private var dismissed:ChatSearchCompletion.Trigger?
    var users:[ChatSearchEntity] {
        model.directory.map { user in .init(id:user.user_id,label:model.names[user.user_id] ?? user.username ?? "User",aliases:[user.username,user.nickname].compactMap { $0 }.filter { !$0.isEmpty },canMention:user.type == "human") }
    }
    private var rawTrigger:ChatSearchCompletion.Trigger? { ChatSearchCompletion.trigger(text:query,selection:selection) }
    private var trigger:ChatSearchCompletion.Trigger? {
        guard let value = rawTrigger,value != dismissed,!value.prefix.isEmpty || focused else { return nil };return value
    }
    private var suggestions:[ChatSearchQuery.Suggestion] { trigger.map { ChatSearchQuery.archiveSuggestions(token:$0.prefix,users:users) } ?? [] }

    var body:some View {
        let options = suggestions
        VStack(alignment:.leading,spacing:8) {
            HStack {
                NativeSearchTextField(text:Binding(get:{ query },set:{ if !query.utf8.elementsEqual($0.utf8) { query = $0;highlighted = nil;dismissed = nil } }),
                    selection:Binding(get:{ selection },set:{ if selection != $0 { selection = $0;highlighted = nil } }),
                    focused:$focused,placeholder:"Search message text",label:"Search archived message text",command:key).frame(height:26)
                Button("Search") { run() }
            }
            if !options.isEmpty,let shown = trigger {
                NativeSearchSuggestions(suggestions:options,selected:highlighted.flatMap { options.firstIndex(of:$0) }) { choose($0,at:shown) }
            }
            Text("Use from:, has:, filetype:, before:, after:, @person or #tag.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
        }
        .onChange(of:focused) { if $0 { dismissed = nil };focusChanged($0) }
        .onChange(of:rawTrigger) { if $0 != dismissed { dismissed = nil } }
    }
    private func run() { dismissed = rawTrigger;highlighted = nil;submit() }
    private func choose(_ suggestion:ChatSearchQuery.Suggestion,at shown:ChatSearchCompletion.Trigger) {
        guard let edit = ChatSearchCompletion.applying(suggestion,trigger:shown,text:query,selection:selection) else { return }
        query = edit.text;selection = edit.selection;highlighted = nil;dismissed = nil;focused = true
    }
    private func key(_ command:NativeSearchFieldCommand)->Bool {
        let options = suggestions,current = highlighted.flatMap { options.firstIndex(of:$0) }
        switch command {
        case .submit:
            if let current,let trigger { choose(options[current],at:trigger) } else { run() }
            return true
        case .cancel:
            if options.isEmpty { cancel() } else { dismissed = rawTrigger;highlighted = nil }
            return true
        case .previous,.next,.previousPage,.nextPage,.tab,.backtab:
            guard !options.isEmpty else { return false }
            let offset:Int
            switch command {
            case .previousPage:offset = -10
            case .nextPage:offset = 10
            case .previous:offset = -1
            case .backtab:offset = current == nil ? 1 : -1
            default:offset = 1
            }
            let rows:[Int?] = options.indices.flatMap { options[$0].hasMoreInGroup ? [$0,nil] : [$0] }
            highlighted = ChatSuggestionNavigation.selection(in:rows,from:current,moving:offset).map { options[$0] }
            return true
        }
    }
}
