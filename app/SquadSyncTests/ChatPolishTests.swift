import XCTest
@testable import SquadSync

// Chat polish D: typing indicator, unsend, and tappable links. Foundation only,
// so all of these also run in the Linux harness.

final class TypingRulesTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_794_949_440)
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
    private let sam = UUID(uuidString: "00000000-0000-0000-0000-000000000013")!
    private let jordan = UUID(uuidString: "00000000-0000-0000-0000-000000000014")!
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let stranger = UUID(uuidString: "00000000-0000-0000-0000-0000000000FF")!

    func testTheSenderSaysTypingAtMostEveryThreeSeconds() {
        var sender = TypingSender()
        XCTAssertEqual(sender.edited("h", now: start, channelUp: true), .start)
        XCTAssertNil(sender.edited("he", now: start.addingTimeInterval(1), channelUp: true))
        XCTAssertNil(sender.edited("hey", now: start.addingTimeInterval(2.9), channelUp: true))
        XCTAssertEqual(sender.edited("hey ", now: start.addingTimeInterval(3), channelUp: true), .start)
        XCTAssertNil(sender.edited("hey t", now: start.addingTimeInterval(4), channelUp: true))
        // 20 keystrokes over 9 seconds: four signals, not twenty.
        var fresh = TypingSender()
        let sent = (0..<20).compactMap { fresh.edited(String(repeating: "x", count: $0 + 1), now: start.addingTimeInterval(Double($0) * 0.45), channelUp: true) }
        XCTAssertEqual(sent, [.start, .start, .start])
    }

    func testClearingSendingOrLeavingSendsOneStop() {
        var sender = TypingSender()
        XCTAssertNil(sender.stop(), "No start went out, so no stop either")
        XCTAssertNil(sender.edited("   ", now: start, channelUp: true), "Whitespace isn't typing")
        XCTAssertEqual(sender.edited("gg", now: start, channelUp: true), .start)
        XCTAssertEqual(sender.edited("", now: start.addingTimeInterval(1), channelUp: true), .stop)
        XCTAssertNil(sender.edited("", now: start.addingTimeInterval(1.5), channelUp: true))
        XCTAssertEqual(sender.edited("g", now: start.addingTimeInterval(2), channelUp: true), .start, "Typing again after a clear starts at once")
        XCTAssertEqual(sender.stop(), .stop)
        XCTAssertNil(sender.stop())
    }

    func testTheFirstEditAfterTheChannelJoinsSaysTypingAtOnce() {
        // The model's exact sequence: an edit before the channel joins, then
        // edits at +0 s and +1 s once it has. The edit nobody could hear must
        // not start the throttle window.
        var sender = TypingSender()
        XCTAssertNil(sender.edited("h", now: start, channelUp: false), "Nothing goes out without the channel")
        XCTAssertFalse(sender.active)
        XCTAssertNil(sender.lastStart)
        XCTAssertEqual(sender.edited("he", now: start, channelUp: true), .start)
        XCTAssertNil(sender.edited("hey", now: start.addingTimeInterval(1), channelUp: true))
        XCTAssertEqual(sender.edited("hey all", now: start.addingTimeInterval(3.1), channelUp: true), .start)
        XCTAssertEqual(sender.stop(), .stop, "Sending says stop")
        XCTAssertNil(sender.stop(), "Only one stop")
    }

    func testAChannelThatDropsMidTypingStartsAgainOnRejoin() {
        var sender = TypingSender()
        XCTAssertEqual(sender.edited("on", now: start, channelUp: true), .start)
        // Reconnect: the start that went out died with the old channel.
        XCTAssertNil(sender.edited("on in", now: start.addingTimeInterval(0.5), channelUp: false))
        XCTAssertEqual(sender.edited("on in 5", now: start.addingTimeInterval(1), channelUp: true), .start, "Rejoined: say it again right away")
        sender.channelDown()
        XCTAssertNil(sender.stop(), "No stop for a start the new channel never carried")
        XCTAssertEqual(sender.edited("on in 5?", now: start.addingTimeInterval(1.2), channelUp: true), .start)
    }

    func testAClockThatWentBackwardsStillRefreshes() {
        var sender = TypingSender()
        XCTAssertEqual(sender.edited("a", now: start, channelUp: true), .start)
        XCTAssertEqual(sender.edited("ab", now: start.addingTimeInterval(-60), channelUp: true), .start)
    }

    func testSomeoneShowsForFiveSecondsAfterTheirLastSignal() {
        var board = TypingBoard()
        let members: Set<UUID> = [alex, sam, me]
        board.receive(userId: alex, typing: true, now: start)
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(4.9), viewerId: me, members: members), [alex])
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(5), viewerId: me, members: members), [], "Expired with no stop signal")
        XCTAssertEqual(board.nextExpiry(now: start), start.addingTimeInterval(5))
        XCTAssertTrue(board.prune(now: start.addingTimeInterval(5)))
        XCTAssertFalse(board.prune(now: start.addingTimeInterval(6)))
        XCTAssertNil(board.nextExpiry(now: start.addingTimeInterval(6)))
    }

    func testARefreshExtendsAndAStopOrTheirMessageClearsAtOnce() {
        var board = TypingBoard()
        let members: Set<UUID> = [alex, sam, me]
        board.receive(userId: alex, typing: true, now: start)
        board.receive(userId: alex, typing: true, now: start.addingTimeInterval(3))
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(7), viewerId: me, members: members), [alex])
        board.receive(userId: alex, typing: false, now: start.addingTimeInterval(7.5))
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(7.5), viewerId: me, members: members), [])
        board.receive(userId: sam, typing: true, now: start.addingTimeInterval(8))
        board.messageArrived(from: sam)
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(8), viewerId: me, members: members), [])
    }

    func testNeverYouAndNeverSomeoneOutsideTheRoster() {
        var board = TypingBoard()
        board.receive(userId: me, typing: true, now: start)
        board.receive(userId: stranger, typing: true, now: start)
        board.receive(userId: alex, typing: true, now: start)
        XCTAssertEqual(board.typers(now: start, viewerId: me, members: [alex, me]), [alex])
    }

    func testTheOrderIsWhoStartedFirstAndRefreshesDontReshuffleIt() {
        var board = TypingBoard()
        let members: Set<UUID> = [alex, sam, jordan, me]
        board.receive(userId: sam, typing: true, now: start)
        board.receive(userId: alex, typing: true, now: start.addingTimeInterval(1))
        board.receive(userId: sam, typing: true, now: start.addingTimeInterval(3))
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(3), viewerId: me, members: members), [sam, alex])
        // Sam stops, then starts again later: now after Alex.
        board.receive(userId: sam, typing: false, now: start.addingTimeInterval(4))
        board.receive(userId: sam, typing: true, now: start.addingTimeInterval(4.5))
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(4.5), viewerId: me, members: members), [alex, sam])
        board.reset()
        XCTAssertEqual(board.typers(now: start.addingTimeInterval(4.5), viewerId: me, members: members), [])
    }

    func testTheLineSaysOneTwoOrSeveral() {
        XCTAssertNil(TypingCopy.line([]))
        XCTAssertEqual(TypingCopy.line(["Alex"]), "Alex is typing…")
        XCTAssertEqual(TypingCopy.line(["Alex", "Sam"]), "Alex and Sam are typing…")
        XCTAssertEqual(TypingCopy.line(["Alex", "Sam", "Jordan"]), "Several people are typing…")
        XCTAssertEqual(TypingCopy.line(["Alex", "Sam", "Jordan", "Casey"]), "Several people are typing…")
        XCTAssertEqual(TypingCopy.spoken(["Alex"]), "Alex is typing")
        XCTAssertEqual(TypingCopy.spoken(["Alex", "Sam"]), "Alex and Sam are typing")
        XCTAssertNil(TypingCopy.spoken([]))
    }

    func testThePayloadRoundTripsAndJunkIsIgnored() {
        let made = TypingPayload.make(userId: alex, typing: true)
        XCTAssertEqual(made["user_id"] as? String, alex.uuidString.lowercased())
        let parsed = TypingPayload.parse(made)
        XCTAssertEqual(parsed?.userId, alex)
        XCTAssertEqual(parsed?.typing, true)
        XCTAssertNil(TypingPayload.parse([:]))
        XCTAssertNil(TypingPayload.parse(["user_id": "nope", "typing": true]))
        XCTAssertNil(TypingPayload.parse(["user_id": alex.uuidString, "typing": "yes"]))
        XCTAssertNotNil(try? JSONSerialization.data(withJSONObject: made))
    }
}

/// The typing channel on the realtime socket: opt-in, private, and silent when refused.
final class RealtimeTypingTests: XCTestCase {
    private let config = BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test")
    private let squad = UUID(uuidString: "6F0C3B5E-0000-4000-8000-000000000001")!
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private var lower: String { squad.uuidString.lowercased() }
    private var mainReply: String {
        #"{"event":"phx_reply","topic":"realtime:sq8:\#(lower)","ref":"1","payload":{"status":"ok","response":{}}}"#
    }
    private var typingOK: String {
        #"{"event":"phx_reply","topic":"realtime:sq8-typing:\#(lower)","ref":"t1","payload":{"status":"ok","response":{}}}"#
    }
    private var typingRefused: String {
        #"{"event":"phx_reply","topic":"realtime:sq8-typing:\#(lower)","ref":"t1","payload":{"status":"error","response":{"reason":"Unauthorized: You do not have permissions to read from this Channel topic"}}}"#
    }
    private func broadcast(_ user: UUID, _ typing: Bool, topic: String? = nil) -> String {
        let topic = topic ?? "realtime:sq8-typing:\(lower)"
        return #"{"event":"broadcast","topic":"\#(topic)","ref":null,"payload":{"type":"broadcast","event":"typing","payload":{"user_id":"\#(user.uuidString.lowercased())","typing":\#(typing)}}}"#
    }

    func testOptedInItJoinsAPrivateBroadcastOnlyChannel() async {
        let log = FrameLog()
        let client = await RealtimeClient(sender: { text in log.record(text) })
        await MainActor.run { client.typingEnabled = true }
        await client.start(config: config, accessToken: "jwt-1", squadId: squad)
        await log.waitFor(count: 2)
        XCTAssertEqual(log.events, ["phx_join", "phx_join"])
        let join = log.frames[1]
        XCTAssertEqual(join["topic"] as? String, "realtime:sq8-typing:\(lower)")
        XCTAssertEqual(join["ref"] as? String, "t1")
        let configBlock = (join["payload"] as? [String: Any])?["config"] as? [String: Any]
        XCTAssertEqual(configBlock?["private"] as? Bool, true)
        XCTAssertEqual((configBlock?["broadcast"] as? [String: Any])?["self"] as? Bool, false)
        XCTAssertEqual((configBlock?["postgres_changes"] as? [Any])?.count, 0)
        XCTAssertEqual(FrameLog.token(of: join), "jwt-1")
        // The main channel is still public, as before.
        let mainConfig = (log.frames[0]["payload"] as? [String: Any])?["config"] as? [String: Any]
        XCTAssertEqual(mainConfig?["private"] as? Bool, false)
        await client.stop()
    }

    func testSignalsFlowOnlyOnceTheJoinIsAccepted() async {
        let log = FrameLog()
        let events = TypingEventLog()
        let client = await RealtimeClient(sender: { text in log.record(text) })
        await MainActor.run {
            client.typingEnabled = true
            client.onEvent = { event in events.add(event) }
        }
        await client.start(config: config, accessToken: "jwt-1", squadId: squad)
        await log.waitFor(count: 2)
        await client.handle(mainReply)
        // Before the typing join is answered: nothing is sent, nothing is heard.
        await client.sendTyping(userId: me, typing: true)
        await client.handle(broadcast(alex, true))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(log.frames.count, 2)
        XCTAssertEqual(events.typing.count, 0)

        await client.handle(typingOK)
        XCTAssertEqual(events.channel, [true])
        await client.sendTyping(userId: me, typing: true)
        await log.waitFor(count: 3)
        let frame = log.frames.last ?? [:]
        XCTAssertEqual(frame["event"] as? String, "broadcast")
        XCTAssertEqual(frame["topic"] as? String, "realtime:sq8-typing:\(lower)")
        let inner = frame["payload"] as? [String: Any]
        XCTAssertEqual(inner?["event"] as? String, "typing")
        XCTAssertEqual((inner?["payload"] as? [String: Any])?["user_id"] as? String, me.uuidString.lowercased())
        XCTAssertEqual((inner?["payload"] as? [String: Any])?["typing"] as? Bool, true)

        await client.handle(broadcast(alex, true))
        await client.handle(broadcast(alex, false))
        XCTAssertEqual(events.typing.map(\.typing), [true, false])
        XCTAssertEqual(events.typing.first?.user, alex)
        // A typing event on another topic is not this channel's.
        await client.handle(broadcast(alex, true, topic: "realtime:sq8:\(lower)"))
        XCTAssertEqual(events.typing.count, 2)
        // The main channel stayed joined throughout.
        let joined = await client.joined
        XCTAssertTrue(joined)
        await client.stop()
    }

    func testARefusedJoinTurnsTypingOffWithoutTouchingTheChat() async {
        let log = FrameLog()
        let events = TypingEventLog()
        let client = await RealtimeClient(sender: { text in log.record(text) })
        await MainActor.run {
            client.typingEnabled = true
            client.onEvent = { event in events.add(event) }
        }
        await client.start(config: config, accessToken: "jwt-1", squadId: squad)
        await log.waitFor(count: 2)
        await client.handle(mainReply)
        await client.handle(typingRefused)
        XCTAssertEqual(events.channel, [false])
        await client.sendTyping(userId: me, typing: true)
        await client.handle(broadcast(alex, true))
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(log.events, ["phx_join", "phx_join"], "No typing frame and no rejoin loop")
        XCTAssertEqual(events.typing.count, 0)
        let joined = await client.joined
        XCTAssertTrue(joined, "The chat channel is unaffected")
        await client.stop()
    }

    func testATokenRefreshReachesTheTypingChannelToo() async {
        let log = FrameLog()
        let client = await RealtimeClient(sender: { text in log.record(text) })
        await MainActor.run { client.typingEnabled = true }
        await client.start(config: config, accessToken: "jwt-1", squadId: squad)
        await log.waitFor(count: 2)
        await client.handle(mainReply)
        await client.handle(typingOK)
        await client.updateAccessToken("jwt-2")
        await log.waitFor(count: 4)
        let updates = log.frames.filter { ($0["event"] as? String) == "access_token" }
        XCTAssertEqual(Set(updates.compactMap { $0["topic"] as? String }), ["realtime:sq8:\(lower)", "realtime:sq8-typing:\(lower)"])
        XCTAssertTrue(updates.allSatisfy { FrameLog.token(of: $0) == "jwt-2" })
        await client.stop()
    }

    func testOffByDefault() async {
        let log = FrameLog()
        let client = await RealtimeClient(sender: { text in log.record(text) })
        await client.start(config: config, accessToken: "jwt-1", squadId: squad)
        await log.waitFor(count: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(log.events, ["phx_join"])
        await client.stop()
    }

    @MainActor
    func testTheMockChannelReadsItsLaunchArguments() {
        XCTAssertNil(MockTypingChannel.fromLaunch(["-mock-chat"], viewerId: me))
        let channel = MockTypingChannel.fromLaunch(["-mock-typing", "alex,me,nobody", "-mock-typing-for", "8"], viewerId: me)
        XCTAssertEqual(channel?.typers, [SpotSeed.alex, me])
        XCTAssertEqual(channel?.duration, 8)
        XCTAssertEqual(channel?.down, false)
        let down = MockTypingChannel.fromLaunch(["-mock-typing-down"], viewerId: me)
        XCTAssertEqual(down?.down, true)
        XCTAssertEqual(down?.typers, [])
    }
}

final class TypingEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storedTyping: [(user: UUID, typing: Bool)] = []
    private var storedChannel: [Bool] = []
    var typing: [(user: UUID, typing: Bool)] { lock.withLock { storedTyping } }
    var channel: [Bool] { lock.withLock { storedChannel } }

    func add(_ event: RealtimeClient.Event) {
        lock.withLock {
            switch event {
            case .typing(let user, let typing): storedTyping.append((user, typing))
            case .typingChannel(let available): storedChannel.append(available)
            default: break
            }
        }
    }
}

final class ChatLinkTests: XCTestCase {
    private func urls(_ text: String) -> [String] {
        ChatLinkDetector.links(in: text).map(\.url.absoluteString)
    }

    func testWebEmailAndPhoneAreFound() {
        let text = ChatPolishSeed.linkBody
        let links = ChatLinkDetector.links(in: text)
        XCTAssertEqual(links.map(\.kind), [.web, .web, .email, .phone])
        XCTAssertEqual(links.map(\.url.absoluteString), [
            "https://www.callofduty.com/patchnotes",
            "https://discord.gg/friday",
            "mailto:sam@example.com",
            "tel:5551234567"
        ])
        XCTAssertEqual(links.map(\.display), ["callofduty.com", "discord.gg", "sam@example.com", "(555) 123-4567"])
        XCTAssertEqual(links[0].detail, "/patchnotes")
        XCTAssertNil(links[2].detail)
    }

    func testRunsRebuildTheExactTextWithLinksInPlace() {
        let text = ChatPolishSeed.linkBody
        let runs = ChatLinkDetector.runs(in: text)
        XCTAssertEqual(runs.map(\.text).joined(), text)
        XCTAssertEqual(runs.compactMap(\.link).count, 4)
        XCTAssertEqual(runs.first?.link, nil)
        XCTAssertEqual(ChatLinkDetector.runs(in: "no links here"), [ChatTextRun(text: "no links here", link: nil)])
        XCTAssertEqual(ChatLinkDetector.runs(in: ""), [])
    }

    func testTrailingPunctuationStaysOutButBalancedBracketsStayIn() {
        XCTAssertEqual(urls("see https://example.com/a."), ["https://example.com/a"])
        XCTAssertEqual(urls("(https://example.com/a)"), ["https://example.com/a"])
        XCTAssertEqual(urls("wiki https://en.wikipedia.org/wiki/Halo_(series), ok"), ["https://en.wikipedia.org/wiki/Halo_(series)"])
        XCTAssertEqual(urls("is it example.com?"), ["https://example.com"])
        XCTAssertEqual(urls("\"https://example.com/q?x=1\""), ["https://example.com/q?x=1"])
    }

    func testOnlyWebMailAndPhoneSchemesEverComeOut() {
        XCTAssertEqual(urls("javascript:alert(1)"), [])
        XCTAssertEqual(urls("file:///etc/passwd"), [])
        XCTAssertFalse(urls("ftp://example.com/x").contains { $0.hasPrefix("ftp") })
        for link in ChatLinkDetector.links(in: "ftp://example.com/x sms:123 data:text/html,hi") {
            XCTAssertTrue(["https", "http", "mailto", "tel"].contains(link.url.scheme ?? ""), link.url.absoluteString)
        }
    }

    func testTheCardShowsTheRealHost() {
        let tricky = ChatLinkDetector.links(in: "https://bank.com@evil.example/login")
        XCTAssertEqual(tricky.first?.display, "evil.example")
        XCTAssertEqual(ChatLinkDetector.links(in: "https://WWW.Example.COM/A").first?.display, "example.com")
        XCTAssertEqual(ChatLinkDetector.links(in: "https://example.com/a").first?.spoken, "Link, example.com")
        XCTAssertEqual(ChatLinkDetector.links(in: "mail me@x.io").first?.spoken, "Email, me@x.io")
        XCTAssertEqual(ChatLinkDetector.links(in: "call 555-123-4567").first?.spoken, "Phone number, 555-123-4567")
    }

    func testOrdinaryTextIsNotALink() {
        for text in ["gg at 10:30", "score 2026", "v1.2.3", "e.g. tonight", "file.txt", "node.js", "3.14", "lol...ok", "12345", "@sam see you"] {
            XCTAssertEqual(ChatLinkDetector.links(in: text).count, 0, text)
        }
    }

    func testPhoneShapes() {
        XCTAssertEqual(urls("555-123-4567"), ["tel:5551234567"])
        XCTAssertEqual(urls("555.123.4567"), ["tel:5551234567"])
        XCTAssertEqual(urls("+1 555 123 4567"), ["tel:+15551234567"])
        XCTAssertEqual(urls("+44 20 7946 0958"), ["tel:+442079460958"])
    }

    func testCardsAreDedupedAndCapped() {
        let text = "a.com b.com a.com c.com d.com"
        XCTAssertEqual(ChatLinkDetector.cards(in: text).map(\.display), ["a.com", "b.com", "c.com"])
        XCTAssertEqual(ChatLinkDetector.cardLimit, 3)
    }

    func testAHugeBodyOnlyScansItsStart() {
        let text = String(repeating: "x", count: ChatLinkDetector.scanLimit) + " example.com"
        XCTAssertEqual(ChatLinkDetector.links(in: text).count, 0)
        XCTAssertEqual(ChatLinkDetector.runs(in: text).map(\.text).joined(), text, "The text itself is never cut")
    }

    func testWhereATapGoes() {
        XCTAssertEqual(ChatLinkOpen.target(for: URL(string: "https://x.com")!), .safari)
        XCTAssertEqual(ChatLinkOpen.target(for: URL(string: "http://x.com")!), .safari)
        XCTAssertEqual(ChatLinkOpen.target(for: URL(string: "mailto:a@b.co")!), .system)
        XCTAssertEqual(ChatLinkOpen.target(for: URL(string: "tel:5551234567")!), .system)
        XCTAssertEqual(ChatLinkOpen.target(for: URL(string: "javascript:alert(1)")!), .refuse)
        XCTAssertEqual(ChatLinkOpen.target(for: URL(string: "squadsync://join/abc")!), .refuse)
    }
}

final class ChatUnsendTests: XCTestCase {
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
    private let sam = UUID(uuidString: "00000000-0000-0000-0000-000000000013")!
    private let now = Date(timeIntervalSince1970: 1_794_949_440)

    private var clock: ChatClock {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return ChatClock(calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    private func entry(_ n: Int, _ sender: UUID, at offset: TimeInterval = -60, delivery: Delivery = .sent, reply: UUID? = nil, kind: MessageKind = .text, bumpOf: UUID? = nil, body: String? = nil, deletedAt: Date? = nil) -> ChatEntry {
        ChatEntry(
            id: id(n),
            senderId: sender,
            body: body ?? "m\(n)",
            sentAt: now.addingTimeInterval(offset),
            delivery: delivery,
            replyToId: reply,
            kind: kind,
            bumpOfId: bumpOf,
            deletedAt: deletedAt
        )
    }

    private func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
    }

    private func context() -> ChatThread.Context {
        ChatThread.Context(viewerId: me, names: [alex: "Alex", sam: "Sam", me: "Spencer"], reads: [], unreadAnchor: nil, clock: clock, now: now)
    }

    private func bubbles(_ entries: [ChatEntry]) -> [ChatBubble] {
        ChatThread.rows(items: entries.map { .message($0) }, context: context())
            .compactMap { if case .message(let bubble) = $0 { return bubble } else { return nil } }
    }

    func testOnlyYourOwnDeliveredMessageCanBeUnsentAndThereIsNoTimeLimit() {
        XCTAssertNil(ChatUnsend.timeLimit)
        XCTAssertTrue(ChatUnsend.canUnsend(entry(1, me), viewerId: me, now: now))
        XCTAssertTrue(ChatUnsend.canUnsend(entry(1, me, at: -400 * 86_400), viewerId: me, now: now), "A year-old message still can")
        XCTAssertTrue(ChatUnsend.canUnsend(entry(1, me, kind: .bump, bumpOf: id(9)), viewerId: me, now: now), "A bump too")
        XCTAssertTrue(ChatUnsend.canUnsend(entry(1, me, kind: .photo), viewerId: me, now: now), "A photo too")
        XCTAssertFalse(ChatUnsend.canUnsend(entry(1, alex), viewerId: me, now: now))
        XCTAssertFalse(ChatUnsend.canUnsend(entry(1, me, delivery: .sending), viewerId: me, now: now))
        XCTAssertFalse(ChatUnsend.canUnsend(entry(1, me, delivery: .failed), viewerId: me, now: now))
        XCTAssertFalse(ChatUnsend.canUnsend(entry(1, me, deletedAt: now), viewerId: me, now: now))
        XCTAssertFalse(ChatUnsend.canUnsend(entry(1, me), viewerId: nil, now: now))
    }

    func testRefusalsAreFinalAndEverythingElseIsAFailure() {
        XCTAssertEqual(ChatUnsend.refusal(BackendFailure.notSetUp(.messages)), .unavailable)
        XCTAssertEqual(ChatUnsend.refusal(BackendFailure.rejected("sq8_unsend_not_sender")), .notSender)
        XCTAssertEqual(ChatUnsend.refusal(BackendFailure.rejected("sq8_unsend_not_found")), .notFound)
        XCTAssertEqual(ChatUnsend.refusal(BackendFailure.rejected(#"{"code":"PGRST202","message":"Could not find the function public.sq8_unsend_message(message) in the schema cache"}"#)), .unavailable)
        XCTAssertNil(ChatUnsend.refusal(BackendFailure.reconnecting))
        XCTAssertNil(ChatUnsend.refusal(BackendFailure.rejected("boom")))
        XCTAssertNil(ChatUnsend.refusal(URLError(.notConnectedToInternet)))
        XCTAssertEqual(ChatUnsend.Refusal.notSender.text, ChatUnsend.notYours)
    }

    func testTheRPCStampParsesInEitherForm() {
        let iso = Data(#"{"id":"x","deleted_at":"2026-11-29T23:10:05.123456+00:00","already":false}"#.utf8)
        let pg = Data(#"{"id":"x","deleted_at":"2026-11-29 23:10:05.123456+00","already":true}"#.utf8)
        let expected = Date(timeIntervalSince1970: 1_795_993_805)
        XCTAssertEqual(ChatUnsend.deletedAt(fromRPC: iso)?.timeIntervalSince1970 ?? 0, expected.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(ChatUnsend.deletedAt(fromRPC: pg)?.timeIntervalSince1970 ?? 0, expected.timeIntervalSince1970, accuracy: 1)
        XCTAssertNil(ChatUnsend.deletedAt(fromRPC: Data("[]".utf8)))
        XCTAssertNil(ChatUnsend.deletedAt(fromRPC: Data(#"{"deleted_at":null}"#.utf8)))
    }

    func testAnUnsentRowArrivesAsAPlaceholderAndStaysOne() {
        var log = ChatLog()
        log.ingest([entry(1, alex, body: "secret")])
        XCTAssertFalse(log.entries[0].isUnsent)
        // The UPDATE (realtime) or the next read brings deleted_at.
        log.ingest([entry(1, alex, body: ChatUnsend.serverBody, deletedAt: now)])
        XCTAssertTrue(log.entries[0].isUnsent)
        XCTAssertEqual(log.entries[0].body, "")
        // A stale copy without the stamp (an older read racing) can't bring it back.
        log.ingest([entry(1, alex, body: "secret")])
        XCTAssertTrue(log.entries[0].isUnsent)
        XCTAssertEqual(log.entries[0].body, "")
    }

    func testMarkUnsentClearsContentKeepsTheShapeAndIsIdempotent() {
        var log = ChatLog()
        let photo = ChatAttachment(path: "a/b/0.jpg", width: 1, height: 1, bytes: 1)
        var original = entry(1, me, kind: .photo, body: "caption")
        original.attachments = [photo]
        log.ingest([original])
        log.markUnsent(id: id(1), at: now)
        log.markUnsent(id: id(1), at: now.addingTimeInterval(30))
        let gone = log.entries[0]
        XCTAssertEqual(gone.deletedAt, now, "The first stamp wins")
        XCTAssertEqual(gone.body, "")
        XCTAssertEqual(gone.attachments, [])
        XCTAssertEqual(gone.kind, .photo)
        XCTAssertEqual(gone.delivery, .sent)
        log.markUnsent(id: id(99), at: now)
        XCTAssertEqual(log.entries.count, 1)
    }

    func testReactionsOnItGo() {
        var board = ReactionBoard()
        board.add(ReactionMark(messageId: id(1), userId: alex, emoji: "👍"))
        board.add(ReactionMark(messageId: id(2), userId: alex, emoji: "🔥"))
        board.removeAll(messageId: id(1))
        XCTAssertEqual(board.marks, [ReactionMark(messageId: id(2), userId: alex, emoji: "🔥")])
    }

    func testPlaceholdersQuotesAndCards() {
        let rows = bubbles([
            entry(1, alex, at: -300, deletedAt: now),
            entry(2, me, at: -240, deletedAt: now),
            entry(3, sam, at: -180, reply: id(1)),
            entry(4, sam, at: -120, kind: .bump, bumpOf: id(1), body: ChatUnsend.serverBumpBody),
            entry(5, me, at: -60, kind: .bump, bumpOf: id(3), deletedAt: now)
        ])
        XCTAssertEqual(rows[0].placeholder, "Message unsent")
        XCTAssertTrue(rows[0].unsent)
        XCTAssertEqual(rows[1].placeholder, "You unsent a message")
        XCTAssertNil(rows[0].reply)
        XCTAssertEqual(rows[2].reply?.unsent, true)
        XCTAssertEqual(rows[2].reply?.text, "Message unsent")
        XCTAssertEqual(rows[3].bump?.originalUnsent, true)
        XCTAssertEqual(rows[3].bump?.quote, "Message unsent")
        XCTAssertNil(rows[4].bump, "An unsent bump draws as a placeholder, not a card")
        XCTAssertNil(rows[4].caption)
        XCTAssertNil(rows[4].seen)
        XCTAssertFalse(ChatBump.canBump(entry(1, alex, deletedAt: now)))
        XCTAssertEqual(ChatSpeech.bubble(rows[1]).contains("You unsent a message"), true)
    }

    func testUnsendIsLastInTheMenuAndOnlyWhenTheServerHasIt() {
        let mine = entry(1, me)
        XCTAssertEqual(ChatAction.available(for: mine, repliesAvailable: true, bumpsAvailable: true, unsendAvailable: true, mine: true),
                       [.react, .reply, .bump, .copy, .unsend])
        XCTAssertEqual(ChatAction.available(for: mine, repliesAvailable: true, bumpsAvailable: true, unsendAvailable: false, mine: true),
                       [.react, .reply, .bump, .copy])
        XCTAssertFalse(ChatAction.available(for: entry(1, alex), repliesAvailable: true, unsendAvailable: true, mine: false).contains(.unsend))
        XCTAssertFalse(ChatAction.available(for: entry(1, me, delivery: .failed), repliesAvailable: true, unsendAvailable: true, mine: true).contains(.unsend))
        XCTAssertEqual(ChatAction.available(for: entry(1, me, kind: .bump, bumpOf: id(2)), repliesAvailable: true, unsendAvailable: true, mine: true), [.unsend])
        XCTAssertEqual(ChatAction.available(for: entry(1, me, delivery: .failed, kind: .bump, bumpOf: id(2)), repliesAvailable: true, unsendAvailable: true, mine: true), [.retry])
        XCTAssertEqual(ChatAction.available(for: entry(1, me, deletedAt: now), repliesAvailable: true, bumpsAvailable: true, unsendAvailable: true, mine: true), [])
        XCTAssertEqual(ChatAction.unsend.title, "Unsend")
    }

    func testTheServerRowDecodesDeletedAtAndNeverSendsIt() throws {
        let json = Data(#"""
        [{"id":"00000000-0000-0000-0000-000000000001","squad_id":"00000000-0000-0000-0000-00000000c001","sender_id":"00000000-0000-0000-0000-000000000012","body":"Message unsent","sent_at":"2026-11-29T22:00:00+00:00","kind":"photo","attachments":[],"deleted_at":"2026-11-29T23:00:00.5+00:00"},
         {"id":"00000000-0000-0000-0000-000000000002","squad_id":"00000000-0000-0000-0000-00000000c001","sender_id":"00000000-0000-0000-0000-000000000012","body":"hi","sent_at":"2026-11-29T22:01:00+00:00","deleted_at":null},
         {"id":"00000000-0000-0000-0000-000000000003","squad_id":"00000000-0000-0000-0000-00000000c001","sender_id":"00000000-0000-0000-0000-000000000012","body":"old","sent_at":"2026-11-29T22:02:00+00:00"}]
        """#.utf8)
        let rows = try BackendJSON.decoder.decode([RemoteMessage].self, from: json)
        XCTAssertNotNil(rows[0].deletedAt)
        XCTAssertTrue(rows[0].entry().isUnsent)
        XCTAssertEqual(rows[0].entry().body, "")
        XCTAssertNil(rows[1].deletedAt)
        XCTAssertNil(rows[2].deletedAt)
        let sent = try JSONSerialization.jsonObject(with: BackendJSON.encoder.encode(rows[0])) as? [String: Any]
        XCTAssertNil(sent?["deleted_at"], "A send never names deleted_at, so old servers and the insert guard never see it")
    }

    func testARealtimeUpdateRecordCarriesTheStamp() {
        let record: [String: Any] = [
            "id": "00000000-0000-0000-0000-000000000001",
            "squad_id": "00000000-0000-0000-0000-00000000c001",
            "sender_id": "00000000-0000-0000-0000-000000000012",
            "body": "Message unsent",
            "sent_at": "2026-11-29T22:00:00+00:00",
            "deleted_at": "2026-11-29T23:00:00.123456+00:00"
        ]
        XCTAssertNotNil(RemoteMessage(record: record)?.deletedAt)
        var live = record
        live["deleted_at"] = NSNull()
        XCTAssertNil(RemoteMessage(record: live)?.deletedAt)
    }
}

/// The mock server applies 0036 the way the RPC does, so simulator tests see
/// the same answers.
final class ChatUnsendMockServerTests: XCTestCase {
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
    private let squad = ChatSeed.squadId
    private let start = Date(timeIntervalSince1970: 1_794_949_440)
    private let mine = UUID(uuidString: "00000000-0000-0000-0000-00000000E001")!
    private let theirs = UUID(uuidString: "00000000-0000-0000-0000-00000000E002")!
    private let bumpOfMine = UUID(uuidString: "00000000-0000-0000-0000-00000000E003")!

    @MainActor
    private func seeded(unsends: Bool = true) -> MockChatService {
        let chat = MockChatService(unsends: unsends)
        let clock = start
        chat.now = { clock }
        chat.callerId = me
        chat.seed(RemoteMessage(id: mine, squadId: squad, senderId: me, body: "wrong chat lol", sentAt: start.addingTimeInterval(-600)))
        chat.seed(RemoteMessage(id: theirs, squadId: squad, senderId: alex, body: "Alex's", sentAt: start.addingTimeInterval(-500)))
        chat.seed(RemoteMessage(id: bumpOfMine, squadId: squad, senderId: alex, body: "Bumped: wrong chat lol", sentAt: start.addingTimeInterval(-400), kind: .bump, bumpOfId: mine))
        return chat
    }

    @MainActor
    private func code(_ work: () async throws -> Void) async -> String? {
        do {
            try await work()
            return nil
        } catch BackendFailure.rejected(let text) {
            return text
        } catch {
            return "\(error)"
        }
    }

    @MainActor
    func testTheSenderUnsendsAndTheContentIsGoneForEveryone() async throws {
        let chat = seeded()
        try await chat.setReaction(squadId: squad, messageId: mine, userId: alex, emoji: "😂", active: true)
        let stamp = try await chat.unsend(squadId: squad, messageId: mine)
        XCTAssertEqual(stamp, start)
        let rows = try await chat.history(squadId: squad)
        let row = try XCTUnwrap(rows.first { $0.id == mine })
        XCTAssertEqual(row.deletedAt, start)
        XCTAssertEqual(row.body, ChatUnsend.serverBody)
        XCTAssertEqual(rows.first { $0.id == bumpOfMine }?.body, ChatUnsend.serverBumpBody)
        let marks = try await chat.reactions(squadId: squad)
        XCTAssertFalse(marks.contains { $0.messageId == mine })
        // Idempotent: the same stamp again.
        let again = try await chat.unsend(squadId: squad, messageId: mine)
        XCTAssertEqual(again, start)
    }

    @MainActor
    func testOnlyTheSenderAndOnlyRealMessages() async {
        let chat = seeded()
        let notSender = await code { _ = try await chat.unsend(squadId: self.squad, messageId: self.theirs) }
        XCTAssertEqual(notSender, "sq8_unsend_not_sender")
        let missing = await code { _ = try await chat.unsend(squadId: self.squad, messageId: UUID()) }
        XCTAssertEqual(missing, "sq8_unsend_not_found")
        let otherSquad = await code { _ = try await chat.unsend(squadId: UUID(), messageId: self.mine) }
        XCTAssertEqual(otherSquad, "sq8_unsend_not_found")
    }

    @MainActor
    func testWithout0036ItIsNotSetUpAndAFailureChangesNothing() async throws {
        let off = seeded(unsends: false)
        let available = await off.unsendAvailable()
        XCTAssertFalse(available)
        do {
            _ = try await off.unsend(squadId: squad, messageId: mine)
            XCTFail("Unsend worked without 0036")
        } catch {
            XCTAssertEqual(ChatUnsend.refusal(error), .unavailable)
        }
        let flaky = seeded()
        flaky.failingUnsends = 1
        do {
            _ = try await flaky.unsend(squadId: squad, messageId: mine)
            XCTFail("The failing unsend worked")
        } catch {
            XCTAssertNil(ChatUnsend.refusal(error), "A dropped connection is a failure, not a refusal")
        }
        let untouched = try await flaky.history(squadId: squad)
        XCTAssertNil(untouched.first { $0.id == mine }?.deletedAt)
        _ = try await flaky.unsend(squadId: squad, messageId: mine)
        let after = try await flaky.history(squadId: squad)
        XCTAssertNotNil(after.first { $0.id == mine }?.deletedAt)
    }

    @MainActor
    func testNoBumpOrReactionOnAnUnsentMessage() async throws {
        let chat = seeded()
        _ = try await chat.unsend(squadId: squad, messageId: mine)
        let bump = await code {
            _ = try await chat.send(RemoteMessage(id: UUID(), squadId: self.squad, senderId: self.me, body: "Bumped: x", sentAt: self.start, kind: .bump, bumpOfId: self.mine))
        }
        XCTAssertEqual(bump, "sq8_bump_original_missing")
        let reaction = await code {
            try await chat.setReaction(squadId: self.squad, messageId: self.mine, userId: self.alex, emoji: "👍", active: true)
        }
        XCTAssertEqual(reaction, "sq8_message_unsent")
    }

    @MainActor
    func testSomeoneElseUnsendingReachesTheNextRead() async throws {
        let chat = seeded()
        XCTAssertNotNil(chat.remoteUnsend(theirs))
        let rows = try await chat.history(squadId: squad)
        XCTAssertTrue(rows.first { $0.id == theirs }?.entry().isUnsent == true)
    }
}

final class ChatUnsendServerTests: XCTestCase {
    private let config = BackendConfig(urlText: "https://example.supabase.co", anonKey: "anon-test")
    private let squad = UUID(uuidString: "00000000-0000-0000-0000-00000000C001")!
    private let message = UUID(uuidString: "00000000-0000-0000-0000-00000000A0A1")!

    private func query(_ request: URLRequest?) -> String {
        request?.url?.query?.removingPercentEncoding ?? ""
    }

    func testUnsendIsOnePostToTheRPCWithJustTheId() async throws {
        let reply = Data(#"{"id":"00000000-0000-0000-0000-00000000a0a1","deleted_at":"2026-11-29T23:10:05.123456+00:00","already":false}"#.utf8)
        let transport = ScriptedTransport(responses: [(200, reply)])
        let chat = SupabaseChatService(config: config, accessToken: "access", transport: transport)
        let stamp = try await chat.unsend(squadId: squad, messageId: message)
        XCTAssertEqual(stamp.timeIntervalSince1970, 1_795_993_805, accuracy: 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/rest/v1/rpc/sq8_unsend_message")
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]
        XCTAssertEqual(body, ["message": message.uuidString.lowercased()])
    }

    func testAMissingRPCIsUnavailableAndAnOddReplyIsNotSuccess() async {
        let missing = Data(#"{"code":"PGRST202","message":"Could not find the function public.sq8_unsend_message(message) in the schema cache"}"#.utf8)
        let chat = SupabaseChatService(config: config, accessToken: "access", transport: ScriptedTransport(responses: [(404, missing)]))
        do {
            _ = try await chat.unsend(squadId: squad, messageId: message)
            XCTFail("A missing RPC looked like success")
        } catch {
            XCTAssertEqual(ChatUnsend.refusal(error), .unavailable)
        }
        let odd = SupabaseChatService(config: config, accessToken: "access", transport: ScriptedTransport(responses: [(200, Data("null".utf8))]))
        do {
            _ = try await odd.unsend(squadId: squad, messageId: message)
            XCTFail("An empty reply looked like success")
        } catch {
            XCTAssertNil(ChatUnsend.refusal(error))
        }
        let notSender = Data(#"{"code":"P0001","message":"sq8_unsend_not_sender"}"#.utf8)
        let refused = SupabaseChatService(config: config, accessToken: "access", transport: ScriptedTransport(responses: [(400, notSender)]))
        do {
            _ = try await refused.unsend(squadId: squad, messageId: message)
            XCTFail("A refusal looked like success")
        } catch {
            XCTAssertEqual(ChatUnsend.refusal(error), .notSender)
        }
    }

    func testTheProbeIsReadOnlyAndReadsSelectDeletedAtOnlyWhenItIsThere() async throws {
        let transport = ScriptedTransport(responses: [(200, Data("[]".utf8)), (200, Data("[]".utf8))])
        let chat = SupabaseChatService(config: config, accessToken: "access", transport: transport)
        let available = await chat.unsendAvailable()
        XCTAssertTrue(available)
        XCTAssertEqual(transport.requests.first?.httpMethod, "GET")
        XCTAssertTrue(query(transport.requests.first).contains("select=deleted_at"), query(transport.requests.first))
        _ = try await chat.history(squadId: squad)
        XCTAssertTrue(query(transport.requests.last).contains("deleted_at"), query(transport.requests.last))

        let gone = Data(#"{"code":"42703","message":"column sq8_messages.deleted_at does not exist"}"#.utf8)
        let old = ScriptedTransport(responses: [(400, gone), (200, Data("[]".utf8))])
        let oldChat = SupabaseChatService(config: config, accessToken: "access", transport: old)
        let oldAvailable = await oldChat.unsendAvailable()
        XCTAssertFalse(oldAvailable)
        _ = try await oldChat.history(squadId: squad)
        XCTAssertFalse(query(old.requests.last).contains("deleted_at"), query(old.requests.last))
    }

    func testKnownUnsendSkipsTheProbe() async {
        let transport = ScriptedTransport(responses: [])
        let chat = SupabaseChatService(config: config, accessToken: "access", transport: transport, knownUnsend: true)
        let available = await chat.unsendAvailable()
        XCTAssertTrue(available)
        XCTAssertEqual(transport.requests.count, 0)
    }
}

/// The read cursor and the unread divider: a catch-up that races the chat's
/// first load must not erase the divider or mark unseen messages read.
final class ReadCursorRaceTests: XCTestCase {
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let squadId = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let now = Date(timeIntervalSince1970: 1_795_993_805)

    private func seededLog() -> (log: ChatLog, serverCursor: Date) {
        let thread = ChatPolishSeed.thread(viewerId: me, squadId: squadId, now: now)
        var log = ChatLog()
        log.adopt(replacingSquad: false, history: thread.messages.map { $0.entry() })
        let cursor = thread.reads.first { $0.userId == me }!.lastReadAt
        return (log, cursor)
    }

    func testNoCatchUpBeforeTheFirstLoadSettlesTheDivider() {
        // The app turning active at launch, before the history has landed.
        XCTAssertNil(ReadAdvance.cursor(pinned: true, unreadSettled: false, newestLoaded: nil, current: nil))
        // History in, divider not settled yet (the load is between its awaits).
        let (log, _) = seededLog()
        XCTAssertNil(ReadAdvance.cursor(pinned: true, unreadSettled: false, newestLoaded: log.ordered.last?.sentAt, current: log.lastReadAt))
        // Settled but nothing loaded: nothing to say you've seen.
        XCTAssertNil(ReadAdvance.cursor(pinned: true, unreadSettled: true, newestLoaded: nil, current: nil))
        // Scrolled up: never.
        XCTAssertNil(ReadAdvance.cursor(pinned: false, unreadSettled: true, newestLoaded: now, current: nil))
    }

    func testTheDividerSettlesFromTheServerCursorThenCatchUpStopsAtTheNewest() {
        var (log, serverCursor) = seededLog()
        var marker = ChatUnreadMarker()
        log.markRead(at: serverCursor)
        marker.settle(log: log, viewerId: me)
        XCTAssertEqual(marker.anchor, ChatPolishSeed.firstUnread)
        let newest = log.ordered.last!.sentAt
        let seen = ReadAdvance.cursor(pinned: true, unreadSettled: marker.settled, newestLoaded: newest, current: log.lastReadAt)
        XCTAssertEqual(seen, newest, "Caught up to the newest loaded message, not to now")
        log.markRead(at: seen!)
        marker.settle(log: log, viewerId: me)
        XCTAssertEqual(marker.anchor, ChatPolishSeed.firstUnread, "Reading must not move the divider")
    }

    func testCatchingUpNeverMovesTheCursorBack() {
        let newest = now.addingTimeInterval(-60)
        XCTAssertEqual(ReadAdvance.cursor(pinned: true, unreadSettled: true, newestLoaded: newest, current: now), now)
        XCTAssertEqual(ReadAdvance.cursor(pinned: true, unreadSettled: true, newestLoaded: newest, current: newest.addingTimeInterval(-1)), newest)
    }

    /// What the old catch-up did when it won the race: `max(now, newest)` with
    /// nothing loaded is "now", written as your cursor before the load read it.
    func testACursorAtNowLeavesNoDividerWhichIsWhyTheGateExists() {
        var (log, _) = seededLog()
        log.markRead(at: now)
        var marker = ChatUnreadMarker()
        marker.settle(log: log, viewerId: me)
        XCTAssertNil(marker.anchor)
    }
}
