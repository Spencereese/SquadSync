import XCTest

/// Composer @mentions: typing `@` shows the picker, tapping a member inserts
/// `@Name `, sending puts the mention in the thread, and the picker stays
/// compact at large text. Existing chat UI tests are untouched.
final class ChatMentionsUITests: XCTestCase {
    private func launch(_ scenario: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-backend", "mock", "-scenario", scenario] + (largeText ? ["-uitest-largeText"] : [])
        app.launch()
        return app
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    /// Same lookup as the composer timestamp tests: empty is a text field, typed
    /// text becomes a text view, so never keep the result across typing.
    private func composerField(_ app: XCUIApplication) -> XCUIElement {
        let view = app.textViews["Message"]
        if view.exists { return view }
        let field = app.textFields["Message"]
        if field.exists { return field }
        return app.descendants(matching: .any).matching(identifier: "Message").firstMatch
    }

    private func messageField(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let any = app.descendants(matching: .any).matching(identifier: "Message").firstMatch
        guard any.waitForExistence(timeout: 15) else {
            XCTFail("The composer's Message field was not on screen", file: file, line: line)
            return any
        }
        return composerField(app)
    }

    func testTypingAtShowsThePickerAndTappingAMemberInsertsTheName() {
        let app = launch("chatPolish")
        XCTAssertTrue(messageField(in: app).waitForExistence(timeout: 15))
        XCTAssertFalse(element("chat-mention-picker", in: app).exists, "The picker stays hidden until @")

        composerField(app).tap()
        composerField(app).typeText("@")
        let picker = element("chat-mention-picker", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Typing @ did not show the mention picker")

        let alex = app.buttons["Mention Alex"]
        XCTAssertTrue(alex.waitForExistence(timeout: 5), "Alex was not in the mention picker")
        XCTAssertTrue(alex.identifier.hasPrefix("chat-mention-option-"), "Mention option id was \(alex.identifier)")
        alex.tap()

        XCTAssertTrue(picker.waitForNonExistence(timeout: 5), "The picker stayed up after a mention was inserted")
        let draft = composerField(app).value as? String ?? ""
        XCTAssertTrue(draft.contains("@Alex"), "The composer did not insert @Alex: \(draft)")

        app.buttons["send-message"].tap()
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "@Alex")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 8), "The sent mention was not in the chat")
        XCTAssertFalse(element("chat-mention-picker", in: app).exists, "The picker stayed up after send")
    }

    func testThePickerStaysCompactAtLargeText() {
        let app = launch("chatPolish", largeText: true)
        let list = app.scrollViews["message-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 15))
        composerField(app).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Tapping the composer did not bring up the keyboard")
        let listBefore = list.frame.height
        composerField(app).typeText("@")
        let picker = element("chat-mention-picker", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Typing @ did not show the mention picker at large text")
        XCTAssertLessThan(picker.frame.height, 80, "The mention picker grew too tall at large text: \(picker.frame.height)")
        XCTAssertGreaterThan(list.frame.height, listBefore * 0.5, "The mention picker squeezed the chat list at large text: \(listBefore) -> \(list.frame.height)")
        XCTAssertTrue(app.buttons["send-message"].isHittable, "Send was pushed out of reach at large text")
        XCTAssertTrue(composerField(app).isHittable, "The composer was covered at large text")
    }
}
