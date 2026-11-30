import Foundation

// Unsend (chat polish D, 0036). The sender takes a message back for everyone.
// The server keeps the row (so replies, bumps, read markers and the thread's
// order stay put), stamps `deleted_at`, and clears the content: the body, any
// photos, the snippet a bump of it carries, and its reactions. Every build
// that knows `deleted_at` draws a placeholder; older builds read the server's
// fixed body, "Message unsent".
//
// Time limit: none. Messenger lets you unsend at any age, and in a group of
// friends the reason to unsend (a wrong photo, a typo'd address, a message in
// the wrong chat) doesn't expire. The confirm says others may already have
// seen it, which is the honest limit.

enum ChatUnsend {
    /// What the server writes into the row's body (old builds show it as text).
    static let serverBody = "Message unsent"
    /// What it writes into a bump of the message (old builds show it on the card).
    static let serverBumpBody = "Bumped: Message unsent"

    static let placeholderMine = "You unsent a message"
    static let placeholderTheirs = "Message unsent"
    /// A reply quote or bump card whose original was unsent.
    static let quote = "Message unsent"

    static let action = "Unsend"
    static let confirmTitle = "Unsend this message?"
    static let confirmMessage = "It will be removed for everyone in the group. Some people may have already seen it."
    static let confirmButton = "Unsend"
    static let keepButton = "Keep"

    static let unavailable = "Unsend isn't set up on this server yet."
    static let failed = "Couldn't unsend. Check your connection and try again."
    static let notYours = "You can only unsend your own messages."
    static let gone = "That message isn't in this chat anymore."

    /// No limit (see the header). Kept as a value so a later limit is one change
    /// here and one in 0036, not a hunt.
    static let timeLimit: TimeInterval? = nil

    static let placeholderIdentifier = "unsent-placeholder"

    static func placeholder(mine: Bool) -> String {
        mine ? placeholderMine : placeholderTheirs
    }

    /// Your own delivered message (any kind: text, photo, bump), not already unsent.
    /// One still sending or failed has nothing on the server to take back.
    static func canUnsend(_ entry: ChatEntry, viewerId: UUID?, now: Date = Date()) -> Bool {
        guard let viewerId, entry.senderId == viewerId else { return false }
        guard entry.delivery == .sent, !entry.isUnsent else { return false }
        if let timeLimit, now.timeIntervalSince(entry.sentAt) > timeLimit { return false }
        return true
    }

    enum Refusal: Equatable {
        /// No 0036 on the server: Unsend hides.
        case unavailable
        case notSender
        case notFound

        var text: String {
            switch self {
            case .unavailable: ChatUnsend.unavailable
            case .notSender: ChatUnsend.notYours
            case .notFound: ChatUnsend.gone
            }
        }
    }

    /// A refusal is final for this attempt. Nil means it may work later (no
    /// network, a server error): the message stays as it was and says so.
    static func refusal(_ error: Error) -> Refusal? {
        guard let failure = error as? BackendFailure else { return nil }
        switch failure {
        case .notSetUp:
            return .unavailable
        case .rejected(let message):
            let text = message.lowercased()
            if text.contains("sq8_unsend_not_sender") { return .notSender }
            if text.contains("sq8_unsend_not_found") { return .notFound }
            if text.contains("pgrst202") || (text.contains("sq8_unsend_message") && text.contains("could not find")) {
                return .unavailable
            }
            return nil
        default:
            return nil
        }
    }

    /// 0036's answer: `{"id": "...", "deleted_at": "<timestamptz>", "already": bool}`.
    static func deletedAt(fromRPC data: Data) -> Date? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stamp = object["deleted_at"] as? String else { return nil }
        return BackendJSON.parse(stamp) ?? postgresStamp(stamp)
    }

    /// Postgres' own text form ("2026-11-29 23:10:05.123456+00"), in case the
    /// RPC's jsonb carries it instead of ISO 8601.
    static func postgresStamp(_ text: String) -> Date? {
        var iso = text.replacingOccurrences(of: " ", with: "T")
        if let plus = iso.range(of: "[+-]\\d{2}$", options: .regularExpression) {
            iso.replaceSubrange(plus, with: iso[plus] + ":00")
        }
        return BackendJSON.parse(iso)
    }
}
