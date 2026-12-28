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
    /// ETags shared by every call made over the current route (state, conversation, …), so a route
    /// change keeps them — the tag is over the body, and the same Mac answers the same tag there.
    private let etags = ETagStore()
    let stream: StreamStore
    /// Set by Fleet: where `attn` doorbell events go (notifications + the Inbox).
    var notifier: Notifier?
    private var etag: String?
    private(set) var route: Route?
    private(set) var apiLevel: Int?
    private var pollTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var pollRoute: Route?
    private var stateInflight = false
    /// Open chats, keyed by card id; the stream subscribes exactly these.
    private var chats: [String: ChatStore] = [:]
    private var openChatIds: Set<String> = []
    /// Last `files` / `pm` doorbell — phase 5's Files and PM tabs read these.
    private(set) var lastFilesRing: Date?
    private(set) var lastPMRing: Date?
    /// The threads of the last `/manager` answer, cached here so the PM tab's badge (which lives
    /// in the tab bar, above the tab's own PMStore) can count them.
    var pmThreads: [PMThread] = []
    /// Tells the Mac list when the connection learned something worth keeping.
    var onMacChanged: ((PairedMac) -> Void)?
    /// Projects folded to their header on this phone — the web page keeps the same set in the
    /// browser's localStorage (`fv_folded`); per device, like there.
    var foldedProjects: Set<String> {
        didSet { UserDefaults.standard.set(Array(foldedProjects), forKey: Self.foldedKey(machineId)) }
    }
    /// Set while one of this board's project headers is being dragged; the drop delegate reads it
    /// so a drop of anything but our own headers cannot reorder the board.
    var draggingProjectId: String?

    init(mac: PairedMac) {
        self.mac = mac
        self.machineId = mac.id
        self.token = Keychain.token(for: mac.id)
        let config = URLSessionConfiguration.default
        // A long poll is held up to 25 s by the server; the request timeout (set per request) is
        // for silence beyond that. Waiting for connectivity would hide a dead route from the race.
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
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
        self.stream = StreamStore(connection: connection, token: token, session: session)
        if let cached = BoardCache.load(machineId) {
            snapshot = cached.snapshot
            receivedAt = cached.at
            fromCache = true
        }
        foldedProjects = Set(UserDefaults.standard.stringArray(forKey: Self.foldedKey(machineId)) ?? [])
        statusTask = Task { [weak self, connection] in
            for await status in connection.statusUpdates {
                self?.apply(status)       // the task inherits the main actor
            }
        }
        stream.onEvent = { [weak self] event in self?.handleStream(event) }
        stream.onConnected = { [weak self] route in self?.streamConnected(route) }
    }

    // MARK: - Accessors for chats and the terminal

    /// A client for the route that won the race, sharing this Mac's ETags. nil while offline.
    func api() -> APIClient? {
        guard let route else { return nil }
        return APIClient(base: route.baseURL, token: token, session: session, etags: etags)
    }

    /// The chat store for a card, created on first use; `open()`/`close()` drive its polling and
    /// the stream subscription.
    func chat(for termId: String) -> ChatStore {
        if let c = chats[termId] { return c }
        let c = ChatStore(board: self, termId: termId)
        chats[termId] = c
        return c
    }

    func chatOpened(_ termId: String) {
        openChatIds.insert(termId)
        subscribeChats()
        chats[termId]?.refresh()
    }

    func chatClosed(_ termId: String) {
        openChatIds.remove(termId)
        subscribeChats()
    }

    private func subscribeChats() {
        Task { stream.subscribe(Array(openChatIds)) }
    }

    /// 401: the Mac revoked this phone's token — pair again.
    func noteUnauthorized() {
        link = .unpaired
        pollTask?.cancel(); pollTask = nil; pollRoute = nil
        stream.close()
        Task { await connection.stop() }
    }

    /// A `state` doorbell: fetch the board now instead of waiting for the poll's timeout. Coalesced
    /// with an in-flight request — the long poll keeps running regardless, which is the fallback
    /// that makes losing the socket only late, never wrong.
    func refetchState() {
        guard route != nil, !stateInflight else { return }
        Task {
            stateInflight = true
            defer { stateInflight = false }
            guard let api = api() else { return }
            do {
                let result = try await api.state(etag: etag)
                if Task.isCancelled { return }
                take(result)
            } catch {}
        }
    }

    /// Launch, foreground, a network change, pull-to-refresh: race the routes again.
    func reconnect() {
        guard link != .unpaired else { return }
        Task { await connection.reconnect() }
    }

    /// `GET /new?projectId=` — start a card in that project (the web page's plus button). The board
    /// is refetched before the id is returned, so the new card is on it when the UI opens it.
    /// nil when the Mac could not be reached or started nothing.
    func newTerminal(projectId: UUID) async -> String? {
        guard let api = api() else { return nil }
        guard let reply = try? await api.newTerminal(projectId: projectId), !reply.id.isEmpty else { return nil }
        if let result = try? await api.state(etag: etag) { take(result) }
        return reply.id
    }

    private static func foldedKey(_ machineId: String) -> String { "fv_folded_\(machineId)" }

    /// Fold a project to its header, or unfold it (the header's chevron).
    func toggleFold(_ projectId: String) {
        if foldedProjects.contains(projectId) { foldedProjects.remove(projectId) }
        else { foldedProjects.insert(projectId) }
    }

    /// `GET /project/move` — a project's header was dropped onto another: reorder the board. The
    /// order is the Mac's (saved there), so every client follows; the board is refetched before
    /// this returns so the sections are already in their new order.
    func moveProject(id: String, onto: String) async {
        guard let api = api(), let a = UUID(uuidString: id), let b = UUID(uuidString: onto), a != b else { return }
        _ = try? await api.moveProject(id: a, onto: b)
        if let result = try? await api.state(etag: etag) { take(result) }
    }

    /// Background: let go of the Mac. iOS would freeze the poll anyway, and a socket the phone no
    /// longer reads is one the Mac holds for nothing — the stream socket goes after the ~30 s iOS
    /// allows (StreamStore.closeAfterBackground), the poll at once.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        pollRoute = nil
        stream.closeAfterBackground()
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
            self.route = route
            if route != pollRoute { startPolling(route) }
            // The doorbell on the route that won; the long poll above keeps running as the
            // fallback, so a lost socket costs latency, not correctness.
            stream.connect(route)
            openChatIds.forEach { chats[$0]?.refresh() }
            Task {
                let mac = await connection.mac
                self.mac = mac
                onMacChanged?(mac)
            }
        case .offline(let since, let error):
            link = .offline(since: since)
            lastError = error
            self.route = nil
            pollTask?.cancel(); pollTask = nil; pollRoute = nil
        case .stopped:
            if link != .unpaired { link = .stopped }
        }
    }

    // MARK: - The doorbell

    private func streamConnected(_ route: Route) {
        self.route = route
        subscribeChats()
    }

    private func handleStream(_ event: StreamEvent) {
        switch event.t {
        case .hello:
            if let api = event.api { apiLevel = api }
        case .state:
            refetchState()
        case .conv:
            if let id = event.id, openChatIds.contains(id) { chats[id]?.refresh() }
        case .attn:
            if let n = notifier { n.attn(event, machineId: machineId) }
        case .files:
            lastFilesRing = Date()
        case .pm:
            lastPMRing = Date()
        }
    }

    /// Routes the app found itself (a Bonjour resolution) — extra candidates for the next race.
    func setExtraRoutes(_ routes: [Route]) {
        Task { await connection.setExtraRoutes(routes) }
    }

    private func startPolling(_ route: Route) {
        pollTask?.cancel()
        pollRoute = route
        let api = APIClient(base: route.baseURL, token: token, session: session, etags: etags)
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
                    self.noteUnauthorized()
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
            if let api = snap.api { apiLevel = api }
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
