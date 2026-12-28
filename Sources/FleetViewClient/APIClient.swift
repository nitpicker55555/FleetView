import Foundation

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
    }

    public let base: URL
    public let token: String?
    public let session: URLSession
    public let userAgent: String

    public init(base: URL, token: String?, session: URLSession = .shared,
                userAgent: String = "FleetViewMobile") {
        self.base = base; self.token = token; self.session = session; self.userAgent = userAgent
    }

    public func with(base: URL) -> APIClient {
        APIClient(base: base, token: token, session: session, userAgent: userAgent)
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

    // MARK: - Plumbing

    public func request(_ path: String, query: [URLQueryItem] = [], timeout: TimeInterval = 15) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query }
        var req = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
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
