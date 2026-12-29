import FleetViewClient
import Foundation
import Observation

/// One Mac's `/stream` doorbell socket (docs/design/2026-12-25-ios-client.md, "A doorbell, not an
/// event stream"): the server rings `state` / `conv` / `attn` / `files` / `pm`, and whatever rang is
/// re-fetched over HTTP with the ETags the app already holds.
///
/// Losing the socket is an optimisation lost, never correctness: `BoardStore`'s long polls keep
/// running the whole time (the fallback), and this store only reconnects — backoff from 0.5 s to
/// 10 s with jitter, and after the second failure in a row the routes are re-raced through
/// `MacConnection` (the LAN may be gone while the tailnet is up). Foreground is a hard reset
/// (`connect` again from scratch); background closes the socket after the ~30 s iOS allows so the
/// Mac is not left holding a dead peer.
///
/// The socket itself is a `StreamClient` actor, so no WebSocket I/O ever touches the main actor;
/// this class only owns its lifecycle and republishes its state for the connection pill.
@MainActor @Observable
final class StreamStore {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        /// Reconnecting after `attempt` lost sockets in a row.
        case reconnecting(attempt: Int)
    }

    private(set) var state: State = .idle
    /// The `api` the socket's `hello` named, so the app knows which endpoints exist.
    private(set) var api: Int?

    private let connection: MacConnection
    private let token: String?
    private let session: URLSession
    private let backoff = Backoff()
    private var client: StreamClient?
    private var loop: Task<Void, Never>?
    private var generation = 0
    /// Close after the background grace period (iOS lets a socket live ~30 s there).
    private var backgroundClose: Task<Void, Never>?

    /// One doorbell event, republished for whoever cares (board, chats, notifier).
    var onEvent: ((StreamEvent) -> Void)?
    /// The socket is up on this route; the caller subscribes the cards it is showing.
    var onConnected: ((Route) -> Void)?

    init(connection: MacConnection, token: String?, session: URLSession) {
        self.connection = connection
        self.token = token
        self.session = session
    }

    /// Foreground / launch / route change: hard reset — drop any socket and start over on `route`.
    func connect(_ route: Route) {
        backgroundClose?.cancel()
        backgroundClose = nil
        loop?.cancel()
        generation += 1
        let gen = generation
        state = .connecting
        loop = Task { [weak self] in await self?.run(gen: gen, route: route) }
    }

    /// Background: let the socket go after the ~30 s iOS allows, so the Mac is not left with a dead
    /// peer. Cancelled by the next `connect`.
    func closeAfterBackground() {
        backgroundClose?.cancel()
        backgroundClose = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            self.close()
        }
    }

    /// Ring for these cards' conversations (replaces the previous set) — sent again on every
    /// (re)connect, so a dropped socket's subscription is re-established.
    func subscribe(_ ids: [String]) {
        guard let client else { return }
        Task { try? await client.send(.subscribe(ids)) }
    }

    /// Immediate close (unpair, board stopped).
    func close() {
        backgroundClose?.cancel()
        backgroundClose = nil
        loop?.cancel()
        loop = nil
        generation += 1
        if let client { Task { await client.close() } }
        client = nil
        state = .idle
    }

    // MARK: -

    private func run(gen: Int, route: Route) async {
        var failures = 0
        var reraced = false
        while !Task.isCancelled, gen == generation {
            var current = route
            if failures > 0, let fresh = await connection.route { current = fresh }
            let client = StreamClient(base: current.baseURL, token: token, session: session)
            self.client = client
            do {
                try await client.connect()
            } catch {
                if Task.isCancelled || gen != generation { return }
                failures += 1
                reraced = await self.afterFailure(gen: gen, failures: failures, reraced: reraced)
                continue
            }
            // Up: hand the events out until the socket ends, then treat it as one lost socket.
            state = .connected
            failures = 0
            reraced = false
            onConnected?(current)
            var closed: Error?
            for await event in client.events {
                if Task.isCancelled || gen != generation { return }
                switch event {
                case .stream(let e):
                    if case .hello = e.t {
                        api = e.api ?? api
                        if let machine = e.machine { Task { await connection.refresh(machine: machine) } }
                    }
                    onEvent?(e)
                case .closed(let error):
                    closed = error
                }
            }
            if Task.isCancelled || gen != generation { return }
            await client.close()
            if self.client === client { self.client = nil }
            failures += 1
            state = .reconnecting(attempt: failures)
            reraced = await self.afterFailure(gen: gen, failures: failures, reraced: reraced)
            _ = closed
        }
    }

    /// The backoff wait after a lost socket, plus the re-race of the routes after the second
    /// failure in a row (the socket may have died because the route did). Returns whether the
    /// re-race was already asked for, so it is asked once per run.
    private func afterFailure(gen: Int, failures: Int, reraced: Bool) async -> Bool {
        var reraced = reraced
        if failures >= 2, !reraced {
            reraced = true
            Task { [weak self] in
                guard let self, gen == self.generation else { return }
                await self.connection.reconnect()
            }
        }
        state = .reconnecting(attempt: failures)
        let delay = backoff.delay(attempt: failures - 1, jitter: Double.random(in: 0...1))
        try? await Task.sleep(for: .seconds(delay))
        return reraced
    }
}
