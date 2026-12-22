import Foundation
import Combine

@MainActor final class NativePrivateSignIn: ObservableObject {
    enum Failure: Equatable {
        case missing, unsafe, invalid, changed, credentials, permission, otpRequired, otpInvalid, connection, account(Int)
        var message: String {
            switch self {
            case .missing: return "The private local sign-in file is not ready. Run the hidden Terminal prompt first."
            case .unsafe: return "The private sign-in file and its folder must belong to you and allow access only to your account."
            case .invalid: return "The local sign-in file is invalid. Run the hidden Terminal prompt again."
            case .changed: return "The local sign-in changed. Start again before entering a verification code."
            case .credentials: return "The local username or password was not accepted. Update it using the hidden Terminal prompt."
            case .permission: return "Synology denied access to the requested operation. Check this account’s permissions on the server."
            case .otpRequired: return "Enter your verification code to finish the local sign-in."
            case .otpInvalid: return "The verification code was not accepted. Enter a current code."
            case .account(let code): return ChatSignInError.rejected(code).errorDescription ?? ""
            case .connection: return "Local sign-in could not connect to Synology Chat. Check the server connection and try again."
            }
        }
    }
    @Published private(set) var working = false
    @Published private(set) var requiresOTP = false
    @Published private(set) var failure: Failure?
    @Published private(set) var warning: String?
    private var challenge: String?
    private var request: UUID?
    private var task: Task<Void, Never>?

    @discardableResult func start(otp: String = "",
        load: @escaping () async throws -> NativePrivateSignInFile.Credentials = { try await NativePrivateSignInFile.read() },
        authenticate: @escaping (NativePrivateSignInFile.Credentials, String) async throws -> NativePrivateSignInSession.Result = { try await NativePrivateSignInSession.signIn($0, otp: $1) },
        onSignIn: @escaping @MainActor (ChatAccount) async -> Void) -> Task<Void, Never>? {
        guard !working else { return nil }
        let token = UUID(), expectedChallenge = challenge
        request = token; working = true; failure = nil; warning = nil
        task = Task { @MainActor [weak self] in
            guard self?.request == token, !Task.isCancelled else { return }
            var fingerprint: String?
            do {
                let credentials = try await load()
                guard let self, self.request == token, !Task.isCancelled else { return }
                fingerprint = credentials.scopeFingerprint
                if let expectedChallenge, expectedChallenge != fingerprint {
                    self.challenge = nil; self.requiresOTP = false; self.finish(token); self.failure = .changed; return
                }
                let result = try await authenticate(credentials, expectedChallenge == nil ? "" : otp)
                guard self.request == token, !Task.isCancelled else { return }
                self.finish(token); self.challenge = nil; self.requiresOTP = false; self.warning = result.warning
                // Sheet disappearance cannot cancel the model's connect handoff.
                await onSignIn(result.account)
            } catch {
                guard let self, self.request == token, !Task.isCancelled else { return }
                self.finish(token)
                switch error {
                case ChatSignInError.otpRequired, ChatSignInError.otpInvalid:
                    self.challenge = fingerprint; self.requiresOTP = fingerprint != nil
                    self.failure = (error as? ChatSignInError).map { if case .otpInvalid = $0 { return .otpInvalid }; return .otpRequired }
                case NativePrivateSignInFile.Failure.missing: self.failure = .missing
                case NativePrivateSignInFile.Failure.unsafe: self.failure = .unsafe
                case NativePrivateSignInFile.Failure.invalid: self.failure = .invalid
                case ChatSignInError.credentials:
                    self.challenge = nil; self.requiresOTP = false; self.failure = .credentials
                case ChatAPIError.server(105), ChatAPIError.http(403), ChatSignInError.rejected(105):
                    self.challenge = nil; self.requiresOTP = false; self.failure = .permission
                case ChatSignInError.rejected(let code) where ChatSignInError.accountReasons[code] != nil:
                    self.challenge = nil; self.requiresOTP = false; self.failure = .account(code)
                default: self.failure = .connection
                }
            }
        }
        return task
    }
    func cancel() {
        request = nil; working = false; challenge = nil; requiresOTP = false
        let old = task; task = nil; old?.cancel()
    }
    private func finish(_ token: UUID) {
        guard request == token else { return }
        request = nil; task = nil; working = false
    }
}
