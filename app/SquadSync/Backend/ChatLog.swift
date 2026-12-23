import Foundation

enum Delivery: Equatable {
    case sending
    case sent
    case failed
}

/// What a row in sq8_messages is (0032 `kind`). Rows from before 0032, and
/// every row an old build sends, are `.text`.
enum MessageKind: String, Codable, Equatable {
    case text
    /// "Name bumped a message": a new row that points at an earlier one
    /// (`bump_of_id`) and shows as a card that jumps back to it.
    case bump
    /// 0035: one to four photos (`attachments`), with an optional caption as
    /// the body. Builds without photos read it as text and show the body.
    case photo
}

struct ChatEntry: Equatable, Identifiable {
    let id: UUID
    let senderId: UUID
    var body: String
    var sentAt: Date
    var delivery: Delivery
    /// The message this one replies to (0014 `reply_to_id`). Nil when it isn't a reply.
    var replyToId: UUID? = nil
    /// The server's own `sent_at` text, kept for the older-page cursor. Nil for
    /// local sends until the server's copy arrives.
    var serverStamp: String? = nil
    /// 0032 `kind`. `.text` unless this row is a bump.
    var kind: MessageKind = .text
    /// 0032 `bump_of_id`: the message a bump points at. Nil for a text row, and
    /// for a bump whose original was deleted after it was bumped.
    var bumpOfId: UUID? = nil
    /// 0035 `attachments`: the photos on a `.photo` row, in order. Empty otherwise.
    var attachments: [ChatAttachment] = []
    /// 0036 `deleted_at`: set once the sender unsent it. Its body and photos are
    /// gone (the server cleared them), so it draws as "Message unsent".
    var deletedAt: Date? = nil

    var isUnsent: Bool { deletedAt != nil }
}

struct ChatLog: Equatable {
    private(set) var entries: [ChatEntry] = [] {
        didSet { ordered = Self.sorted(entries) }
    }
    private(set) var lastReadAt: Date?

    /// Oldest first (time, then id). Sorted once per change to the thread, not on
    /// every read: the list reads it on every render and scroll change.
    private(set) var ordered: [ChatEntry] = []

    static func sorted(_ entries: [ChatEntry]) -> [ChatEntry] {
        entries.sorted { lhs, rhs in
            if lhs.sentAt != rhs.sentAt { return lhs.sentAt < rhs.sentAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    func unreadCount(viewerId: UUID) -> Int {
        entries.filter { entry in
            entry.senderId != viewerId && entry.delivery == .sent && isUnread(entry)
        }.count
    }

    /// Who sent the newest unread bump (someone else's, not unsent), for the
    /// jump pill: "Jordan bumped". Nil when there's no unread bump.
    func unreadBumper(viewerId: UUID) -> UUID? {
        ordered.last { entry in
            entry.kind == .bump && entry.senderId != viewerId && entry.delivery == .sent
                && !entry.isUnsent && isUnread(entry)
        }?.senderId
    }

    mutating func beginSend(id: UUID, senderId: UUID, body: String, now: Date, replyToId: UUID? = nil, kind: MessageKind = .text, bumpOfId: UUID? = nil, attachments: [ChatAttachment] = []) {
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].delivery = .sending
            return
        }
        entries.append(ChatEntry(id: id, senderId: senderId, body: body, sentAt: now, delivery: .sending, replyToId: replyToId, kind: kind, bumpOfId: bumpOfId, attachments: attachments))
    }

    mutating func markSent(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].delivery = .sent
    }

    mutating func markFailed(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].delivery = .failed
    }

    /// Retry keeps the same id. A second insert of that id is the same message.
    mutating func retry(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].delivery = .sending
    }

    /// A send that was still in flight when the app was killed or the process
    /// lost the task. Rows the server already confirmed stay sent.
    mutating func markInterruptedSendsFailed(except inFlight: Set<UUID> = []) {
        for index in entries.indices where entries[index].delivery == .sending && !inFlight.contains(entries[index].id) {
            entries[index].delivery = .failed
        }
    }

    /// Server rows and our own echo share an id. One row remains, marked sent.
    mutating func ingest(_ remote: [ChatEntry]) {
        // One assignment at the end, so a 50-row page sorts once.
        var updated = entries
        var index = Dictionary(updated.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in remote {
            if let at = index[item.id] {
                updated[at].body = item.body
                updated[at].sentAt = item.sentAt
                updated[at].delivery = .sent
                if let reply = item.replyToId { updated[at].replyToId = reply }
                // A read that didn't select `kind` says .text; it never turns a
                // bump back into a plain message. The server's bump_of_id wins
                // (nil once the original is deleted).
                if item.kind == .bump {
                    updated[at].kind = .bump
                    updated[at].bumpOfId = item.bumpOfId
                }
                // Same for photos: a read without `attachments` never strips them.
                if item.kind == .photo, !item.attachments.isEmpty {
                    updated[at].kind = .photo
                    updated[at].attachments = item.attachments
                }
                if let stamp = item.serverStamp { updated[at].serverStamp = stamp }
                // Unsent is final: a later read that didn't select `deleted_at` (or
                // one from before the unsend) never brings the content back.
                if let gone = item.deletedAt ?? updated[at].deletedAt {
                    updated[at] = ChatLog.unsent(updated[at], at: gone)
                }
            } else {
                var stored = item
                stored.delivery = .sent
                if let gone = item.deletedAt { stored = ChatLog.unsent(stored, at: gone) }
                index[item.id] = updated.count
                updated.append(stored)
            }
        }
        entries = updated
    }

    /// A full refresh of the same squad merges. Switching squads drops the previous thread, including unconfirmed sends for that squad.
    mutating func adopt(replacingSquad: Bool, history: [ChatEntry]) {
        if replacingSquad {
            entries = []
            lastReadAt = nil
        }
        ingest(history)
    }

    /// The cursor only moves forward. A slower refresh must not mark a seen message unread again.
    mutating func markRead(at date: Date) {
        if let lastReadAt, date <= lastReadAt { return }
        lastReadAt = date
    }

    /// An unsent message read back from disk after a relaunch. Shown as failed
    /// unless the thread already has that id (the server took it before the kill).
    mutating func restoreUnsent(_ entry: ChatEntry) {
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        var restored = entry
        restored.delivery = .failed
        entries.append(restored)
    }

    mutating func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    /// Unsend confirmed by the server (or seen in a read or realtime update):
    /// the row stays where it was and becomes a placeholder. Idempotent.
    mutating func markUnsent(id: UUID, at date: Date) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let gone = entries[index].deletedAt ?? date
        entries[index] = Self.unsent(entries[index], at: gone)
    }

    /// The entry with its content dropped locally too, so nothing on this
    /// device (copy, quote, VoiceOver, photo viewer) can still show it.
    /// Kind and bump_of_id stay: a bump keeps its place in the bump limits.
    static func unsent(_ entry: ChatEntry, at date: Date) -> ChatEntry {
        var gone = entry
        gone.deletedAt = date
        gone.body = ""
        gone.attachments = []
        gone.delivery = .sent
        return gone
    }

    private func isUnread(_ entry: ChatEntry) -> Bool {
        guard let lastReadAt else { return true }
        return entry.sentAt > lastReadAt
    }
}

enum RealtimeLink: Equatable {
    case connecting
    case connected
    case reconnecting
    case down

    /// Poll only after the socket has failed or dropped. Connecting still has the launch fetch.
    var polls: Bool {
        switch self {
        case .down, .reconnecting:
            true
        case .connecting, .connected:
            false
        }
    }

    var notice: String? {
        switch self {
        case .connecting:
            "Connecting to live chat."
        case .connected:
            nil
        case .reconnecting:
            "Reconnecting…"
        case .down:
            "Live chat is down. Messages are checked every few seconds."
        }
    }
}

struct ScrollSample: Equatable {
    var offset: CGFloat
    var content: CGFloat
    var viewport: CGFloat
}

enum ChatFollow {
    static let slack: CGFloat = 48

    static func distanceFromBottom(_ sample: ScrollSample) -> CGFloat {
        sample.content - sample.viewport - sample.offset
    }

    static func isAtBottom(_ sample: ScrollSample) -> Bool {
        guard sample.viewport > 1 else { return true }
        return distanceFromBottom(sample) <= slack
    }

    /// Content growing does not change the offset, so a pinned reader stays pinned.
    /// Moving toward the bottom does not unpin mid-animation. Moving up does.
    static func pinned(previous: Bool, oldOffset: CGFloat, sample: ScrollSample) -> Bool {
        guard sample.content > 1, sample.viewport > 1 else { return previous }
        let delta = sample.offset - oldOffset
        if abs(delta) < 0.5 { return previous }
        if delta > 0 { return isAtBottom(sample) || previous }
        return isAtBottom(sample)
    }

    static func scrolls(pinned: Bool, ownSend: Bool) -> Bool {
        pinned || ownSend
    }
}

enum ChatSeed {
    static let squadId = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
    static let otherId = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
    static let messageId = UUID(uuidString: "00000000-0000-0000-0000-00000000A001")!

    static func rowIdentifier(for id: UUID) -> String {
        "message-row-\(token(for: id))"
    }

    /// The id part shared by a message's row, bubble, and reaction identifiers.
    static func token(for id: UUID) -> String {
        id == messageId ? "seed-1" : id.uuidString
    }

    /// Identifier on the bubble itself (just the colored shape, not the row):
    /// `chat.bubble.<id>.start` when it opens a sender group (and so carries the
    /// name header), `.continues` when it continues the one above. Never spoken.
    static func bubbleIdentifier(for id: UUID, startsGroup: Bool) -> String {
        "chat.bubble.\(token(for: id)).\(startsGroup ? "start" : "continues")"
    }

    /// Identifier on the row of reaction chips under a bubble.
    static func reactionsIdentifier(for id: UUID) -> String {
        "chat.reactions.\(token(for: id))"
    }
}

enum ChatBackfill {
    static func apply(_ log: inout ChatLog, history: [ChatEntry]) {
        log.ingest(history)
    }

    static func missing(in log: ChatLog, history: [ChatEntry]) -> [ChatEntry] {
        let ids = Set(log.entries.map(\.id))
        return history.filter { !ids.contains($0.id) }
    }
}

enum RequestNoise {
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return true }
        if let failure = error as? BackendFailure, case .rejected(let message) = failure {
            let text = message.lowercased()
            return text == "cancelled" || text == "canceled" || text.contains("-999")
        }
        return false
    }
}

enum OutboundSend {
    enum Result: Equatable {
        case sent
        case staySending
        case failed
    }

    /// Sent only when a stored row matches. An empty insert is not a failure until the follow-up read misses.
    static func result(receipt: SendReceipt?, error: Error?) -> Result {
        if let error {
            if RequestNoise.isCancellation(error) { return .staySending }
            return .failed
        }
        switch receipt {
        case .stored:
            return .sent
        case .missing, nil:
            return .failed
        }
    }
}

/// A send that goes through proves the connection and the session work again.
/// The line a failed send left behind (or the session-level "Reconnecting…")
/// clears; anything else the user is reading stays.
enum SendRecovery {
    static func status(afterSuccess current: String, sendFailure: String?) -> String {
        if current == SessionFailurePolicy.reconnecting { return "" }
        if let sendFailure, !sendFailure.isEmpty, current == sendFailure { return "" }
        return current
    }
}

/// The connection line at the top of the chat. A foreground resume sets its
/// own note ("Reconnecting…") while it refreshes; otherwise the socket's link
/// notice shows.
enum ConnectionRecovery {
    /// `reconnecting` is the app's own proof it's offline (a request just failed
    /// for want of a connection), so the banner shows even before the socket notices.
    static func header(resumeNote: String, link: RealtimeLink, reconnecting: Bool = false) -> String? {
        if !resumeNote.isEmpty { return resumeNote }
        if reconnecting { return SessionFailurePolicy.reconnecting }
        return link.notice
    }

    /// A proven round-trip (a delivered send, a poll or refresh that came back,
    /// the channel joining again) ends "Reconnecting…". Before this, only a
    /// delivered send cleared the status line, and nothing cleared the resume
    /// note, so a resume that ran while offline left it at the top for good.
    static func resumeNote(afterProof current: String) -> String {
        current == SessionFailurePolicy.reconnecting ? "" : current
    }

    static func status(afterProof current: String) -> String {
        current == SessionFailurePolicy.reconnecting ? "" : current
    }
}

enum HistoryMerge {
    /// A fetch for a squad we have already left must not be written into the new thread.
    static func accepts(requestSquad: UUID, loadedSquad: UUID?) -> Bool {
        requestSquad == loadedSquad
    }
}

enum MembershipPrompt {
    static let transfer = InviteProblem.ownerMustTransfer.message

    static func shows(selected: UUID?) -> Bool { selected == nil }

    static func status(afterSelecting current: String) -> String {
        current == transfer ? "" : current
    }
}

enum LeaveAvailabilityCopy {
    static func line(isOwner: Bool, leaveShown: Bool) -> String? {
        guard !leaveShown else { return nil }
        if isOwner {
            return "Leave isn't available on this server yet. You can still remove a member."
        }
        return "Only the owner can remove a member. You can't leave on your own."
    }
}

enum ChatCatchUp {
    /// Returning to the bottom, or tapping New messages, is the reader catching up.
    static func requests(becamePinned: Bool, tappedNewMessages: Bool) -> Bool {
        becamePinned || tappedNewMessages
    }

    /// The New messages pill is only for a reader who is still scrolled up.
    static func hidesNewMessages(pinned: Bool) -> Bool { pinned }
}

enum LeaveProbe {
    /// Only a missing function hides Leave. Any other response means the RPC is there.
    static func available(status: Int, body: String) -> Bool {
        if status == 404 { return false }
        let text = body.lowercased()
        if text.contains("pgrst202") || text.contains("could not find the function") { return false }
        return true
    }
}

enum ReadAdvance {
    /// Arriving over the socket is not the same as the reader being at the bottom.
    static func catchesUp(pinned: Bool) -> Bool { pinned }

    /// Where catching up moves your read cursor, or nil to leave it alone.
    ///
    /// - Nothing until the chat's first load has settled the unread divider: that
    ///   load reads your cursor from the server, and a catch-up that wrote first
    ///   (the app turning active at launch, before the history landed) moved the
    ///   cursor to "now", so the divider never showed and the unread messages were
    ///   marked read unseen.
    /// - Never past the newest message that's loaded: the cursor says what you've
    ///   seen, and anything sent after it isn't on screen yet. Was `max(now, newest)`.
    /// - Never behind the cursor you already have (from the server or this device).
    static func cursor(pinned: Bool, unreadSettled: Bool, newestLoaded: Date?, current: Date?) -> Date? {
        guard catchesUp(pinned: pinned), unreadSettled, let newestLoaded else { return nil }
        guard let current else { return newestLoaded }
        return max(newestLoaded, current)
    }
}

struct ReceiptBook: Equatable {
    var reads: [MemberRead]

    mutating func apply(_ read: MemberRead) {
        if let index = reads.firstIndex(where: { $0.userId == read.userId }) {
            guard read.lastReadAt > reads[index].lastReadAt else { return }
            reads[index] = read
        } else {
            reads.append(read)
        }
    }
}

enum MessageSpeech {
    static func row(body: String, delivery: Delivery) -> String {
        switch delivery {
        case .sending: "\(body), sending"
        case .sent: body
        case .failed: "\(body), failed. Retry sending."
        }
    }
}

struct ReactionMark: Equatable {
    let messageId: UUID
    let userId: UUID
    let emoji: String
}

enum ReactionChange: Equatable {
    case insert(String)
    case remove(String)
}

struct ReactionBoard: Equatable {
    private(set) var marks: [ReactionMark] = []

    mutating func replace(with marks: [ReactionMark]) {
        self.marks = marks
    }

    mutating func add(_ mark: ReactionMark) {
        guard !marks.contains(mark) else { return }
        marks.append(mark)
    }

    mutating func remove(_ mark: ReactionMark) {
        marks.removeAll { $0 == mark }
    }

    /// Every reaction on one message (it was unsent: 0036 deletes them too).
    mutating func removeAll(messageId: UUID) {
        guard marks.contains(where: { $0.messageId == messageId }) else { return }
        marks.removeAll { $0.messageId == messageId }
    }

    /// One tapback per person. The same emoji removes it. A different emoji replaces it.
    mutating func toggle(messageId: UUID, userId: UUID, emoji: String) -> [ReactionChange] {
        let mine = marks.filter { $0.messageId == messageId && $0.userId == userId }
        if mine.contains(where: { $0.emoji == emoji }) {
            marks.removeAll { $0.messageId == messageId && $0.userId == userId && $0.emoji == emoji }
            return [.remove(emoji)]
        }
        var changes: [ReactionChange] = []
        for old in mine {
            marks.removeAll { $0.messageId == messageId && $0.userId == userId && $0.emoji == old.emoji }
            changes.append(.remove(old.emoji))
        }
        marks.append(ReactionMark(messageId: messageId, userId: userId, emoji: emoji))
        changes.append(.insert(emoji))
        return changes
    }
}

enum SquadReaction {
    static func emoji(for tapback: Tapback) -> String {
        switch tapback {
        case .thumbs: "👍"
        case .laugh: "😂"
        case .emphasize: "🔥"
        case .love: "❤️"
        case .question: "😮"
        case .game: "🎮"
        }
    }

    static func tapback(for emoji: String) -> Tapback? {
        switch emoji {
        case "👍": .thumbs
        case "😂": .laugh
        case "🔥": .emphasize
        case "❤️": .love
        case "😮": .question
        case "🎮": .game
        default: nil
        }
    }
}

enum Receipts {
    static func seenNames(messageSentAt: Date, reads: [(id: UUID, name: String, at: Date)], viewerId: UUID) -> [String] {
        reads
            .filter { $0.id != viewerId && $0.at >= messageSentAt }
            .map(\.name)
            .sorted()
    }
}

enum MembershipChange {
    static func note(beforeId: UUID?, beforeCount: Int, afterId: UUID?, afterCount: Int) -> String {
        if let beforeId, beforeId == afterId, beforeCount == afterCount {
            return "You're already in this group."
        }
        return "Joined."
    }
}

enum InviteProblem: Error, Equatable {
    case expired
    case revokedOrUnknown
    case full
    case alreadyInASquad
    case ownsSquadWithMembers
    case notOwner
    case ownerMustTransfer
    case notInSquad
    case alreadyLeft
    case signedOut
    /// Server without 0029: only the owner can make a link until it's updated.
    case memberInvitesNotSetUp
    case other(String)

    var message: String {
        switch self {
        case .expired:
            "This invite has expired."
        case .revokedOrUnknown:
            "That code isn't valid, or it was revoked."
        case .full:
            "That group is full (8)."
        case .alreadyInASquad:
            "You're already in a group."
        case .ownsSquadWithMembers:
            "You own a group that still has members."
        case .notOwner:
            "Only the owner can make an invite."
        case .ownerMustTransfer:
            "Choose the next owner before you leave."
        case .notInSquad:
            "You're not in a group."
        case .alreadyLeft:
            "You already left this group."
        case .signedOut:
            "Sign in again before leaving."
        case .memberInvitesNotSetUp:
            "Only the owner can make an invite until the server is updated."
        case .other(let text):
            text
        }
    }

    static func from(serverCode: String) -> InviteProblem {
        switch serverCode {
        case "expired": .expired
        case "invalid": .revokedOrUnknown
        case "full": .full
        case "already_in_squad": .alreadyInASquad
        case "owns_squad_with_members": .ownsSquadWithMembers
        case "not_owner": .notOwner
        case "not_member": .notInSquad
        case "owner_must_transfer": .ownerMustTransfer
        case "not_in_squad": .notInSquad
        case "already_left": .alreadyLeft
        case "signed_out": .signedOut
        default: .other(serverCode)
        }
    }
}

/// DEBUG `-SQ8NetworkFault` on the mock backend. Mock chat has no socket, so its
/// link used to sit at `.down` and the header said "Live chat is down" for good.
/// With the switch armed the link is simulated like the live socket: connected
/// while online, reconnecting once the fault is on, and connected again only after
/// a proven round trip (a poll, send or retry that came back), as on the live path.
enum SimulatedLink {
    static func start(offline: Bool) -> RealtimeLink {
        offline ? .reconnecting : .connected
    }

    /// Turning the fault on drops the link; turning it off waits for proof.
    static func faultChanged(offline: Bool, current: RealtimeLink) -> RealtimeLink {
        offline ? .reconnecting : current
    }

    static func afterProof(_ current: RealtimeLink) -> RealtimeLink {
        current == .reconnecting ? .connected : current
    }
}
