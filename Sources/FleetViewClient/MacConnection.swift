import Foundation

/// Keeps one paired Mac reachable: which route to use right now, and what to tell the person.
///
/// It does not watch the network or the app's lifecycle itself — that is iOS's (NWPathMonitor,
/// scene phase) and lives in the app, which calls in:
/// - `reconnect()` on launch, on returning to the foreground (iOS may have frozen the process for
///   hours; every connection is presumed dead), on a network path change, and when a request over
///   the current route fails for a network reason;
/// - `stop()` when going to the background.
///
/// While trying it says `connecting`; after `offlineAfter` failed rounds in a row it says
/// `offline`, keeps retrying with backoff, and the UI shows the cached board with its age. A round
/// is one `RouteRace` over every candidate, so one round already covers "the LAN is gone but the
/// tailnet is there".
public actor MacConnection {
    public enum Status: Equatable, Sendable {
        case connecting(attempt: Int)
        case connected(Route, verified: Bool)
        case offline(since: Date, lastError: String)
        case stopped
    }

    public private(set) var status: Status = .stopped
    public private(set) var mac: PairedMac
    public var route: Route? {
        if case .connected(let r, _) = status { return r }
        return nil
    }

    /// Every change of `status`. One consumer only (an AsyncStream is not a broadcast): the app's
    /// store for this Mac reads it and republishes to its views.
    public nonisolated let statusUpdates: AsyncStream<Status>
    private let continuation: AsyncStream<Status>.Continuation

    private let probe: @Sendable (Route) async throws -> PingReply
    private let sleep: @Sendable (Double) async throws -> Void
    private let jitter: @Sendable () -> Double
    private let backoff: Backoff
    private let offlineAfter: Int
    private let now: @Sendable () -> Date
    private var extra: [Route] = []
    private var loop: Task<Void, Never>?
    private var generation = 0

    public init(mac: PairedMac,
                backoff: Backoff = Backoff(),
                offlineAfter: Int = 2,
                probe: @escaping @Sendable (Route) async throws -> PingReply,
                sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.mac = mac
        self.backoff = backoff
        self.offlineAfter = offlineAfter
        self.probe = probe
        self.sleep = sleep
        self.jitter = jitter
        self.now = now
        (statusUpdates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
    }

    /// Race the routes again from scratch, cancelling any round or wait in progress.
    public func reconnect() {
        loop?.cancel()
        generation += 1
        let gen = generation
        loop = Task { await self.run(gen) }
    }

    /// Stop trying (the app is going to the background). `reconnect()` starts again.
    public func stop() {
        loop?.cancel()
        loop = nil
        generation += 1
        set(.stopped)
    }

    /// Routes the app found itself — a Bonjour resolution of `_fleetview._tcp` with this id.
    public func setExtraRoutes(_ routes: [Route]) { extra = routes }

    /// What `/state` said about the Mac: its current addresses, followed for next time.
    public func refresh(machine: WebSnapshot.Machine) { mac.refresh(from: machine) }

    // MARK: -

    private func run(_ gen: Int) async {
        // A task cancelled before it first ran still runs: without this, a reconnect-then-stop
        // left "connecting" showing over "stopped".
        guard !Task.isCancelled, gen == generation else { return }
        var failures = 0
        var offlineSince: Date?
        // Keep showing the old route while re-racing after a path change — it may well win again,
        // and flashing "connecting" on every Wi-Fi blip is the kind of noise that reads as broken.
        if route == nil { set(.connecting(attempt: 0)) }
        while !Task.isCancelled && gen == generation {
            let outcome = await RouteRace.run(mac.candidates(extra: extra), machineId: mac.machine.id,
                                              probe: probe)
            guard !Task.isCancelled, gen == generation else { return }
            switch outcome {
            case .won(let w):
                mac.lastRoute = w.route
                set(.connected(w.route, verified: w.verified))
                return
            case .lost(let why):
                failures += 1
                if failures >= offlineAfter {
                    let since = offlineSince ?? now()
                    offlineSince = since
                    set(.offline(since: since, lastError: Self.summary(why)))
                } else {
                    set(.connecting(attempt: failures))
                }
                do { try await sleep(backoff.delay(attempt: failures - 1, jitter: jitter())) }
                catch { return }   // cancelled: a newer round has taken over
            }
        }
    }

    private func set(_ s: Status) {
        guard s != status else { return }
        status = s
        continuation.yield(s)
    }

    private static func summary(_ failures: [Route: RouteRace.Failure]) -> String {
        if failures.isEmpty { return "no address to try" }
        let wrong = failures.values.filter { if case .wrongMachine = $0 { return true }; return false }
        if wrong.count == failures.count { return "another FleetView answered at this Mac's addresses" }
        return "no route answered (" + failures.keys.map(\.description).sorted().joined(separator: ", ") + ")"
    }
}
