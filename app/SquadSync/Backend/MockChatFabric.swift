import Foundation

// Shared mock server for two independent chat clients. Each client gets its
// own pipe so tests can drop, delay, duplicate, and reorder that client's
// deliveries, take one client offline, and relaunch without touching the other.

/// How one client's next reads come back.
struct MockDeliveryPolicy: Equatable {
    /// Drop the next history/newer/reaction reads (the rows stay on the server).
    var dropReads = 0
    /// Seconds to wait before a read returns.
    var delay: TimeInterval = 0
    /// Repeat every delivered row once.
    var duplicate = false
    /// Return rows newest first instead of oldest first.
    var reorder = false
    /// Hide these ids from this client's reads until `reveal`.
    var hidden: Set<UUID> = []
}

/// One client's view of the shared mock chat, media, and Game on servers.
@MainActor
final class MockClientChat: ChatService {
    let server: MockChatService
    let userId: UUID
    var offline = false
    var policy = MockDeliveryPolicy()

    init(server: MockChatService, userId: UUID) {
        self.server = server
        self.userId = userId
    }

    func history(squadId: UUID) async throws -> [RemoteMessage] {
        try await gated { try await self.server.history(squadId: squadId) }
    }

    func older(squadId: UUID, before: ChatPageCursor, limit: Int) async throws -> [RemoteMessage] {
        try await gated { try await self.server.older(squadId: squadId, before: before, limit: limit) }
    }

    func message(squadId: UUID, id: UUID) async throws -> RemoteMessage? {
        try checkOnline()
        if policy.hidden.contains(id) { return nil }
        return try await server.message(squadId: squadId, id: id)
    }

    func send(_ message: RemoteMessage) async throws -> SendReceipt {
        try checkOnline()
        return try await server.send(message)
    }

    func newer(squadId: UUID, after: Date) async throws -> [RemoteMessage] {
        try await gated { try await self.server.newer(squadId: squadId, after: after) }
    }

    func markRead(squadId: UUID, userId: UUID, at: Date, messageId: UUID?) async throws {
        try checkOnline()
        try await server.markRead(squadId: squadId, userId: userId, at: at, messageId: messageId)
    }

    func reactions(squadId: UUID) async throws -> [ReactionMark] {
        try checkOnline()
        try await pause()
        if policy.dropReads > 0 {
            policy.dropReads -= 1
            return []
        }
        var marks = try await server.reactions(squadId: squadId)
        if policy.duplicate { marks.append(contentsOf: marks) }
        if policy.reorder { marks.reverse() }
        return marks
    }

    func setReaction(squadId: UUID, messageId: UUID, userId: UUID, emoji: String, active: Bool) async throws {
        try checkOnline()
        try await server.setReaction(squadId: squadId, messageId: messageId, userId: userId, emoji: emoji, active: active)
    }

    func reads(squadId: UUID) async throws -> [MemberRead] {
        try checkOnline()
        return try await server.reads(squadId: squadId)
    }

    func ownReadAt(squadId: UUID, userId: UUID) async throws -> Date? {
        try checkOnline()
        return try await server.ownReadAt(squadId: squadId, userId: userId)
    }

    func repliesAvailable() async -> Bool { await server.repliesAvailable() }
    func bumpsAvailable() async -> Bool { await server.bumpsAvailable() }
    func photosAvailable() async -> Bool { await server.photosAvailable() }
    func unsendAvailable() async -> Bool { await server.unsendAvailable() }

    func unsend(squadId: UUID, messageId: UUID) async throws -> Date {
        try checkOnline()
        server.callerId = userId
        return try await server.unsend(squadId: squadId, messageId: messageId)
    }

    private func gated(_ read: () async throws -> [RemoteMessage]) async throws -> [RemoteMessage] {
        try checkOnline()
        try await pause()
        if policy.dropReads > 0 {
            policy.dropReads -= 1
            return []
        }
        var rows = try await read()
        rows.removeAll { policy.hidden.contains($0.id) }
        if policy.duplicate { rows.append(contentsOf: rows) }
        if policy.reorder { rows.reverse() }
        return rows
    }

    private func checkOnline() throws {
        if offline { throw BackendFailure.reconnecting }
    }

    private func pause() async throws {
        if policy.delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(policy.delay * 1_000_000_000))
        }
    }
}

@MainActor
final class MockClientMedia: ChatMediaServing {
    let server: MockChatMediaService
    var offline = false
    var failDownloads = false
    var failUploads = 0

    init(server: MockChatMediaService) {
        self.server = server
    }

    func available(squadId: UUID) async -> Bool {
        if offline { return false }
        return await server.available(squadId: squadId)
    }

    func upload(path: String, jpeg: Data) async throws {
        if offline { throw BackendFailure.reconnecting }
        if failUploads > 0 {
            failUploads -= 1
            throw BackendFailure.reconnecting
        }
        try await server.upload(path: path, jpeg: jpeg)
    }

    func download(path: String) async throws -> Data {
        if offline || failDownloads { throw BackendFailure.reconnecting }
        return try await server.download(path: path)
    }
}

/// Game on writes as one member of a shared mock server.
@MainActor
final class MockClientGameOn: GameOnServing {
    let server: MockGameOnService
    let userId: UUID
    var offline = false

    init(server: MockGameOnService, userId: UUID) {
        self.server = server
        self.userId = userId
    }

    func recent(squadId: UUID, since: Date) async throws -> [GameOn] {
        if offline { throw BackendFailure.reconnecting }
        return try await server.recent(squadId: squadId, since: since)
    }

    func start(squadId: UUID, game: String, need: Int) async throws -> UUID {
        if offline { throw GameOnProblem.offline }
        server.viewerId = userId
        return try await server.start(squadId: squadId, game: game, need: need)
    }

    func join(callId: UUID) async throws {
        if offline { throw GameOnProblem.offline }
        server.viewerId = userId
        try await server.join(callId: callId)
    }

    func leave(callId: UUID) async throws {
        if offline { throw GameOnProblem.offline }
        server.viewerId = userId
        try await server.leave(callId: callId)
    }

    func setReady(callId: UUID, ready: Bool) async throws {
        if offline { throw GameOnProblem.offline }
        server.viewerId = userId
        try await server.setReady(callId: callId, ready: ready)
    }

    func close(callId: UUID) async throws {
        if offline { throw GameOnProblem.offline }
        server.viewerId = userId
        try await server.close(callId: callId)
    }
}

/// In-memory session store that does not need the iOS keychain, so a Linux
/// relaunch can restore the same signed-in client.
final class ReliabilitySessionStore: SessionStoring {
    private var session: AuthSession?
    func load() throws -> AuthSession? { session }
    func save(_ session: AuthSession) throws { self.session = session }
    func clear() throws { session = nil }
}

/// Friday group, two signed-in members, one shared mock chat.
@MainActor
final class MockChatWorld {
    static let alex = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let riley = ChatSeed.otherId

    let squadId: UUID
    let squads: MockSquadService
    let squad: SquadRecord
    let chat: MockChatService
    let media: MockChatMediaService
    let gameOn: MockGameOnService
    let alexChat: MockClientChat
    let rileyChat: MockClientChat
    let alexMedia: MockClientMedia
    let rileyMedia: MockClientMedia
    let alexGameOn: MockClientGameOn
    let rileyGameOn: MockClientGameOn

    init(squadId: UUID = ChatSeed.squadId, now: Date = Date()) {
        self.squadId = squadId
        let squads = MockSquadService()
        let squad = squads.seedTwoClientSquad(alex: Self.alex, riley: Self.riley)
        self.squads = squads
        self.squad = squad
        let chat = MockChatService()
        let media = MockChatMediaService()
        chat.media = media
        chat.callerId = Self.alex
        self.chat = chat
        self.media = media
        self.gameOn = MockGameOnService(
            viewerId: Self.alex,
            memberIds: Set(squad.members.map(\.id))
        )
        self.alexChat = MockClientChat(server: chat, userId: Self.alex)
        self.rileyChat = MockClientChat(server: chat, userId: Self.riley)
        self.alexMedia = MockClientMedia(server: media)
        self.rileyMedia = MockClientMedia(server: media)
        self.alexGameOn = MockClientGameOn(server: gameOn, userId: Self.alex)
        self.rileyGameOn = MockClientGameOn(server: gameOn, userId: Self.riley)
        chat.seed(RemoteMessage(
            id: ChatSeed.messageId,
            squadId: squadId,
            senderId: SpotSeed.alex,
            body: "Who's on tonight?",
            sentAt: now.addingTimeInterval(-60)
        ))
        chat.seedRead(userId: Self.alex, at: now.addingTimeInterval(-30))
        chat.seedRead(userId: Self.riley, at: now.addingTimeInterval(-30))
    }

    func session(for userId: UUID) -> AuthSession {
        AuthSession(
            accessToken: "mock-access-\(userId.uuidString)",
            refreshToken: "mock-refresh",
            userId: userId,
            email: userId == Self.alex ? "alex@example.test" : "riley@example.test"
        )
    }

    func makeClient(userId: UUID, outbox: ChatOutbox, store: SessionStoring) -> TwoClientChatClient {
        try? store.save(session(for: userId))
        let chat: ChatService = userId == Self.alex ? alexChat : rileyChat
        let media: ChatMediaServing = userId == Self.alex ? alexMedia : rileyMedia
        let game: GameOnServing = userId == Self.alex ? alexGameOn : rileyGameOn
        return TwoClientChatClient(
            userId: userId,
            squadId: squadId,
            chat: chat,
            media: media,
            gameOn: game,
            outbox: outbox,
            sessionStore: store
        )
    }

    func pipe(for userId: UUID) -> MockClientChat {
        userId == Self.alex ? alexChat : rileyChat
    }

    func mediaPipe(for userId: UUID) -> MockClientMedia {
        userId == Self.alex ? alexMedia : rileyMedia
    }

    func gamePipe(for userId: UUID) -> MockClientGameOn {
        userId == Self.alex ? alexGameOn : rileyGameOn
    }
}
