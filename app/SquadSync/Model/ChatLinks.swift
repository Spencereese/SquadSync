import Foundation

// Tappable links in messages (chat polish D). Web addresses, email addresses
// and phone numbers become links. The detector is a small set of regular
// expressions rather than NSDataDetector so the same code runs (and is tested)
// in the Linux harness, and so what counts as a link is written down here.
//
// Safety: only https/http (opened in an in-app Safari view), mailto and tel
// are ever produced. Nothing is fetched to build a preview: the card under a
// message is drawn from the address itself (see ChatLinkCard), so a link
// someone sends can't learn your IP address or that you read it.

enum ChatLinkKind: String, Equatable {
    case web
    case email
    case phone
}

struct ChatLink: Equatable, Identifiable {
    let kind: ChatLinkKind
    /// Exactly as written in the message.
    let text: String
    /// https://…, mailto:…, or tel:…
    let url: URL

    var id: String { url.absoluteString }

    /// What the card and its button say: the real host for a web link (so
    /// "https://bank.com@evil.example" shows evil.example), the address, or the number.
    var display: String {
        switch kind {
        case .web:
            let host = (url.host ?? text).lowercased()
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        case .email, .phone:
            return text
        }
    }

    /// The rest of a web link after the host, for the card's second line.
    var detail: String? {
        guard kind == .web else { return nil }
        var rest = url.path
        if let query = url.query, !query.isEmpty { rest += "?" + query }
        guard rest.count > 1 else { return nil }
        return rest.count > 60 ? String(rest.prefix(59)) + "…" : rest
    }

    var spoken: String {
        switch kind {
        case .web: "Link, \(display)"
        case .email: "Email, \(display)"
        case .phone: "Phone number, \(display)"
        }
    }

    var hint: String {
        switch kind {
        case .web: "Opens in Safari"
        case .email: "Writes an email"
        case .phone: "Calls this number"
        }
    }

    var symbol: String {
        switch kind {
        case .web: "safari"
        case .email: "envelope"
        case .phone: "phone"
        }
    }
}

/// A message body split into plain runs and link runs, in order.
struct ChatTextRun: Equatable {
    let text: String
    let link: ChatLink?
}

enum ChatLinkDetector {
    /// Bodies longer than this are only scanned this far (messages are short).
    static let scanLimit = 4000
    /// Link buttons under one message.
    static let cardLimit = 3

    static func links(in text: String) -> [ChatLink] {
        runs(in: text).compactMap(\.link)
    }

    /// The links under a message as buttons: the first `cardLimit`, one per address.
    static func cards(in text: String) -> [ChatLink] {
        var seen = Set<String>()
        var result: [ChatLink] = []
        for link in links(in: text) where seen.insert(link.id).inserted {
            result.append(link)
            if result.count == cardLimit { break }
        }
        return result
    }

    static func runs(in text: String) -> [ChatTextRun] {
        guard !text.isEmpty else { return [] }
        let scanned = text.count > scanLimit ? String(text.prefix(scanLimit)) : text
        let ns = scanned as NSString
        var matches: [(NSRange, ChatLink)] = []
        var taken = IndexSet()
        for (kind, regex) in patterns {
            for match in regex.matches(in: scanned, range: NSRange(location: 0, length: ns.length)) {
                var range = match.range
                if kind == .web { range = trimmed(range, in: ns) }
                guard range.length > 0 else { continue }
                let span = IndexSet(integersIn: range.location..<(range.location + range.length))
                guard !taken.intersects(integersIn: range.location..<(range.location + range.length)) else { continue }
                let written = ns.substring(with: range)
                guard let link = make(kind, written) else { continue }
                taken.formUnion(span)
                matches.append((range, link))
            }
        }
        matches.sort { $0.0.location < $1.0.location }
        var result: [ChatTextRun] = []
        var cursor = 0
        for (range, link) in matches {
            if range.location > cursor {
                result.append(ChatTextRun(text: ns.substring(with: NSRange(location: cursor, length: range.location - cursor)), link: nil))
            }
            result.append(ChatTextRun(text: link.text, link: link))
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            result.append(ChatTextRun(text: ns.substring(from: cursor), link: nil))
        }
        if scanned.count < text.count {
            result.append(ChatTextRun(text: String(text.dropFirst(scanned.count)), link: nil))
        }
        return result
    }

    // MARK: Patterns (order matters; see the list)

    private static let tlds = "com|net|org|io|gg|app|co|us|tv|dev|me|ly|xyz|ai|edu|gov|uk|ca|de|fm|to|info|biz|live|games|game|link|so|sh"

    private static let patterns: [(ChatLinkKind, NSRegularExpression)] = {
        func regex(_ pattern: String) -> NSRegularExpression {
            // The patterns are constants; a typo fails every test, not one user.
            try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
        let email = #"(?<![A-Za-z0-9._+\-])[A-Za-z0-9._+\-]+@(?:[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,24}(?![A-Za-z0-9\-])"#
        let schemed = #"(?<![A-Za-z0-9])https?://[^\s<>"'`]+"#
        let bare = #"(?<![A-Za-z0-9@./\-])(?:www\.)?(?:[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?\.)+(?:"# + tlds + #")(?::\d{2,5})?(?:/[^\s<>"'`]*)?(?![A-Za-z0-9@\-])"#
        let phone = #"(?<![\w+])(?:\+1[ .\-]?|1[ .\-])?(?:\(\d{3}\)[ .\-]?|\d{3}[ .\-]?)\d{3}[ .\-]?\d{4}(?![\w])|(?<![\w+])\+(?:[2-9]\d{0,2})[ .\-]?\d{2,4}(?:[ .\-]?\d{2,4}){2,3}(?![\w])"#
        // A written-out http(s) link first, whole (so "https://bank.com@evil.example"
        // is one web link to evil.example, not an email), then emails (so their
        // domain isn't also a web link), then bare domains, then numbers.
        return [
            (.web, regex(schemed)),
            (.email, regex(email)),
            (.web, regex(bare)),
            (.phone, regex(phone))
        ]
    }()

    /// Trailing punctuation belongs to the sentence, not the link, and a closing
    /// bracket only belongs to the link when the link opened it.
    private static func trimmed(_ range: NSRange, in text: NSString) -> NSRange {
        var length = range.length
        let pairs: [Character: Character] = [")": "(", "]": "[", "}": "{"]
        while length > 0 {
            let last = Character(text.substring(with: NSRange(location: range.location + length - 1, length: 1)))
            if ".,!?;:'\"…".contains(last) {
                length -= 1
                continue
            }
            if let open = pairs[last] {
                let body = text.substring(with: NSRange(location: range.location, length: length))
                let opens = body.filter { $0 == open }.count
                let closes = body.filter { $0 == last }.count
                if closes > opens {
                    length -= 1
                    continue
                }
            }
            break
        }
        return NSRange(location: range.location, length: length)
    }

    private static func make(_ kind: ChatLinkKind, _ written: String) -> ChatLink? {
        switch kind {
        case .web:
            let absolute = written.lowercased().hasPrefix("http://") || written.lowercased().hasPrefix("https://")
                ? written
                : "https://" + written
            guard let url = URL(string: absolute), let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = url.host, host.contains(".") else { return nil }
            return ChatLink(kind: .web, text: written, url: url)
        case .email:
            guard let url = URL(string: "mailto:" + written) else { return nil }
            return ChatLink(kind: .email, text: written, url: url)
        case .phone:
            let digits = written.filter { $0.isNumber }
            guard digits.count >= 10, digits.count <= 15 else { return nil }
            let dialed = (written.hasPrefix("+") ? "+" : "") + digits
            guard let url = URL(string: "tel:" + dialed) else { return nil }
            return ChatLink(kind: .phone, text: written, url: url)
        }
    }
}

/// Where a tapped link goes. Anything that isn't one of these is refused.
enum ChatLinkOpen: Equatable {
    /// https/http: an in-app Safari view (SFSafariViewController).
    case safari
    /// mailto/tel: handed to the system (Mail, Phone).
    case system
    case refuse

    static func target(for url: URL) -> ChatLinkOpen {
        switch url.scheme?.lowercased() {
        case "https", "http": .safari
        case "mailto", "tel": .system
        default: .refuse
        }
    }
}

/// A web link open in the in-app Safari view.
struct ChatSafariTarget: Identifiable, Equatable {
    let url: URL
    var id: String { url.absoluteString }
}
