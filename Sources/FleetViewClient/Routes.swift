import Foundation

/// One way to reach a Mac: an address and the port FleetView listens on there.
public struct Route: Hashable, Sendable, Codable, CustomStringConvertible {
    /// Declared in order of preference: when two routes both answer, the earlier kind wins. The LAN
    /// is faster and does not depend on the tailnet being up; the tailnet works from anywhere.
    public enum Kind: String, Codable, Sendable, CaseIterable, Comparable {
        case lan, tailscale, relay
        public static func < (a: Kind, b: Kind) -> Bool {
            allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
        }
    }

    public let kind: Kind
    public let host: String
    public let port: Int

    public init(kind: Kind, host: String, port: Int) {
        self.kind = kind; self.host = host; self.port = port
    }

    public var baseURL: URL {
        // An IPv6 literal needs brackets in a URL; anything else goes as it is.
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return URL(string: "http://\(h):\(port)/")!
    }

    public var description: String { "\(kind.rawValue) \(host):\(port)" }
}

/// A Mac this phone has paired with — what is kept between launches (the token is not here; it is
/// in the Keychain, keyed by `machine.id`).
public struct PairedMac: Codable, Sendable, Equatable, Identifiable {
    /// Its addresses as last heard — from the QR, then refreshed from every `/state`, so a Mac whose
    /// LAN address DHCP has moved is followed rather than lost.
    public var machine: WebSnapshot.Machine
    public let deviceId: String
    public let pairedAt: Date
    /// The route that last worked, tried first next time (it still has to win the race).
    public var lastRoute: Route?

    public var id: String { machine.id }

    public init(machine: WebSnapshot.Machine, deviceId: String, pairedAt: Date, lastRoute: Route? = nil) {
        self.machine = machine; self.deviceId = deviceId; self.pairedAt = pairedAt; self.lastRoute = lastRoute
    }

    /// Every address worth trying, best first, without repeats:
    /// the LAN address, then `<host>.local` (slower to resolve, but right after DHCP has moved the
    /// address), then the tailnet. `extra` is what the app found itself (a Bonjour resolution).
    public func candidates(extra: [Route] = []) -> [Route] {
        var out: [Route] = []
        func add(_ r: Route?) { if let r, !out.contains(r) { out.append(r) } }
        let port = machine.port
        add(lastRoute)
        for r in extra { add(r) }
        add(machine.lan.map { Route(kind: .lan, host: $0, port: port) })
        add(machine.host.map { Route(kind: .lan, host: $0.hasSuffix(".local") ? $0 : "\($0).local", port: port) })
        add(machine.tailscale.map { Route(kind: .tailscale, host: $0, port: port) })
        // Preference is by kind first; within a kind, the order above.
        return out.enumerated().sorted { a, b in
            a.element.kind != b.element.kind ? a.element.kind < b.element.kind : a.offset < b.offset
        }.map(\.element)
    }

    /// Take in what the Mac says about itself now. The id never changes (a different id is a
    /// different Mac, and is not merged); a nil address is not taken as news — the tailnet being
    /// down for a moment must not erase the only way to reach the Mac from outside.
    public mutating func refresh(from now: WebSnapshot.Machine) {
        guard now.id == machine.id else { return }
        machine = WebSnapshot.Machine(id: machine.id, name: now.name, host: now.host ?? machine.host,
                                      lan: now.lan ?? machine.lan, tailscale: now.tailscale ?? machine.tailscale,
                                      port: now.port)
    }
}

/// Probes every route at once and picks one.
///
/// Racing rather than trying in turn is what makes leaving the house cost a second instead of the
/// sum of every timeout: the LAN address that no longer answers is simply beaten by the tailnet.
/// A route only counts if the Mac that answers is the one paired with — a LAN address is someone
/// else's after a DHCP lease moves. When a better kind of route answers soon after a worse one
/// (within `grace`), it is taken instead: at home the LAN should win even if the tailnet's answer
/// happened to land first.
public enum RouteRace {
    public enum Failure: Error, Equatable, Sendable {
        case wrongMachine(String)   // answered, but it is a different FleetView
        case unreachable(String)    // the probe failed or timed out
    }

    public struct Winner: Equatable, Sendable {
        public let route: Route
        public let ping: PingReply
        /// false when the server is older than api 1 and did not say who it is — accepted, since
        /// it is all an old server can offer, but the app should prefer a verified route.
        public let verified: Bool
    }

    public enum Outcome: Equatable, Sendable {
        case won(Winner)
        case lost([Route: Failure])
    }

    public static func run(_ candidates: [Route], machineId: String,
                           grace: Duration = .milliseconds(300),
                           deadline: Duration = .seconds(6),
                           probe: @escaping @Sendable (Route) async throws -> PingReply) async -> Outcome {
        guard !candidates.isEmpty else { return .lost([:]) }
        enum Event: Sendable {
            case answer(Int, Result<PingReply, Failure>)
            case graceOver
            case deadline
        }
        return await withTaskGroup(of: Event.self) { group in
            for (i, route) in candidates.enumerated() {
                group.addTask {
                    do {
                        let ping = try await probe(route)
                        if let id = ping.id, id != machineId { return .answer(i, .failure(.wrongMachine(id))) }
                        return .answer(i, .success(ping))
                    } catch {
                        return .answer(i, .failure(.unreachable(String(describing: error))))
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return .deadline
            }

            var best: (index: Int, ping: PingReply)?
            var finished = Set<Int>()
            var failures: [Route: Failure] = [:]
            var graceStarted = false

            /// Verified beats unverified; between equals, the earlier candidate (preference order).
            func beats(_ i: Int, _ ping: PingReply, _ current: (index: Int, ping: PingReply)) -> Bool {
                let v = ping.id != nil, cv = current.ping.id != nil
                return v != cv ? v : i < current.index
            }

            /// Nothing still running could beat the best so far — answer without waiting for grace.
            func settled() -> Bool {
                guard let best else { return finished.count == candidates.count }
                let couldBeat = best.ping.id == nil ? Array(candidates.indices) : Array(0..<best.index)
                return couldBeat.allSatisfy { finished.contains($0) }
            }

            while let event = await group.next() {
                switch event {
                case .answer(let i, .success(let ping)):
                    finished.insert(i)
                    if best.map({ beats(i, ping, $0) }) ?? true { best = (i, ping) }
                    if !graceStarted {
                        graceStarted = true
                        group.addTask {
                            try? await Task.sleep(for: grace)
                            return .graceOver
                        }
                    }
                case .answer(let i, .failure(let f)):
                    finished.insert(i)
                    failures[candidates[i]] = f
                case .graceOver, .deadline:
                    // Grace only starts once something has answered, so either way it is time.
                    group.cancelAll()
                    return outcome(best, candidates, failures)
                }
                if settled() {
                    group.cancelAll()
                    return outcome(best, candidates, failures)
                }
            }
            return outcome(best, candidates, failures)
        }
    }

    private static func outcome(_ best: (index: Int, ping: PingReply)?, _ candidates: [Route],
                                _ failures: [Route: Failure]) -> Outcome {
        guard let best else {
            var all = failures
            for r in candidates where all[r] == nil { all[r] = .unreachable("timed out") }
            return .lost(all)
        }
        return .won(Winner(route: candidates[best.index], ping: best.ping, verified: best.ping.id != nil))
    }
}

/// How long to wait before the next try after `attempt` failures in a row: doubling from `base` to
/// `cap`, spread by jitter so a Mac coming back is not met by every client at the same instant.
public struct Backoff: Sendable, Equatable {
    public var base: Double = 0.5
    public var cap: Double = 10
    public init(base: Double = 0.5, cap: Double = 10) { self.base = base; self.cap = cap }

    /// `jitter` in 0...1 (random in the app, fixed in tests) scales the delay between half and all of it.
    public func delay(attempt: Int, jitter: Double) -> Double {
        let raw = min(cap, base * pow(2, Double(max(0, attempt))))
        return raw * (0.5 + 0.5 * min(1, max(0, jitter)))
    }
}
