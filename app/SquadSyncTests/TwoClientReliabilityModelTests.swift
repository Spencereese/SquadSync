import XCTest
@testable import SquadSync

/// Two LiveSessionModel clients sharing one mock world. Simulator / Mac only:
/// LiveSessionModel lives in the SwiftUI app target.
@MainActor
final class TwoClientReliabilityModelTests: XCTestCase {
    private var world: MockChatWorld!
    private var alexOut: ChatOutbox!
    private var rileyOut: ChatOutbox!
    private var alexStore: MemorySessionStore!
    private var rileyStore: MemorySessionStore!
    private var alex: LiveSessionModel!
    private var riley: LiveSessionModel!

    override func setUp() async throws {
        world = MockChatWorld()
        alexOut = tempOutbox()
        rileyOut = tempOutbox()
        alexStore = MemorySessionStore()
        rileyStore = MemorySessionStore()
        alex = makeModel(userId: MockChatWorld.alex, outbox: alexOut, store: alexStore)
        riley = makeModel(userId: MockChatWorld.riley, outbox: rileyOut, store: rileyStore)
        stubPhotoEncoder(alex)
        stubPhotoEncoder(riley)
        await alex.reloadChat()
        await riley.reloadChat()
        XCTAssertEqual(alex.chatLoad, .loaded)
        XCTAssertEqual(riley.chatLoad, .loaded)
    }

    private func tempOutbox() -> ChatOutbox {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("model-two-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return ChatOutbox(directory: dir)
    }

    private func makeModel(userId: UUID, outbox: ChatOutbox, store: MemorySessionStore) -> LiveSessionModel {
        LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: .chatEmpty,
            sessionStore: store,
            outbox: outbox,
            mockWorld: world,
            mockViewer: userId
        )
    }

    private func stubPhotoEncoder(_ model: LiveSessionModel) {
        model.photoEncoder = { data in
            ChatPhotoEncoded(jpeg: data, width: 8, height: 8)
        }
    }

    private func lastOwnSend(_ model: LiveSessionModel, body: String) -> ChatEntry? {
        model.log.entries.last { $0.body == body }
    }

    // MARK: Existing coverage kept

    func testForegroundSendIsConfirmedWhenTheOtherModelIsIdle() async {
        alex.draft = "from alex"
        await alex.send()
        let sent = lastOwnSend(alex, body: "from alex")
        XCTAssertEqual(sent?.delivery, .sent)
        await riley.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.body == "from alex" }.count, 1)
    }

    func testBackgroundedModelBackfillsOnBecameActive() async {
        alex.draft = "while riley was away"
        await alex.send()
        XCTAssertFalse(riley.log.entries.contains { $0.body == "while riley was away" })
        await riley.becameActive()
        XCTAssertTrue(riley.log.entries.contains { $0.body == "while riley was away" }, "The returning client must backfill")
    }

    /// Live Scenario 4 with B at the bottom: backfill lands, unread is 3 until
    /// pinned catch-up, the jump pill stays hidden, and the divider is not
    /// reopened because it settled on the first load.
    func testForegroundCatchUpAtBottomClearsUnreadWithoutAJumpPill() async {
        XCTAssertNil(riley.unreadMarker.anchor)
        await riley.catchUp(pinned: true)
        alex.draft = "bg1"
        await alex.send()
        alex.draft = "bg2"
        await alex.send()
        alex.draft = "bg3"
        await alex.send()
        XCTAssertFalse(riley.log.entries.contains { $0.body == "bg3" })
        await riley.becameActive()
        XCTAssertEqual(riley.log.entries.filter { $0.body.hasPrefix("bg") }.map(\.body), ["bg1", "bg2", "bg3"])
        XCTAssertEqual(riley.log.unreadCount(viewerId: MockChatWorld.riley), 3)
        XCTAssertNil(riley.unreadMarker.anchor, "The divider settled on the first load and is not reopened")
        XCTAssertFalse(ChatJump.shows(pinned: true, hasMessages: true), "Jump to latest stays hidden while pinned to the bottom")
        XCTAssertTrue(ChatJump.shows(pinned: false, hasMessages: true), "Jump to latest shows only after scrolling up")
        await riley.catchUp(pinned: false)
        XCTAssertEqual(riley.log.unreadCount(viewerId: MockChatWorld.riley), 3, "A scrolled-up catch-up does not mark read")
        await riley.catchUp(pinned: true)
        XCTAssertEqual(riley.log.unreadCount(viewerId: MockChatWorld.riley), 0)
        XCTAssertNil(riley.unreadMarker.anchor)
    }

    func testPollBringsReactionsToTheOtherModel() async {
        guard let target = alex.log.entries.first?.id else {
            return XCTFail("Need a seeded message")
        }
        await alex.tap(.thumbs, on: target)
        await riley.pollNow()
        XCTAssertEqual(riley.board.marks.filter { $0.messageId == target }.count, 1)
    }

    func testSessionRestoreKeepsTheSameChat() async {
        alex.draft = "persist me"
        await alex.send()
        let second = makeModel(userId: MockChatWorld.alex, outbox: alexOut, store: alexStore)
        await second.restore()
        await second.reloadChat()
        XCTAssertEqual(second.squad?.id, world.squadId)
        XCTAssertTrue(second.log.entries.contains { $0.body == "persist me" })
    }

    // MARK: 1. Offline send, then reconnect

    func testOfflineSendStaysVisibleThenSendsOnceOnReconnect() async {
        world.pipe(for: MockChatWorld.alex).offline = true
        alex.draft = "on my way"
        await alex.send()
        let pending = lastOwnSend(alex, body: "on my way")
        XCTAssertEqual(pending?.delivery, .failed, "Offline send must show failed, not vanish or stay sending")
        let id = pending!.id
        XCTAssertEqual(alexOut.load(squadId: world.squadId, userId: MockChatWorld.alex).map(\.id), [id])
        await riley.pollNow()
        XCTAssertFalse(riley.log.entries.contains { $0.id == id })

        world.pipe(for: MockChatWorld.alex).offline = false
        await alex.retry(id)
        XCTAssertEqual(alex.log.entries.first { $0.id == id }?.delivery, .sent)
        XCTAssertTrue(alexOut.load(squadId: world.squadId, userId: MockChatWorld.alex).isEmpty)
        await riley.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
    }

    // MARK: 2. Same-id retry and duplicate echo

    func testRetryOfTheSameIdLeavesOneMessageOnBothClients() async throws {
        world.pipe(for: MockChatWorld.alex).offline = true
        alex.draft = "retry me"
        await alex.send()
        let id = try XCTUnwrap(lastOwnSend(alex, body: "retry me")?.id)
        XCTAssertEqual(alex.log.entries.first { $0.id == id }?.delivery, .failed)
        world.pipe(for: MockChatWorld.alex).offline = false
        await alex.retry(id)
        await alex.retry(id)
        await riley.pollNow()
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        let stored = try await world.chat.history(squadId: world.squadId).filter { $0.id == id }
        XCTAssertEqual(stored.count, 1)
    }

    func testLateAndDuplicatedEchoLeavesOneMessage() async throws {
        alex.draft = "echo"
        await alex.send()
        let id = try XCTUnwrap(lastOwnSend(alex, body: "echo")?.id)
        world.pipe(for: MockChatWorld.riley).policy.duplicate = true
        world.pipe(for: MockChatWorld.alex).policy.duplicate = true
        await riley.pollNow()
        await alex.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertEqual(alex.log.entries.filter { $0.id == id }.count, 1)
        await riley.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
    }

    // MARK: 3. Kill during send

    func testKillDuringSendRestoresThePendingMessageAsFailed() async {
        let id = UUID()
        let message = RemoteMessage(
            id: id,
            squadId: world.squadId,
            senderId: MockChatWorld.alex,
            body: "killed mid-send",
            sentAt: Date()
        )
        alexOut.add(OutboxItem(message))
        let relaunched = makeModel(userId: MockChatWorld.alex, outbox: alexOut, store: alexStore)
        await relaunched.reloadChat()
        XCTAssertEqual(relaunched.log.entries.first { $0.id == id }?.delivery, .failed)
        XCTAssertEqual(relaunched.log.entries.filter { $0.id == id }.count, 1)
        await relaunched.retry(id)
        XCTAssertEqual(relaunched.log.entries.first { $0.id == id }?.delivery, .sent)
        await riley.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.id == id }.count, 1)
    }

    func testKillAfterTheServerStoredTheSendDoesNotDuplicate() async throws {
        let id = UUID()
        let message = RemoteMessage(
            id: id,
            squadId: world.squadId,
            senderId: MockChatWorld.alex,
            body: "stored before kill",
            sentAt: Date()
        )
        _ = try await world.chat.send(message)
        alexOut.add(OutboxItem(message))
        let relaunched = makeModel(userId: MockChatWorld.alex, outbox: alexOut, store: alexStore)
        await relaunched.reloadChat()
        XCTAssertEqual(relaunched.log.entries.first { $0.id == id }?.delivery, .sent)
        XCTAssertEqual(relaunched.log.entries.filter { $0.id == id }.count, 1)
        XCTAssertTrue(alexOut.load(squadId: world.squadId, userId: MockChatWorld.alex).isEmpty)
    }

    // MARK: 6. Bump while the other client is offline

    func testBumpSentWhileTheOtherClientIsOfflineIsPresentOnceAfterReconnect() async throws {
        let original = try XCTUnwrap(alex.log.entries.first?.id)
        world.pipe(for: MockChatWorld.riley).offline = true
        await alex.bump(original)
        let bump = try XCTUnwrap(alex.log.entries.last { $0.kind == .bump })
        XCTAssertEqual(bump.delivery, .sent)
        XCTAssertFalse(riley.log.entries.contains { $0.id == bump.id })
        world.pipe(for: MockChatWorld.riley).offline = false
        await riley.becameActive()
        XCTAssertEqual(riley.log.entries.filter { $0.id == bump.id }.count, 1)
        XCTAssertEqual(riley.log.entries.first { $0.id == bump.id }?.kind, .bump)
        await riley.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.id == bump.id }.count, 1)
        XCTAssertEqual(alex.log.entries.filter { $0.id == bump.id }.count, 1)
    }

    // MARK: 7. Interrupted photo send

    func testPhotoUploadInterruptFailsHonestlyAndRetryDoesNotDuplicate() async throws {
        XCTAssertTrue(alex.chatCaps.photos)
        world.mediaPipe(for: MockChatWorld.alex).failUploads = 1
        await alex.addPickedPhotos([Data(repeating: 0xFF, count: 32)])
        XCTAssertEqual(alex.photoDrafts.count, 1)
        alex.draft = "clip"
        await alex.sendPhotos()
        let photo = try XCTUnwrap(alex.log.entries.last { $0.kind == .photo })
        XCTAssertEqual(photo.delivery, .failed)
        XCTAssertEqual(alex.photoUploads[photo.id]?.phase, .failed)
        await riley.pollNow()
        XCTAssertFalse(riley.log.entries.contains { $0.id == photo.id })
        await alex.retry(photo.id)
        XCTAssertEqual(alex.log.entries.first { $0.id == photo.id }?.delivery, .sent)
        await riley.pollNow()
        XCTAssertEqual(alex.log.entries.filter { $0.id == photo.id }.count, 1)
        XCTAssertEqual(riley.log.entries.filter { $0.id == photo.id }.count, 1)
        let alexGallery = ChatMediaGallery.items(entries: alex.log.entries, name: { _ in "Member" }).map(\.path)
        let rileyGallery = ChatMediaGallery.items(entries: riley.log.entries, name: { _ in "Member" }).map(\.path)
        XCTAssertEqual(alexGallery, rileyGallery)
        XCTAssertTrue(alexGallery.contains(ChatPhotoPath.object(squadId: world.squadId, messageId: photo.id, index: 0)))
    }

    // MARK: 8. Game on while reconnecting

    func testGameOnJoinWhileTheOtherClientReconnectsConverges() async throws {
        XCTAssertTrue(alex.squad?.members.contains { $0.id == MockChatWorld.alex } == true)
        XCTAssertTrue(alex.squad?.members.contains { $0.id == MockChatWorld.riley } == true)
        XCTAssertTrue(riley.squad?.members.contains { $0.id == MockChatWorld.alex } == true)
        XCTAssertTrue(riley.squad?.members.contains { $0.id == MockChatWorld.riley } == true)
        alex.openGameOn(game: "Warzone")
        alex.gameOnDraft.need = 1
        let started = await alex.startGameOn()
        XCTAssertTrue(started)
        await alex.retryGameOns()
        let callId = try XCTUnwrap(alex.liveGameOns().first?.id)
        await riley.becameActive()
        world.gamePipe(for: MockChatWorld.riley).offline = true
        await riley.joinGameOn(callId)
        XCTAssertEqual(riley.gameOnErrors[callId], GameOnProblem.offline.message, "An offline join must be refused honestly")
        let storedAfterOffline = try XCTUnwrap(world.gameOn.stored.first { $0.id == callId })
        XCTAssertNil(storedAfterOffline.closedAt, "The offline join must not close the call")
        XCTAssertFalse(storedAfterOffline.seats.contains { $0.userId == MockChatWorld.riley && $0.isIn }, "The server must refuse the offline join")
        XCTAssertTrue(storedAfterOffline.seats.contains { $0.userId == MockChatWorld.alex && $0.isIn })
        let afterOffline = try XCTUnwrap(alex.gameOns.first { $0.id == callId } ?? riley.gameOns.first { $0.id == callId })
        XCTAssertFalse(afterOffline.seats.contains { $0.userId == MockChatWorld.riley && $0.isIn }, "Riley must not be seated while offline")
        world.gamePipe(for: MockChatWorld.riley).offline = false
        await riley.becameActive()
        await riley.joinGameOn(callId)
        XCTAssertNil(riley.gameOnErrors[callId])
        await alex.pollNow()
        await riley.pollNow()
        let alexCall = try XCTUnwrap(alex.gameOns.first { $0.id == callId })
        let rileyCall = try XCTUnwrap(riley.gameOns.first { $0.id == callId })
        XCTAssertEqual(Set(alexCall.seats.filter(\.isIn).map(\.userId)), Set(rileyCall.seats.filter(\.isIn).map(\.userId)))
        XCTAssertTrue(alexCall.seats.contains { $0.userId == MockChatWorld.riley && $0.isIn })
        XCTAssertEqual(alex.gameOns.filter { $0.id == callId }.count, 1)
        XCTAssertEqual(riley.gameOns.filter { $0.id == callId }.count, 1)
    }

    // MARK: 9. Push opens the exact message

    func testColdPushOpensTheExactMessageAfterTheFirstLoad() async throws {
        alex.draft = "pushed"
        await alex.send()
        let id = try XCTUnwrap(lastOwnSend(alex, body: "pushed")?.id)
        let relaunched = makeModel(userId: MockChatWorld.riley, outbox: rileyOut, store: rileyStore)
        relaunched.requestOpen(messageId: id)
        XCTAssertNil(relaunched.followSend, "Cold launch holds the push until the chat loads")
        await relaunched.reloadChat()
        await relaunched.openTask?.value
        XCTAssertEqual(relaunched.followSend, id)
        XCTAssertTrue(relaunched.log.entries.contains { $0.id == id })
    }

    func testWarmPushOpensTheExactMessageWhenTheListIsAlreadyOpen() async throws {
        alex.draft = "warm-push"
        await alex.send()
        let id = try XCTUnwrap(lastOwnSend(alex, body: "warm-push")?.id)
        await riley.pollNow()
        riley.requestOpen(messageId: id)
        await riley.openTask?.value
        XCTAssertEqual(riley.followSend, id)
        XCTAssertEqual(riley.highlightedMessage, id)
    }
}
