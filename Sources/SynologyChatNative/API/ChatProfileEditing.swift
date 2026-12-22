import Foundation

struct ChatProfileEditingPolicy:Decodable {
    let readonly_profile:[String]
    func allows(_ field:String)->Bool { !readonly_profile.contains(field) }
}
struct ChatProfileEditSnapshot {
    let userID:Int64
    let nickname:String
    let description:String
    let policy:ChatProfileEditingPolicy
    let accountGeneration:Int
    var avatarVersion:Int64? = nil
    var email = ""
    func text(_ field:String)->String {
        switch field { case "nickname":return nickname;case "email":return email;default:return description }
    }
}
struct ChatProfileTextDraft {
    var nickname:String
    var description:String
    var email:String
    init(_ snapshot:ChatProfileEditSnapshot) { nickname = snapshot.nickname;description = snapshot.description;email = snapshot.email }
    func patch(from original:ChatProfileEditSnapshot) throws -> [String:ChatParameter] {
        let name = nickname.trimmingCharacters(in:.whitespacesAndNewlines),desc = description.trimmingCharacters(in:.whitespacesAndNewlines)
        if nickname != original.nickname {
            guard nickname.utf16.count <= 255 else {throw ChatTransferError(interfaceKey:"Display names can contain up to 255 characters.")}
            guard !nickname.unicodeScalars.contains(where:{$0.value < 32 || $0.value == 127}) else {throw ChatTransferError(interfaceKey:"Display names cannot contain tabs, line breaks or control characters.")}
        }
        if description != original.description {
            guard description.utf16.count <= 256 else {throw ChatTransferError(interfaceKey:"Descriptions can contain up to 256 characters.")}
        }
        var patch:[String:ChatParameter] = [:]
        if name != original.nickname {
            guard original.policy.allows("nickname") else { throw ChatTransferError(interfaceKey:"Your administrator manages your display name.") }
            patch["nickname"] = .string(name)
        }
        if desc != original.description {
            guard original.policy.allows("description") else { throw ChatTransferError(interfaceKey:"Your administrator manages your description.") }
            patch["description"] = .string(desc)
        }
        let address = email.trimmingCharacters(in:.whitespacesAndNewlines)
        // An address saved elsewhere is checked only once it is edited here.
        if address != original.email.trimmingCharacters(in:.whitespacesAndNewlines) {
            guard original.policy.allows("email") else { throw ChatTransferError(interfaceKey:"Your administrator manages your email address.") }
            guard address.isEmpty || Self.looksLikeEmail(address) else { throw ChatTransferError(interfaceKey:"Enter an email address, such as name@example.com.") }
            patch["email"] = .string(address)
        }
        return patch
    }
    private static func looksLikeEmail(_ value:String)->Bool {
        let parts = value.split(separator:"@",omittingEmptySubsequences:false)
        return value.utf8.count <= 254 && parts.count == 2 && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.contains("..") }
            && parts[1].contains(".") && value.rangeOfCharacter(from:CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(.init(charactersIn:"<>,;\"\\"))) == nil
    }
}
struct ChatProfileEditFailure:LocalizedError {
    let uncertain:Bool
    let message:String
    var errorDescription:String? { message }
}

struct ChatProfilePhotoSnapshot {
    let profile:ChatProfileEditSnapshot
    let image:Data?
}
