import XCTest
@testable import SquadSync

/// Two independent clients of the group chat, sharing the mock server.
/// Foundation only, so the Linux harness can run these.
@MainActor
final class TwoClientReliabilityTests: XCTestCase {
    private var world: MockChatWorld!
    private var alexOutbox: ChatOutbox!
    private var rileyOutbox: ChatOutbox!
    private var alexStore: ReliabilitySessionStore!
    private var rileyStore: ReliabilitySessionStore!
    private var alex: TwoClientChatClient!
    private var riley: TwoClientChatClient!

    override func setUp() async throws {
        world = MockChatWorld()
        alexOutbox = tempOutbox()
        rileyOutbox = tempOutbox()
        alexStore = ReliabilitySessionStore()
        rileyStore = ReliabilitySessionStore()
        alex = world.makeClient(userId: MockChatWorld.alex, outbox: alexOutbox, store: alexStore)
        riley = world.makeClient(userId: MockChatWorld.riley, outbox: rileyOutbox, store: rileyStore)
        await alex.load()
        await riley.load()
        XCTAssertTrue(alex.chatReady)
        XCTAssertTrue(riley.chatReady)
    }

    private func tempOutbox() -> ChatOutbox {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("two-client-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return ChatOutbox(directory: dir)
    }

    private func relaunch(_ userId: UUID) -> TwoClientChatClient {
        let outbox = userId == MockChatWorld.alex ? alexOutbox! : rileyOutbox!
        let store = userId == MockChatWorld.alex ? alexStore! : rileyStore!
        return world.makeClient(userId: userId, outbox: outbox, store: store)
    }

    // MARK: 1. Offline send, then reconnect

    func testOfflineSendStaysVisibleThenSendsOnceOnReconnect() async {
        world.pipe(for: MockChatWorld.alex).offline = true
        let id = UUID()
        await alex.send("on my way", id: id)
        XCTAssertEqual(alex.delivery(of: id), .failed, "Offline send must show failed, not vanish or stay sending")
        XCTAssertEqual(alexOutbox.load(squadId: world.squadId, userId: MockChatWorld.alex).map(\.id), [id])
        XCTAssertFalse(riley.ids().contains(id), "The other client must not see a send that never reached the server")

        world.pipe(for: MockChatWorld.alex).offline = false
        await alex.retry(id)
        XCTAssertEqual(alex.delivery(of: id), .sent)
        XCTAssertTrue(alexOutbox.load(squadId: world.squadId, userId: MockChatWorld.alex).isEmpty)
        await riley.poll()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
    }

    func testOfflineSendShowsSendingThenFailed() async {
        world.pipe(for: MockChatWorld.alex).offline = true
        let id = UUID()
        alex.beginLocalSend(id: id, body: "queued")
        XCTAssertEqual(alex.delivery(of: id), .sending)
        await alex.retry(id)
        XCTAssertEqual(alex.delivery(of: id), .failed)
    }

    // MARK: 2. Retry same id, late or duplicated echo

    func testRetryOfTheSameIdLeavesOneMessageOnBothClients() async throws {
        let id = UUID()
        world.pipe(for: MockChatWorld.alex).offline = true
        await alex.send("retry me", id: id)
        XCTAssertEqual(alex.delivery(of: id), .failed)
        world.pipe(for: MockChatWorld.alex).offline = false
        await alex.retry(id)
        await alex.retry(id)
        await riley.poll()
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        let stored = try await world.chat.history(squadId: world.squadId).filter { $0.id == id }
        XCTAssertEqual(stored.count, 1)
    }

    func testLateAndDuplicatedEchoLeavesOneMessage() async throws {
        let id = UUID()
        await alex.send("echo", id: id)
        XCTAssertEqual(alex.delivery(of: id), .sent)
        world.pipe(for: MockChatWorld.riley).policy.duplicate = true
        world.pipe(for: MockChatWorld.alex).policy.duplicate = true
        await riley.poll()
        await alex.poll()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
        // A late echo of the same row.
        let row = try await world.chat.message(squadId: world.squadId, id: id)
        alex.ingestEcho(try XCTUnwrap(row))
        alex.ingestEcho(try XCTUnwrap(row))
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
    }

    func testReorderedHistoryStillLandsInOrderWithoutDuplicates() async {
        await alex.send("first")
        await riley.send("second")
        world.pipe(for: MockChatWorld.riley).policy.reorder = true
        world.pipe(for: MockChatWorld.riley).policy.duplicate = true
        await riley.poll()
        let sent = riley.log.ordered.filter { $0.delivery == .sent }
        XCTAssertEqual(sent.map(\.body).suffix(2), ["first", "second"])
        XCTAssertEqual(Set(riley.ids()).count, riley.ids().count)
    }

    // MARK: 3. Kill or background during send, then relaunch

    func testKillDuringSendRestoresThePendingMessageAsFailed() async {
        let id = UUID()
        let message = RemoteMessage(id: id, squadId: world.squadId, senderId: MockChatWorld.alex, body: "killed mid-send", sentAt: Date())
        alexOutbox.add(OutboxItem(message))
        alex.simulateKill()
        let relaunched = relaunch(MockChatWorld.alex)
        let restoredFailed = await relaunched.restore()
        XCTAssertTrue(restoredFailed)
        XCTAssertEqual(relaunched.delivery(of: id), .failed, "A kill must not drop the pending message")
        XCTAssertEqual(relaunched.log.entries.filter { $0.id == id }.count, 1)
        await relaunched.retry(id)
        XCTAssertEqual(relaunched.delivery(of: id), .sent)
        await riley.poll()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
    }

    func testKillAfterTheServerStoredTheSendDoesNotDuplicate() async throws {
        let id = UUID()
        let message = RemoteMessage(id: id, squadId: world.squadId, senderId: MockChatWorld.alex, body: "stored before kill", sentAt: Date())
        _ = try await world.chat.send(message)
        alexOutbox.add(OutboxItem(message))
        alex.simulateKill()
        let relaunched = relaunch(MockChatWorld.alex)
        let restoredSent = await relaunched.restore()
        XCTAssertTrue(restoredSent)
        XCTAssertEqual(relaunched.delivery(of: id), .sent, "The server already has it")
        XCTAssertEqual(relaunched.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertTrue(alexOutbox.load(squadId: world.squadId, userId: MockChatWorld.alex).isEmpty)
    }

    func testBackgroundDuringSendThenForegroundSettlesHonestly() async {
        world.pipe(for: MockChatWorld.alex).offline = true
        let id = UUID()
        await alex.send("backgrounded", id: id)
        alex.background()
        world.pipe(for: MockChatWorld.alex).offline = false
        await alex.foreground()
        let state = alex.delivery(of: id)
        XCTAssertTrue(state == .failed || state == .sent, "Must not stay silently sending, got \(String(describing: state))")
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
    }

    // MARK: 4. Other client backgrounded, then backfill and unread

    func testBackgroundedClientBackfillsTheGapAndUnreadCount() async {
        riley.pinnedToBottom = false
        riley.background()
        await alex.send("gap-1")
        await alex.send("gap-2")
        await alex.send("gap-3")
        XCTAssertFalse(riley.bodies().contains("gap-3"), "Backgrounded client does not poll")
        await riley.foreground()
        XCTAssertTrue(riley.bodies().contains("gap-1"))
        XCTAssertTrue(riley.bodies().contains("gap-2"))
        XCTAssertTrue(riley.bodies().contains("gap-3"))
        XCTAssertEqual(riley.unreadCount(), 3)
        riley.pinnedToBottom = true
        await riley.catchUpIfPinned()
        XCTAssertEqual(riley.unreadCount(), 0)
    }

    /// Returning at the bottom: the three messages arrive, unread is briefly 3,
    /// then pinned catch-up marks them read. The jump pill stays hidden while
    /// pinned. The divider is not part of this stand-in; it is settled once on
    /// the first load (see ChatThreadTests).
    func testForegroundCatchUpAtBottomClearsUnreadAndHidesTheJumpPill() async {
        XCTAssertTrue(riley.pinnedToBottom)
        await riley.catchUpIfPinned()
        riley.background()
        await alex.send("bg1")
        await alex.send("bg2")
        await alex.send("bg3")
        XCTAssertFalse(riley.bodies().contains("bg3"), "Backgrounded client does not poll")
        await riley.foreground()
        XCTAssertEqual(riley.bodies().filter { $0.hasPrefix("bg") }, ["bg1", "bg2", "bg3"])
        XCTAssertEqual(riley.unreadCount(), 3)
        XCTAssertFalse(ChatJump.shows(pinned: riley.pinnedToBottom, hasMessages: true), "Jump to latest stays hidden while pinned to the bottom")
        riley.pinnedToBottom = false
        await riley.catchUpIfPinned()
        XCTAssertEqual(riley.unreadCount(), 3, "A scrolled-up catch-up does not mark read")
        XCTAssertTrue(ChatJump.shows(pinned: riley.pinnedToBottom, hasMessages: true))
        riley.pinnedToBottom = true
        await riley.catchUpIfPinned()
        XCTAssertEqual(riley.unreadCount(), 0)
        XCTAssertFalse(ChatJump.shows(pinned: true, hasMessages: true))
    }

    func testForegroundSendIsConfirmedEvenWhenTheOtherClientIsBackgrounded() async {
        riley.background()
        let id = UUID()
        await alex.send("while riley is away", id: id)
        XCTAssertEqual(alex.delivery(of: id), .sent, "A foreground send must not stay unconfirmed because the other client is backgrounded")
        await riley.foreground()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(riley.delivery(of: id), .sent)
    }

    func testBackfillFillsAHoleLargerThanOneHistoryWindow() async {
        riley.background()
        let extra = SupabaseChatService.historyLimit + 20
        for index in 0..<extra {
            let row = RemoteMessage(
                id: UUID(),
                squadId: world.squadId,
                senderId: MockChatWorld.alex,
                body: "bulk-\(index)",
                sentAt: Date().addingTimeInterval(Double(index) + 1)
            )
            world.chat.seed(row)
        }
        await riley.foreground()
        XCTAssertTrue(riley.bodies().contains("bulk-0"), "The oldest missed row must be backfilled, not left in a hole")
        XCTAssertTrue(riley.bodies().contains("bulk-\(extra - 1)"))
        XCTAssertEqual(riley.log.entries.filter { $0.body.hasPrefix("bulk-") }.count, extra)
    }

    // MARK: 5. Reactions while offline or reconnecting

    func testReactionAddedWhileTheOtherClientIsOfflineEndsConsistent() async {
        let target = ChatSeed.messageId
        riley.background()
        world.pipe(for: MockChatWorld.riley).offline = true
        await alex.react(messageId: target, emoji: "👍", active: true)
        world.pipe(for: MockChatWorld.riley).offline = false
        await riley.foreground()
        XCTAssertEqual(alex.board.marks.filter { $0.messageId == target && $0.emoji == "👍" }.count, 1)
        XCTAssertEqual(riley.board.marks.filter { $0.messageId == target && $0.emoji == "👍" }.count, 1)
    }

    func testReactionRemovedWhileReconnectingEndsConsistent() async {
        let target = ChatSeed.messageId
        await riley.react(messageId: target, emoji: "👍", active: true)
        await alex.poll()
        XCTAssertEqual(alex.board.marks.filter { $0.messageId == target && $0.userId == MockChatWorld.riley }.count, 1)
        world.pipe(for: MockChatWorld.riley).offline = true
        await riley.react(messageId: target, emoji: "👍", active: false)
        XCTAssertEqual(riley.board.marks.filter { $0.messageId == target && $0.userId == MockChatWorld.riley }.count, 1, "A failed remove must roll back to the server state")
        world.pipe(for: MockChatWorld.riley).offline = false
        await riley.react(messageId: target, emoji: "👍", active: false)
        await alex.poll()
        XCTAssertTrue(alex.board.marks.filter { $0.messageId == target && $0.userId == MockChatWorld.riley }.isEmpty)
        XCTAssertTrue(riley.board.marks.filter { $0.messageId == target && $0.userId == MockChatWorld.riley }.isEmpty)
    }

    func testPollRefreshesReactionsWithoutAFullReload() async {
        await alex.react(messageId: ChatSeed.messageId, emoji: "🔥", active: true)
        await riley.poll()
        XCTAssertEqual(riley.board.marks.filter { $0.emoji == "🔥" }.count, 1, "A disconnected client that only polls must still see reactions")
    }

    // MARK: 6. Bump while the other client is offline

    func testBumpSentWhileTheOtherClientIsOfflineIsPresentOnceAfterReconnect() async {
        riley.background()
        world.pipe(for: MockChatWorld.riley).offline = true
        let bumpId = UUID()
        await alex.bump(ChatSeed.messageId, id: bumpId)
        XCTAssertEqual(alex.delivery(of: bumpId), .sent)
        world.pipe(for: MockChatWorld.riley).offline = false
        await riley.foreground()
        XCTAssertEqual(riley.log.entries.filter { $0.id == bumpId }.count, 1)
        XCTAssertEqual(riley.log.entries.first { $0.id == bumpId }?.kind, .bump)
        await riley.poll()
        XCTAssertEqual(riley.log.entries.filter { $0.id == bumpId }.count, 1, "Reconnect must not duplicate the bump")
        XCTAssertEqual(alex.log.entries.filter { $0.id == bumpId }.count, 1)
    }

    // MARK: 7. Photo send interrupted mid-upload or mid-download

    func testPhotoUploadInterruptFailsHonestlyAndRetryDoesNotDuplicate() async throws {
        let jpeg = Data(repeating: 0xFF, count: 32)
        let id = UUID()
        world.mediaPipe(for: MockChatWorld.alex).failUploads = 1
        await alex.sendPhoto(jpeg: jpeg, caption: "clip", id: id)
        XCTAssertEqual(alex.delivery(of: id), .failed)
        XCTAssertEqual(alex.photoUploads[id]?.phase, .failed)
        XCTAssertFalse(riley.ids().contains(id))
        await alex.retry(id)
        XCTAssertEqual(alex.delivery(of: id), .sent)
        await riley.poll()
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(alex.galleryPaths(), riley.galleryPaths())
        XCTAssertTrue(alex.galleryPaths().contains(ChatPhotoPath.object(squadId: world.squadId, messageId: id, index: 0)))
    }

    func testPhotoDownloadInterruptCanRetryWithoutADuplicate() async throws {
        let jpeg = Data(repeating: 0xAA, count: 24)
        let id = UUID()
        await alex.sendPhoto(jpeg: jpeg, id: id)
        await riley.poll()
        let path = ChatPhotoPath.object(squadId: world.squadId, messageId: id, index: 0)
        world.mediaPipe(for: MockChatWorld.riley).failDownloads = true
        do {
            _ = try await riley.downloadPhoto(path)
            XCTFail("Download should fail while interrupted")
        } catch {}
        world.mediaPipe(for: MockChatWorld.riley).failDownloads = false
        let data = try await riley.downloadPhoto(path)
        XCTAssertEqual(data, jpeg)
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(alex.galleryPaths(), riley.galleryPaths())
    }

    // MARK: 8. Game on while one client is reconnecting

    func testGameOnJoinWhileTheOtherClientReconnectsConverges() async throws {
        let callId = try await alex.startGameOn(game: "Warzone", need: 1)
        riley.background()
        world.gamePipe(for: MockChatWorld.riley).offline = true
        do {
            try await riley.joinGameOn(callId)
            XCTFail("An offline join must be refused")
        } catch {
            XCTAssertEqual(error as? GameOnProblem, .offline)
        }
        await alex.refreshGameOn()
        XCTAssertFalse(alex.gameOns.first { $0.id == callId }?.seats.contains { $0.userId == MockChatWorld.riley && $0.isIn } ?? true)
        world.gamePipe(for: MockChatWorld.riley).offline = false
        try await riley.joinGameOn(callId)
        await alex.refreshGameOn()
        await riley.foreground()
        let alexCall = try XCTUnwrap(alex.gameOns.first { $0.id == callId })
        let rileyCall = try XCTUnwrap(riley.gameOns.first { $0.id == callId })
        XCTAssertEqual(Set(alexCall.seats.filter(\.isIn).map(\.userId)), Set(rileyCall.seats.filter(\.isIn).map(\.userId)))
        XCTAssertTrue(alexCall.seats.contains { $0.userId == MockChatWorld.riley && $0.isIn })
        XCTAssertEqual(alex.gameOns.filter { $0.id == callId }.count, 1)
        XCTAssertEqual(riley.gameOns.filter { $0.id == callId }.count, 1)
    }

    // MARK: 9. Chat push opens the exact chat or message

    func testColdPushOpensTheExactMessageAfterTheFirstLoad() async {
        let id = UUID()
        await alex.send("pushed", id: id)
        riley.simulateKill()
        let relaunched = relaunch(MockChatWorld.riley)
        relaunched.requestOpen(messageId: id)
        XCTAssertNil(relaunched.openedMessage, "Cold launch holds the push until the chat loads")
        let restoredPush = await relaunched.restore()
        XCTAssertTrue(restoredPush)
        XCTAssertEqual(relaunched.openedMessage, id)
        XCTAssertTrue(relaunched.ids().contains(id))
    }

    func testWarmPushOpensTheExactMessageWhenTheListIsAlreadyOpen() async {
        let id = UUID()
        await alex.send("warm-push", id: id)
        await riley.poll()
        riley.requestOpen(messageId: id)
        XCTAssertEqual(riley.openedMessage, id)
        riley.requestOpen(messageId: id)
        XCTAssertEqual(riley.openedMessage, id, "The same push settling again does not lose the target")
    }

    func testPushPayloadRequiresTheChatAndMessage() async {
        let squad = world.squadId
        let message = UUID()
        let payload = PushPayloadParser.parse([
            "type": "squad_message",
            "squad_id": squad.uuidString,
            "message_id": message.uuidString
        ])
        XCTAssertEqual(payload?.kind, .chat)
        XCTAssertEqual(payload?.squadId, squad)
        XCTAssertEqual(payload?.messageId, message)
        XCTAssertEqual(
            PushLanding.step(payload: payload!, signedIn: true, membershipKnown: true, memberOfTarget: true),
            .open(payload!)
        )
    }

    // MARK: 10. Session restore after relaunch

    func testSessionRestoreAfterRelaunchKeepsTheSameChat() async {
        await alex.send("still here")
        alex.simulateKill()
        let relaunched = relaunch(MockChatWorld.alex)
        let restored = await relaunched.restore()
        XCTAssertTrue(restored)
        XCTAssertEqual(relaunched.session?.userId, MockChatWorld.alex)
        XCTAssertEqual(relaunched.squadId, world.squadId)
        XCTAssertTrue(relaunched.bodies().contains("still here"))
        XCTAssertTrue(relaunched.bodies().contains("Who's on tonight?"))
    }

    func testDroppedHistoryReadDoesNotWipeTheThread() async {
        await alex.send("keep me")
        await riley.poll()
        let before = riley.ids()
        world.pipe(for: MockChatWorld.riley).policy.dropReads = 1
        await riley.poll()
        XCTAssertEqual(riley.ids(), before, "A dropped poll must not empty the chat")
    }
}
