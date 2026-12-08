import Foundation

private final class RefreshFlight: @unchecked Sendable {
    let task: Task<AuthSession, Error>
    init(_ task: Task<AuthSession, Error>) { self.task = task }
}

final class SupabaseAuthService: AuthService, TokenRefreshing {
    private let config: BackendConfig
    private let store: SessionStoring
    private let transport: HTTPTransport
    private var refreshTask: RefreshFlight?
    private let refreshLock = NSLock()
    /// Called with the new session after every successful token refresh, so the
    /// realtime socket can take the fresh access token. May run off the main actor.
    var onRefresh: ((AuthSession) -> Void)?

    init(config: BackendConfig, store: SessionStoring, transport: HTTPTransport = URLSessionTransport.shared) {
        self.config = config
        self.store = store
        self.transport = transport
    }

    func sendCode(to email: String) async throws {
        let body = try BackendJSON.encoder.encode(EmailBody(email: email, createUser: true))
        _ = try await http().send(
            path: "auth/v1/otp",
            method: "POST",
            body: body,
            feature: .profile
        )
    }

    func verify(email: String, code: String) async throws -> AuthSession {
        let body = try BackendJSON.encoder.encode(VerifyBody(email: email, token: code, type: "email"))
        let data = try await http().send(
            path: "auth/v1/verify",
            method: "POST",
            body: body,
            feature: .profile
        )
        let decoded = try BackendJSON.decoder.decode(VerifyResponse.self, from: data)
        let session = AuthSession(
            accessToken: decoded.accessToken,
            refreshToken: decoded.refreshToken,
            userId: decoded.user.id,
            email: decoded.user.email ?? email
        )
        try store.save(session)
        return session
    }

    func restore() throws -> AuthSession? { try store.load() }

    func prepareSession(now: Date) async throws -> AuthSession? {
        guard let session = try store.load() else { return nil }
        #if DEBUG
        if let exp = AccessTokenClock.expiry(of: session.accessToken) {
            let seconds = Int(exp.timeIntervalSince(now))
            let refresh = AccessTokenClock.needsRefresh(session.accessToken, now: now)
            SquadLog.http.notice("auth access token expires in \(seconds, privacy: .public)s refresh=\(refresh, privacy: .public)")
        } else {
            SquadLog.http.notice("auth access token has no readable exp, refresh=true")
        }
        #endif
        if !AccessTokenClock.needsRefresh(session.accessToken, now: now) { return session }
        return try await refreshSharingWork()
    }

    func refreshAfterRejection() async -> TokenRefreshResult {
        do {
            let session = try await refreshSharingWork()
            return .refreshed(session.accessToken)
        } catch let failure as BackendFailure {
            if case .sessionEnded = failure { return .rejected }
            if case .notSignedIn = failure { return .rejected }
            return .unreachable
        } catch {
            return .unreachable
        }
    }

    func signOut() async throws {
        if let token = try store.load()?.accessToken {
            var client = http()
            client.accessToken = token
            _ = try? await client.send(path: "auth/v1/logout", method: "POST", feature: .profile)
        }
        try store.clear()
    }

    private func http() -> SupabaseHTTP { SupabaseHTTP(config: config, accessToken: nil, transport: transport) }

    /// One refresh at a time. A cancelled waiter does not drop the in-flight task,
    /// or the next caller would send the same refresh token again.
    private func refreshSharingWork() async throws -> AuthSession {
        let flight: RefreshFlight = refreshLock.withLock {
            if let refreshTask { return refreshTask }
            let created = RefreshFlight(Task { try await self.performRefresh() })
            refreshTask = created
            return created
        }
        let result = await flight.task.result
        refreshLock.withLock {
            if refreshTask === flight { refreshTask = nil }
        }
        return try result.get()
    }

    private func performRefresh() async throws -> AuthSession {
        guard let session = try store.load() else { throw BackendFailure.sessionEnded }
        let sentRefreshToken = session.refreshToken
        guard config.isConfigured, let base = config.url else { throw BackendFailure.notConfigured }
        var url = base
        url.appendPathComponent("auth")
        url.appendPathComponent("v1")
        url.appendPathComponent("token")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw BackendFailure.rejected("Bad request URL.")
        }
        components.queryItems = [URLQueryItem(name: "grant_type", value: "refresh_token")]
        guard let endpoint = components.url else { throw BackendFailure.rejected("Bad request URL.") }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        request.httpBody = try encoder.encode(RefreshBody(refreshToken: sentRefreshToken))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            if RequestNoise.isCancellation(error) { throw error }
            throw BackendFailure.reconnecting
        }
        guard let http = response as? HTTPURLResponse else {
            throw BackendFailure.reconnecting
        }
        if http.statusCode >= 400 {
            HTTPFailureLog.record(
                method: "POST",
                path: "/auth/v1/token",
                status: http.statusCode,
                body: data
            )
        }
        if RefreshRejection.clearsSession(status: http.statusCode, body: data) {
            if let kept = try? store.load(), kept.refreshToken != sentRefreshToken {
                return kept
            }
            try store.clear()
            throw BackendFailure.sessionEnded
        }
        guard http.statusCode >= 200 && http.statusCode < 300 else {
            throw BackendFailure.reconnecting
        }
        let decoded = try BackendJSON.decoder.decode(VerifyResponse.self, from: data)
        let updated = AuthSession(
            accessToken: decoded.accessToken,
            refreshToken: decoded.refreshToken,
            userId: decoded.user.id,
            email: decoded.user.email ?? session.email
        )
        try store.save(updated)
        onRefresh?(updated)
        return updated
    }

    private struct RefreshBody: Encodable {
        let refreshToken: String
        enum CodingKeys: String, CodingKey {
            case refreshToken = "refresh_token"
        }
    }

    private struct EmailBody: Encodable {
        let email: String
        let createUser: Bool
        enum CodingKeys: String, CodingKey {
            case email
            case createUser = "create_user"
        }
    }

    private struct VerifyBody: Encodable {
        let email: String
        let token: String
        let type: String
    }

    private struct VerifyResponse: Decodable {
        let accessToken: String
        let refreshToken: String
        let user: User
        struct User: Decodable {
            let id: UUID
            let email: String?
        }
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case user
        }
    }
}

final class SupabaseProfileService: ProfileService {
    private let http: SupabaseHTTP

    init(config: BackendConfig, accessToken: String, refresher: TokenRefreshing? = nil) {
        self.http = SupabaseHTTP(config: config, accessToken: accessToken, refresher: refresher)
    }

    func loadOrCreate(userId: UUID, email: String) async throws -> UserProfile {
        let rows = try await http.send(
            path: "rest/v1/sq8_profiles",
            method: "GET",
            query: [
                URLQueryItem(name: "id", value: "eq.\(userId.uuidString)"),
                URLQueryItem(name: "select", value: "id,display_name,default_game")
            ],
            feature: .profile
        )
        let found = try BackendJSON.decoder.decode([UserProfile].self, from: rows)
        if let existing = found.first { return existing }
        let name = email.split(separator: "@").first.map(String.init) ?? "Player"
        let created = UserProfile(id: userId, displayName: name, defaultGame: "Call of Duty")
        let body = try BackendJSON.encoder.encode(created)
        _ = try await http.send(
            path: "rest/v1/sq8_profiles",
            method: "POST",
            body: body,
            prefer: "return=minimal",
            feature: .profile
        )
        return created
    }

    func save(_ profile: UserProfile) async throws {
        let body = try BackendJSON.encoder.encode(ProfilePatch(displayName: profile.displayName, defaultGame: profile.defaultGame))
        _ = try await http.send(
            path: "rest/v1/sq8_profiles",
            method: "PATCH",
            query: [URLQueryItem(name: "id", value: "eq.\(profile.id.uuidString)")],
            body: body,
            prefer: "return=minimal",
            feature: .profile
        )
    }

    private struct ProfilePatch: Encodable {
        let displayName: String
        let defaultGame: String
        enum CodingKeys: String, CodingKey {
            case displayName = "display_name"
            case defaultGame = "default_game"
        }
    }
}

final class SupabaseSquadService: SquadService {
    private let http: SupabaseHTTP
    private let presence: FunctionPresence
    /// The running app's bundle id, sent with the push token (0039).
    private let deviceBundleIdentifier: String?
    /// The APNs environment this build's tokens belong to (0039).
    private let deviceAPNsEnvironment: String?

    init(
        config: BackendConfig,
        accessToken: String,
        refresher: TokenRefreshing? = nil,
        transport: HTTPTransport = URLSessionTransport.shared,
        presence: FunctionPresence = .shared,
        deviceBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        deviceAPNsEnvironment: String? = PushAPNsEnvironment.current()
    ) {
        self.http = SupabaseHTTP(config: config, accessToken: accessToken, transport: transport, refresher: refresher)
        self.presence = presence
        self.deviceBundleIdentifier = deviceBundleIdentifier
        self.deviceAPNsEnvironment = deviceAPNsEnvironment
    }

    /// One real POST to an RPC that may not be migrated yet. 404 / PGRST202
    /// throws `.notSetUp(.squad)` and is remembered for the session.
    private func callOptionalRPC(_ name: String, body: Data) async throws -> Data {
        do {
            return try await http.send(
                path: "rest/v1/rpc/\(name)",
                method: "POST",
                body: body,
                feature: .squad,
                optional: true
            )
        } catch let failure as BackendFailure {
            if case .notSetUp = failure { presence.markMissing(name) }
            throw failure
        }
    }

    func currentSquad(userId: UUID) async throws -> SquadRecord? {
        let mine = try await http.send(
            path: "rest/v1/sq8_squad_members",
            method: "GET",
            query: [
                URLQueryItem(name: "user_id", value: "eq.\(userId.uuidString)"),
                URLQueryItem(name: "select", value: "squad_id")
            ],
            feature: .squad
        )
        let seats = try BackendJSON.decoder.decode([Seat].self, from: mine)
        guard let squadId = seats.first?.squadId else { return nil }
        return try await load(squadId: squadId)
    }

    func createSquad(ownerId: UUID, name: String) async throws -> SquadRecord {
        let trimmed = SquadName.normalized(name)
        if let error = SquadName.validationError(trimmed) {
            throw BackendFailure.rejected(error)
        }
        let body = try BackendJSON.encoder.encode(NewSquad(ownerId: ownerId, name: trimmed))
        let data = try await http.send(
            path: "rest/v1/sq8_squads",
            method: "POST",
            body: body,
            prefer: "return=representation",
            feature: .squad
        )
        let created = try BackendJSON.decoder.decode([SquadDetails].self, from: data)
        guard let row = created.first else { throw BackendFailure.rejected("Group was not returned.") }
        return try await load(squadId: row.id)
    }

    func removeMember(squadId: UUID, userId: UUID) async throws {
        let data: Data
        do {
            data = try await http.send(
                path: "rest/v1/sq8_squad_members",
                method: "DELETE",
                query: [
                    URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                    URLQueryItem(name: "user_id", value: "eq.\(userId.uuidString)")
                ],
                prefer: "return=representation",
                feature: .squad
            )
        } catch let failure as BackendFailure {
            if case .rejected(let message) = failure, message.lowercased().contains("sq8_owner_protected") {
                throw InviteProblem.other("The owner stays in the group.")
            }
            throw failure
        }
        let rows = try BackendJSON.decoder.decode([MemberRow].self, from: data)
        guard rows.contains(where: { $0.userId == userId }) else {
            throw InviteProblem.other("You can't remove that person.")
        }
    }

    func renameAvailable() async -> Bool {
        // No probe: sq8_rename_squad is volatile, so a GET only ever earned a 405.
        !presence.isMissing(FunctionPresence.renameSquad)
    }

    func renameSquad(squadId: UUID, name: String?) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(RenameBody(squad: squadId, newName: name))
        let data = try await callOptionalRPC(FunctionPresence.renameSquad, body: body)
        let payload = try JSONDecoder().decode(RenamePayload.self, from: data)
        guard payload.ok else {
            throw BackendFailure.rejected(RenameFailure.message(payload.error ?? "missing"))
        }
    }

    func pushTokenRPCAvailable() async -> Bool {
        // No probe: sq8_register_device_token is volatile, so the old GET
        // (device_token=probe) could only earn a 405. The real POST is the check;
        // a 404 / PGRST202 on it is remembered for the session (FunctionPresence).
        !presence.isMissing(FunctionPresence.registerDeviceToken)
    }

    func registerPushToken(_ token: String) async throws {
        // 0039: also say which app this is, so the sender can use that bundle id
        // as the APNs topic. A server without 0039 answers the call with the new arguments
        // with PGRST202 (notSetUp); then the old 2-argument call registers the
        // token as before, and the bundle argument is skipped for the session.
        // Only the old call's answer marks the register function itself missing.
        // The same 0039 function takes an optional device_apns_environment, so
        // the sender can pick the sandbox or production APNs host per token.
        let bundle = PushBundle.normalized(deviceBundleIdentifier)
        let environment = deviceAPNsEnvironment
        if bundle != nil || environment != nil, !presence.isMissing(FunctionPresence.registerDeviceTokenBundle) {
            let body = try BackendJSON.encoder.encode(
                DeviceTokenBody(
                    deviceToken: token,
                    devicePlatform: "ios",
                    deviceBundleId: bundle,
                    deviceAPNsEnvironment: environment
                )
            )
            do {
                _ = try await http.send(
                    path: "rest/v1/rpc/\(FunctionPresence.registerDeviceToken)",
                    method: "POST",
                    body: body,
                    feature: .squad,
                    optional: true
                )
                return
            } catch let failure as BackendFailure {
                guard case .notSetUp = failure else { throw failure }
                presence.markMissing(FunctionPresence.registerDeviceTokenBundle)
            }
        }
        let body = try BackendJSON.encoder.encode(DeviceTokenBody(deviceToken: token, devicePlatform: "ios"))
        _ = try await callOptionalRPC(FunctionPresence.registerDeviceToken, body: body)
    }

    func unregisterPushToken(_ token: String) async throws {
        let body = try BackendJSON.encoder.encode(DeviceTokenOnly(deviceToken: token))
        _ = try await callOptionalRPC(FunctionPresence.unregisterDeviceToken, body: body)
    }

    func leaveAvailable() async -> Bool {
        // No probe: asking with a fake new_owner sent a "null" uuid and earned a 400.
        !presence.isMissing(FunctionPresence.leaveSquad)
    }

    func leaveSquad(newOwner: UUID?) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(LeaveBody(newOwner: newOwner))
        let data = try await callOptionalRPC(FunctionPresence.leaveSquad, body: body)
        let payload = try JSONDecoder().decode(LeavePayload.self, from: data)
        guard payload.ok else {
            throw InviteProblem.from(serverCode: payload.error ?? "already_left")
        }
    }

    private struct LeaveBody: Encodable {
        let newOwner: UUID?
        enum CodingKeys: String, CodingKey { case newOwner = "new_owner" }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if let newOwner {
                try container.encode(newOwner, forKey: .newOwner)
            } else {
                try container.encodeNil(forKey: .newOwner)
            }
        }
    }

    private struct LeavePayload: Decodable {
        let ok: Bool
        let error: String?
    }

    private func load(squadId: UUID) async throws -> SquadRecord {
        let squad = try await fetchSquad(squadId: squadId)
        let memberData = try await http.send(
            path: "rest/v1/sq8_squad_members",
            method: "GET",
            query: [
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "select", value: "user_id")
            ],
            feature: .squad
        )
        let memberIDs = try BackendJSON.decoder.decode([MemberRow].self, from: memberData).map(\.userId)
        let profiles = try await profiles(for: memberIDs)
        let members = memberIDs.map { id in
            let profile = profiles.first { $0.id == id }
            return SquadMemberRecord(
                id: id,
                displayName: profile?.displayName ?? "Player",
                defaultGame: profile?.defaultGame ?? "",
                isOwner: id == squad.ownerId
            )
        }
        return SquadRecord(id: squad.id, ownerId: squad.ownerId, name: squad.name, members: members)
    }

    private func fetchSquad(squadId: UUID) async throws -> SquadDetails {
        let squadData = try await http.send(
            path: "rest/v1/sq8_squads",
            method: "GET",
            query: [
                URLQueryItem(name: "id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "select", value: SquadSelect.columns)
            ],
            feature: .squad
        )
        let squads = try BackendJSON.decoder.decode([SquadDetails].self, from: squadData)
        guard let squad = squads.first else { throw BackendFailure.rejected("Group was not found.") }
        return squad
    }

    private func profiles(for ids: [UUID]) async throws -> [UserProfile] {
        guard !ids.isEmpty else { return [] }
        let list = ids.map(\.uuidString).joined(separator: ",")
        let data = try await http.send(
            path: "rest/v1/sq8_profiles",
            method: "GET",
            query: [
                URLQueryItem(name: "id", value: "in.(\(list))"),
                URLQueryItem(name: "select", value: "id,display_name,default_game")
            ],
            feature: .profile
        )
        return try BackendJSON.decoder.decode([UserProfile].self, from: data)
    }

    private struct Seat: Decodable {
        let squadId: UUID
        enum CodingKeys: String, CodingKey { case squadId = "squad_id" }
    }

    private struct MemberRow: Decodable {
        let userId: UUID
        enum CodingKeys: String, CodingKey { case userId = "user_id" }
    }

    private struct RenameBody: Encodable {
        let squad: UUID
        let newName: String?
        enum CodingKeys: String, CodingKey {
            case squad
            case newName = "new_name"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(squad, forKey: .squad)
            if let newName {
                try container.encode(newName, forKey: .newName)
            } else {
                try container.encodeNil(forKey: .newName)
            }
        }
    }

    private struct RenamePayload: Decodable {
        let ok: Bool
        let error: String?
    }

    private struct DeviceTokenBody: Encodable {
        let deviceToken: String
        let devicePlatform: String
        /// Omitted (not null) when nil, so the body is the old 2-argument call.
        var deviceBundleId: String? = nil
        var deviceAPNsEnvironment: String? = nil
        enum CodingKeys: String, CodingKey {
            case deviceToken = "device_token"
            case devicePlatform = "device_platform"
            case deviceBundleId = "device_bundle_id"
            case deviceAPNsEnvironment = "device_apns_environment"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(deviceToken, forKey: .deviceToken)
            try container.encode(devicePlatform, forKey: .devicePlatform)
            try container.encodeIfPresent(deviceBundleId, forKey: .deviceBundleId)
            try container.encodeIfPresent(deviceAPNsEnvironment, forKey: .deviceAPNsEnvironment)
        }
    }

    private struct DeviceTokenOnly: Encodable {
        let deviceToken: String
        enum CodingKeys: String, CodingKey { case deviceToken = "device_token" }
    }
}

enum RenameFailure {
    static func message(_ code: String) -> String {
        switch code {
        case "signed_out": "Sign in again before renaming."
        case "not_owner": "Only the owner can rename the group."
        case "name_length": "Use 40 characters or fewer."
        case "missing": "That group is gone."
        default: code
        }
    }
}

final class SupabaseChatService: ChatService {
    private let http: SupabaseHTTP
    /// Set by `repliesAvailable()`. Reads only select `reply_to_id` once it is known to exist.
    private var repliesSupported: Bool?
    /// Set by `bumpsAvailable()`. Reads select `kind,bump_of_id` only once 0032 is known to be there.
    private var bumpsSupported: Bool?
    /// Set by `photosAvailable()`. Reads select `attachments` only once 0035 is known to be there.
    private var photosSupported: Bool?
    /// Set by `unsendAvailable()`. Reads select `deleted_at` only once 0036 is known to be there.
    private var unsendSupported: Bool?

    /// Newest messages a full history read returns.
    static let historyLimit = 200

    /// `knownReplies` carries an earlier probe's yes, so a poll on a fresh service
    /// still selects `reply_to_id` without probing again.
    init(
        config: BackendConfig,
        accessToken: String,
        refresher: TokenRefreshing? = nil,
        transport: HTTPTransport = URLSessionTransport.shared,
        knownReplies: Bool? = nil,
        knownBumps: Bool? = nil,
        knownPhotos: Bool? = nil,
        knownUnsend: Bool? = nil
    ) {
        self.http = SupabaseHTTP(config: config, accessToken: accessToken, transport: transport, refresher: refresher)
        self.repliesSupported = knownReplies
        self.bumpsSupported = knownBumps
        self.photosSupported = knownPhotos
        self.unsendSupported = knownUnsend
    }

    func history(squadId: UUID) async throws -> [RemoteMessage] {
        try await fetch(squadId: squadId, after: nil)
    }

    /// `sent_at < t OR (sent_at = t AND id < cursor id)`, newest first with the
    /// paging index's order, then flipped to oldest first. Values are quoted so the
    /// timestamp's colons and offset can't be read as filter syntax.
    func older(squadId: UUID, before: ChatPageCursor, limit: Int) async throws -> [RemoteMessage] {
        guard let stamp = before.filterStamp else { return [] }
        let id = before.id.uuidString.lowercased()
        let data = try await http.send(
            path: "rest/v1/sq8_messages",
            method: "GET",
            query: [
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "or", value: "(sent_at.lt.\"\(stamp)\",and(sent_at.eq.\"\(stamp)\",id.lt.\(id)))"),
                URLQueryItem(name: "select", value: messageColumns),
                URLQueryItem(name: "order", value: "sent_at.desc,id.desc"),
                URLQueryItem(name: "limit", value: "\(limit)")
            ],
            feature: .messages
        )
        return try BackendJSON.decoder.decode([RemoteMessage].self, from: data).reversed()
    }

    func message(squadId: UUID, id: UUID) async throws -> RemoteMessage? {
        let data = try await http.send(
            path: "rest/v1/sq8_messages",
            method: "GET",
            query: [
                URLQueryItem(name: "id", value: "eq.\(id.uuidString)"),
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "select", value: messageColumns),
                URLQueryItem(name: "limit", value: "1")
            ],
            feature: .messages
        )
        return try BackendJSON.decoder.decode([RemoteMessage].self, from: data).first
    }

    func send(_ message: RemoteMessage) async throws -> SendReceipt {
        let body = try BackendJSON.encoder.encode(message)
        let data = try await http.send(
            path: "rest/v1/sq8_messages",
            method: "POST",
            body: body,
            prefer: "return=representation,resolution=ignore-duplicates",
            feature: .messages
        )
        let rows = (try? BackendJSON.decoder.decode([RemoteMessage].self, from: data)) ?? []
        if Self.matches(message, in: rows) { return .stored }
        let found = try await http.send(
            path: "rest/v1/sq8_messages",
            method: "GET",
            query: [
                URLQueryItem(name: "id", value: "eq.\(message.id.uuidString)"),
                URLQueryItem(name: "squad_id", value: "eq.\(message.squadId.uuidString)"),
                URLQueryItem(name: "select", value: "id,squad_id,sender_id,body,sent_at")
            ],
            feature: .messages
        )
        let stored = (try? BackendJSON.decoder.decode([RemoteMessage].self, from: found)) ?? []
        return Self.matches(message, in: stored) ? .stored : .missing
    }

    private static func matches(_ message: RemoteMessage, in rows: [RemoteMessage]) -> Bool {
        rows.contains { row in
            row.id == message.id
                && row.squadId == message.squadId
                && row.senderId == message.senderId
                && row.body == message.body
        }
    }

    func newer(squadId: UUID, after: Date) async throws -> [RemoteMessage] {
        try await fetch(squadId: squadId, after: after)
    }

    func markRead(squadId: UUID, userId: UUID, at: Date, messageId: UUID?) async throws {
        let body = try BackendJSON.encoder.encode(ReadWrite(userId: userId, squadId: squadId, lastReadAt: at, lastReadId: messageId))
        let conflict = [URLQueryItem(name: "on_conflict", value: "user_id,squad_id")]
        do {
            _ = try await http.send(
                path: "rest/v1/sq8_chat_read_state",
                method: "POST",
                query: conflict,
                body: body,
                prefer: "resolution=merge-duplicates,return=minimal",
                feature: .readState
            )
        } catch let failure as BackendFailure where isMissing(failure) {
        }
        do {
            _ = try await http.send(
                path: "rest/v1/sq8_message_reads",
                method: "POST",
                query: conflict,
                body: body,
                prefer: "resolution=merge-duplicates,return=minimal",
                feature: .readState
            )
        } catch let failure as BackendFailure where isMissing(failure) {
        }
    }

    func reactions(squadId: UUID) async throws -> [ReactionMark] {
        let data = try await http.send(
            path: "rest/v1/sq8_message_reactions",
            method: "GET",
            query: [
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "select", value: "message_id,user_id,emoji")
            ],
            feature: .messages
        )
        return try BackendJSON.decoder.decode([ReactionRow].self, from: data).map {
            ReactionMark(messageId: $0.messageId, userId: $0.userId, emoji: $0.emoji)
        }
    }

    func setReaction(squadId: UUID, messageId: UUID, userId: UUID, emoji: String, active: Bool) async throws {
        if !active {
            _ = try await http.send(
                path: "rest/v1/sq8_message_reactions",
                method: "DELETE",
                query: [
                    URLQueryItem(name: "message_id", value: "eq.\(messageId.uuidString)"),
                    URLQueryItem(name: "user_id", value: "eq.\(userId.uuidString)"),
                    URLQueryItem(name: "emoji", value: "eq.\(emoji)")
                ],
                feature: .messages
            )
            return
        }
        let body = try BackendJSON.encoder.encode(ReactionWrite(messageId: messageId, squadId: squadId, userId: userId, emoji: emoji))
        _ = try await http.send(
            path: "rest/v1/sq8_message_reactions",
            method: "POST",
            body: body,
            prefer: "return=minimal,resolution=ignore-duplicates",
            feature: .messages
        )
    }

    func reads(squadId: UUID) async throws -> [MemberRead] {
        let data = try await http.send(
            path: "rest/v1/sq8_message_reads",
            method: "GET",
            query: [
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "select", value: "user_id,last_read_at")
            ],
            feature: .readState
        )
        return try BackendJSON.decoder.decode([ReadRow].self, from: data).map {
            MemberRead(userId: $0.userId, lastReadAt: $0.lastReadAt)
        }
    }

    func ownReadAt(squadId: UUID, userId: UUID) async throws -> Date? {
        // sq8_message_reads is the live cursor. sq8_chat_read_state is the older
        // table and its GET is not part of this read.
        try await readStamp(path: "rest/v1/sq8_message_reads", squadId: squadId, userId: userId)
    }

    private func readStamp(path: String, squadId: UUID, userId: UUID) async throws -> Date? {
        do {
            let data = try await http.send(
                path: path,
                method: "GET",
                query: [
                    URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                    URLQueryItem(name: "user_id", value: "eq.\(userId.uuidString)"),
                    URLQueryItem(name: "select", value: "last_read_at")
                ],
                feature: .readState
            )
            return try BackendJSON.decoder.decode([StampRow].self, from: data).map(\.lastReadAt).max()
        } catch let failure as BackendFailure where isMissing(failure) {
            return nil
        }
    }

    private func isMissing(_ failure: BackendFailure) -> Bool {
        if case .notSetUp = failure { return true }
        return false
    }

    func repliesAvailable() async -> Bool {
        if let repliesSupported { return repliesSupported }
        let present = await replyColumnExists()
        repliesSupported = present
        return present
    }

    func bumpsAvailable() async -> Bool {
        if let bumpsSupported { return bumpsSupported }
        let present = await columnsExist("kind,bump_of_id")
        bumpsSupported = present
        return present
    }

    func photosAvailable() async -> Bool {
        if let photosSupported { return photosSupported }
        let present = await columnsExist("kind,attachments")
        photosSupported = present
        return present
    }

    func unsendAvailable() async -> Bool {
        if let unsendSupported { return unsendSupported }
        let present = await columnsExist("deleted_at")
        unsendSupported = present
        return present
    }

    /// One POST to 0036's RPC. The server checks you sent it and are still in
    /// the group, clears the content for everyone, and answers with the stamp.
    func unsend(squadId: UUID, messageId: UUID) async throws -> Date {
        let body = try JSONSerialization.data(withJSONObject: ["message": messageId.uuidString.lowercased()])
        let data = try await http.send(
            path: "rest/v1/rpc/sq8_unsend_message",
            method: "POST",
            body: body,
            feature: .messages,
            optional: true
        )
        guard let stamp = ChatUnsend.deletedAt(fromRPC: data) else {
            throw BackendFailure.rejected("sq8_unsend_bad_reply")
        }
        unsendSupported = true
        return stamp
    }

    private func replyColumnExists() async -> Bool {
        await columnsExist("reply_to_id")
    }

    /// A one-row read that names only `columns`. A missing column is a 400
    /// (42703 or PGRST204); any other failure also counts as not there.
    private func columnsExist(_ columns: String) async -> Bool {
        do {
            _ = try await http.send(
                path: "rest/v1/sq8_messages",
                method: "GET",
                query: [
                    URLQueryItem(name: "select", value: columns),
                    URLQueryItem(name: "limit", value: "1")
                ],
                feature: .messages,
                probe: true
            )
            return true
        } catch let failure as BackendFailure {
            if case .rejected(let message) = failure {
                return SpotProbe.columnPresent(status: 400, body: message)
            }
            return false
        } catch {
            return false
        }
    }

    private var messageColumns: String {
        var columns = "id,squad_id,sender_id,body,sent_at"
        if repliesSupported == true { columns += ",reply_to_id" }
        if bumpsSupported == true { columns += ",kind,bump_of_id" }
        if photosSupported == true { columns += bumpsSupported == true ? ",attachments" : ",kind,attachments" }
        if unsendSupported == true { columns += ",deleted_at" }
        return columns
    }

    /// A full read takes the newest `historyLimit` rows (it used to take the oldest)
    /// and returns them oldest first. A catch-up read after a stamp stays ascending.
    private func fetch(squadId: UUID, after: Date?) async throws -> [RemoteMessage] {
        var query = [
            URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
            URLQueryItem(name: "select", value: messageColumns),
            URLQueryItem(name: "order", value: after == nil ? "sent_at.desc,id.desc" : "sent_at.asc,id.asc"),
            URLQueryItem(name: "limit", value: "\(Self.historyLimit)")
        ]
        if let after, let text = BackendJSON.parseStamp(after) {
            query.append(URLQueryItem(name: "sent_at", value: "gt.\(text)"))
        }
        let data = try await http.send(
            path: "rest/v1/sq8_messages",
            method: "GET",
            query: query,
            feature: .messages
        )
        let rows = try BackendJSON.decoder.decode([RemoteMessage].self, from: data)
        return after == nil ? rows.reversed() : rows
    }

    private struct ReactionRow: Decodable {
        let messageId: UUID
        let userId: UUID
        let emoji: String
        enum CodingKeys: String, CodingKey {
            case messageId = "message_id"
            case userId = "user_id"
            case emoji
        }
    }

    private struct ReactionWrite: Encodable {
        let messageId: UUID
        let squadId: UUID
        let userId: UUID
        let emoji: String
        enum CodingKeys: String, CodingKey {
            case messageId = "message_id"
            case squadId = "squad_id"
            case userId = "user_id"
            case emoji
        }
    }

    private struct ReadRow: Decodable {
        let userId: UUID
        let lastReadAt: Date
        enum CodingKeys: String, CodingKey {
            case userId = "user_id"
            case lastReadAt = "last_read_at"
        }
    }

    private struct StampRow: Decodable {
        let lastReadAt: Date
        enum CodingKeys: String, CodingKey { case lastReadAt = "last_read_at" }
    }

    private struct ReadWrite: Encodable {
        let userId: UUID
        let squadId: UUID
        let lastReadAt: Date
        let lastReadId: UUID?
        enum CodingKeys: String, CodingKey {
            case userId = "user_id"
            case squadId = "squad_id"
            case lastReadAt = "last_read_at"
            case lastReadId = "last_read_id"
        }
    }
}

final class SupabaseInviteService: InviteServing {
    private let http: SupabaseHTTP

    init(
        config: BackendConfig,
        accessToken: String,
        refresher: TokenRefreshing? = nil,
        transport: HTTPTransport = URLSessionTransport.shared
    ) {
        self.http = SupabaseHTTP(config: config, accessToken: accessToken, transport: transport, refresher: refresher)
    }

    func createInvite() async throws -> InviteTicket {
        let data = try await http.send(
            path: "rest/v1/rpc/sq8_create_invite",
            method: "POST",
            body: Data("{}".utf8),
            feature: .squad
        )
        let payload = try JSONDecoder().decode(InvitePayload.self, from: data)
        guard payload.ok, let code = payload.code, let squadId = payload.squadId else {
            throw InviteProblem.from(serverCode: payload.error ?? "not_owner")
        }
        return InviteTicket(code: code, squadId: squadId)
    }

    func memberInvite() async throws -> InviteTicket {
        let data: Data
        do {
            data = try await http.send(
                path: "rest/v1/rpc/sq8_member_invite",
                method: "POST",
                body: Data("{}".utf8),
                feature: .squad
            )
        } catch BackendFailure.notSetUp {
            // 0029 isn't applied: the owner can still make one the old way.
            do {
                return try await createInvite()
            } catch InviteProblem.notOwner {
                throw InviteProblem.memberInvitesNotSetUp
            }
        }
        let payload = try JSONDecoder().decode(InvitePayload.self, from: data)
        guard payload.ok, let code = payload.code, let squadId = payload.squadId else {
            throw InviteProblem.from(serverCode: payload.error ?? "not_member")
        }
        return InviteTicket(code: code, squadId: squadId, expiresAt: payload.expiresAt.flatMap(BackendJSON.parse))
    }

    func join(code: String) async throws -> UUID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(JoinBody(code: code))
        let data = try await http.send(
            path: "rest/v1/rpc/sq8_join_with_code",
            method: "POST",
            body: body,
            feature: .squad
        )
        let payload = try JSONDecoder().decode(InvitePayload.self, from: data)
        guard payload.ok, let squadId = payload.squadId else {
            throw InviteProblem.from(serverCode: payload.error ?? "invalid")
        }
        return squadId
    }

    private struct JoinBody: Encodable {
        let code: String
    }

    private struct InvitePayload: Decodable {
        let ok: Bool
        let error: String?
        let code: String?
        let squadId: UUID?
        let expiresAt: String?
        enum CodingKeys: String, CodingKey {
            case ok, error, code
            case squadId = "squad_id"
            case expiresAt = "expires_at"
        }
    }
}

final class SupabaseSpotService: SpotServing {
    private let http: SupabaseHTTP
    private var cachedCapabilities: SpotServerCapabilities?

    init(
        config: BackendConfig,
        accessToken: String,
        refresher: TokenRefreshing? = nil,
        transport: HTTPTransport = URLSessionTransport.shared
    ) {
        self.http = SupabaseHTTP(config: config, accessToken: accessToken, transport: transport, refresher: refresher)
    }

    func current(squadId: UUID) async throws -> SpotCall? {
        let caps = await serverCapabilities()
        if caps.expiry {
            do {
                return try await readOpen(squadId: squadId, capabilities: caps)
            } catch let failure as BackendFailure where isFunctionMissing(failure) {
                cachedCapabilities?.expiry = false
            }
        }
        let fresh = cachedCapabilities ?? caps
        return try await readTable(squadId: squadId, capabilities: fresh)
    }

    func call(squadId: UUID, game: String, startsAt: Date) async throws -> UUID {
        let body = try BackendJSON.encoder.encode(CallBody(squad: squadId, game: game, startsAt: startsAt))
        let data = try await performAction(path: "rest/v1/rpc/sq8_call_spot", body: body)
        return try JSONDecoder().decode(UUID.self, from: data)
    }

    func rsvp(callId: UUID, response: String) async throws {
        let body = try BackendJSON.encoder.encode(RsvpBody(callId: callId, response: response))
        _ = try await performAction(path: "rest/v1/rpc/sq8_rsvp_spot", body: body)
    }

    func lock(callId: UUID) async throws {
        // 0020 redefines sq8_lock_spot with the Ready gate. The merged app calls
        // this name, so this client does too. The capability read only tells
        // the UI whether that gate is on the server yet.
        _ = await serverCapabilities()
        let body = try BackendJSON.encoder.encode(CallIdBody(callId: callId))
        _ = try await performAction(path: "rest/v1/rpc/sq8_lock_spot", body: body)
    }

    func cancel(callId: UUID) async throws {
        _ = try await performAction(path: "rest/v1/rpc/sq8_cancel_spot", body: try BackendJSON.encoder.encode(CallIdBody(callId: callId)))
    }

    func end(callId: UUID) async throws {
        _ = try await performAction(path: "rest/v1/rpc/sq8_end_spot", body: try BackendJSON.encoder.encode(CallIdBody(callId: callId)))
    }

    func setReady(callId: UUID, userId _: UUID, ready: Bool) async throws {
        let caps = await serverCapabilities()
        guard caps.ready else { throw SpotProblem.badResponse }
        let body = try BackendJSON.encoder.encode(ReadyBody(callId: callId, ready: ready))
        do {
            _ = try await perform(path: "rest/v1/rpc/sq8_set_spot_ready", body: body)
            return
        } catch let failure as BackendFailure where isFunctionMissing(failure) {
            cachedCapabilities?.ready = false
            throw SpotProblem.badResponse
        }
    }

    func serverCapabilities() async -> SpotServerCapabilities {
        if let cachedCapabilities { return cachedCapabilities }
        // Two read-only column reads, nothing else. See SpotServerCapabilities.fromColumns.
        let seatColumn = await columnExists(path: "rest/v1/sq8_spot_calls", column: "seat_target")
        let readyColumn = await columnExists(path: "rest/v1/sq8_spot_rsvps", column: "ready")
        let found = SpotServerCapabilities.fromColumns(seatTarget: seatColumn ?? false, ready: readyColumn ?? false)
        // An inconclusive read (offline, 500) isn't evidence a column is missing:
        // use the safe answer this time and ask again next time.
        if seatColumn != nil && readyColumn != nil { cachedCapabilities = found }
        return found
    }

    private func readOpen(squadId: UUID, capabilities: SpotServerCapabilities) async throws -> SpotCall? {
        let body = try BackendJSON.encoder.encode(SquadReadBody(squad: squadId))
        let data = try await perform(path: "rest/v1/rpc/sq8_read_open_spot", body: body)
        let payload = try BackendJSON.decoder.decode(OpenSpotPayload.self, from: data)
        guard let row = payload.call else { return nil }
        let seats = payload.rsvps.map {
            SpotRsvp(userId: $0.userId, name: "Player", response: $0.response, starter: $0.starter, ready: $0.ready ?? false)
        }
        var reading = capabilities
        if row.seatTarget != nil { reading.seatTarget = true }
        return row.call(rsvps: seats, capabilities: reading)
    }

    private func readTable(squadId: UUID, capabilities: SpotServerCapabilities) async throws -> SpotCall? {
        let callSelect = capabilities.seatTarget
            ? "id,squad_id,caller_id,game,called_at,join_until,locked_at,closed_at,status,seat_target"
            : "id,squad_id,caller_id,game,called_at,join_until,locked_at,closed_at,status"
        let data = try await http.send(
            path: "rest/v1/sq8_spot_calls",
            method: "GET",
            query: [
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "closed_at", value: "is.null"),
                URLQueryItem(name: "select", value: callSelect),
                URLQueryItem(name: "order", value: "called_at.desc"),
                URLQueryItem(name: "limit", value: "1")
            ],
            feature: .squad
        )
        let rows = try BackendJSON.decoder.decode([CallRow].self, from: data)
        guard let row = rows.first else { return nil }
        let seats = try await rsvps(callId: row.id, includeReady: capabilities.ready)
        return row.call(rsvps: seats, capabilities: capabilities)
    }

    private func rsvps(callId: UUID, includeReady: Bool) async throws -> [SpotRsvp] {
        let select = includeReady ? "user_id,response,starter,ready" : "user_id,response,starter"
        let data = try await http.send(
            path: "rest/v1/sq8_spot_rsvps",
            method: "GET",
            query: [
                URLQueryItem(name: "call_id", value: "eq.\(callId.uuidString)"),
                URLQueryItem(name: "select", value: select)
            ],
            feature: .squad
        )
        return try BackendJSON.decoder.decode([RsvpRow].self, from: data).map {
            SpotRsvp(userId: $0.userId, name: "Player", response: $0.response, starter: $0.starter, ready: $0.ready ?? false)
        }
    }

    /// True when the read works, false when the server says the column (or its
    /// table) isn't there, nil for any other failure.
    private func columnExists(path: String, column: String) async -> Bool? {
        do {
            _ = try await http.send(
                path: path,
                method: "GET",
                query: [
                    URLQueryItem(name: "select", value: column),
                    URLQueryItem(name: "limit", value: "1")
                ],
                feature: .squad,
                probe: true
            )
            return true
        } catch let failure as BackendFailure {
            if case .notSetUp = failure { return false }
            return MissingColumn.matches(failure) ? false : nil
        } catch {
            return nil
        }
    }

    private func isFunctionMissing(_ failure: BackendFailure) -> Bool {
        if case .notSetUp = failure { return true }
        if case .rejected(let message) = failure {
            return !SpotProbe.functionPresent(status: 400, body: message)
        }
        return false
    }

    /// Call, RSVP, lock, cancel, and end. A missing function is `.unavailable`, so
    /// the card says the server isn't set up instead of showing PostgREST's text.
    private func performAction(path: String, body: Data) async throws -> Data {
        do {
            return try await perform(path: path, body: body)
        } catch let failure as BackendFailure {
            if case .notSetUp = failure { throw SpotProblem.unavailable }
            throw failure
        } catch let problem as SpotProblem {
            throw SpotProblem.unavailableIfMissing(problem)
        }
    }

    /// Finished calls for the thread. Two GETs on tables members can already read:
    /// the calls, then their RSVPs. Nothing is written.
    func history(squadId: UUID, limit: Int) async throws -> [SpotCall] {
        let caps = await serverCapabilities()
        let callSelect = caps.seatTarget
            ? "id,squad_id,caller_id,game,called_at,join_until,locked_at,closed_at,status,seat_target"
            : "id,squad_id,caller_id,game,called_at,join_until,locked_at,closed_at,status"
        let data = try await http.send(
            path: "rest/v1/sq8_spot_calls",
            method: "GET",
            query: [
                URLQueryItem(name: "squad_id", value: "eq.\(squadId.uuidString)"),
                URLQueryItem(name: "status", value: "in.(ended,cancelled,expired)"),
                URLQueryItem(name: "select", value: callSelect),
                URLQueryItem(name: "order", value: "called_at.desc"),
                URLQueryItem(name: "limit", value: String(max(1, limit)))
            ],
            feature: .squad
        )
        let rows = try BackendJSON.decoder.decode([CallRow].self, from: data)
        guard !rows.isEmpty else { return [] }
        let ids = rows.map { $0.id.uuidString.lowercased() }.joined(separator: ",")
        let seatData = try await http.send(
            path: "rest/v1/sq8_spot_rsvps",
            method: "GET",
            query: [
                URLQueryItem(name: "call_id", value: "in.(\(ids))"),
                URLQueryItem(name: "select", value: "call_id,user_id,response,starter")
            ],
            feature: .squad
        )
        let seats = try BackendJSON.decoder.decode([HistoryRsvpRow].self, from: seatData)
        return rows.map { row in
            let mine = seats.filter { $0.callId == row.id }.map {
                SpotRsvp(userId: $0.userId, name: "Player", response: $0.response, starter: $0.starter, ready: false)
            }
            return row.call(rsvps: mine, capabilities: caps)
        }
    }

    private struct HistoryRsvpRow: Decodable {
        let callId: UUID
        let userId: UUID
        let response: String
        let starter: Bool
        enum CodingKeys: String, CodingKey {
            case response, starter
            case callId = "call_id"
            case userId = "user_id"
        }
    }

    private func perform(path: String, body: Data) async throws -> Data {
        do {
            return try await http.send(path: path, method: "POST", body: body, feature: .squad)
        } catch let failure as BackendFailure {
            if case .rejected(let message) = failure { throw SpotProblem.from(serverMessage: message) }
            throw failure
        }
    }

    private struct CallRow: Decodable {
        let id: UUID
        let squadId: UUID
        let callerId: UUID
        let game: String
        let calledAt: Date
        let joinUntil: Date
        let lockedAt: Date?
        let closedAt: Date?
        let status: String
        let seatTarget: Int?

        enum CodingKeys: String, CodingKey {
            case id, game, status
            case squadId = "squad_id"
            case callerId = "caller_id"
            case calledAt = "called_at"
            case joinUntil = "join_until"
            case lockedAt = "locked_at"
            case closedAt = "closed_at"
            case seatTarget = "seat_target"
        }

        func call(rsvps: [SpotRsvp], capabilities: SpotServerCapabilities) -> SpotCall {
            SpotCall(
                id: id,
                squadId: squadId,
                callerId: callerId,
                game: game,
                calledAt: calledAt,
                joinUntil: joinUntil,
                lockedAt: lockedAt,
                closedAt: closedAt,
                status: SpotCallStatus(rawValue: status) ?? .open,
                rsvps: rsvps,
                seatTarget: capabilities.seatTarget ? seatTarget : nil,
                serverOwnsLock: capabilities.gatedLock,
                serverOwnsExpiry: capabilities.expiry
            )
        }
    }

    private struct RsvpRow: Decodable {
        let userId: UUID
        let response: String
        let starter: Bool
        let ready: Bool?
        enum CodingKeys: String, CodingKey {
            case response, starter, ready
            case userId = "user_id"
        }
    }

    private struct OpenSpotPayload: Decodable {
        let call: CallRow?
        let rsvps: [RsvpRow]
    }

    private struct SquadReadBody: Encodable {
        let squad: UUID
    }

    private struct ReadyBody: Encodable {
        let callId: UUID
        let ready: Bool
        enum CodingKeys: String, CodingKey {
            case ready
            case callId = "call_id"
        }
    }

    private struct CallBody: Encodable {
        let squad: UUID
        let game: String
        let startsAt: Date
        enum CodingKeys: String, CodingKey {
            case squad, game
            case startsAt = "starts_at"
        }
    }

    private struct RsvpBody: Encodable {
        let callId: UUID
        let response: String
        enum CodingKeys: String, CodingKey {
            case response
            case callId = "call_id"
        }
    }

    private struct CallIdBody: Encodable {
        let callId: UUID
        enum CodingKeys: String, CodingKey { case callId = "call_id" }
    }
}
