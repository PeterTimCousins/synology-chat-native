import XCTest
@testable import SynologyChatNative

@MainActor final class ChatDriveFilesTests:XCTestCase {
    override func setUp() {super.setUp();DriveProtocol.reset()}
    private func model() async throws -> NativeChatPreviewModel {
        let m = NativeChatPreviewModel(restoreNotificationPreference:false,makeClient:{session in let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [DriveProtocol.self];return try ChatAPIClient(session:session,network:URLSession(configuration:c))})
        await m.connect(using:.init(session:.init(baseURL:URL(string:"https://drive.invalid")!,sid:"synthetic",synoToken:"synthetic"),username:"synthetic",importedFromOfficialApp:false))
        m.selection = 93;m.liveStatus = .live;XCTAssertTrue(m.connected);addTeardownBlock {@MainActor in m.signOutLocally()};return m
    }
    private func file() throws -> ChatDriveFile {try JSONDecoder().decode(ChatDriveFile.self,from:JSONSerialization.data(withJSONObject:DriveProtocol.file()))}
    private func review(_ m:NativeChatPreviewModel) async throws -> ChatDriveReview {try await m.reviewDriveFile(file(),channelID:93,rootID:nil,epoch:m.accountGeneration)}
    func testDriveSearchBackRestoresFolderAndLabelAfterAnotherQuery() throws {
        var navigation = NativeDrivePickerNavigation()
        let label = try JSONDecoder().decode(ChatDriveLabel.self, from: Data(#"{"label_id":7,"name":"Projects"}"#.utf8))
        navigation.path.label = label
        navigation.path.folders = [("12", "Archive"), ("34", "Résumé")]
        navigation.startSearch("brief")
        XCTAssertNil(navigation.path.label)
        XCTAssertEqual(navigation.listingQuery, "brief")
        navigation.path.folders.append(("56", "Result folder"))
        XCTAssertNil(navigation.listingQuery)
        navigation.startSearch("report")
        XCTAssertEqual(navigation.listingQuery, "report")
        navigation.path.folders.append(("78", "Another result"))
        navigation.back()
        XCTAssertEqual(navigation.listingQuery, "report")
        XCTAssertTrue(navigation.canGoBack)
        navigation.back()
        XCTAssertNil(navigation.search)
        XCTAssertEqual(navigation.path.folders.map(\.id), ["12", "34"])
        XCTAssertEqual(navigation.path.label?.id, label.id)
        navigation.back()
        navigation.back()
        XCTAssertEqual(navigation.path.label?.id, label.id)
        navigation.back()
        XCTAssertFalse(navigation.canGoBack)
    }

    func testDriveClearInsideResultFolderRestoresTheStartingTeamFolder() {
        var navigation = NativeDrivePickerNavigation()
        navigation.path.folders = [("team", "Shared"), ("child", "Orders")]
        navigation.startSearch("order")
        navigation.path.folders.append(("result", "Order forms"))
        navigation.clearSearch()
        XCTAssertEqual(navigation.path.folders.map(\.id), ["team", "child"])
        XCTAssertNil(navigation.listingQuery)
        navigation.clearSearch()
        XCTAssertEqual(navigation.path.folders.last?.id, "child")
    }

    func testTeamRootReviewUsesDisplayNameAndRechecksBeforeLinkOrAccessChanges() async throws {
        let model = try await model()
        let page = try await model.loadDriveFiles(location: .teamFolders, folderID: nil, offset: 0,
                                                 channelID: 93, rootID: nil, epoch: model.accountGeneration)
        let team = try XCTUnwrap(page.teams.first)
        let review = try await model.reviewDriveSelection(.teamFolder(team), channelID: 93, rootID: nil, epoch: model.accountGeneration)
        XCTAssertEqual(review.file.name, team.name)
        XCTAssertTrue(review.file.isFolder)
        XCTAssertEqual(review.teamFolder?.id, team.id)
        XCTAssertTrue(review.file.shared_with.isEmpty)
        model.draft = "Keep this draft"
        DriveProtocol.teamDisplayPath = "/Renamed"
        do { try await model.insertDriveLink(review); XCTFail("Renamed root linked") } catch {}
        do { _ = try await model.changeDriveAccess(review, draft: .init(scope: .members, role: .viewer)); XCTFail("Renamed root shared") } catch {}
        XCTAssertEqual(model.draft, "Keep this draft")
        XCTAssertEqual(DriveProtocol.links, 0)
        XCTAssertEqual(DriveProtocol.permissionWrites, 0)
        DriveProtocol.teamDisplayPath = "/Synthetic team"
        let updated = try await model.changeDriveAccess(review, draft: .init(scope: .members, role: .viewer))
        XCTAssertEqual(updated.teamFolder?.id, team.id)
        XCTAssertTrue(updated.file.confirms(.init(scope: .members, role: .viewer), recipients: updated.recipients))
        try await model.insertDriveLink(updated)
        XCTAssertEqual(model.draft, "Keep this draft\nhttps://drive.invalid/d/synthetic")
        XCTAssertEqual(DriveProtocol.links, 1)
        XCTAssertEqual(DriveProtocol.permissionWrites, 1)
        XCTAssertEqual(DriveProtocol.messageWrites, 0)
    }

    func testEmptyDriveNameResolvesOnlyForMatchingReadableTeamDirectory() throws {
        let folder = ChatDriveTeamFolder(file_id: "root", name: "Projects.odoc",
                                        capabilities: .init(can_read: true, can_organize: true, can_share: true))
        var root = DriveProtocol.file()
        root["type"] = "dir"
        root["file_id"] = folder.id
        root["name"] = ""
        root["display_path"] = "/Projects.odoc"
        func info(_ fields: [String: Any]) throws -> ChatDriveFileInfo {
            try JSONDecoder().decode(ChatDriveFileInfo.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let selected = try info(root).resolved(id: folder.id, teamFolder: folder)
        XCTAssertEqual(selected.name, folder.name)
        XCTAssertFalse(selected.roles(for: .members).contains(.commenter))
        XCTAssertThrowsError(try info(root).resolved(id: folder.id, teamFolder: nil))
        for (key, value) in [("name", "Renamed"), ("file_id", "another"), ("type", "file"),
                             ("display_path", "/Elsewhere"), ("display_path", NSNull()),
                             ("removed", true), ("transient", true), ("encrypted", true),
                             ("capabilities", ["can_read": false, "can_share": true, "can_organize": true])] as [(String, Any)] {
            var changed = root
            changed[key] = value
            XCTAssertThrowsError(try info(changed).resolved(id: folder.id, teamFolder: folder), key)
        }
        root["name"] = folder.name
        root.removeValue(forKey: "display_path")
        XCTAssertEqual(try info(root).resolved(id: folder.id, teamFolder: folder).name, folder.name)
    }

    func testDriveCategoriesPaginationAndPermissionPreservingComposerInsertion() async throws {
        let m = try await model();m.draft = "Synthetic caption"
        let page = try await m.loadDriveFiles(location:.myDrive,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration)
        XCTAssertEqual(page.files.count,1);XCTAssertFalse(page.hasMore)
        XCTAssertEqual(DriveProtocol.lastList?["path"].flatMap {try? JSONDecoder().decode(String.self,from:Data($0.utf8))},"/mydrive")
        for category in ChatDriveLocation.allCases {let p = try await m.loadDriveFiles(location:category,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration);XCTAssertEqual(p.files.count+p.teams.count+p.labels.count,category == .labels ? 2 : 1)}
        let r = try await review(m);try await m.insertDriveLink(r)
        XCTAssertEqual(m.draft,"Synthetic caption\nhttps://drive.invalid/d/synthetic");XCTAssertEqual(DriveProtocol.links,1);XCTAssertEqual(DriveProtocol.permissionWrites,0);XCTAssertEqual(DriveProtocol.messageWrites,0)
    }
    func testChangedFileOrPermissionsAndDisabledPolicyPreventLinkCreation() async throws {
        for change in 0..<6 {
            DriveProtocol.reset();let m = try await model(),r = try await review(m)
            switch change {case 0:DriveProtocol.modified = 2000;case 1:DriveProtocol.permissions = [["type":"public","role":"viewer"]];case 2:DriveProtocol.allowed = false;case 3:DriveProtocol.readable = false;case 4:DriveProtocol.guest = true;default:DriveProtocol.encrypted = true}
            do {try await m.insertDriveLink(r);XCTFail("Changed file/policy accepted")} catch {}
            XCTAssertEqual(DriveProtocol.links,0);XCTAssertEqual(m.draft,"");m.signOutLocally()
        }
    }
    func testOldAccountReviewCannotCreateLink() async throws {
        let m = try await model(),r = try await review(m);m.signOutLocally()
        do {try await m.insertDriveLink(r);XCTFail("Old review accepted")} catch {}
        XCTAssertEqual(DriveProtocol.links,0)
    }
    func testSignoutDuringMetadataReadDoesNotDispatch() async throws {
        let m = try await model(),r = try await review(m),started = expectation(description:"Drive info held")
        DriveProtocol.holdInfo = true;DriveProtocol.onInfo = {started.fulfill()}
        let task = Task {try await m.insertDriveLink(r)};await fulfillment(of:[started],timeout:2);m.signOutLocally();DriveProtocol.held?.finish(["success":true,"data":DriveProtocol.file()]);DriveProtocol.held = nil
        do {try await task.value;XCTFail("Old metadata dispatched")} catch {}
        XCTAssertEqual(DriveProtocol.links,0)
    }
    func testLinkInsertionPreservesAReencodedDraftDuringMetadataRead() async throws {
        let model = try await model()
        let review = try await review(model)
        model.draft = "Caf\u{e9}"
        let started = expectation(description: "Reading Drive metadata")
        DriveProtocol.holdInfo = true
        DriveProtocol.onInfo = { started.fulfill() }
        let insertion = Task { try await model.insertDriveLink(review) }
        await fulfillment(of: [started], timeout: 2)
        let revision = "Cafe\u{301}"
        model.draft = revision
        try XCTUnwrap(DriveProtocol.held).finish(["success": true, "data": DriveProtocol.file()])
        do { try await insertion.value; XCTFail("Inserted a link into an older draft") } catch is ChatTransferError {}
        XCTAssertEqual(Array(model.draft.utf8), Array(revision.utf8))
    }
    func testUnsafeOrFailedLinkResponseLeavesDraftAndNeverSendsOrChangesACL() async throws {
        for failure in [false,true] {
            DriveProtocol.reset();let m = try await model(),r = try await review(m);m.draft = "Keep me";DriveProtocol.linkFailure = failure;DriveProtocol.link = "https://drive.invalid/d/synthetic?SynoToken=secret"
            do {try await m.insertDriveLink(r);XCTFail("Bad receipt accepted")} catch {}
            XCTAssertEqual(m.draft,"Keep me");XCTAssertEqual(DriveProtocol.links,1);XCTAssertEqual(DriveProtocol.permissionWrites,0);XCTAssertEqual(DriveProtocol.messageWrites,0);m.signOutLocally()
        }
    }
    func testThreadInsertionLeavesMainComposerAlone() async throws {
        let m = try await model();m.threadRoot = try JSONDecoder().decode(ChatPost.self,from:Data("{\"post_id\":50,\"channel_id\":93,\"creator_id\":10,\"type\":\"normal\",\"message\":\"root\",\"create_at\":1000}".utf8));m.draft = "Main";m.replyDraft = "Reply"
        let r = try await m.reviewDriveFile(file(),channelID:93,rootID:50,epoch:m.accountGeneration);try await m.insertDriveLink(r)
        XCTAssertEqual(m.draft,"Main");XCTAssertEqual(m.replyDraft,"Reply\nhttps://drive.invalid/d/synthetic")
    }
    func testLinkValidationAndOpaqueIDs() {
        let base = URL(string:"https://drive.invalid")!
        for id in ["","../file","id:123","/file","abc\n"] {XCTAssertFalse(ChatDriveFile.validID(id))}
        XCTAssertTrue(ChatDriveFile.validID("18446744073709551619"))
        for url in ["http://drive.invalid/d/a","javascript:alert(1)","https://user:pass@drive.invalid/d/a","https://drive.invalid/?_sid=secret","https://drive.invalid/?SynoToken=secret"] {XCTAssertNil(ChatDriveLink(url:url).validatedURL(base:base))}
        XCTAssertEqual(ChatDriveLink(url:"/d/synthetic").validatedURL(base:base)?.absoluteString,"https://drive.invalid/d/synthetic")
        XCTAssertNotNil(ChatDriveLink(url:"https://custom-sharing.invalid/d/synthetic").validatedURL(base:base))
    }
    func testMemberAccessUsesReviewedDSMUIDAndCanonicalNameReadback() async throws {
        let m = try await model(),r = try await review(m);XCTAssertEqual(r.recipients.map(\.uid),[1001]);XCTAssertEqual(r.recipients.map(\.chatID),[6])
        let updated = try await m.changeDriveAccess(r,draft:.init(scope:.members,role:.viewer))
        XCTAssertTrue(updated.file.confirms(.init(scope:.members,role:.viewer),recipients:r.recipients));XCTAssertEqual(DriveProtocol.permissionWrites,1);XCTAssertEqual(DriveProtocol.links,0);XCTAssertEqual(DriveProtocol.messageWrites,0);XCTAssertEqual(m.draft,"")
        try await m.insertDriveLink(updated);XCTAssertEqual(DriveProtocol.permissionWrites,1);XCTAssertEqual(DriveProtocol.links,1)
    }
    func testGroupPolicySwitchPreservesIndividualEntries() async throws {
        let m = try await model();DriveProtocol.permissions = [["type":"public","role":"viewer","inherited":false],["type":"user","name":"unrelated","role":"editor","inherited":false]]
        let r = try await review(m),updated = try await m.changeDriveAccess(r,draft:.init(scope:.internalLink,role:.editor))
        XCTAssertTrue(updated.file.confirms(.init(scope:.internalLink,role:.editor),recipients:[]));XCTAssertTrue(updated.file.unrelatedPermissionsMatch(r.file,draft:.init(scope:.internalLink,role:.editor),recipients:[]))
        XCTAssertEqual(DriveProtocol.permissionWrites,1);XCTAssertEqual(DriveProtocol.messageWrites,0)
    }
    func testMembershipPolicyAndFileDriftPreventPermissionDispatch() async throws {
        for change in 0..<4 {
            DriveProtocol.reset();let m = try await model(),r = try await review(m)
            switch change {case 0:DriveProtocol.memberIDs = [10];case 1:DriveProtocol.denyInvite = true;case 2:DriveProtocol.modified += 1;default:DriveProtocol.unknownPeer = true}
            do {_ = try await m.changeDriveAccess(r,draft:.init(scope:.members,role:.viewer));XCTFail("Stale access review accepted")} catch {}
            XCTAssertEqual(DriveProtocol.permissionWrites,0);m.signOutLocally()
        }
    }
    func testAmbiguousPermissionResponseIsNotRetriedAndCanBeReadBack() async throws {
        let m = try await model(),r = try await review(m);DriveProtocol.mutateThenError = true
        do {_ = try await m.changeDriveAccess(r,draft:.init(scope:.members,role:.viewer));XCTFail("Failed update acknowledged")} catch {}
        XCTAssertEqual(DriveProtocol.permissionWrites,1);XCTAssertEqual(DriveProtocol.links,0)
        let fresh = try await review(m);XCTAssertTrue(fresh.file.confirms(.init(scope:.members,role:.viewer),recipients:r.recipients));XCTAssertEqual(DriveProtocol.permissionWrites,1)
    }
    func testMissingCanonicalPermissionIsUnconfirmedAndDoesNotInsertLink() async throws {
        let m = try await model(),r = try await review(m);DriveProtocol.badACLReceipt = true
        do {_ = try await m.changeDriveAccess(r,draft:.init(scope:.members,role:.editor));XCTFail("Wrong ACL accepted")} catch {}
        XCTAssertEqual(DriveProtocol.permissionWrites,1);XCTAssertEqual(DriveProtocol.links,0);XCTAssertEqual(m.draft,"")
    }
    func testOfficeRolesAndInheritedOrAdvancedPublicPolicyFailClosed() throws {
        let f = try file(),recipients = [ChatDriveRecipient(chatID:6,uid:1001,username:"synthetic-peer",name:"Other Peter")]
        let normal = try JSONDecoder().decode(ChatDrivePolicy.self,from:Data(#"{"sharing_permission":{"public_sharing":true,"internal_link_sharing":true,"invite_sharing":true,"public_force_password":false,"public_force_expiration_days":0}}"#.utf8))
        XCTAssertNil(f.permissionEdits(.init(scope:.members,role:.commenter),recipients:recipients,policy:normal));XCTAssertNotNil(f.permissionEdits(.init(scope:.publicLink,role:.viewer),recipients:[],policy:normal))
        DriveProtocol.permissions = [["type":"public","role":"viewer","inherited":true]];XCTAssertNil(try file().permissionEdits(.init(scope:.internalLink,role:.viewer),recipients:[],policy:normal))
        let restricted = try JSONDecoder().decode(ChatDrivePolicy.self,from:Data(#"{"sharing_permission":{"public_sharing":true,"internal_link_sharing":true,"invite_sharing":true,"public_force_password":true,"public_force_expiration_days":7}}"#.utf8))
        XCTAssertNil(f.permissionEdits(.init(scope:.publicLink,role:.viewer),recipients:[],policy:restricted))
    }
    func testSearchUsesServerKeywordWithoutCreatingLinksOrChangingAccess() async throws {
        let m = try await model()
        let page = try await m.loadDriveFiles(location:.myDrive,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration,query:"Synthetic.txt")
        XCTAssertEqual(page.files.count,1);XCTAssertEqual(DriveProtocol.lastList?["method"],"search");XCTAssertEqual(DriveProtocol.lastList?["content_snippet"],"false");XCTAssertNil(DriveProtocol.lastList?["path"])
        XCTAssertEqual(DriveProtocol.lastList?["keyword"],"\"Synthetic.txt\"");XCTAssertEqual(DriveProtocol.links,0);XCTAssertEqual(DriveProtocol.permissionWrites,0)
    }
    func testDriveScopedSearchPreservesFiltersWhenVisitingResultFolders() {
        var navigation = NativeDrivePickerNavigation()
        XCTAssertEqual(navigation.searchFolder(at: .myDrive), .myDrive)
        XCTAssertNil(navigation.searchFolder(at: .labels))
        navigation.path.folders = [("team", "Team"), ("p1", "Projects")]
        let folder = navigation.searchFolder(at: .teamFolders)
        XCTAssertEqual(folder, .directory(id: "p1", name: "Projects"))
        let options = ChatDriveSearchOptions(folder: folder, includeContents: true)
        navigation.startSearch("brief", options: options, availableFolder: folder)
        XCTAssertEqual(navigation.searchFolder(at: .teamFolders), folder)
        XCTAssertEqual(navigation.listingOptions, options)
        navigation.path.folders.append(("child", "Plans"))
        XCTAssertEqual(navigation.searchFolder(at: .teamFolders), .directory(id: "child", name: "Plans"))
        XCTAssertEqual(navigation.listingOptions, .init())
        navigation.back()
        XCTAssertEqual(navigation.listingOptions, options)
        navigation.clearSearch()
        XCTAssertEqual(navigation.searchFolder(at: .teamFolders), folder)
        XCTAssertEqual(navigation.listingOptions, .init())
        XCTAssertNil(navigation.listingQuery)
    }

    func testDriveSearchEncodesScopeAndContentOnEveryPage() async throws {
        let m = try await model()
        for (folder, path) in [(ChatDriveSearchOptions.Folder.myDrive, "/mydrive"),
                               (.directory(id: "18446744073709551619", name: "Plans"), "id:18446744073709551619")] {
            for offset in [0, 100] {
                _ = try await m.loadDriveFiles(location: .myDrive, folderID: nil, offset: offset, channelID: 93,
                                               rootID: nil, epoch: m.accountGeneration, query: "brief",
                                               searchOptions: .init(folder: folder, includeContents: true))
                let fields = try XCTUnwrap(DriveProtocol.lastList)
                XCTAssertEqual(fields["location"], #""custom""#)
                let encoded = try XCTUnwrap(fields["custom_location"])
                XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(encoded.utf8)), path)
                XCTAssertEqual(fields["offset"], String(offset))
                XCTAssertEqual(fields["enable_content_search"], "true")
                XCTAssertEqual(fields["content_snippet"], "false")
                XCTAssertNil(fields["path"])
            }
        }
        DriveProtocol.lastList = nil
        let invalid = ChatDriveSearchOptions(folder: .directory(id: "id:fake", name: "Plans"))
        do {
            _ = try await m.loadDriveFiles(location: .myDrive, folderID: nil, offset: 0, channelID: 93, rootID: nil,
                                           epoch: m.accountGeneration, query: "brief", searchOptions: invalid)
            XCTFail("Accepted an invalid folder identifier")
        } catch {}
        XCTAssertNil(DriveProtocol.lastList)
        XCTAssertEqual(DriveProtocol.links + DriveProtocol.permissionWrites + DriveProtocol.messageWrites, 0)
    }
    func testDriveTypeOnlySearchUsesServerTypesAndRetainsScopeOnLaterPages() async throws {
        let m = try await model()
        for type in ChatDriveSearchOptions.FileType.allCases where type != .any {
            let options = ChatDriveSearchOptions(folder: .myDrive, fileType: type, extensionText: " .TAR.GZ ")
            for offset in [0, 100] {
                _ = try await m.loadDriveFiles(location: .labels, folderID: nil, offset: offset, channelID: 93,
                                               rootID: nil, epoch: m.accountGeneration, query: "", searchOptions: options)
                let fields = try XCTUnwrap(DriveProtocol.lastList)
                XCTAssertEqual(fields["method"], "search")
                XCTAssertNil(fields["keyword"])
                XCTAssertEqual(fields["file_type"], try jsonString(type.rawValue))
                XCTAssertEqual(fields["custom_file_type"], type == .custom ? try jsonString("tar.gz") : nil)
                XCTAssertEqual(fields["custom_location"], try jsonString("/mydrive"))
                XCTAssertEqual(fields["offset"], String(offset))
            }
        }
        XCTAssertEqual(DriveProtocol.links + DriveProtocol.permissionWrites + DriveProtocol.messageWrites, 0)
    }

    private func jsonString(_ string: String) throws -> String {
        String(decoding: try JSONEncoder().encode(string), as: UTF8.self)
    }

    func testDriveExtensionSearchRequiresAnExtensionAndAnyTypeStillRequiresAKeyword() {
        for value in ["", " ", ".", ".\0bad", "p\ndf", String(repeating: "x", count: 256)] {
            XCTAssertFalse(ChatDriveSearchOptions(fileType: .custom, extensionText: value).canSearch(for: "report"))
        }
        XCTAssertFalse(ChatDriveSearchOptions().canSearch(for: ""))
        XCTAssertTrue(ChatDriveSearchOptions(fileType: .image).canSearch(for: ""))
        XCTAssertFalse(ChatDriveSearchOptions(fileType: .image).canSearch(for: String(repeating: "x", count: 513)))
        let options = ChatDriveSearchOptions(fileType: .custom, extensionText: ".PDF")
        XCTAssertTrue(options.canSearch(for: ""))
        var nav = NativeDrivePickerNavigation()
        nav.startSearch("", options: options)
        XCTAssertEqual(nav.search?.title, "Search: .pdf")
        nav.path.folders.append(("id123", "Images"))
        XCTAssertNil(nav.listingQuery)
        XCTAssertEqual(nav.listingOptions.fileType, .any)
        nav.back()
        XCTAssertEqual(nav.listingQuery, "")
        XCTAssertEqual(nav.listingOptions, options)
    }

    func testDriveSizeSearchUsesBinaryMegabytesAndBoundsApproximateMatches() throws {
        var options = ChatDriveSearchOptions(sizeComparison: .near, sizeMB: "1")
        XCTAssertTrue(options.canSearch(for: ""))
        XCTAssertEqual(try options.sizeBounds().min, 996147)
        XCTAssertEqual(try options.sizeBounds().max, 1101004)
        options.sizeMB = "0"
        XCTAssertEqual(try options.sizeBounds().max, 1)
        options.sizeComparison = .less
        XCTAssertNil(try options.sizeBounds().min)
        XCTAssertEqual(try options.sizeBounds().max, 0)
        options.sizeComparison = .greater
        XCTAssertEqual(try options.sizeBounds().min, 0)
        XCTAssertNil(try options.sizeBounds().max)
        options.sizeComparison = .near
        options.sizeMB = "8796093022207"
        XCTAssertEqual(try options.sizeBounds().max, 0x7ffffffffffffc00)
        for invalid in ["8796093022208", "1.5", "-1", "", "99999999999999999999"] {
            options.sizeMB = invalid
            XCTAssertFalse(options.canSearch(for: "brief"))
        }
    }

    func testDriveDateRangeIncludesEntireLocalDayAcrossClockChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        for (month, day, hours) in [(3, 29, 23), (10, 25, 25)] {
            let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
            var options = ChatDriveSearchOptions(dateField: .modified, from: noon, through: noon)
            let bounds = try XCTUnwrap(options.dateBounds(calendar: calendar))
            XCTAssertEqual(bounds.upperBound - bounds.lowerBound + 1, Int64(hours * 3600))
            XCTAssertEqual(calendar.component(.hour, from: Date(timeIntervalSince1970: TimeInterval(bounds.lowerBound))), 0)
            options.from = nil
            XCTAssertEqual(try options.dateBounds(calendar: calendar)?.lowerBound, 0)
            options.from = noon.addingTimeInterval(86400)
            XCTAssertThrowsError(try options.dateBounds(calendar: calendar))
            options.through = nil
            XCTAssertEqual(try options.dateBounds(calendar: calendar)?.upperBound, Int64(Int32.max))
            options.from = nil
            XCTAssertFalse(options.canSearch(for: "brief"))
        }
    }

    func testDriveCombinedSizeAndDateSearchKeepsNumericFiltersOnEveryPage() async throws {
        let model = try await model()
        let day = Date(timeIntervalSince1970: 1_781_000_000)
        let options = ChatDriveSearchOptions(folder: .myDrive, sizeComparison: .less, sizeMB: "2",
                                             dateField: .created, from: day, through: day)
        let bounds = try XCTUnwrap(options.dateBounds())
        for offset in [0, 100] {
            _ = try await model.loadDriveFiles(location: .myDrive, folderID: nil, offset: offset, channelID: 93,
                                               rootID: nil, epoch: model.accountGeneration, query: "", searchOptions: options)
            let fields = try XCTUnwrap(DriveProtocol.lastList)
            XCTAssertNil(fields["keyword"])
            XCTAssertNil(fields["min_size"])
            XCTAssertEqual(fields["max_size"], "2097152")
            XCTAssertEqual(fields["time"], try jsonString("created_time"))
            XCTAssertEqual(fields["start_date"], String(bounds.lowerBound))
            XCTAssertEqual(fields["end_date"], String(bounds.upperBound))
            XCTAssertEqual(fields["offset"], String(offset))
        }
    }

    func testDriveOwnerDirectoryLooksUpUsersAndKeepsTheCanonicalName() async throws {
        let model = try await model()
        let owners = try await model.loadDriveOwners(matching: "  Sample  ", channelID: 93,
                                                    rootID: nil, epoch: model.accountGeneration)
        XCTAssertEqual(owners.map(\.name), ["sample.account", "sample.two"])
        XCTAssertEqual(owners.map(\.title), ["sample.account (Sample Person)", "sample.two"])
        XCTAssertEqual(DriveProtocol.lastList?["query"], try jsonString("Sample"))
        XCTAssertEqual(DriveProtocol.lastList?["additional"], #"["nickname"]"#)
        XCTAssertEqual(DriveProtocol.lastList?["limit"], "500")
        DriveProtocol.lastList = nil
        do {
            _ = try await model.loadDriveOwners(matching: "Sample", channelID: 93, rootID: nil, epoch: model.accountGeneration - 1)
            XCTFail("Looked up an owner for a stale account")
        } catch {}
        XCTAssertNil(DriveProtocol.lastList)
    }

    func testDriveOwnerOnlySearchAndPaginationUseAccountNameWithoutStaleOwnerFields() async throws {
        let model = try await model()
        for mode in ChatDriveSearchOptions.Owner.allCases {
            let options = ChatDriveSearchOptions(owner: mode, ownerName: " sample.account ")
            let query = mode == .any ? "brief" : ""
            for offset in [0, 100] {
                _ = try await model.loadDriveFiles(location: .myDrive, folderID: nil, offset: offset, channelID: 93,
                                                   rootID: nil, epoch: model.accountGeneration, query: query, searchOptions: options)
                let fields = try XCTUnwrap(DriveProtocol.lastList)
                XCTAssertEqual(fields["owner"], mode == .any ? nil : try jsonString(mode.rawValue))
                XCTAssertEqual(fields["keyword"], mode == .any ? try jsonString(query) : nil)
                XCTAssertEqual(fields["offset"], String(offset))
                if mode == .named {
                    let encoded = try XCTUnwrap(fields["custom_owner"])
                    XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(encoded.utf8)),
                                   ["type": "user", "name": "sample.account"])
                } else { XCTAssertNil(fields["custom_owner"]) }
            }
        }
        for invalid in [" ", "bad\0name", String(repeating: "x", count: 513)] {
            XCTAssertFalse(ChatDriveSearchOptions(owner: .named, ownerName: invalid).canSearch(for: "brief"))
        }
    }

    func testDriveLabelCataloguesPageIndependentlyAndRejectStaleRequests() async throws {
        let model = try await model()
        func page(_ scope: ChatDriveLabel.Scope, _ offset: Int) async throws -> ChatDriveBrowsePage {
            try await model.loadDriveLabels(scope: scope, offset: offset, channelID: 93, rootID: nil, epoch: model.accountGeneration)
        }
        let personal = try await page(.personal, 0)
        XCTAssertEqual(personal.labels.map(\.id), [.number(7), .text("label-2")])
        XCTAssertNil(DriveProtocol.lastList?["type"])
        let shared = try await page(.shared, 0)
        XCTAssertEqual(shared.labels.map(\.id), [.text("shared-1")])
        XCTAssertTrue(shared.hasMore)
        let last = try await page(.shared, 1)
        XCTAssertEqual(last.labels.map(\.id), [.text("shared-2")])
        XCTAssertFalse(last.hasMore)
        XCTAssertEqual(DriveProtocol.lastList?["type"], try jsonString("shared_label"))
        XCTAssertEqual(DriveProtocol.lastList?["offset"], "1")
        DriveProtocol.lastList = nil
        do {
            _ = try await model.loadDriveLabels(scope: .shared, offset: 0, channelID: 93, rootID: nil, epoch: model.accountGeneration - 1)
            XCTFail("Loaded a previous account’s labels")
        } catch {}
        XCTAssertNil(DriveProtocol.lastList)
    }

    func testDriveKeywordMatchesOfficialSeparatorsAndLeadingWildcards() throws {
        func keyword(_ input: String, options: ChatDriveSearchOptions = .init()) throws -> String? {
            let fields = try options.parameters(for: input)
            guard case let .string(text)? = fields["keyword"] else { return nil }
            return text
        }
        XCTAssertEqual(try keyword("  **Budget:*review   **  Q4* mid*term  "), "Budget review Q4* mid*term")
        XCTAssertEqual(try keyword("A:B:C"), "A B:C")
        XCTAssertEqual(try keyword("*日本語  **📎"), "日本語 📎")
        XCTAssertThrowsError(try keyword(" ** : * "))
        XCTAssertNil(try keyword(" ** : * ", options: .init(labels: [.init(label_id: .number(7), name: "Budget")])))
        XCTAssertThrowsError(try keyword(String(repeating: "*", count: 513), options: .init(owner: .me)))
    }

    func testCombinedDriveLabelSearchKeepsIdentifierTypesAcrossPages() async throws {
        let model = try await model()
        let personal = ChatDriveLabel(label_id: .number(7), name: "Review")
        let shared = ChatDriveLabel(label_id: .text("shared-2"), name: "Review")
        let options = ChatDriveSearchOptions(folder: .myDrive, labels: [personal, shared])
        XCTAssertTrue(options.canSearch(for: ""))
        for offset in [0, 100] {
            _ = try await model.loadDriveFiles(location: .myDrive, folderID: nil, offset: offset, channelID: 93,
                                               rootID: nil, epoch: model.accountGeneration, query: "", searchOptions: options)
            let fields = try XCTUnwrap(DriveProtocol.lastList)
            XCTAssertEqual(fields["labels"], #"[7,"shared-2"]"#)
            XCTAssertEqual(fields["method"], "search")
            XCTAssertNil(fields["label_id"])
            XCTAssertNil(fields["keyword"])
            XCTAssertEqual(fields["custom_location"], try jsonString("/mydrive"))
            XCTAssertEqual(fields["offset"], String(offset))
        }
        XCTAssertFalse(ChatDriveSearchOptions(labels: [personal, personal]).canSearch(for: ""))
        XCTAssertFalse(ChatDriveSearchOptions(labels: [.init(label_id: .number(0), name: "invalid")]).canSearch(for: ""))
        XCTAssertNil(try ChatDriveSearchOptions().parameters(for: "brief")["labels"])
    }

    func testLabelsPreserveIntegerAndOpaqueStringIdentifiers() async throws {
        let m = try await model(),page = try await m.loadDriveFiles(location:.labels,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration)
        XCTAssertEqual(page.labels.map(\.id),[.number(7),.text("label-2")])
        _ = try await m.loadDriveFiles(location:.labels,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration,labelID:.number(7));XCTAssertEqual(DriveProtocol.lastList?["method"],"list_labelled");XCTAssertEqual(DriveProtocol.lastList?["label_id"],"7")
        _ = try await m.loadDriveFiles(location:.labels,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration,labelID:.text("label-2"));XCTAssertEqual(DriveProtocol.lastList?["label_id"],"\"label-2\"")
        _ = try await m.loadDriveFiles(location:.labels,folderID:"folder-123",offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration);XCTAssertEqual(DriveProtocol.lastList?["method"],"list");XCTAssertNil(DriveProtocol.lastList?["label_id"])
    }
    func testOversizeAndEmptySearchFailBeforeListing() async throws {
        let m = try await model()
        for value in [" ",String(repeating:"x",count:513),"bad\0query"] {
            do {_ = try await m.loadDriveFiles(location:.myDrive,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration,query:value);XCTFail("Invalid search accepted")} catch {}
        }
        XCTAssertNil(DriveProtocol.lastList);XCTAssertEqual(DriveProtocol.links,0)
    }
    func testMalformedDuplicatePageFailsClosed() async throws {
        let m = try await model();DriveProtocol.duplicate = true
        do {_ = try await m.loadDriveFiles(location:.myDrive,folderID:nil,offset:0,channelID:93,rootID:nil,epoch:m.accountGeneration);XCTFail("Duplicate accepted")} catch {}
        XCTAssertEqual(DriveProtocol.links,0)
    }
}

private final class DriveProtocol:URLProtocol {
    static var allowed = true,readable = true,guest = false,encrypted = false,holdInfo = false,linkFailure = false,duplicate = false
    static var teamDisplayPath = "/Synthetic team"
    static var memberIDs:[Int64] = [10,6]
    static var unknownPeer = false,denyInvite = false,badACLReceipt = false,mutateThenError = false
    static var modified = 1000,links = 0,permissionWrites = 0,messageWrites = 0
    static var permissions:[[String:Any]] = [],lastList:[String:String]?,held:DriveProtocol?,onInfo:(()->Void)?,link = "https://drive.invalid/d/synthetic"
    static func reset() {teamDisplayPath = "/Synthetic team";memberIDs = [10,6];unknownPeer = false;denyInvite = false;badACLReceipt = false;mutateThenError = false;allowed = true;readable = true;guest = false;encrypted = false;holdInfo = false;linkFailure = false;duplicate = false;modified = 1000;links = 0;permissionWrites = 0;messageWrites = 0;permissions = [];lastList = nil;held = nil;onInfo = nil;link = "https://drive.invalid/d/synthetic"}
    static func file()->[String:Any] {["file_id":"18446744073709551619","name":"Synthetic.txt","type":"file","size":62,"modified_time":modified,"version_id":"v1","hash":"synthetic","encrypted":false,"removed":false,"transient":false,"capabilities":["can_read":readable,"can_organize":true,"can_share":true],"shared_with":permissions]}
    override class func canInit(with request:URLRequest)->Bool {request.url?.host == "drive.invalid"}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        if request.url!.lastPathComponent == "SYNO.API.Info" {finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.SynologyDrive.Share.Priv","SYNO.SynologyDrive.Labels","SYNO.Chat.Channel.Member","SYNO.SynologyDrive.Files","SYNO.SynologyDrive.TeamFolders","SYNO.SynologyDrive.Settings","SYNO.SynologyDrive.Sharing","SYNO.Chat.Admin.Setting","SYNO.Chat.User","SYNO.Chat.Channel","SYNO.Chat.Post","SYNO.Chat.Misc"].map {($0,["path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"] as [String:Any])})]);return}
        var data = request.httpBody ?? Data()
        if data.isEmpty,let stream = request.httpBodyStream {stream.open();defer {stream.close()};var b = [UInt8](repeating:0,count:2048);while stream.hasBytesAvailable {let n = stream.read(&b,maxLength:b.count);if n <= 0 {break};data.append(contentsOf:b.prefix(n))}}
        var q = URLComponents();q.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        let f = Dictionary((q.queryItems ?? []).map {($0.name,$0.value ?? "")},uniquingKeysWith:{_,last in last}),api = request.url!.lastPathComponent
        if api == "SYNO.Chat.Admin.Setting" {finish(["success":true,"data":["allow_drive_upload":Self.allowed]]);return}
        if api == "SYNO.SynologyDrive.Settings" {finish(["success":true,"data":["sharing_permission":["public_sharing":true,"internal_link_sharing":true,"invite_sharing":!Self.denyInvite,"public_force_password":false,"public_force_expiration_days":0]]]);return}
        if api == "SYNO.SynologyDrive.Share.Priv" {
            Self.lastList = f
            let rows = [["type":"user","name":"sample.account","nickname":"Sample Person"],
                        ["type":"group","name":"Sample team"], ["type":"user","name":"sample.two"],
                        ["type":"user","name":"sample.account"], ["type":"user","name":""]]
            finish(["success":true,"data":["list":rows]])
            return
        }
        if api == "SYNO.SynologyDrive.Files" {
            if f["method"] == "get" {
                if Self.holdInfo { Self.held = self; Self.onInfo?(); return }
                var item = Self.file()
                if f["path"] == #""id:team123""# {
                    item["file_id"] = "team123"
                    item["type"] = "dir"
                    item["name"] = ""
                    item["display_path"] = Self.teamDisplayPath
                }
                finish(["success":true,"data":item]);return
            }
            Self.lastList = f;let items = Self.duplicate ? [Self.file(),Self.file()] : [Self.file()];finish(["success":true,"data":["items":items,"total":(Int(f["offset"] ?? "") ?? 0)+items.count]]);return
        }
        if api == "SYNO.SynologyDrive.Labels" {
            Self.lastList = f
            let items: [[String: Any]]
            if f["type"] == #""shared_label""# {
                let id = f["offset"] == "0" ? "shared-1" : "shared-2"
                items = [["label_id": id, "name": "Shared label"]]
            } else {
                items = [["label_id": 7, "name": "Synthetic label"], ["label_id": "label-2", "name": "Second synthetic label"]]
            }
            finish(["success": true, "data": ["items": items, "total": 2]])
            return
        }
        if api == "SYNO.SynologyDrive.TeamFolders" {finish(["success":true,"data":["items":[["file_id":"team123","name":"Synthetic team","capabilities":["can_read":true,"can_organize":true,"can_share":true]]],"total":1]]);return}
        if api == "SYNO.SynologyDrive.Sharing" {
            if f["method"] == "create_link" {Self.links += 1;if Self.linkFailure {finish(["success":false,"error":["code":500]]);return};finish(["success":true,"data":["url":Self.link]]);return}
            Self.permissionWrites += 1
            if let raw = f["permissions"],let edits = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [[String:Any]] {
                for edit in edits {
                    let member = edit["member"] as? [String:Any] ?? [:],type = member["type"] as? String ?? "",uid = member["uid"] as? Int64
                    Self.permissions.removeAll {entry in (entry["type"] as? String) == type && (type != "user" || (entry["name"] as? String) == "synthetic-peer")}
                    if edit["action"] as? String == "update" && !Self.badACLReceipt {var entry:[String:Any] = ["type":type,"role":edit["role"] ?? "viewer","inherited":false];if type == "user",uid == 1001 {entry["name"] = "synthetic-peer";entry["display_name"] = "Other Peter"};Self.permissions.append(entry)}
                }
            }
            if Self.mutateThenError {finish(["success":false,"error":["code":500]]);return}
            finish(["success":true,"data":[:]]);return
        }
        if api == "SYNO.Chat.Channel.Member" {finish(["success":true,"data":["user_ids":Self.memberIDs]]);return}
        if api == "SYNO.Chat.User" {finish(["success":true,"data":["users":[["user_id":10,"username":"synthetic","dsm_uid":1000,"nickname":"Synthetic Peter","type":"human","human_type":Self.guest ? "guest" : "dsm"],["user_id":6,"username":"synthetic-peer","dsm_uid":Self.unknownPeer ? 0 : 1001,"nickname":"Other Peter","type":"human","human_type":"dsm"]]]]);return}
        if api == "SYNO.Chat.Channel" {finish(["success":true,"data":["channels":[["channel_id":93,"name":"Peter","type":"anonymous","encrypted":Self.encrypted,"unread":0,"is_joined":true]]]]);return}
        if api == "SYNO.Chat.Post" {if f["method"] == "create" {Self.messageWrites += 1};finish(["success":true,"data":["posts":[]]]);return}
        if api == "SYNO.Chat.Misc" {finish(["success":true,"data":["acls":[]]]);return}
        finish(["success":false,"error":["code":102]])
    }
    func finish(_ value:[String:Any]) {let d = try! JSONSerialization.data(withJSONObject:value);client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:d);client?.urlProtocolDidFinishLoading(self)}
    override func stopLoading() {}
}
