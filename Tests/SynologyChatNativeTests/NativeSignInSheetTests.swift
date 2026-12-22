#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

private final class DelayedLoginProtocol: URLProtocol {
    static let receivedLogin = Notification.Name("NativeSignInSheetTests.receivedLogin")
    static let releaseLogin = Notification.Name("NativeSignInSheetTests.releaseLogin")

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, ["signin.test", "code.signin.test", "denied.signin.test"].contains(url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body: String
        if url.lastPathComponent == "SYNO.API.Info" {
            body = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"#
        } else {
            let code = submittedCode()
            if url.host == "denied.signin.test" {
                body = code == nil ? #"{"success":false,"error":{"code":403}}"# : #"{"success":false,"error":{"code":105}}"#
            } else if url.host == "code.signin.test", code != "246810" {
                body = code == nil ? #"{"success":false,"error":{"code":403}}"# : #"{"success":false,"error":{"code":404}}"#
            } else {
                // The test chooses exactly when the pending success may arrive.
                let gate = DispatchSemaphore(value: 0)
                let observer = NotificationCenter.default.addObserver(forName: Self.releaseLogin, object: nil, queue: nil) { _ in gate.signal() }
                defer { NotificationCenter.default.removeObserver(observer) }
                NotificationCenter.default.post(name: Self.receivedLogin, object: nil)
                guard gate.wait(timeout: .now() + 5) == .success else {
                    client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                    return
                }
                body = #"{"success":true,"data":{"sid":"fixture-session","synotoken":"fixture-token"}}"#
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func submittedCode() -> String? {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: body, as: UTF8.self)
        return form.queryItems?.first { $0.name == "otp_code" }?.value
    }
}

private struct SignInSheetHost: View {
    static let dismissForm = Notification.Name("NativeSignInSheetTests.dismissForm")
    static let openForm = Notification.Name("NativeSignInSheetTests.openForm")
    let authentication: ChatAuthentication
    var defaults: UserDefaults?
    let onSignIn: (ChatAccount, String?) async -> Void
    @State private var presented: NativeSignInPresentation?
    private func open() { presented = NativeSignInPresentation(fixtureAuthentication: authentication, fixtureDefaults: defaults) }
    var body: some View {
        Color.clear.onAppear { open() }
            .onReceive(NotificationCenter.default.publisher(for: Self.dismissForm)) { _ in presented = nil }
            .onReceive(NotificationCenter.default.publisher(for: Self.openForm)) { _ in open() }
            .nativeSignInSheet($presented, onSignIn: onSignIn)
            .environment(\.accessibilityEnabled, true)
    }
}

@MainActor final class NativeSignInSheetTests: XCTestCase {
    private func exerciseForm(server: String?, defaults: UserDefaults? = nil, onSignIn: @escaping (ChatAccount, String?) async -> Void,
                              check: (NSWindow, NSView) async throws -> Void) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DelayedLoginProtocol.self]
        let authentication = ChatAuthentication(network: URLSession(configuration: configuration))
        let parent = NSHostingView(rootView: SignInSheetHost(authentication: authentication, defaults: defaults, onSignIn: onSignIn))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 480, height: 620),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = parent
        window.orderBack(nil)
        defer { window.close() }

        for _ in 0..<100 where window.attachedSheet == nil {
            parent.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.alphaValue = 0
        let host = try XCTUnwrap(sheet.contentView)
        if let server {
            try await enter(server, into: "HTTPS address or QuickConnect ID", in: host)
            try await enter("fixture-user", into: "Username", in: host)
        }
        try await enter("fixture-password", into: "Password", in: host)
        try await check(sheet, host)
        for _ in 0..<100 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(window.attachedSheet)
    }

    private func field(_ placeholder: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
        return view.subviews.lazy.compactMap { self.field(placeholder, in: $0) }.first
    }

    private func enter(_ value: String, into placeholder: String, in host: NSView) async throws {
        host.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(field(placeholder, in: host))
        let window = try XCTUnwrap(host.window)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(value, replacementRange: editor.selectedRange())
        await Task.yield()
    }

    private func press(_ character: String, code: UInt16, in window: NSWindow) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                  context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
    }

    private func releaseLogin() {
        NotificationCenter.default.post(name: DelayedLoginProtocol.releaseLogin, object: nil)
    }

    func testQuitDuringAuthenticationDiscardsTheLateSignIn() async throws {
        let login = expectation(forNotification: DelayedLoginProtocol.receivedLogin, object: nil)
        let lateConnection = expectation(description: "Dismissed form must discard the account")
        lateConnection.isInverted = true
        try await exerciseForm(server: "https://signin.test", onSignIn: { _, _ in lateConnection.fulfill() }) { window, _ in
            try press("\r", code: 36, in: window)
            await fulfillment(of: [login], timeout: 3)
            NotificationCenter.default.post(name: NativeApplicationQuit.confirmedNotification, object: nil)
            releaseLogin()
            await fulfillment(of: [lateConnection], timeout: 0.5)
        }
    }

    private func submitVerification(in window: NSWindow, host: NSView, retryRejectedCode: Bool = false) async throws {
        try press("\r", code: 36, in: window)
        for _ in 0..<100 where field("Verification code", in: host) == nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        if retryRejectedCode {
            try await enter("000000", into: "Verification code", in: host)
            try press("\r", code: 36, in: window)
            for _ in 0..<100 where field("Verification code", in: host)?.stringValue != "" {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(field("Verification code", in: host)?.stringValue, "")
        }
        try await enter("246810", into: "Verification code", in: host)
        try press("\r", code: 36, in: window)
    }

    func testServerPermissionDenialRetiresCodeFieldOnAttachedSheet() async throws {
        try await exerciseForm(server: "https://denied.signin.test", onSignIn: { _, _ in XCTFail() }) { window, host in
            try await submitVerification(in: window, host: host)
            for _ in 0..<100 where field("Verification code", in: host) != nil {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(field("Verification code", in: host))
            XCTAssertEqual(field("Username", in: host)?.stringValue, "fixture-user")
            XCTAssertNotNil(window.sheetParent)
            try press("\u{1b}", code: 53, in: window)
        }
    }

    func testCorrectingTheFormKeepsThePasswordAndDropsAPendingCode() async throws {
        try await exerciseForm(server: "https://code.signin.test", onSignIn: { _, _ in XCTFail("Editing must not sign in") }) { window, host in
            func settle() async throws { for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) } }
            try press("\r", code: 36, in: window)
            for _ in 0..<100 where field("Verification code", in: host) == nil { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNotNil(field("Verification code", in: host))
            try await enter("https://signin.test", into: "HTTPS address or QuickConnect ID", in: host); try await settle()
            XCTAssertNil(field("Verification code", in: host), "A code belongs to the account it was asked for")
            XCTAssertEqual(field("Password", in: host)?.stringValue, "fixture-password")
            try await enter("another-user", into: "Username", in: host); try await settle()
            XCTAssertEqual(field("Password", in: host)?.stringValue, "fixture-password")
            var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>(), guest: AnyObject?
            while guest == nil, let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityRole?() == .checkBox, [item.accessibilityLabel?(), item.accessibilityTitle?()].contains("Sign in as a guest") { guest = item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            _ = try XCTUnwrap(guest).accessibilityPerformPress?(); try await settle()
            XCTAssertNotNil(field("Guest email or username", in: host)); XCTAssertEqual(field("Password", in: host)?.stringValue, "fixture-password")
            try press("\u{1b}", code: 53, in: window)
        }
    }

    func testEscapeDuringVerificationDiscardsTheLateSignIn() async throws {
        let login = expectation(forNotification: DelayedLoginProtocol.receivedLogin, object: nil)
        let lateConnection = expectation(description: "Cancelled verification must discard the account")
        lateConnection.isInverted = true
        try await exerciseForm(server: "https://code.signin.test", onSignIn: { _, _ in lateConnection.fulfill() }) { window, host in
            try await submitVerification(in: window, host: host)
            await fulfillment(of: [login], timeout: 3)
            try press("\u{1b}", code: 53, in: window)
            releaseLogin()
            await fulfillment(of: [lateConnection], timeout: 0.5)
        }
    }

    func testReplacingSheetWhileAuthenticatingDiscardsTheLateSignIn() async throws {
        let login = expectation(forNotification: DelayedLoginProtocol.receivedLogin, object: nil)
        let lateConnection = expectation(description: "A removed form must discard the account")
        lateConnection.isInverted = true
        try await exerciseForm(server: "https://signin.test", onSignIn: { _, _ in lateConnection.fulfill() }) { sheet, _ in
            try press("\r", code: 36, in: sheet)
            await fulfillment(of: [login], timeout: 3)
            let parent = try XCTUnwrap(sheet.sheetParent)
            NotificationCenter.default.post(name: SignInSheetHost.dismissForm, object: nil)
            for _ in 0..<100 where sheet.sheetParent != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(sheet.sheetParent)
            NotificationCenter.default.post(name: SignInSheetHost.openForm, object: nil)
            for _ in 0..<100 where parent.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
            let replacement = try XCTUnwrap(parent.attachedSheet)
            releaseLogin()
            await fulfillment(of: [lateConnection], timeout: 0.5)
            XCTAssertTrue(parent.attachedSheet === replacement)
            try press("\u{1b}", code: 53, in: replacement)
        }
    }

    func testRememberedFormNeedsOnlyThePasswordAndIsSavedAfterSuccess() async throws {
        let suite = temporaryPreferences("synthetic.sign-in-sheet.")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let form = NativeSignInForm(address: "https://code.signin.test", username: "fixture-user", asGuest: false)
        form.save(to: defaults)
        let login = expectation(forNotification: DelayedLoginProtocol.receivedLogin, object: nil)
        let handoff = expectation(description: "Signed in from the remembered form")
        try await exerciseForm(server: nil, defaults: defaults, onSignIn: { account, _ in
            XCTAssertEqual(account.username, "fixture-user"); handoff.fulfill()
            NotificationCenter.default.post(name: SignInSheetHost.dismissForm, object: nil)
        }) { window, host in
            XCTAssertEqual(field("HTTPS address or QuickConnect ID", in: host)?.stringValue, form.address)
            XCTAssertEqual(field("Username", in: host)?.stringValue, form.username)
            defaults.removeObject(forKey: NativeSignInForm.defaultsKey)
            try await submitVerification(in: window, host: host)
            await fulfillment(of: [login], timeout: 3)
            XCTAssertNil(NativeSignInForm.load(from: defaults), "Only a successful sign-in is remembered")
            releaseLogin()
            await fulfillment(of: [handoff], timeout: 2)
        }
        XCTAssertEqual(NativeSignInForm.load(from: defaults), form)
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { "\($0)".contains("fixture-password") })
    }

    func testSuccessfulVerificationHandoffSurvivesSheetRetirement() async throws {
        let login = expectation(forNotification: DelayedLoginProtocol.receivedLogin, object: nil)
        let handoff = expectation(description: "Account connection survives form dismissal")
        try await exerciseForm(server: "https://code.signin.test", onSignIn: { account, _ in
            XCTAssertEqual(account.username, "fixture-user")
            XCTAssertEqual(account.sessionStorage, .memory)
            NotificationCenter.default.post(name: NativeApplicationQuit.confirmedNotification, object: nil)
            await Task.yield()
            XCTAssertFalse(Task.isCancelled)
            handoff.fulfill()
        }) { window, host in
            try await submitVerification(in: window, host: host, retryRejectedCode: true)
            await fulfillment(of: [login], timeout: 3)
            releaseLogin()
            await fulfillment(of: [handoff], timeout: 2)
        }
    }
}
#endif
