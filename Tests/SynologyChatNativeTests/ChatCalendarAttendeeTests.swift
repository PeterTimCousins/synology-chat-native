import XCTest
@testable import SynologyChatNative

final class ChatCalendarAttendeeTests:XCTestCase {
    private func user(_ id:Int64 = 20,name:String = "Sample Person",patch:[String:Any] = [:]) throws -> ChatUser {
        var fields:[String:Any] = ["user_id":id,"username":name,"nickname":"Synthetic person","type":"human","human_type":"dsm"]
        fields.merge(patch) { _,new in new };return try JSONDecoder().decode(ChatUser.self,from:JSONSerialization.data(withJSONObject:fields))
    }
    private func participant(_ kind:String,_ name:String,role:String = "attendee",status:String = "needs_action")->ChatJSON {
        .object(["type":.string(kind),"user_name":.string(name),"role":.string(role),"status":.string(status)])
    }
    func testDocumentedParticipantWireHasOnlyRequiredFieldsAndPreservesUsername() throws {
        let internalUser = try ChatCalendarAttendee.dsm(userID:20,username:"Sample Person"),external = try ChatCalendarAttendee.email("  Person+review@EXAMPLE.TEST  ")
        let fields = try internalUser.parameters()
        XCTAssertEqual(Set(fields.keys),["type","user_name","role","status"])
        XCTAssertEqual(external.address,"Person+review@example.test")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(fields)) as? [String:String])
        XCTAssertEqual(object,["type":"dsm","user_name":"Sample Person","role":"attendee","status":"needs_action"])
        XCTAssertEqual(internalUser.id,try ChatCalendarAttendee.dsm(userID:20,username:"Renamed").id)
    }
    func testRejectsAmbiguousMalformedInjectedAndDuplicateRecipients() throws {
        for text in ["","name","@example.test","a@","a@@example.test","A <a@example.test>","a@example.test,b@example.test","a@example.test; b@example.test","a\r\nBcc:b@example.test","a b@example.test","a@-example.test","a@example..test",".a@example.test","a..b@example.test","a.@example.test","a@example.test/path",String(repeating:"x",count:65)+"@example.test"] {
            XCTAssertThrowsError(try ChatCalendarAttendee.email(text),text)
        }
        for text in ["o'brien+tag@example.test","first.last@nas","é@example.test"] { XCTAssertNoThrow(try ChatCalendarAttendee.email(text)) }
        XCTAssertThrowsError(try ChatCalendarAttendee.dsm(userID:0,username:"Sample Person"))
        XCTAssertThrowsError(try ChatCalendarAttendee.dsm(userID:20,username:"user\nname"))
        XCTAssertThrowsError(try ChatCalendarAttendee.validate([.email("a@example.test"),.email("A@EXAMPLE.TEST")]))
        XCTAssertThrowsError(try ChatCalendarAttendee.validate([.dsm(userID:20,username:"old"),.dsm(userID:20,username:"new")]))
    }
    func testCanonicalAttendeesAreUnorderedAllowKnownResponsesAndOnlyVerifiedOrganizer() throws {
        let requested = try [ChatCalendarAttendee.dsm(userID:20,username:"Sample Person"),.email("Person@example.test")]
        let person = participant("dsm","Sample Person",status:"accepted"),email = participant("email","Person@EXAMPLE.TEST",status:"tentative"),organizer = participant("dsm","synthetic",role:"organizer",status:"accepted")
        XCTAssertTrue(try ChatCalendarAttendee.matches([email,organizer,person],requested:requested,organizer:"synthetic"))
        for returned in [[email],[person,person,email],[email,person,participant("email","extra@example.test")],[email,person,organizer,organizer],[email,person,participant("dsm","foreign",role:"organizer",status:"accepted")],[email,participant("dsm","Sample Person",status:"unknown")],[email,participant("dsm","Sample Person",role:"organizer")],[email,participant("email","Sample Person")]] {
            XCTAssertFalse(try ChatCalendarAttendee.matches(returned,requested:requested,organizer:"synthetic"))
        }
        XCTAssertFalse(try ChatCalendarAttendee.matches([email,person,organizer],requested:requested,organizer:nil))
    }
    func testNoInviteesStillRequiresEmptyCanonicalParticipantList() throws {
        XCTAssertTrue(try ChatCalendarAttendee.matches([],requested:[],organizer:"synthetic"))
        XCTAssertFalse(try ChatCalendarAttendee.matches([participant("dsm","synthetic",role:"organizer",status:"accepted")],requested:[],organizer:"synthetic"))
    }
    func testFreshDSMIdentityEligibilityAndCrossRouteEmailDeduplication() throws {
        let owner = try user(10,name:"synthetic"),person = try user(),requested = try ChatCalendarAttendee.dsm(userID:20,username:"Sample Person")
        XCTAssertNoThrow(try ChatCalendarAttendee.requireCurrentUsers([requested],users:[owner,person],ownerID:10,ownerName:"synthetic"))
        for patch:[String:Any] in [["is_disabled":true],["delete_at":1],["type":"bot"],["human_type":"guest"],["username":"Renamed"],["user_id":21]] {
            let changed = try user(patch:patch)
            XCTAssertThrowsError(try ChatCalendarAttendee.requireCurrentUsers([requested],users:[owner,changed],ownerID:10,ownerName:"synthetic"))
        }
        XCTAssertThrowsError(try ChatCalendarAttendee.requireCurrentUsers([requested],users:[owner,person,person],ownerID:10,ownerName:"synthetic"))
        XCTAssertThrowsError(try ChatCalendarAttendee.requireCurrentUsers([requested],users:[person],ownerID:10,ownerName:"synthetic"))
        let aliased = try user(patch:["user_props":["email":"person@example.test"]]),external = try ChatCalendarAttendee.email("person@EXAMPLE.TEST")
        for values in [[requested,external],[external,requested]] {
            XCTAssertThrowsError(try ChatCalendarAttendee.requireCurrentUsers(values,users:[owner,aliased],ownerID:10,ownerName:"synthetic"))
        }
    }
}
