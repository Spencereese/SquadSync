import Foundation

// Two-client chat reliability: catch-up after a gap, honest recovery of an
// interrupted send, and a Foundation client that drives the same ChatLog,
// outbox, and ChatService paths LiveSessionModel uses. No UIKit, so the Linux
// harness can run the suite.

/// Merges a newest-window history read and fills any hole between what was
/// already loaded and that window. `history` and live `newer` both cap at
/// `historyLimit` (200), so a client that missed more than that many rows
/// pages `newer` until the windows meet.
enum ChatHistoryCatchUp {
    static let maxNewerPages = 50

    static func apply(
        log: inout ChatLog,
        history: [RemoteMessage],
        newer: (Date) async throws -> [RemoteMessage],
        pageLimit: Int = SupabaseChatService.historyLimit
    ) async throws {
        let previousNewest = log.ordered.last { $0.delivery == .sent }
        if needsGapFill(previousNewest: previousNewest, history: history) {
            try await fillGap(log: &log, after: previousNewest, history: history, newer: newer, pageLimit: pageLimit)
        }
        log.adopt(replacingSquad: false, history: history.map { $0.entry() })
    }

    /// True when the newest loaded confirmed row is older than the history
    /// window, so merging history alone would leave a hole.
    static func needsGapFill(previousNewest: ChatEntry?, history: [RemoteMessage]) -> Bool {
        guard let previousNewest, let oldest = history.first else { return false }
        if history.contains(where: { $0.id == previousNewest.id }) { return false }
        if oldest.sentAt > previousNewest.sentAt { return true }
        if oldest.sentAt == previousNewest.sentAt {
            return oldest.id.uuidString > previousNewest.id.uuidString
        }
        return false
    }

    private static func fillGap(
        log: inout ChatLog,
        after previousNewest: ChatEntry?,
        history: [RemoteMessage],
        newer: (Date) async throws -> [RemoteMessage],
        pageLimit: Int
    ) async throws {
        guard var cursor = previousNewest?.sentAt else { return }
        var cursorId = previousNewest?.id
        let windowOldest = history.first
        for _ in 0..<maxNewerPages {
            let page = try await newer(cursor)
            let fresh = page.filter { row in
                if let cursorId {
                    if row.sentAt != cursor { return row.sentAt > cursor }
                    return row.id.uuidString > cursorId.uuidString
                }
                return row.sentAt > cursor
            }
            if fresh.isEmpty { break }
            log.ingest(fresh.map { $0.entry() })
            guard let last = fresh.last else { break }
            cursor = last.sentAt
            cursorId = last.id
            if let windowOldest {
                if last.id == windowOldest.id { break }
                if last.sentAt > windowOldest.sentAt { break }
                if last.sentAt == windowOldest.sentAt, last.id.uuidString >= windowOldest.id.uuidString { break }
            }
            if page.count < pageLimit { break }
        }
    }
}

/// After a history load: unsent outbox rows come back failed (or leave the
/// outbox when the server already has them), and any leftover `.sending` row
/// that is not still in flight is marked failed so Retry is honest.
enum ChatOutboxResume {
    @discardableResult
    static func settle(items: [OutboxItem], log: inout ChatLog, inFlight: Set<UUID> = []) -> [UUID] {
        let delivered = OutboxRestore.apply(items, to: &log)
        log.markInterruptedSendsFailed(except: inFlight)
        return delivered
    }
}

/// One signed-in client of the group chat, driving the same log, outbox, and
/// backend-client calls as LiveSessionModel. Two of these share a mock world.
@MainActor
final class TwoClientChatClient {
    let userId: UUID
    let squadId: UUID
    let chat: ChatService
    let media: ChatMediaServing?
    let gameOn: GameOnServing?
    let outbox: ChatOutbox
    let sessionStore: SessionStoring

    private(set) var log = ChatLog()
    private(set) var board = ReactionBoard()
    private(set) var reads: [MemberRead] = []
    private(set) var gameOns: [GameOn] = []
    private(set) var photoUploads: [UUID: ChatPhotoUpload] = [:]
    private(set) var chatReady = false
    private(set) var lastError: String?
    private var inFlight: Set<UUID> = []
    private var pendingOpen = ChatPendingOpen()
    private(set) var openedMessage: UUID?
    /// When false, `catchUpIfPinned` leaves the read cursor alone (the reader
    /// is not looking at the newest messages).
    var pinnedToBottom = true
    /// Backgrounded or killed clients do not poll.
    var listening = true

    init(
        userId: UUID,
        squadId: UUID,
        chat: ChatService,
        media: ChatMediaServing? = nil,
        gameOn: GameOnServing? = nil,
        outbox: ChatOutbox,
        sessionStore: SessionStoring
    ) {
        self.userId = userId
        self.squadId = squadId
        self.chat = chat
        self.media = media
        self.gameOn = gameOn
        self.outbox = outbox
        self.sessionStore = sessionStore
    }

    var session: AuthSession? { try? sessionStore.load() }

    /// Cold launch: restore the saved session, then load the chat.
    func restore() async -> Bool {
        guard session?.userId == userId else { return false }
        await load()
        return chatReady
    }

    func load() async {
        do {
            let cursor = try? await chat.ownReadAt(squadId: squadId, userId: userId)
            let rows = try await chat.history(squadId: squadId)
            var merged = log
            try await ChatHistoryCatchUp.apply(log: &merged, history: rows) { after in
                try await self.chat.newer(squadId: self.squadId, after: after)
            }
            log = merged
            var restored = log
            let delivered = ChatOutboxResume.settle(
                items: outbox.load(squadId: squadId, userId: userId),
                log: &restored,
                inFlight: inFlight
            )
            log = restored
            for id in delivered {
                outbox.remove(id: id, squadId: squadId, userId: userId)
            }
            if let cursor { log.markRead(at: cursor) }
            if let marks = try? await chat.reactions(squadId: squadId) {
                board.replace(with: marks)
            }
            if let remoteReads = try? await chat.reads(squadId: squadId) {
                reads = remoteReads
            }
            await refreshGameOn()
            chatReady = true
            lastError = nil
            if let id = pendingOpen.chatLoaded() {
                await reveal(id)
            }
        } catch {
            lastError = String(describing: error)
            chatReady = false
        }
    }

    /// Poll / socket catch-up: history, gap fill, reactions, reads, Game on.
    func poll() async {
        guard listening else { return }
        do {
            let rows = try await chat.history(squadId: squadId)
            var merged = log
            try await ChatHistoryCatchUp.apply(log: &merged, history: rows) { after in
                try await self.chat.newer(squadId: self.squadId, after: after)
            }
            merged.markInterruptedSendsFailed(except: inFlight)
            log = merged
            if let marks = try? await chat.reactions(squadId: squadId) {
                board.replace(with: marks)
            }
            if let remoteReads = try? await chat.reads(squadId: squadId) {
                reads = remoteReads
            }
            await refreshGameOn()
            lastError = nil
        } catch {
            lastError = String(describing: error)
        }
    }

    func send(_ body: String, id: UUID = UUID(), now: Date = Date()) async {
        let message = RemoteMessage(id: id, squadId: squadId, senderId: userId, body: body, sentAt: now)
        log.beginSend(id: id, senderId: userId, body: body, now: now)
        outbox.add(OutboxItem(message))
        await deliver(message)
    }

    func retry(_ id: UUID) async {
        guard let entry = log.entries.first(where: { $0.id == id }) else { return }
        log.retry(id: id)
        let message = RemoteMessage(
            id: id,
            squadId: squadId,
            senderId: entry.senderId,
            body: entry.body,
            sentAt: entry.sentAt,
            replyToId: entry.replyToId,
            kind: entry.kind,
            bumpOfId: entry.bumpOfId,
            attachments: entry.attachments
        )
        outbox.add(OutboxItem(message))
        if message.kind == .photo {
            await deliverPhotos(message, jpegs: nil)
        } else {
            await deliver(message)
        }
    }

    func bump(_ originalId: UUID, id: UUID = UUID(), now: Date = Date()) async {
        guard let original = log.entries.first(where: { $0.id == originalId }) else { return }
        let body = ChatBump.body(original: original)
        let message = RemoteMessage(id: id, squadId: squadId, senderId: userId, body: body, sentAt: now, kind: .bump, bumpOfId: originalId)
        log.beginSend(id: id, senderId: userId, body: body, now: now, kind: .bump, bumpOfId: originalId)
        outbox.add(OutboxItem(message))
        await deliver(message)
    }

    func sendPhoto(jpeg: Data, caption: String = "", id: UUID = UUID(), now: Date = Date()) async {
        let attachment = ChatAttachment(
            path: ChatPhotoPath.object(squadId: squadId, messageId: id, index: 0),
            width: 8,
            height: 8,
            bytes: jpeg.count
        )
        let body = caption.isEmpty ? "Photo" : caption
        let message = RemoteMessage(id: id, squadId: squadId, senderId: userId, body: body, sentAt: now, kind: .photo, attachments: [attachment])
        outbox.saveMedia([jpeg], messageId: id)
        log.beginSend(id: id, senderId: userId, body: body, now: now, kind: .photo, attachments: [attachment])
        outbox.add(OutboxItem(message))
        photoUploads[id] = ChatPhotoUpload(phase: .uploading, total: 1)
        await deliverPhotos(message, jpegs: [jpeg])
    }

    func downloadPhoto(_ path: String) async throws -> Data {
        guard let media else { throw BackendFailure.notSetUp(.messages) }
        return try await media.download(path: path)
    }

    func react(messageId: UUID, emoji: String, active: Bool) async {
        if active {
            board.add(ReactionMark(messageId: messageId, userId: userId, emoji: emoji))
        } else {
            board.remove(ReactionMark(messageId: messageId, userId: userId, emoji: emoji))
        }
        do {
            try await chat.setReaction(squadId: squadId, messageId: messageId, userId: userId, emoji: emoji, active: active)
        } catch {
            lastError = String(describing: error)
            if let marks = try? await chat.reactions(squadId: squadId) {
                board.replace(with: marks)
            } else if active {
                board.remove(ReactionMark(messageId: messageId, userId: userId, emoji: emoji))
            } else {
                board.add(ReactionMark(messageId: messageId, userId: userId, emoji: emoji))
            }
        }
    }

    func catchUpIfPinned() async {
        guard pinnedToBottom, chatReady else { return }
        guard let newest = log.ordered.last(where: { $0.delivery == .sent }) else { return }
        do {
            try await chat.markRead(squadId: squadId, userId: userId, at: newest.sentAt, messageId: newest.id)
            log.markRead(at: newest.sentAt)
        } catch {
            lastError = String(describing: error)
        }
    }

    func unreadCount() -> Int {
        log.unreadCount(viewerId: userId)
    }

    func galleryPaths() -> [String] {
        ChatMediaGallery.items(entries: log.entries, name: { _ in "Member" }).map(\.path)
    }

    func requestOpen(messageId: UUID) {
        if let id = pendingOpen.request(messageId) {
            openedMessage = id
        }
    }

    func reveal(_ id: UUID) async {
        let outcome = await ChatReveal.run(
            loaded: { self.log.entries.contains { $0.id == id } },
            locate: {
                let row = try await self.chat.message(squadId: self.squadId, id: id)
                let onServer = self.log.ordered.filter { $0.delivery == .sent }
                return ChatReveal.placement(sentAt: row?.sentAt, oldestLoaded: onServer.first?.sentAt, newestLoaded: onServer.last?.sentAt)
            },
            catchUpNewer: {
                let newest = self.log.ordered.last { $0.delivery == .sent }?.sentAt ?? .distantPast
                let rows = try await self.chat.newer(squadId: self.squadId, after: newest)
                self.log.ingest(rows.map { $0.entry() })
            },
            insert: {},
            loadOlderPage: { false }
        )
        if outcome == .found { openedMessage = id }
    }

    /// Drop in-memory chat state the way a kill does. Outbox and session stay.
    func simulateKill() {
        log = ChatLog()
        board = ReactionBoard()
        reads = []
        gameOns = []
        photoUploads = [:]
        chatReady = false
        inFlight = []
        pendingOpen.clear()
        openedMessage = nil
        listening = false
    }

    func background() {
        listening = false
    }

    func foreground() async {
        listening = true
        await load()
    }

    func startGameOn(game: String, need: Int) async throws -> UUID {
        guard let gameOn else { throw BackendFailure.notSetUp(.gameOn) }
        let id = try await gameOn.start(squadId: squadId, game: game, need: need)
        await refreshGameOn()
        return id
    }

    func joinGameOn(_ id: UUID) async throws {
        guard let gameOn else { throw BackendFailure.notSetUp(.gameOn) }
        try await gameOn.join(callId: id)
        await refreshGameOn()
    }

    func refreshGameOn() async {
        guard let gameOn else { return }
        let since = Date().addingTimeInterval(-GameOnRules.readWindow)
        if let rows = try? await gameOn.recent(squadId: squadId, since: since) {
            gameOns = rows
        }
    }

    /// Tests: a local row in the sending state, before the network answers.
    func beginLocalSend(id: UUID, body: String, now: Date = Date()) {
        log.beginSend(id: id, senderId: userId, body: body, now: now)
    }

    /// Tests: a realtime echo, including a late or duplicated one.
    func ingestEcho(_ row: RemoteMessage) {
        log.ingest([row.entry()])
    }

    func delivery(of id: UUID) -> Delivery? {
        log.entries.first { $0.id == id }?.delivery
    }

    func bodies() -> [String] {
        log.ordered.filter { $0.delivery == .sent }.map(\.body)
    }

    func ids() -> [UUID] {
        log.ordered.map(\.id)
    }

    private func deliver(_ message: RemoteMessage) async {
        inFlight.insert(message.id)
        defer { inFlight.remove(message.id) }
        var error: Error?
        var receipt: SendReceipt?
        do {
            receipt = try await chat.send(message)
        } catch let first {
            if RequestNoise.isCancellation(first) {
                do { receipt = try await chat.send(message) } catch let second { error = second }
            } else {
                error = first
            }
        }
        switch OutboundSend.result(receipt: receipt, error: error) {
        case .sent:
            log.markSent(id: message.id)
            outbox.remove(id: message.id, squadId: message.squadId, userId: message.senderId)
            photoUploads[message.id] = nil
        case .staySending:
            break
        case .failed:
            log.markFailed(id: message.id)
            lastError = error.map { String(describing: $0) }
        }
    }

    private func deliverPhotos(_ message: RemoteMessage, jpegs: [Data]?) async {
        guard let media else {
            log.markFailed(id: message.id)
            photoUploads[message.id]?.phase = .failed
            return
        }
        var upload = photoUploads[message.id] ?? ChatPhotoUpload(phase: .uploading, total: message.attachments.count)
        upload.phase = .uploading
        photoUploads[message.id] = upload
        for index in upload.pending where index < message.attachments.count {
            let attachment = message.attachments[index]
            let jpeg = jpegs?[index] ?? outbox.loadMedia(messageId: message.id, index: index)
            guard let jpeg else {
                photoUploads[message.id]?.phase = .failed
                log.markFailed(id: message.id)
                return
            }
            do {
                try await media.upload(path: attachment.path, jpeg: jpeg)
            } catch {
                photoUploads[message.id]?.phase = .failed
                log.markFailed(id: message.id)
                lastError = String(describing: error)
                return
            }
            photoUploads[message.id]?.markStored(index)
        }
        photoUploads[message.id]?.phase = .finishing
        await deliver(message)
    }
}
