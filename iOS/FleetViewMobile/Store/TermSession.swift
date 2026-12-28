import FleetViewClient
import Foundation
import Observation

/// One connection to `/term?id=&cols=&rows=&takeover=1` (docs/design/2026-12-25-ios-client.md,
/// "The terminal is `tmux attach` under a PTY"): binary WebSocket frames are raw PTY bytes in both
/// directions, text frames are `TermControl` JSON (resize → TIOCSWINSZ on the server).
///
/// `TermSession` is the socket (an actor, so no WebSocket I/O on the main actor); `TermSessionModel`
/// owns its lifecycle for one card's Terminal tab: attach on show, reconnect with backoff on a
/// drop (a new attach redraws the whole screen, so a drop costs a redraw, not state), "Take over"
/// re-attaches without `ignore-size` so the phone sets the size, and closing kills only this attach
/// client, never the tmux session.
actor TermSession {
    enum Event: Sendable {
        case output(Data)
        case closed(Error?)
    }

    private let request: URLRequest
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var receiveLoop: Task<Void, Never>?
    nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation

    init(base: URL, token: String?, id: UUID, cols: Int, rows: Int, takeover: Bool,
         session: URLSession = .shared, userAgent: String = "FleetViewMobile") {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = base.scheme == "https" ? "wss" : "ws"
        c.path = "/term"
        c.queryItems = [URLQueryItem(name: "id", value: id.uuidString),
                        URLQueryItem(name: "cols", value: String(cols)),
                        URLQueryItem(name: "rows", value: String(rows))]
        if takeover { c.queryItems?.append(URLQueryItem(name: "takeover", value: "1")) }
        var req = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        self.request = req
        self.session = session
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    /// Open the socket. Throws when the upgrade was refused (404 dead session, 503 no tmux) — a
    /// later failure arrives as `.closed`.
    func connect() async throws {
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        do { _ = try await task.receive() }   // the first receive fails if the 101 never came
        catch { task.cancel(); self.task = nil; throw error }
        receiveLoop = Task { await self.loop(task) }
    }

    /// Raw input bytes to the PTY (what the keyboard/key bar produced).
    func send(_ data: Data) async {
        try? await task?.send(.data(data))
    }

    /// A control frame: resize the PTY.
    func send(_ control: TermControl) async {
        guard let data = try? JSONEncoder().encode(control) else { return }
        try? await task?.send(.string(String(decoding: data, as: UTF8.self)))
    }

    func close() {
        receiveLoop?.cancel()
        receiveLoop = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        continuation.finish()
    }

    private func loop(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                switch try await task.receive() {
                case .data(let data): continuation.yield(.output(data))
                case .string: break          // the server sends no text on /term; ignore if it ever does
                @unknown default: break
                }
            } catch {
                continuation.yield(.closed(error))
                continuation.finish()
                return
            }
        }
    }
}

/// The Terminal tab's model: one `TermSession` at a time, with the reconnect policy and the Take
/// over toggle. Output bytes are handed to the SwiftTerm view through `onOutput` (main actor); the
/// view sends input and sizes through `send`/`resize`, which hop to the actor.
@MainActor @Observable
final class TermSessionModel {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case reconnecting(attempt: Int)
        /// The attach exited or the handshake was refused; `detail` says which.
        case closed(String)
    }

    private(set) var state: State = .idle
    /// Take over: attached without `ignore-size`, so the phone's size is the window's size.
    private(set) var takeover = false

    private let board: BoardStore
    private let termId: String
    private var session: TermSession?
    private var task: Task<Void, Never>?
    private var generation = 0
    private let backoff = Backoff()
    /// Only while the Terminal tab is in front: the size goes to the Mac then, so a backgrounded
    /// phone never narrows the desktop window (the design doc's "send its size only when in front").
    private(set) var visible = false
    private var cols = 80
    private var rows = 24

    /// PTY output for the view to feed into SwiftTerm.
    var onOutput: ((Data) -> Void)?

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
    }

    var connected: Bool {
        if case .connected = state { return true }
        return false
    }

    func setVisible(_ v: Bool) {
        visible = v
        if v { attach() } else { close() }
    }

    /// (Re)attach from scratch — shown, foregrounded, or after Take over changed the flags.
    func attach() {
        guard let uuid = UUID(uuidString: termId) else { return }
        task?.cancel()
        generation += 1
        let gen = generation
        if let session { Task { await session.close() } }
        session = nil
        state = .connecting
        task = Task { [weak self] in await self?.run(gen: gen, uuid: uuid) }
    }

    func close() {
        task?.cancel()
        task = nil
        generation += 1
        if let session { Task { await session.close() } }
        session = nil
        state = .idle
    }

    /// Take over / give back: re-attach with the other `ignore-size` flag. With the flag the phone
    /// watches the desktop-sized screen; without it the phone sets the size (window-size latest).
    func toggleTakeover() {
        takeover.toggle()
        attach()
    }

    func send(_ data: Data) {
        Task { await session?.send(data) }
    }

    func send(_ text: String) { send(Data(text.utf8)) }

    /// Resize the PTY — only meaningful (and only sent) in takeover mode, and only while visible.
    func resize(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
        guard visible, takeover else { return }
        Task { await session?.send(.resize(cols: cols, rows: rows)) }
    }

    // MARK: -

    private func run(gen: Int, uuid: UUID) async {
        var failures = 0
        while !Task.isCancelled, gen == generation, visible {
            guard let api = board.api() else {
                // No route right now: let the board's race finish, then try again.
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            let term = TermSession(base: api.base, token: api.token, id: uuid, cols: cols, rows: rows,
                                   takeover: takeover, session: api.session)
            session = term
            do {
                try await term.connect()
            } catch {
                if Task.isCancelled || gen != generation { return }
                session = nil
                // A refused upgrade (404 dead session, 503 no tmux) will not come back by
                // retrying — say so and stop. A network error is the link, and retries.
                if let urlError = error as? URLError,
                   [.cannotConnectToHost, .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost].contains(urlError.code) {
                    failures += 1
                    state = failures >= 2 ? .reconnecting(attempt: failures) : .connecting
                    let delay = backoff.delay(attempt: failures - 1, jitter: Double.random(in: 0...1))
                    try? await Task.sleep(for: .seconds(delay))
                    continue
                }
                state = .closed("attach refused: \(String(describing: error).prefix(120))")
                return
            }
            failures = 0
            state = .connected
            var closed: Error?
            for await event in term.events {
                if Task.isCancelled || gen != generation { return }
                switch event {
                case .output(let data): onOutput?(data)
                case .closed(let error): closed = error
                }
            }
            if Task.isCancelled || gen != generation { return }
            await term.close()
            if session === term { session = nil }
            failures += 1
            state = .reconnecting(attempt: failures)
            let delay = backoff.delay(attempt: failures - 1, jitter: Double.random(in: 0...1))
            try? await Task.sleep(for: .seconds(delay))
            _ = closed
        }
    }
}
