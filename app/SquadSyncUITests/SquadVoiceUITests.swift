import XCTest

/// Mock voice bar: join from the Members panel pill (the header has no voice
/// control), mute and speaker flip, leave removes the bar. Large text keeps
/// the bar compact and the chat usable.
final class SquadVoiceUITests: XCTestCase {
    func testJoiningVoiceMountsTheBarAndLeaveRemovesIt() {
        let app = launchChat("invite")
        XCTAssertFalse(element("voice-bar", in: app).waitForExistence(timeout: 2), "Idle chat showed a voice bar")
        joinMockVoice(in: app)

        let bar = element("voice-bar", in: app)
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "Joining voice did not mount the bar")
        let mute = app.buttons["voice-bar-mute"]
        let speaker = app.buttons["voice-bar-speaker"]
        let leave = app.buttons["voice-bar-leave"]
        XCTAssertTrue(mute.waitForExistence(timeout: 3))
        XCTAssertTrue(speaker.exists)
        XCTAssertTrue(leave.exists)
        XCTAssertEqual(mute.label, "Mute your mic")
        XCTAssertTrue(speaker.label.contains("Speaker"), speaker.label)

        mute.tap()
        XCTAssertTrue(waitForLabel(mute, "Unmute your mic"), "Mute did not flip: \(mute.label)")
        mute.tap()
        XCTAssertTrue(waitForLabel(mute, "Mute your mic"), "Unmute did not flip back: \(mute.label)")

        speaker.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { speaker.label.contains("Earpiece") }, "Speaker did not flip: \(speaker.label)")
        speaker.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { speaker.label.contains("Speaker") }, "Earpiece did not flip back: \(speaker.label)")

        leave.tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5), "Leaving voice left the bar on screen")
        XCTAssertTrue(app.scrollViews["message-list"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["Message"].exists || app.textViews["Message"].exists, "Composer missing after leave")
    }

    func testVoiceBarStaysCompactAtLargeTextAndChatStaysUsable() {
        let app = launchChat("invite", largeText: true)
        joinMockVoice(in: app)

        let bar = element("voice-bar", in: app)
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "Voice bar missing at large text")
        XCTAssertLessThanOrEqual(bar.frame.height, 64, "Voice bar grew too tall at AX5: \(bar.frame)")

        let mute = app.buttons["voice-bar-mute"]
        let speaker = app.buttons["voice-bar-speaker"]
        let leave = app.buttons["voice-bar-leave"]
        XCTAssertTrue(mute.waitForExistence(timeout: 3) && mute.isHittable, "Mute was not hittable at AX5")
        XCTAssertTrue(speaker.isHittable, "Speaker was not hittable at AX5")
        XCTAssertTrue(leave.isHittable, "Leave was not hittable at AX5")
        XCTAssertGreaterThanOrEqual(mute.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(speaker.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(leave.frame.height, 43.5)

        let list = app.scrollViews["message-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5), "Message list missing under the voice bar")
        XCTAssertTrue(list.isHittable, "Message list was not usable at AX5 with the voice bar")
        let composer = app.textFields["Message"].exists ? app.textFields["Message"] : app.textViews["Message"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "Composer missing at AX5 with the voice bar")
        XCTAssertTrue(composer.isHittable, "Composer was not usable at AX5 with the voice bar")
        XCTAssertGreaterThan(list.frame.height, 44, "Voice bar squeezed the chat list: \(list.frame)")
        XCTAssertLessThanOrEqual(bar.frame.maxY, list.frame.minY + 2, "Voice bar overlapped the chat list")
    }

    private func launchChat(_ scenario: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-backend", "mock", "-scenario", scenario] + (largeText ? ["-uitest-largeText"] : [])
        app.launch()
        return app
    }

    /// The chat-first header has no voice pill; joining is the Members panel control.
    private func joinMockVoice(in app: XCUIApplication) {
        let members = app.buttons["members"]
        XCTAssertTrue(members.waitForExistence(timeout: 15), "Members was missing")
        members.tap()
        let pill = app.buttons["voice-room-pill"]
        reveal(pill, in: app)
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "Voice pill was not in the Members panel")
        pill.tap()
        XCTAssertTrue(app.scrollViews["message-list"].waitForExistence(timeout: 5))
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        var swipes = 0
        while !element.isHittable, swipes < 8 {
            app.swipeUp()
            swipes += 1
        }
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String) -> Bool {
        waitUntil(timeout: 3) { element.label == label }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }
}
