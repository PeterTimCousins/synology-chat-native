import SwiftUI

struct NativeCalendarAttendeeEditor:View {
    @Binding var attendees:[ChatCalendarAttendee]
    let people:[ChatCalendarInvitee]
    @Binding var email:String
    private var candidate:ChatCalendarAttendee? { try? .email(email) }
    private var alreadyAdded:Bool { candidate.map { value in attendees.contains { $0.duplicateKey == value.duplicateKey } } ?? false }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("Invite people").font(.nativeHeading)
                Spacer()
                Menu("Add an account") {
                    ForEach(people.filter { person in !attendees.contains { $0.id == person.id } }) { person in
                        Button(person.name == person.attendee.address ? person.name : person.name+" · "+person.attendee.address) { attendees.append(person.attendee) }
                    }
                }.disabled(people.allSatisfy { person in attendees.contains { $0.id == person.id } })
            }
            ForEach(attendees) { attendee in
                let name = people.first { $0.id == attendee.id }?.name ?? attendee.address
                HStack(spacing:10) {
                    Image(systemName:attendee.kind == .dsm ? "person" : "envelope")
                    VStack(alignment:.leading,spacing:3) {
                        Text(name).lineLimit(1).truncationMode(.middle)
                        if attendee.kind == .dsm,name != attendee.address { Text(attendee.address).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                    }
                    Spacer()
                    Button { attendees.removeAll { $0.id == attendee.id } } label: { Image(systemName:"minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel("Remove invitee: "+attendee.address)
                }
            }
            HStack {
                TextField("Invitee email",text:$email,prompt:Text(verbatim:"name@example.com")).labelsHidden().textFieldStyle(.nativeDialog).accessibilityLabel("Invitee email").onSubmit { addEmail() }
                Button("Add email") { addEmail() }.disabled(candidate == nil || alreadyAdded)
                if !email.isEmpty { Button { email = "" } label: { Image(systemName:"xmark.circle") }.buttonStyle(.borderless).accessibilityLabel("Clear invitee email") }
            }
            if !email.isEmpty,candidate == nil { Text(ChatCalendarAttendee.invalidEmail.message).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
            if !email.isEmpty,candidate != nil,!alreadyAdded { Text("Add or clear this email before creating the event.").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            if alreadyAdded { Text("This email address is already invited.").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            if attendees.isEmpty { Text("No invitees").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            else { Text("Calendar may send invitations to these accounts and email addresses. Review every recipient before creating the event.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
        }
    }
    private func addEmail() {
        guard let candidate,!alreadyAdded else { return };attendees.append(candidate);email = ""
    }
}
