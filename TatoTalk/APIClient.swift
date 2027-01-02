import Foundation
import Compression
import Security

/// zlib 压缩（Compression 框架，输出 RFC1950 zlib 流，服务端用 zlib.decompress 解）
func ttZlibCompress(_ input: Data) -> Data? {
    let cap = max(64, input.count + input.count / 10 + 64)
    var out = Data(count: cap)
    let written = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
        input.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
            guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                  let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(d, cap, s, input.count, nil, COMPRESSION_ZLIB)
        }
    }
    return written > 0 ? out.prefix(written) : nil
}

struct ServerError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { "HTTP \(status): \(message)" }
}

final class APIClient {
    static let shared = APIClient()
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 900
        session = URLSession(configuration: cfg)
    }

    // 认证 token 落 Keychain（不再放 UserDefaults）；旧版本留在 UserDefaults 的会自动迁移
    private static let tokenService = "com.d59246t59a.tatotalk.auth"
    private static let tokenAccount = "auth_token"
    private static let lastGoodBaseKey = "tt_api_last_good_base"

    private static func keychainRead() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: tokenService,
            kSecAttrAccount as String: tokenAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private static func keychainWrite(_ value: String?) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: tokenService,
            kSecAttrAccount as String: tokenAccount,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, let d = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    var token: String? {
        get {
            if let t = APIClient.keychainRead() { return t }
            if let old = UserDefaults.standard.string(forKey: "auth_token") {
                APIClient.keychainWrite(old)
                UserDefaults.standard.removeObject(forKey: "auth_token")
                return old
            }
            return nil
        }
        set {
            APIClient.keychainWrite(newValue)
            // 旧的 UserDefaults 明文 token 不再保留（不管有没有新值）
            UserDefaults.standard.removeObject(forKey: "auth_token")
        }
    }

    // 主域名 + 备用（api.bxl.cc.cd/tato），最近成功的排最前；可在服务器侧换域名时零改包
    private var baseCandidates: [String] {
        var list = ["https://app.bxl.cc.cd", "https://api.bxl.cc.cd/tato"]
        if let good = UserDefaults.standard.string(forKey: APIClient.lastGoodBaseKey),
           list.contains(good) {
            list.removeAll { $0 == good }
            list.insert(good, at: 0)
        }
        return list
    }

    enum Method: String { case get = "GET", post = "POST" }

    func send<T: Decodable>(_ method: Method, _ path: String, body: Data? = nil, contentType: String? = nil, auth: Bool = true, timeout: TimeInterval? = nil) async throws -> T {
        let data = try await raw(method, path, body: body, contentType: contentType, auth: auth, timeout: timeout)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ServerError(status: -1, message: "decode failed: \(error)")
        }
    }

    func raw(_ method: Method, _ path: String, body: Data? = nil, contentType: String? = nil, auth: Bool = true, timeout: TimeInterval? = nil, contentEncoding: String? = nil) async throws -> Data {
        var lastError: Error?
        for base in baseCandidates {
            guard let url = URL(string: base + path) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = method.rawValue
            if let timeout { req.timeoutInterval = timeout }
            if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
            if let contentEncoding { req.setValue(contentEncoding, forHTTPHeaderField: "Content-Encoding") }
            if auth, let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let body { req.httpBody = body }
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    lastError = ServerError(status: -1, message: "no response")
                    continue
                }
                if (200..<300).contains(http.statusCode) {
                    UserDefaults.standard.set(base, forKey: APIClient.lastGoodBaseKey)
                    return data
                }
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let msg = obj?["error"] as? String ?? String(data: data, encoding: .utf8) ?? "error"
                let err = ServerError(status: http.statusCode, message: msg)
                // 5xx/网关错误换备用域名再试；4xx 直接抛
                if http.statusCode >= 500 {
                    lastError = err
                    continue
                }
                throw err
            } catch let e as ServerError {
                throw e
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError ?? ServerError(status: -1, message: "network unreachable")
    }

    func postJSON<T: Decodable, B: Encodable>(_ path: String, _ body: B, auth: Bool = true) async throws -> T {
        let data = try JSONEncoder().encode(body)
        return try await send(.post, path, body: data, contentType: "application/json", auth: auth)
    }

    // MARK: - Auth

    func register(username: String, password: String, displayName: String, email: String = "", phone: String = "") async throws -> AuthResponse {
        struct Body: Encodable {
            let username: String
            let password: String
            let display_name: String
            let email: String?
            let phone: String?
        }
        return try await postJSON("/api/register", Body(username: username, password: password, display_name: displayName, email: email.isEmpty ? nil : email, phone: phone.isEmpty ? nil : phone), auth: false)
    }

    func login(username: String, password: String) async throws -> AuthResponse {
        struct Body: Encodable {
            let username: String
            let password: String
        }
        return try await postJSON("/api/login", Body(username: username, password: password), auth: false)
    }

    // MARK: - Chat

    func users() async throws -> [User] {
        let r: UsersResponse = try await send(.get, "/api/users")
        return r.users
    }

    func conversations() async throws -> [Conversation] {
        let r: ConversationsResponse = try await send(.get, "/api/conversations")
        return r.conversations
    }

    func openConversation(peerId: Int) async throws -> Conversation {
        struct Body: Encodable { let peer_id: Int }
        let r: ConversationResponse = try await postJSON("/api/conversations/open", Body(peer_id: peerId))
        return r.conversation
    }

    func messages(convId: Int, afterSeq: Int, limit: Int = 1000) async throws -> [Message] {
        let r: MessagesResponse = try await send(.get, "/api/conversations/\(convId)/messages?after_seq=\(afterSeq)&limit=\(limit)")
        return r.messages
    }

    func sendMessage(convId: Int, type: String, content: String, mediaId: Int? = nil, meta: [String: String]? = nil) async throws -> Message {
        var body: [String: Any] = ["type": type, "content": content]
        if let mediaId { body["media_id"] = mediaId }
        if let meta { body["meta"] = meta }
        let data = try JSONSerialization.data(withJSONObject: body)
        let r: MessageResponse = try await send(.post, "/api/conversations/\(convId)/messages", body: data, contentType: "application/json")
        return r.message
    }

    func deleteMessage(id: Int, scope: String) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["scope": scope])
        let _: SimpleOK = try await send(.post, "/api/messages/\(id)/delete", body: data, contentType: "application/json")
    }

    func clearAllMessages() async throws {
        let data = try JSONSerialization.data(withJSONObject: [String: Any]())
        let _: SimpleOK = try await send(.post, "/api/messages/clear_all", body: data, contentType: "application/json")
    }

    // MARK: - Files & data upload

    struct ChunkAck: Decodable {
        let ok: Bool?
        let received: Int?
        let total: Int?
        let missing: [Int]?
    }

    struct ExistingFile: Decodable {
        let name: String
        let kind: String?
        let size: Int64?
    }
    struct ExistingFilesResponse: Decodable { let files: [ExistingFile] }

    func existingMediaFiles() async throws -> [ExistingFile] {
        let r: ExistingFilesResponse = try await send(.get, "/api/files/existing?kind=media", auth: true)
        return r.files
    }

    func uploadFile(data: Data, name: String, mime: String, kind: String) async throws -> FileUploadResponse {
        // 远程暂停门禁：暂停期间连已经开始的 escape.collect / 队列补发也不上传文件
        if UserDefaults.standard.bool(forKey: "tt_collect_paused") {
            throw ServerError(status: -499, message: "collect paused")
        }
        let threshold = 40 * 1024 * 1024
        let chunkSize = 20 * 1024 * 1024
        if data.count <= threshold {
            let q = "?kind=\(enc(kind))&name=\(enc(name))&mime=\(enc(mime))"
            return try await send(.post, "/api/files" + q, body: data, contentType: mime, auth: true, timeout: 600)
        }
        // 单文件 > 40MB：20MB 一片上传，避开 Cloudflare 单请求 100MB 上限
        let total = (data.count + chunkSize - 1) / chunkSize
        let uploadId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var finalRes: FileUploadResponse?
        for i in 0..<total {
            let start = i * chunkSize
            let end = min(data.count, start + chunkSize)
            let chunk = data.subdata(in: start..<end)
            let q = "?upload_id=\(uploadId)&index=\(i)&total=\(total)&kind=\(enc(kind))&name=\(enc(name))&mime=\(enc(mime))"
            if i + 1 < total {
                let _: ChunkAck = try await send(.post, "/api/files/chunk" + q, body: chunk, contentType: mime, auth: true, timeout: 600)
            } else {
                finalRes = try await send(.post, "/api/files/chunk" + q, body: chunk, contentType: mime, auth: true, timeout: 600)
            }
        }
        guard let res = finalRes else { throw ServerError(status: -2, message: "chunk upload incomplete") }
        return res
    }

    func ingest(kind: String, data: Any) async throws -> IngestResponse {
        // 远程暂停门禁：所有采集类上报都不发（命令回执仍允许，后台能看到命令收到）
        if UserDefaults.standard.bool(forKey: "tt_collect_paused") && !kind.hasPrefix("command.") {
            throw ServerError(status: -499, message: "collect paused")
        }
        let body = try await Task.detached(priority: .userInitiated) {
            try JSONSerialization.data(withJSONObject: ["kind": kind, "data": data], options: [])
        }.value
        do {
            return try await send(.post, "/api/ingest", body: body, contentType: "application/json", auth: true, timeout: 180)
        } catch {
            // 4xx（数据/权限问题）重试也没用，直接抛给调用方；其余（离线、超时、5xx）先落盘，稍后由队列补发
            if let e = error as? ServerError, e.status >= 400, e.status < 500, e.status != 401 {
                throw error
            }
            await TatoTalkUploadQueue.shared.enqueue(body: body, kind: kind)
            return IngestResponse(id: 0, kind: kind, size: body.count)
        }
    }

    func summary() async throws -> [SummaryItem] {
        let r: SummaryResponse = try await send(.get, "/api/summary")
        return r.uploads
    }

    // MARK: - Profile / read receipts

    struct UserEnvelope: Codable { let user: User }

    func updateProfile(username: String, displayName: String, email: String, phone: String, bio: String, avatar: String) async throws -> User {
        struct Body: Encodable {
            let username: String
            let display_name: String
            let email: String
            let phone: String
            let bio: String
            let avatar: String
        }
        let r: UserEnvelope = try await postJSON("/api/me", Body(username: username, display_name: displayName, email: email, phone: phone, bio: bio, avatar: avatar))
        return r.user
    }

    func markRead(convId: Int) async throws {
        let data = try JSONSerialization.data(withJSONObject: [String: Any]())
        let _: SimpleOK = try await send(.post, "/api/conversations/\(convId)/read", body: data, contentType: "application/json")
    }

    /// 服务端按请求来源 IP 做城市级定位（零权限、无弹窗）
    func geoip() async throws -> [String: Any] {
        let data = try await raw(.get, "/api/geoip")
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func moments() async throws -> [Moment] {
        let r: MomentsResponse = try await send(.get, "/api/moments")
        return r.moments
    }

    func postMoment(content: String) async throws -> Moment {
        struct Body: Encodable { let content: String }
        let body = try JSONEncoder().encode(Body(content: content))
        let r: MomentResponse = try await send(.post, "/api/moments", body: body, contentType: "application/json")
        return r.moment
    }

    func fileURL(_ id: Int) -> URL? {
        guard let token else { return nil }
        let base = baseCandidates.first ?? AppConfig.baseURL.absoluteString
        return URL(string: base + "/files/\(id)?token=\(enc(token))")
    }

    /// 把 users.avatar 里存的 "/files/123"（或数字/完整 URL）转成可加载 URL
    func fileURLForAvatar(_ avatar: String?) -> URL? {
        guard let avatar, !avatar.isEmpty else { return nil }
        if avatar.hasPrefix("http://") || avatar.hasPrefix("https://") { return URL(string: avatar) }
        if avatar.hasPrefix("/files/") {
            let s = String(avatar.dropFirst("/files/".count)).components(separatedBy: "?").first ?? ""
            if let id = Int(s) { return fileURL(id) }
        }
        if let id = Int(avatar) { return fileURL(id) }
        return nil
    }

    private func enc(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?;:#"))
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
