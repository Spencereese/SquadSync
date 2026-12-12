import XCTest

/// In-chat search and the shared photos gallery, on the mock server (simulator
/// only, no live backend). The seeded "chatPolish" thread has 22 messages; its
/// `-mock-photo-seed` adds Alex's captioned photo and Jordan's three.
final class ChatSearchUITests: XCTestCase {
    private enum Seed {
        static func uuid(_ suffix: Int) -> String {
            "00000000-0000-0000-0000-" + String(format: "%012X", 0x300 + suffix)
        }
        static let oldest = uuid(0)
        static let question = uuid(0x21)
        static let firstUnread = uuid(0x25)
        static let reply = uuid(0x26)
        static let captionedPhoto = uuid(0x50)
        static let albumPhoto = uuid(0x51)
        static let caption = "Lobby's up, look at this loadout"
    }

    private func launchChat(largeText: Bool = false, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-backend", "mock", "-scenario", "chatPolish"] + (largeText ? ["-uitest-largeText"] : []) + extra
        app.launchEnvironment["SQ_HANG_ABORT_SECONDS"] = "90"
        app.launch()
        return app
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return true
    }

    private func bubble(_ messageUUID: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat.bubble.\(messageUUID).")).firstMatch
    }

    /// Opens a tab from the composer's + menu (every size, including AX5).
    private func openFromMenu(_ item: String, fallback: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let plus = app.buttons["composer-plus"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15), "The composer's + menu was missing", file: file, line: line)
        plus.tap()
        let entry = app.buttons[item]
        if entry.waitForExistence(timeout: 3) {
            entry.tap()
            return
        }
        let other = app.collectionViews.buttons[fallback]
        XCTAssertTrue(other.waitForExistence(timeout: 3), "\(fallback) was not in the + menu", file: file, line: line)
        other.tap()
    }

    private func result(_ messageUUID: String, in app: XCUIApplication) -> XCUIElement {
        element("chat-search-result-\(messageUUID.lowercased())", in: app)
    }

    // MARK: Search

    func testSearchOpensEmptyAndSaysWhatItDoes() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15), "The seeded thread didn't load")
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "The search field didn't open")
        XCTAssertTrue(element("chat-search-idle", in: app).waitForExistence(timeout: 5), "No prompt before typing")
        XCTAssertFalse(element("chat-search-count", in: app).exists)
        XCTAssertFalse(app.buttons["chat-search-clear"].exists, "Clear showed on an empty field")
    }

    func testSearchByWordShowsCountSenderTimeAndSnippet() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15))
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("  WHO'S on  ")
        let row = result(Seed.question, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "No result for the question")
        XCTAssertTrue(row.label.hasPrefix("Alex, "), row.label)
        XCTAssertTrue(row.label.hasSuffix("Who's on tonight?"), row.label)
        XCTAssertEqual(element("chat-search-count", in: app).label, "1 match")
        XCTAssertGreaterThanOrEqual(row.frame.height, 44 - 0.5, "The result is too short to hit: \(row.frame)")
    }

    func testSearchBySenderNameFindsTheirMessages() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15))
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("jordan")
        let row = result(Seed.firstUnread, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Jordan's Lobby's up was not found by his name")
        XCTAssertTrue(row.label.hasPrefix("Jordan, "), row.label)
        XCTAssertFalse(result(Seed.question, in: app).exists, "Alex's message matched Jordan")
    }

    func testNoMatchesSaysSoAndClearGoesBack() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15))
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("zzqqxx")
        let empty = element("chat-search-empty", in: app)
        XCTAssertTrue(empty.waitForExistence(timeout: 5), "No empty state for a search with no matches")
        XCTAssertTrue(empty.label.hasPrefix("No matches for \u{201C}zzqqxx\u{201D}"), empty.label)
        XCTAssertFalse(element("chat-search-count", in: app).exists)
        let clear = app.buttons["chat-search-clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        XCTAssertTrue(element("chat-search-idle", in: app).waitForExistence(timeout: 5), "Clear didn't go back to the prompt")
        XCTAssertFalse(empty.exists)
    }

    func testTappingAResultClosesSearchAndJumpsToAndHighlightsTheMessage() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15))
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // The oldest message in the thread, a screen or more above the latest one.
        field.typeText("warm-up 1 ")
        let row = result(Seed.oldest, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Warm-up 1 was not found")
        row.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "Search stayed open after a tap")
        let list = app.scrollViews["message-list"]
        let target = bubble(Seed.oldest, in: app)
        XCTAssertTrue(waitUntil(timeout: 15) {
            target.exists && target.frame.intersects(list.frame) && (target.value as? String) == "Highlighted"
        }, "The chat didn't scroll to and outline the message: \(target.exists ? "\(target.frame) value=\(target.value ?? "nil")" : "not loaded")")
    }

    func testSearchStaysReachableAtLargeTextFromThePlusMenuAndKeepsTheHeaderOneRow() {
        let app = launchChat(largeText: true)
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 20))
        let title = element("squad-title", in: app)
        let members = app.buttons["members"]
        XCTAssertTrue(members.waitForExistence(timeout: 5))
        XCTAssertLessThan(abs(members.frame.midY - title.frame.midY), title.frame.height, "Members dropped to a second row, members \(members.frame) title \(title.frame)")
        XCTAssertFalse(app.buttons["chat-search-open"].exists, "The header grew a button at large text")
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Search didn't open from the + menu at large text")
        field.typeText("tonight")
        let row = result(Seed.question, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.isHittable, "The result is covered at large text")
        let width = app.windows.firstMatch.frame.width
        XCTAssertLessThanOrEqual(row.frame.maxX, width + 1, "The result runs off screen at large text: \(row.frame)")
        let close = app.buttons["chat-tools-close"]
        XCTAssertTrue(close.isHittable, "Done is not reachable at large text")
        close.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    }

    func testHeaderStaysUnclutteredAtDefaultSizeAndSearchOpensFromThePlusMenu() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15))
        let members = app.buttons["members"]
        let title = element("squad-title", in: app)
        XCTAssertTrue(members.waitForExistence(timeout: 5))
        XCTAssertTrue(members.isHittable, "Members was not hittable")
        XCTAssertLessThan(abs(members.frame.midY - title.frame.midY), title.frame.height, "Members dropped below the name")
        XCTAssertFalse(app.buttons["chat-search-open"].exists, "The header grew a search button")
        // The header is just the name and Members. Same filter as
        // testHeaderShowsOnlyTheGroupNameAndMembers: buttons from the title's row down
        // to the pinned Game on, which sits above the chat, so a message bubble that
        // scrolled up behind the header (still in the tree, inside the list) is not
        // counted. Only hittable buttons count.
        let card = element("game-on-card", in: app)
        let pinned = card.exists ? card : app.buttons["game-on-button"]
        XCTAssertTrue(pinned.waitForExistence(timeout: 5), "Nothing pinned above the chat")
        let headerButtons = app.buttons.allElementsBoundByIndex.filter {
            $0.exists && $0.frame.height > 0 && $0.isHittable
                && $0.frame.maxY > title.frame.minY && $0.frame.maxY <= pinned.frame.minY
        }
        XCTAssertEqual(Set(headerButtons.map(\.identifier)).subtracting(["squad-title"]), ["members"], "Unexpected buttons above the pinned Game on: \(headerButtons.map(\.identifier))")
        openFromMenu("composer-search", fallback: "Search messages", in: app)
        let field = app.textFields["chat-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Search didn't open from the + menu")
        field.typeText("tonight")
        XCTAssertTrue(result(Seed.question, in: app).waitForExistence(timeout: 5), "No result for the question")
        app.buttons["chat-tools-close"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    }

    // MARK: Shared photos

    func testSharedPhotosEmptyStateAndTabSwitch() {
        let app = launchChat()
        XCTAssertTrue(element("message-row-" + Seed.reply, in: app).waitForExistence(timeout: 15))
        openFromMenu("composer-shared-photos", fallback: "Shared photos", in: app)
        XCTAssertTrue(element("chat-gallery-empty", in: app).waitForExistence(timeout: 5), "No empty state without photos")
        XCTAssertTrue(element("chat-gallery-empty", in: app).label.hasPrefix("No photos yet"))
        // The Search tab is one tap away.
        app.buttons["Search"].tap()
        XCTAssertTrue(app.textFields["chat-search-field"].waitForExistence(timeout: 5), "The Search tab didn't open")
        XCTAssertFalse(element("chat-gallery-empty", in: app).exists)
    }

    func testSharedPhotosGridListsPhotosNewestFirstAndOpensTheViewerWithCredit() {
        let app = launchChat(extra: ["-mock-photo-seed"])
        XCTAssertTrue(element("message-row-" + Seed.albumPhoto, in: app).waitForExistence(timeout: 20))
        openFromMenu("composer-shared-photos", fallback: "Shared photos", in: app)
        let count = element("chat-gallery-count", in: app)
        XCTAssertTrue(count.waitForExistence(timeout: 5), "The gallery didn't open")
        XCTAssertEqual(count.label, "4 photos")
        let newest = element("chat-gallery-photo-\(Seed.albumPhoto.lowercased()).0", in: app)
        let third = element("chat-gallery-photo-\(Seed.albumPhoto.lowercased()).2", in: app)
        let older = element("chat-gallery-photo-\(Seed.captionedPhoto.lowercased()).0", in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        // Three columns: the album fills the first row, the older photo starts the next.
        XCTAssertEqual(newest.frame.midY, third.frame.midY, accuracy: 2, "Three photos should share a row")
        XCTAssertGreaterThan(older.frame.midY, newest.frame.midY + 20, "The older photo should be below the newer ones")
        XCTAssertEqual(newest.frame.width, older.frame.width, accuracy: 1)
        XCTAssertLessThan(newest.frame.width, app.windows.firstMatch.frame.width / 2, "Not three columns")
        XCTAssertTrue(older.label.hasPrefix("Photo from Alex, "), older.label)
        XCTAssertTrue(older.label.hasSuffix(Seed.caption), older.label)
        XCTAssertTrue(newest.label.hasPrefix("Photo 1 of 3 from Jordan, "), newest.label)

        // A thumbnail opens once its image has loaded, so tap until the viewer is up.
        let close = app.buttons["photo-viewer-close"]
        XCTAssertTrue(waitUntil(timeout: 20) {
            if close.exists { return true }
            older.tap()
            return close.waitForExistence(timeout: 1.5)
        }, "Tapping a gallery photo didn't open the viewer")
        let credit = element("chat-gallery-credit", in: app)
        XCTAssertTrue(credit.waitForExistence(timeout: 5), "The viewer had no sender and caption")
        XCTAssertTrue(credit.label.hasPrefix("Alex, "), credit.label)
        XCTAssertTrue(credit.label.hasSuffix(Seed.caption), credit.label)
        XCTAssertTrue(close.isHittable, "Close is not reachable")
        close.tap()
        XCTAssertTrue(element("photo-viewer", in: app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(count.waitForExistence(timeout: 5), "Closing the viewer should go back to the gallery")
        XCTAssertTrue(app.state == .runningForeground)
    }

    func testSharedPhotosAtLargeTextStayReachable() {
        let app = launchChat(largeText: true, extra: ["-mock-photo-seed"])
        XCTAssertTrue(element("message-row-" + Seed.albumPhoto, in: app).waitForExistence(timeout: 25))
        openFromMenu("composer-shared-photos", fallback: "Shared photos", in: app)
        XCTAssertTrue(element("chat-gallery-count", in: app).waitForExistence(timeout: 5))
        let older = element("chat-gallery-photo-\(Seed.captionedPhoto.lowercased()).0", in: app)
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        let width = app.windows.firstMatch.frame.width
        XCTAssertGreaterThanOrEqual(older.frame.minX, 0)
        XCTAssertLessThanOrEqual(older.frame.maxX, width + 1, "A photo runs off screen at large text: \(older.frame)")
        let close = app.buttons["chat-tools-close"]
        XCTAssertTrue(close.isHittable, "Done is not reachable at large text")
        close.tap()
        XCTAssertTrue(element("chat-gallery-count", in: app).waitForNonExistence(timeout: 5))
    }
}
