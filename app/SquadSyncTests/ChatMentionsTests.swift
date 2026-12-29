import XCTest
@testable import SquadSync

// @mentions: trailing query detection, member filtering, insertion, span
// parsing, and composing with links. Foundation only, so these also run in
// the Linux harness.

final class ChatMentionsTests: XCTestCase {
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-00000000B011")!
    private let alexP = UUID(uuidString: "00000000-0000-0000-0000-00000000B021")!
    private let jordan = UUID(uuidString: "00000000-0000-0000-0000-00000000B012")!
    private let sam = UUID(uuidString: "00000000-0000-0000-0000-00000000B013")!

    private var members: [ChatMentionPerson] {
        [
            ChatMentionPerson(id: me, displayName: "You"),
            ChatMentionPerson(id: alex, displayName: "Alex"),
            ChatMentionPerson(id: alexP, displayName: "Alex P."),
            ChatMentionPerson(id: jordan, displayName: "Jordan"),
            ChatMentionPerson(id: sam, displayName: "Sam")
        ]
    }

    // MARK: Active query

    func testATrailingAtStartsAnEmptyQuery() {
        XCTAssertEqual(ChatMentions.activeQuery(in: "@")?.text, "")
        XCTAssertEqual(ChatMentions.activeQuery(in: "hey @")?.text, "")
        XCTAssertEqual(ChatMentions.activeQuery(in: "hey @Al")?.text, "Al")
        XCTAssertEqual(ChatMentions.activeQuery(in: "(@Al")?.text, "Al")
        XCTAssertEqual(ChatMentions.activeQuery(in: "\"@Sam")?.text, "Sam")
    }

    func testAnEmailOrUrlDoesNotStartAQuery() {
        XCTAssertNil(ChatMentions.activeQuery(in: "alex@example.com"))
        XCTAssertNil(ChatMentions.activeQuery(in: "mail alex@example.com"))
        XCTAssertNil(ChatMentions.activeQuery(in: "https://bank.com@evil.example"))
        XCTAssertNil(ChatMentions.activeQuery(in: "https://x.com/@alex"))
        XCTAssertNil(ChatMentions.activeQuery(in: "no mention here"))
        XCTAssertNil(ChatMentions.activeQuery(in: ""))
    }

    func testAQueryStopsAtANewlineOrALongToken() {
        XCTAssertNil(ChatMentions.activeQuery(in: "@Alex\n"))
        XCTAssertNil(ChatMentions.activeQuery(in: "hey @Al\nthere"))
        let tooLong = "@" + String(repeating: "a", count: ChatMentions.maxQueryLength + 1)
        XCTAssertNil(ChatMentions.activeQuery(in: tooLong))
        let justRight = "@" + String(repeating: "a", count: ChatMentions.maxQueryLength)
        XCTAssertEqual(ChatMentions.activeQuery(in: justRight)?.text.count, ChatMentions.maxQueryLength)
    }

    func testOnlyTheTrailingAtIsTheActiveQuery() {
        XCTAssertEqual(ChatMentions.activeQuery(in: "@Alex hey @Jo")?.text, "Jo")
        XCTAssertEqual(ChatMentions.activeQuery(in: "@Alex hello")?.text, "Alex hello")
        XCTAssertEqual(ChatMentions.candidates(in: "@Alex hello", members: members, viewerId: me), [])
    }

    // MARK: Candidates

    func testAnEmptyQueryListsEveryoneElseInNameOrder() {
        let names = ChatMentions.candidates(query: "", members: members, viewerId: me).map(\.displayName)
        XCTAssertEqual(names, ["Alex", "Alex P.", "Jordan", "Sam"])
        XCTAssertFalse(names.contains("You"))
    }

    func testFilteringIsCaseInsensitiveOnPrefixAndWordStart() {
        XCTAssertEqual(
            ChatMentions.candidates(query: "al", members: members, viewerId: me).map(\.displayName),
            ["Alex", "Alex P."]
        )
        XCTAssertEqual(
            ChatMentions.candidates(query: "P", members: members, viewerId: me).map(\.displayName),
            ["Alex P."]
        )
        XCTAssertEqual(
            ChatMentions.candidates(query: "JOR", members: members, viewerId: me).map(\.displayName),
            ["Jordan"]
        )
        XCTAssertEqual(ChatMentions.candidates(query: "zz", members: members, viewerId: me), [])
        XCTAssertEqual(
            ChatMentions.candidates(in: "hey @", members: members, viewerId: me).map(\.displayName),
            ["Alex", "Alex P.", "Jordan", "Sam"]
        )
        XCTAssertEqual(ChatMentions.candidates(in: "hey there", members: members, viewerId: me), [])
    }

    func testTheViewerIsNeverACandidate() {
        let ids = ChatMentions.candidates(query: "", members: members, viewerId: me).map(\.id)
        XCTAssertFalse(ids.contains(me))
        XCTAssertEqual(ids.count, 4)
    }

    // MARK: Insertion

    func testInsertionReplacesTheQueryAndKeepsThePrefix() {
        XCTAssertEqual(ChatMentions.insert(displayName: "Alex", into: "@"), "@Alex ")
        XCTAssertEqual(ChatMentions.insert(displayName: "Alex", into: "hey @Al"), "hey @Alex ")
        XCTAssertEqual(ChatMentions.insert(displayName: "Alex P.", into: "hey @Alex"), "hey @Alex P. ")
        XCTAssertEqual(ChatMentions.insert(displayName: "Sam", into: "no at"), "no at")
        XCTAssertEqual(ChatMentions.insert(displayName: "Jordan", into: "(@Jo"), "(@Jordan ")
    }

    // MARK: Spans

    func testLongerNamesWinOverShorterOnes() {
        let both = ChatMentions.spans(in: "hi @Alex P. and @Alex", members: members)
        XCTAssertEqual(both.map(\.displayName), ["Alex P.", "Alex"])
        XCTAssertEqual(both.map(\.text), ["@Alex P.", "@Alex"])
        XCTAssertEqual(both.map(\.memberId), [alexP, alex])
    }

    func testSpansNeedABoundaryAndSkipEmailsAndUrls() {
        XCTAssertEqual(ChatMentions.spans(in: "@Alex", members: members).map(\.text), ["@Alex"])
        XCTAssertEqual(ChatMentions.spans(in: "hey @Alex!", members: members).map(\.text), ["@Alex"])
        XCTAssertEqual(ChatMentions.spans(in: "hey @Alexander", members: members), [])
        XCTAssertEqual(ChatMentions.spans(in: "mail alex@example.com", members: members), [])
        XCTAssertEqual(ChatMentions.spans(in: "see https://x.com/@Alex", members: members), [])
        XCTAssertEqual(ChatMentions.spans(in: "hey,@Alex", members: members), [], "Comma is not opening punctuation")
        XCTAssertEqual(ChatMentions.spans(in: "(@Alex)", members: members).map(\.text), ["@Alex"])
        XCTAssertEqual(ChatMentions.spans(in: "@alex please", members: members).map(\.text), ["@alex"])
    }

    func testMentionsViewerLooksAtParsedSpans() {
        XCTAssertTrue(ChatMentions.mentionsViewer(body: "hey @You free?", viewerId: me, members: members))
        XCTAssertTrue(ChatMentions.mentionsViewer(body: "@you", viewerId: me, members: members))
        XCTAssertFalse(ChatMentions.mentionsViewer(body: "hey @Alex", viewerId: me, members: members))
        XCTAssertFalse(ChatMentions.mentionsViewer(body: "you around?", viewerId: me, members: members))
        XCTAssertFalse(ChatMentions.mentionsViewer(body: "mail you@example.com", viewerId: me, members: members))
    }

    // MARK: Mentions and links together

    func testMentionsAndUrlsShareOneBodyWithoutDroppingText() {
        let body = "hey @Alex see https://example.com/a and mail sam@example.com"
        let runs = ChatMentions.runs(in: body, members: members)
        XCTAssertEqual(runs.map(\.text).joined(), body)
        XCTAssertEqual(runs.compactMap(\.mention).map(\.displayName), ["Alex"])
        XCTAssertEqual(runs.compactMap(\.link).map(\.kind), [.web, .email])
        XCTAssertTrue(runs.contains { $0.link?.url.absoluteString == "https://example.com/a" })
        XCTAssertTrue(runs.contains { $0.mention?.text == "@Alex" && $0.link == nil })
        XCTAssertFalse(runs.contains { $0.mention != nil && $0.link != nil })
    }

    func testPlainRunsStillRebuildWhenNobodyIsMentioned() {
        let body = "no names here https://example.com"
        let runs = ChatMentions.runs(in: body, members: members)
        XCTAssertEqual(runs.map(\.text).joined(), body)
        XCTAssertTrue(runs.allSatisfy { $0.mention == nil })
        XCTAssertEqual(runs.compactMap(\.link).count, 1)
        XCTAssertEqual(ChatMentions.runs(in: "", members: members), [])
    }
}
