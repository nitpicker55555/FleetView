import FleetViewClient
import Foundation
import Observation

/// One paired Mac's board as the phone sees it: the connection, the last `/state`, and the long
/// poll that keeps it current.
///
/// The connection (`MacConnection`) decides *where*; this decides *what*: it long-polls `/state`
/// over whatever route is current, restarts the poll the moment the route changes, and on a
/// network failure asks the connection to race again. Everything it shows can come from the cache,
/// so the app opens on the last board instantly and says how old it is.
@MainActor @Observable
final class BoardStore {
    enum Link: Equatable {
        case connecting
        case connected(Route.Kind, verified: Bool)
        case offline(since: Date)
        /// 401: the Mac does not know this phone's token any more (revoked there) — pair again.
        case unpaired
        case stopped
    }

    private(set) var snapshot: WebSnapshot?
    /// When `snapshot` was true. Its clocks (`idle`, `running`, `finished`) are elapsed seconds at
    /// that moment, so what is shown is the value plus the time since — the web page does the same
    /// after a 304.
    private(set) var receivedAt: Date?
    /// True while `snapshot` is the cached one, not yet confirmed by this run.
    private(set) var fromCache = false
    private(set) var link: Link = .stopped
    private(set) var lastError: String?

    let machineId: String
    private(set) var mac: PairedMac
    private let token: String?
    private let connection: MacConnection
    private let session: URLSession
    private var etag: String?
    private var pollTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var pollRoute: Route?
    /// Tells the Mac list when the connection learned something worth keeping.
    var onMacChanged: ((PairedMac) -> Void)?

    init(mac: PairedMac) {
        self.mac = mac
        self.machineId = mac.id
        self.token = Keychain.token(for: mac.id)
        let config = URLSessionConfiguration.default
        // A long poll is held up to 25 s by the server; the request timeout (set per request) is
        // for silence beyond that. Waiting for connectivity would hide a dead route from the race.
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
        let probeSession = session
        let probeToken = token
        self.connection = MacConnection(mac: mac, probe: { route in
            // Short: a route that takes longer than this to say hello is not one to use.
            let timeout: TimeInterval = route.kind == .lan ? 2 : 5
            return try await APIClient(base: route.baseURL, token: probeToken, session: probeSession)
                .ping(timeout: timeout)
        })
        if let cached = BoardCache.load(machineId) {
            snapshot = cached.snapshot
            receivedAt = cached.at
            fromCache = true
        }
        statusTask = Task { [weak self, connection] in
            for await status in connection.statusUpdates {
                self?.apply(status)       // the task inherits the main actor
            }
        }
    }

    /// Launch, foreground, a network change, pull-to-refresh: race the routes again.
    func reconnect() {
        guard link != .unpaired else { return }
        Task { await connection.reconnect() }
    }

    /// Background: let go of the Mac. iOS would freeze the poll anyway, and a socket the phone no
    /// longer reads is one the Mac holds for nothing.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        pollRoute = nil
        Task { await connection.stop() }
    }

    /// Seconds for a clock field as of now, or nil if the field says "not running" (-1).
    func clock(_ value: Int, now: Date) -> Int? {
        guard value >= 0 else { return nil }
        guard let receivedAt else { return value }
        return value + max(0, Int(now.timeIntervalSince(receivedAt)))
    }

    // MARK: -

    private func apply(_ status: MacConnection.Status) {
        switch status {
        case .connecting:
            if case .offline = link {} else { link = .connecting }
        case .connected(let route, let verified):
            link = .connected(route.kind, verified: verified)
            if route != pollRoute { startPolling(route) }
            Task {
                let mac = await connection.mac
                self.mac = mac
                onMacChanged?(mac)
            }
        case .offline(let since, let error):
            link = .offline(since: since)
            lastError = error
            pollTask?.cancel(); pollTask = nil; pollRoute = nil
        case .stopped:
            if link != .unpaired { link = .stopped }
        }
    }

    private func startPolling(_ route: Route) {
        pollTask?.cancel()
        pollRoute = route
        let api = APIClient(base: route.baseURL, token: token, session: session)
        pollTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    // The first request after (re)connecting is a plain GET so the board is fresh at
                    // once; after that, long polls that the server answers when something changes.
                    let wait: Int? = self.etag == nil || self.fromCache ? nil : 25
                    let result = try await api.state(etag: wait == nil ? nil : self.etag, wait: wait)
                    if Task.isCancelled { return }
                    failures = 0
                    self.take(result)
                } catch APIClient.Failure.unauthorized {
                    self.link = .unpaired
                    await self.connection.stop()
                    return
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    if Task.isCancelled { return }
                    failures += 1
                    self.lastError = String(describing: error)
                    // A network failure: maybe the route is gone (left the Wi-Fi). Let the race decide;
                    // if the same route wins, the status does not change and this loop simply goes on.
                    await self.connection.reconnect()
                    try? await Task.sleep(for: .seconds(min(5, 0.5 * Double(failures))))
                }
            }
        }
    }

    private func take(_ result: APIClient.StateResult) {
        switch result {
        case .fresh(let snap, let tag):
            snapshot = snap
            receivedAt = Date()
            etag = tag
            fromCache = false
            if let machine = snap.machine {
                Task { await connection.refresh(machine: machine) }
            }
            BoardCache.save(snap, at: receivedAt!, machineId: machineId)
        case .notModified:
            // Same board; its clocks go on counting from receivedAt.
            fromCache = false
        }
    }
}

/// The last board per Mac, in Caches (the system may clear it; it is only for opening instantly).
enum BoardCache {
    struct Entry: Codable {
        let at: Date
        let snapshot: WebSnapshot
    }

    private static func file(_ machineId: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("boards", isDirectory: true)
            .appendingPathComponent("\(machineId).json")
    }

    static func load(_ machineId: String) -> (snapshot: WebSnapshot, at: Date)? {
        guard let data = try? Data(contentsOf: file(machineId)),
              let entry = try? JSONDecoder.fleet.decode(Entry.self, from: data) else { return nil }
        return (entry.snapshot, entry.at)
    }

    static func save(_ snapshot: WebSnapshot, at: Date, machineId: String) {
        let url = file(machineId)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder.fleet.encode(Entry(at: at, snapshot: snapshot)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ machineId: String) {
        try? FileManager.default.removeItem(at: file(machineId))
    }
}
