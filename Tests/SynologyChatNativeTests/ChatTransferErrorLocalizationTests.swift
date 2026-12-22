import Foundation
import XCTest
@testable import SynologyChatNative

final class ChatTransferErrorLocalizationTests:XCTestCase {
    private func bundle(english:[String:String]?,german:[String:String]?) throws -> Bundle {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-transfer-localization-"+UUID().uuidString+".bundle")
        let resources = root.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at:resources,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        try PropertyListSerialization.data(fromPropertyList:["CFBundleIdentifier":"synthetic.transfer."+UUID().uuidString,"CFBundlePackageType":"BNDL","CFBundleDevelopmentRegion":"en"],format:.xml,options:0).write(to:root.appendingPathComponent("Contents/Info.plist"))
        for (language,values) in [("en",english),("de",german)] {
            guard let values else { continue }
            let directory = resources.appendingPathComponent(language+".lproj")
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
            try PropertyListSerialization.data(fromPropertyList:values,format:.xml,options:0).write(to:directory.appendingPathComponent("Localizable.strings"))
        }
        return try XCTUnwrap(Bundle(url:root))
    }
    func testInterfaceKeyUsesSelectedCatalogAndExplicitEnglishFallback() throws {
        let resources = try bundle(english:["Transfer status":"English status","English only":"English fallback"],german:["Transfer status":"Übertragungsstatus"])
        XCTAssertEqual(ChatTransferError(interfaceKey:"Transfer status").localizedMessage(language:.german,bundle:resources),"Übertragungsstatus")
        XCTAssertEqual(ChatTransferError(interfaceKey:"English only").localizedMessage(language:.german,bundle:resources),"English fallback")
    }
    func testVerbatimMessagesNeverBecomeLookupKeysOrChangeUTF8() throws {
        let resources = try bundle(english:["Transfer status":"English status"],german:["Transfer status":"TRANSLATED"])
        for text in ["Transfer status","User %@ %n 100% 日本語 cafe\u{301}","\"quoted\"\nraw server response"] {
            let error = ChatTransferError(message:text)
            XCTAssertTrue(error.localizedMessage(language:.german,bundle:resources).utf8.elementsEqual(text.utf8))
            XCTAssertTrue(try XCTUnwrap(error.errorDescription).utf8.elementsEqual(text.utf8))
        }
    }
    func testDeliveryReviewIsIndependentOfTranslatedOrVerbatimProse() throws {
        let resources = try bundle(english:["Review status":"Needs review","Safe status":"Choose file"],german:["Review status":"Confirmed successfully","Safe status":"Delivery could not be confirmed"])
        let uncertain = ChatTransferError(interfaceKey:"Review status",deliveryNeedsReview:true)
        let safe = ChatTransferError(interfaceKey:"Safe status")
        XCTAssertEqual(uncertain.localizedMessage(language:.german,bundle:resources),"Confirmed successfully")
        XCTAssertTrue(uncertain.deliveryNeedsReview)
        XCTAssertEqual(safe.localizedMessage(language:.german,bundle:resources),"Delivery could not be confirmed")
        XCTAssertFalse(safe.deliveryNeedsReview)
        XCTAssertTrue(ChatTransferError(message:"Confirmed successfully",deliveryNeedsReview:true).deliveryNeedsReview)
        XCTAssertFalse(ChatTransferError(message:"Delivery could not be confirmed").deliveryNeedsReview)
    }
    func testObjectArgumentIsVerbatimWhenTranslationReordersIt() throws {
        let resources = try bundle(english:["Unknown or unavailable command /%@. Your draft is kept.":"Unknown or unavailable command /%@. Your draft is kept."],german:["Unknown or unavailable command /%@. Your draft is kept.":"%1$@: unbekannter Befehl"])
        let name = "command %@ %n 100% 日本語 cafe\u{301}"
        let error = ChatTransferError(interfaceKey:"Unknown or unavailable command /%@. Your draft is kept.",argument:name)
        XCTAssertTrue(error.localizedMessage(language:.german,bundle:resources).utf8.elementsEqual((name+": unbekannter Befehl").utf8))
        XCTAssertEqual(error.localizedMessage(language:.french,bundle:resources),"Unknown or unavailable command /"+name+". Your draft is kept.")
        XCTAssertFalse(error.deliveryNeedsReview)
    }
    func testSystemSelectionAndMissingCatalogNeverBorrowAnotherLanguage() throws {
        let resources = try bundle(english:nil,german:["Transfer status":"Übertragungsstatus"])
        let error = ChatTransferError(interfaceKey:"Transfer status")
        XCTAssertEqual(error.localizedMessage(language:.system,preferredLanguages:["de-AT"],bundle:resources),"Übertragungsstatus")
        XCTAssertEqual(error.localizedMessage(language:.french,bundle:resources),"Transfer status")
        XCTAssertEqual(error.localizedMessage(language:.english,bundle:resources),"Transfer status")
    }
    func testShippedEnglishWarningIsARealResourceAndPreservesUncertainty() throws {
        let key = "Upload delivery could not be confirmed. Check the conversation before uploading again."
        let english = try XCTUnwrap(Bundle(url:XCTUnwrap(NativeLocalizedStrings.resourceBundle.url(forResource:"en",withExtension:"lproj"))))
        XCTAssertEqual(english.localizedString(forKey:key,value:"MISSING",table:"Localizable"),key)
        let error = ChatTransferError(interfaceKey:"Upload delivery could not be confirmed. Check the conversation before uploading again.",deliveryNeedsReview:true)
        XCTAssertEqual(error.localizedMessage(language:.english),key)
        XCTAssertTrue(error.deliveryNeedsReview)
    }
    func testShippedCommandTemplatePreservesArgumentAndLocalizedErrorPresentation() {
        let name = "synthetic%@%n日本語"
        let error = ChatTransferError(interfaceKey:"Unknown or unavailable command /%@. Your draft is kept.",argument:name)
        XCTAssertEqual(error.localizedMessage(language:.english),"Unknown or unavailable command /"+name+". Your draft is kept.")
        XCTAssertEqual(error.errorDescription,error.message)
    }
    func testChannelValidationUsesSelectedLanguageWithoutChangingInputRules() throws {
        let missing = "Enter a channel name."
        let invalid = "Use a channel name of up to 64 characters without spaces or reserved punctuation. Hyphens are allowed."
        let purpose = "Keep the channel purpose within 256 characters."
        let resources = try bundle(english:[missing:missing,invalid:invalid,purpose:purpose],german:[missing:"synthetic translated missing",invalid:"synthetic translated invalid",purpose:"synthetic translated purpose"])
        XCTAssertEqual(ChatNamedChannelInput.validationError(name:" \n",purpose:"",language:.german,bundle:resources),"synthetic translated missing")
        for name in ["space name","reserved/name",String(repeating:"🙂",count:33)] {
            XCTAssertEqual(ChatNamedChannelInput.validationError(name:name,purpose:"",language:.german,bundle:resources),"synthetic translated invalid")
        }
        XCTAssertEqual(ChatNamedChannelInput.validationError(name:"valid-name",purpose:String(repeating:"a",count:257),language:.german,bundle:resources),"synthetic translated purpose")
        XCTAssertNil(ChatNamedChannelInput.validationError(name:String(repeating:"🙂",count:32),purpose:String(repeating:"a",count:256),language:.german,bundle:resources))
        XCTAssertEqual(ChatNamedChannelInput.validationError(name:"",purpose:"",language:.french,bundle:resources),missing)
    }
    func testCreatedChannelWarningKeepsExactIDAcrossTranslatedSentenceAndEnglishFallback() throws {
        let key = "Channel %lld was created, but joining or loading it could not be confirmed. Check it in Synology Chat before creating another channel."
        let resources = try bundle(english:[key:key],german:[key:"synthetic warning, channel %1$lld"])
        let error = ChatChannelCreatedError(channelID:9_223_372_036_854_775_807)
        XCTAssertEqual(error.localizedMessage(language:.german,bundle:resources),"synthetic warning, channel 9223372036854775807")
        XCTAssertEqual(error.localizedMessage(language:.french,bundle:resources),"Channel 9223372036854775807 was created, but joining or loading it could not be confirmed. Check it in Synology Chat before creating another channel.")
        XCTAssertEqual(error.channelID,Int64.max)
        XCTAssertEqual(error.errorDescription,error.localizedMessage())
    }
    func testTypedValidationFailuresTranslateWithoutChangingTheirCases() throws {
        let crypto = "The encrypted content has an invalid format."
        let password = "The encryption passwords do not match."
        let range = "The server returned an invalid media range response."
        let resources = try bundle(english:[crypto:crypto,password:password,range:range],german:[crypto:"synthetic encoding",password:"synthetic mismatch",range:"synthetic range"])
        do {
            _ = try ChatContentCrypto.decodeBase64("not base64 %@ 日本語")
            XCTFail("Malformed ciphertext must remain rejected")
        } catch let error as ChatCryptoError {
            guard case .invalidEncoding = error else { return XCTFail("Error case changed") }
            XCTAssertEqual(error.message(language:.german,bundle:resources),"synthetic encoding")
            XCTAssertEqual(error.message(language:.french,bundle:resources),crypto)
            XCTAssertEqual(error.errorDescription,error.message())
        }
        do {
            try ChatEncryptionManagement.validatePassphrase("synthetic password",confirmation:"different password")
            XCTFail("Mismatched confirmation must remain rejected")
        } catch let error as ChatEncryptionManagement.Failure {
            XCTAssertEqual(error,.confirmationMismatch)
            XCTAssertEqual(error.message(language:.german,bundle:resources),"synthetic mismatch")
            XCTAssertEqual(error.message(language:.french,bundle:resources),password)
            XCTAssertEqual(error.errorDescription,error.message())
        }
        do {
            _ = try ChatMediaByteRange(offset:-1,length:1,total:1)
            XCTFail("Invalid range must remain rejected")
        } catch let error as ChatMediaRangeReadError {
            XCTAssertEqual(error,.invalidResponse)
            XCTAssertEqual(error.message(language:.german,bundle:resources),"synthetic range")
            XCTAssertEqual(error.message(language:.french,bundle:resources),range)
            XCTAssertEqual(error.errorDescription,error.message())
        }
    }
    @MainActor func testSavedFileErrorsTranslateWithoutOpeningUnavailableOrChangedFilesOrRetryingFailure() async throws {
        let unavailable = "This downloaded file is no longer available as a regular local file. Save it again before opening it."
        let changed = "This downloaded file changed while you were reviewing it. Review it again before opening it."
        let failed = "This downloaded file could not be opened on this Mac."
        let resources = try bundle(english:[unavailable:unavailable,changed:changed,failed:failed],german:[unavailable:"synthetic missing",changed:"synthetic changed",failed:"synthetic opened successfully"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-localized-file-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        addTeardownBlock { try? FileManager.default.removeItem(at:directory) }
        for mode in 0...2 {
            let file = directory.appendingPathComponent("file-\(mode).txt")
            if mode != 0 { try Data("synthetic original".utf8).write(to:file) }
            let coordinator = ChatSavedFileOpening();var confirmations = 0,opens = 0
            do {
                _ = try await coordinator.request(url:file,checkCurrent:{},confirm:{ _ in
                    confirmations += 1
                    if mode == 1 {
                        do { try Data("synthetic changed content".utf8).write(to:file,options:.atomic) }
                        catch { XCTFail("Synthetic file replacement failed: \(error)") }
                    }
                    return .open
                },open:{ _ in opens += 1;return false },reveal:{ _ in XCTFail("No reveal requested") })
                XCTFail("Failed opening must remain an error")
            } catch let error as ChatSavedFileOpeningError {
                XCTAssertEqual(error,mode == 0 ? .unavailable : mode == 1 ? .changed : .couldNotOpen)
                XCTAssertEqual(error.message(language:.german,bundle:resources),mode == 0 ? "synthetic missing" : mode == 1 ? "synthetic changed" : "synthetic opened successfully")
                XCTAssertEqual(error.message(language:.french,bundle:resources),mode == 0 ? unavailable : mode == 1 ? changed : failed)
                XCTAssertEqual(error.errorDescription,error.message())
            }
            XCTAssertEqual(confirmations,mode == 0 ? 0 : 1)
            XCTAssertEqual(opens,mode == 2 ? 1 : 0)
            XCTAssertFalse(coordinator.busy)
        }
    }
    @MainActor func testGuestWarningsTranslateWholeSentencesWhilePendingReceiptBlocksRedispatch() async throws {
        let prefixes = [504:"Synology Chat reported that guest access is disabled. ",520:"Synology Chat reported an existing guest registration for this email. ",521:"Synology Chat reported a problem with its invitation email settings. ",999:""]
        let warning = "The guest request may have reached Synology Chat. Its pending result was saved. Refresh to check the registrations; no request will be retried automatically."
        let english = Dictionary(uniqueKeysWithValues:prefixes.values.map { ($0+warning,$0+warning) })
        // Deliberately misleading prose cannot clear a receipt or permit a retry.
        let german = Dictionary(uniqueKeysWithValues:prefixes.map { ($0.value+warning,"synthetic confirmed \($0.key)") })
        let resources = try bundle(english:english,german:german)
        let channel = try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":96,"name":"Synthetic","type":"private","encrypted":false,"is_joined":true,"unread":0}"#.utf8))
        let before = ChatChannelGuestsSnapshot(channel:channel,policy:.init(allow_guest:true),guests:[],accountGeneration:4)
        for code in prefixes.keys.sorted() {
            let actions = ChatGuestManagement();actions.activate(scope:String(repeating:"a",count:64))
            var writes = 0
            let change = ChatGuestChange.invite(email:"synthetic@example.invalid",expireAt:0,language:"enu")
            do {
                _ = try await actions.perform(change,original:before,read:{ before },dispatch:{ _ in writes += 1;throw ChatAPIError.server(code) },check:{})
                XCTFail("Lost request outcome must retain its warning")
            } catch let error as ChatTransferError {
                XCTAssertEqual(error.localizedMessage(language:.german,bundle:resources),"synthetic confirmed \(code)")
                XCTAssertEqual(error.localizedMessage(language:.english),try XCTUnwrap(prefixes[code])+warning)
                XCTAssertFalse(error.deliveryNeedsReview,"Guest recovery uses its existing pending journal, not upload delivery flags")
            }
            XCTAssertEqual(writes,1);XCTAssertNotNil(actions.pending[96]);XCTAssertFalse(actions.busy)
            do {
                _ = try await actions.perform(change,original:before,read:{ before },dispatch:{ _ in writes += 1 },check:{})
                XCTFail("Pending outcome must block a second dispatch")
            } catch { }
            XCTAssertEqual(writes,1);XCTAssertNotNil(actions.pending[96])
        }
    }
    func testSearchEntityErrorsTranslateWholeSentencesAndKeepEnteredNamesVerbatim() throws {
        let kinds = [("from:","author"),("in:","conversation"),("@","person")]
        let entered = "synthetic %@ %n 100% 日本語 cafe\u{301}"
        let quoted = String(decoding:try JSONEncoder().encode(entered),as:UTF8.self)
        var english:[String:String] = [:],german:[String:String] = [:]
        for (_,kind) in kinds {
            let missing = "No available \(kind) matches “%@”."
            let ambiguous = "That \(kind) name is ambiguous. Select a suggestion or use its unique name."
            english[missing] = missing;english[ambiguous] = ambiguous
            german[missing] = "%1$@: synthetic translated \(kind) missing"
            german[ambiguous] = "synthetic translated \(kind) ambiguous"
        }
        let resources = try bundle(english:english,german:german)
        func failure(_ query:String,entities:[ChatSearchEntity]) throws -> ChatTransferError {
            do {
                _ = try ChatSearchQuery.parse(query,users:entities,channels:entities)
                XCTFail("Unavailable or ambiguous identities must not become a broad keyword search")
                throw ChatAPIError.invalidResponse
            } catch let error as ChatTransferError { return error }
        }
        for (prefix,kind) in kinds {
            let missing = try failure(prefix+quoted,entities:[])
            XCTAssertTrue(missing.localizedMessage(language:.german,bundle:resources).utf8.elementsEqual((entered+": synthetic translated \(kind) missing").utf8))
            XCTAssertEqual(missing.localizedMessage(language:.english),"No available \(kind) matches “\(entered)”.")
            XCTAssertFalse(missing.deliveryNeedsReview)
            let duplicates = [ChatSearchEntity(id:1,label:entered,aliases:[entered]),ChatSearchEntity(id:2,label:entered,aliases:[entered])]
            let ambiguous = try failure(prefix+quoted,entities:duplicates)
            XCTAssertEqual(ambiguous.localizedMessage(language:.german,bundle:resources),"synthetic translated \(kind) ambiguous")
            XCTAssertEqual(ambiguous.localizedMessage(language:.english),"That \(kind) name is ambiguous. Select a suggestion or use its unique name.")
            XCTAssertFalse(ambiguous.deliveryNeedsReview)
        }
    }
}
