import Foundation

/// Messenger-style tap-a-bubble detail: tapping a text bubble reveals one quiet
/// line under it ("Today, 11:21 PM · Sent"); tapping it again hides the line, and
/// tapping another bubble moves it there. Pure rules, so tests don't need a device.
/// The words are about delivery and time only (no group names), so there is
/// nothing here for the copy check to trip on.
enum ChatBubbleTimestamp {
    /// `chat.bubble.timestamp.<token>`. Static text, never a button, so the
    /// `chat.bubble.<token>.start|continues` bubble lookups don't see it.
    static let identifierPrefix = "chat.bubble.timestamp."

    static func identifier(for id: UUID) -> String {
        identifierPrefix + ChatSeed.token(for: id)
    }

    /// Only a plain text message that hasn't been unsent. A photo's tap opens the
    /// viewer, a bump is a card, and an unsent placeholder has nothing to show.
    static func isRevealable(kind: MessageKind, unsent: Bool) -> Bool {
        kind == .text && !unsent
    }

    /// The next revealed message after a tap: the same one hides, another moves it.
    static func toggled(current: UUID?, tapped: UUID) -> UUID? {
        current == tapped ? nil : tapped
    }

    /// "Today, 11:21 PM" for anyone's message; yours adds how it went:
    /// "Today, 11:21 PM · Sent", "· Sending…", or "· Not delivered".
    static func label(sentAt: Date, delivery: Delivery, mine: Bool, now: Date, clock: ChatClock) -> String {
        let when = "\(clock.day(sentAt, now: now)), \(clock.time(sentAt))"
        guard mine else { return when }
        switch delivery {
        case .sending: return "\(when) · Sending…"
        case .sent: return "\(when) · Sent"
        case .failed: return "\(when) · Not delivered"
        }
    }

    /// What VoiceOver hears: the same words with a comma where the dot is.
    static func spoken(_ label: String) -> String {
        label.replacingOccurrences(of: " · ", with: ", ")
    }
}
