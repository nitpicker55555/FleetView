import Foundation

/// Remembers the ETag of each URL fetched, so a caller that wants "whatever changed since I last
/// asked" does not have to carry the tags itself. Keyed by the whole URL: the same card polled with
/// a different `after=` is a different answer with a different tag.
public final class ETagStore: @unchecked Sendable {
    private var tags: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func tag(for url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        return tags[url.absoluteString]
    }
    public func set(_ tag: String?, for url: URL) {
        lock.lock(); defer { lock.unlock() }
        if let tag { tags[url.absoluteString] = tag } else { tags[url.absoluteString] = nil }
    }
}

/// The `{"ok":true}` the mutation endpoints answer.
public struct OkReply: Codable, Sendable, Equatable {
    public let ok: Bool
    public init(ok: Bool) { self.ok = ok }
}

/// `POST /upload`'s answer: the absolute path the bytes were written to (`bytes` is the server's
/// count as a string — kept as it is on the wire).
public struct UploadReply: Codable, Sendable, Equatable {
    public let path: String
    public let name: String
    public let bytes: String
    public init(path: String, name: String, bytes: String) {
        self.path = path; self.name = name; self.bytes = bytes
    }
}

/// `GET /rewind`'s answer: `{"ok":true}` or `{"ok":false,"error":"busy"|…}`.
public struct RewindReply: Codable, Sendable, Equatable {
    public let ok: Bool
    public let error: String?
    public init(ok: Bool, error: String? = nil) { self.ok = ok; self.error = error }
}

/// `GET /new`'s answer: the new card's id (`""` when none was started).
public struct NewTerminalReply: Codable, Sendable, Equatable {
    public let id: String
    public init(id: String) { self.id = id }
}

/// Typed calls to one FleetView, over one route at a time.
///
/// Carries the device token on every request (`Authorization: Bearer`); the server accepts and
/// attributes it, and once `requireAuth` is on, needs it. Lean on what the server already does for
/// slow links (docs/问题与修复/2026-11-13-web-chat-slow-link.md): gzip (URLSession asks for it on
/// its own), ETags and 304s, long polls. A request's timeout is URLSession's — which is the time
/// allowed *without data*, not for the whole reply, the same rule the web page learned: a slow
/// reply that keeps arriving is not cut off.
public struct APIClient: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case http(Int, String)          // status, body (clipped)
        case decoding(String)
        case pairing(PairError, remaining: Int?)
        case unauthorized               // 401: the token is unknown or revoked — pair again
        /// 409 from `/save`: the file changed since `base`; the reply carries the current version.
        case saveConflict(SaveReply)
    }

    public let base: URL
    public let token: String?
    public let session: URLSession
    public let userAgent: String
    /// The tags this client has been handed, per URL (shared across `with(base:)` copies of the
    /// same client, so a route change keeps them).
    public let etags: ETagStore

    public init(base: URL, token: String?, session: URLSession = .shared,
                userAgent: String = "FleetViewMobile", etags: ETagStore = ETagStore()) {
        self.base = base; self.token = token; self.session = session; self.userAgent = userAgent
        self.etags = etags
    }

    public func with(base: URL) -> APIClient {
        APIClient(base: base, token: token, session: session, userAgent: userAgent, etags: etags)
    }

    // MARK: - Calls

    /// Fast by design: answered off the server's main actor, so it times the link.
    public func ping(timeout: TimeInterval = 3) async throws -> PingReply {
        try decode(PingReply.self, try await send(request("ping", timeout: timeout)).0)
    }

    public enum StateResult: Sendable {
        case fresh(WebSnapshot, etag: String?)
        /// Nothing changed since `etag` (304). The clocks in the snapshot the caller holds have moved
        /// on by however long it has held it; the caller adds that, as the web page does.
        case notModified
    }

    /// `GET /state`; with `etag` and `wait`, a long poll that returns as soon as the board changes
    /// or after `wait` seconds with 304.
    public func state(etag: String? = nil, wait: Int? = nil) async throws -> StateResult {
        var q: [URLQueryItem] = []
        if let wait { q.append(URLQueryItem(name: "wait", value: String(min(30, max(1, wait))))) }
        var req = request("state", query: q, timeout: TimeInterval((wait ?? 0) + 15))
        if let etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await send(req, allowNotModified: true)
        if response.statusCode == 304 { return .notModified }
        return .fresh(try decode(WebSnapshot.self, data), etag: response.value(forHTTPHeaderField: "ETag"))
    }

    /// `POST /pair` — needs no token (it is how one is got).
    public func pair(_ body: PairRequest) async throws -> PairReply {
        var req = request("pair", timeout: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        req.setValue(nil, forHTTPHeaderField: "Authorization")
        do {
            return try decode(PairReply.self, try await send(req).0)
        } catch Failure.http(let status, let text) where (400..<500).contains(status) {
            struct Refusal: Decodable { let error: PairError; let remaining: Int? }
            if let r = try? JSONDecoder().decode(Refusal.self, from: Data(text.utf8)) {
                throw Failure.pairing(r.error, remaining: r.remaining)
            }
            throw Failure.http(status, text)
        }
    }

    // MARK: - Conversation

    public enum ConversationResult: Sendable {
        case result(ConvResult, etag: String?)
        case prompts(ConvPrompts, etag: String?)
        /// Nothing changed since the tag (304).
        case notModified
    }

    /// `GET /conversation`. `after=` + the stored ETag is the long poll the web chat uses: the answer
    /// starts at the client's anchor and waits (with `wait=`) until it would differ. `before=` is
    /// the page of messages before that position (scroll-up), `prompts=1` the prompt wheel, `slim=1`
    /// tool calls without their input/output, `full=1` the whole file, `arch=` a removed card.
    /// The tag of the last answer is remembered per URL unless `etag` is given.
    public func conversation(id: UUID? = nil, arch: UUID? = nil, limit: Int = 120,
                             before: Double? = nil, after: Double? = nil, session: String? = nil,
                             slim: Bool = false, full: Bool = false, prompts: Bool = false,
                             etag: String? = nil, wait: Int? = nil) async throws -> ConversationResult {
        var q: [URLQueryItem] = []
        if let id { q.append(URLQueryItem(name: "id", value: id.uuidString)) }
        if let arch { q.append(URLQueryItem(name: "arch", value: arch.uuidString)) }
        if limit != 120 { q.append(URLQueryItem(name: "limit", value: String(min(400, max(1, limit))))) }
        if let before { q.append(URLQueryItem(name: "before", value: String(before))) }
        if let after { q.append(URLQueryItem(name: "after", value: String(after))) }
        if let session { q.append(URLQueryItem(name: "sess", value: session)) }
        if slim { q.append(URLQueryItem(name: "slim", value: "1")) }
        if full { q.append(URLQueryItem(name: "full", value: "1")) }
        if prompts { q.append(URLQueryItem(name: "prompts", value: "1")) }
        if let wait { q.append(URLQueryItem(name: "wait", value: String(min(30, max(1, wait))))) }
        var req = request("conversation", query: q, timeout: TimeInterval((wait ?? 0) + 15))
        let held = etag ?? req.url.flatMap { etags.tag(for: $0) }
        if let held { req.setValue(held, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await send(req, allowNotModified: true)
        let tag = response.value(forHTTPHeaderField: "ETag")
        // A 304 carries no ETag header; the tag held is still the answer's, so only a 200 stores.
        if let url = req.url, let tag { etags.set(tag, for: url) }
        if response.statusCode == 304 { return .notModified }
        if prompts { return .prompts(try decode(ConvPrompts.self, data), etag: tag) }
        return .result(try decode(ConvResult.self, data), etag: tag)
    }

    /// One image of a transcript, decoded: `GET /conversation/image`. The answer is the raw bytes;
    /// the type is the reply's Content-Type.
    public struct ConversationImage: Sendable, Equatable {
        public let data: Data
        public let mime: String
        public init(data: Data, mime: String) { self.data = data; self.mime = mime }
    }

    public func conversationImage(id: UUID? = nil, arch: UUID? = nil, at: Int, n: Int) async throws -> ConversationImage {
        var q = [URLQueryItem(name: "at", value: String(at)), URLQueryItem(name: "n", value: String(n))]
        if let id { q.append(URLQueryItem(name: "id", value: id.uuidString)) }
        if let arch { q.append(URLQueryItem(name: "arch", value: arch.uuidString)) }
        let (data, response) = try await send(request("conversation/image", query: q))
        return ConversationImage(data: data, mime: response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
    }

    // MARK: - Mutations (POST bodies; the GET forms keep working for the page and the CLI)

    /// `POST /type` with a JSON body — the prompt does not belong in a URL's query string, where it
    /// lands in every log the URL passes through. `wait` answers only once the submit has been
    /// checked; `nonce` makes a retry of the same send answer with the first one's outcome rather
    /// than typing twice.
    public func type(id: UUID, text: String, enter: Bool = true, wait: Bool = false,
                     nonce: String? = nil) async throws -> TypeReply {
        struct Body: Encodable { let id: String; let text: String; let enter: Bool
                                let wait: Bool?; let nonce: String? }
        let body = Body(id: id.uuidString, text: text, enter: enter, wait: wait ? true : nil, nonce: nonce)
        let req = try postJSON("type", timeout: wait ? 30 : 15, body: body)
        return try decode(TypeReply.self, try await send(req).0)
    }

    /// The same `/type` over GET, as the web page and `project-manager` send it.
    public func typeGet(id: UUID, text: String, enter: Bool = true, wait: Bool = false,
                        nonce: String? = nil) async throws -> TypeReply {
        var q = [URLQueryItem(name: "id", value: id.uuidString),
                 URLQueryItem(name: "text", value: text),
                 URLQueryItem(name: "enter", value: enter ? "1" : "0")]
        if wait { q.append(URLQueryItem(name: "wait", value: "1")) }
        if let nonce { q.append(URLQueryItem(name: "nonce", value: nonce)) }
        return try decode(TypeReply.self, try await send(request("type", query: q, timeout: wait ? 30 : 15)).0)
    }

    /// `POST /key` — one named key (Escape, C-c, arrows…) to the card's terminal.
    public func key(id: UUID, _ k: String) async throws -> OkReply {
        try decode(OkReply.self, try await send(try postJSON("key", body: ["id": id.uuidString, "k": k])).0)
    }

    /// `POST /action` — a card action (`do`), with `name` and any extra query keys in the body.
    public func action(id: UUID, do act: String, name: String? = nil,
                       extra: [String: String] = [:]) async throws -> OkReply {
        var body: [String: String] = ["id": id.uuidString, "do": act]
        if let name { body["name"] = name }
        for (k, v) in extra { body[k] = v }
        return try decode(OkReply.self, try await send(try postJSON("action", body: body)).0)
    }

    /// `GET /new?projectId=` — start a new card (terminal) in a project, the web page's plus button.
    /// The answer carries the new card's id, so the caller can open it straight away.
    public func newTerminal(projectId: UUID) async throws -> NewTerminalReply {
        let q = [URLQueryItem(name: "projectId", value: projectId.uuidString)]
        return try decode(NewTerminalReply.self, try await send(request("new", query: q)).0)
    }

    /// `GET /project/move?id=&onto=` — drag-to-reorder the board's projects (the Mac's own drag does
    /// the same in place). The order is the Mac's state, so every client's board follows.
    public func moveProject(id: UUID, onto: UUID) async throws -> OkReply {
        let q = [URLQueryItem(name: "id", value: id.uuidString), URLQueryItem(name: "onto", value: onto.uuidString)]
        return try decode(OkReply.self, try await send(request("project/move", query: q)).0)
    }

    /// `POST /upload?name=` — raw bytes in, the path they landed at out. Phone photos run to a few
    /// MB, so the timeout is generous; the server sniffs the type rather than trusting `name`.
    public func upload(name: String? = nil, _ data: Data, timeout: TimeInterval = 60) async throws -> UploadReply {
        var q: [URLQueryItem] = []
        if let name { q.append(URLQueryItem(name: "name", value: name)) }
        var req = request("upload", query: q, timeout: timeout)
        req.httpMethod = "POST"
        req.httpBody = data
        return try decode(UploadReply.self, try await send(req).0)
    }

    // MARK: - Reads

    /// `GET /capture?id=&lines=` — the card's screen and scrollback as text.
    public func capture(id: UUID, lines: Int = 200) async throws -> String {
        let q = [URLQueryItem(name: "id", value: id.uuidString), URLQueryItem(name: "lines", value: String(lines))]
        let (data, _) = try await send(request("capture", query: q))
        return String(decoding: data, as: UTF8.self)
    }

    /// `GET /rewind?id=&text=&nth=` — take the conversation back to before the `nth`-latest prompt
    /// whose text is `text`. Answered when the agent has finished (a few seconds).
    public func rewind(id: UUID, text: String, nth: Int = 1) async throws -> RewindReply {
        let q = [URLQueryItem(name: "id", value: id.uuidString), URLQueryItem(name: "text", value: text),
                 URLQueryItem(name: "nth", value: String(max(1, nth)))]
        return try decode(RewindReply.self, try await send(request("rewind", query: q, timeout: 30)).0)
    }

    // MARK: - Plumbing

    public func request(_ path: String, query: [URLQueryItem] = [], timeout: TimeInterval = 15) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query }
        var req = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return req
    }

    /// A POST whose body is one JSON object. On `/type`, `/key` and `/action` the server merges the
    /// body's keys into the query params (the body wins — `WebBodyParams.merged`), which is what lets
    /// the app keep prompts and long texts out of the URL while GET callers are unaffected.
    public func postJSON<T: Encodable>(_ path: String, query: [URLQueryItem] = [],
                                       timeout: TimeInterval = 15, body: T) throws -> URLRequest {
        var req = request(path, query: query, timeout: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        return req
    }

    public func send(_ req: URLRequest, allowNotModified: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw Failure.http(0, "not HTTP") }
        if http.statusCode == 401 { throw Failure.unauthorized }
        if http.statusCode == 304 && allowNotModified { return (data, http) }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure.http(http.statusCode, String(decoding: data.prefix(2000), as: UTF8.self))
        }
        return (data, http)
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw Failure.decoding(String(describing: error)) }
    }
}
