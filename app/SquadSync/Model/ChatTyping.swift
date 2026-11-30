import Foundation

// Typing indicator (chat polish D). Pure rules, so they run in the Linux harness:
// when this device says "I'm typing" (throttled), how long someone else's signal
// lasts, and what the line over the composer says. Nothing here touches the
// network or a table: signals go over the squad's private Realtime broadcast
// channel (RealtimeClient, 0037) and live only in memory.

/// Outgoing signals. A start goes out on the first edit and then at most once
/// every `refresh` seconds while the text keeps changing; a stop goes out when
/// the text is cleared, on send, and when the app leaves the foreground. Nothing
/// goes out while you're not typing, so an idle composer costs nothing.
///
/// The throttle only counts starts that actually went out: an edit made while
/// the typing channel is down (not joined yet, reconnecting, or no 0037) records
/// nothing, so the first edit after the channel joins sends a start at once
/// instead of waiting out a refresh window for a start nobody received.
struct TypingSender: Equatable {
    /// At most one "typing" per this many seconds while you type.
    static let refresh: TimeInterval = 3

    enum Signal: Equatable {
        case start
        case stop
    }

    private(set) var active = false
    private(set) var lastStart: Date?

    /// The composer's text changed (a person edited it, not the app).
    /// `channelUp` is whether a signal returned now would really be sent.
    mutating func edited(_ text: String, now: Date, channelUp: Bool) -> Signal? {
        guard channelUp else {
            channelDown()
            return nil
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return stop() }
        // A clock that went backwards counts as time for a refresh.
        if active, let lastStart, now >= lastStart, now.timeIntervalSince(lastStart) < Self.refresh {
            return nil
        }
        active = true
        lastStart = now
        return .start
    }

    /// The channel went away (or never came up): whatever went out before is
    /// gone with it, so the next edit on a working channel starts fresh.
    mutating func channelDown() {
        active = false
        lastStart = nil
    }

    /// Send, clear, background, leaving the chat: one stop if a start went out.
    mutating func stop() -> Signal? {
        guard active else { return nil }
        active = false
        lastStart = nil
        return .stop
    }
}

/// Incoming signals. Someone shows as typing for `expiry` seconds after their
/// latest start; a stop, or a message from them, clears them at once. Only
/// people in the roster count, and never you.
struct TypingBoard: Equatable {
    /// A typer with no refresh for this long drops off (the sender refreshes every 3 s).
    static let expiry: TimeInterval = 5

    /// Each typer's latest signal.
    private(set) var seen: [UUID: Date] = [:]
    /// When each current typer started, so the line keeps its order as they refresh.
    private var since: [UUID: Date] = [:]

    mutating func receive(userId: UUID, typing: Bool, now: Date) {
        if typing {
            if let last = seen[userId], Self.live(last, now: now) {
                // Still typing: keep their place.
            } else {
                since[userId] = now
            }
            seen[userId] = now
        } else {
            clear(userId)
        }
    }

    /// Their message landed: they're done typing it.
    mutating func messageArrived(from userId: UUID) {
        clear(userId)
    }

    /// Drops everyone whose signal is older than `expiry`. True when it changed.
    @discardableResult
    mutating func prune(now: Date) -> Bool {
        let before = seen.count
        seen = seen.filter { Self.live($0.value, now: now) }
        since = since.filter { seen[$0.key] != nil }
        return seen.count != before
    }

    mutating func reset() {
        seen = [:]
        since = [:]
    }

    private mutating func clear(_ userId: UUID) {
        seen[userId] = nil
        since[userId] = nil
    }

    /// Who's typing now, in the order they started (so the line doesn't
    /// reshuffle as people refresh), without you and anyone outside the roster.
    func typers(now: Date, viewerId: UUID?, members: Set<UUID>) -> [UUID] {
        seen
            .filter { $0.key != viewerId && members.contains($0.key) && Self.live($0.value, now: now) }
            .map { (id: $0.key, start: since[$0.key] ?? $0.value) }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .map(\.id)
    }

    /// When the next typer would drop off, for one timer instead of polling.
    func nextExpiry(now: Date) -> Date? {
        seen.values.filter { Self.live($0, now: now) }.min().map { $0.addingTimeInterval(Self.expiry) }
    }

    private static func live(_ stamp: Date, now: Date) -> Bool {
        // A stamp from the future (clock skew) still expires `expiry` after it.
        now.timeIntervalSince(stamp) < expiry
    }
}

enum TypingCopy {
    static let identifier = "typing-indicator"

    /// "Alex is typing…", "Alex and Sam are typing…", "Several people are typing…".
    static func line(_ names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1: "\(names[0]) is typing…"
        case 2: "\(names[0]) and \(names[1]) are typing…"
        default: "Several people are typing…"
        }
    }

    /// The same, for VoiceOver, without the ellipsis.
    static func spoken(_ names: [String]) -> String? {
        line(names).map { String($0.dropLast()) }
    }
}

/// The broadcast payload: `{"user_id": "<uuid>", "typing": true|false}` under
/// event `typing`. Anything else is ignored.
enum TypingPayload {
    static let event = "typing"

    static func make(userId: UUID, typing: Bool) -> [String: Any] {
        ["user_id": userId.uuidString.lowercased(), "typing": typing]
    }

    static func parse(_ payload: [String: Any]) -> (userId: UUID, typing: Bool)? {
        guard let text = payload["user_id"] as? String, let id = UUID(uuidString: text),
              let typing = payload["typing"] as? Bool else { return nil }
        return (id, typing)
    }
}
