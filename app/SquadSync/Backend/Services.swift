import Foundation

enum BackendMode: String {
    case mock
    case live
}

enum BackendFeature: String, Equatable {
    case profile = "Profiles"
    case squad = "Groups"
    case messages = "Chat"
    case readState = "Read markers"
    case checkIns = "Check-ins"
    case sessions = "Play sessions"
    case gameOn = "Game on"
    case avatars = "Profile photos"
}

enum BackendFailure: Error, Equatable {
    case notConfigured
    case notSignedIn
    case sessionEnded
    case reconnecting
    case notSetUp(BackendFeature)
    case rejected(String)
}

enum SessionSurface: Equatable {
    case signIn(String)
    case reconnecting
    case message(String)
}

enum SessionFailurePolicy {
    static let ended = "Sign in again. The saved session ended."
    static let reconnecting = "Reconnecting…"

    /// An auth failure is never "you have no squad".
    static func surface(_ failure: BackendFailure) -> SessionSurface {
        switch failure {
        case .sessionEnded, .notSignedIn:
            return .signIn(ended)
        case .reconnecting:
            return .reconnecting
        case .rejected(let message) where AuthFailure.mentionsJWT(message):
            return .signIn(ended)
        case .notConfigured:
            return .message("Supabase is not configured.")
        case .notSetUp(let feature):
            return .message("\(feature.rawValue) are not set up yet.")
        case .rejected(let message):
            return .message(message)
        }
    }
}

struct BackendConfig: Equatable {
    var urlText: String
    var anonKey: String
    /// Info.plist `SQ8SteamPresence`. Off until sq8-steam-presence is deployed
    /// (that needs Spencer's yes); while off the app never calls it.
    var steamPresence: Bool = false

    var url: URL? {
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("$(") else { return nil }
        return URL(string: text)
    }

    var missingKeys: [String] {
        var keys: [String] = []
        if url == nil { keys.append("SupabaseURL") }
        let key = anonKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty || key == "paste-anon-key-here" || key.contains("$(") {
            keys.append("SupabaseAnonKey")
        }
        return keys
    }

    var isConfigured: Bool { missingKeys.isEmpty }

    var configurationError: String? {
        let keys = missingKeys
        guard !keys.isEmpty else { return nil }
        return "Supabase is not configured. Empty: \(keys.joined(separator: ", "))."
    }

    static func parse(_ info: [String: Any]) -> BackendConfig {
        BackendConfig(
            urlText: info["SupabaseURL"] as? String ?? "",
            anonKey: info["SupabaseAnonKey"] as? String ?? "",
            steamPresence: flag(info["SQ8SteamPresence"])
        )
    }

    /// A plist Boolean, or the strings YES / true / 1 an xcconfig substitution leaves.
    static func flag(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["yes", "true", "1"].contains(text)
    }

    static func fromBundle(_ bundle: Bundle = .main) -> BackendConfig {
        parse(bundle.infoDictionary ?? [:])
    }
}

struct AuthSession: Equatable, Codable {
    var accessToken: String
    var refreshToken: String
    var userId: UUID
    var email: String
}

struct UserProfile: Equatable, Identifiable, Codable {
    let id: UUID
    var displayName: String
    var defaultGame: String

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case defaultGame = "default_game"
    }
}

struct SquadMemberRecord: Equatable, Identifiable {
    let id: UUID
    var displayName: String
    var defaultGame: String
    var isOwner: Bool
}

struct SquadRecord: Equatable, Identifiable {
    let id: UUID
    let ownerId: UUID
    var name: String
    var members: [SquadMemberRecord]
}

enum SquadSelect {
    /// 0018 is live. `name` may be null; the title then says "Your squad".
    static let columns = "id,owner_id,name"
}

struct SquadDetails: Decodable, Equatable {
    let id: UUID
    let ownerId: UUID
    var name: String

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        ownerId = try container.decode(UUID.self, forKey: .ownerId)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    }
}

enum SignInCode {
    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isValid(_ raw: String) -> Bool {
        let code = normalized(raw)
        return (6...10).contains(code.count) && code.allSatisfy(\.isNumber)
    }
}

enum SquadTitle {
    static func line(name: String, memberCount: Int, cap: Int = 8) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "Your group" : trimmed
        return "\(title) · \(memberCount) of \(cap)"
    }
}

enum SquadName {
    static let maxLength = 40

    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validationError(_ raw: String) -> String? {
        let name = normalized(raw)
        if name.isEmpty { return "Enter a group name." }
        if name.count > maxLength { return "Use 40 characters or fewer." }
        return nil
    }

    /// Empty clears the stored name. A typed name still has to fit in 40 characters.
    static func renameError(_ raw: String) -> String? {
        let name = normalized(raw)
        if name.isEmpty { return nil }
        if name.count > maxLength { return "Use 40 characters or fewer." }
        return nil
    }
}

enum RenameAccess {
    static func showsControl(isOwner: Bool, available: Bool) -> Bool { isOwner && available }
    static func showsUnavailable(isOwner: Bool, available: Bool) -> Bool { isOwner && !available }
    static let unavailable = "Rename isn't available on this server yet."
}

/// The live insert body for `sq8_squads`. A blank name is stored as null.
struct NewSquad: Encodable {
    let ownerId: UUID
    let name: String?

    init(ownerId: UUID, name: String) {
        self.ownerId = ownerId
        let trimmed = SquadName.normalized(name)
        self.name = trimmed.isEmpty ? nil : trimmed
    }

    enum CodingKeys: String, CodingKey {
        case ownerId = "owner_id"
        case name
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ownerId, forKey: .ownerId)
        if let name {
            try container.encode(name, forKey: .name)
        } else {
            try container.encodeNil(forKey: .name)
        }
    }
}

struct RemoteMessage: Equatable, Identifiable, Codable {
    let id: UUID
    let squadId: UUID
    let senderId: UUID
    var body: String
    var sentAt: Date
    /// 0014 `reply_to_id`. Encoded only when set, so a plain send never names the column.
    var replyToId: UUID? = nil
    /// `sent_at` exactly as the server sent it (microseconds and all). `Date` keeps
    /// milliseconds, so the paging cursor uses this instead. Never encoded, and not
    /// part of equality: a row is the same message whichever way it arrived.
    var sentAtStamp: String? = nil
    /// 0032 `kind`. Encoded only for a bump, so a plain send never names the column
    /// and keeps working on a server without 0032.
    var kind: MessageKind = .text
    /// 0032 `bump_of_id`. Encoded only for a bump.
    var bumpOfId: UUID? = nil
    /// 0035 `attachments`. Encoded only for a photo, so other sends never name the column.
    var attachments: [ChatAttachment] = []
    /// 0036 `deleted_at`: when the sender unsent it. Read only, never encoded:
    /// a client can't insert an unsent row, and unsending is the RPC's job.
    var deletedAt: Date? = nil

    func entry() -> ChatEntry {
        let made = ChatEntry(id: id, senderId: senderId, body: body, sentAt: sentAt, delivery: .sent, replyToId: replyToId, serverStamp: sentAtStamp, kind: kind, bumpOfId: bumpOfId, attachments: attachments)
        guard let deletedAt else { return made }
        return ChatLog.unsent(made, at: deletedAt)
    }

    static func == (lhs: RemoteMessage, rhs: RemoteMessage) -> Bool {
        lhs.id == rhs.id && lhs.squadId == rhs.squadId && lhs.senderId == rhs.senderId
            && lhs.body == rhs.body && lhs.sentAt == rhs.sentAt && lhs.replyToId == rhs.replyToId
            && lhs.kind == rhs.kind && lhs.bumpOfId == rhs.bumpOfId
            && lhs.attachments == rhs.attachments
            && lhs.deletedAt == rhs.deletedAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case squadId = "squad_id"
        case senderId = "sender_id"
        case body
        case sentAt = "sent_at"
        case replyToId = "reply_to_id"
        case kind
        case bumpOfId = "bump_of_id"
        case attachments
        case deletedAt = "deleted_at"
    }
}

// In an extension so the memberwise initializer stays.
extension RemoteMessage {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        squadId = try container.decode(UUID.self, forKey: .squadId)
        senderId = try container.decode(UUID.self, forKey: .senderId)
        body = try container.decode(String.self, forKey: .body)
        sentAt = try container.decode(Date.self, forKey: .sentAt)
        replyToId = try container.decodeIfPresent(UUID.self, forKey: .replyToId)
        // An unknown kind (a newer server) reads as text: its body is still the message.
        kind = (try? container.decodeIfPresent(String.self, forKey: .kind)).flatMap { $0.flatMap(MessageKind.init(rawValue:)) } ?? .text
        bumpOfId = try container.decodeIfPresent(UUID.self, forKey: .bumpOfId)
        // A malformed list reads as no photos rather than failing the whole page.
        attachments = (try? container.decodeIfPresent([ChatAttachment].self, forKey: .attachments)) ?? []
        if kind == .photo, attachments.isEmpty { kind = .text }
        // A malformed stamp reads as not unsent rather than failing the page.
        deletedAt = (try? container.decodeIfPresent(Date.self, forKey: .deletedAt)) ?? nil
        // The same field again as text, when the decoder's dates are strings.
        sentAtStamp = try? container.decode(String.self, forKey: .sentAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(squadId, forKey: .squadId)
        try container.encode(senderId, forKey: .senderId)
        try container.encode(body, forKey: .body)
        try container.encode(sentAt, forKey: .sentAt)
        try container.encodeIfPresent(replyToId, forKey: .replyToId)
        if kind == .bump {
            try container.encode(kind, forKey: .kind)
            try container.encodeIfPresent(bumpOfId, forKey: .bumpOfId)
        }
        if kind == .photo {
            try container.encode(kind, forKey: .kind)
            try container.encode(attachments, forKey: .attachments)
        }
    }
}

protocol SessionStoring: AnyObject {
    func load() throws -> AuthSession?
    func save(_ session: AuthSession) throws
    func clear() throws
}

protocol AuthService: AnyObject {
    func sendCode(to email: String) async throws
    func verify(email: String, code: String) async throws -> AuthSession
    func restore() throws -> AuthSession?
    /// Refresh a stored session when the access token is near or past expiry.
    func prepareSession(now: Date) async throws -> AuthSession?
    func signOut() async throws
}

enum TokenRefreshResult: Equatable {
    case refreshed(String)
    case rejected
    case unreachable
}

protocol TokenRefreshing: AnyObject {
    func refreshAfterRejection() async -> TokenRefreshResult
}

protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

protocol ProfileService: AnyObject {
    func loadOrCreate(userId: UUID, email: String) async throws -> UserProfile
    func save(_ profile: UserProfile) async throws
}

protocol SquadService: AnyObject {
    func currentSquad(userId: UUID) async throws -> SquadRecord?
    func createSquad(ownerId: UUID, name: String) async throws -> SquadRecord
    /// Owner-only. The applied delete policy does not let a member remove their own row.
    func removeMember(squadId: UUID, userId: UUID) async throws
    /// No request: true unless a real call this session found `sq8_leave_squad`
    /// missing (404 or PGRST202). A missing function keeps the honest line.
    func leaveAvailable() async -> Bool
    func leaveSquad(newOwner: UUID?) async throws
    /// No request: true unless a real call this session found `sq8_rename_squad`
    /// missing. Only 404 and PGRST202 hide it.
    func renameAvailable() async -> Bool
    func renameSquad(squadId: UUID, name: String?) async throws
    /// True unless a real register call this session found `sq8_register_device_token`
    /// (0012) missing. Sends no request.
    func pushTokenRPCAvailable() async -> Bool
    func registerPushToken(_ token: String) async throws
    func unregisterPushToken(_ token: String) async throws
}

struct MemberRead: Equatable {
    let userId: UUID
    let lastReadAt: Date
}

struct InviteTicket: Equatable {
    var code: String
    var squadId: UUID
    var expiresAt: Date? = nil
}

protocol SpotServing: AnyObject {
    func current(squadId: UUID) async throws -> SpotCall?
    func call(squadId: UUID, game: String, startsAt: Date) async throws -> UUID
    func rsvp(callId: UUID, response: String) async throws
    func lock(callId: UUID) async throws
    func cancel(callId: UUID) async throws
    func end(callId: UUID) async throws
    func setReady(callId: UUID, userId: UUID, ready: Bool) async throws
    /// Read-only. Missing 0020 functions and columns come back unavailable.
    func serverCapabilities() async -> SpotServerCapabilities
    /// Read-only. The squad's most recent ended, cancelled, or expired calls, newest first.
    func history(squadId: UUID, limit: Int) async throws -> [SpotCall]
}

protocol InviteServing: AnyObject {
    func createInvite() async throws -> InviteTicket
    /// The share link any member can make (0029). Falls back to the owner-only
    /// `createInvite` on a server without 0029, and says so if you're not the owner.
    func memberInvite() async throws -> InviteTicket
    func join(code: String) async throws -> UUID
}

enum SendReceipt: Equatable {
    /// The insert returned this row, or a later read found the same sender, squad, and body.
    case stored
    /// The insert returned nothing, and no matching row is stored.
    case missing
}

protocol ChatService: AnyObject {
    func history(squadId: UUID) async throws -> [RemoteMessage]
    /// One page strictly before `before` (by `sent_at`, then `id`), oldest first.
    func older(squadId: UUID, before: ChatPageCursor, limit: Int) async throws -> [RemoteMessage]
    /// One message by id in this squad, or nil when the server doesn't have it.
    func message(squadId: UUID, id: UUID) async throws -> RemoteMessage?
    func send(_ message: RemoteMessage) async throws -> SendReceipt
    func newer(squadId: UUID, after: Date) async throws -> [RemoteMessage]
    func markRead(squadId: UUID, userId: UUID, at: Date, messageId: UUID?) async throws
    func reactions(squadId: UUID) async throws -> [ReactionMark]
    func setReaction(squadId: UUID, messageId: UUID, userId: UUID, emoji: String, active: Bool) async throws
    func reads(squadId: UUID) async throws -> [MemberRead]
    func ownReadAt(squadId: UUID, userId: UUID) async throws -> Date?
    /// Read-only probe for 0014's `reply_to_id`. False when the column is missing or the probe fails.
    func repliesAvailable() async -> Bool
    /// Read-only probe for 0032's `kind` and `bump_of_id`. False when either is
    /// missing or the probe fails, so Bump stays hidden.
    func bumpsAvailable() async -> Bool
    /// Read-only probe for 0035's `attachments` (with 0032's `kind`). False when
    /// either is missing or the probe fails, so Add photos stays hidden.
    func photosAvailable() async -> Bool
    /// Read-only probe for 0036's `deleted_at`. False when it's missing or the
    /// probe fails, so Unsend stays hidden and reads never name the column.
    func unsendAvailable() async -> Bool
    /// 0036 `sq8_unsend_message`: the sender takes back one of their messages.
    /// Returns the server's `deleted_at`. Idempotent: a second call returns the
    /// first stamp. Throws `.notSetUp(.messages)` when the RPC isn't there.
    func unsend(squadId: UUID, messageId: UUID) async throws -> Date
}
