import Foundation

// @mentions in group chat. Pure Foundation so the same rules compile and run
// in the Linux harness. The composer asks for an active trailing `@` query,
// filters the group's members, and inserts `@DisplayName `. Bubbles parse
// `@DisplayName` spans and compose them with ChatLinks so a message that
// holds both a mention and a URL keeps every character and both treatments.

/// Someone who can be mentioned: a group member's id and the name the chat shows.
struct ChatMentionPerson: Equatable, Identifiable {
    let id: UUID
    let displayName: String
}

/// An in-progress `@` query at the end of the composer draft.
struct ChatMentionQuery: Equatable {
    /// UTF-16 index of the `@`.
    let at: Int
    /// Text after the `@`, which may be empty right after `@` is typed.
    let text: String
}

/// One `@DisplayName` in a sent message.
struct ChatMentionSpan: Equatable {
    let range: NSRange
    let memberId: UUID
    let displayName: String
    /// Exactly as written in the message, including the `@`.
    let text: String
}

/// A message body split into plain, link, and mention runs, in order.
struct ChatBodyRun: Equatable {
    let text: String
    let link: ChatLink?
    let mention: ChatMentionSpan?
}

enum ChatMentions {
    /// Display names are capped at 40; a longer trailing token is not a query.
    static let maxQueryLength = 40
    /// A group holds at most this many people, including you.
    static let memberLimit = 8

    static let pickerIdentifier = "chat-mention-picker"

    static func optionIdentifier(for id: UUID) -> String {
        "chat-mention-option-\(id.uuidString.lowercased())"
    }

    /// The trailing `@` query, or nil when `@` is missing, sits inside an email
    /// or URL, the query has a newline, or the token is too long.
    static func activeQuery(in draft: String) -> ChatMentionQuery? {
        guard !draft.isEmpty else { return nil }
        let ns = draft as NSString
        let length = ns.length
        var index = length - 1
        while index >= 0 {
            let unit = ns.character(at: index)
            if unit == 0x0A || unit == 0x0D { return nil }
            if unit == 0x40 { // @
                guard isMentionStart(at: index, in: ns) else { return nil }
                let queryLength = length - index - 1
                guard queryLength <= maxQueryLength else { return nil }
                let text = queryLength == 0 ? "" : ns.substring(from: index + 1)
                return ChatMentionQuery(at: index, text: text)
            }
            index -= 1
        }
        return nil
    }

    /// Other members whose display name matches the query. Empty query (just
    /// `@`) returns everyone else, name order, then id.
    static func candidates(
        query: String,
        members: [ChatMentionPerson],
        viewerId: UUID?
    ) -> [ChatMentionPerson] {
        let others = members
            .filter { $0.id != viewerId }
            .filter { !$0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let matched: [ChatMentionPerson]
        if query.isEmpty {
            matched = others
        } else {
            matched = others.filter { matches($0.displayName, query: query) }
        }
        return Array(sorted(matched).prefix(memberLimit))
    }

    static func candidates(
        in draft: String,
        members: [ChatMentionPerson],
        viewerId: UUID?
    ) -> [ChatMentionPerson] {
        guard let query = activeQuery(in: draft) else { return [] }
        return candidates(query: query.text, members: members, viewerId: viewerId)
    }

    /// Replaces the active `@query` with `@DisplayName ` and keeps the text before `@`.
    static func insert(displayName: String, into draft: String) -> String {
        guard let query = activeQuery(in: draft) else { return draft }
        let ns = draft as NSString
        let prefix = ns.substring(to: query.at)
        return prefix + "@" + displayName + " "
    }

    /// Every valid `@DisplayName` in `body`. Longer names win, so `Alex P.`
    /// matches before `Alex`. Emails and URLs never produce a span.
    static func spans(in body: String, members: [ChatMentionPerson]) -> [ChatMentionSpan] {
        guard !body.isEmpty, !members.isEmpty else { return [] }
        let ns = body as NSString
        let length = ns.length
        let ranked = members
            .filter { !$0.displayName.isEmpty }
            .sorted { lhs, rhs in
                let left = (lhs.displayName as NSString).length
                let right = (rhs.displayName as NSString).length
                if left != right { return left > right }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        var found: [ChatMentionSpan] = []
        var taken = IndexSet()
        var index = 0
        while index < length {
            if ns.character(at: index) == 0x40, isMentionStart(at: index, in: ns) {
                if let span = match(at: index, in: ns, members: ranked) {
                    let spanRange = span.range.location..<(span.range.location + span.range.length)
                    if !taken.intersects(integersIn: spanRange) {
                        taken.formUnion(IndexSet(integersIn: spanRange))
                        found.append(span)
                        index = span.range.location + span.range.length
                        continue
                    }
                }
            }
            index += 1
        }
        return found
    }

    static func mentionsViewer(body: String, viewerId: UUID, members: [ChatMentionPerson]) -> Bool {
        spans(in: body, members: members).contains { $0.memberId == viewerId }
    }

    /// Link runs from `ChatLinkDetector`, with mention spans marked on the
    /// leftover plain text. Joining `text` rebuilds `body`. A mention never
    /// splits a link, so URLs stay tappable and offsets stay intact.
    static func runs(in body: String, members: [ChatMentionPerson]) -> [ChatBodyRun] {
        let linkRuns = ChatLinkDetector.runs(in: body)
        guard !linkRuns.isEmpty else { return [] }
        let mentions = spans(in: body, members: members)
        var result: [ChatBodyRun] = []
        var cursor = 0
        for run in linkRuns {
            let runLength = (run.text as NSString).length
            let runRange = NSRange(location: cursor, length: runLength)
            if run.link != nil {
                result.append(ChatBodyRun(text: run.text, link: run.link, mention: nil))
            } else {
                result.append(contentsOf: split(plain: run, runRange: runRange, body: body, mentions: mentions))
            }
            cursor += runLength
        }
        if cursor < (body as NSString).length {
            result.append(ChatBodyRun(text: (body as NSString).substring(from: cursor), link: nil, mention: nil))
        }
        return result
    }

    // MARK: Matching

    static func matches(_ displayName: String, query: String) -> Bool {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        if name.range(of: query, options: [.caseInsensitive, .anchored]) != nil { return true }
        for word in name.split(whereSeparator: { $0.isWhitespace }) {
            if String(word).range(of: query, options: [.caseInsensitive, .anchored]) != nil { return true }
        }
        return false
    }

    private static func sorted(_ people: [ChatMentionPerson]) -> [ChatMentionPerson] {
        people.sorted { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// `@` may start a mention at the beginning of the text, after whitespace,
    /// or after opening punctuation. A letter, digit, or `/` before it is an
    /// email or a URL, not a mention.
    private static func isMentionStart(at index: Int, in ns: NSString) -> Bool {
        if index == 0 { return true }
        let previous = ns.character(at: index - 1)
        if isWhitespace(previous) { return true }
        return isOpeningPunctuation(previous)
    }

    private static func match(at index: Int, in ns: NSString, members: [ChatMentionPerson]) -> ChatMentionSpan? {
        let after = index + 1
        let remaining = ns.length - after
        guard remaining > 0 else { return nil }
        for member in members {
            let name = member.displayName as NSString
            let nameLength = name.length
            guard nameLength > 0, nameLength <= remaining else { continue }
            let written = ns.substring(with: NSRange(location: after, length: nameLength))
            guard written.compare(member.displayName, options: [.caseInsensitive]) == .orderedSame else { continue }
            let end = after + nameLength
            guard isMentionEnd(at: end, in: ns) else { continue }
            let range = NSRange(location: index, length: 1 + nameLength)
            return ChatMentionSpan(
                range: range,
                memberId: member.id,
                displayName: member.displayName,
                text: ns.substring(with: range)
            )
        }
        return nil
    }

    /// After the name: end of text, whitespace, or punctuation. A letter or
    /// digit means the token is longer than this name (`@Alexander`).
    private static func isMentionEnd(at index: Int, in ns: NSString) -> Bool {
        if index >= ns.length { return true }
        let next = ns.character(at: index)
        if isWhitespace(next) { return true }
        return !isWordCharacter(next)
    }

    private static func split(
        plain run: ChatTextRun,
        runRange: NSRange,
        body: String,
        mentions: [ChatMentionSpan]
    ) -> [ChatBodyRun] {
        let ns = body as NSString
        let overlapping = mentions.filter { span in
            NSIntersectionRange(span.range, runRange).length == span.range.length
        }
        guard !overlapping.isEmpty else {
            return [ChatBodyRun(text: run.text, link: nil, mention: nil)]
        }
        var result: [ChatBodyRun] = []
        var cursor = runRange.location
        let end = runRange.location + runRange.length
        for span in overlapping {
            if span.range.location > cursor {
                let gap = NSRange(location: cursor, length: span.range.location - cursor)
                result.append(ChatBodyRun(text: ns.substring(with: gap), link: nil, mention: nil))
            }
            result.append(ChatBodyRun(text: span.text, link: nil, mention: span))
            cursor = span.range.location + span.range.length
        }
        if cursor < end {
            result.append(ChatBodyRun(text: ns.substring(with: NSRange(location: cursor, length: end - cursor)), link: nil, mention: nil))
        }
        return result
    }

    private static func isWhitespace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x0C
    }

    private static func isOpeningPunctuation(_ unit: unichar) -> Bool {
        switch unit {
        case 0x28, 0x5B, 0x7B, 0x3C, 0x22, 0x27, 0x201C, 0x2018: // ( [ { < " ' “ ‘
            return true
        default:
            return false
        }
    }

    private static func isWordCharacter(_ unit: unichar) -> Bool {
        if unit >= 0x30 && unit <= 0x39 { return true }
        if unit >= 0x41 && unit <= 0x5A { return true }
        if unit >= 0x61 && unit <= 0x7A { return true }
        if unit == 0x5F { return true }
        guard let scalar = UnicodeScalar(unit) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}
