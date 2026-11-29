import Foundation

/// Chat photos in the private `sq8-chat-media` bucket (0034). Members of a
/// group can read and add objects under `<squad_id>/...`; nobody else can.
/// Reads go through short-lived signed URLs, cached until shortly before they
/// expire; the bytes are cached by path (an object is never overwritten).
protocol ChatMediaServing: AnyObject {
    /// True when the bucket answers for this group. False when it isn't there
    /// (0034 not applied) or the probe fails, so Add photos stays hidden.
    func available(squadId: UUID) async -> Bool
    /// Stores one JPEG at `path`. An object that's already there counts as
    /// stored (a retry after a lost answer). Throws `notSetUp(.messages)` when
    /// the bucket is missing.
    func upload(path: String, jpeg: Data) async throws
    /// The JPEG at `path`, from the cache when it's there.
    func download(path: String) async throws -> Data
}

/// Bytes by object path: memory first, then disk (Caches). Objects are
/// immutable (no update policy), so a path's bytes never change.
final class ChatMediaCache: @unchecked Sendable {
    static let shared = ChatMediaCache(directory: ChatMediaCache.standardDirectory())

    private let memory = NSCache<NSString, NSData>()
    private let directory: URL?
    private let lock = NSLock()

    init(directory: URL?) {
        self.directory = directory
        memory.totalCostLimit = 64 * 1024 * 1024
    }

    static func standardDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent("SquadSync", isDirectory: true)
            .appendingPathComponent("ChatMedia", isDirectory: true)
    }

    /// A flat, safe file name for a path (`<squad>/<message>/<n>.jpg`).
    static func fileName(for path: String) -> String {
        path.replacingOccurrences(of: "/", with: "_")
    }

    func data(for path: String) -> Data? {
        if let hit = memory.object(forKey: path as NSString) { return hit as Data }
        guard let directory else { return nil }
        let url = directory.appendingPathComponent(Self.fileName(for: path))
        guard let data = try? Data(contentsOf: url) else { return nil }
        memory.setObject(data as NSData, forKey: path as NSString, cost: data.count)
        return data
    }

    func store(_ data: Data, for path: String) {
        memory.setObject(data as NSData, forKey: path as NSString, cost: data.count)
        guard let directory else { return }
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(Self.fileName(for: path)), options: .atomic)
    }

    func removeAll() {
        memory.removeAllObjects()
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

final class SupabaseChatMediaService: ChatMediaServing {
    private let http: SupabaseHTTP
    private let config: BackendConfig
    private let transport: HTTPTransport
    private let cache: ChatMediaCache
    private var signed = ChatSignedURLCache()
    private let now: () -> Date

    init(
        config: BackendConfig,
        accessToken: String,
        refresher: TokenRefreshing? = nil,
        transport: HTTPTransport = URLSessionTransport.shared,
        cache: ChatMediaCache = .shared,
        now: @escaping () -> Date = Date.init
    ) {
        self.config = config
        self.transport = transport
        self.cache = cache
        self.now = now
        self.http = SupabaseHTTP(config: config, accessToken: accessToken, transport: transport, refresher: refresher)
    }

    /// One list call in the group's folder. An empty list is a yes.
    func available(squadId: UUID) async -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: [
            "prefix": squadId.uuidString.lowercased(),
            "limit": 1
        ]) else { return false }
        do {
            _ = try await http.send(path: "storage/v1/object/list/\(ChatPhotoPath.bucket)", method: "POST", body: body, feature: .messages, probe: true)
            return true
        } catch {
            return false
        }
    }

    func upload(path: String, jpeg: Data) async throws {
        do {
            // No x-upsert: objects are write-once (0034 has no update policy).
            _ = try await http.send(
                path: "storage/v1/object/\(ChatPhotoPath.bucket)/\(path)",
                method: "POST",
                body: jpeg,
                feature: .messages,
                contentType: ChatPhotoPath.mime,
                headers: ["cache-control": "31536000"]
            )
        } catch let failure as BackendFailure {
            if case .rejected(let text) = failure {
                if ChatPhotoPath.isDuplicate(text) { cache.store(jpeg, for: path); return }
                if ChatPhotoPath.isMissingBucket(text) { throw BackendFailure.notSetUp(.messages) }
            }
            throw failure
        }
        // Our own photo never needs downloading again.
        cache.store(jpeg, for: path)
    }

    func download(path: String) async throws -> Data {
        if let hit = cache.data(for: path) { return hit }
        let url = try await signedURL(for: path)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            if RequestNoise.isCancellation(error) { throw error }
            throw BackendFailure.reconnecting
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            // An expired or refused URL: sign again next time.
            signed.forget(path)
            throw BackendFailure.rejected("Photo download failed.")
        }
        cache.store(data, for: path)
        return data
    }

    private func signedURL(for path: String) async throws -> URL {
        if let hit = signed.url(for: path, now: now()) { return hit }
        guard let base = config.url else { throw BackendFailure.notConfigured }
        let body = try JSONSerialization.data(withJSONObject: ["expiresIn": Int(ChatSignedURLCache.lifetime)])
        let signedAt = now()
        let data: Data
        do {
            data = try await http.send(
                path: "storage/v1/object/sign/\(ChatPhotoPath.bucket)/\(path)",
                method: "POST",
                body: body,
                feature: .messages
            )
        } catch let failure as BackendFailure {
            if case .rejected(let text) = failure, ChatPhotoPath.isMissingBucket(text) { throw BackendFailure.notSetUp(.messages) }
            throw failure
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let relative = (object?["signedURL"] as? String) ?? (object?["signedUrl"] as? String),
              let url = ChatSignedURLCache.absolute(base: base, signed: relative) else {
            throw BackendFailure.rejected("Photo link missing.")
        }
        signed.store(url, for: path, signedAt: signedAt)
        return url
    }
}

/// The mock bucket for the simulator and unit tests: bytes in memory, with
/// switches for a missing bucket, slow uploads, failed uploads and failed reads.
final class MockChatMediaService: ChatMediaServing {
    private(set) var objects: [String: Data] = [:]
    /// Mock of a server without 0034 (no bucket).
    var bucketMissing: Bool
    /// Seconds each upload takes, so the progress state can be seen.
    var uploadDelay: TimeInterval
    /// The next this-many uploads fail like a dropped connection.
    var failingUploads: Int
    /// Every read fails until this is turned off (the failed placeholder).
    var downloadsDown: Bool
    /// Once this many uploads have reached the bucket, the next one drops (once).
    var failAfter: Int?
    /// Uploads that reached the bucket (duplicates included).
    private(set) var uploadAttempts = 0

    init(bucketMissing: Bool = false, uploadDelay: TimeInterval = 0, failingUploads: Int = 0, downloadsDown: Bool = false) {
        self.bucketMissing = bucketMissing
        self.uploadDelay = uploadDelay
        self.failingUploads = failingUploads
        self.downloadsDown = downloadsDown
    }

    func seed(_ data: Data, at path: String) {
        objects[path] = data
    }

    func available(squadId: UUID) async -> Bool { !bucketMissing }

    func upload(path: String, jpeg: Data) async throws {
        if bucketMissing { throw BackendFailure.notSetUp(.messages) }
        if uploadDelay > 0 {
            try await Task.sleep(nanoseconds: UInt64(uploadDelay * 1_000_000_000))
        }
        #if DEBUG
        if NetworkFault.shared.isOffline { throw BackendFailure.reconnecting }
        #endif
        if let failAfter, uploadAttempts == failAfter {
            self.failAfter = nil
            throw BackendFailure.reconnecting
        }
        if failingUploads > 0 {
            failingUploads -= 1
            throw BackendFailure.reconnecting
        }
        uploadAttempts += 1
        guard jpeg.count <= ChatPhotoPath.maxBytes else {
            throw BackendFailure.rejected("The object exceeded the maximum allowed size")
        }
        if objects[path] != nil { return }
        objects[path] = jpeg
    }

    func download(path: String) async throws -> Data {
        if bucketMissing { throw BackendFailure.notSetUp(.messages) }
        if downloadsDown { throw BackendFailure.reconnecting }
        guard let data = objects[path] else { throw BackendFailure.rejected("Object not found") }
        return data
    }
}
