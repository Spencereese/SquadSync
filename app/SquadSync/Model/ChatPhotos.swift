import Foundation

// Photo and screenshot sharing in the group chat (0034 + 0035). Pure rules:
// object paths, the attachment metadata a photo row carries, resize math, the
// sizes a photo takes in the thread, the copy (body, quotes, VoiceOver) and
// what the server's refusals mean. No UIKit, so the Linux harness tests them.

/// One photo on a message (an element of 0035's `sq8_messages.attachments`).
/// The object lives in the private `sq8-chat-media` bucket at `path`.
struct ChatAttachment: Codable, Equatable, Hashable {
    /// `<squad_id>/<message_id>/<index>.jpg`, lower-case ids.
    let path: String
    /// Pixel size of the uploaded JPEG (after the downscale).
    let width: Int
    let height: Int
    /// Size of the uploaded JPEG in bytes.
    let bytes: Int
    var mime: String = ChatPhotoPath.mime

    enum CodingKeys: String, CodingKey {
        case path, width, height, bytes, mime
    }
}

extension ChatAttachment {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        bytes = try container.decodeIfPresent(Int.self, forKey: .bytes) ?? 0
        mime = try container.decodeIfPresent(String.self, forKey: .mime) ?? ChatPhotoPath.mime
    }

    /// Width over height, 1 when either side is missing.
    var aspect: Double {
        guard width > 0, height > 0 else { return 1 }
        return Double(width) / Double(height)
    }
}

/// Where a photo is stored. One folder per message, so the storage policy can
/// tie every object to a group (first folder) and a message (second folder).
enum ChatPhotoPath {
    static let bucket = "sq8-chat-media"
    static let mime = "image/jpeg"
    /// Photos per message. 0035's trigger and 0034's path rule say the same.
    static let maxPhotos = 4
    /// The bucket's file size limit (0034). The encoder stays well under it.
    static let maxBytes = 5 * 1024 * 1024

    static func object(squadId: UUID, messageId: UUID, index: Int) -> String {
        "\(squadId.uuidString.lowercased())/\(messageId.uuidString.lowercased())/\(index).jpg"
    }

    static func attachments(squadId: UUID, messageId: UUID, photos: [ChatPhotoEncoded]) -> [ChatAttachment] {
        photos.prefix(maxPhotos).enumerated().map { index, photo in
            ChatAttachment(
                path: object(squadId: squadId, messageId: messageId, index: index),
                width: photo.width,
                height: photo.height,
                bytes: photo.jpeg.count
            )
        }
    }

    /// The same checks as 0035's trigger, so the mock server refuses what live would.
    /// Nil when fine, otherwise the server's error code.
    static func problem(squadId: UUID, messageId: UUID, attachments: [ChatAttachment]) -> String? {
        guard (1...maxPhotos).contains(attachments.count) else { return "sq8_photo_shape" }
        for (index, attachment) in attachments.enumerated() {
            guard attachment.path == object(squadId: squadId, messageId: messageId, index: index),
                  attachment.mime == mime,
                  (1...ChatPhotoSizing.maxStoredSide).contains(attachment.width),
                  (1...ChatPhotoSizing.maxStoredSide).contains(attachment.height),
                  (1...maxBytes).contains(attachment.bytes) else { return "sq8_photo_shape" }
        }
        return nil
    }

    /// Storage API answers for a bucket that isn't there.
    static func isMissingBucket(_ text: String) -> Bool {
        text.lowercased().contains("bucket not found")
    }

    /// Storage API answers for an object that's already there (a retry after the
    /// upload landed but the answer didn't). The bytes are the same: done.
    static func isDuplicate(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("already exists") || lower.contains("duplicate")
    }
}

/// A picked photo after the downscale and re-encode (`ChatPhotoEncoder`).
struct ChatPhotoEncoded: Equatable, Identifiable {
    let id: UUID
    let jpeg: Data
    let width: Int
    let height: Int

    init(id: UUID = UUID(), jpeg: Data, width: Int, height: Int) {
        self.id = id
        self.jpeg = jpeg
        self.width = width
        self.height = height
    }
}

/// Pixel and point math for photos.
enum ChatPhotoSizing {
    /// Long edge of an uploaded photo, in pixels.
    static let longEdge = 2048
    /// Largest side 0035 accepts (a little slack over `longEdge`).
    static let maxStoredSide = 8192
    /// JPEG quality for the re-encode.
    static let jpegQuality = 0.8

    /// The pixel size a picked image is scaled to: the long edge at most
    /// `longEdge`, the aspect ratio kept, never scaled up, never below 1 px.
    static func fitted(width: Int, height: Int, longEdge: Int = longEdge) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let long = max(width, height)
        guard long > longEdge else { return (width, height) }
        let scale = Double(longEdge) / Double(long)
        let w = max(1, Int((Double(width) * scale).rounded()))
        let h = max(1, Int((Double(height) * scale).rounded()))
        // Rounding can't push the long edge past the limit.
        return (min(w, longEdge), min(h, longEdge))
    }

    /// The aspect ratio a single photo is drawn at in the thread. Very tall
    /// screenshots and very wide panoramas are cropped to these limits so one
    /// photo never fills the screen or turns into a sliver.
    static let tallest = 9.0 / 16.0
    static let widest = 16.0 / 9.0

    static func displayAspect(_ attachment: ChatAttachment) -> Double {
        min(widest, max(tallest, attachment.aspect))
    }

    /// Point size of a single photo in a bubble at most `maxWidth` wide and
    /// `maxHeight` tall, at its (clamped) aspect ratio.
    static func single(_ attachment: ChatAttachment, maxWidth: Double, maxHeight: Double) -> (width: Double, height: Double) {
        let aspect = displayAspect(attachment)
        var width = maxWidth
        var height = width / aspect
        if height > maxHeight {
            height = maxHeight
            width = height * aspect
        }
        return (width.rounded(), height.rounded())
    }

    /// Several photos: 2 side by side, 3 or 4 in a 2-by-2 grid, square cells.
    static func gridColumns(count: Int) -> Int {
        count <= 1 ? 1 : 2
    }

    static func gridRows(count: Int) -> Int {
        count <= 2 ? 1 : 2
    }
}

/// What a photo message says, wherever it's shown as text.
enum ChatPhotoCopy {
    /// A photo row's body when it has no caption. Builds without photos (and
    /// anything else that reads only `body`) show this, so it says what it is.
    static let placeholderBody = "📷 Photo"
    /// Captions are short; the field stops here.
    static let captionLimit = 1000

    static func body(caption: String) -> String {
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? placeholderBody : String(trimmed.prefix(captionLimit))
    }

    /// The caption a photo row carries, nil when it's the placeholder.
    static func caption(body: String) -> String? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == placeholderBody ? nil : trimmed
    }

    /// "Photo", "3 photos", with the caption after a colon.
    static func quote(body: String, count: Int) -> String {
        let label = count > 1 ? "\(count) photos" : "Photo"
        guard let caption = caption(body: body) else { return label }
        return "\(label): \(caption)"
    }

    /// The VoiceOver line for a photo bubble: who, what, the caption, and when.
    static func spoken(sender: String, body: String, count: Int, time: String) -> String {
        let what = count > 1 ? "\(count) photos" : "Photo"
        if let caption = caption(body: body) {
            return "\(sender), \(what), \(caption), \(time)"
        }
        return "\(sender), \(what), \(time)"
    }

    static let unavailable = "Photos aren't set up on this server yet."
    static let notSentUnavailable = "Photos aren't set up on this server yet, so that photo wasn't sent."
    static let tooMany = "You can send up to 4 photos at a time."
    static let unreadable = "That photo couldn't be opened. Try another one."
    static let missingLocal = "That photo isn't on this phone anymore. Pick it again."
    static let addLabel = "Add photos"
    static let captionPlaceholder = "Add a caption"
    static let loadFailed = "Photo didn't load. Tap to try again."
    static let saved = "Saved to Photos"
    static let saveDenied = "Allow SquadSync to add photos in Settings."
    static let saveFailed = "That photo didn't save."

    /// "Uploading…" for one photo, "Uploading 2 of 3…" for several.
    static func uploading(done: Int, total: Int) -> String {
        total > 1 ? "Uploading \(min(done + 1, total)) of \(total)…" : "Uploading…"
    }
}

/// One photo message's upload, from the first byte to the message insert.
struct ChatPhotoUpload: Equatable {
    enum Phase: Equatable {
        /// Photos are going up. `done` of `total` are stored.
        case uploading
        /// Every photo is stored; the message row is being written.
        case finishing
        /// Something failed. Retry picks up after the photos already stored.
        case failed
    }

    var phase: Phase
    let total: Int
    /// Indices already stored in the bucket. Retry skips them.
    var stored: Set<Int> = []

    var done: Int { stored.count }

    /// 0...1 for the progress ring. The message insert is the last step.
    var fraction: Double {
        guard total > 0 else { return 0 }
        switch phase {
        case .finishing: return 1
        default: return Double(done) / Double(total)
        }
    }

    /// Spoken and shown percent.
    var percent: Int { Int((fraction * 100).rounded()) }

    mutating func markStored(_ index: Int) {
        stored.insert(index)
    }

    /// Indices still to upload, in order.
    var pending: [Int] { (0..<total).filter { !stored.contains($0) } }

    /// Uploads whose message is now sent, so their progress can go.
    static func finished(_ ids: [UUID], delivery: (UUID) -> Delivery?) -> [UUID] {
        ids.filter { delivery($0) == .sent }
    }
}

/// Why a photo send stopped.
enum ChatPhotoRefusal: Equatable {
    /// No bucket or no `attachments` column: the photo can't be sent at all.
    case unavailable
    /// The server didn't find the uploaded files (they went missing, or the
    /// upload never landed). Retry uploads them again.
    case uploadMissing
    /// The row didn't pass 0035's shape checks. Not something a retry fixes.
    case shape

    static func from(_ error: Error) -> ChatPhotoRefusal? {
        guard let failure = error as? BackendFailure else { return nil }
        switch failure {
        case .notSetUp:
            return .unavailable
        case .rejected(let message):
            let text = message.lowercased()
            if text.contains("sq8_photo_upload_missing") { return .uploadMissing }
            if text.contains("sq8_photo_shape") { return .shape }
            if ChatPhotoPath.isMissingBucket(text) { return .unavailable }
            let namesColumn = text.contains("'attachments'") || text.contains(".attachments")
            if namesColumn, text.contains("column") { return .unavailable }
            if text.contains("sq8_messages_kind") { return .unavailable }
            return nil
        default:
            return nil
        }
    }
}

/// Signed URLs for private objects, reused until shortly before they expire.
struct ChatSignedURLCache {
    /// How long a signed URL is asked for.
    static let lifetime: TimeInterval = 60 * 60
    /// A URL this close to expiring is signed again.
    static let margin: TimeInterval = 5 * 60

    private var entries: [String: (url: URL, expires: Date)] = [:]

    func url(for path: String, now: Date) -> URL? {
        guard let entry = entries[path], entry.expires.timeIntervalSince(now) > Self.margin else { return nil }
        return entry.url
    }

    mutating func store(_ url: URL, for path: String, signedAt: Date) {
        entries[path] = (url, signedAt.addingTimeInterval(Self.lifetime))
    }

    mutating func forget(_ path: String) {
        entries[path] = nil
    }

    /// The paths in `paths` that need signing now.
    func missing(_ paths: [String], now: Date) -> [String] {
        paths.filter { url(for: $0, now: now) == nil }
    }

    /// The storage API's `signedURL` is relative to `/storage/v1`.
    static func absolute(base: URL, signed: String) -> URL? {
        if signed.hasPrefix("http://") || signed.hasPrefix("https://") { return URL(string: signed) }
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        let tail = signed.hasPrefix("/") ? signed : "/" + signed
        return URL(string: text + "/storage/v1" + tail)
    }
}

/// One photo's load in the thread.
enum ChatPhotoLoad: Equatable {
    case loading
    case loaded
    case failed
}

extension ChatPhotoLoad {
    /// The bubble's accessibility value: every photo loaded, any still loading,
    /// or any that didn't load (failed wins, so it's never hidden).
    static func summary(_ loads: [ChatPhotoLoad?]) -> String {
        if loads.contains(where: { $0 == .failed }) { return "Didn't load" }
        if loads.isEmpty || loads.contains(where: { $0 != .loaded }) { return "Loading" }
        return "Loaded"
    }
}

/// What the full-screen viewer shows: one message's photos, starting at `index`.
struct ChatPhotoViewerTarget: Identifiable, Equatable {
    let messageId: UUID
    let paths: [String]
    var index: Int
    var id: UUID { messageId }
}

/// When a drag on the full-screen viewer closes it, like Photos and Messenger:
/// mostly vertical, not zoomed in, and either far enough or flicked.
enum ChatPhotoDismiss {
    /// Points of vertical travel that close the viewer on release.
    static let distance: Double = 120
    /// Where the drag would coast to; a flick past this closes too.
    static let predictedDistance: Double = 300
    /// Points per second that count as a flick, once it has moved a little.
    static let flickVelocity: Double = 800
    static let flickMinimum: Double = 30

    static func isVertical(dx: Double, dy: Double) -> Bool {
        abs(dy) > abs(dx)
    }

    static func shouldDismiss(zoomed: Bool, dx: Double, dy: Double, predictedDy: Double, velocityDy: Double) -> Bool {
        guard !zoomed, isVertical(dx: dx, dy: dy) else { return false }
        if abs(dy) >= distance { return true }
        if abs(predictedDy) >= predictedDistance { return true }
        return abs(velocityDy) >= flickVelocity && abs(dy) >= flickMinimum
    }
}

/// The one status line under a message: upload progress while a photo goes up,
/// otherwise the delivery caption ("Sending…", "Sent", "Not delivered"). One
/// line, so progress and "Sent" can never show at the same time.
struct ChatStatusLine: Equatable {
    enum Role: Equatable {
        case upload
        case delivery
    }

    let text: String
    let role: Role
    /// The accessibility value: the upload percent, empty for a delivery caption.
    let value: String

    static let uploadIdentifier = "photo-upload-progress"
    static let deliveryIdentifier = "delivery-caption"

    var identifier: String { role == .upload ? Self.uploadIdentifier : Self.deliveryIdentifier }

    /// Upload progress only for a photo that is still sending and has an upload
    /// in hand; a stale upload on a sent or failed message is ignored.
    static func make(kind: MessageKind, delivery: Delivery, upload: ChatPhotoUpload?, caption: String?) -> ChatStatusLine? {
        if kind == .photo, delivery == .sending, let upload, upload.phase != .failed {
            let text = upload.phase == .finishing ? "Sending…" : ChatPhotoCopy.uploading(done: upload.done, total: upload.total)
            return ChatStatusLine(text: text, role: .upload, value: "\(upload.percent)%")
        }
        guard let caption else { return nil }
        return ChatStatusLine(text: caption, role: .delivery, value: "")
    }
}
