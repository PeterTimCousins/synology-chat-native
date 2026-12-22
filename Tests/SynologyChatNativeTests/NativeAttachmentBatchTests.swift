import XCTest
@testable import SynologyChatNative

@MainActor final class NativeAttachmentBatchTests:XCTestCase {
    private func batch(_ names:[String] = ["a.txt","b.txt","c.txt"],caption:String = "Synthetic first caption") -> NativeAttachmentBatch {
        NativeAttachmentBatch(files:names.map { URL(fileURLWithPath:"/private/tmp/"+$0) },caption:caption,channelID:93,channelTitle:"Peter",rootID:nil,encrypted:false,keyEnvelope:nil)
    }
    private func post(_ id:Int) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self,from:Data("{\"post_id\":\(id),\"channel_id\":93,\"creator_id\":10,\"message\":\"Synthetic\",\"type\":\"file\",\"create_at\":1000}".utf8))
    }
    func testModelStagingSuspendsTextSendAndVisibilityAndClearsOnContextChanges() throws {
        let model = NativeChatPreviewModel(restoreNotificationPreference:false)
        let channel = try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0}"#.utf8))
        model.channels = [channel];model.selection = 93;model.connected = true;model.liveStatus = .live;model.draft = "Synthetic caption"
        model.posts = [try post(1)]
        model.updateReadingVisibility(active:true,atBottom:true);XCTAssertNotNil(model.notificationVisibleLocation);XCTAssertTrue(model.canSend)
        let files = [URL(fileURLWithPath:"/private/tmp/synthetic.txt")]
        model.stageAttachments(files);XCTAssertNotNil(model.attachmentBatch);XCTAssertFalse(model.canSend);XCTAssertNil(model.notificationVisibleLocation)
        model.selection = 94;XCTAssertNil(model.attachmentBatch);XCTAssertEqual(model.drafts[93],"Synthetic caption")
        model.selection = 93;model.threadRoot = try post(1);model.replyDraft = "Synthetic reply"
        model.stageAttachments(files,inThread:true);XCTAssertEqual(model.attachmentBatch?.rootID,1);XCTAssertFalse(model.canReply)
        model.closeThread();XCTAssertNil(model.attachmentBatch)
        model.stageAttachments(files)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Locked","type":"private","encrypted":true,"unread":0}"#.utf8))]
        XCTAssertNil(model.attachmentBatch)
        model.channels = [channel];model.stageAttachments(files);XCTAssertNotNil(model.attachmentBatch)
        model.signOutLocally();XCTAssertNil(model.attachmentBatch);XCTAssertFalse(model.uploading)
    }

    func testReviewDeduplicatesAddsRemovesAndKeepsIndependentCaptions() {
        let batch = batch(["a.txt","a.txt","b.txt"])
        XCTAssertEqual(batch.items.count,2);XCTAssertEqual(batch.items.map(\.caption),["Synthetic first caption",""])
        let original = batch.originalCaptionItemID
        batch.caption(batch.items[1].id,text:"Second caption")
        XCTAssertFalse(batch.append([URL(fileURLWithPath:"/private/tmp/b.txt"),URL(fileURLWithPath:"/private/tmp/c.txt"),URL(string:"https://example.invalid/private")!]))
        XCTAssertEqual(batch.items.count,2)
        XCTAssertTrue(batch.append([URL(fileURLWithPath:"/private/tmp/b.txt"),URL(fileURLWithPath:"/private/tmp/c.txt")]))
        XCTAssertEqual(batch.items.count,3);XCTAssertEqual(batch.items[1].caption,"Second caption")
        batch.remove(batch.items[0].id);XCTAssertEqual(batch.items.count,2);XCTAssertEqual(batch.originalCaptionItemID,original)
        XCTAssertTrue(batch.canSend)
    }
    func testCaptionLimitBlocksWholeBatchUntilCorrected() {
        let batch = batch();let id = batch.items[1].id
        batch.caption(id,text:String(repeating:"😀",count:1001));XCTAssertFalse(batch.canSend)
        batch.caption(id,text:"Fixed");XCTAssertTrue(batch.canSend)
        for item in batch.items { batch.remove(item.id) };XCTAssertFalse(batch.canSend)
    }
    func testSharedCaptionAppliesOnlyToFilesStillToBeSent() async throws {
        let batch = batch()
        batch.caption(batch.items[1].id,text:"Separate")
        batch.setSharesCaption(true)
        XCTAssertEqual(batch.sharedCaption,"Synthetic first caption")
        batch.setSharedCaption(String(repeating:"x",count:2001));XCTAssertFalse(batch.canSend)
        batch.setSharesCaption(false);XCTAssertTrue(batch.canSend)
        XCTAssertEqual(batch.items.map(\.caption),["Synthetic first caption","Separate",""])
        batch.setSharesCaption(true);batch.setSharedCaption("Together")
        var captions:[String] = []
        await batch.run(canContinue:{ true },send:{ item in
            captions.append(item.caption)
            if captions.count == 2 { throw ChatTransferError(message:"Synthetic unknown delivery") }
            return try self.post(1)
        },received:{ _,_ in })
        XCTAssertEqual(captions,["Together","Together"])
        batch.setSharedCaption("Changed")
        await batch.run(canContinue:{ true },send:{ item in captions.append(item.caption);return try self.post(3) },received:{ _,_ in })
        XCTAssertEqual(captions,["Together","Together","Changed"])
        XCTAssertEqual(batch.items.map(\.caption),["Together","Together","Changed"])
    }
    func testSharedCaptionStaysWithTheLastFile() {
        let batch = batch(["a.txt","b.txt"]);batch.setSharesCaption(true);batch.setSharedCaption("Together")
        batch.remove(batch.items[0].id)
        XCTAssertFalse(batch.sharesCaption);XCTAssertFalse(batch.canShareCaption)
        XCTAssertEqual(batch.items.map(\.caption),["Together"])
        batch.setSharesCaption(true);XCTAssertFalse(batch.sharesCaption)
    }
    func testServerRefusalKeepsTheFileReadyWithItsReason() async throws {
        let batch = batch();var attempts = 0
        await batch.run(canContinue:{ true },send:{ _ in attempts += 1;throw ChatAPIError.server(411) },received:{ _,_ in })
        XCTAssertEqual(attempts,1,"Nothing is repeated without another request to send, and the next file would be too soon as well")
        XCTAssertEqual(batch.queuedCount,3);XCTAssertEqual(batch.unconfirmedCount,0)
        XCTAssertEqual(batch.items[0].refusal,ChatAPIError.server(411).message())
        XCTAssertEqual(batch.items[0].caption,"Synthetic first caption")
        await batch.run(canContinue:{ true },send:{ _ in attempts += 1;return try self.post(attempts) },received:{ _,_ in })
        XCTAssertTrue(batch.finished);XCTAssertNil(batch.items[0].refusal)
        let uncertain = self.batch()
        await uncertain.run(canContinue:{ true },send:{ _ in throw ChatAPIError.server(117) },received:{ _,_ in })
        XCTAssertEqual(uncertain.unconfirmedCount,1)
    }
    func testABlockedOrRefusedFileDoesNotHoldUpTheOthers() async throws {
        let batch = batch(["a.txt","b.txt","c.txt","d.txt"]);var attempts:[String] = []
        let outcome = await batch.run(canContinue:{ true },send:{ item in
            attempts.append(item.displayName)
            if item.displayName == "a.txt" { throw ChatAttachmentPreflightFailure(ChatTransferError(message:"Synthetic unreadable file.")) }
            if item.displayName == "b.txt" { throw ChatAPIError.server(409) }
            return try self.post(attempts.count)
        },received:{ _,_ in })
        XCTAssertEqual(outcome,.ended);XCTAssertEqual(attempts,["a.txt","b.txt","c.txt","d.txt"])
        XCTAssertEqual(batch.sentCount,2);XCTAssertEqual(batch.unsentCount,2);XCTAssertEqual(batch.queuedCount,1)
        await batch.run(resuming:true,canContinue:{ true },send:{ _ in XCTFail("Refused file repeated by itself");throw CancellationError() },received:{ _,_ in })
    }
    func testAConnectionFailureBeforeSendingStopsWithoutBlockingAnyFile() async throws {
        let batch = batch();var attempts = 0
        let errors:[Error] = [ChatAPIError.connection,ChatAPIError.server(119),CancellationError(),ChatAPIError.server(117),ChatAPIError.http(502),ChatAPIError.http(503),ChatAPIError.invalidResponse]
        for error in errors {
            let outcome = await batch.run(canContinue:{ true },send:{ _ in attempts += 1;throw ChatAttachmentPreflightFailure(error) },received:{ _,_ in })
            XCTAssertEqual(outcome,.halted);XCTAssertEqual(batch.queuedCount,3);XCTAssertEqual(batch.unconfirmedCount,0);XCTAssertNotNil(batch.items[0].refusal)
        }
        XCTAssertEqual(attempts,errors.count)
    }
    func testEmptyAndOversizedFilesAreFoundInTheReview() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sizes-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:folder) }
        func file(_ name:String,_ size:UInt64) throws -> URL {
            let file = folder.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.createFile(atPath:file.path,contents:nil))
            let handle = try FileHandle(forWritingTo:file);try handle.truncate(atOffset:size);try handle.close();return file
        }
        let megabyte:UInt64 = 1024*1024
        let files = [try file("empty",0),try file("exact",megabyte),try file("over",megabyte+1)]
        let batch = NativeAttachmentBatch(files:files,caption:"",channelID:93,channelTitle:"Peter",rootID:nil,encrypted:false,keyEnvelope:nil)
        XCTAssertEqual(batch.items.map(\.issue),[.empty,nil,nil],"An empty file is known at once")
        batch.sizeLimit = 0;XCTAssertEqual(batch.issueCount,1,"Zero means that there is no limit")
        batch.sizeLimit = Int64(megabyte);XCTAssertEqual(batch.items.map(\.issue),[.empty,nil,.overLimit(Int64(megabyte))])
        XCTAssertEqual(batch.queuedCount,1);XCTAssertTrue(batch.canSend)
        batch.append([try file("later",2*megabyte)]);XCTAssertEqual(batch.issueCount,3)
        let nas = try JSONDecoder().decode(ChatNASFile.self,from:Data(#"{"path":"/Synthetic/big.bin","name":"big.bin","isdir":false,"additional":{"size":99999999,"time":{"mtime":1},"perm":{"acl":{"read":true}}}}"#.utf8))
        batch.appendNAS([nas]);XCTAssertEqual(batch.issueCount,3,"The server checks its own files")
        var sent:[String] = []
        await batch.run(canContinue:{ true },send:{ sent.append($0.displayName);return try self.post(sent.count) },received:{ _,_ in })
        XCTAssertEqual(sent,["exact","big.bin"]);XCTAssertEqual(batch.unsentCount,3);XCTAssertFalse(batch.canSend)
        for item in batch.items where item.issue != nil { batch.remove(item.id) }
        XCTAssertTrue(batch.finished)

        let encrypted = NativeAttachmentBatch(files:[try file("cap",32*megabyte),try file("cap over",32*megabyte+1),files[1]],caption:"",channelID:93,channelTitle:"Peter",rootID:nil,encrypted:true,keyEnvelope:"key")
        XCTAssertEqual(encrypted.items.map(\.issue),[nil,.overEncryptedLimit,nil])
        encrypted.sizeLimit = Int64(megabyte)
        XCTAssertEqual(encrypted.items.last?.issue,.overLimit(Int64(megabyte)),"Encryption adds to the size that the server sees")
    }
    func testSequentialReceiptsPreserveOrderAndDoNotRepeatFirstCaption() async throws {
        let batch = batch();var names:[String] = [];var captions:[String] = [];var receipts:[Int64] = []
        batch.caption(batch.items[1].id,text:"Synthetic second caption")
        await batch.run(canContinue:{ true },send:{ item in
            XCTAssertTrue(batch.sending)
            let count = batch.items.count;batch.remove(item.id);batch.caption(item.id,text:"Must not mutate active batch")
            XCTAssertEqual(batch.items.count,count)
            names.append(item.displayName);captions.append(item.caption)
            return try self.post(names.count)
        },received:{ post,_ in receipts.append(post.id) })
        XCTAssertEqual(names,["a.txt","b.txt","c.txt"]);XCTAssertEqual(captions,["Synthetic first caption","Synthetic second caption",""])
        XCTAssertEqual(receipts,[1,2,3]);XCTAssertTrue(batch.finished);XCTAssertEqual(batch.sentCount,3);XCTAssertFalse(batch.sending)
    }
    func testFailureStopsQueueAndContinueNeverRetriesConfirmedOrAmbiguousFiles() async throws {
        let batch = batch();var attempts:[String] = []
        await batch.run(canContinue:{ true },send:{ item in
            attempts.append(item.displayName)
            if attempts.count == 2 { throw ChatTransferError(message:"Synthetic unknown delivery") }
            return try self.post(1)
        },received:{ _,_ in })
        XCTAssertEqual(attempts,["a.txt","b.txt"]);XCTAssertEqual(batch.sentCount,1);XCTAssertEqual(batch.unconfirmedCount,1);XCTAssertEqual(batch.queuedCount,1)
        await batch.run(canContinue:{ true },send:{ item in attempts.append(item.displayName);return try self.post(3) },received:{ _,_ in })
        XCTAssertEqual(attempts,["a.txt","b.txt","c.txt"]);XCTAssertEqual(batch.sentCount,2);XCTAssertEqual(batch.unconfirmedCount,1);XCTAssertFalse(batch.finished);XCTAssertFalse(batch.canSend)
    }
    func testCancellationKeepsUnattemptedFilesAndDoesNotStartNextUpload() async throws {
        let batch = batch();var pending:CheckedContinuation<ChatPost,Error>?
        var attempts = 0
        let task = Task { await batch.run(canContinue:{ true },send:{ _ in attempts += 1;return try await withCheckedThrowingContinuation { pending = $0 } },received:{ _,_ in }) }
        while pending == nil { await Task.yield() }
        task.cancel();pending?.resume(throwing:CancellationError());await task.value
        XCTAssertEqual(attempts,1);XCTAssertEqual(batch.unconfirmedCount,1);XCTAssertEqual(batch.queuedCount,2);XCTAssertFalse(batch.sending)
    }
    func testDestinationOrSessionInvalidationPreventsAnyFurtherQueuedUpload() async throws {
        let batch = batch();var valid = true;var receipts = 0
        await batch.run(canContinue:{ valid },send:{ _ in valid = false;return try self.post(1) },received:{ _,_ in receipts += 1 })
        XCTAssertEqual(receipts,1);XCTAssertEqual(batch.sentCount,1);XCTAssertEqual(batch.queuedCount,2)
    }
    func testConfirmedReceiptSurvivesCancellationRaceButNextFileDoesNotStart() async throws {
        let batch = batch();var pending:CheckedContinuation<ChatPost,Error>?
        var receipts:[Int64] = []
        let task = Task { await batch.run(canContinue:{ true },send:{ _ in try await withCheckedThrowingContinuation { pending = $0 } },received:{ post,_ in receipts.append(post.id) }) }
        while pending == nil { await Task.yield() }
        task.cancel();pending?.resume(returning:try post(1));await task.value
        XCTAssertEqual(receipts,[1]);XCTAssertEqual(batch.sentCount,1);XCTAssertEqual(batch.queuedCount,2)
    }
}
