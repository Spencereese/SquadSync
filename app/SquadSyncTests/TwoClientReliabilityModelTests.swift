import XCTest
@testable import SquadSync

/// Two LiveSessionModel clients sharing one mock world. Simulator / Mac only:
/// LiveSessionModel lives in the SwiftUI app target.
@MainActor
final class TwoClientReliabilityModelTests: XCTestCase {
    private func pair() -> (MockChatWorld, LiveSessionModel, LiveSessionModel) {
        let world = MockChatWorld()
        let alexOut = ChatOutbox(directory: FileManager.default.temporaryDirectory.appendingPathComponent("alex-\(UUID().uuidString)", isDirectory: true))
        let rileyOut = ChatOutbox(directory: FileManager.default.temporaryDirectory.appendingPathComponent("riley-\(UUID().uuidString)", isDirectory: true))
        let alex = LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: .chatEmpty,
            outbox: alexOut,
            mockWorld: world,
            mockViewer: MockChatWorld.alex
        )
        let riley = LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: .chatEmpty,
            outbox: rileyOut,
            mockWorld: world,
            mockViewer: MockChatWorld.riley
        )
        return (world, alex, riley)
    }

    func testForegroundSendIsConfirmedWhenTheOtherModelIsIdle() async {
        let (_, alex, riley) = pair()
        await alex.reloadChat()
        await riley.reloadChat()
        alex.draft = "from alex"
        await alex.send()
        let sent = alex.log.entries.last { $0.body == "from alex" }
        XCTAssertEqual(sent?.delivery, .sent)
        await riley.pollNow()
        XCTAssertEqual(riley.log.entries.filter { $0.body == "from alex" }.count, 1)
    }

    func testBackgroundedModelBackfillsOnBecameActive() async {
        let (_, alex, riley) = pair()
        await alex.reloadChat()
        await riley.reloadChat()
        alex.draft = "while riley was away"
        await alex.send()
        XCTAssertFalse(riley.log.entries.contains { $0.body == "while riley was away" })
        await riley.becameActive()
        XCTAssertTrue(riley.log.entries.contains { $0.body == "while riley was away" }, "The returning client must backfill")
    }

    func testPollBringsReactionsToTheOtherModel() async {
        let (_, alex, riley) = pair()
        await alex.reloadChat()
        await riley.reloadChat()
        guard let target = alex.log.entries.first?.id else {
            return XCTFail("Need a seeded message")
        }
        await alex.tap(.thumbs, on: target)
        await riley.pollNow()
        XCTAssertEqual(riley.board.marks.filter { $0.messageId == target }.count, 1)
    }

    func testSessionRestoreKeepsTheSameChat() async {
        let store = MemorySessionStore()
        let world = MockChatWorld()
        let first = LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: .chatEmpty,
            sessionStore: store,
            mockWorld: world,
            mockViewer: MockChatWorld.alex
        )
        await first.reloadChat()
        first.draft = "persist me"
        await first.send()
        let second = LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: .chatEmpty,
            sessionStore: store,
            mockWorld: world,
            mockViewer: MockChatWorld.alex
        )
        await second.restore()
        await second.reloadChat()
        XCTAssertEqual(second.squad?.id, world.squadId)
        XCTAssertTrue(second.log.entries.contains { $0.body == "persist me" })
    }
}
