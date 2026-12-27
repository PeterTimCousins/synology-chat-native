import PDFKit
import SwiftUI

/// Search one page at a time so a new query or a closed preview can cancel a long search.
@MainActor enum NativePDFFind {
    struct Match {
        let page: Int
        let range: NSRange
        let selection: PDFSelection
    }

    struct Query {
        // Single ASCII spaces are already in search form.
        private static let layoutSpacing = try! NSRegularExpression(pattern: #"\s{2,}|[^\S ]"#)
        private let term: String
        private let isPhrase: Bool

        init(_ query: String) {
            let full = NSRange(query.startIndex..., in: query)
            isPhrase = query.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
                && query.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil
            term = isPhrase ? Self.layoutSpacing.stringByReplacingMatches(in: query, range: full, withTemplate: " ") : query
        }

        func range(in page: String, within range: NSRange, backwards: Bool) -> NSRange {
            let text = page as NSString
            let options: NSString.CompareOptions = backwards ? [.caseInsensitive, .backwards] : .caseInsensitive
            guard isPhrase else { return text.range(of: term, options: options, range: range) }

            // PDFKit exposes line endings and spacing from the page layout. Keep
            // original UTF-16 boundaries so PDFSelection highlights the printed words.
            var normalized = "", cursor = range.location
            var collapsed: [(end: Int, extra: Int)] = []
            var extra = 0
            Self.layoutSpacing.enumerateMatches(in: page, range: range) { match, _, _ in
                guard let gap = match?.range else { return }
                normalized += text.substring(with: NSRange(location: cursor, length: gap.location - cursor))
                normalized += " "
                cursor = NSMaxRange(gap)
                if gap.length > 1 {
                    extra += gap.length - 1
                    collapsed.append((cursor - range.location - extra, extra))
                }
            }
            guard cursor != range.location else { return text.range(of: term, options: options, range: range) }
            normalized += text.substring(with: NSRange(location: cursor, length: NSMaxRange(range) - cursor))
            let hit = (normalized as NSString).range(of: term, options: options)
            guard hit.location != NSNotFound else { return hit }
            func original(_ offset: Int) -> Int {
                range.location + offset + (collapsed.last(where: { $0.end <= offset })?.extra ?? 0)
            }
            let start = original(hit.location)
            return NSRange(location: start, length: original(NSMaxRange(hit)) - start)
        }
    }

    static func next(in document: PDFDocument, query: String, page: Int, after match: Match?,
                     backwards: Bool) async throws -> Match? {
        guard !document.isLocked, !query.isEmpty, document.pageCount > 0 else { return nil }
        let search = Query(query)
        let count = document.pageCount
        let first = min(max(match?.page ?? page, 0), count - 1)
        // Revisit the starting page after wrapping if a previous match split it.
        for step in 0..<(count + (match == nil ? 0 : 1)) {
            await Task.yield()
            try Task.checkCancellation()
            let index = (first + (backwards ? -step : step) + count) % count
            guard let pdfPage = document.page(at: index), let string = pdfPage.string else { continue }
            let text = string as NSString
            var range = NSRange(location: 0, length: text.length)
            if let match, step == 0 {
                let end = min(NSMaxRange(match.range), text.length)
                range = backwards ? NSRange(location: 0, length: min(match.range.location, text.length))
                    : NSRange(location: end, length: text.length - end)
            }
            let found = search.range(in: string, within: range, backwards: backwards)
            if found.location != NSNotFound, let selection = pdfPage.selection(for: found) {
                return Match(page: index, range: found, selection: selection)
            }
        }
        return nil
    }
}

struct NativeSearchablePDF: View {
    // The attachment preview owns the PDF. SwiftUI may keep an old reader value after dismissal.
    weak var document: PDFDocument?
    let command: NativePDFCommand
    @Binding var page: Int
    let findRequest: Int
    var initialPage = 1
    /// Tells the preview around it that Escape closes the search first.
    var searching: Binding<Bool>? = nil
    let openLink: (URL) -> Void

    @State private var showingFind = false
    @State private var query = ""
    @State private var match: NativePDFFind.Match?
    @State private var missed = false
    @State private var search: Task<Void, Never>?
    @State private var queuedDirections: [Bool] = []
    @FocusState private var fieldFocused: Bool

    private var pageNavigationID: UUID? {
        guard let document, command.targetDocument === document else { return nil }
        switch command.action {
        case .goToPage, .stepPage: return command.id
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if showingFind {
                HStack(spacing: 8) {
                    TextField("Find in PDF", text: Binding(get: { query }, set: { newQuery in
                        guard query != newQuery else { return }
                        resetSearch()
                        query = newQuery
                    }))
                        .textFieldStyle(.nativeDialog).focused($fieldFocused)
                        .onSubmit { find(backwards: false) }
                        .onExitCommand { closeFind() }
                    if missed { Text("No matches").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                    Button { find(backwards: true) } label: { Image(systemName: "chevron.up") }
                        .accessibilityLabel("Previous match").keyboardShortcut("g", modifiers: [.command, .shift]).disabled(query.isEmpty)
                    Button { find(backwards: false) } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Next match").keyboardShortcut("g", modifiers: .command).disabled(query.isEmpty)
                    Button("Done") { closeFind() }.keyboardShortcut(searching == nil ? nil : .cancelAction)
                }.padding(.horizontal, 16).padding(.vertical, 8)
                Divider()
            }
            NativePDFDocumentView(document: document, command: command, page: $page,
                                  initialPage: initialPage, findSelection: match?.selection,
                                  showingFind: showingFind, openLink: openLink)
        }
        .onChange(of: findRequest) { _ in
            showingFind = true
            fieldFocused = true
        }
        .onChange(of: pageNavigationID) { navigation in
            if navigation != nil { resetSearch() }
        }
        .onChange(of: page) { visiblePage in
            // PDFKit handles keyboard paging and scrolling directly. A search
            // may still be scanning when the reader moves to another page.
            if search != nil, match?.page != visiblePage - 1 { resetSearch() }
        }
        .onChange(of: showingFind) { searching?.wrappedValue = $0 }
        .onDisappear { resetSearch(); searching?.wrappedValue = false }
    }

    private func find(backwards: Bool) {
        guard !query.isEmpty, let document else { return }
        if search != nil {
            queuedDirections.append(backwards)
            return
        }
        let term = query, start = page - 1
        let startingMatch = match?.page == start ? match : nil
        search = Task { @MainActor in
            var previous = startingMatch
            var direction = backwards
            defer {
                if !Task.isCancelled {
                    queuedDirections.removeAll()
                    search = nil
                }
            }
            do {
                while true {
                    let result = try await NativePDFFind.next(in: document, query: term, page: start,
                                                              after: previous, backwards: direction)
                    try Task.checkCancellation()
                    match = result
                    missed = result == nil
                    if let result { page = result.page + 1 }
                    guard let result, !queuedDirections.isEmpty else { break }
                    previous = result
                    direction = queuedDirections.removeFirst()
                }
            } catch { return }
        }
    }

    private func resetSearch() {
        search?.cancel()
        search = nil
        queuedDirections.removeAll()
        match = nil
        missed = false
    }

    private func closeFind() {
        resetSearch()
        showingFind = false
        fieldFocused = false
    }
}
