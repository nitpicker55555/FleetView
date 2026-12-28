import FleetViewClient
import Foundation
import Network
import Observation
import UIKit

/// A pending "open this card" request (notification tap or `fleetview://card` link). A plain
/// struct so SwiftUI's `onChange(of:)` can compare it.
struct CardRef: Equatable, Sendable {
    let machineId: String
    let cardId: String
}

/// The app's root model: the paired Macs, a `BoardStore` for each, and the two things that
/// make every one of them reconnect — the network changing and the app coming back.
@MainActor @Observable
final class Fleet {
    let macs = MacList()
    let notifier = Notifier()
    private let bonjour = BonjourBrowser()
    private(set) var boards: [String: BoardStore] = [:]
    private let path = NWPathMonitor()
    private var lastPath: NWPath?
    private var active = false
    private var debounce: Task<Void, Never>?
    /// A notification tap (or a fleetview://card link) waiting to be shown by the board.
    private(set) var openCard: CardRef?
    /// Board option: pin the most recently started running card above every other board section.
    var pinRunningCard: Bool {
        didSet { UserDefaults.standard.set(pinRunningCard, forKey: Self.pinRunningCardKey) }
    }
    private static let pinRunningCardKey = "fv_pin_running_card"

    init() {
        pinRunningCard = UserDefaults.standard.bool(forKey: Self.pinRunningCardKey)
        for mac in macs.macs { makeBoard(mac) }
        path.pathUpdateHandler = { [weak self] p in
            Task { @MainActor in self?.pathChanged(p) }
        }
        path.start(queue: DispatchQueue(label: "FleetView.path"))
        notifier.onOpenCard = { [weak self] machineId, cardId in self?.openCardLink(machineId: machineId, cardId: cardId) }
        // Bonjour answers become extra candidate routes for the paired Mac they name.
        bonjour.onUpdate = { [weak self] routes in self?.applyBonjour(routes) }
        bonjour.start()
    }

    var current: BoardStore? {
        macs.selected.flatMap { boards[$0.id] }
    }

    // MARK: - Lifecycle

    /// Foreground. Whatever iOS left of the connections is presumed dead: race every Mac again —
    /// which hard-resets the stream sockets and re-fetches everything with its ETags.
    func becameActive() {
        active = true
        notifier.becameActive()
        boards.values.forEach { $0.reconnect() }
    }

    func wentToBackground() {
        active = false
        notifier.wentToBackground()
        boards.values.forEach { $0.stop() }
    }

    // MARK: - Deep links

    /// `fleetview://card?m=<machineId>&id=<cardId>` — a notification tap lands here.
    func openCardLink(machineId: String, cardId: String) {
        if boards[machineId] != nil { macs.selectedId = machineId }
        openCard = CardRef(machineId: machineId, cardId: cardId)
    }

    /// The board consumed the request.
    func consumeOpenCard() -> CardRef? {
        defer { openCard = nil }
        return openCard
    }

    // MARK: - Bonjour

    private func applyBonjour(_ routes: [String: [Route]]) {
        for (id, rs) in routes where boards[id] != nil {
            boards[id]?.setExtraRoutes(rs)
        }
    }

    /// Wi-Fi to cellular, Tailscale up or down, a new network. Debounced: one change often arrives
    /// as several updates within a fraction of a second.
    private func pathChanged(_ p: NWPath) {
        defer { lastPath = p }
        guard active, let last = lastPath else { return }
        guard p.status != last.status || p.availableInterfaces.map(\.name) != last.availableInterfaces.map(\.name)
                || p.usesInterfaceType(.wifi) != last.usesInterfaceType(.wifi) else { return }
        debounce?.cancel()
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, p.status == .satisfied else { return }
            boards.values.forEach { $0.reconnect() }
        }
    }

    // MARK: - Pairing

    enum PairFailure: LocalizedError {
        case unreachable
        case refused(PairError, remaining: Int?)
        case tooOld
        case other(String)

        var errorDescription: String? {
            switch self {
            case .unreachable:
                return "Couldn't reach the Mac. Is this iPhone on the same Wi-Fi, or is Tailscale on?"
            case .refused(.wrongCode, let left):
                return "That code isn't right." + (left.map { " \($0) tries left." } ?? "")
            case .refused(.expired, _): return "The code has expired. Show a new one on the Mac."
            case .refused(.exhausted, _): return "Too many wrong tries. Show a new code on the Mac."
            case .refused(.noOffer, _): return "The Mac isn't showing a pairing code. Open it again on the Mac."
            case .refused(.badRequest, _): return "The Mac didn't understand the request."
            case .tooOld: return "FleetView on this Mac is too old to pair with. Update it first."
            case .other(let s): return s
            }
        }
    }

    /// Pair from a scanned (or opened) `fleetview://pair` link: race the addresses it carries,
    /// then trade the code for a token on the route that won.
    func pair(_ link: PairingLink) async throws {
        let machine = WebSnapshot.Machine(id: link.machineId, name: link.name, host: link.host, lan: link.lan,
                                          tailscale: link.tailscale, port: link.port)
        let candidates = PairedMac(machine: machine, deviceId: "", pairedAt: Date()).candidates()
        let session = URLSession(configuration: .ephemeral)
        let outcome = await RouteRace.run(candidates, machineId: link.machineId) { route in
            try await APIClient(base: route.baseURL, token: nil, session: session).ping(timeout: 3)
        }
        guard case .won(let w) = outcome else { throw PairFailure.unreachable }
        try await pair(at: w.route, code: link.code, session: session)
    }

    /// Pair by typing the address and the code (no camera, or the Mac mini over SSH).
    func pair(host: String, port: Int, code: String) async throws {
        let h = host.trimmingCharacters(in: .whitespaces)
        let kind: Route.Kind = IPv4Prefix.isTailscale(h) ? .tailscale : .lan
        try await pair(at: Route(kind: kind, host: h, port: port), code: code,
                       session: URLSession(configuration: .ephemeral))
    }

    private func pair(at route: Route, code: String, session: URLSession) async throws {
        let api = APIClient(base: route.baseURL, token: nil, session: session)
        let reply: PairReply
        do {
            reply = try await api.pair(PairRequest(code: code, name: Self.deviceName, model: Self.model))
        } catch APIClient.Failure.pairing(let why, let remaining) {
            throw PairFailure.refused(why, remaining: remaining)
        } catch APIClient.Failure.http(404, _) {
            throw PairFailure.tooOld
        } catch let e as URLError {
            throw e.code == .timedOut || e.code == .cannotConnectToHost || e.code == .cannotFindHost
                ? PairFailure.unreachable : PairFailure.other(e.localizedDescription)
        }
        let mac = PairedMac(machine: reply.machine, deviceId: reply.deviceId, pairedAt: Date(), lastRoute: route)
        boards[mac.id]?.stop()
        BoardCache.remove(mac.id)
        macs.add(mac, token: reply.token)
        makeBoard(mac)
        if active { boards[mac.id]?.reconnect() }
    }

    func unpair(_ id: String) {
        boards[id]?.stop()
        boards[id]?.stream.close()
        boards[id] = nil
        BoardCache.remove(id)
        macs.remove(id)
    }

    private func makeBoard(_ mac: PairedMac) {
        let board = BoardStore(mac: mac)
        board.onMacChanged = { [weak self] m in self?.macs.update(m) }
        board.notifier = notifier
        boards[mac.id] = board
    }

    /// What the Mac's device list will call this phone. iOS 16+ gives apps a generic "iPhone"
    /// here without a special entitlement, so the model is sent too.
    static var deviceName: String { UIDevice.current.name }

    static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

enum IPv4Prefix {
    /// 100.64.0.0/10, Tailscale's range.
    static func isTailscale(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}
