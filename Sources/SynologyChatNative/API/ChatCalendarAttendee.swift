import Foundation

/// Calendar v5 participant_obj, documented in the June 2024 API Guide p.71.
/// Recipient details are transient; the delivery journal retains metadata only.
struct ChatCalendarAttendee:Equatable,Identifiable {
    enum Kind:String { case dsm,email }
    let kind:Kind
    let address:String
    let userID:Int64?
    var id:String { kind.rawValue+":"+(kind == .dsm ? String(userID ?? 0) : address) }
    var duplicateKey:String { kind == .dsm ? id : kind.rawValue+":"+address.lowercased() }
    static func dsm(userID:Int64,username:String) throws -> Self {
        let result = Self(kind:.dsm,address:username,userID:userID);try result.validate();return result
    }
    static func email(_ input:String) throws -> Self {
        let text = input.trimmingCharacters(in:.whitespacesAndNewlines)
        let parts = text.split(separator:"@",omittingEmptySubsequences:false)
        guard parts.count == 2 else { throw invalidEmail }
        let result = Self(kind:.email,address:String(parts[0])+"@"+parts[1].lowercased(),userID:nil)
        try result.validate();return result
    }
    static var invalidEmail:ChatCalendarFailure { .init(message:"Enter one email address, such as name@example.com.") }
    func validate() throws {
        guard !address.isEmpty,address == address.trimmingCharacters(in:.whitespacesAndNewlines),
              !address.unicodeScalars.contains(where:{ CharacterSet.controlCharacters.contains($0) }) else { throw ChatAPIError.invalidResponse }
        if kind == .dsm {
            guard let userID,userID > 0,address.utf16.count <= 256 else { throw ChatAPIError.invalidResponse };return
        }
        guard userID == nil,address.utf8.count <= 254 else { throw Self.invalidEmail }
        let parts = address.split(separator:"@",omittingEmptySubsequences:false)
        guard parts.count == 2,!parts[0].isEmpty,parts[0].utf8.count <= 64,!parts[1].isEmpty,
              !parts[0].hasPrefix("."),!parts[0].hasSuffix("."),!parts[0].contains("..") else { throw Self.invalidEmail }
        let local = CharacterSet.alphanumerics.union(.nonBaseCharacters).union(CharacterSet(charactersIn:"!#$%&'*+-/=?^_`{|}~."))
        guard parts[0].unicodeScalars.allSatisfy(local.contains) else { throw Self.invalidEmail }
        let labelCharacters = CharacterSet.alphanumerics.union(.nonBaseCharacters).union(CharacterSet(charactersIn:"-"))
        let labels = parts[1].split(separator:".",omittingEmptySubsequences:false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") && $0.unicodeScalars.allSatisfy(labelCharacters.contains) }) else { throw Self.invalidEmail }
    }
    func parameters() throws -> [String:ChatParameter] {
        try validate()
        return ["type":.string(kind.rawValue),"user_name":.string(address),"status":.string("needs_action"),"role":.string("attendee")]
    }
    static func validate(_ values:[Self]) throws {
        try values.forEach { try $0.validate() }
        guard Set(values.map(\.duplicateKey)).count == values.count else { throw ChatCalendarFailure(message:NativeLocalizedStrings.text("Remove duplicate invitees before creating the event.")) }
    }
    static func eligible(_ user:ChatUser)->Bool {
        user.user_id > 0 && user.canStartConversation
            && user.username.flatMap { try? Self.dsm(userID:user.user_id,username:$0) } != nil
    }
    static func requireCurrentUsers(_ values:[Self],users:[ChatUser],ownerID:Int64,ownerName:String) throws {
        try validate(values)
        let byID = Dictionary(grouping:users,by: \.user_id)
        let byName = Dictionary(grouping:users.filter { $0.username != nil },by:{ $0.username!.lowercased() })
        let owners = byID[ownerID] ?? []
        guard owners.count == 1,eligible(owners[0]),owners[0].username == ownerName,byName[ownerName.lowercased()]?.count == 1 else { throw ChatAPIError.invalidResponse }
        var emails:[String] = []
        for value in values {
            if value.kind == .email { emails.append(value.address.lowercased());continue }
            let matches = value.userID.flatMap { byID[$0] } ?? []
            guard value.userID != ownerID,matches.count == 1,eligible(matches[0]),matches[0].username?.utf8.elementsEqual(value.address.utf8) == true,
                  byName[value.address.lowercased()]?.count == 1 else {
                throw ChatCalendarFailure(message:NativeLocalizedStrings.text("An invited account changed or is no longer available. Remove it and choose the person again."))
            }
            if let email = matches[0].user_props?.email.flatMap({ try? Self.email($0) }) { emails.append(email.address.lowercased()) }
        }
        guard Set(emails).count == emails.count else { throw ChatCalendarFailure(message:NativeLocalizedStrings.text("The same person is selected through more than one account or email address. Remove one invitation.")) }
    }
    static func matches(_ returned:[ChatJSON],requested:[Self],organizer:String?) throws -> Bool {
        try validate(requested)
        if requested.isEmpty { return returned.isEmpty }
        var remaining = requested,organizers = 0
        let statuses:Set<String> = ["needs_action","accepted","declined","tentative"]
        for value in returned {
            guard case .object = value,case .string(let kind) = value["type"],case .string(let name) = value["user_name"],
                  case .string(let role) = value["role"],case .string(let status) = value["status"],statuses.contains(status) else { return false }
            if role == "organizer" {
                guard kind == "dsm",let organizer,name.utf8.elementsEqual(organizer.utf8),organizers == 0 else { return false }
                organizers += 1;continue
            }
            guard role == "attendee",let type = Kind(rawValue:kind) else { return false }
            let address:String
            if type == .email { guard let email = try? Self.email(name) else { return false };address = email.address }
            else { address = name }
            guard let index = remaining.firstIndex(where:{ $0.kind == type && $0.address.utf8.elementsEqual(address.utf8) }) else { return false }
            remaining.remove(at:index)
        }
        return remaining.isEmpty
    }
}

struct ChatCalendarInvitee:Identifiable {
    let attendee:ChatCalendarAttendee
    let name:String
    var id:String { attendee.id }
}
