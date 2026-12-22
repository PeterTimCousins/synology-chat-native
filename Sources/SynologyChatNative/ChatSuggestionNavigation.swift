/// A nil row represents a group overflow hint. It counts toward a page but cannot be selected.
enum ChatSuggestionNavigation {
    static func selection<ID: Equatable>(in rows: [ID?], from selected: ID?, moving offset: Int) -> ID? {
        guard !rows.isEmpty else { return nil }
        let index = selected.flatMap { rows.firstIndex(of: $0) } ?? -1
        let last = rows.count - 1
        let target: Int
        if offset > 0 {
            target = index == last ? 0 : min(index + offset, last)
        } else {
            target = index == 0 ? last : max(index + offset, 0)
        }
        if let choice = rows[target] { return choice }
        let adjacent = offset > 0 ? (target + 1) % rows.count : (target + last) % rows.count
        return rows[adjacent]
    }
}
