import Combine
import Foundation
import SwiftUI

/// The last message search of this session, so closing it to read a result does not
/// lose the others. It lives in memory only and never leaves the signed-in account.
@MainActor final class NativeSearchMemory {
    struct State {
        var query = ""
        var allConversations = false
        var filters = ChatSearchFilters()
        var filtersExpanded = false
        var pages = ChatMessageSearchResults()
        var searched = false
        var confirmedBookmarks: [Int64: Bool] = [:]
        var expandedResults: Set<Int64> = []
        var activeQuery: ChatSearchQuery?
        var activeChannelID: Int64?
        var submittedGlobalChannels: [Int64]?
        var topResult: Int64?
        /// The rows are missing or no longer match the server.
        var needsSearch = false
        var keepsRows = false
    }

    private(set) var state: State?
    /// Changes when the search is cleared, so a closing window cannot put it back.
    private(set) var revision = UUID()
    private var changes: AnyCancellable?
    /// Tells an open search window that its rows may no longer exist.
    /// True when most rows are still right, so they can stay on screen until the new answer arrives.
    let becameStale = PassthroughSubject<Bool, Never>()

    func remember(_ state: State, revision: UUID) {
        if revision == self.revision { self.state = state }
    }
    func clear() {
        state = nil
        revision = UUID()
    }
    func markStale(keepingRows: Bool = false) {
        if let known = state, known.searched { state?.keepsRows = keepingRows && (!known.needsSearch || known.keepsRows); state?.needsSearch = true }
        becameStale.send(keepingRows)
    }
    /// A message changed in a conversation that is not open, so its new text is not known here.
    func noteChange(of postID: Int64) {
        guard state?.needsSearch == false, state?.pages.rows.contains(where: { $0.id == postID }) == true else { return }
        state?.needsSearch = true; state?.keepsRows = true
    }

    /// Saved-message changes made while the search is closed belong in its rows too.
    func follow(_ collection: PassthroughSubject<ChatCollectionChange, Never>) {
        changes = collection.sink { [weak self] change in
            if case .updated(let post) = change.state { self?.state?.pages.replace(with: post) }
            guard let self, case .updated(let post) = change.state, let saved = post.is_star,
                  let row = self.state?.pages.rows.first(where: { $0.id == post.id && $0.channel_id == post.channel_id }) else { return }
            let wasSaved = self.state?.confirmedBookmarks[row.id] ?? (row.is_star == true)
            self.state?.confirmedBookmarks[row.id] = saved
            if wasSaved && !saved, let filters = self.state?.activeQuery?.filters,
               filters.attribute == .star || filters.attributes.contains(.star) { self.state?.needsSearch = true }
        }
    }
}

/// Notes which result is at the top without redrawing the list on every scroll step.
final class NativeSearchScrollPosition: @unchecked Sendable {
    static let space = "message-search-results"
    var topResult: Int64?

    struct Rows: PreferenceKey {
        static let defaultValue: [Int64: CGFloat] = [:]
        static func reduce(value: inout [Int64: CGFloat], nextValue: () -> [Int64: CGFloat]) {
            value.merge(nextValue()) { _, new in new }
        }
    }

    func update(_ bottoms: [Int64: CGFloat]) {
        guard !bottoms.isEmpty else { return }
        topResult = bottoms.filter { $0.value > 24 }.min { $0.value < $1.value }?.key
    }
}

extension View {
    func reportsSearchRow(_ id: Int64) -> some View {
        background(GeometryReader { row in
            Color.clear.preference(key: NativeSearchScrollPosition.Rows.self,
                                   value: [id: row.frame(in: .named(NativeSearchScrollPosition.space)).maxY])
        })
    }
}
