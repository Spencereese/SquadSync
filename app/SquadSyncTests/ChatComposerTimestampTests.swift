import XCTest
@testable import SquadSync

// Tap-a-bubble time line and the growing composer's limits. Foundation only, so
// these also run in the Linux harness.

final class ChatBubbleTimestampTests: XCTestCase {
    private var clock: ChatClock {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return ChatClock(calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    /// Nov 21, 2026 23:21 UTC.
    private let sent = Date(timeIntervalSince1970: 1_795_303_260)
    private let id = UUID(uuidString: "00000000-0000-0000-0000-000000000321")!

    func testSomeoneElsesMessageShowsOnlyWhenItWasSent() {
        let label = ChatBubbleTimestamp.label(sentAt: sent, delivery: .sent, mine: false, now: sent.addingTimeInterval(60), clock: clock)
        XCTAssertEqual(label, "Today, 11:21 PM")
    }

    func testYourMessageAddsHowItWent() {
        let now = sent.addingTimeInterval(60)
        XCTAssertEqual(ChatBubbleTimestamp.label(sentAt: sent, delivery: .sent, mine: true, now: now, clock: clock), "Today, 11:21 PM · Sent")
        XCTAssertEqual(ChatBubbleTimestamp.label(sentAt: sent, delivery: .sending, mine: true, now: now, clock: clock), "Today, 11:21 PM · Sending…")
        XCTAssertEqual(ChatBubbleTimestamp.label(sentAt: sent, delivery: .failed, mine: true, now: now, clock: clock), "Today, 11:21 PM · Not delivered")
    }

    func testOlderMessagesNameTheirDay() {
        let nextDay = sent.addingTimeInterval(24 * 3600)
        XCTAssertEqual(ChatBubbleTimestamp.label(sentAt: sent, delivery: .sent, mine: false, now: nextDay, clock: clock), "Yesterday, 11:21 PM")
        let longAgo = sent.addingTimeInterval(20 * 24 * 3600)
        XCTAssertEqual(ChatBubbleTimestamp.label(sentAt: sent, delivery: .sent, mine: false, now: longAgo, clock: clock), "Nov 21, 11:21 PM")
    }

    func testVoiceOverHearsACommaNotADot() {
        XCTAssertEqual(ChatBubbleTimestamp.spoken("Today, 11:21 PM · Sent"), "Today, 11:21 PM, Sent")
        XCTAssertEqual(ChatBubbleTimestamp.spoken("Today, 11:21 PM"), "Today, 11:21 PM")
    }

    func testTappingTheSameBubbleHidesAndAnotherMovesIt() {
        let other = UUID(uuidString: "00000000-0000-0000-0000-000000000322")!
        XCTAssertEqual(ChatBubbleTimestamp.toggled(current: nil, tapped: id), id)
        XCTAssertNil(ChatBubbleTimestamp.toggled(current: id, tapped: id))
        XCTAssertEqual(ChatBubbleTimestamp.toggled(current: id, tapped: other), other)
    }

    func testOnlyPlainTextMessagesReveal() {
        XCTAssertTrue(ChatBubbleTimestamp.isRevealable(kind: .text, unsent: false))
        XCTAssertFalse(ChatBubbleTimestamp.isRevealable(kind: .text, unsent: true), "An unsent placeholder has nothing to show")
        XCTAssertFalse(ChatBubbleTimestamp.isRevealable(kind: .photo, unsent: false), "A photo tap opens the viewer")
        XCTAssertFalse(ChatBubbleTimestamp.isRevealable(kind: .bump, unsent: false), "A bump is a card")
    }

    func testTheIdentifierIsOwnedByTheMessageAndNotABubbleLookup() {
        XCTAssertEqual(ChatBubbleTimestamp.identifier(for: id), "chat.bubble.timestamp.\(id.uuidString)")
        XCTAssertEqual(ChatBubbleTimestamp.identifier(for: ChatSeed.messageId), "chat.bubble.timestamp.seed-1")
        // The bubble lookups match "chat.bubble.<token>." for one message; a timestamp
        // never starts with a message's token, so it can't be mistaken for its bubble.
        let bubble = ChatSeed.bubbleIdentifier(for: id, startsGroup: true)
        XCTAssertFalse(ChatBubbleTimestamp.identifier(for: id).hasPrefix("chat.bubble.\(id.uuidString)."))
        XCTAssertNotEqual(bubble, ChatBubbleTimestamp.identifier(for: id))
    }

    func testTheWordsNeverSaySquad() {
        let now = sent.addingTimeInterval(60)
        for delivery in [Delivery.sending, .sent, .failed] {
            for mine in [true, false] {
                let label = ChatBubbleTimestamp.label(sentAt: sent, delivery: delivery, mine: mine, now: now, clock: clock)
                XCTAssertNil(CopyCheck.offending(label), label)
            }
        }
    }
}

final class ChatComposerGrowthTests: XCTestCase {
    func testStandardSizesGrowToFiveLinesAndAccessibilitySizesStayCompact() {
        XCTAssertEqual(ChatComposerGrowth.maxLines(accessibilitySize: false), 5)
        XCTAssertEqual(ChatComposerGrowth.maxLines(accessibilitySize: true), 2)
    }

    func testTheCapFitsExactlyTheLinesPlusChromeAndNeverShrinksBelowOneButtonRow() {
        XCTAssertEqual(ChatComposerGrowth.heightCap(lineHeight: 22, accessibilitySize: false), 22 * 5 + 24)
        XCTAssertEqual(ChatComposerGrowth.heightCap(lineHeight: 22, accessibilitySize: true), 22 * 2 + 24)
        XCTAssertGreaterThanOrEqual(ChatComposerGrowth.heightCap(lineHeight: 22, accessibilitySize: true), ChatComposerGrowth.minimumRowHeight)
        XCTAssertEqual(ChatComposerGrowth.minimumRowHeight, 44, "Matches the + and photo buttons beside the field")
    }

    func testAnEmptyOrBlankDraftStillCannotSendAndAMultiLineDraftCan() {
        XCTAssertFalse(ChatComposer.canSend(draft: "\n\n", photos: 0, preparing: false))
        XCTAssertTrue(ChatComposer.canSend(draft: "one\ntwo\nthree", photos: 0, preparing: false))
    }
}
