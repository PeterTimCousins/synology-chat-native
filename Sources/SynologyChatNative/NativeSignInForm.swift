import Foundation

/// What the sign-in form remembers after a successful sign-in. Never the password
/// or a code. The web wrapper's saved address stays separate.
struct NativeSignInForm: Codable, Equatable {
    static let defaultsKey = "nativeSignInForm"
    var address = ""
    var username = ""
    var asGuest = false
    /// The last choice for "Keep me signed in". Forms saved before this existed have none.
    var keepsSignedIn: Bool?
    /// On unless it was switched off, as in other chat apps. Signing in with it off removes an earlier saved sign-in.
    static func keepsSignedIn(_ last: Self?) -> Bool { last?.keepsSignedIn ?? true }

    static func load(from defaults: UserDefaults) -> Self? {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save(to defaults: UserDefaults) {
        var form = self
        // A pasted DSM link can carry a session token after the "?".
        form.address = String(address.prefix { $0 != "?" && $0 != "#" }).trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = try? JSONEncoder().encode(form) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
