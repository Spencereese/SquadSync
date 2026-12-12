import XCTest

/// Tap a text bubble to reveal its time line, and the composer that grows with the
/// draft. These live in their own file; the older chat tests are untouched.
///
/// The composer is a vertical-axis TextField, which UI tests may see as a text view
/// rather than a text field. `messageField` accepts either, so these tests say which
/// one they found (see the printed line) without guessing.
final class ChatComposerTimestampUITests: XCTestCase {
    private enum Seed {
        static func id(_ suffix: Int) -> String {
            "00000000-0000-0000-0000-" + String(format: "%012X", 0x300 + suffix)
        }
        static let question = id(0x21)
        static let alexSecond = id(0x22)
        static let mineFirst = id(0x23)
    }

    private func launch(_ scenario: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-backend", "mock", "-scenario", scenario] + (largeText ? ["-uitest-largeText"] : [])
        app.launch()
        return app
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    private func bubble(_ token: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat.bubble.\(token).")).firstMatch
    }

    private func timestamp(_ token: String, in app: XCUIApplication) -> XCUIElement {
        element("chat.bubble.timestamp.\(token)", in: app)
    }

    /// The composer's field, looked up fresh every time. An empty vertical-axis
    /// SwiftUI TextField is a text field to XCUITest; once it holds text it is a
    /// text view (`SwiftUI.VerticalTextView`), so a reference kept across typing
    /// stops matching ("Automation type mismatch"). Never keep the result across
    /// typing or sending: call this again before each tap, type, or frame read.
    private func composerField(_ app: XCUIApplication) -> XCUIElement {
        let view = app.textViews["Message"]
        if view.exists {
            print("[composer] exposed as a text view")
            return view
        }
        let field = app.textFields["Message"]
        if field.exists {
            print("[composer] exposed as a text field")
            return field
        }
        return app.descendants(matching: .any).matching(identifier: "Message").firstMatch
    }

    /// Waits (up to 15 s) for the composer to be on screen, then returns a fresh lookup.
    private func messageField(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let any = app.descendants(matching: .any).matching(identifier: "Message").firstMatch
        guard any.waitForExistence(timeout: 15) else {
            XCTFail("The composer's Message field was not on screen", file: file, line: line)
            return any
        }
        return composerField(app)
    }

    private func tapBubble(_ element: XCUIElement, in app: XCUIApplication) {
        if element.isHittable {
            element.tap()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    // MARK: Tap a bubble for its time

    func testTappingABubbleRevealsItsTimeAndTappingAgainHidesIt() {
        let app = launch("chatPolish")
        let target = bubble(Seed.question, in: app)
        XCTAssertTrue(target.waitForExistence(timeout: 15), "The seeded question bubble was not on screen")
        XCTAssertFalse(timestamp(Seed.question, in: app).exists, "The time line should start hidden")
        let before = target.frame

        tapBubble(target, in: app)
        let line = timestamp(Seed.question, in: app)
        XCTAssertTrue(line.waitForExistence(timeout: 5), "Tapping the bubble did not show its time")
        XCTAssertTrue(line.label.contains(":"), "The time line has no time: \(line.label)")
        XCTAssertTrue(line.label.hasPrefix("Today") || line.label.hasPrefix("Yesterday") || line.label.contains(","), "The time line has no day: \(line.label)")
        XCTAssertFalse(line.label.localizedCaseInsensitiveContains("squad"), "Copy must not say squad: \(line.label)")
        let after = bubble(Seed.question, in: app).frame
        XCTAssertEqual(after.minX, before.minX, accuracy: 1, "Revealing the time moved the bubble sideways: \(before) -> \(after)")
        XCTAssertEqual(after.width, before.width, accuracy: 1, "Revealing the time resized the bubble: \(before) -> \(after)")
        XCTAssertGreaterThanOrEqual(line.frame.minY, after.maxY - 1, "The time line overlaps its bubble: line \(line.frame), bubble \(after)")

        tapBubble(bubble(Seed.question, in: app), in: app)
        XCTAssertTrue(line.waitForNonExistence(timeout: 5), "Tapping the same bubble again did not hide the time")
    }

    func testTappingAnotherBubbleMovesTheTime() {
        let app = launch("chatPolish")
        let first = bubble(Seed.question, in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        tapBubble(first, in: app)
        XCTAssertTrue(timestamp(Seed.question, in: app).waitForExistence(timeout: 5))

        let second = bubble(Seed.alexSecond, in: app)
        XCTAssertTrue(second.waitForExistence(timeout: 5), "The second seeded bubble was not on screen")
        tapBubble(second, in: app)
        XCTAssertTrue(timestamp(Seed.alexSecond, in: app).waitForExistence(timeout: 5), "The time did not move to the tapped bubble")
        XCTAssertTrue(timestamp(Seed.question, in: app).waitForNonExistence(timeout: 5), "The first bubble kept its time")
    }

    func testYourOwnBubbleSaysHowItWent() {
        let app = launch("chatPolish")
        let mine = bubble(Seed.mineFirst, in: app)
        XCTAssertTrue(mine.waitForExistence(timeout: 15), "Your seeded bubble was not on screen")
        tapBubble(mine, in: app)
        let line = timestamp(Seed.mineFirst, in: app)
        XCTAssertTrue(line.waitForExistence(timeout: 5), "Tapping your bubble did not show its time")
        XCTAssertTrue(line.label.hasSuffix("Sent") || line.label.hasSuffix("Sending…") || line.label.hasSuffix("Not delivered"), "Yours should end with how it went: \(line.label)")
    }

    func testTheTimeLineDoesNotTouchReactionChipsOrTheReactButton() {
        let app = launch("invite")
        let target = bubble("seed-1", in: app)
        XCTAssertTrue(target.waitForExistence(timeout: 15), "Riley's bubble was not on screen")
        tapBubble(target, in: app)
        XCTAssertTrue(timestamp("seed-1", in: app).waitForExistence(timeout: 5))
        let react = app.buttons["React"]
        XCTAssertTrue(react.waitForExistence(timeout: 5), "The tap still selects the message, so React shows")
        react.tap()
        let thumbs = app.buttons["Thumbs up"]
        XCTAssertTrue(thumbs.waitForExistence(timeout: 5))
        thumbs.tap()
        let chips = element("chat.reactions.seed-1", in: app)
        XCTAssertTrue(chips.waitForExistence(timeout: 5), "The chips did not appear")
        let seedBubble = bubble("seed-1", in: app)
        XCTAssertLessThanOrEqual(abs(chips.frame.minX - seedBubble.frame.minX), 2, "Chips should still line up with the bubble: chips \(chips.frame), bubble \(seedBubble.frame)")
        XCTAssertGreaterThanOrEqual(chips.frame.minY, seedBubble.frame.maxY - 1, "The chips overlap the bubble")
    }

    // MARK: Composer growth

    func testTheComposerGrowsWithTheDraftAndSendStaysAtTheBottom() {
        let app = launch("invite")
        let send = app.buttons["send-message"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        let emptyHeight = messageField(in: app).frame.height
        composerField(app).tap()
        composerField(app).typeText("one\ntwo\nthree\nfour")
        let grownField = composerField(app).frame
        let grown = grownField.height
        XCTAssertGreaterThan(grown, emptyHeight + 20, "Four lines did not grow the composer: \(emptyHeight) -> \(grown)")
        XCTAssertLessThanOrEqual(abs(send.frame.maxY - grownField.maxY), 14, "Send should sit at the bottom as the field grows: send \(send.frame), field \(grownField)")
        XCTAssertTrue(send.isHittable, "Send was pushed out of reach")

        composerField(app).typeText("\nfive\nsix\nseven\neight")
        let capped = composerField(app).frame.height
        XCTAssertLessThan(capped, app.windows.firstMatch.frame.height * 0.35, "A long draft grew the composer past a third of the screen: \(capped)")
        XCTAssertTrue(send.isHittable, "Send was pushed out of reach by a long draft")
    }

    func testSendingAMultiLineDraftShrinksTheComposerBack() {
        let app = launch("invite")
        let emptyHeight = messageField(in: app).frame.height
        composerField(app).tap()
        composerField(app).typeText("first line\nsecond line")
        XCTAssertGreaterThan(composerField(app).frame.height, emptyHeight + 10, "Two lines did not grow the composer")
        app.buttons["send-message"].tap()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, abs(composerField(app).frame.height - emptyHeight) > 2 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertEqual(composerField(app).frame.height, emptyHeight, accuracy: 2, "The composer stayed tall after sending")
    }

    func testTheComposerStaysCompactAtLargeText() {
        let app = launch("invite", largeText: true)
        let list = app.scrollViews["message-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let emptyHeight = messageField(in: app).frame.height
        // Tap first and wait for the keyboard, so the list heights compared below are
        // both measured with the keyboard up. Measuring the empty list before the tap
        // compared a keyboard-down list (578 pt) with a keyboard-up one (305 pt), and
        // the keyboard alone accounted for the drop.
        composerField(app).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Tapping the composer did not bring up the keyboard")
        let listBefore = list.frame.height
        composerField(app).typeText("one\ntwo\nthree\nfour\nfive")
        let compact = composerField(app).frame.height
        XCTAssertLessThan(compact, emptyHeight * 3.2, "At large text the composer should cap near two lines: \(emptyHeight) -> \(compact)")
        XCTAssertGreaterThan(list.frame.height, listBefore * 0.6, "A long draft squeezed the chat list at large text: \(listBefore) -> \(list.frame.height)")
        XCTAssertTrue(app.buttons["send-message"].isHittable, "Send was pushed out of reach at large text")
    }
}
