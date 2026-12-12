import XCTest
@testable import SquadSync

/// In-chat search and the shared photos gallery: the pure rules. Foundation
/// only, so these also run in the Linux harness.
final class ChatSearchTests: XCTestCase {
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let jordan = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    private let me = UUID(uuidString: "00000000-0000-0000-0000-0000000000C3")!
    private let squad = UUID(uuidString: "00000000-0000-0000-0000-00000000AB10")!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func name(_ id: UUID) -> String {
        switch id {
        case alex: "Alex"
        case jordan: "Jordan"
        case me: "You"
        default: "Player"
        }
    }

    private func entry(_ n: Int, _ sender: UUID, _ body: String, minutes: Double, kind: MessageKind = .text, photos: Int = 0, unsent: Bool = false, delivery: Delivery = .sent) -> ChatEntry {
        let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012X", 0x500 + n))!
        let attachments = (0..<photos).map { ChatAttachment(path: "g/\(n)/\($0).jpg", width: 100, height: 100, bytes: 1) }
        return ChatEntry(
            id: id, senderId: sender, body: body, sentAt: base.addingTimeInterval(minutes * 60), delivery: delivery,
            kind: kind, attachments: attachments, deletedAt: unsent ? base : nil
        )
    }

    private func ids(_ results: [ChatSearchResult]) -> [UUID] { results.map(\.id) }

    private var thread: [ChatEntry] {
        [
            entry(1, alex, "Who's on tonight?", minutes: 0),
            entry(2, jordan, "I can do 9 after dinner", minutes: 1),
            entry(3, me, "Count me in", minutes: 2),
            entry(4, alex, "Lobby is up, bring snacks", minutes: 3)
        ]
    }

    // MARK: Search

    func testBlankQueryFindsNothing() {
        XCTAssertTrue(ChatSearch.results(entries: thread, query: "", name: name).isEmpty)
        XCTAssertTrue(ChatSearch.results(entries: thread, query: "   \n ", name: name).isEmpty)
    }

    func testMatchesBodyIgnoringCaseAndSurroundingSpaces() {
        let found = ChatSearch.results(entries: thread, query: "  TONIGHT ", name: name)
        XCTAssertEqual(ids(found), [thread[0].id])
        XCTAssertEqual(found[0].snippet.text, "Who's on tonight?")
        XCTAssertEqual(found[0].snippet.highlights, [9..<16])
    }

    func testMatchesTheSenderNameAndHighlightsIt() {
        let found = ChatSearch.results(entries: thread, query: "jord", name: name)
        XCTAssertEqual(ids(found), [thread[1].id])
        XCTAssertEqual(found[0].senderHighlights, [0..<4])
        XCTAssertTrue(found[0].snippet.highlights.isEmpty)
    }

    func testNewestFirst() {
        let found = ChatSearch.results(entries: thread, query: "alex", name: name)
        XCTAssertEqual(ids(found), [thread[3].id, thread[0].id])
    }

    func testEveryWordMustMatchBodyOrName() {
        // "alex" is the sender, "snacks" is in the body: only the later message has both.
        let found = ChatSearch.results(entries: thread, query: "snacks alex", name: name)
        XCTAssertEqual(ids(found), [thread[3].id])
        XCTAssertTrue(ChatSearch.results(entries: thread, query: "snacks jordan", name: name).isEmpty)
    }

    func testIgnoresAccentsAndCase() {
        let list = [entry(1, alex, "Caf\u{00E9} at nine", minutes: 0)]
        XCTAssertEqual(ChatSearch.results(entries: list, query: "CAFE", name: name).count, 1)
        XCTAssertEqual(ChatSearch.results(entries: list, query: "caf\u{00E9}", name: name).count, 1)
    }

    func testUnsentMessagesAreNotSearchable() {
        let list = [entry(1, alex, "secret plan", minutes: 0, unsent: true), entry(2, jordan, "another plan", minutes: 1)]
        let found = ChatSearch.results(entries: list, query: "plan", name: name)
        XCTAssertEqual(ids(found), [list[1].id])
        // Not by the sender's name either.
        XCTAssertTrue(ChatSearch.results(entries: [list[0]], query: "alex", name: name).isEmpty)
    }

    func testBumpCardsAreSkippedSoTheOriginalIsNotListedTwice() {
        let original = entry(1, alex, "Who's on tonight?", minutes: 0)
        var bump = entry(2, jordan, ChatBump.body(original: "Who's on tonight?"), minutes: 1, kind: .bump)
        bump.bumpOfId = original.id
        let found = ChatSearch.results(entries: [original, bump], query: "tonight", name: name)
        XCTAssertEqual(ids(found), [original.id])
    }

    func testPhotosMatchTheirCaptionAndTheWordPhoto() {
        let captioned = entry(1, alex, "Lobby's up, look at this loadout", minutes: 0, kind: .photo, photos: 1)
        let plain = entry(2, jordan, ChatPhotoCopy.placeholderBody, minutes: 1, kind: .photo, photos: 3)
        let list = [captioned, plain]
        XCTAssertEqual(ids(ChatSearch.results(entries: list, query: "loadout", name: name)), [captioned.id])
        let photos = ChatSearch.results(entries: list, query: "photo", name: name)
        XCTAssertEqual(ids(photos), [plain.id, captioned.id])
        XCTAssertEqual(photos[0].snippet.text, "3 photos")
        XCTAssertTrue(photos[0].isPhoto)
        // The placeholder body's emoji text is never searched.
        XCTAssertTrue(ChatSearch.results(entries: [plain], query: "\u{1F4F7}", name: name).isEmpty)
    }

    func testLineBreaksBecomeSpacesAndKeepOffsets() {
        let list = [entry(1, alex, "first line\nsecond line", minutes: 0)]
        let found = ChatSearch.results(entries: list, query: "second", name: name)
        XCTAssertEqual(found[0].snippet.text, "first line second line")
        XCTAssertEqual(found[0].snippet.highlights, [11..<17])
    }

    func testEveryOccurrenceIsHighlightedAndRangesMerge() {
        let list = [entry(1, alex, "gg gg ggg", minutes: 0)]
        let found = ChatSearch.results(entries: list, query: "gg g", name: name)
        // "gg" and "g" both match; overlapping ranges are joined.
        XCTAssertEqual(found[0].snippet.highlights, [0..<2, 3..<5, 6..<9])
        XCTAssertEqual(ChatSearch.merged([5..<8, 0..<2, 2..<4, 7..<9]), [0..<4, 5..<9])
    }

    func testLongMessageIsCutAroundTheFirstMatch() {
        let filler = String(repeating: "word ", count: 40)
        let body = filler + "needle" + String(repeating: " tail", count: 40)
        let list = [entry(1, alex, body, minutes: 0)]
        let snippet = ChatSearch.results(entries: list, query: "needle", name: name)[0].snippet
        XCTAssertLessThanOrEqual(snippet.text.count, ChatSearch.snippetLimit + 2)
        XCTAssertTrue(snippet.text.hasPrefix("\u{2026}"))
        XCTAssertTrue(snippet.text.hasSuffix("\u{2026}"))
        XCTAssertEqual(snippet.highlights.count, 1)
        let characters = Array(snippet.text)
        let range = snippet.highlights[0]
        XCTAssertEqual(String(characters[range]), "needle")
    }

    func testMatchNearTheStartIsCutOnlyAtTheEnd() {
        let body = "needle " + String(repeating: "x", count: 200)
        let snippet = ChatSearch.results(entries: [entry(1, alex, body, minutes: 0)], query: "needle", name: name)[0].snippet
        XCTAssertFalse(snippet.text.hasPrefix("\u{2026}"))
        XCTAssertTrue(snippet.text.hasSuffix("\u{2026}"))
        XCTAssertEqual(snippet.highlights, [0..<6])
    }

    func testTermsDropRepeatsAndSpaces() {
        XCTAssertEqual(ChatSearch.terms("  gg   GG  nine "), ["gg", "nine"])
        XCTAssertEqual(ChatSearch.terms(""), [])
    }

    func testCountAndEmptyCopyHaveNoSquadWord() {
        XCTAssertEqual(ChatSearchCopy.matchCount(1), "1 match")
        XCTAssertEqual(ChatSearchCopy.matchCount(12), "12 matches")
        XCTAssertEqual(ChatSearchCopy.noMatchesTitle("  zzz "), "No matches for \u{201C}zzz\u{201D}")
        XCTAssertEqual(ChatSearchCopy.photoCount(1), "1 photo")
        let all = [
            ChatSearchCopy.sheetTitle, ChatSearchCopy.searchTab, ChatSearchCopy.photosTab, ChatSearchCopy.close,
            ChatSearchCopy.fieldPlaceholder, ChatSearchCopy.clear, ChatSearchCopy.idleTitle, ChatSearchCopy.idleDetail,
            ChatSearchCopy.resultHint, ChatSearchCopy.photosEmptyTitle, ChatSearchCopy.photosEmptyDetail,
            ChatSearchCopy.photoHint, ChatSearchCopy.menuSearch, ChatSearchCopy.menuPhotos, ChatSearchCopy.searchHint,
            ChatSearchCopy.noMatchesTitle("x"), ChatSearchCopy.noMatchesDetail, ChatSearchCopy.matchCount(3),
            ChatSearchCopy.photoCount(4)
        ]
        for text in all { XCTAssertNil(CopyCheck.offending(text), text) }
    }

    // MARK: Time

    private var clock: ChatClock {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return ChatClock(calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    func testTimeLabelIsTheTimeTodayAndTheDayBeforeThat() {
        let now = base.addingTimeInterval(3 * 3600)
        let today = ChatSearch.timeLabel(base, now: now, clock: clock)
        XCTAssertFalse(today.contains(","), today)
        XCTAssertTrue(today.contains(":"), today)
        let yesterday = ChatSearch.timeLabel(base.addingTimeInterval(-86_400), now: now, clock: clock)
        XCTAssertTrue(yesterday.hasPrefix("Yesterday, "), yesterday)
    }

    // MARK: Gallery

    private var photoThread: [ChatEntry] {
        [
            entry(1, alex, "old text", minutes: 0),
            entry(2, alex, "Lobby's up, look at this loadout", minutes: 10, kind: .photo, photos: 1),
            entry(3, jordan, ChatPhotoCopy.placeholderBody, minutes: 20, kind: .photo, photos: 3),
            entry(4, me, "gone", minutes: 30, kind: .photo, photos: 2, unsent: true),
            entry(5, me, "stuck", minutes: 40, kind: .photo, photos: 1, delivery: .failed),
            entry(6, me, "just sending", minutes: 50, kind: .photo, photos: 1, delivery: .sending)
        ]
    }

    func testGalleryListsPhotosNewestFirstAndSkipsUnsentAndFailed() {
        let items = ChatMediaGallery.items(entries: photoThread, name: name)
        XCTAssertEqual(items.map(\.path), ["g/6/0.jpg", "g/3/0.jpg", "g/3/1.jpg", "g/3/2.jpg", "g/2/0.jpg"])
        XCTAssertEqual(items[1].sender, "Jordan")
        XCTAssertNil(items[1].caption)
        XCTAssertEqual(items[4].caption, "Lobby's up, look at this loadout")
        XCTAssertEqual(items[2].index, 1)
        XCTAssertEqual(items[2].messagePaths, ["g/3/0.jpg", "g/3/1.jpg", "g/3/2.jpg"])
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
    }

    func testGalleryIsEmptyWithoutPhotos() {
        XCTAssertTrue(ChatMediaGallery.items(entries: thread, name: name).isEmpty)
        XCTAssertTrue(ChatMediaGallery.sections([], now: base, clock: clock).isEmpty)
    }

    func testViewerOpensOnTheTappedPhotoOfItsMessage() {
        let items = ChatMediaGallery.items(entries: photoThread, name: name)
        let target = ChatMediaGallery.viewerTarget(for: items[2])
        XCTAssertEqual(target.messageId, items[2].messageId)
        XCTAssertEqual(target.index, 1)
        XCTAssertEqual(target.paths.count, 3)
    }

    func testSectionsGroupByMonthNewestFirst() {
        let now = base
        let thisMonth = entry(1, alex, "a", minutes: 0, kind: .photo, photos: 1)
        let lastMonth = entry(2, alex, "b", minutes: -(40 * 24 * 60), kind: .photo, photos: 2)
        let lastYear = entry(3, jordan, "c", minutes: -(400 * 24 * 60), kind: .photo, photos: 1)
        let items = ChatMediaGallery.items(entries: [lastYear, thisMonth, lastMonth], name: name)
        let sections = ChatMediaGallery.sections(items, now: now, clock: clock)
        XCTAssertEqual(sections.count, 3)
        XCTAssertEqual(sections[0].title, "This month")
        XCTAssertEqual(sections[0].items.count, 1)
        XCTAssertEqual(sections[1].items.count, 2)
        // Another year spells the year out; the base date is mid-January.
        XCTAssertEqual(sections[1].title, "December 2026")
        XCTAssertEqual(sections[2].title, "December 2025")
        XCTAssertEqual(Set(sections.map(\.id)).count, 3)
    }

    func testCreditAndSpokenLinesNameTheSenderCaptionAndPosition() {
        let items = ChatMediaGallery.items(entries: photoThread, name: name)
        let now = base.addingTimeInterval(3600)
        let credit = ChatMediaGallery.credit(items[4], now: now, clock: clock)
        XCTAssertTrue(credit.hasPrefix("Alex, "), credit)
        let spoken = ChatMediaGallery.spoken(items[2], now: now, clock: clock)
        XCTAssertTrue(spoken.hasPrefix("Photo 2 of 3 from Jordan, "), spoken)
        XCTAssertFalse(spoken.contains("\u{1F4F7}"))
        XCTAssertTrue(ChatMediaGallery.spoken(items[4], now: now, clock: clock).hasSuffix(", Lobby's up, look at this loadout"))
        XCTAssertTrue(ChatMediaGallery.spoken(items[0], now: now, clock: clock).hasPrefix("Photo from You, "))
    }
}
