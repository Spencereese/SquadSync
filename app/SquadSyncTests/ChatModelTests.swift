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
}

/// Which observed properties were written. onChange runs synchronously on the
/// writer's thread (the main actor here), so no lock.
private final class Changed: @unchecked Sendable {
    private(set) var names: [String] = []
    func add(_ name: String) { names.append(name) }
}
