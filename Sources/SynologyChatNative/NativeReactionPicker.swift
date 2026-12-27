import SwiftUI

/// Headers and emoji rows share one scroll document. Recent emoji can also occur
/// in their catalogue section, so a scroll target includes the section ID.
struct NativeEmojiGrid {
    static let rowHeight: CGFloat = 40
    struct RowID: Hashable {
        let section: String
        let start: Int
        static func header(_ section: String) -> Self { Self(section: section, start: -1) }
    }
    struct Row: Identifiable {
        let id: RowID
        let top: CGFloat
        let items: ArraySlice<ChatReactionKind>
        var height: CGFloat { NativeEmojiGrid.rowHeight }
    }
    struct Choice: Equatable {
        let row: RowID
        let emoji: ChatReactionKind
    }

    private static let columns = 8
    private static let catalogue = (0...5).map { tone in
        Dictionary(grouping: ChatReactionKind.matching(query: "", category: nil, skinTone: tone), by: \.category)
    }
    let rows: [Row]
    let total: Int
    let searching: Bool

    init(query: String, recent: [ChatReactionKind], tones: [ChatEmojiToneSection: Int]) {
        searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var result: [Row] = [], count = 0, top: CGFloat = 0
        func append(_ section: String, _ items: [ChatReactionKind], header: Bool) {
            guard !items.isEmpty else { return }
            if header {
                let row = Row(id: .header(section), top: top, items: [])
                result.append(row)
                top += row.height
            }
            for start in stride(from: 0, to: items.count, by: Self.columns) {
                let row = Row(id: RowID(section: section, start: start), top: top,
                              items: items[start..<min(start + Self.columns, items.count)])
                result.append(row)
                top += row.height
            }
            count += items.count
        }
        if searching {
            append("search", ChatReactionKind.matching(query: query, category: nil, skinTone: 0), header: false)
        } else {
            append("recent", recent, header: true)
            for category in ChatReactionKind.categories {
                let tone = ChatEmojiToneSection(rawValue: category).flatMap { tones[$0] } ?? 0
                let catalogue = Self.catalogue[(0...5).contains(tone) ? tone : 0]
                append(category, catalogue[category] ?? [], header: true)
            }
        }
        rows = result
        total = count
    }

    struct Viewport: Equatable {
        let leading: RowID
        let visibleTops: ClosedRange<CGFloat>
    }
    func viewport(offset: CGFloat, height: CGFloat) -> Viewport? {
        guard !rows.isEmpty, height > 0, offset.isFinite else { return nil }
        func row(at y: CGFloat) -> Row {
            let bounded = min(rows[rows.count-1].top, max(0, y))
            return rows[Int(floor(bounded / Self.rowHeight))]
        }
        let first = row(at: offset)
        let last = row(at: offset + height - 0.01)
        return Viewport(leading: first.id, visibleTops: first.top...max(first.top,last.top))
    }

    func choice(for command: NativeEmojiPickerNavigation.Command, selected: Choice?, leading: RowID?) -> Choice? {
        guard let first = rows.firstIndex(where: { !$0.items.isEmpty }) else { return nil }
        guard let selected, let index = rows.firstIndex(where: { $0.id == selected.row }),
              let item = rows[index].items.firstIndex(of: selected.emoji) else {
            let start = leading.flatMap { id in rows.firstIndex { $0.id == id } } ?? first
            if command == .up, let last = rows.last(where: { $0.id.section == rows[start].id.section }),
               let emoji = last.items.last { return Choice(row: last.id, emoji: emoji) }
            guard let row = rows[start...].first(where: { !$0.items.isEmpty }), let emoji = row.items.first else { return nil }
            return Choice(row: row.id, emoji: emoji)
        }
        let row = rows[index], column = item - row.items.startIndex
        switch command {
        case .left where column > 0: return Choice(row: row.id, emoji: row.items[item-1])
        case .right where item+1 < row.items.endIndex: return Choice(row: row.id, emoji: row.items[item+1])
        case .up, .left:
            guard let previous = rows[..<index].last(where: { !$0.items.isEmpty }) else {
                return Choice(row: row.id, emoji: row.items[row.items.startIndex])
            }
            let target = command == .left ? previous.items.count-1 : min(column, previous.items.count-1)
            return Choice(row: previous.id, emoji: previous.items[previous.items.startIndex+target])
        case .down, .right:
            guard let next = rows[(index+1)...].first(where: { !$0.items.isEmpty }) else {
                return Choice(row: row.id, emoji: row.items[row.items.endIndex-1])
            }
            let target = command == .right ? 0 : min(column, next.items.count-1)
            return Choice(row: next.id, emoji: next.items[next.items.startIndex+target])
        default: return selected
        }
    }
}

private struct EmojiViewportPreference: PreferenceKey {
    static let defaultValue: NativeEmojiGrid.Viewport? = nil
    static func reduce(value: inout NativeEmojiGrid.Viewport?, nextValue: () -> NativeEmojiGrid.Viewport?) {
        if let next = nextValue() { value = next }
    }
}

struct NativeReactionPicker: View {
    var title = "Add a reaction"
    @ObservedObject var preferences: ChatEmojiPreferences
    let choose: (ChatReactionKind) -> Void
    @State private var query = ""
    @State private var category = "people"
    @State private var searchFocused = true
    @State private var selected: NativeEmojiGrid.Choice?
    @State private var browseLeading: NativeEmojiGrid.RowID?
    @State private var searchLeading: NativeEmojiGrid.RowID?
    /// Recent emoji keep their places after the first choice, so the next click or Return finds what was there.
    @State private var steadyRecent: [ChatReactionKind]?
    private var recent: [ChatReactionKind] { steadyRecent ?? preferences.recent }
    @Environment(\.dismiss) private var dismiss
    private func pick(_ kind: ChatReactionKind) {
        if steadyRecent == nil { steadyRecent = preferences.recent }
        choose(kind)
    }

    var body: some View {
        let browse = NativeEmojiGrid(query: "", recent: recent, tones: preferences.skinTones)
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let grid = searching ? NativeEmojiGrid(query: query, recent: [], tones: preferences.skinTones) : browse
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.nativeHeading)
                NativeEmojiPickerSearchField(text: Binding(get: { query }, set: { value in
                    guard query != value else { return }
                    selected = nil
                    searchLeading = nil
                    query = value
                }), focused: $searchFocused,
                    label: title == "Add a reaction" ? "Search reactions" : "Search emoji") { command in
                        if command == .cancel { dismiss(); return true }
                        if (command == .left || command == .right) && selected == nil { return false }
                        // AppKit can deliver Return before SwiftUI renders the edited query.
                        let current = NativeEmojiGrid(query: query, recent: recent, tones: preferences.skinTones)
                        if let choice = current.choice(for: command, selected: selected, leading: current.searching ? searchLeading : browseLeading) {
                            if command == .submit { pick(choice.emoji) }
                            else { selected = choice; proxy.scrollTo(choice.row); NativeAnnouncement.post(choice.emoji.displayName) }
                        }
                        return true
                    }.frame(height: 24)
                Picker("Category", selection: Binding(get: { category }, set: { value in
                    category = value
                    selected = nil
                    let heading = NativeEmojiGrid.RowID.header(value)
                    browseLeading = heading
                    proxy.scrollTo(heading, anchor: .top)
                })) {
                    if !recent.isEmpty { Text("Recent").tag("recent") }
                    ForEach(ChatReactionKind.categories, id: \.self) { Text($0.capitalized).tag($0) }
                }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading).disabled(grid.searching)
                ZStack {
                    emojiList(browse).opacity(searching ? 0 : 1)
                        .accessibilityHidden(searching).allowsHitTesting(!searching)
                    if searching { emojiList(grid) }
                }.frame(height: 250)
                if grid.total > 0 {
                    Text(selected?.emoji.displayName ?? "\(grid.total) emoji · ↓ to browse, Return to choose")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1)
                }
                if preferences.recentSyncing { ProgressView("Syncing recent emoji…").controlSize(.small) }
                else if let notice = preferences.recentSyncNotice {
                    Text(notice).font(.nativeDetail).foregroundColor(NativeChatColors.warning)
                    Button("Refresh recent emoji") { preferences.refreshRecents?() }.font(.nativeDetail)
                }
            }.onChange(of: query) { _ in
                if grid.searching, let row = selected?.row ?? grid.rows.first?.id {
                    proxy.scrollTo(row, anchor: .top)
                }
            }
            .onChange(of: preferences.skinTones) { _ in selected = nil }
            .onChange(of: preferences.recent) { _ in if steadyRecent == nil { selected = nil } }
        }.padding(16).frame(width: 348).background(NativeChatColors.surface)
            .foregroundColor(NativeChatColors.text).nativeChatAppearance()
            .onAppear { searchFocused = true }
            .onExitCommand { dismiss() }
    }

    private func emojiList(_ grid: NativeEmojiGrid) -> some View {
        let space = grid.searching ? "emojiSearch" : "emojiBrowse"
        return ScrollView {
            if grid.rows.isEmpty {
                Text("No emoji match “\(query)”").foregroundColor(NativeChatColors.muted)
                    .frame(maxWidth: .infinity, minHeight: 100)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(grid.rows) { row in
                        if row.items.isEmpty {
                            HStack {
                                Text(row.id.section.capitalized).font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                                if let section = ChatEmojiToneSection(rawValue: row.id.section) {
                                    Spacer()
                                    tonePicker(for: section)
                                }
                            }.frame(height: row.height)
                        } else {
                            HStack(spacing: 4) {
                                ForEach(row.items) { kind in emojiButton(kind, row: row.id) }
                            }.frame(height: row.height)
                        }
                    }
                }.background(GeometryReader { geometry in
                    Color.clear.preference(key: EmojiViewportPreference.self, value:
                        grid.viewport(offset: -geometry.frame(in: .named(space)).minY, height: 250))
                })
            }
        }.coordinateSpace(name: space)
            .onPreferenceChange(EmojiViewportPreference.self) { viewport in
                guard let viewport else { return }
                if grid.searching { searchLeading = viewport.leading }
                else { browseLeading = viewport.leading; category = viewport.leading.section }
                if let selected, let row = grid.rows.first(where: { $0.id == selected.row }),
                   !viewport.visibleTops.contains(row.top) { self.selected = nil }
            }
    }

    private func tonePicker(for section: ChatEmojiToneSection) -> some View {
        let scope = preferences.scope
        let label = NativeLocalizedStrings.text(section == .people ? "People skin tone" : "Activity skin tone")
        return Picker(label, selection: Binding(get: { preferences.skinTone(for: section) }, set: { value in
            guard preferences.scope == scope else { return }
            preferences.setSkinTone(value, for: section)
        })) {
            Text("Default tone").tag(0)
            ForEach(1...5, id: \.self) { value in
                Text(["", "🏻 Light", "🏼 Medium light", "🏽 Medium", "🏾 Medium dark", "🏿 Dark"][value]).tag(value)
            }
        }.labelsHidden().frame(width: 145)
    }

    private func emojiButton(_ kind: ChatReactionKind, row: NativeEmojiGrid.RowID) -> some View {
        let highlighted = selected?.row == row && selected?.emoji == kind
        return Button { pick(kind) } label: {
            Text(kind.emoji).font(.system(size: 24)).frame(width: 36, height: 36)
                .background(highlighted ? NativeChatColors.accent.opacity(0.2) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
        }.buttonStyle(.plain).help(kind.displayName + " (:" + kind.rawValue + ":)")
            .accessibilityLabel(kind.displayName).accessibilityAddTraits(highlighted ? [.isSelected] : [])
    }
}

/// Wraps reactions and shortcode suggestions at their natural widths.
struct NativeReactionFlow: Layout {
    var spacing: CGFloat = 6
    private func positions(_ subviews: Subviews, width: CGFloat) -> ([CGRect], CGSize) {
        var frames: [CGRect] = []; var x: CGFloat = 0; var y: CGFloat = 0; var rowHeight: CGFloat = 0
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size)); x += size.width + spacing; rowHeight = max(rowHeight, size.height)
        }
        return (frames, CGSize(width: width, height: y + rowHeight))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        positions(subviews, width: proposal.width ?? 320).1
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = positions(subviews, width: bounds.width).0
        for (index, view) in subviews.enumerated() {
            let frame = frames[index].offsetBy(dx: bounds.minX, dy: bounds.minY)
            view.place(at: frame.origin, proposal: ProposedViewSize(frame.size))
        }
    }
}
