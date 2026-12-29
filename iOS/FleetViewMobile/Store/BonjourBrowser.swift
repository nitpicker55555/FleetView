import FleetViewClient
import Foundation
import Network

/// Browses the LAN for `_fleetview._tcp` (what the Mac's WebServer advertises) and turns each
/// answer into a candidate `Route` for the Mac whose TXT `id` matches — the way a paired Mac is
/// re-found after DHCP has moved its address (docs/design/2026-12-25-ios-client.md, "Bonjour").
/// Being found is not being trusted: the route still has to win the race's `/ping` id check, and
/// pairing still needs the code.
///
/// NWBrowser's callbacks arrive on the queue it was started on; this class is main-actor only, so
/// the app can hang the results straight off `Fleet`.
@MainActor
final class BonjourBrowser {
    /// machine id → the LAN routes that currently answer for it.
    var onUpdate: (([String: [Route]]) -> Void)?

    private var browser: NWBrowser?
    private var results: [String: [Route]] = [:]

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.allowLocalEndpointReuse = true
        // bonjourWithTXTRecord is what puts the record in `result.metadata`.
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_fleetview._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] _, changes in
            Task { @MainActor in self?.apply(changes) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                if case .failed = state { self?.browser?.cancel(); self?.browser = nil }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        results = [:]
    }

    private func apply(_ changes: Set<NWBrowser.Result.Change>) {
        for change in changes {
            switch change {
            case .added(let r), .changed(_, let r, _):
                add(r)
            case .removed(let r):
                remove(r)
            case .identical:
                break
            @unknown default:
                break
            }
        }
        onUpdate?(results)
    }

    private func add(_ r: NWBrowser.Result) {
        guard let route = Self.route(r), let id = Self.machineId(r) else { return }
        var set = results[id] ?? []
        if !set.contains(route) { set.append(route) }
        results[id] = set
    }

    private func remove(_ r: NWBrowser.Result) {
        guard let route = Self.route(r), let id = Self.machineId(r) else { return }
        results[id]?.removeAll { $0 == route }
        if results[id]?.isEmpty == true { results[id] = nil }
    }

    private static func machineId(_ r: NWBrowser.Result) -> String? {
        if case .bonjour(let txt) = r.metadata { return txt["id"] }
        return nil
    }

    private static func route(_ r: NWBrowser.Result) -> Route? {
        guard case .hostPort(let host, let port) = r.endpoint else { return nil }
        // debugDescription of an .ipv4/.ipv6 host is the bare address; .name keeps its domain.
        let h = host.debugDescription
        guard !h.isEmpty else { return nil }
        return Route(kind: .lan, host: h, port: Int(port.rawValue))
    }
}
