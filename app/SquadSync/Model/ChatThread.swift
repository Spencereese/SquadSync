import Foundation

// Message polish (redesign S3). Pure rules for how the squad chat lays out:
// grouping, day separators, quiet timestamps, delivery captions, read receipts,
// the unread divider, reaction chips, reply quotes, and history load states.
// The SwiftUI rows in `ChatRows.swift` only draw what these return.

/// One reply quote over a message. `body` is nil when the original isn't loaded.
struct ChatReplyQuote: Equatable {
    let id: UUID
    let sender: String?
    let body: String?
    /// The original was unsent (0036): the quote says so and nothing else.
    var unsent = false

    static let missing = "Original message isn't loaded."

    var text: String {
        if unsent { return ChatUnsend.quote }
        guard let body else { return Self.missing }
        guard let sender else { return body }
        return "\(sender): \(body)"
    }

    /// Tapping the quote jumps to the original (paging back for it when it isn't
    /// loaded), like Messenger. Not for an unsent original: there's nothing to see.
    var opensOriginal: Bool { !unsent }

    /// The quote's VoiceOver hint when it opens the original.
    static let hint = "Shows the original message"

    var spoken: String {
        // Says the same words the quote shows ("Message unsent"), so what
        // VoiceOver reads and what's drawn agree.
        if unsent { return "Replying to \(ChatUnsend.quote)" }
        guard let body else { return "Replying to a message that isn't loaded" }
        return "Replying to \(sender ?? "a message"): \(body)"
    }
}

/// The card a bump shows: who bumped, and a quote of the original. The quote
/// comes from the loaded thread when the original is there, otherwise from the
/// bump's own body (which carries a snippet of it), so a card whose original is
/// pages back still says what it was.
struct ChatBumpCard: Equatable {
    /// The original. Nil once it was deleted after the bump.
    let originalId: UUID?
    /// "You" or the bumper's name.
    let bumper: String
    /// The original's sender, when it's loaded.
    let sender: String?
    /// The original's text, or the snippet in the bump's body, or nil.
    let body: String?
    /// The original was unsent (0036).
    var originalUnsent = false

    static let deleted = "The original message was deleted."
    static let unknown = "Original message isn't loaded."

    var title: String { "\(bumper) bumped a message" }

    var quote: String {
        guard originalId != nil else { return Self.deleted }
        if originalUnsent { return ChatUnsend.quote }
        guard let body, !body.isEmpty else { return Self.unknown }
        guard let sender else { return body }
        return "\(sender): \(body)"
    }

    /// The card's VoiceOver line, with the time from the bubble.
    func spoken(time: String) -> String {
        "\(title). \(quote), \(time)"
    }

    var hint: String {
        originalId == nil ? "" : "Shows the original message"
    }
}

/// How one message sits in the thread.
struct ChatBubble: Equatable {
    let entry: ChatEntry
    let mine: Bool
    /// First message of a run by the same sender. Shows the name and a quiet time.
    let startsGroup: Bool
    /// Last message of the run. Gets a little more space under it.
    let endsGroup: Bool
    let senderName: String
    let time: String
    /// Only on your own messages: Sending…, Not delivered, or Sent on your latest one.
    let caption: String?
    /// Only on the latest message in the thread, and only when someone read it.
    let seen: String?
    let reply: ChatReplyQuote?
    /// Set only for a bump (0032 `kind = 'bump'`): draw the bump card, not a bubble.
    var bump: ChatBumpCard? = nil

    /// Unsent (0036): draw the placeholder, no reactions, no reply quote.
    var unsent: Bool { entry.isUnsent }

    /// "You unsent a message" or "Message unsent".
    var placeholder: String { ChatUnsend.placeholder(mine: mine) }

    /// Your messages sit on the trailing side in the accent color; everyone
    /// else's on the leading side. Reactions and the picker follow the bubble.
    var side: ChatBubbleSide { mine ? .trailing : .leading }

    /// Someone else's run shows their name once, on its first message.
    var showsName: Bool { !mine && startsGroup }

    /// Their avatar sits beside the first message of the run, next to the name.
    var showsAvatar: Bool { showsName }

    var initial: String { ChatBubbleSide.initial(senderName) }
}

enum ChatBubbleSide: Equatable {
    case leading
    case trailing

    /// First letter of the name, upper-cased, for the avatar. "?" when blank.
    static func initial(_ name: String) -> String {
        guard let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first else { return "?" }
        return String(first).uppercased()
    }
}

/// Not Identifiable on purpose: the list iterates `ChatRowItem`, which stores
/// this identity, so it's worked out once per row build and never per diff.
enum ChatRow: Equatable {
    case day(key: String, label: String)
    case unread(count: Int)
    case message(ChatBubble)
    case spot(SpotCall)
    case session(PlaySession)
    case gameOn(GameOn)

    var identity: String {
        switch self {
        case .day(let key, _): "day-\(key)"
        case .unread: "unread-divider"
        case .message(let bubble): "message-\(bubble.entry.id.uuidString)"
        case .spot(let call): "spot-\(call.id.uuidString)"
        case .session(let session): "session-\(session.id.uuidString)"
        case .gameOn(let call): "gameon-\(call.id.uuidString)"
        }
    }
}

/// A thread row with its identity worked out once, when the row is built. The
/// list's ForEach reads `id` for every row on every diff; as a computed string
/// (interpolating a UUID each time) it was the top cost in a profile of the
/// list, ahead of layout itself.
///
/// The row itself sits behind one class reference, so copying an item is a
/// string and a pointer, not the whole bubble (entry, names, caption, seen line,
/// reply quote) or spot call (seats array): the lazy stack copies and destroys
/// every item each time it walks the ForEach (prefetch phases, preferences), and
/// 6f41b07's thread-groups profile had those copies as its two top frames, with
/// the reply quote's enum tag checks under them.
struct ChatRowItem: Identifiable, Equatable {
    let id: String
    private let storage: Storage
    var row: ChatRow { storage.row }

    init(_ row: ChatRow) {
        self.id = row.identity
        self.storage = Storage(row)
    }

    static func == (lhs: ChatRowItem, rhs: ChatRowItem) -> Bool {
        lhs.id == rhs.id && (lhs.storage === rhs.storage || lhs.storage.row == rhs.storage.row)
    }

    private final class Storage {
        let row: ChatRow
        init(_ row: ChatRow) { self.row = row }
    }
}

/// The thread's rows, built once per change of what they're made from (the
/// messages and calls, names, reads, the unread anchor, the viewer, and the
/// day, since separators say Today or Yesterday), not on every render of the
/// list. Not observable: reading or refilling it never asks for a render.
final class ChatRowMemo {
    private struct Key: Equatable {
        let items: [SpotThreadItem]
        let viewerId: UUID?
        let names: [UUID: String]
        let reads: [MemberRead]
        let unreadAnchor: UUID?
        let today: String
        let zone: String
        let locale: String
    }

    private var key: Key?
    private var cached: [ChatRowItem] = []
    /// How many times the rows were actually built.
    private(set) var builds = 0

    func rows(items: [SpotThreadItem], context: ChatThread.Context) -> [ChatRowItem] {
        let key = Key(
            items: items,
            viewerId: context.viewerId,
            names: context.names,
            reads: context.reads,
            unreadAnchor: context.unreadAnchor,
            today: context.clock.dayKey(context.now),
            zone: context.clock.calendar.timeZone.identifier,
            locale: context.clock.locale.identifier
        )
        if key == self.key { return cached }
        self.key = key
        cached = ChatThread.rows(items: items, context: context).map(ChatRowItem.init)
        builds += 1
        return cached
    }
}

/// Formats dates the way the thread shows them. The calendar's time zone and the
/// locale are injected so tests don't depend on the device.
struct ChatClock {
    var calendar: Calendar
    var locale: Locale

    static var current: ChatClock {
        ChatClock(calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    }

    /// "3:04 PM" in en_US. ICU's narrow no-break space becomes a plain space.
    func time(_ date: Date) -> String {
        format(date, template: "jmm")
    }

    /// Today, Yesterday, a weekday within the last week, then "Nov 3", then "Nov 3, 2025".
    func day(_ date: Date, now: Date) -> String {
        let start = calendar.startOfDay(for: date)
        let today = calendar.startOfDay(for: now)
        let days = calendar.dateComponents([.day], from: start, to: today).day ?? 0
        if days == 0 { return "Today" }
        if days == 1 { return "Yesterday" }
        if days > 1 && days < 7 { return format(date, template: "EEEE") }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return format(date, template: "MMMd")
        }
        return format(date, template: "yMMMd")
    }

    func dayKey(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    func sameDay(_ lhs: Date, _ rhs: Date) -> Bool {
        calendar.isDate(lhs, inSameDayAs: rhs)
    }

    private func format(_ date: Date, template: String) -> String {
        ChatFormatterCache.shared.formatter(template: template, calendar: calendar, locale: locale).string(from: date)
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }
}

/// One DateFormatter per template, locale, calendar and time zone. Building one
/// per message time on every render was a top cost of scrolling a long chat.
/// A change of locale, calendar or zone gets a new key, so a new formatter.
final class ChatFormatterCache: @unchecked Sendable {
    static let shared = ChatFormatterCache()
    private let lock = NSLock()
    private var formatters: [String: DateFormatter] = [:]
    private(set) var built = 0

    func formatter(template: String, calendar: Calendar, locale: Locale) -> DateFormatter {
        let key = [template, locale.identifier, "\(calendar.identifier)", calendar.timeZone.identifier].joined(separator: "|")
        lock.lock()
        defer { lock.unlock() }
        if let cached = formatters[key] { return cached }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        formatters[key] = formatter
        built += 1
        return formatter
    }
}

enum ChatThread {
    /// Messages by the same sender closer than this stay in one group.
    static let groupGap: TimeInterval = 5 * 60
    static let you = "You"
    static let unknownSender = "Player"

    struct Context {
        var viewerId: UUID?
        /// Display names by user id, from the squad roster.
        var names: [UUID: String]
        var reads: [MemberRead]
        /// First unread message when the chat opened. Frozen until you send.
        var unreadAnchor: UUID?
        var clock: ChatClock
        var now: Date
    }

    /// Thread rows: a day separator before each new day, the unread divider before
    /// the anchor, and messages grouped by sender and time. A spot card breaks a group.
    static func rows(items: [SpotThreadItem], context: Context) -> [ChatRow] {
        let messages = items.compactMap { item -> ChatEntry? in
            if case .message(let entry) = item { return entry }
            return nil
        }
        let latest = messages.last
        let latestMine = messages.last { $0.senderId == context.viewerId && $0.delivery == .sent && !$0.isUnsent }
        let seenLine = latest.flatMap { seen(for: $0, context: context) }
        let byId = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unreadCount = context.unreadAnchor.map { anchor in
            unreadMessages(from: anchor, in: messages, viewerId: context.viewerId)
        } ?? 0

        var rows: [ChatRow] = []
        var lastDay: Date?
        for (index, item) in items.enumerated() {
            let date = itemDate(item)
            if lastDay.map({ !context.clock.sameDay($0, date) }) ?? true {
                rows.append(.day(key: context.clock.dayKey(date), label: context.clock.day(date, now: context.now)))
            }
            lastDay = date
            switch item {
            case .spot(let call):
                rows.append(.spot(call))
            case .session(let session):
                rows.append(.session(session))
            case .gameOn(let call):
                rows.append(.gameOn(call))
            case .message(let entry):
                if entry.id == context.unreadAnchor, unreadCount > 0 {
                    rows.append(.unread(count: unreadCount))
                }
                let previous = index > 0 ? items[index - 1] : nil
                let next = index + 1 < items.count ? items[index + 1] : nil
                let starts = !continues(previous: previous, current: entry, clock: context.clock)
                    || entry.id == context.unreadAnchor
                let ends = next.map { item -> Bool in
                    guard case .message(let after) = item else { return true }
                    if after.id == context.unreadAnchor { return true }
                    return !continues(previous: .message(entry), current: after, clock: context.clock)
                } ?? true
                let mine = entry.senderId == context.viewerId
                let isLatest = entry.id == latest?.id
                let seen = isLatest && !entry.isUnsent ? seenLine : nil
                rows.append(.message(ChatBubble(
                    entry: entry,
                    mine: mine,
                    startsGroup: starts,
                    endsGroup: ends,
                    senderName: name(for: entry.senderId, context: context),
                    time: context.clock.time(entry.sentAt),
                    caption: mine && !entry.isUnsent ? caption(entry, isLatestMine: entry.id == latestMine?.id, hasSeenLine: seen != nil) : nil,
                    seen: seen,
                    reply: entry.kind == .bump || entry.isUnsent ? nil : entry.replyToId.map { replyId in
                        let original = byId[replyId]
                        return ChatReplyQuote(
                            id: replyId,
                            sender: original.map { name(for: $0.senderId, context: context) },
                            body: original.map(quoteText),
                            unsent: original?.isUnsent ?? false
                        )
                    },
                    bump: entry.kind == .bump && !entry.isUnsent ? ChatBump.card(for: entry, original: entry.bumpOfId.flatMap { byId[$0] }, context: context) : nil
                )))
            }
        }
        return rows
    }

    /// A message as a quote (reply banner, reply quote, bump card): its text, or
    /// "Photo" (with the caption) for a photo.
    static func quoteText(_ entry: ChatEntry) -> String {
        if entry.isUnsent { return ChatUnsend.quote }
        return entry.kind == .photo ? ChatPhotoCopy.quote(body: entry.body, count: entry.attachments.count) : entry.body
    }

    static func name(for userId: UUID, context: Context) -> String {
        if userId == context.viewerId { return you }
        return context.names[userId] ?? unknownSender
    }

    /// Same sender, same day, within the gap, and nothing else in between.
    static func continues(previous: SpotThreadItem?, current: ChatEntry, clock: ChatClock) -> Bool {
        guard case .message(let before) = previous else { return false }
        // A bump card stands on its own: it never joins a run, and nothing joins it.
        guard before.kind == .text, current.kind == .text else { return false }
        // A placeholder sits on its own too, so "Message unsent" never shares a
        // bubble run (or the name over it) with real messages.
        guard !before.isUnsent, !current.isUnsent else { return false }
        return before.senderId == current.senderId
            && clock.sameDay(before.sentAt, current.sentAt)
            && current.sentAt.timeIntervalSince(before.sentAt) < groupGap
            && current.sentAt >= before.sentAt
    }

    static func caption(_ entry: ChatEntry, isLatestMine: Bool, hasSeenLine: Bool) -> String? {
        switch entry.delivery {
        case .sending: return "Sending…"
        case .failed: return "Not delivered"
        case .sent: return isLatestMine && !hasSeenLine ? "Sent" : nil
        }
    }

    /// Who has read the latest message, not counting you or whoever sent it.
    /// Unsent messages and a server without read rows get no line, and neither
    /// does a render before you're known (your own read would be counted).
    static func seen(for entry: ChatEntry, context: Context) -> String? {
        guard entry.delivery == .sent, context.viewerId != nil else { return nil }
        let names = context.reads
            .filter { $0.userId != context.viewerId && $0.userId != entry.senderId && $0.lastReadAt >= entry.sentAt }
            .map { context.names[$0.userId] ?? unknownSender }
            .sorted()
        return seenLine(names)
    }

    static func seenLine(_ names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1: "Seen by \(names[0])"
        case 2: "Seen by \(names[0]) and \(names[1])"
        default: "Seen by \(names.count)"
        }
    }

    static func unreadMessages(from anchor: UUID, in messages: [ChatEntry], viewerId: UUID?) -> Int {
        guard let start = messages.firstIndex(where: { $0.id == anchor }) else { return 0 }
        return messages[start...].filter { $0.senderId != viewerId && $0.delivery == .sent }.count
    }

    static func unreadLabel(_ count: Int) -> String {
        count == 1 ? "1 unread message" : "\(count) unread messages"
    }

    private static func itemDate(_ item: SpotThreadItem) -> Date {
        switch item {
        case .message(let entry): entry.sentAt
        case .spot(let call): SpotThread.endedAt(call)
        case .session(let session): session.createdAt
        case .gameOn(let call): call.calledAt
        }
    }
}

/// Where the unread divider goes. Settled once when a squad's chat first loads, so
/// reading the chat doesn't make it jump away. Cleared when you send.
struct ChatUnreadMarker: Equatable {
    private(set) var anchor: UUID?
    private(set) var settled = false

    /// The first message from someone else after your read cursor, or nothing.
    static func firstUnread(in log: ChatLog, viewerId: UUID?) -> UUID? {
        guard let cursor = log.lastReadAt else { return nil }
        return log.ordered.first { entry in
            entry.senderId != viewerId && entry.delivery == .sent && entry.sentAt > cursor
        }?.id
    }

    mutating func settle(log: ChatLog, viewerId: UUID?) {
        guard !settled else { return }
        settled = true
        anchor = Self.firstUnread(in: log, viewerId: viewerId)
    }

    mutating func clear() {
        anchor = nil
        settled = true
    }

    mutating func reset() {
        anchor = nil
        settled = false
    }
}

/// One reaction chip under a message.
struct ChatReactionChip: Equatable, Identifiable {
    let tapback: Tapback
    let emoji: String
    let count: Int
    let mine: Bool

    var id: String { tapback.rawValue }

    /// "👍 2, you reacted" or "🔥 1".
    var spoken: String {
        mine ? "\(emoji) \(count), you reacted" : "\(emoji) \(count)"
    }

    var hint: String {
        mine ? "Removes your reaction" : "Adds your \(tapback.spoken) reaction"
    }
}

/// One emoji in the reaction picker.
struct ChatReactionOption: Equatable, Identifiable {
    let tapback: Tapback
    let emoji: String
    let selected: Bool

    var id: String { tapback.rawValue }

    var hint: String {
        selected ? "Removes your reaction" : "Reacts with \(tapback.spoken)"
    }
}

enum ChatReactions {
    /// Fixed order so chips don't jump around as counts change.
    static let order: [Tapback] = [.thumbs, .love, .laugh, .emphasize, .question, .game]

    static func chips(marks: [ReactionMark], messageId: UUID, viewerId: UUID?) -> [ChatReactionChip] {
        order.compactMap { tapback in
            let emoji = SquadReaction.emoji(for: tapback)
            let matching = marks.filter { $0.messageId == messageId && $0.emoji == emoji }
            guard !matching.isEmpty else { return nil }
            return ChatReactionChip(
                tapback: tapback,
                emoji: emoji,
                count: Set(matching.map(\.userId)).count,
                mine: matching.contains { $0.userId == viewerId }
            )
        }
    }

    /// The picker's emoji row. One reaction per person (ReactionBoard.toggle):
    /// your current one is selected, and picking it again takes it back.
    static func options(marks: [ReactionMark], messageId: UUID, viewerId: UUID?) -> [ChatReactionOption] {
        let yours = Set(marks.filter { $0.messageId == messageId && $0.userId == viewerId }.map(\.emoji))
        return order.map { tapback in
            let emoji = SquadReaction.emoji(for: tapback)
            return ChatReactionOption(tapback: tapback, emoji: emoji, selected: viewerId != nil && yours.contains(emoji))
        }
    }

    static func spoken(_ chips: [ChatReactionChip]) -> String? {
        guard !chips.isEmpty else { return nil }
        return "Reactions: " + chips.map { "\($0.tapback.spoken) \($0.count)" }.joined(separator: ", ")
    }
}

enum ChatSpeech {
    /// The bubble's VoiceOver line: who, what, and when. The reply quote, reaction
    /// chips, delivery caption, and seen line are their own elements right next to
    /// it, so they are not repeated here.
    static func bubble(_ bubble: ChatBubble) -> String {
        if bubble.unsent {
            return bubble.mine ? "\(bubble.placeholder), \(bubble.time)" : "\(bubble.senderName), \(bubble.placeholder), \(bubble.time)"
        }
        if let bump = bubble.bump { return bump.spoken(time: bubble.time) }
        if bubble.entry.kind == .photo {
            return ChatPhotoCopy.spoken(sender: bubble.senderName, body: bubble.entry.body, count: bubble.entry.attachments.count, time: bubble.time)
        }
        return "\(bubble.senderName), \(bubble.entry.body), \(bubble.time)"
    }
}

/// Identifiers and values the bump card and its jump expose (UI tests read them).
enum ChatBumpJump {
    static let cardIdentifier = "bump-card"
    /// The accessibility value on the original's bubble while it's outlined.
    static let highlightedValue = "Highlighted"
}

/// The squad chat's composer. Send is on only when there's something to send,
/// like Messenger: text that isn't just spaces, or photos (a caption is optional),
/// and not while picked photos are still being prepared.
enum ChatComposer {
    static func canSend(draft: String, photos: Int, preparing: Bool) -> Bool {
        if preparing { return false }
        if photos > 0 { return true }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Which haptic a chat moment gets. Few, and only where something changed that
/// you might not be looking at. Send itself taps on the button; a plain message
/// arriving is silent (that's what the push and the unread pill are for).
enum ChatFeedback {
    enum Event: Equatable, CaseIterable {
        /// Your message or bump was refused or couldn't go out.
        case sendFailed
        /// You added or took back a reaction.
        case reacted
        /// Your bump reached the server.
        case bumpSent
        /// The server said no to your bump (too soon, already bumped…).
        case bumpRefused
        /// Someone else's bump landed while the chat was open.
        case bumpArrived
    }

    enum Haptic: Equatable {
        case tap
        case selection
        case success
        case warning
    }

    static func haptic(for event: Event) -> Haptic {
        switch event {
        case .sendFailed, .bumpRefused: .warning
        case .reacted: .selection
        case .bumpSent: .success
        case .bumpArrived: .tap
        }
    }
}

/// Someone else's bump landing while you're in the chat. A bump is meant to get
/// attention, so the card that arrives live is outlined in the accent color for
/// a few seconds (and its accessibility value says New bump), with one light
/// haptic, instead of looking like any other row. Pure, so the rule is tested.
enum ChatBumpArrival {
    /// How long a fresh bump card stays outlined.
    static let seconds: TimeInterval = 6
    /// The card's accessibility value while it's outlined.
    static let freshValue = "New bump"

    /// Bumps by someone else that weren't in the chat before this read. Nothing
    /// counts until the chat's first load is done (history isn't news), and your
    /// own bump never does (you made it; it follows you to the bottom instead).
    static func fresh(incoming: [ChatEntry], known: Set<UUID>, viewerId: UUID?, chatWasLoaded: Bool) -> [UUID] {
        guard chatWasLoaded else { return [] }
        var seen = Set<UUID>()
        return incoming.compactMap { entry in
            guard entry.kind == .bump, entry.senderId != viewerId, entry.delivery == .sent,
                  !entry.isUnsent, !known.contains(entry.id), seen.insert(entry.id).inserted else { return nil }
            return entry.id
        }
    }

    /// The card's accessibility value: Highlighted wins (you just jumped to it),
    /// then New bump, then nothing.
    static func value(highlighted: Bool, fresh: Bool) -> String {
        if highlighted { return ChatBumpJump.highlightedValue }
        return fresh ? freshValue : ""
    }
}

/// Bumps (0032): the card, the body a bump row carries, and what the server's
/// refusals mean. Pure, so the rules are unit tested.
enum ChatBump {
    /// A bump row's body. Old builds (which don't know `kind`) show it as a plain
    /// message, so it says what happened; this build draws the card instead.
    static let bodyPrefix = "Bumped: "
    static let snippetLimit = 100

    static func body(original: String) -> String {
        bodyPrefix + snippet(original)
    }

    /// A bump's body for this original: a photo is quoted as "Photo".
    static func body(original: ChatEntry) -> String {
        body(original: ChatThread.quoteText(original))
    }

    /// Whitespace folded to single spaces, cut at `limit` characters (never inside
    /// an emoji) with an ellipsis.
    static func snippet(_ text: String, limit: Int = snippetLimit) -> String {
        let folded = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard folded.count > limit else { return folded }
        let cut = String(folded.prefix(limit - 1))
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The snippet a bump's body carries, or nil when it doesn't have one.
    static func snippet(inBody body: String) -> String? {
        guard body.hasPrefix(bodyPrefix) else { return nil }
        let rest = String(body.dropFirst(bodyPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    static func card(for entry: ChatEntry, original: ChatEntry?, context: ChatThread.Context) -> ChatBumpCard {
        ChatBumpCard(
            originalId: entry.bumpOfId,
            bumper: ChatThread.name(for: entry.senderId, context: context),
            sender: original.map { ChatThread.name(for: $0.senderId, context: context) },
            body: original.map(ChatThread.quoteText) ?? snippet(inBody: entry.body),
            originalUnsent: original?.isUnsent ?? false
        )
    }

    /// Only a delivered plain message can be bumped: not one still sending or
    /// failed (nobody else has it), and never a bump (no bump of a bump).
    static func canBump(_ entry: ChatEntry) -> Bool {
        entry.delivery == .sent && !entry.isUnsent && (entry.kind == .text || entry.kind == .photo)
    }

    /// Why the server said no to a bump. Each one is final for this attempt: the
    /// card comes out of the thread and a short line says why. Anything else (no
    /// network, a server error) leaves it as "Not delivered" with Retry, like any
    /// message.
    enum Refusal: Equatable {
        case tooSoon
        case recentlyBumped
        case bumpOfBump
        case originalMissing
        case unavailable

        var text: String {
            switch self {
            case .tooSoon: "You just bumped something. Try again in a minute."
            case .recentlyBumped: "That message was bumped in the last 10 minutes."
            case .bumpOfBump: "You can't bump a bump. Bump the original message."
            case .originalMissing: "That message isn't in this chat anymore."
            case .unavailable: ChatCapabilities.bumpsUnavailable
            }
        }
    }

    static func refusal(_ error: Error) -> Refusal? {
        guard let failure = error as? BackendFailure else { return nil }
        switch failure {
        case .notSetUp:
            return .unavailable
        case .rejected(let message):
            let text = message.lowercased()
            if text.contains("sq8_bump_user_cooldown") { return .tooSoon }
            if text.contains("sq8_bump_message_cooldown") { return .recentlyBumped }
            if text.contains("sq8_bump_of_bump") { return .bumpOfBump }
            if text.contains("sq8_bump_original_missing") { return .originalMissing }
            // A server without 0032: PostgREST can't find the column it was sent.
            let namesColumn = text.contains("'kind'") || text.contains("'bump_of_id'")
                || text.contains(".kind") || text.contains("bump_of_id")
            if namesColumn, text.contains("column") { return .unavailable }
            if text.contains("pgrst204") { return .unavailable }
            return nil
        default:
            return nil
        }
    }
}

/// Long-press actions for one message. Reply only when the server has `reply_to_id`;
/// Bump only when it has 0032's `kind` and `bump_of_id`.
enum ChatAction: Equatable, CaseIterable {
    case react
    case reply
    case bump
    case copy
    case retry
    /// 0036: your own delivered message, when the server has unsend.
    case unsend

    var title: String {
        switch self {
        case .react: "React"
        case .reply: "Reply"
        case .bump: "Bump"
        case .copy: "Copy"
        case .retry: "Retry sending"
        case .unsend: ChatUnsend.action
        }
    }

    /// A bump card offers only Retry (when it failed), or Unsend (yours, sent):
    /// it isn't a message to react to, reply to, copy, or bump again. An unsent
    /// placeholder offers nothing. Unsend only when the server has 0036 and
    /// `mine` (the caller's sender check) says it's yours.
    static func available(for entry: ChatEntry, repliesAvailable: Bool, bumpsAvailable: Bool = false, unsendAvailable: Bool = false, mine: Bool = false) -> [ChatAction] {
        if entry.isUnsent { return [] }
        let unsend = unsendAvailable && mine && entry.delivery == .sent
        if entry.kind == .bump {
            if entry.delivery == .failed { return [.retry] }
            return unsend ? [.unsend] : []
        }
        var actions: [ChatAction] = []
        if entry.delivery == .sent { actions.append(.react) }
        if entry.delivery == .sent, repliesAvailable { actions.append(.reply) }
        if bumpsAvailable, ChatBump.canBump(entry) { actions.append(.bump) }
        // A photo copies its caption; one without a caption has no text to copy.
        if entry.kind != .photo || ChatPhotoCopy.caption(body: entry.body) != nil { actions.append(.copy) }
        if entry.delivery == .failed { actions.append(.retry) }
        if unsend { actions.append(.unsend) }
        return actions
    }
}

/// What the server lets the chat do. Probed read-only; unknown means off.
struct ChatCapabilities: Equatable {
    var replies: Bool
    /// 0032 is there (`kind`, `bump_of_id`, and the bump guard).
    var bumps: Bool = false
    /// 0035's `attachments` and 0034's bucket are both there.
    var photos: Bool = false
    /// 0036's `deleted_at` (and with it `sq8_unsend_message`) is there.
    var unsend: Bool = false

    static let unknown = ChatCapabilities(replies: false, bumps: false, photos: false)
    static let repliesUnavailable = "Replies aren't set up on this server yet."
    static let bumpsUnavailable = "Bumps aren't set up on this server yet."
}

/// History load for the open squad.
enum ChatHistoryState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)

    static let loadingText = "Loading messages…"
    static let emptyText = "No messages yet. Say hi to the group."
    static let failedText = "Messages couldn't load."
    static let staleText = "Couldn't refresh messages. Showing what's here."
    static let notSetUpText = "Chat isn't set up on this server yet."

    enum Display: Equatable {
        case loading
        case empty
        case failed(String)
        /// A refresh failed but older messages are still on screen.
        case stale(String)
    }

    func display(hasMessages: Bool) -> Display? {
        switch self {
        case .idle:
            return nil
        case .loading:
            return hasMessages ? nil : .loading
        case .loaded:
            return hasMessages ? nil : .empty
        case .failed(let reason):
            return hasMessages ? .stale(Self.staleText) : .failed(reason)
        }
    }

    static func failure(_ error: Error) -> ChatHistoryState {
        if let failure = error as? BackendFailure, case .notSetUp = failure {
            return .failed(notSetUpText)
        }
        return .failed(failedText)
    }
}

/// The floating button that brings you back to the newest message.
enum ChatJump {
    static func shows(pinned: Bool, hasMessages: Bool) -> Bool {
        !pinned && hasMessages
    }

    /// `bumper` is who sent the newest unread bump: the pill says so, since a
    /// bump is someone asking for attention, not just one more message.
    static func label(newCount: Int, bumper: String? = nil) -> String {
        let jump: String = switch newCount {
        case 0: "Jump to latest"
        case 1: "1 new message, jump to latest"
        default: "\(newCount) new messages, jump to latest"
        }
        guard let bumper else { return jump }
        return "\(bumper) bumped a message, \(jump.prefix(1).lowercased() + jump.dropFirst())"
    }

    static func title(newCount: Int, bumper: String? = nil) -> String {
        if let bumper { return "\(bumper) bumped" }
        return newCount == 0 ? "Latest" : "\(newCount) new"
    }
}

/// Where the reaction chips and the emoji row wrap (the ChipFlow layout). Pure,
/// so the sizing rules are unit tested.
///
/// Built once per layout update from each chip's ideal size, so a parent that
/// asks for sizes many times (stacks probe at zero, at infinity and at the real
/// width) never re-measures a chip.
///
/// Every answer is an honest size for that proposal. The first version answered
/// a zero-width probe (a stack asking "how narrow can you get?") with the whole
/// single row: at AX5 the six-emoji row then claimed a minimum wider than the
/// screen while its real size at the screen's width wrapped to two rows. On the
/// Mac (35b486f) opening or closing that row hung the main thread inside one
/// SwiftUI layout transaction (stack, flexible-frame and lazy-stack measuring,
/// ChipFlow itself already cached) for minutes.
struct ChipFlowGeometry: Equatable {
    let sizes: [CGSize]
    let spacing: CGFloat

    /// Measures each chip exactly once.
    init(count: Int, spacing: CGFloat, measure: (Int) -> CGSize) {
        self.sizes = (0..<count).map(measure)
        self.spacing = spacing
    }

    /// Chip indices per row, filled greedily. No width (an ideal-size probe) or an
    /// infinite one is a single row; zero puts every chip on its own row. A chip
    /// wider than the width still gets a row to itself.
    func rows(width: CGFloat?) -> [[Int]] {
        guard !sizes.isEmpty else { return [] }
        guard let width, width.isFinite else { return [Array(sizes.indices)] }
        var rows: [[Int]] = [[]]
        var used: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            let next = used == 0 ? size.width : used + spacing + size.width
            if used > 0, next > width {
                rows.append([index])
                used = size.width
            } else {
                rows[rows.count - 1].append(index)
                used = next
            }
        }
        return rows
    }

    func rowWidth(_ row: [Int]) -> CGFloat {
        row.map { sizes[$0].width }.reduce(0, +) + spacing * CGFloat(max(row.count - 1, 0))
    }

    func rowHeight(_ row: [Int]) -> CGFloat {
        row.map { sizes[$0].height }.max() ?? 0
    }

    /// As wide as the widest row (so a parent stack can put it on either side) and
    /// as tall as the rows. Never wider than the width unless one chip is.
    func size(width: CGFloat?) -> CGSize {
        let rows = rows(width: width)
        let height = rows.map(rowHeight).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: rows.map(rowWidth).max() ?? 0, height: height)
    }
}

/// Which stack holds the thread's rows. Pure, so the choice is unit tested.
///
/// At accessibility text sizes the thread is a plain (non-lazy) VStack. Only a
/// row or two fits on screen there, so laziness saves little, and the lazy stack
/// is where the AX5 reactions hang lives: opening or closing the emoji row grew
/// one row by a few 44 pt rows of emoji, and SwiftUI then spent minutes inside a
/// single `LazyStack.place` (`ForEachList.applyNodes`, `measureEstimates`)
/// with no app code running (see app/docs/known-issues.md). Most likely the lazy
/// placement doesn't settle when AX5 rows are far taller than its estimates. A
/// VStack has no estimates and no lazy placement: every row is measured exactly. The thread is bounded
/// by the pages loaded (`ChatOlderPaging.pageSize` per page). Default and
/// larger non-accessibility sizes keep the lazy stack, unchanged.
enum ChatListStack {
    static func isLazy(accessibilitySize: Bool) -> Bool {
        !accessibilitySize
    }
}

// Swipe right on a message bubble to reply to it, like Messenger. The rules
// here are pure (which way a drag goes, how far the bubble follows, when a
// release replies), so they're unit tested on Linux; the gesture is
// ChatSwipeReplyGesture in Screens/LiveSessionView.swift.

enum ChatSwipeReply {
    /// Which way a drag turned out to go. Decided once, early, and kept for the
    /// rest of the drag, so a diagonal scroll never turns into a swipe.
    enum Axis: Equatable {
        case undecided
        case horizontal
        case vertical
    }

    /// Movement (pt) before the axis is decided.
    static let decideAfter: CGFloat = 10
    /// The horizontal part must be at least this many times the vertical part
    /// for the drag to count as a swipe. A 45° drag is a scroll.
    static let horizontalRatio: CGFloat = 1.5
    /// How far right (pt) the bubble must be pulled for a release to reply.
    static let trigger: CGFloat = 56
    /// The bubble stops following past this (pt), with resistance before it.
    static let maxOffset: CGFloat = 80

    /// Decide the axis from the drag's translation so far. Only a rightward drag
    /// can be a swipe-to-reply; leftward and mostly vertical drags are left to
    /// the scroll view.
    static func axis(dx: CGFloat, dy: CGFloat, current: Axis = .undecided) -> Axis {
        guard current == .undecided else { return current }
        let ax = abs(dx)
        let ay = abs(dy)
        guard max(ax, ay) >= decideAfter else { return .undecided }
        if dx > 0, ax >= ay * horizontalRatio { return .horizontal }
        return .vertical
    }

    /// How far the bubble moves right for a horizontal drag. Follows the finger
    /// up to the trigger, then resists, never past `maxOffset`. Leftward is 0.
    static func offset(dx: CGFloat, axis: Axis) -> CGFloat {
        guard axis == .horizontal, dx > 0 else { return 0 }
        if dx <= trigger { return dx }
        return min(trigger + (dx - trigger) * 0.35, maxOffset)
    }

    /// A release replies only after a horizontal swipe pulled past the trigger,
    /// and only when the message can be replied to (the same check as the
    /// long-press Reply).
    static func replies(dx: CGFloat, axis: Axis, canReply: Bool) -> Bool {
        canReply && axis == .horizontal && dx >= trigger
    }

    /// 0…1: how far the reply arrow has come in (full at the trigger).
    static func progress(offset: CGFloat) -> CGFloat {
        guard offset > 0 else { return 0 }
        return min(offset / trigger, 1)
    }
}
