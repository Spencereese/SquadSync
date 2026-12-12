import Foundation

// In-chat search and the shared photos gallery. Pure rules over the messages
// already loaded in the chat: what matches a search, the snippet and the
// ranges to highlight in it, which photos are shared, and how they group by
// month. No UIKit or SwiftUI, so the Linux harness tests them.

/// The two tabs of the search and photos sheet.
enum ChatToolsTab: String, Identifiable, Equatable, CaseIterable {
    case search
    case photos

    var id: String { rawValue }

    var title: String {
        switch self {
        case .search: ChatSearchCopy.searchTab
        case .photos: ChatSearchCopy.photosTab
        }
    }
}

enum ChatSearchCopy {
    static let sheetTitle = "Search and photos"
    static let searchTab = "Search"
    static let photosTab = "Photos"
    static let close = "Done"
    static let fieldPlaceholder = "Search messages"
    static let clear = "Clear search"
    static let idleTitle = "Search messages"
    static let idleDetail = "Find a message by what it says or who sent it. This looks through the messages loaded in this chat."
    static let resultHint = "Opens this message in the chat"
    static let photosEmptyTitle = "No photos yet"
    static let photosEmptyDetail = "Photos shared in this chat show up here."
    static let photoHint = "Opens the photo"
    static let photoUnavailable = "Photo"
    /// Menu rows and the header button.
    static let menuSearch = "Search messages"
    static let menuPhotos = "Shared photos"
    static let searchHint = "Search this chat's messages"

    static func noMatchesTitle(_ query: String) -> String {
        "No matches for \u{201C}\(query.trimmingCharacters(in: .whitespacesAndNewlines))\u{201D}"
    }

    static let noMatchesDetail = "Check the spelling, or try a different word or a name."

    static func matchCount(_ count: Int) -> String {
        count == 1 ? "1 match" : "\(count) matches"
    }

    static func photoCount(_ count: Int) -> String {
        count == 1 ? "1 photo" : "\(count) photos"
    }
}

/// A snippet and where the search words sit in it, as Character offsets into `text`.
struct ChatSnippet: Equatable {
    var text: String
    var highlights: [Range<Int>]
}

struct ChatSearchResult: Equatable, Identifiable {
    let id: UUID
    let senderId: UUID
    let sender: String
    /// Where the search words sit in `sender`, as Character offsets.
    let senderHighlights: [Range<Int>]
    let sentAt: Date
    let snippet: ChatSnippet
    let isPhoto: Bool
}

enum ChatSearch {
    /// The longest preview a result shows, ellipses included.
    static let snippetLimit = 90
    /// Characters kept in front of the first match, so it isn't flush with the edge.
    static let leadContext = 24

    private static let folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// The search words: the query trimmed and split on spaces, repeats dropped.
    static func terms(_ query: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for word in query.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let term = String(word)
            if seen.insert(term.lowercased()).inserted { out.append(term) }
        }
        return out
    }

    /// What a message offers to a search, or nil when it isn't searchable: an
    /// unsent message has no words left, and a bump only repeats its original.
    /// A photo is searched by its caption and by the word "Photo".
    static func searchableText(_ entry: ChatEntry) -> String? {
        if entry.isUnsent { return nil }
        switch entry.kind {
        case .bump:
            return nil
        case .photo:
            return fold(ChatPhotoCopy.quote(body: entry.body, count: entry.attachments.count))
        case .text:
            let text = fold(entry.body)
            return text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : text
        }
    }

    /// Line breaks become spaces (one Character each), so a preview stays on a line.
    private static func fold(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    /// Newest first. Every search word has to appear in the message's words or in
    /// the sender's name, ignoring case and accents. Nothing for a blank query.
    static func results(entries: [ChatEntry], query: String, name: (UUID) -> String) -> [ChatSearchResult] {
        let words = terms(query)
        guard !words.isEmpty else { return [] }
        var out: [ChatSearchResult] = []
        for entry in entries {
            guard let text = searchableText(entry) else { continue }
            let sender = name(entry.senderId)
            let textRanges = words.map { occurrences(of: $0, in: text) }
            let nameRanges = words.map { occurrences(of: $0, in: sender) }
            let everyWordFound = zip(textRanges, nameRanges).allSatisfy { !$0.0.isEmpty || !$0.1.isEmpty }
            guard everyWordFound else { continue }
            out.append(ChatSearchResult(
                id: entry.id,
                senderId: entry.senderId,
                sender: sender,
                senderHighlights: merged(nameRanges.flatMap { $0 }),
                sentAt: entry.sentAt,
                snippet: snippet(text: text, highlights: merged(textRanges.flatMap { $0 })),
                isPhoto: entry.kind == .photo
            ))
        }
        return out.sorted { lhs, rhs in
            if lhs.sentAt != rhs.sentAt { return lhs.sentAt > rhs.sentAt }
            return lhs.id.uuidString > rhs.id.uuidString
        }
    }

    /// Every non-overlapping place `term` occurs in `text`, as Character offsets.
    static func occurrences(of term: String, in text: String) -> [Range<Int>] {
        guard !term.isEmpty, !text.isEmpty else { return [] }
        var out: [Range<Int>] = []
        var from = text.startIndex
        while from < text.endIndex, let found = text.range(of: term, options: folding, range: from..<text.endIndex) {
            guard found.upperBound > found.lowerBound else { break }
            let lower = text.distance(from: text.startIndex, to: found.lowerBound)
            let upper = text.distance(from: text.startIndex, to: found.upperBound)
            out.append(lower..<upper)
            from = found.upperBound
        }
        return out
    }

    /// Sorted, with overlapping and touching ranges joined.
    static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, range.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                out.append(range)
            }
        }
        return out
    }

    /// A one-line preview that keeps the first match in view. A long message is
    /// cut around it with an ellipsis on each cut side; highlights move with it.
    static func snippet(text: String, highlights: [Range<Int>], limit: Int = snippetLimit) -> ChatSnippet {
        let characters = Array(text)
        guard characters.count > limit else { return ChatSnippet(text: text, highlights: highlights) }
        let first = highlights.first?.lowerBound ?? 0
        var start = max(0, first - leadContext)
        let end = min(characters.count, start + limit)
        start = max(0, end - limit)
        let cutFront = start > 0
        let cutBack = end < characters.count
        let lead = cutFront ? 1 : 0
        let body = String(characters[start..<end])
        let shown = (cutFront ? "\u{2026}" : "") + body + (cutBack ? "\u{2026}" : "")
        var shifted: [Range<Int>] = []
        for range in highlights {
            let lower = max(range.lowerBound, start)
            let upper = min(range.upperBound, end)
            guard lower < upper else { continue }
            shifted.append((lower - start + lead)..<(upper - start + lead))
        }
        return ChatSnippet(text: shown, highlights: shifted)
    }

    /// "3:04 PM" today, otherwise "Yesterday, 3:04 PM", "Tuesday, 3:04 PM", "Nov 3, 3:04 PM".
    static func timeLabel(_ date: Date, now: Date, clock: ChatClock) -> String {
        if clock.sameDay(date, now) { return clock.time(date) }
        return clock.day(date, now: now) + ", " + clock.time(date)
    }

    /// The VoiceOver line for a result: who, when, what.
    static func spoken(_ result: ChatSearchResult, time: String) -> String {
        "\(result.sender), \(time), \(result.snippet.text)"
    }
}

// MARK: Shared photos

/// One photo in the gallery. A message with several photos is several items.
struct ChatGalleryItem: Equatable, Identifiable {
    let id: String
    let messageId: UUID
    let senderId: UUID
    let sender: String
    let sentAt: Date
    let path: String
    /// This photo's place in its message, and every photo path the message has
    /// (the full-screen viewer pages through them).
    let index: Int
    let messagePaths: [String]
    let caption: String?
}

struct ChatGallerySection: Equatable, Identifiable {
    let id: String
    let title: String
    let items: [ChatGalleryItem]
}

enum ChatMediaGallery {
    static let columns = 3

    /// Every photo in the chat, newest first (a message's own photos stay in order).
    /// Unsent messages are gone, and a photo that never went up has nothing to show.
    static func items(entries: [ChatEntry], name: (UUID) -> String) -> [ChatGalleryItem] {
        let photos = entries.filter { entry in
            entry.kind == .photo && !entry.isUnsent && entry.delivery != .failed && !entry.attachments.isEmpty
        }
        let newestFirst = photos.sorted { lhs, rhs in
            if lhs.sentAt != rhs.sentAt { return lhs.sentAt > rhs.sentAt }
            return lhs.id.uuidString > rhs.id.uuidString
        }
        var out: [ChatGalleryItem] = []
        for entry in newestFirst {
            let paths = entry.attachments.map(\.path)
            let caption = ChatPhotoCopy.caption(body: entry.body)
            let sender = name(entry.senderId)
            for (index, attachment) in entry.attachments.enumerated() {
                out.append(ChatGalleryItem(
                    id: "\(entry.id.uuidString.lowercased()).\(index)",
                    messageId: entry.id,
                    senderId: entry.senderId,
                    sender: sender,
                    sentAt: entry.sentAt,
                    path: attachment.path,
                    index: index,
                    messagePaths: paths,
                    caption: caption
                ))
            }
        }
        return out
    }

    /// By month, newest first: "This month", then "November", then "December 2025".
    static func sections(_ items: [ChatGalleryItem], now: Date, clock: ChatClock) -> [ChatGallerySection] {
        var sections: [ChatGallerySection] = []
        var currentKey: String?
        var bucket: [ChatGalleryItem] = []
        var title = ""
        func flush() {
            if let key = currentKey, !bucket.isEmpty {
                sections.append(ChatGallerySection(id: key, title: title, items: bucket))
            }
            bucket = []
        }
        for item in items {
            let parts = clock.calendar.dateComponents([.year, .month], from: item.sentAt)
            let key = "\(parts.year ?? 0)-\(parts.month ?? 0)"
            if key != currentKey {
                flush()
                currentKey = key
                title = monthTitle(item.sentAt, now: now, clock: clock)
            }
            bucket.append(item)
        }
        flush()
        return sections
    }

    static func monthTitle(_ date: Date, now: Date, clock: ChatClock) -> String {
        let calendar = clock.calendar
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        if sameYear && calendar.component(.month, from: date) == calendar.component(.month, from: now) {
            return "This month"
        }
        let template = sameYear ? "LLLL" : "yMMMM"
        return ChatFormatterCache.shared.formatter(template: template, calendar: calendar, locale: clock.locale).string(from: date)
    }

    /// What the full-screen viewer opens on for a tapped photo.
    static func viewerTarget(for item: ChatGalleryItem) -> ChatPhotoViewerTarget {
        ChatPhotoViewerTarget(messageId: item.messageId, paths: item.messagePaths, index: item.index)
    }

    /// "Alex, Yesterday, 3:04 PM": under the photo in the full-screen viewer.
    static func credit(_ item: ChatGalleryItem, now: Date, clock: ChatClock) -> String {
        "\(item.sender), \(ChatSearch.timeLabel(item.sentAt, now: now, clock: clock))"
    }

    /// The VoiceOver line for a thumbnail.
    static func spoken(_ item: ChatGalleryItem, now: Date, clock: ChatClock) -> String {
        let what = item.messagePaths.count > 1 ? "Photo \(item.index + 1) of \(item.messagePaths.count)" : "Photo"
        var line = "\(what) from \(credit(item, now: now, clock: clock))"
        if let caption = item.caption { line += ", \(caption)" }
        return line
    }
}
