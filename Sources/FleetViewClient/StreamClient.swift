import Foundation

/// The client's end of `/stream`, the doorbell WebSocket (docs/design/2026-12-25-ios-client.md).
///
/// One socket per Mac: after `hello` the server rings `state` / `conv` / `attn` / `files` / `pm`
/// when something changed, and the client re-fetches what rang over the HTTP endpoints with the
/// ETags it already holds — losing the socket costs a handful of 304s, not a replay. The server
/// pings every 15 s; URLSession answers pings itself, and a socket that dies surfaces here as the
/// stream finishing, after which the app reconnects (backoff lives in `MacConnection`).
///
/// Built on `URLSessionWebSocketTask`, so it is plain Foundation and builds for iOS; the server's
/// half of the framing is the hand-rolled `WebSocketCodec`.
public actor StreamClient {
    /// One event from the socket. `closed` ends the stream — the caller reconnects.
    public enum Event: Sendable {
        case stream(StreamEvent)
        case closed(Error?)
    }

    private let request: URLRequest
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var receiveLoop: Task<Void, Never>?
    public nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation

    /// `base` is the Mac's HTTP base; the socket goes to the same host on `/stream` as `ws:`/`wss:`.
    public init(base: URL, token: String?, session: URLSession = .shared,
                userAgent: String = "FleetViewMobile") {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = base.scheme == "https" ? "wss" : "ws"
        c.path = "/stream"
        c.query = nil
        var req = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        self.request = req
        self.session = session
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    /// The socket's URL, for tests and logs.
    public nonisolated var url: URL { request.url! }

    /// Open the socket and start the receive loop. Throws if the handshake itself failed (a plain
    /// HTTP answer, a refused upgrade); a later failure arrives as `.closed` on `events`.
    public func connect() async throws {
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        // The first receive fails when the upgrade was refused (426/404…), so a connect() that
        // returns means the 101 went through.
        try await firstMessage(of: task)
        receiveLoop = Task { await self.loop(task) }
    }

    /// Send a command (`sub`). Safe to call again after a reconnect.
    public func send(_ command: StreamCommand) async throws {
        guard let task else { throw Failure.notConnected }
        let data = try JSONEncoder().encode(command)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    /// Ring for these cards' conversations (replaces the previous set).
    public func subscribe(_ ids: [String]) async throws { try await send(.subscribe(ids)) }

    public func close() {
        receiveLoop?.cancel()
        receiveLoop = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        continuation.finish()
    }

    public enum Failure: Error, Equatable, Sendable {
        case notConnected
        case handshake(String)
    }

    // MARK: -

    private func firstMessage(of task: URLSessionWebSocketTask) async throws {
        do { _ = try await task.receive() }
        catch { throw Failure.handshake(error.localizedDescription) }
    }

    private func loop(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do { message = try await task.receive() }
            catch {
                continuation.yield(.closed(error))
                continuation.finish()
                return
            }
            switch message {
            case .string(let text):
                if let event = Self.decodeEvent(text) { continuation.yield(.stream(event)) }
            case .data(let data):
                if let text = String(data: data, encoding: .utf8), let event = Self.decodeEvent(text) {
                    continuation.yield(.stream(event))
                }
            @unknown default: break
            }
        }
    }

    /// One text frame as an event. nil when the frame is not a `StreamEvent` — the server only sends
    /// those on `/stream`, so anything else is ignored rather than fatal.
    public static func decodeEvent(_ text: String) -> StreamEvent? {
        try? JSONDecoder().decode(StreamEvent.self, from: Data(text.utf8))
    }
}
