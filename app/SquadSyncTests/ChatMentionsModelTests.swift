import XCTest
@testable import SquadSync

/// Mention picker state on the live session model: candidates from the
/// group's members, inserting into the draft, and clearing after insert or send.
@MainActor
final class ChatMentionsModelTests: XCTestCase {
    private func model(_ scenario: LaunchScenario) -> LiveSessionModel {
        LiveSessionModel(
            config: BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test"),
            backend: .mock,
            scenario: scenario
        )
    }

    func testTypingAtListsOtherMembersAndHidesYou() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.draft = "@"
        let names = model.mentionCandidates.map(\.displayName)
        XCTAssertEqual(names, ["Alex", "Casey", "Jordan", "Sam"])
        XCTAssertFalse(model.mentionCandidates.contains { $0.id == model.chatViewerId })
        XCTAssertTrue(model.showsMentionPicker)
        model.draft = "@jo"
        XCTAssertEqual(model.mentionCandidates.map(\.displayName), ["Jordan"])
        model.draft = "hello"
        XCTAssertEqual(model.mentionCandidates, [])
        XCTAssertFalse(model.showsMentionPicker)
    }

    func testAnEmailInTheDraftDoesNotOpenThePicker() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.draft = "alex@example.com"
        XCTAssertFalse(model.showsMentionPicker)
        XCTAssertEqual(model.mentionCandidates, [])
    }

    func testInsertingAMentionWritesTheNameAndClearsThePicker() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.draft = "hey @Al"
        XCTAssertTrue(model.showsMentionPicker)
        let alex = try! XCTUnwrap(model.mentionCandidates.first { $0.displayName == "Alex" })
        model.insertMention(alex)
        XCTAssertEqual(model.draft, "hey @Alex ")
        XCTAssertFalse(model.showsMentionPicker)
        XCTAssertEqual(model.mentionCandidates, [])
    }

    func testSendingClearsTheDraftAndThePicker() async {
        let model = model(.chatPolish)
        await model.reloadChat()
        model.draft = "@"
        XCTAssertTrue(model.showsMentionPicker)
        model.draft = "@Alex on my way"
        await model.send()
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(model.showsMentionPicker)
        XCTAssertEqual(model.log.ordered.last?.body, "@Alex on my way")
    }
}
