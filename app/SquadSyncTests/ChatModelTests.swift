import XCTest
import Observation
@testable import SquadSync

/// Message polish (redesign S3) through the session model on the mock backend:
/// replies behind the capability check, Copy, the unread divider, history states,
/// and reaction chips.
@MainActor
final class ChatModelTests: XCTestCase {
    private func model(_ scenario: LaunchScenario) -> LiveSessionModel {
        LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: scenario
        )
    }

    func testFirstLoadSettlesTheUnreadDividerAndSendingClearsIt() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertEqual(model.chatLoad, .loaded)
        XCTAssertEqual(model.unreadMarker.anchor, ChatPolishSeed.firstUnread)
        await model.catchUp(pinned: true)
        XCTAssertEqual(model.unreadMarker.anchor, ChatPolishSeed.firstUnread, "Reading must not move the divider")
        model.draft = "on my way"
        await model.send()
        XCTAssertNil(model.unreadMarker.anchor, "Sending clears the divider")
    }

    /// The app turning active at launch catches up before the chat's first load
    /// has read your cursor. That catch-up used to write "now" to the server, so
    /// the load found nothing unread: no divider, and Jordan's and Sam's messages
    /// marked read unseen (testMessagePolishStaysUsableAtLargeText's flake).
    func testACatchUpBeforeTheFirstLoadKeepsTheUnreadDivider() async {
        let model = model(.chatPolish)
        XCTAssertNotNil(model.squad, "The race needs a squad before the load")
        await model.catchUp(pinned: true)
        await model.reloadChat()
        XCTAssertEqual(model.chatLoad, .loaded)
        XCTAssertEqual(model.unreadMarker.anchor, ChatPolishSeed.firstUnread, "A catch-up before the load erased the divider")
        let firstUnread = model.log.entries.first { $0.id == ChatPolishSeed.firstUnread }!
        let cursor = try! XCTUnwrap(model.log.lastReadAt)
        XCTAssertLessThan(cursor, firstUnread.sentAt, "The unread messages were marked read before anyone saw them")
        await model.catchUp(pinned: true)
        XCTAssertEqual(model.log.lastReadAt, model.log.ordered.last?.sentAt, "Caught up to the newest loaded message, not past it")
        XCTAssertEqual(model.unreadMarker.anchor, ChatPolishSeed.firstUnread, "Reading must not move the divider")
    }

    /// The mock backend has no socket, so it polls every 3 s for the app's whole
    /// life. A poll that brings nothing new must not write anything a view reads:
    /// an @Observable write redraws its readers even when the value is equal, and
    /// re-entering the loading state (the spot card's, now Game on's) put a spinner
    /// row at the top of the thread. That redraw every 3 s kept the AX5 chat busy under XCUI snapshots.
    func testAPollThatBringsNothingNewRedrawsNothing() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.pollNow()
        XCTAssertEqual(model.polls, 1, "The poll didn't run; is the chat loaded?")
        // Chat-first round 1: Game on replaced the spot card, so the poll reads Game ons.
        XCTAssertEqual(model.gameOnLoad, .loaded)
        let changed = Changed()
        let reads: [(String, () -> Void)] = [
            ("log", { _ = model.log }),
            ("chatLoad", { _ = model.chatLoad }),
            ("spot", { _ = model.spot }),
            ("spotLoad", { _ = model.spotLoad }),
            ("spotServer", { _ = model.spotServer }),
            ("spotHistory", { _ = model.spotHistory }),
            ("spotHistoryNote", { _ = model.spotHistoryNote }),
            ("gameOns", { _ = model.gameOns }),
            ("gameOnLoad", { _ = model.gameOnLoad }),
            ("gameOnNote", { _ = model.gameOnNote }),
            ("status", { _ = model.status }),
            ("presenceNote", { _ = model.presenceNote }),
            ("reconnecting", { _ = model.reconnecting }),
            ("link", { _ = model.link })
        ]
        for (name, read) in reads {
            withObservationTracking(read, onChange: { changed.add(name) })
        }
        await model.pollNow()
        XCTAssertEqual(model.polls, 2)
        XCTAssertEqual(changed.names, [], "A poll with nothing new redrew views that read these")
        XCTAssertEqual(model.gameOnLoad, .loaded, "A refresh must not show the Game on loading row again")
    }

    func testReplySendsWithTheOriginalsIdAndClearsTheBanner() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.chatCaps.replies)
        model.startReply(ChatPolishSeed.question)
        XCTAssertEqual(model.replyQuote?.text, "Alex: Who's on tonight?")
        model.draft = "Me too"
        await model.send()
        let sent = model.log.ordered.last
        XCTAssertEqual(sent?.body, "Me too")
        XCTAssertEqual(sent?.replyToId, ChatPolishSeed.question)
        XCTAssertEqual(sent?.delivery, .sent)
        XCTAssertNil(model.replyingTo)
        await model.reloadChat()
        XCTAssertEqual(model.log.entries.filter { $0.body == "Me too" }.count, 1, "The reload must not duplicate the reply")
    }

    func testCancelReplySendsAPlainMessage() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.startReply(ChatPolishSeed.question)
        model.cancelReply()
        model.draft = "plain"
        await model.send()
        XCTAssertNil(model.log.ordered.last?.replyToId)
    }

    func testWithoutTheReplyColumnReplyIsOffAndSaysWhy() async {
        let model = model(.chatNoReplies)
        await model.reloadChat()
        XCTAssertFalse(model.chatCaps.replies)
        model.startReply(ChatPolishSeed.question)
        XCTAssertNil(model.replyingTo)
        XCTAssertEqual(model.chatToast, ChatCapabilities.repliesUnavailable)
        model.draft = "still sends"
        await model.send()
        XCTAssertEqual(model.log.ordered.last?.delivery, .sent)
        XCTAssertNil(model.log.ordered.last?.replyToId)
    }

    func testCopyPutsTheBodyOnTheClipboardAndSaysCopied() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        var copied: [String] = []
        model.copyText = { copied.append($0) }
        model.copy(ChatPolishSeed.question)
        XCTAssertEqual(copied, ["Who's on tonight?"])
        XCTAssertEqual(model.chatToast, "Copied")
    }

    func testHistoryFailureSaysSoAndRetryLoads() async {
        let model = model(.chatHistoryFailed)
        await model.reloadChat()
        XCTAssertEqual(model.chatLoad, .failed(ChatHistoryState.failedText))
        XCTAssertEqual(model.chatLoad.display(hasMessages: !model.log.entries.isEmpty), .failed(ChatHistoryState.failedText))
        await model.retryChatLoad()
        XCTAssertEqual(model.chatLoad, .loaded)
        XCTAssertFalse(model.log.entries.isEmpty)
        XCTAssertNil(model.chatLoad.display(hasMessages: true))
    }

    func testEmptySquadSaysSo() async {
        let model = model(.chatEmpty)
        await model.reloadChat()
        XCTAssertEqual(model.chatLoad.display(hasMessages: !model.log.entries.isEmpty), .empty)
    }

    func testChatViewerIsTheSessionUserSoYourOwnMessagesAreMine() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertNotNil(model.chatViewerId)
        XCTAssertEqual(model.chatViewerId, model.viewerId)
        let mineSent = model.log.ordered.filter { $0.senderId == model.chatViewerId }
        XCTAssertFalse(mineSent.isEmpty, "The polish seed has messages from you")
        XCTAssertTrue(model.log.ordered.contains { $0.senderId != model.chatViewerId }, "and from others")
    }

    func testTappingAReactionChipTogglesYoursOnly() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        let before = ChatReactions.chips(marks: model.board.marks, messageId: ChatPolishSeed.question, viewerId: model.viewerId)
        XCTAssertEqual(before.first?.count, 2)
        XCTAssertEqual(before.first?.mine, true)
        await model.tap(.thumbs, on: ChatPolishSeed.question)
        let after = ChatReactions.chips(marks: model.board.marks, messageId: ChatPolishSeed.question, viewerId: model.viewerId)
        XCTAssertEqual(after.first?.count, 1)
        XCTAssertEqual(after.first?.mine, false)
        await model.tap(.emphasize, on: ChatPolishSeed.question)
        let fire = ChatReactions.chips(marks: model.board.marks, messageId: ChatPolishSeed.question, viewerId: model.viewerId)
            .first { $0.tapback == .emphasize }
        XCTAssertEqual(fire?.count, 2)
        XCTAssertEqual(fire?.mine, true)
    }

    // MARK: Bump (0032)

    func testBumpPutsACardAtTheBottomAndLeavesTheOriginalAlone() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.chatCaps.bumps, "The mock server has 0032")
        let original = try XCTUnwrap(model.log.entries.first { $0.id == ChatPolishSeed.question })
        await model.bump(ChatPolishSeed.question)
        let card = try XCTUnwrap(model.log.ordered.last)
        XCTAssertEqual(card.kind, .bump)
        XCTAssertEqual(card.bumpOfId, ChatPolishSeed.question)
        XCTAssertEqual(card.delivery, .sent)
        XCTAssertEqual(card.body, "Bumped: Who's on tonight?")
        XCTAssertEqual(model.followSend, card.id, "Your own bump follows to the bottom like a send")
        XCTAssertEqual(model.chatToast, "")
        let after = try XCTUnwrap(model.log.entries.first { $0.id == ChatPolishSeed.question })
        XCTAssertEqual(after, original, "Bumping never rewrites the original")
        XCTAssertNil(model.unreadMarker.anchor, "A bump clears the divider like a send")
    }

    func testASecondBumpInsideAMinuteIsTakenBackAndSaysWhy() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.bump(ChatPolishSeed.question)
        await model.bump(ChatPolishSeed.reply)
        XCTAssertEqual(model.log.entries.filter { $0.kind == .bump }.count, 1, "The refused bump left no card")
        XCTAssertEqual(model.chatToast, ChatBump.Refusal.tooSoon.text)
        XCTAssertFalse(model.log.entries.contains { $0.delivery == .failed }, "A refusal isn't Not delivered")
    }

    func testBumpingAMessageSomeoneJustBumpedSaysSo() async throws {
        let model = model(.chatPolish)
        let mock = try XCTUnwrap(model.mockChatService)
        mock.seed(ChatPolishSeed.bump(squadId: ChatSeed.squadId, now: Date()))
        await model.reloadChat()
        await model.bump(ChatPolishSeed.question)
        XCTAssertEqual(model.log.entries.filter { $0.kind == .bump }.count, 1, "Only Alex's bump")
        XCTAssertEqual(model.chatToast, ChatBump.Refusal.recentlyBumped.text)
    }

    func testWithoutBumpsOnTheServerBumpSaysSoAndSendsNothing() async throws {
        let model = model(.chatPolish)
        let mock = try XCTUnwrap(model.mockChatService)
        mock.bumps = false
        await model.reloadChat()
        XCTAssertFalse(model.chatCaps.bumps)
        await model.bump(ChatPolishSeed.question)
        XCTAssertEqual(model.chatToast, ChatCapabilities.bumpsUnavailable)
        XCTAssertFalse(model.log.entries.contains { $0.kind == .bump })
        let stored = try await mock.history(squadId: ChatSeed.squadId)
        XCTAssertFalse(stored.contains { $0.kind == .bump }, "Nothing was sent")
    }

    func testABumpRefusedForAMissingColumnTurnsBumpOff() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.chatCaps.bumps)
        // The server lost 0032 after the probe (or the probe was stale).
        let mock = try XCTUnwrap(model.mockChatService)
        mock.bumps = false
        await model.bump(ChatPolishSeed.question)
        XCTAssertFalse(model.chatCaps.bumps, "Bump hides itself")
        XCTAssertEqual(model.chatToast, ChatCapabilities.bumpsUnavailable)
        XCTAssertFalse(model.log.entries.contains { $0.kind == .bump })
    }

    func testTappingABumpCardJumpsToTheOriginalAndOutlinesIt() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.openBumped(ChatPolishSeed.question)
        XCTAssertEqual(model.followSend, ChatPolishSeed.question)
        XCTAssertEqual(model.highlightedMessage, ChatPolishSeed.question)
        XCTAssertEqual(model.highlightSerial, 1)
        await model.openBumped(ChatPolishSeed.question)
        XCTAssertEqual(model.highlightSerial, 2, "A second tap jumps again")
    }

    func testTappingABumpCardPagesBackForAnOldOriginal() async throws {
        let model = model(.chatLongHistory)
        await model.reloadChat()
        XCTAssertFalse(model.log.entries.contains { $0.id == ChatLongSeed.id(0) }, "Message 1 starts outside the first read")
        await model.openBumped(ChatLongSeed.id(0))
        XCTAssertTrue(model.log.entries.contains { $0.id == ChatLongSeed.id(0) })
        XCTAssertEqual(model.followSend, ChatLongSeed.id(0))
        XCTAssertEqual(model.highlightedMessage, ChatLongSeed.id(0))
        XCTAssertEqual(model.chatToast, "")
        let reads = try XCTUnwrap(model.mockChatService).olderReads
        XCTAssertGreaterThan(reads, 0)
    }

    func testACardWhoseOriginalWasDeletedSaysSo() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.openBumped(nil)
        XCTAssertEqual(model.chatToast, ChatBumpCard.deleted)
        XCTAssertNil(model.highlightedMessage)
    }

    // MARK: Bump arrival (beta chat polish)

    func testSomeoneElsesBumpArrivingLiveIsOutlined() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.freshBumps.isEmpty)
        let mock = try XCTUnwrap(model.mockChatService)
        let bump = try XCTUnwrap(mock.remoteBump(of: ChatPolishSeed.question, by: SpotSeed.jordan))
        await model.pollNow()
        XCTAssertTrue(model.log.entries.contains { $0.id == bump.id }, "The poll brought the bump in")
        XCTAssertEqual(model.freshBumps, [bump.id], "Jordan's bump is outlined as new")
        XCTAssertNil(model.highlightedMessage, "A bump landing doesn't jump the list anywhere")
    }

    func testYourOwnBumpIsNeverOutlinedAsNew() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.bump(ChatPolishSeed.question)
        XCTAssertTrue(model.log.entries.contains { $0.kind == .bump && $0.delivery == .sent })
        await model.pollNow()
        XCTAssertTrue(model.freshBumps.isEmpty)
    }

    func testABumpAlreadyThereAtTheFirstLoadIsNotNew() async throws {
        let model = model(.chatPolish)
        let mock = try XCTUnwrap(model.mockChatService)
        XCTAssertNotNil(mock.remoteBump(of: ChatPolishSeed.question, by: SpotSeed.jordan))
        await model.reloadChat()
        await model.pollNow()
        XCTAssertTrue(model.freshBumps.isEmpty, "History isn't news")
    }

    func testAPushOpenOutlinesTheMessageItOpened() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.requestOpen(messageId: ChatPolishSeed.question)
        await model.openTask?.value
        XCTAssertEqual(model.followSend, ChatPolishSeed.question)
        XCTAssertEqual(model.highlightedMessage, ChatPolishSeed.question, "The pushed message is outlined for a moment")
    }

    func testTappingAReplyQuoteJumpsToTheOriginalAndOutlinesIt() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.openReplied(ChatPolishSeed.question)
        XCTAssertEqual(model.followSend, ChatPolishSeed.question)
        XCTAssertEqual(model.highlightedMessage, ChatPolishSeed.question)
    }

    func testTappingAReplyQuotePagesBackForAnOldOriginal() async {
        let model = model(.chatLongHistory)
        await model.reloadChat()
        XCTAssertFalse(model.log.entries.contains { $0.id == ChatLongSeed.id(0) })
        await model.openReplied(ChatLongSeed.id(0))
        XCTAssertTrue(model.log.entries.contains { $0.id == ChatLongSeed.id(0) })
        XCTAssertEqual(model.highlightedMessage, ChatLongSeed.id(0))
    }

    // MARK: Photos (0034 bucket, 0035 attachments)

    /// Small generated JPEGs straight into the tray, through the real encoder.
    private func pick(_ model: LiveSessionModel, _ count: Int) async {
        let images = (0..<count).map { ChatPhotoSamples.jpeg(width: 4032, height: 3024, hue: Double($0) * 0.2) }
        await model.addPickedPhotos(images)
    }

    func testAPhotoGoesUpThenTheMessageWithItsCaption() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.chatCaps.photos, "The mock server has the column and the bucket")
        await pick(model, 2)
        XCTAssertEqual(model.photoDrafts.count, 2)
        XCTAssertEqual(model.photoDrafts.map(\.width), [2048, 2048], "Downscaled to 2048 on the long edge")
        model.draft = "  check this loadout  "
        await model.sendPhotos()
        let entry = try XCTUnwrap(model.log.ordered.last)
        XCTAssertEqual(entry.kind, .photo)
        XCTAssertEqual(entry.delivery, .sent)
        XCTAssertEqual(entry.body, "check this loadout")
        XCTAssertEqual(entry.attachments.count, 2)
        let squadId = try XCTUnwrap(model.squad?.id)
        XCTAssertEqual(entry.attachments.map(\.path), [
            ChatPhotoPath.object(squadId: squadId, messageId: entry.id, index: 0),
            ChatPhotoPath.object(squadId: squadId, messageId: entry.id, index: 1)
        ])
        let media = try XCTUnwrap(model.mockMedia)
        for attachment in entry.attachments {
            XCTAssertNotNil(media.objects[attachment.path], "Uploaded before the row")
        }
        XCTAssertNil(model.photoUploads[entry.id], "Progress clears once it's sent")
        XCTAssertTrue(model.photoDrafts.isEmpty)
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(model.followSend, entry.id)
        let stored = try await XCTUnwrap(model.mockChatService).history(squadId: squadId)
        let row = try XCTUnwrap(stored.first { $0.id == entry.id })
        XCTAssertEqual(row.kind, .photo)
        XCTAssertEqual(row.attachments, entry.attachments)
    }

    func testAPhotoWithoutACaptionSaysPhoto() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        await pick(model, 1)
        await model.sendPhotos()
        let entry = try XCTUnwrap(model.log.ordered.last)
        XCTAssertEqual(entry.body, ChatPhotoCopy.placeholderBody)
        XCTAssertEqual(ChatThread.quoteText(entry), "Photo")
        var copied: [String] = []
        model.copyText = { copied.append($0) }
        model.copy(entry.id)
        XCTAssertEqual(copied, [], "Nothing to copy without a caption")
    }

    func testUploadProgressCountsStoredPhotos() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        let media = try XCTUnwrap(model.mockMedia)
        media.uploadDelay = 0.4
        await pick(model, 2)
        let sending = Task { await model.sendPhotos() }
        var seen: [ChatPhotoUpload] = []
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if let id = model.log.ordered.last?.id, let upload = model.photoUploads[id], seen.last != upload { seen.append(upload) }
            if model.log.ordered.last?.delivery == .sent { break }
        }
        await sending.value
        XCTAssertTrue(seen.contains { $0.phase == .uploading && $0.done == 0 }, "\(seen)")
        XCTAssertTrue(seen.contains { $0.phase == .uploading && $0.done == 1 }, "\(seen)")
        XCTAssertEqual(model.log.ordered.last?.delivery, .sent)
    }

    func testAFailedUploadRetriesIntoOneBubbleAndSkipsWhatsStored() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        let media = try XCTUnwrap(model.mockMedia)
        await pick(model, 3)
        model.draft = "three"
        // The first photo goes up, the second drops.
        media.failAfter = 1
        let before = model.log.entries.count
        await model.sendPhotos()
        let failed = try XCTUnwrap(model.log.ordered.last)
        XCTAssertEqual(failed.kind, .photo)
        XCTAssertEqual(model.photoUploads[failed.id]?.stored, [0], "The first one is stored")
        XCTAssertEqual(failed.delivery, .failed)
        XCTAssertEqual(model.photoUploads[failed.id]?.phase, .failed)
        let storedBefore = model.photoUploads[failed.id]?.stored ?? []
        XCTAssertEqual(model.log.entries.count, before + 1)
        XCTAssertEqual(model.photoUploads[failed.id]?.percent, 33)
        let attempts = media.uploadAttempts
        await model.retry(failed.id)
        let entry = try XCTUnwrap(model.log.entries.first { $0.id == failed.id })
        XCTAssertEqual(entry.delivery, .sent)
        XCTAssertEqual(model.log.entries.count, before + 1, "Retry keeps the same bubble")
        XCTAssertEqual(model.log.entries.filter { $0.kind == .photo && $0.body == "three" }.count, 1)
        XCTAssertEqual(media.uploadAttempts - attempts, 3 - storedBefore.count, "Stored photos aren't sent again")
        let squadId = try XCTUnwrap(model.squad?.id)
        let rows = try await XCTUnwrap(model.mockChatService).history(squadId: squadId)
        XCTAssertEqual(rows.filter { $0.id == failed.id }.count, 1, "One row on the server")
    }

    func testEveryUploadDroppingLeavesNotDeliveredThenRetrySends() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        let media = try XCTUnwrap(model.mockMedia)
        media.failingUploads = 1
        await pick(model, 1)
        await model.sendPhotos()
        let failed = try XCTUnwrap(model.log.ordered.last)
        XCTAssertEqual(failed.kind, .photo)
        XCTAssertEqual(failed.delivery, .failed)
        XCTAssertEqual(model.photoUploads[failed.id]?.phase, .failed)
        let count = model.log.entries.count
        await model.retry(failed.id)
        XCTAssertEqual(model.log.entries.count, count, "Same id, same bubble")
        XCTAssertEqual(model.log.entries.first { $0.id == failed.id }?.delivery, .sent)
        XCTAssertNil(model.photoUploads[failed.id])
    }

    func testWithoutTheColumnAddPhotosStaysHidden() async throws {
        let model = model(.chatPolish)
        let mock = try XCTUnwrap(model.mockChatService)
        mock.photos = false
        await model.reloadChat()
        XCTAssertFalse(model.chatCaps.photos)
        await pick(model, 1)
        XCTAssertTrue(model.photoDrafts.isEmpty, "Nothing goes in the tray")
        XCTAssertEqual(model.chatToast, ChatPhotoCopy.unavailable)
    }

    func testWithoutTheBucketAddPhotosStaysHidden() async throws {
        let model = model(.chatPolish)
        let media = try XCTUnwrap(model.mockMedia)
        media.bucketMissing = true
        await model.reloadChat()
        XCTAssertFalse(model.chatCaps.photos)
        XCTAssertTrue(model.chatCaps.bumps, "Only photos are off")
    }

    func testABucketThatVanishesTakesTheBubbleBackAndKeepsTheCaption() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.chatCaps.photos)
        await pick(model, 1)
        model.draft = "keep me"
        let before = model.log.entries.count
        let media = try XCTUnwrap(model.mockMedia)
        media.bucketMissing = true
        await model.sendPhotos()
        XCTAssertEqual(model.log.entries.count, before, "No fake bubble, no Not delivered")
        XCTAssertFalse(model.log.entries.contains { $0.kind == .photo && $0.senderId == model.viewerId })
        XCTAssertFalse(model.chatCaps.photos, "Add photos hides")
        XCTAssertEqual(model.draft, "keep me")
        XCTAssertEqual(model.chatToast, ChatPhotoCopy.notSentUnavailable)
    }

    func testAColumnThatVanishesAfterUploadTakesTheBubbleBack() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        await pick(model, 1)
        let before = model.log.entries.count
        let mock = try XCTUnwrap(model.mockChatService)
        mock.photos = false
        await model.sendPhotos()
        XCTAssertEqual(model.log.entries.count, before)
        XCTAssertFalse(model.chatCaps.photos)
        XCTAssertEqual(model.chatToast, ChatPhotoCopy.notSentUnavailable)
    }

    func testTheTrayHoldsFourAndSaysSo() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await pick(model, 3)
        await pick(model, 3)
        XCTAssertEqual(model.photoDrafts.count, ChatPhotoPath.maxPhotos)
        XCTAssertEqual(model.chatToast, ChatPhotoCopy.tooMany)
        let first = model.photoDrafts[0].id
        model.removePhotoDraft(first)
        XCTAssertEqual(model.photoDrafts.count, 3)
        XCTAssertFalse(model.photoDrafts.contains { $0.id == first })
    }

    func testAnUnreadablePickSaysSoAndAddsNothing() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        await model.addPickedPhotos([Data("nope".utf8)])
        XCTAssertTrue(model.photoDrafts.isEmpty)
        XCTAssertEqual(model.chatToast, ChatPhotoCopy.unreadable)
    }

    private func seedPhotos(_ model: LiveSessionModel) throws {
        let mock = try XCTUnwrap(model.mockChatService)
        let media = try XCTUnwrap(model.mockMedia)
        for message in ChatPolishSeed.photos(squadId: ChatSeed.squadId, now: Date()) {
            mock.seed(message)
            for attachment in message.attachments {
                media.seed(ChatPhotoSamples.jpeg(width: attachment.width, height: attachment.height, hue: 0.3), at: attachment.path)
            }
        }
    }

    func testSomeoneElsesPhotosLoadAndOpenInTheViewer() async throws {
        let model = model(.chatPolish)
        try seedPhotos(model)
        await model.reloadChat()
        let album = try XCTUnwrap(model.log.entries.first { $0.id == ChatPolishSeed.photoAlbum })
        XCTAssertEqual(album.kind, .photo)
        XCTAssertEqual(album.attachments.count, 3)
        let data = try await model.photoData(album.attachments[1].path)
        XCTAssertFalse(data.isEmpty)
        model.openPhoto(album.id, index: 1)
        XCTAssertEqual(model.photoViewer?.messageId, album.id)
        XCTAssertEqual(model.photoViewer?.index, 1)
        XCTAssertEqual(model.photoViewer?.paths, album.attachments.map(\.path))
        model.closePhotoViewer()
        XCTAssertNil(model.photoViewer)
        model.openPhoto(ChatPolishSeed.question, index: 0)
        XCTAssertNil(model.photoViewer, "A text message has no viewer")
    }

    func testAPhotoThatWontDownloadThrowsSoTheThumbCanSayDidntLoad() async throws {
        let model = model(.chatPolish)
        try seedPhotos(model)
        let media = try XCTUnwrap(model.mockMedia)
        media.downloadsDown = true
        await model.reloadChat()
        let path = try XCTUnwrap(model.log.entries.first { $0.id == ChatPolishSeed.photoWithCaption }?.attachments.first?.path)
        do {
            _ = try await model.photoData(path)
            XCTFail("A dropped download must not look loaded")
        } catch {}
        media.downloadsDown = false
        let data = try await model.photoData(path)
        XCTAssertFalse(data.isEmpty, "Tap to retry loads it")
    }

    func testBumpingAPhotoQuotesPhotoAndItsCaption() async throws {
        let model = model(.chatPolish)
        try seedPhotos(model)
        await model.reloadChat()
        await model.bump(ChatPolishSeed.photoWithCaption)
        let card = try XCTUnwrap(model.log.ordered.last)
        XCTAssertEqual(card.kind, .bump)
        XCTAssertEqual(card.body, "Bumped: Photo: Lobby's up, look at this loadout")
    }

    func testBumpingAnAlbumWithoutACaptionQuotesTheCount() async throws {
        let model = model(.chatPolish)
        try seedPhotos(model)
        await model.reloadChat()
        await model.bump(ChatPolishSeed.photoAlbum)
        XCTAssertEqual(model.log.ordered.last?.body, "Bumped: 3 photos")
    }

    func testReplyingToAPhotoQuotesItAndReactionsWork() async throws {
        let model = model(.chatPolish)
        try seedPhotos(model)
        await model.reloadChat()
        model.startReply(ChatPolishSeed.photoAlbum)
        XCTAssertEqual(model.replyQuote?.body, "3 photos")
        model.draft = "nice"
        await model.send()
        XCTAssertEqual(model.log.ordered.last?.replyToId, ChatPolishSeed.photoAlbum)
        await model.tap(.thumbs, on: ChatPolishSeed.photoAlbum)
        let chips = ChatReactions.chips(marks: model.board.marks, messageId: ChatPolishSeed.photoAlbum, viewerId: model.viewerId)
        XCTAssertEqual(chips.first?.mine, true)
    }

    func testCopyOnACaptionedPhotoCopiesTheCaption() async throws {
        let model = model(.chatPolish)
        try seedPhotos(model)
        await model.reloadChat()
        var copied: [String] = []
        model.copyText = { copied.append($0) }
        model.copy(ChatPolishSeed.photoWithCaption)
        XCTAssertEqual(copied, ["Lobby's up, look at this loadout"])
    }


    // MARK: Chat polish D (unsend, typing, links)

    func testUnsendAsksFirstThenTurnsYourMessageIntoAPlaceholderForEveryone() async throws {
        let model = model(.chatPolish)
        let mine = ChatPolishSeed.id(0x23)
        await model.reloadChat()
        XCTAssertTrue(model.chatCaps.unsend, "The mock server has 0036")
        model.askUnsend(mine)
        XCTAssertEqual(model.unsendTarget, mine)
        XCTAssertEqual(model.log.entries.first { $0.id == mine }?.isUnsent, false, "Nothing happens before the confirm")
        await model.confirmUnsend(mine)
        XCTAssertNil(model.unsendTarget)
        let entry = try XCTUnwrap(model.log.entries.first { $0.id == mine })
        XCTAssertTrue(entry.isUnsent)
        XCTAssertEqual(entry.body, "")
        let mock = try XCTUnwrap(model.mockChatService)
        let stored = try await mock.history(squadId: ChatSeed.squadId)
        XCTAssertNotNil(stored.first { $0.id == mine }?.deletedAt, "The server row is unsent, not just this screen")
        XCTAssertEqual(model.chatToast, "")
    }

    func testKeepClosesTheConfirmAndChangesNothing() async {
        let model = model(.chatPolish)
        let mine = ChatPolishSeed.id(0x23)
        await model.reloadChat()
        model.askUnsend(mine)
        model.cancelUnsend()
        XCTAssertNil(model.unsendTarget)
        XCTAssertEqual(model.log.entries.first { $0.id == mine }?.isUnsent, false)
    }

    func testSomeoneElsesMessageNeverOffersUnsend() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.askUnsend(ChatPolishSeed.question)
        XCTAssertNil(model.unsendTarget)
        await model.unsend(ChatPolishSeed.question)
        XCTAssertEqual(model.log.entries.first { $0.id == ChatPolishSeed.question }?.isUnsent, false)
    }

    func testAFailedUnsendLeavesTheMessageAndSaysSo() async throws {
        let model = model(.chatPolish)
        let mine = ChatPolishSeed.id(0x23)
        let mock = try XCTUnwrap(model.mockChatService)
        mock.failingUnsends = 1
        await model.reloadChat()
        await model.confirmUnsend(mine)
        XCTAssertEqual(model.log.entries.first { $0.id == mine }?.isUnsent, false, "No fake success")
        XCTAssertEqual(model.chatToast, ChatUnsend.failed)
        XCTAssertTrue(model.chatCaps.unsend, "A dropped connection doesn't hide Unsend")
    }

    func testWithout0036UnsendIsHidden() async throws {
        let model = model(.chatPolish)
        let mock = try XCTUnwrap(model.mockChatService)
        mock.unsends = false
        await model.reloadChat()
        XCTAssertFalse(model.chatCaps.unsend)
        let mine = try XCTUnwrap(model.log.entries.first { $0.id == ChatPolishSeed.id(0x23) })
        XCTAssertFalse(ChatAction.available(for: mine, repliesAvailable: true, unsendAvailable: model.chatCaps.unsend, mine: true).contains(.unsend))
        model.askUnsend(mine.id)
        XCTAssertNil(model.unsendTarget)
        XCTAssertEqual(model.chatToast, ChatUnsend.unavailable)
    }

    func testSomeoneElseUnsendingReachesThisScreenAndItsReactionsGo() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        XCTAssertTrue(model.board.marks.contains { $0.messageId == ChatPolishSeed.question }, "The seed has reactions on it")
        let mock = try XCTUnwrap(model.mockChatService)
        mock.remoteUnsend(ChatPolishSeed.question)
        await model.pollNow()
        XCTAssertEqual(model.log.entries.first { $0.id == ChatPolishSeed.question }?.isUnsent, true)
        XCTAssertFalse(model.board.marks.contains { $0.messageId == ChatPolishSeed.question })
    }

    func testTypingShowsOthersExpiresAndNeverShowsYou() async throws {
        let model = model(.chatPolish)
        await model.reloadChat()
        let alex = try XCTUnwrap(model.squad?.members.first { $0.displayName == "Alex" }?.id)
        let viewer = try XCTUnwrap(model.chatViewerId)
        let now = Date()
        model.typingChannelChanged(true)
        model.typingReceived(userId: viewer, typing: true, now: now)
        model.typingReceived(userId: UUID(), typing: true, now: now)
        XCTAssertEqual(model.typingNames(now: now), [], "Not you, and not someone outside the group")
        model.typingReceived(userId: alex, typing: true, now: now)
        XCTAssertEqual(model.typingNames(now: now.addingTimeInterval(4)), ["Alex"])
        XCTAssertEqual(model.typingNames(now: now.addingTimeInterval(5)), [], "Gone about 5 s after the last signal")
        model.typingChannelChanged(false)
        XCTAssertEqual(model.typingNames(now: now), [], "The channel going away clears the line silently")
    }

    func testYourTypingIsThrottledAndStopsOnSend() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        let now = Date()
        model.draft = "h"
        model.draftEdited(now: now)
        XCTAssertEqual(model.typingSignals, [], "Nothing goes out without the channel")
        model.typingChannelChanged(true)
        model.draft = "he"
        model.draftEdited(now: now)
        model.draft = "hey"
        model.draftEdited(now: now.addingTimeInterval(1))
        XCTAssertEqual(model.typingSignals, [true])
        model.draft = "hey all"
        model.draftEdited(now: now.addingTimeInterval(3.1))
        XCTAssertEqual(model.typingSignals, [true, true])
        await model.send()
        XCTAssertEqual(model.typingSignals, [true, true, false], "Sending says stop")
        model.typingStopped()
        XCTAssertEqual(model.typingSignals, [true, true, false], "Only one stop")
    }

    func testLinksOpenInSafariOrTheSystemAndNothingElseOpens() async {
        let model = model(.chatPolish)
        var handed: [URL] = []
        model.openSystemURL = { handed.append($0) }
        model.openLink(URL(string: "https://www.callofduty.com/patchnotes")!)
        XCTAssertEqual(model.safariLink?.url.absoluteString, "https://www.callofduty.com/patchnotes")
        model.safariLink = nil
        model.openLink(URL(string: "mailto:sam@example.com")!)
        model.openLink(URL(string: "tel:5551234567")!)
        XCTAssertEqual(handed.map(\.absoluteString), ["mailto:sam@example.com", "tel:5551234567"])
        XCTAssertNil(model.safariLink)
        model.openLink(URL(string: "javascript:alert(1)")!)
        XCTAssertEqual(handed.count, 2)
        XCTAssertNil(model.safariLink)
    }

}

/// Which observed properties were written. onChange runs synchronously on the
/// writer's thread (the main actor here), so no lock.
private final class Changed: @unchecked Sendable {
    private(set) var names: [String] = []
    func add(_ name: String) { names.append(name) }
}
