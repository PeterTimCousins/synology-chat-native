import Foundation

/// The app's own log, for finding out afterwards why something went wrong.
/// It holds what kind of request was made, how it ended and how long it took. It must never hold a message, a name,
/// a file name, a number of a conversation, an address or any part of a session. So nothing may be written that
/// came from the server or from a person: only `StaticString`s, codes and what `reason(_:)` lets through.
final class ChatLog: @unchecked Sendable {
    /// Nothing is written until the real app starts it. Tests and made-up windows leave no log.
    static var shared: ChatLog? {
        get { sharedLock.lock(); defer { sharedLock.unlock() }; return started }
        set { sharedLock.lock(); defer { sharedLock.unlock() }; started = newValue }
    }
    private static let sharedLock = NSLock()
    private static var started: ChatLog?

    static let slowAnswer: TimeInterval = 5
    let file: URL
    private let earlier: URL
    private let limit: Int
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.costwisegroup.synology-chat-native.log", qos: .utility)
    private var handle: FileHandle?
    private var size = 0
    private var last = ""
    private var repeats = 0
    private let stamp: DateFormatter

    init(folder: URL, limit: Int = 1_000_000, now: @escaping () -> Date = Date.init) {
        file = folder.appendingPathComponent("Chat Native.log")
        earlier = folder.appendingPathComponent("Chat Native earlier.log")
        self.limit = limit
        self.now = now
        stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    }

    static func start(folder: URL, version: String) {
        let log = ChatLog(folder: folder)
        shared = log
        let system = ProcessInfo.processInfo.operatingSystemVersion
        log.queue.async {
            if let end = log.lastLine(), !end.hasSuffix(Self.quitLine) { log.append("The app did not quit normally last time") }
            log.append("Started version \(version) on macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
        }
    }
    static func folder(product: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true).appendingPathComponent(product, isDirectory: true)
    }
    private static let quitLine = "Quit"
    static func quit() { shared?.write(quitLine); shared?.finish() }

    // MARK: What may be written

    static func note(_ event: StaticString) { shared?.write(event.description) }
    static func session(_ event: StaticString) { shared?.write("Session \(event)") }
    static func note(_ event: StaticString, _ error: Error) { shared?.write("\(event): \(reason(error))") }
    static func note(_ event: StaticString, code: Int) { shared?.write("\(event) \(code)") }

    /// A change was sent, and the app cannot tell whether it was made. This is what a person sees as "could not be confirmed".
    static func unconfirmed(_ error: Error, _ action: StaticString = #function) {
        shared?.write("NOT CONFIRMED \(action): \(reason(error))")
    }
    /// One finished request. Reads are only mentioned when they fail or are slow.
    static func answer(_ request: URLRequest, error: Error? = nil, after seconds: TimeInterval) {
        guard let log = shared else { return }
        if let error {
            guard !isCancellation(error) else { return }
            log.write("\(name(of: request)) FAILED: \(reason(error))", after: seconds)
        } else if changesSomething(request) { log.write("\(name(of: request)) ok", after: seconds) }
        else if seconds >= slowAnswer { log.write("\(name(of: request)) slow", after: seconds) }
    }

    /// For example `Channel.close`. A name that does not look like one of Synology's is left out.
    static func name(of request: URLRequest) -> String {
        let api = request.url?.lastPathComponent ?? ""
        guard api.hasPrefix("SYNO."), api.count < 80, api.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_") }) else { return "Request" }
        let short = api.hasPrefix("SYNO.Chat.") ? String(api.dropFirst(10)) : String(api.dropFirst(5))
        return method(of: request).map { short + "." + $0 } ?? short
    }
    private static func method(of request: URLRequest) -> String? {
        guard let body = request.httpBody, body.count < 1_000_000,
              request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("application/x-www-form-urlencoded") == true else { return nil }
        // The values are percent-encoded, so this cannot be found inside one.
        let mark = Data("method=".utf8)
        let start: Data.Index
        if body.starts(with: mark) { start = body.startIndex + mark.count }
        else if let found = body.range(of: Data("&".utf8) + mark) { start = found.upperBound }
        else { return nil }
        let value = String(decoding: body[start...].prefix { $0 != UInt8(ascii: "&") }.prefix(41), as: UTF8.self)
        return isPlainName(value) ? value : nil
    }
    private static let reads = ["get", "list", "search", "query", "check", "thumbnail"]
    private static let otherReads: Set<String> = ["acl", "og", "icon", "ntp", "thread_list"]
    static func changesSomething(_ request: URLRequest) -> Bool {
        guard let method = method(of: request) else { return false }
        // "view" marks a conversation as read. It is sent all the time.
        return method != "view" && !otherReads.contains(method) && !reads.contains(where: method.hasPrefix)
    }
    private static func isPlainName(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 40 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
    private static func isCancellation(_ error: Error) -> Bool { error is CancellationError || (error as? URLError)?.code == .cancelled }

    static func reason(_ error: Error) -> String {
        switch error {
        case _ where isCancellation(error): return "stopped by the app"
        case let error as ChatAPIError:
            switch error {
            case .server(let code): return "the server refused with code \(code)"
            case .http(let code): return "HTTP status \(code)"
            case .package(_, let code): return "another package refused with code \(code)"
            case .connection: return "no answer"
            case .invalidResponse: return "an answer that the app does not understand"
            case .unsupportedAPI: return "the server does not offer this"
            case .chatNotInstalled: return "Synology Chat is not installed"
            case .packageMissing: return "a package is not installed"
            case .invalidServer: return "the address is not valid"
            }
        case let error as ChatSignInError:
            if case .rejected(let code) = error { return "sign-in refused with code \(code)" }
            return "sign-in \(String(describing: error).prefix { $0.isLetter })"
        case let error as ChatTransferError: return error.fixedText ?? "a text with details, left out here"
        case let error as URLError: return "network error \(error.code.rawValue)"
        case let error as DecodingError: return "an answer that the app does not understand, " + place(error)
        default:
            // The number and the kind say enough. The description could name a file or an address.
            let type = String(describing: Swift.type(of: error))
            if type.hasPrefix("NS") || type.hasPrefix("__") {
                let plain = error as NSError
                return "\(plain.domain.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") } ? plain.domain : "error") \(plain.code)"
            }
            return type
        }
    }
    /// Which field was missing or different, without its value.
    private static func place(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context, _ key: CodingKey? = nil) -> String {
            let keys = context.codingPath + (key.map { [$0] } ?? [])
            return keys.map { $0.intValue != nil ? "[]" : isPlainName($0.stringValue) && $0.stringValue.contains { $0.isLowercase } ? $0.stringValue : "?" }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context): return "missing " + path(context, key)
        case .typeMismatch(_, let context): return "different type at " + path(context)
        case .valueNotFound(_, let context): return "empty at " + path(context)
        case .dataCorrupted(let context): return "unreadable at " + path(context)
        @unknown default: return "unknown"
        }
    }

    // MARK: Writing

    private func write(_ text: String, after seconds: TimeInterval? = nil) {
        let time = now()
        queue.async { [self] in
            // A server that is away for a night must not fill the log with the same line.
            if text == last { repeats += 1; return }
            endRepeats(at: time)
            last = text
            append(seconds.map { "\(text) (\(Int(($0 * 1000).rounded())) ms)" } ?? text, at: time)
        }
    }
    private func endRepeats(at time: Date) {
        if repeats > 0 { append("The line above, \(repeats) more time\(repeats == 1 ? "" : "s")", at: time) }
        repeats = 0; last = ""
    }
    /// Everything so far is in the file when this returns.
    func finish() { queue.sync { endRepeats(at: now()); try? handle?.close(); handle = nil } }

    private func append(_ line: String, at time: Date? = nil) {
        let data = Data((stamp.string(from: time ?? now()) + "  " + line + "\n").utf8)
        if handle != nil, size + data.count > limit {
            try? handle?.close(); handle = nil
            try? FileManager.default.removeItem(at: earlier)
            try? FileManager.default.moveItem(at: file, to: earlier)
        }
        if handle == nil { open() }
        // Without a log the app works as before.
        guard let handle, (try? handle.write(contentsOf: data)) != nil else { return }
        size += data.count
    }
    private func open() {
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !files.fileExists(atPath: file.path) { files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        handle = try? FileHandle(forWritingTo: file)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }
    private func lastLine() -> String? {
        guard let reader = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? reader.close() }
        let end = (try? reader.seekToEnd()) ?? 0
        try? reader.seek(toOffset: end > 400 ? end - 400 : 0)
        guard let data = try? reader.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init)
    }
}
