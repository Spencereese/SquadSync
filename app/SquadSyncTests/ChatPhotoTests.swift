import XCTest
@testable import SquadSync

/// Photo messages (0034 bucket + 0035 column): the pure rules. Foundation only,
/// so these also run in the Linux harness.
final class ChatPhotoRulesTests: XCTestCase {
    private let squad = UUID(uuidString: "00000000-0000-0000-0000-00000000AB10")!
    private let message = UUID(uuidString: "00000000-0000-0000-0000-00000000CD20")!

    func testFittedKeepsTheAspectAndCapsTheLongEdge() {
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 4032, height: 3024) == (2048, 1536))
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 3024, height: 4032) == (1536, 2048))
        // A tall screenshot: the long edge is the height.
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 1179, height: 2556) == (945, 2048))
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 8000, height: 8000) == (2048, 2048))
        // Never scaled up.
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 800, height: 600) == (800, 600))
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 2048, height: 10) == (2048, 10))
        // A sliver never rounds to zero.
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 20000, height: 1) == (2048, 1))
        XCTAssertTrue(ChatPhotoSizing.fitted(width: 0, height: 100) == (0, 0))
    }

    func testFittedNeverPassesTheLimitAfterRounding() {
        for width in stride(from: 2049, through: 9000, by: 397) {
            for height in stride(from: 1, through: 9000, by: 811) {
                let size = ChatPhotoSizing.fitted(width: width, height: height)
                XCTAssertLessThanOrEqual(max(size.width, size.height), 2048, "\(width)x\(height)")
                XCTAssertGreaterThanOrEqual(min(size.width, size.height), 1)
            }
        }
    }

    func testASinglePhotoIsDrawnAtItsShapeWithinLimits() {
        let landscape = ChatAttachment(path: "p", width: 1600, height: 900, bytes: 1)
        let size = ChatPhotoSizing.single(landscape, maxWidth: 240, maxHeight: 320)
        XCTAssertEqual(size.width, 240)
        XCTAssertEqual(size.height, 135)
        let portrait = ChatAttachment(path: "p", width: 900, height: 1600, bytes: 1)
        let tall = ChatPhotoSizing.single(portrait, maxWidth: 240, maxHeight: 320)
        XCTAssertEqual(tall.height, 320)
        XCTAssertEqual(tall.width, 180)
        // A very tall screenshot is cropped to 9:16, a panorama to 16:9.
        let sliver = ChatAttachment(path: "p", width: 500, height: 5000, bytes: 1)
        XCTAssertEqual(ChatPhotoSizing.displayAspect(sliver), 9.0 / 16.0, accuracy: 0.0001)
        let panorama = ChatAttachment(path: "p", width: 8000, height: 1000, bytes: 1)
        XCTAssertEqual(ChatPhotoSizing.displayAspect(panorama), 16.0 / 9.0, accuracy: 0.0001)
        XCTAssertEqual(ChatPhotoSizing.gridColumns(count: 1), 1)
        XCTAssertEqual(ChatPhotoSizing.gridColumns(count: 3), 2)
        XCTAssertEqual(ChatPhotoSizing.gridRows(count: 2), 1)
        XCTAssertEqual(ChatPhotoSizing.gridRows(count: 4), 2)
    }

    func testObjectPathsAreLowerCaseGroupThenMessageThenIndex() {
        XCTAssertEqual(
            ChatPhotoPath.object(squadId: squad, messageId: message, index: 2),
            "00000000-0000-0000-0000-00000000ab10/00000000-0000-0000-0000-00000000cd20/2.jpg"
        )
        let photos = (0..<6).map { ChatPhotoEncoded(jpeg: Data(repeating: 1, count: 10 + $0), width: 100 + $0, height: 50) }
        let attachments = ChatPhotoPath.attachments(squadId: squad, messageId: message, photos: photos)
        XCTAssertEqual(attachments.count, 4, "Four at most")
        XCTAssertEqual(attachments.map(\.path).map { String($0.suffix(5)) }, ["0.jpg", "1.jpg", "2.jpg", "3.jpg"])
        XCTAssertEqual(attachments[1].bytes, 11)
        XCTAssertEqual(attachments[1].width, 101)
        XCTAssertEqual(attachments[1].mime, "image/jpeg")
    }

    func testTheShapeRulesMatchTheServerGuard() {
        func list(_ count: Int) -> [ChatAttachment] {
            (0..<count).map { ChatAttachment(path: ChatPhotoPath.object(squadId: squad, messageId: message, index: $0), width: 10, height: 10, bytes: 10) }
        }
        XCTAssertNil(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: list(1)))
        XCTAssertNil(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: list(4)))
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: list(0)), "sq8_photo_shape")
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: list(5)), "sq8_photo_shape")
        // Another message's folder, out of order, wrong type, bad sizes.
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: UUID(), attachments: list(1)), "sq8_photo_shape")
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: list(2).reversed()), "sq8_photo_shape")
        var png = list(1)[0]
        png.mime = "image/png"
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: [png]), "sq8_photo_shape")
        let path = ChatPhotoPath.object(squadId: squad, messageId: message, index: 0)
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: [ChatAttachment(path: path, width: 0, height: 10, bytes: 10)]), "sq8_photo_shape")
        XCTAssertEqual(ChatPhotoPath.problem(squadId: squad, messageId: message, attachments: [ChatAttachment(path: path, width: 10, height: 10, bytes: ChatPhotoPath.maxBytes + 1)]), "sq8_photo_shape")
    }

    func testStorageAnswersAreRecognised() {
        XCTAssertTrue(ChatPhotoPath.isDuplicate("The resource already exists"))
        XCTAssertTrue(ChatPhotoPath.isDuplicate("Duplicate"))
        XCTAssertFalse(ChatPhotoPath.isDuplicate("new row violates row-level security policy"))
        XCTAssertTrue(ChatPhotoPath.isMissingBucket("Bucket not found"))
    }

    func testCaptionPlaceholderAndQuotes() {
        XCTAssertEqual(ChatPhotoCopy.body(caption: "  "), "📷 Photo")
        XCTAssertEqual(ChatPhotoCopy.body(caption: " gg \n"), "gg")
        XCTAssertNil(ChatPhotoCopy.caption(body: "📷 Photo"))
        XCTAssertEqual(ChatPhotoCopy.caption(body: "gg"), "gg")
        XCTAssertEqual(ChatPhotoCopy.quote(body: "📷 Photo", count: 1), "Photo")
        XCTAssertEqual(ChatPhotoCopy.quote(body: "gg", count: 1), "Photo: gg")
        XCTAssertEqual(ChatPhotoCopy.quote(body: "📷 Photo", count: 3), "3 photos")
        XCTAssertEqual(ChatPhotoCopy.spoken(sender: "Alex", body: "gg", count: 1, time: "9:41 PM"), "Alex, Photo, gg, 9:41 PM")
        XCTAssertEqual(ChatPhotoCopy.spoken(sender: "You", body: "📷 Photo", count: 2, time: "9:41 PM"), "You, 2 photos, 9:41 PM")
        XCTAssertEqual(ChatPhotoCopy.body(caption: String(repeating: "a", count: 1500)).count, ChatPhotoCopy.captionLimit)
        XCTAssertEqual(ChatPhotoCopy.uploading(done: 0, total: 1), "Uploading…")
        XCTAssertEqual(ChatPhotoCopy.uploading(done: 1, total: 3), "Uploading 2 of 3…")
        XCTAssertEqual(ChatPhotoCopy.uploading(done: 3, total: 3), "Uploading 3 of 3…")
    }

    func testUploadProgressSkipsWhatsStored() {
        var upload = ChatPhotoUpload(phase: .uploading, total: 3)
        XCTAssertEqual(upload.pending, [0, 1, 2])
        XCTAssertEqual(upload.percent, 0)
        upload.markStored(0)
        upload.markStored(0)
        XCTAssertEqual(upload.done, 1)
        XCTAssertEqual(upload.percent, 33)
        XCTAssertEqual(upload.pending, [1, 2])
        upload.phase = .failed
        XCTAssertEqual(upload.pending, [1, 2], "Retry picks up after what's stored")
        upload.markStored(1)
        upload.markStored(2)
        upload.phase = .finishing
        XCTAssertEqual(upload.fraction, 1)
        XCTAssertTrue(upload.pending.isEmpty)
    }

    func testLoadSummary() {
        XCTAssertEqual(ChatPhotoLoad.summary([.loaded, .loaded]), "Loaded")
        XCTAssertEqual(ChatPhotoLoad.summary([.loaded, nil]), "Loading")
        XCTAssertEqual(ChatPhotoLoad.summary([.loading, .failed]), "Didn't load")
        XCTAssertEqual(ChatPhotoLoad.summary([]), "Loading")
    }

    func testRefusals() {
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.notSetUp(.messages)), .unavailable)
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.rejected("Could not find the 'attachments' column of 'sq8_messages' in the schema cache")), .unavailable)
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.rejected("new row for relation \"sq8_messages\" violates check constraint \"sq8_messages_kind\"")), .unavailable)
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.rejected("Bucket not found")), .unavailable)
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.rejected("sq8_photo_upload_missing")), .uploadMissing)
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.rejected("sq8_photo_shape")), .shape)
        XCTAssertNil(ChatPhotoRefusal.from(BackendFailure.reconnecting))
        XCTAssertNil(ChatPhotoRefusal.from(BackendFailure.rejected("Debug send failed.")))
    }

    func testSignedURLCacheReusesUntilNearExpiry() {
        var cache = ChatSignedURLCache()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let url = URL(string: "https://x.supabase.co/storage/v1/object/sign/b/p?token=t")!
        XCTAssertNil(cache.url(for: "p", now: start))
        cache.store(url, for: "p", signedAt: start)
        XCTAssertEqual(cache.url(for: "p", now: start.addingTimeInterval(50 * 60)), url)
        XCTAssertNil(cache.url(for: "p", now: start.addingTimeInterval(56 * 60)), "Signed again 5 minutes before it expires")
        XCTAssertEqual(cache.missing(["p", "q"], now: start), ["q"])
        cache.forget("p")
        XCTAssertNil(cache.url(for: "p", now: start))
        let base = URL(string: "https://x.supabase.co/")!
        XCTAssertEqual(ChatSignedURLCache.absolute(base: base, signed: "/object/sign/sq8-chat-media/a/b/0.jpg?token=t")?.absoluteString,
                       "https://x.supabase.co/storage/v1/object/sign/sq8-chat-media/a/b/0.jpg?token=t")
        XCTAssertEqual(ChatSignedURLCache.absolute(base: base, signed: "https://cdn.example/x")?.absoluteString, "https://cdn.example/x")
    }
}

/// The photo payload on the wire and on disk, and how the thread treats it.
final class ChatPhotoPayloadTests: XCTestCase {
    private let squad = ChatSeed.squadId
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let at = Date(timeIntervalSince1970: 1_800_000_000)

    private func photo(_ id: UUID = UUID(), count: Int = 2, body: String = "📷 Photo") -> RemoteMessage {
        let attachments = (0..<count).map {
            ChatAttachment(path: ChatPhotoPath.object(squadId: squad, messageId: id, index: $0), width: 2048, height: 1536, bytes: 400_000)
        }
        return RemoteMessage(id: id, squadId: squad, senderId: me, body: body, sentAt: at, kind: .photo, attachments: attachments)
    }

    func testAPhotoSendNamesKindAndAttachmentsAndATextSendNamesNeither() throws {
        let message = photo()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: BackendJSON.encoder.encode(message)) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "photo")
        let items = try XCTUnwrap(json["attachments"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items[0].keys), ["path", "width", "height", "bytes", "mime"])
        XCTAssertEqual(items[1]["path"] as? String, message.attachments[1].path)
        XCTAssertNil(json["bump_of_id"])
        let text = RemoteMessage(id: UUID(), squadId: squad, senderId: me, body: "hi", sentAt: at)
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: BackendJSON.encoder.encode(text)) as? [String: Any])
        XCTAssertNil(plain["attachments"], "An old-style send never names the column")
        XCTAssertNil(plain["kind"])
    }

    func testDecodingAPhotoRowAndTolerantReads() throws {
        let id = UUID()
        let path = ChatPhotoPath.object(squadId: squad, messageId: id, index: 0)
        let row = """
        [{"id":"\(id)","squad_id":"\(squad)","sender_id":"\(me)","body":"gg","sent_at":"2026-11-29T22:00:00.123456+00:00","kind":"photo",
          "attachments":[{"path":"\(path)","width":1600,"height":900,"bytes":12345,"mime":"image/jpeg"}]}]
        """
        let decoded = try BackendJSON.decoder.decode([RemoteMessage].self, from: Data(row.utf8))
        XCTAssertEqual(decoded.first?.kind, .photo)
        XCTAssertEqual(decoded.first?.attachments.first?.width, 1600)
        XCTAssertEqual(decoded.first?.entry().attachments.count, 1)
        // A photo row read without its attachments (the column not selected) is plain text.
        let bare = """
        [{"id":"\(id)","squad_id":"\(squad)","sender_id":"\(me)","body":"📷 Photo","sent_at":"2026-11-29T22:00:00Z","kind":"photo"}]
        """
        XCTAssertEqual(try BackendJSON.decoder.decode([RemoteMessage].self, from: Data(bare.utf8)).first?.kind, .text)
        // A malformed list doesn't fail the page.
        let broken = """
        [{"id":"\(id)","squad_id":"\(squad)","sender_id":"\(me)","body":"x","sent_at":"2026-11-29T22:00:00Z","kind":"photo","attachments":"nope"}]
        """
        XCTAssertEqual(try BackendJSON.decoder.decode([RemoteMessage].self, from: Data(broken.utf8)).first?.attachments, [])
    }

    func testARealtimeRecordCarriesThePhotos() {
        let id = UUID()
        let path = ChatPhotoPath.object(squadId: squad, messageId: id, index: 0)
        let record: [String: Any] = [
            "id": id.uuidString, "squad_id": squad.uuidString, "sender_id": me.uuidString,
            "body": "📷 Photo", "sent_at": "2026-11-29T22:00:00Z", "kind": "photo",
            "attachments": [["path": path, "width": 10, "height": 20, "bytes": 30, "mime": "image/jpeg"]]
        ]
        let message = RemoteMessage(record: record)
        XCTAssertEqual(message?.kind, .photo)
        XCTAssertEqual(message?.attachments.first?.path, path)
        var noList = record
        noList["attachments"] = NSNull()
        XCTAssertEqual(RemoteMessage(record: noList)?.kind, .text)
    }

    func testTheOutboxKeepsPhotosAndAnOldFileStillReads() throws {
        let message = photo(count: 3, body: "caption")
        let item = OutboxItem(message)
        XCTAssertEqual(item.kind, .photo)
        let data = try JSONEncoder().encode(item)
        let back = try JSONDecoder().decode(OutboxItem.self, from: data)
        XCTAssertEqual(back.message, message)
        // A photo with no attachments isn't a photo.
        XCTAssertNil(OutboxItem(id: UUID(), squadId: squad, senderId: me, body: "x", createdAt: at, kind: .photo, attachments: []).kind)
        // A file from before photos.
        let old = #"{"id":"\#(UUID())","squadId":"\#(squad)","senderId":"\#(me)","body":"hi","createdAt":1800000000}"#
        let decoded = try JSONDecoder().decode(OutboxItem.self, from: Data(old.utf8))
        XCTAssertNil(decoded.attachments)
        XCTAssertEqual(decoded.message.kind, .text)
    }

    func testOutboxMediaSitsBesideTheFileAndGoesWithTheMessage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("photo-outbox-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = ChatOutbox(directory: directory)
        let message = photo(count: 2)
        outbox.add(OutboxItem(message))
        outbox.saveMedia([Data([1, 2, 3]), Data([4, 5])], messageId: message.id)
        XCTAssertEqual(outbox.loadMedia(messageId: message.id, index: 1), Data([4, 5]))
        XCTAssertNil(outbox.loadMedia(messageId: message.id, index: 2))
        var log = ChatLog()
        OutboxRestore.apply(outbox.load(squadId: squad, userId: me), to: &log)
        XCTAssertEqual(log.entries.first?.kind, .photo)
        XCTAssertEqual(log.entries.first?.attachments.count, 2)
        XCTAssertEqual(log.entries.first?.delivery, .failed)
        outbox.remove(id: message.id, squadId: squad, userId: me)
        XCTAssertNil(outbox.loadMedia(messageId: message.id, index: 0), "Sent: the local copies go")
        XCTAssertTrue(outbox.load(squadId: squad, userId: me).isEmpty)
    }

    func testIngestNeverStripsPhotosFromALocalSend() {
        var log = ChatLog()
        let message = photo()
        log.beginSend(id: message.id, senderId: me, body: message.body, now: at, kind: .photo, attachments: message.attachments)
        // A read that didn't select kind/attachments.
        log.ingest([ChatEntry(id: message.id, senderId: me, body: message.body, sentAt: at, delivery: .sent)])
        XCTAssertEqual(log.entries.first?.kind, .photo)
        XCTAssertEqual(log.entries.first?.attachments.count, 2)
        XCTAssertEqual(log.entries.first?.delivery, .sent)
        // Retry keeps the same row.
        log.markFailed(id: message.id)
        log.retry(id: message.id)
        log.beginSend(id: message.id, senderId: me, body: message.body, now: at, kind: .photo, attachments: message.attachments)
        XCTAssertEqual(log.entries.count, 1)
    }

    func testPhotoActionsQuotesAndBumps() {
        let message = photo(body: "📷 Photo")
        var entry = message.entry()
        let actions = ChatAction.available(for: entry, repliesAvailable: true, bumpsAvailable: true)
        XCTAssertEqual(actions, [.react, .reply, .bump], "No Copy without a caption")
        entry.body = "gg"
        XCTAssertTrue(ChatAction.available(for: entry, repliesAvailable: true, bumpsAvailable: true).contains(.copy))
        XCTAssertTrue(ChatBump.canBump(message.entry()))
        XCTAssertEqual(ChatBump.body(original: message.entry()), "Bumped: 2 photos")
        let single = photo(count: 1)
        XCTAssertEqual(ChatBump.body(original: single.entry()), "Bumped: Photo")
        XCTAssertEqual(ChatThread.quoteText(single.entry()), "Photo")
        XCTAssertEqual(ChatThread.quoteText(photo(count: 1, body: "lobby").entry()), "Photo: lobby")
        var sending = single.entry()
        sending.delivery = .failed
        XCTAssertEqual(ChatAction.available(for: sending, repliesAvailable: true, bumpsAvailable: true), [.retry])
    }

    func testThreadRowsQuoteAPhotoAndSpeakIt() {
        let original = photo(count: 1, body: "lobby")
        let reply = RemoteMessage(id: UUID(), squadId: squad, senderId: SpotSeed.alex, body: "nice", sentAt: at.addingTimeInterval(5), replyToId: original.id)
        let bump = RemoteMessage(id: UUID(), squadId: squad, senderId: SpotSeed.alex, body: ChatBump.body(original: original.entry()), sentAt: at.addingTimeInterval(9), kind: .bump, bumpOfId: original.id)
        let context = ChatThread.Context(
            viewerId: me,
            names: [SpotSeed.alex: "Alex"],
            reads: [],
            unreadAnchor: nil,
            clock: ChatClock(calendar: Calendar(identifier: .gregorian), locale: Locale(identifier: "en_US")),
            now: at
        )
        let rows = ChatThread.rows(items: [original, reply, bump].map { .message($0.entry()) }, context: context)
        let bubbles = rows.compactMap { row -> ChatBubble? in
            if case .message(let bubble) = row { return bubble }
            return nil
        }
        XCTAssertEqual(bubbles.count, 3)
        XCTAssertEqual(bubbles[1].reply?.text, "You: Photo: lobby")
        XCTAssertEqual(bubbles[2].bump?.quote, "You: Photo: lobby")
        XCTAssertTrue(ChatSpeech.bubble(bubbles[0]).hasPrefix("You, Photo, lobby, "), ChatSpeech.bubble(bubbles[0]))
    }
}

/// The live photo service against a scripted HTTP server.
final class ChatPhotoServerTests: XCTestCase {
    private let config = BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test")
    private let path = "00000000-0000-0000-0000-00000000ab10/00000000-0000-0000-0000-00000000cd20/0.jpg"

    func testUploadIsOneWriteOncePostToThePrivateBucket() async throws {
        let transport = ScriptedTransport(responses: [(200, Data(#"{"Key":"x"}"#.utf8))])
        let cache = ChatMediaCache(directory: nil)
        let media = SupabaseChatMediaService(config: config, accessToken: "access", transport: transport, cache: cache)
        try await media.upload(path: path, jpeg: Data([0xFF, 0xD8, 0xFF]))
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/storage/v1/object/sq8-chat-media/\(path)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-upsert"), "Objects are write-once")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access")
        XCTAssertEqual(cache.data(for: path), Data([0xFF, 0xD8, 0xFF]), "Our own upload never downloads again")
    }

    func testAnUploadThatsAlreadyThereCountsAsStored() async throws {
        let duplicate = Data(#"{"statusCode":"409","error":"Duplicate","message":"The resource already exists"}"#.utf8)
        let transport = ScriptedTransport(responses: [(400, duplicate)])
        let media = SupabaseChatMediaService(config: config, accessToken: "access", transport: transport, cache: ChatMediaCache(directory: nil))
        try await media.upload(path: path, jpeg: Data([1]))
    }

    func testAMissingBucketIsNotSetUpAndThePolicyRefusalIsNot() async {
        let missing = Data(#"{"statusCode":"404","error":"Bucket not found","message":"Bucket not found"}"#.utf8)
        let media = SupabaseChatMediaService(config: config, accessToken: "access", transport: ScriptedTransport(responses: [(400, missing)]), cache: ChatMediaCache(directory: nil))
        do {
            try await media.upload(path: path, jpeg: Data([1]))
            XCTFail("Uploaded into a missing bucket")
        } catch {
            XCTAssertEqual(error as? BackendFailure, .notSetUp(.messages))
            XCTAssertEqual(ChatPhotoRefusal.from(error), .unavailable)
        }
        let refused = Data(#"{"statusCode":"403","error":"Unauthorized","message":"new row violates row-level security policy"}"#.utf8)
        let other = SupabaseChatMediaService(config: config, accessToken: "access", transport: ScriptedTransport(responses: [(400, refused)]), cache: ChatMediaCache(directory: nil))
        do {
            try await other.upload(path: path, jpeg: Data([1]))
            XCTFail("A refused upload passed")
        } catch {
            XCTAssertNil(ChatPhotoRefusal.from(error), "A refusal is a failed send with Retry, not 'not set up'")
        }
    }

    func testDownloadSignsOnceThenUsesTheCache() async throws {
        let signed = Data(#"{"signedURL":"/object/sign/sq8-chat-media/\#(path)?token=abc"}"#.utf8)
        let transport = ScriptedTransport(responses: [(200, signed), (200, Data([9, 9, 9]))])
        let cache = ChatMediaCache(directory: nil)
        let media = SupabaseChatMediaService(config: config, accessToken: "access", transport: transport, cache: cache)
        let first = try await media.download(path: path)
        let second = try await media.download(path: path)
        XCTAssertEqual(first, Data([9, 9, 9]))
        XCTAssertEqual(second, first)
        XCTAssertEqual(transport.requests.count, 2, "One sign, one GET; the second read is cached")
        XCTAssertEqual(transport.requests[0].url?.path, "/storage/v1/object/sign/sq8-chat-media/\(path)")
        let body = try XCTUnwrap(transport.requests[0].httpBody)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["expiresIn"] as? Int, 3600)
        XCTAssertEqual(transport.requests[1].url?.absoluteString, "https://example.supabase.co/storage/v1/object/sign/sq8-chat-media/\(path)?token=abc")
        XCTAssertEqual(transport.requests[1].httpMethod, "GET")
    }

    func testAFailedDownloadSignsAgainNextTime() async throws {
        let signed = Data(#"{"signedURL":"/object/sign/sq8-chat-media/\#(path)?token=abc"}"#.utf8)
        let transport = ScriptedTransport(responses: [(200, signed), (400, Data()), (200, signed), (200, Data([7]))])
        let media = SupabaseChatMediaService(config: config, accessToken: "access", transport: transport, cache: ChatMediaCache(directory: nil))
        do {
            _ = try await media.download(path: path)
            XCTFail("A 400 download passed")
        } catch {}
        let data = try await media.download(path: path)
        XCTAssertEqual(data, Data([7]))
        XCTAssertEqual(transport.requests.count, 4)
    }

    func testTheBucketProbeListsTheGroupsFolder() async throws {
        let transport = ScriptedTransport(responses: [(200, Data("[]".utf8)), (400, Data(#"{"message":"Bucket not found"}"#.utf8))])
        let media = SupabaseChatMediaService(config: config, accessToken: "access", transport: transport, cache: ChatMediaCache(directory: nil))
        let present = await media.available(squadId: ChatSeed.squadId)
        let gone = await media.available(squadId: ChatSeed.squadId)
        XCTAssertTrue(present)
        XCTAssertFalse(gone)
        XCTAssertEqual(transport.requests[0].url?.path, "/storage/v1/object/list/sq8-chat-media")
        let body = try XCTUnwrap(transport.requests[0].httpBody)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["prefix"] as? String, ChatSeed.squadId.uuidString.lowercased())
    }

    func testThePhotoProbeAndReadsSelectAttachments() async throws {
        let transport = ScriptedTransport(responses: [(200, Data("[]".utf8)), (200, Data("[]".utf8)), (200, Data("[]".utf8))])
        let chat = SupabaseChatService(config: config, accessToken: "access", transport: transport, knownReplies: true, knownBumps: true)
        let photos = await chat.photosAvailable()
        XCTAssertTrue(photos)
        XCTAssertTrue((transport.requests[0].url?.query?.removingPercentEncoding ?? "").contains("select=kind,attachments"))
        _ = try await chat.history(squadId: ChatSeed.squadId)
        XCTAssertTrue((transport.requests[1].url?.query?.removingPercentEncoding ?? "").contains("select=id,squad_id,sender_id,body,sent_at,reply_to_id,kind,bump_of_id,attachments"))
        // Photos without bumps still select kind.
        let lone = ScriptedTransport(responses: [(200, Data("[]".utf8))])
        let other = SupabaseChatService(config: config, accessToken: "access", transport: lone, knownReplies: false, knownBumps: false, knownPhotos: true)
        _ = try await other.history(squadId: ChatSeed.squadId)
        XCTAssertTrue((lone.requests[0].url?.query?.removingPercentEncoding ?? "").contains("select=id,squad_id,sender_id,body,sent_at,kind,attachments"))
    }

    func testAServerWithoutTheColumnKeepsPhotosOff() async {
        let missing = Data(#"{"code":"42703","message":"column sq8_messages.attachments does not exist"}"#.utf8)
        let chat = SupabaseChatService(config: config, accessToken: "access", transport: ScriptedTransport(responses: [(400, missing)]))
        let photos = await chat.photosAvailable()
        XCTAssertFalse(photos)
    }
}

/// The mock server refuses what 0035's guard refuses, so the simulator sees it.
final class ChatPhotoMockServerTests: XCTestCase {
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    @MainActor
    private func photo(_ id: UUID = UUID(), count: Int = 1) -> RemoteMessage {
        let attachments = (0..<count).map {
            ChatAttachment(path: ChatPhotoPath.object(squadId: ChatSeed.squadId, messageId: id, index: $0), width: 10, height: 10, bytes: 1)
        }
        return RemoteMessage(id: id, squadId: ChatSeed.squadId, senderId: me, body: "📷 Photo", sentAt: Date(), kind: .photo, attachments: attachments)
    }

    @MainActor
    private func refusal(_ chat: MockChatService, _ message: RemoteMessage) async -> String? {
        do {
            _ = try await chat.send(message)
            return nil
        } catch BackendFailure.rejected(let text) {
            return text
        } catch {
            return "\(error)"
        }
    }

    @MainActor
    func testAPhotoNeedsItsUploadsFirstAndARetryIsOneRow() async throws {
        let chat = MockChatService()
        let media = MockChatMediaService()
        chat.media = media
        let message = photo()
        let missing = await refusal(chat, message)
        XCTAssertEqual(missing, "sq8_photo_upload_missing")
        try await media.upload(path: message.attachments[0].path, jpeg: Data([1]))
        try await media.upload(path: message.attachments[0].path, jpeg: Data([1]))
        XCTAssertEqual(media.objects.count, 1, "A second upload of the same path is the same object")
        let first = try await chat.send(message)
        let again = try await chat.send(message)
        XCTAssertEqual(first, .stored)
        XCTAssertEqual(again, .stored)
        let stored = try await chat.history(squadId: ChatSeed.squadId)
        XCTAssertEqual(stored.filter { $0.id == message.id }.count, 1)
        XCTAssertEqual(stored.first { $0.id == message.id }?.attachments, message.attachments)
    }

    @MainActor
    func testWithoutTheColumnAPhotoIsRefusedAsUnavailable() async {
        let chat = MockChatService(photos: false)
        let text = await refusal(chat, photo())
        XCTAssertEqual(ChatPhotoRefusal.from(BackendFailure.rejected(text ?? "")), .unavailable)
        let available = await chat.photosAvailable()
        XCTAssertFalse(available)
    }

    @MainActor
    func testABadShapeIsRefused() async {
        let chat = MockChatService()
        var message = photo(count: 1)
        message.attachments = [ChatAttachment(path: "elsewhere/0.jpg", width: 1, height: 1, bytes: 1)]
        let text = await refusal(chat, message)
        XCTAssertEqual(text, "sq8_photo_shape")
        var text2 = RemoteMessage(id: UUID(), squadId: ChatSeed.squadId, senderId: me, body: "x", sentAt: Date())
        text2.attachments = photo().attachments
        let shape = await refusal(chat, text2)
        XCTAssertTrue(shape?.contains("sq8_messages_photo_shape") == true)
    }

    func testTheMockBucketSwitches() async throws {
        let media = MockChatMediaService(bucketMissing: true)
        let gone = await media.available(squadId: ChatSeed.squadId)
        XCTAssertFalse(gone)
        do {
            try await media.upload(path: "a", jpeg: Data([1]))
            XCTFail("Uploaded into a missing bucket")
        } catch {
            XCTAssertEqual(ChatPhotoRefusal.from(error), .unavailable)
        }
        let flaky = MockChatMediaService(failingUploads: 1)
        do {
            try await flaky.upload(path: "a", jpeg: Data([1]))
            XCTFail("The first upload should drop")
        } catch {
            XCTAssertEqual(error as? BackendFailure, .reconnecting)
        }
        try await flaky.upload(path: "a", jpeg: Data([1]))
        let data = try await flaky.download(path: "a")
        XCTAssertEqual(data, Data([1]))
        flaky.downloadsDown = true
        do {
            _ = try await flaky.download(path: "a")
            XCTFail("Downloads are down")
        } catch {}
    }
}

/// Swipe-to-close and the message status line (Foundation only).
final class ChatPhotoViewerRulesTests: XCTestCase {
    func testAShortFastSwipeDownCloses() {
        // An XCUI swipe or a quick flick: under 120 pt, but fast or coasting far.
        XCTAssertTrue(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 4, dy: 80, predictedDy: 420, velocityDy: 1500))
        XCTAssertTrue(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 0, dy: 60, predictedDy: 100, velocityDy: 900))
    }

    func testALongSlowDragCloses() {
        XCTAssertTrue(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 10, dy: 130, predictedDy: 130, velocityDy: 0))
        XCTAssertTrue(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 10, dy: -130, predictedDy: -130, velocityDy: 0), "Up closes too, like Photos")
    }

    func testASmallDragSpringsBack() {
        XCTAssertFalse(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 0, dy: 50, predictedDy: 80, velocityDy: 200))
        XCTAssertFalse(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 0, dy: 10, predictedDy: 50, velocityDy: 2000), "A twitch isn't a flick")
    }

    func testASidewaysSwipeIsPagingNotClosing() {
        XCTAssertFalse(ChatPhotoDismiss.shouldDismiss(zoomed: false, dx: 200, dy: 130, predictedDy: 400, velocityDy: 1500))
        XCTAssertFalse(ChatPhotoDismiss.isVertical(dx: 50, dy: 50))
        XCTAssertTrue(ChatPhotoDismiss.isVertical(dx: 10, dy: 50))
    }

    func testWhileZoomedADragPansInstead() {
        XCTAssertFalse(ChatPhotoDismiss.shouldDismiss(zoomed: true, dx: 0, dy: 300, predictedDy: 600, velocityDy: 3000))
    }

    func testUploadingShowsProgressInsteadOfTheCaption() {
        var upload = ChatPhotoUpload(phase: .uploading, total: 3)
        upload.markStored(0)
        let line = ChatStatusLine.make(kind: .photo, delivery: .sending, upload: upload, caption: "Sending…")
        XCTAssertEqual(line, ChatStatusLine(text: ChatPhotoCopy.uploading(done: 1, total: 3), role: .upload, value: "33%"))
        XCTAssertEqual(line?.identifier, "photo-upload-progress")
        upload.phase = .finishing
        XCTAssertEqual(ChatStatusLine.make(kind: .photo, delivery: .sending, upload: upload, caption: "Sending…")?.text, "Sending…")
        XCTAssertEqual(ChatStatusLine.make(kind: .photo, delivery: .sending, upload: upload, caption: "Sending…")?.value, "100%")
    }

    func testOnceSentOnlyTheCaptionShowsEvenWithAStaleUpload() {
        let stale = ChatPhotoUpload(phase: .finishing, total: 2, stored: [0, 1])
        let sent = ChatStatusLine.make(kind: .photo, delivery: .sent, upload: stale, caption: "Sent")
        XCTAssertEqual(sent, ChatStatusLine(text: "Sent", role: .delivery, value: ""))
        XCTAssertEqual(sent?.identifier, "delivery-caption")
        XCTAssertNil(ChatStatusLine.make(kind: .photo, delivery: .sent, upload: stale, caption: nil), "Not the latest: no line at all")
        let failed = ChatPhotoUpload(phase: .failed, total: 2, stored: [0])
        XCTAssertEqual(ChatStatusLine.make(kind: .photo, delivery: .failed, upload: failed, caption: "Not delivered")?.role, .delivery)
        XCTAssertEqual(ChatStatusLine.make(kind: .text, delivery: .sending, upload: nil, caption: "Sending…")?.text, "Sending…")
    }

    func testUploadsForSentMessagesAreDropped() {
        let a = UUID(), b = UUID(), c = UUID()
        let states: [UUID: Delivery] = [a: .sent, b: .sending, c: .failed]
        XCTAssertEqual(ChatPhotoUpload.finished([a, b, c, UUID()], delivery: { states[$0] }), [a])
    }
}
