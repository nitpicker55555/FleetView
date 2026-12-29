import FleetViewClient
import Foundation

/// Run async code from the synchronous test shim.
final class ResultBox<T>: @unchecked Sendable { var result: Result<T, Error>? }

func blocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task {
        do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}

/// A network of routes that answer after a delay, fail, hang, or belong to another Mac.
struct FakeNet: Sendable {
    enum Behaviour: Sendable {
        case answer(after: Double, id: String?)
        case fail(after: Double)
        case hang
    }
    let routes: [Route: Behaviour]

    func probe(_ r: Route) async throws -> PingReply {
        switch routes[r] ?? .fail(after: 0) {
        case .answer(let after, let id):
            try await Task.sleep(for: .seconds(after))
            return PingReply(scope: r.kind == .tailscale ? "tailscale" : "lan", id: id, api: id == nil ? nil : 1)
        case .fail(let after):
            try await Task.sleep(for: .seconds(after))
            throw URLError(.cannotConnectToHost)
        case .hang:
            try await Task.sleep(for: .seconds(3600))
            throw URLError(.timedOut)
        }
    }
}

final class ConnectionTests: XCTestCase {
    static let me = "0123456789abcdef"
    static let machine = WebSnapshot.Machine(id: me, name: "Studio", host: "studio", lan: "192.168.1.9",
                                             tailscale: "100.101.7.23", port: 8080)
    static let lanIP = Route(kind: .lan, host: "192.168.1.9", port: 8080)
    static let local = Route(kind: .lan, host: "studio.local", port: 8080)
    static let ts = Route(kind: .tailscale, host: "100.101.7.23", port: 8080)
    static var mac: PairedMac { PairedMac(machine: machine, deviceId: "d1", pairedAt: Date(timeIntervalSince1970: 0)) }

    // MARK: - Candidates

    func testCandidatesAreLANFirstWithoutRepeats() {
        var mac = Self.mac
        XCTAssertEqual(mac.candidates(), [Self.lanIP, Self.local, Self.ts])
        // The route that worked last goes first within its kind, and never ahead of a better kind:
        // last night's tailnet route must not make home slower this morning.
        mac.lastRoute = Self.ts
        XCTAssertEqual(mac.candidates(), [Self.lanIP, Self.local, Self.ts])
        mac.lastRoute = Self.local
        XCTAssertEqual(mac.candidates(), [Self.local, Self.lanIP, Self.ts])
        let bonjour = Route(kind: .lan, host: "192.168.1.44", port: 8080)
        XCTAssertEqual(mac.candidates(extra: [bonjour]), [Self.local, bonjour, Self.lanIP, Self.ts])
    }

    func testIPv6RoutesAreBracketed() {
        XCTAssertEqual(Route(kind: .lan, host: "fe80::1", port: 8080).baseURL.absoluteString, "http://[fe80::1]:8080/")
    }

    func testRefreshFollowsTheMacButNeverForgetsAnAddress() {
        var mac = Self.mac
        mac.refresh(from: .init(id: Self.me, name: "Studio", host: "studio", lan: "192.168.1.50", tailscale: nil, port: 8081))
        XCTAssertEqual(mac.machine.lan, "192.168.1.50")
        XCTAssertEqual(mac.machine.tailscale, "100.101.7.23", "a tailnet that is down for a moment erased the address")
        XCTAssertEqual(mac.machine.port, 8081)
        mac.refresh(from: .init(id: "someoneelse", name: "X", host: nil, lan: "10.0.0.1", tailscale: nil, port: 1))
        XCTAssertEqual(mac.machine.lan, "192.168.1.50", "another Mac's /state was merged in")
    }

    // MARK: - The race

    private func race(_ net: FakeNet, grace: Duration = .milliseconds(300),
                      deadline: Duration = .seconds(5)) throws -> (RouteRace.Outcome, Double) {
        let start = Date()
        let outcome = try blocking {
            await RouteRace.run([Self.lanIP, Self.local, Self.ts], machineId: Self.me, grace: grace,
                                deadline: deadline, probe: { @Sendable r in try await net.probe(r) })
        }
        return (outcome, Date().timeIntervalSince(start))
    }

    private func winner(_ o: RouteRace.Outcome) -> Route? {
        if case .won(let w) = o { return w.route }
        return nil
    }

    func testTheLANWinsAtHomeEvenWhenTheTailnetAnswersFirst() throws {
        let (o, t) = try race(FakeNet(routes: [Self.lanIP: .answer(after: 0.08, id: Self.me),
                                               Self.local: .hang,
                                               Self.ts: .answer(after: 0.01, id: Self.me)]))
        XCTAssertEqual(winner(o), Self.lanIP)
        XCTAssertTrue(t < 1, "took \(t)s")
    }

    func testAwayFromHomeTheTailnetWinsAfterGraceNotAfterEveryTimeout() throws {
        let (o, t) = try race(FakeNet(routes: [Self.lanIP: .hang, Self.local: .hang,
                                               Self.ts: .answer(after: 0.02, id: Self.me)]))
        XCTAssertEqual(winner(o), Self.ts)
        XCTAssertTrue(t < 1, "waited \(t)s for routes that will never answer")
    }

    func testAnotherMacAtTheOldAddressIsNotTaken() throws {
        let (o, _) = try race(FakeNet(routes: [Self.lanIP: .answer(after: 0, id: "feedfacefeedface"),
                                               Self.local: .fail(after: 0),
                                               Self.ts: .answer(after: 0.03, id: Self.me)]))
        XCTAssertEqual(winner(o), Self.ts)
    }

    func testAllFailingFastLosesFast() throws {
        let (o, t) = try race(FakeNet(routes: [Self.lanIP: .fail(after: 0), Self.local: .fail(after: 0.01),
                                               Self.ts: .fail(after: 0.02)]))
        guard case .lost(let why) = o else { return XCTFail("won with nothing answering") }
        XCTAssertEqual(why.count, 3)
        XCTAssertTrue(t < 1, "waited for the deadline with every route already failed")
    }

    func testNothingAnsweringEndsAtTheDeadline() throws {
        let (o, t) = try race(FakeNet(routes: [Self.lanIP: .hang, Self.local: .hang, Self.ts: .hang]),
                              deadline: .milliseconds(200))
        guard case .lost(let why) = o else { return XCTFail("won with nothing answering") }
        XCTAssertEqual(why.count, 3)
        XCTAssertTrue(t < 1.5, "hung past the deadline: \(t)s")
    }

    func testAVerifiedRouteBeatsAnUnverifiedBetterOne() throws {
        // An old server on the LAN that does not say who it is vs. the paired Mac on the tailnet.
        let (o, _) = try race(FakeNet(routes: [Self.lanIP: .answer(after: 0, id: nil), Self.local: .fail(after: 0),
                                               Self.ts: .answer(after: 0.05, id: Self.me)]))
        XCTAssertEqual(winner(o), Self.ts)
    }

    func testAnOlderServerIsStillReachable() throws {
        let (o, _) = try race(FakeNet(routes: [Self.lanIP: .answer(after: 0, id: nil), Self.local: .fail(after: 0),
                                               Self.ts: .fail(after: 0)]))
        guard case .won(let w) = o else { return XCTFail("an api-0 server was refused") }
        XCTAssertEqual(w.route, Self.lanIP)
        XCTAssertFalse(w.verified)
    }

    // MARK: - Backoff

    func testBackoffDoublesToItsCapAndJitterOnlyShortens() {
        let b = Backoff(base: 0.5, cap: 10)
        XCTAssertEqual(b.delay(attempt: 0, jitter: 1), 0.5)
        XCTAssertEqual(b.delay(attempt: 3, jitter: 1), 4)
        XCTAssertEqual(b.delay(attempt: 10, jitter: 1), 10)
        XCTAssertEqual(b.delay(attempt: 10, jitter: 0), 5)
    }

    // MARK: - MacConnection

    /// Probe results that change per round: round n uses `rounds[min(n, last)]`.
    final class Rounds: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
        let rounds: [FakeNet]
        init(_ rounds: [FakeNet]) { self.rounds = rounds }
        func probe(_ r: Route) async throws -> PingReply {
            let net = lock.withLock { () -> FakeNet in
                defer { count += 1 }
                return rounds[min(count / 3, rounds.count - 1)]
            }
            return try await net.probe(r)
        }
    }

    private func statuses(_ c: MacConnection, until stop: @escaping @Sendable (MacConnection.Status) -> Bool)
        throws -> [MacConnection.Status] {
        try blocking {
            var seen: [MacConnection.Status] = []
            for await s in c.statusUpdates {
                seen.append(s)
                if stop(s) { break }
            }
            return seen
        }
    }

    func testOfflineIsSaidAfterTwoRoundsAndRecoveryIsAutomatic() throws {
        let down = FakeNet(routes: [Self.lanIP: .fail(after: 0), Self.local: .fail(after: 0), Self.ts: .fail(after: 0)])
        let up = FakeNet(routes: [Self.lanIP: .fail(after: 0), Self.local: .fail(after: 0),
                                  Self.ts: .answer(after: 0, id: Self.me)])
        let rounds = Rounds([down, down, down, up])
        let c = MacConnection(mac: Self.mac, probe: { @Sendable r in try await rounds.probe(r) }, sleep: { _ in }, jitter: { 0 },
                              now: { Date(timeIntervalSince1970: 100) })
        try blocking { await c.reconnect() }
        let seen = try statuses(c) { if case .connected = $0 { return true }; return false }
        XCTAssertEqual(seen.first, .connecting(attempt: 0))
        XCTAssertTrue(seen.contains(.connecting(attempt: 1)))
        let offline = seen.filter { if case .offline = $0 { return true }; return false }
        XCTAssertFalse(offline.isEmpty, "never said offline: \(seen)")
        XCTAssertEqual(seen.last, .connected(Self.ts, verified: true))
        let last = try blocking { await c.mac.lastRoute }
        XCTAssertEqual(last, Self.ts)
    }

    func testReconnectCutsABackoffWaitShort() throws {
        let down = FakeNet(routes: [Self.lanIP: .fail(after: 0), Self.local: .fail(after: 0), Self.ts: .fail(after: 0)])
        let up = FakeNet(routes: [Self.lanIP: .answer(after: 0, id: Self.me), Self.local: .fail(after: 0),
                                  Self.ts: .fail(after: 0)])
        let rounds = Rounds([down, up])
        // A wait that would last an hour: only a reconnect can end it.
        let c = MacConnection(mac: Self.mac, probe: { @Sendable r in try await rounds.probe(r) },
                              sleep: { try await Task.sleep(for: .seconds(3600 * $0 + 3600)) }, jitter: { 0 })
        try blocking { await c.reconnect() }
        _ = try statuses(c) { $0 == .connecting(attempt: 1) }
        let start = Date()
        try blocking { await c.reconnect() }      // the phone came back to the foreground
        let seen = try statuses(c) { if case .connected = $0 { return true }; return false }
        XCTAssertEqual(seen.last, .connected(Self.lanIP, verified: true))
        XCTAssertTrue(Date().timeIntervalSince(start) < 2)
    }

    func testStopSaysStopped() throws {
        let c = MacConnection(mac: Self.mac, probe: { @Sendable r in try await FakeNet(routes: [:]).probe(r) }, sleep: { _ in }, jitter: { 0 })
        try blocking { await c.reconnect(); await c.stop() }
        let s = try blocking { await c.status }
        XCTAssertEqual(s, .stopped)
    }
}
