#if DEBUG
import Foundation

/// Sends one synthetic text and two small text files, once, to the conversation between Peter's own two accounts.
/// The files go up in the background while My Space is open. A receipt that exists already stops everything.
@MainActor enum ChatOwnSendLiveProbe {
    private static let channel: Int64 = 93, space: Int64 = 10
    private static let reads: Set<String> = ["list", "get", "search", "query", "list_blocked", "acl", "ntp", "enter", "leave", "thread_list"]

    static func run(receipt: URL) async -> Bool {
        guard CommandLine.arguments.contains("--disable-native-read-state"), receipt.isFileURL,
              !FileManager.default.fileExists(atPath: receipt.path) else { print("Needs disabled read receipts and a new receipt path. Nothing sent."); return false }
        var ledger = ChatOwnEditProbeReceipt(file: receipt), stage = "receipt"
        var report: [String: Any] = ["state": "started", "channel_id": 93, "member_ids": [6, 10]]
        let nonce = UUID().uuidString, text = "Native send test \(nonce). Synthetic message."
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-send-\(nonce)", isDirectory: true)
        var model: NativeChatPreviewModel?, texts = 0, refused: [String] = []
        defer { model?.disconnectLive(); try? FileManager.default.removeItem(at: folder) }
        do {
            try ledger.claim(report)
            stage = "remembered preview session"
            let control = try await ChatOwnReadProbe.rememberedPeterClient()
            let account = ChatAccount(session: try await ChatOwnReadProbe.rememberedPeterSession(), username: try ChatLiveTestAccount.username(), importedFromOfficialApp: false)
            stage = "own-account conversation membership"
            _ = try await ChatOwnReadProbe.verifiedPeterPair(control)
            guard try await control.members(channelID: space) == [10] else { throw ChatAPIError.invalidResponse }

            stage = "live connection"
            let current = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
                let api = try ChatAPIClient(session: session)
                api.debugRequestGuard = { request in
                    var form = URLComponents()
                    form.percentEncodedQuery = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    let fields = Dictionary((form.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
                    let method = fields["method"] ?? "", call = (fields["api"] ?? "") + "." + method
                    if call == "SYNO.Chat.Post.create" {
                        let message = (fields["message"]?.data(using: .utf8)).flatMap { try? JSONDecoder().decode(String.self, from: $0) } ?? fields["message"]
                        guard texts == 0, fields["channel_id"] == "93", message == text else { refused.append(call); throw ChatAPIError.unsupportedAPI }
                        texts += 1; return
                    }
                    guard reads.contains(method) else { refused.append(call); throw ChatAPIError.unsupportedAPI }
                }
                return api
            }, downloadPreferences: .init(defaults: nil), emojiPreferences: .init(defaults: nil), draftStore: nil, notificationDefaults: nil)
            model = current
            await current.connect(using: account)
            try await wait("live") { current.liveStatus == .live && current.canInteract && current.channels.contains { $0.id == channel } }
            guard current.userID == 10, !current.notificationsEnabled else { throw ChatAPIError.invalidResponse }
            current.selection = channel; current.loadSelection(returningToLatest: true); await current.historyTask?.value
            guard current.posts.allSatisfy({ $0.channel_id == channel }), current.error == nil else { throw ChatAPIError.invalidResponse }
            let before = Set(try await control.posts(channelID: channel).map(\.id))

            stage = "text message"
            _ = try await ChatOwnReadProbe.verifiedPeterPair(control)
            report["state"] = "sending text"; try ledger.save(report)
            current.draft = text
            await current.send()
            try await wait("text shown") { current.posts.contains { $0.message == text } }
            guard current.draft.isEmpty else { throw ChatAPIError.invalidResponse }

            stage = "background upload"
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var files: [URL] = []
            for name in ["first", "second"] {
                let file = folder.appendingPathComponent("native-send-\(name).txt")
                try Data("Synthetic \(name) file \(nonce)\n".utf8).write(to: file); files.append(file)
            }
            _ = try await ChatOwnReadProbe.verifiedPeterPair(control)
            current.stageAttachments(files)
            guard let batch = current.attachmentBatch, batch.channelID == channel, batch.rootID == nil, batch.items.count == 2 else { throw ChatAPIError.invalidResponse }
            for (index, item) in batch.items.enumerated() { batch.caption(item.id, text: "Native send test \(nonce). File \(index + 1).") }
            report["state"] = "sending files"; try ledger.save(report)
            current.sendAttachmentBatch()
            let queued = current.uploads.isActive(in: channel)
            current.selection = space; current.loadSelection(); await current.historyTask?.value
            try await wait("uploads") { current.uploads.jobs.isEmpty || current.uploads.jobs.contains { $0.state == .stopped } }
            guard current.uploads.jobs.isEmpty, current.selection == space else { throw ChatAPIError.invalidResponse }

            stage = "independent reading"
            let after = try await control.posts(channelID: channel).filter { !before.contains($0.id) && $0.message.contains(nonce) }
            let sent = after.filter { $0.creator_id == 10 }.sorted { $0.id < $1.id }
            guard after.count == 3, sent.count == 3, sent[0].message == text, sent.dropFirst().map(\.message) == ["Native send test \(nonce). File 1.", "Native send test \(nonce). File 2."],
                  sent.dropFirst().map({ $0.file_props?.name }) == ["native-send-first.txt", "native-send-second.txt"] else { throw ChatAPIError.invalidResponse }
            for (post, file) in zip(sent.dropFirst(), files) {
                let original = try Data(contentsOf: file)
                guard try await control.documentPreviewData(postID: post.id, maximumBytes: original.count) == original else { throw ChatAPIError.invalidResponse }
            }
            guard try await !control.posts(channelID: space).contains(where: { $0.message.contains(nonce) }) else { throw ChatAPIError.invalidResponse }
            report["state"] = "verified"; report["post_ids"] = sent.map(\.id); try ledger.save(report)
            print("Text and two files arrived once each, in order, with their captions and exact contents. Files were queued in the background: \(queued). My Space stayed open and received nothing.")
            print("Text requests: \(texts). Other requests refused by the guard: \(Set(refused).sorted()).")
            return texts == 1
        } catch {
            report["stopped_at"] = stage; try? ledger.save(report)
            print("Send check stopped at \(stage). Text requests: \(texts). Refused: \(Set(refused).sorted()). Nothing is repeated.")
            return false
        }
    }

    private static func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        print("Timed out waiting for \(what)."); throw ChatAPIError.connection
    }
}
#endif
