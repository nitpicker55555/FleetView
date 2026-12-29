import CryptoKit
import FleetViewAudit
import FleetViewAuth
import FleetViewClient
import FleetViewFiles
import FleetViewTerm
import Foundation
import IOKit
import Network
import SystemConfiguration

/// The wire types themselves (`WebSnapshot` and the rest of `/state`) live in `FleetViewClient`,
/// shared with the iPhone app. What only this Mac can answer — who it is — stays here.
extension WebSnapshot.Machine {
    /// Asked on every /state, so the parts that cannot change while the app runs (or would need
    /// a rename to) are read once; the addresses are read each time, as the networks come and go.
    static func current(port: Int) -> WebSnapshot.Machine {
        WebSnapshot.Machine(id: MachineIdentity.fixed.id, name: MachineIdentity.fixed.name,
                            host: MachineIdentity.fixed.host,
                            lan: Tooling.lanIP(), tailscale: Tooling.tailscaleIP(), port: port)
    }
}

enum MachineIdentity {
    /// Thread-safe (a static let), so `/ping` can name the machine off the main actor.
    static let fixed: (id: String, name: String, host: String?) = {
        let host = SCDynamicStoreCopyLocalHostName(nil) as String?
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? host ?? "Mac"
        // The hardware UUID, hashed with the account: stable across reinstalls and renames,
        // different for a second account's FleetView on the same Mac, and not the raw UUID.
        let seed = "fleetview:\(platformUUID() ?? host ?? name):\(NSUserName())"
        let id = SHA256.hash(data: Data(seed.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return (id, name, host)
    }()

    private static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }
}

/// A tiny, dependency-free HTTP/1.1 server (Network.framework) that serves the web dashboard.
/// One page plus a handful of JSON endpoints; every request is answered once and the connection is
/// closed. All app state is read on the main actor via `AppState.webResponse`; the handlers kept
/// here are the ones whose work is file I/O rather than state, so they stay off it.
final class WebServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "fun.puzhen.fleetview.web")
    private(set) var port: Int = 0
    weak var app: AppState? {
        didSet { let a = app; queue.async { self.hub.app = a } }
    }
    /// `/stream`'s clients (the iPhone app's doorbell). Touched only on `queue`.
    private lazy var hub = StreamHub(queue: queue)

    /// The devices paired with this FleetView and the pairing code on offer (docs/design/
    /// 2026-12-25-ios-client.md). Thread-safe; read here on the server's queue and by the desktop's
    /// pairing dialog on the main thread.
    let devices: DeviceRegistry = {
        let registry = DeviceRegistry(file: FV.devicesFile)
        if let error = registry.lastError { FV.log("devices: \(error)") }
        return registry
    }()

    /// Listen on `preferredPort`, or the next port that will have us, on all interfaces.
    ///
    /// A relaunch — a deploy, or the self-update handing off — can come up while the instance it
    /// replaces is still letting go of its listener, and the dashboard used to move to 8081 for good,
    /// stranding every phone bookmarked on 8080. The fix was to wait up to 3 s for the port when it
    /// was this app's last time, probing with a plain bind first. That was not enough: on 2026-10-02,
    /// relaunched straight after a quit with the load average at 34, the dashboard came up on 8081
    /// again, and nothing held 8080 by the time anyone looked. So the probe is gone — the listener
    /// itself is the test — and our own port gets 20 s, retried off the main thread, before the
    /// next one is taken. The app finishes launching meanwhile; only the dashboard waits.
    func start(preferredPort: Int = 8080) {
        stateLock.lock(); stopped = false; stateLock.unlock()
        let lastPort = (try? String(contentsOf: FV.webPortFile, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        // What the board shows until the listener says otherwise. It is what we will almost always
        // end up on, and a 0 would hide the panel and the dashboard links in the meantime.
        port = preferredPort
        portCeiling = preferredPort + 100
        queue.async { self.listen(on: preferredPort, ownPort: lastPort == preferredPort, tries: 0) }
    }

    /// Guards `listener` and `stopped`: the listen runs on `queue`, `stop` on the main thread at quit.
    private let stateLock = NSLock()
    /// While a listen is retried or the next port tried, `stop` must be able to end it.
    private var stopped = false
    private var isStopped: Bool { stateLock.lock(); defer { stateLock.unlock() }; return stopped }

    private func listen(on p: Int, ownPort: Bool, tries: Int) {
        guard !isStopped, p < portCeiling, let nwPort = NWEndpoint.Port(rawValue: UInt16(p)) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: nwPort) else {
            listen(on: p + 1, ownPort: false, tries: 0)
            return
        }
        // Announced on the LAN as `_fleetview._tcp`, with the machine id, so the iPhone app finds its
        // Mac again by Bonjour after DHCP has moved its address. Being found is not being trusted:
        // pairing still needs the code.
        l.service = NWListener.Service(name: nil, type: "_fleetview._tcp", domain: nil,
                                       txtRecord: NWTXTRecord(["id": MachineIdentity.fixed.id,
                                                               "api": String(FleetAPI.version)]))
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            conn.start(queue: self.queue)
            HTTPConnection.serve(conn, queue: self.queue, maxBody: Self.maxBody) { [weak self] conn, header, body in
                guard let self else { conn.cancel(); return }
                self.route(conn, header: header, body: body)
            }
        }
        // Holds `l` until it fails or is stopped; a listener that is ready is the server from then on.
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.isStopped else { l.cancel(); return }
                DispatchQueue.main.async { self.port = p }
                try? "\(p)".write(to: FV.webPortFile, atomically: true, encoding: .utf8)   // let fleetctl find us
                if p + 100 != self.portCeiling || tries > 0 {
                    FV.log("web: listening on \(p)" + (tries > 0 ? " after \(tries) retries" : ""))
                }
            case .failed, .waiting:
                l.stateUpdateHandler = nil
                l.cancel()
                if ownPort && tries < Self.ownPortRetries {
                    self.queue.asyncAfter(deadline: .now() + 0.5) {
                        self.listen(on: p, ownPort: true, tries: tries + 1)
                    }
                } else {
                    self.listen(on: p + 1, ownPort: false, tries: 0)
                }
            default:
                break
            }
        }
        stateLock.lock(); listener = l; stateLock.unlock()
        l.start(queue: queue)
    }

    /// 0.5 s apart: 20 s for the port this app had last time to come free.
    private static let ownPortRetries = 40
    /// How far the search for a free port goes, as before: a hundred ports past the preferred one.
    private var portCeiling = 0

    func stop() {
        stateLock.lock()
        stopped = true
        let l = listener
        listener = nil
        stateLock.unlock()
        l?.stateUpdateHandler = nil
        l?.cancel()
    }

    // MARK: - Request handling

    /// Biggest request body accepted. Phone photos land around 2-5 MB; this leaves room for a
    /// full-resolution one without letting a bad request hold memory indefinitely.
    private static let maxBody = 25 * 1024 * 1024

    private func route(_ conn: NWConnection, header: Data, body: Data) {
        // The whole header block is parsed now, not just the request line: the client address,
        // User-Agent and session cookie are what make every downstream event attributable, and they
        // used to be thrown away here.
        let raw = String(data: header, encoding: .utf8) ?? ""
        let request = HTTPRequestHead(raw: raw)
        let path = request?.path ?? "/"
        var params = request?.query ?? [:]
        // The mutation routes also take a POST JSON body whose keys merge into the params — the body
        // wins when both name a key (WebBodyParams.merged). GET carries no body, so the web page and
        // the CLI are answered exactly as before; this is what lets the app keep a prompt out of the
        // URL, where it would land in every log the URL passes through. `/ntfy` is NOT merged: its
        // topic=/server=/off= are honored from the body only — a cross-site HTML form POST can put
        // them in the action URL's query string — so the body's own keys travel beside the query
        // (WebBodyParams.bodyParams) and the handler's rule reads just those (NtfyRoute.mutation).
        let ntfyBody = path == "/ntfy" ? WebBodyParams.bodyParams(body) : nil
        if path == "/type" || path == "/key" || path == "/action" {
            params = WebBodyParams.merged(query: params, body: body)
        }
        let client = Self.clientAddress(conn)
        // A paired device names itself with its token. Phase 1 only attributes: a missing, unknown or
        // revoked token is still served, exactly as every browser is today. `requireAuth` (phase 2)
        // refuses here instead — except from loopback, where the hooks, project-manager and
        // fleetview-send live — once browsers can pair too.
        let device = DeviceRegistry.bearer(fromHeader: request?.headers["authorization"])
            .flatMap { devices.authenticate(token: $0) }
        let scope = WebAudit.shared.begin(request: request, ip: client.ip, port: client.port,
                                          device: device.map { ($0.id, $0.name) })

        if path == "/ping" { handlePing(conn, client.ip, params, scope); return }  // never the main actor
        if path == "/stream" { handleStream(conn, request, scope); return }                // a WebSocket
        if path == "/term" { handleTerm(conn, request, params, scope); return }            // a WebSocket → PTY
        if path == "/pair" || path.hasPrefix("/pair/") || path == "/devices" || path.hasPrefix("/devices/") {
            handlePairing(conn, request, body, params, client.ip, scope); return           // no app state
        }
        if path == "/ask" { handleAsk(conn, params, scope); return }   // long-running; off the main thread
        if path == "/pm" { handlePM(conn, params, scope); return }     // runs a script; off it too
        if path == "/type", params["wait"] == "1" { handleTypeAndWait(conn, params, scope); return }
        if path == "/rewind" { handleRewind(conn, params, scope); return }   // drives the TUI; off it
        if path == "/upload" {                                         // writes a file; no app state
            handleUpload(conn, request, body, params, scope); return
        }
        if path == "/save" {                                           // writes a file; no app state
            handleSave(conn, request, body, params, scope); return
        }
        if path.hasPrefix("/raw/") { handleRaw(conn, path, params, scope); return }
        if path == "/files" { handleFileList(conn, params, scope); return }
        if path == "/file" { handleFileGet(conn, params, scope); return }
        if path == "/browse" { handleBrowse(conn, params, scope); return }
        if path == "/read" { handleRead(conn, params, scope); return }
        if path == "/conversation" { handleConversation(conn, params, request, scope); return }
        if path == "/state" { handleState(conn, params, request, scope); return }      // can wait; off it
        if path == "/conversation/image" { handleConversationImage(conn, params, scope); return }
        if path == "/share" { handleShare(conn, request, body, params, scope); return }  // network; off it
        if path == "/fleet-triggers" || path.hasPrefix("/fleet-triggers/") {          // has a body
            handleFleetTriggers(conn, request, body, params, scope); return
        }
        if path == "/commits" { handleCommits(conn, params, scope); return }
        if path == "/writers" { handleWriters(conn, params, scope); return }
        if path == "/repo" { handleRepo(conn, params, scope); return }  // parsing; off it
        if path == "/capture" { handleCapture(conn, params, scope); return }            // tmux; off it
        if path == "/triggers" { handleTriggers(conn, params, scope); return }          // transcript; off it

        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data())
                return
            }
            MainActor.assumeIsolated {
                // Everything this request provokes — including state changes in handlers that know
                // nothing about logging — is attributed to this browser, at this address.
                let (status, type, body) = AuditContext.with(scope.actor, trace: scope.trace) {
                    app.webResponse(path: path, query: params, method: request?.method ?? "GET",
                                    bodyParams: ntfyBody)
                }
                WebAudit.shared.finish(scope, status: status, bytes: body.count, query: params)
                // The page is 390 KB and changes only with a build or the Mac's colours: kept by the
                // browser and checked on each load, so a reload costs one round trip, not the page.
                let page = (path == "/" || path == "/index.html") && status.hasPrefix("200")
                self.queue.async {
                    self.send(conn, status: status, type: type, body: body, setCookie: scope.setCookie,
                              headers: page ? [("ETag", HTTPReply.etag(body))] : [],
                              cache: page ? "no-cache" : "no-store")
                }
            }
        }
    }

    /// The peer address of an inbound connection. `remoteEndpoint` is only populated once the path
    /// is established, so `endpoint` is the fallback.
    static func clientAddress(_ conn: NWConnection) -> (ip: String, port: Int?) {
        let endpoint = conn.currentPath?.remoteEndpoint ?? conn.endpoint
        guard case .hostPort(let host, let port) = endpoint else { return ("unknown", nil) }
        return (hostString(host), Int(port.rawValue))
    }

    private static func hostString(_ host: NWEndpoint.Host) -> String {
        let raw: String
        switch host {
        case .ipv4(let address): raw = "\(address)"
        case .ipv6(let address): raw = "\(address)"
        case .name(let name, _): raw = name
        @unknown default: raw = "unknown"
        }
        // IPv6 literals arrive with a scope zone ("fe80::1%en0"); the address is the part we want.
        return raw.split(separator: "%").first.map(String.init) ?? raw
    }

    /// GET /ping — the page's latency probe, behind its signal indicator.
    ///
    /// Answered here, on the server's queue, so the round trip it times is the network's: `/state`
    /// waits for the main actor, and a busy board would read as a bad connection. The answer says
    /// how this device reaches the Mac — same machine, LAN, or Tailscale direct or relayed — which
    /// is most of what explains the number.
    private func handlePing(_ conn: NWConnection, _ ip: String, _ query: [String: String],
                            _ scope: WebAudit.Scope) {
        // Named, so a client racing several routes to its Mac can tell it reached that Mac and not
        // whoever has the address now — a LAN IP moves with DHCP (FleetAPI 1).
        var reply = GeoResolver.shared.connection(ip: ip)
        reply["id"] = MachineIdentity.fixed.id
        reply["api"] = FleetAPI.version
        let body = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
        WebAudit.shared.finish(scope, status: "200 OK", bytes: body.count, query: query)
        send(conn, status: "200 OK", type: "application/json", body: body, setCookie: scope.setCookie)
    }

    // MARK: - The doorbell (the iPhone app)

    /// `GET /stream` with `Upgrade: websocket`: hand the connection from HTTP to `StreamHub`.
    /// The request was read by HTTPConnection, which noted how to keep the connection for the next
    /// request; taking that note back is what stops it from reading HTTP off a WebSocket.
    private func handleStream(_ conn: NWConnection, _ head: HTTPRequestHead?, _ scope: WebAudit.Scope) {
        guard let head, let key = head.headers["sec-websocket-key"], WebSocketCodec.isUpgrade(head.headers) else {
            WebAudit.shared.finish(scope, status: "426 Upgrade Required", bytes: 0, query: head?.query ?? [:])
            send(conn, status: "426 Upgrade Required", type: "text/plain", body: Data("WebSocket only".utf8))
            return
        }
        // Cross-site WebSocket hijacking: any website can ask for this upgrade, and without an
        // Origin check it would get the doorbell. A request carrying an Origin must be
        // same-origin with the Host it asked for; one without Origin (the app, curl, the CLI)
        // is allowed. Refused before any handshake bytes go out.
        guard WebSocketCodec.checkOrigin(head.headers["origin"], host: head.headers["host"]) else {
            WebAudit.shared.finish(scope, status: "403 Forbidden", bytes: 0, query: head.query,
                                   facts: ["ws.origin": .string(head.headers["origin"] ?? "")])
            send(conn, status: "403 Forbidden", type: "text/plain",
                 body: Data("cross-origin WebSocket refused".utf8))
            return
        }
        let leftover = HTTPReply.take(conn)?.leftover ?? Data()
        WebAudit.shared.finish(scope, status: "101 Switching Protocols", bytes: 0, query: head.query)
        let machine = WebSnapshot.Machine.current(port: port)
        conn.send(content: WebSocketCodec.handshakeResponse(key: key), completion: .contentProcessed { [weak self] error in
            guard let self else { conn.cancel(); return }
            guard error == nil else { conn.cancel(); return }
            self.queue.async {
                let ws = WebSocketConnection(conn: conn, queue: self.queue)
                self.hub.add(ws, machine: machine)
                ws.start(leftover: leftover)
            }
        })
    }

    /// `GET /term?id=&cols=&rows=&takeover=1` with `Upgrade: websocket` — the card's terminal as a
    /// PTY bridge (TermBridge): binary frames are raw PTY bytes in both directions, text frames are
    /// control JSON (`{"t":"resize","cols":N,"rows":N}` → TIOCSWINSZ). The attach runs
    /// `tmux -L fleetview -u attach -f ignore-size -t fv_<id>` — the phone watches the desktop-sized
    /// screen — unless `takeover=1`, which drops the flag so the phone sets the size. Closing the
    /// socket kills only this attach client, never the tmux session (see TermBridge).
    private func handleTerm(_ conn: NWConnection, _ head: HTTPRequestHead?, _ query: [String: String],
                            _ scope: WebAudit.Scope) {
        func refuse(_ status: String, _ body: Data, facts: [String: AuditValue] = [:]) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query, facts: facts)
            send(conn, status: status, type: "application/json", body: body, setCookie: scope.setCookie)
        }
        guard let head, let key = head.headers["sec-websocket-key"], WebSocketCodec.isUpgrade(head.headers) else {
            refuse("426 Upgrade Required", Data("WebSocket only".utf8)); return
        }
        // Same Origin rule as /stream: a page on any other origin must not be able to drive a
        // terminal through ws://<mac>:8080/term?id=…. No Origin (the app, curl, the CLI) stays allowed.
        guard WebSocketCodec.checkOrigin(head.headers["origin"], host: head.headers["host"]) else {
            refuse("403 Forbidden", Data(#"{"error":"cross-origin WebSocket refused"}"#.utf8),
                   facts: ["ws.origin": .string(head.headers["origin"] ?? "")]); return
        }
        guard let s = query["id"], let id = UUID(uuidString: s) else {
            refuse("400 Bad Request", Data(#"{"error":"bad id"}"#.utf8)); return
        }
        let cols = min(500, max(10, Int(query["cols"] ?? "") ?? 80))
        let rows = min(200, max(4, Int(query["rows"] ?? "") ?? 24))
        let takeover = query["takeover"] == "1"
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                refuse("503 Service Unavailable", Data(#"{"error":"no tmux"}"#.utf8)); return
            }
            // `app.remote.tmuxPath` is the only main-actor read here. Everything after — the
            // has-session probe (a synchronous tmux spawn, one per attach), the handshake, the PTY
            // bridge — runs on the server's queue, so a wedged tmux can never sit on the main
            // thread; the probe itself is capped at tmuxTimeout (RemoteServer.sessionExists).
            let tmuxPath = app.remote.tmuxPath
            self.queue.async { [weak self] in
                guard let self else { conn.cancel(); return }
                guard let tmuxPath else {
                    refuse("503 Service Unavailable", Data(#"{"error":"no tmux"}"#.utf8)); return
                }
                // A dead session would make the attach exit at once; say so before upgrading.
                guard RemoteServer.sessionExists(tmuxPath: tmuxPath, id: id) else {
                    refuse("404 Not Found", Data(#"{"error":"no such session"}"#.utf8),
                           facts: ["term.id": .string(id.uuidString)])
                    return
                }
                let session = RemoteServer.sessionName(for: id)
                let leftover = HTTPReply.take(conn)?.leftover ?? Data()
                WebAudit.shared.finish(scope, status: "101 Switching Protocols", bytes: 0, query: head.query,
                                       facts: ["term.id": .string(id.uuidString),
                                               "term.session": .string(session),
                                               "term.takeover": .bool(takeover)])
                conn.send(content: WebSocketCodec.handshakeResponse(key: key), completion: .contentProcessed { error in
                    guard error == nil else { conn.cancel(); return }
                    self.queue.async {
                        let ws = WebSocketConnection(conn: conn, queue: self.queue)
                        let bridge = TermBridge(tmuxPath: tmuxPath, socket: RemoteServer.socket, session: session,
                                                takeover: takeover,
                                                onOutput: { data in ws.send(binary: data) },
                                                onExit: { _ in ws.close(code: 1000, reason: "tmux exited") })
                        ws.onBinary = { data in bridge.write(data) }
                        ws.onText = { text in
                            guard let c = try? JSONDecoder().decode(TermControl.self, from: Data(text.utf8)),
                                  c.t == .resize, let cols = c.cols, let rows = c.rows else { return }
                            bridge.resize(cols: cols, rows: rows)
                        }
                        ws.onClose = { bridge.close() }
                        if bridge.start(cols: cols, rows: rows) {
                            ws.start(leftover: leftover)
                        } else {
                            ws.close(code: 1011, reason: "could not attach")
                        }
                    }
                })
            }
        }
    }

    // MARK: - Pairing (the iPhone app)

    /// `POST /pair` trades the code the Mac is showing for a device token. Open to any address —
    /// that is the point, the phone is not trusted yet — and safe because the code is one-time,
    /// short-lived and burnt after a few wrong tries (DeviceRegistry).
    ///
    /// `/pair/offer` (put a code on offer, or read the current one) and `/devices` (list, revoke)
    /// are loopback only: with no authentication yet, anyone on the Wi-Fi could otherwise mint a
    /// code for themselves or revoke the owner's phone. `project-manager pair` and the desktop's
    /// pairing dialog are both on this Mac.
    private func handlePairing(_ conn: NWConnection, _ head: HTTPRequestHead?, _ body: Data,
                               _ query: [String: String], _ ip: String, _ scope: WebAudit.Scope) {
        let method = head?.method.uppercased() ?? "GET"
        let path = head?.path ?? ""
        func answer(_ status: String, _ data: Data, facts: [String: AuditValue] = [:]) {
            WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query, facts: facts)
            send(conn, status: status, type: "application/json", body: data, setCookie: scope.setCookie)
        }
        func json(_ status: String, _ object: [String: Any], facts: [String: AuditValue] = [:]) {
            answer(status, (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
                   ?? Data("{}".utf8), facts: facts)
        }
        func encoded<T: Encodable>(_ status: String, _ value: T, facts: [String: AuditValue] = [:]) {
            answer(status, (try? Self.pairingEncoder.encode(value)) ?? Data("{}".utf8), facts: facts)
        }

        if path == "/pair" {
            guard method == "POST" else { json("405 Method Not Allowed", ["error": "POST only"]); return }
            guard let request = try? JSONDecoder().decode(PairRequest.self, from: body) else {
                json("400 Bad Request", ["error": PairError.badRequest.rawValue]); return
            }
            switch devices.pair(code: request.code, name: request.name, model: request.model) {
            case .paired(let token, let device):
                FV.log("devices: paired \(device.name) (\(device.model)) as \(device.id) from \(ip)")
                encoded("200 OK", PairReply(token: token, deviceId: device.id, machine: .current(port: port)),
                        facts: ["device.id": .string(device.id), "device.name": .string(device.name)])
            case .refused(let why, let remaining):
                FV.log("devices: pairing refused (\(why.rawValue)) from \(ip)")
                var reply: [String: Any] = ["error": why.rawValue]
                if let remaining { reply["remaining"] = remaining }
                json("403 Forbidden", reply)
            }
            return
        }

        guard IPScope.classify(ip) == .loopback else {
            json("403 Forbidden", ["error": "only from this Mac"]); return
        }
        switch (method, path) {
        case ("POST", "/pair/offer"):
            json("200 OK", Self.offerJSON(devices.newOffer(), machine: .current(port: port)))
        case ("GET", "/pair/offer"):
            guard let offer = devices.currentOffer else { json("404 Not Found", ["error": "no code on offer"]); return }
            json("200 OK", Self.offerJSON(offer, machine: .current(port: port)))
        case ("POST", "/pair/cancel"):
            devices.cancelOffer()
            json("200 OK", ["ok": true])
        case ("GET", "/devices"):
            encoded("200 OK", devices.devices.map(\.info))
        case ("POST", "/devices/revoke"):
            guard let id = query["id"], !id.isEmpty else { json("400 Bad Request", ["error": "id"]); return }
            let done = devices.revoke(id: id)
            if done { FV.log("devices: revoked \(id)") }
            json(done ? "200 OK" : "404 Not Found", done ? ["ok": true] : ["error": "no such device, or already revoked"],
                 facts: ["device.id": .string(id)])
        default:
            json("404 Not Found", ["error": "not found"])
        }
    }

    /// Dates as epoch seconds, like every other time this server sends.
    private static let pairingEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()

    /// What a pairing screen needs: the code to show, and the link the QR carries.
    static func offerJSON(_ offer: DeviceRegistry.Offer, machine: WebSnapshot.Machine) -> [String: Any] {
        ["code": offer.code,
         "display": PairingCode.display(offer.code),
         "expires": Int(offer.expires.timeIntervalSince1970),
         "link": pairingLink(offer, machine: machine).url.absoluteString]
    }

    static func pairingLink(_ offer: DeviceRegistry.Offer, machine m: WebSnapshot.Machine) -> PairingLink {
        PairingLink(machineId: m.id, name: m.name, host: m.host, lan: m.lan, tailscale: m.tailscale,
                    port: m.port, code: offer.code)
    }

    /// GET /ask?id=&q= — a "BTW" side query: ask the agent using its context without touching the live
    /// session. The spec lookup is quick (main actor); the agent subprocess (~10-30s) runs on a global
    /// queue so it never blocks the UI or other requests.
    private func handleAsk(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ type: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: type, body: body, setCookie: scope.setCookie)
        }
        guard let s = query["id"], let id = UUID(uuidString: s), let q = query["q"], !q.isEmpty else {
            answer("400 Bad Request", "text/plain", Data("bad request".utf8)); return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            let spec = MainActor.assumeIsolated { app.askSpec(id) }
            guard let spec else {
                answer("409 Conflict", "text/plain", Data("no agent session for this terminal yet".utf8))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let reply = RemoteServer.ask(spec, question: q)
                answer("200 OK", "text/plain; charset=utf-8", Data(reply.utf8))
            }
        }
    }

    /// GET /conversation?id=&limit= — a terminal's transcript as chat, which renders with native
    /// scrolling: how you read history on a phone, where the terminal mirror cannot scroll a TUI.
    /// The main actor only says which transcript and screen; reading them happens here.
    /// `&full=1` is the whole file, every message — what sharing the whole conversation sends.
    /// `&before=<at>` is the page of messages before that position (ConversationPages), what the
    /// chat loads when it is scrolled up to its oldest message.
    /// `&prompts=1` is every prompt of the conversation with its position — the chat's prompt wheel.
    /// `?arch=<id>` in place of `id` reads a removed card's conversation, from the project's drawer
    /// of them (`/archive`): read only, so there is no screen to look at.
    private func handleConversation(_ conn: NWConnection, _ query: [String: String],
                                    _ request: HTTPRequestHead?, _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ body: Data, tag: String? = nil) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: "application/json", body: body, setCookie: scope.setCookie,
                 headers: tag.map { [("ETag", $0)] } ?? [])
        }
        let archived = query["arch"].flatMap(UUID.init(uuidString:))
        guard let id = archived ?? query["id"].flatMap(UUID.init(uuidString:)) else {
            answer("400 Bad Request", Data(#"{"error":"bad id"}"#.utf8)); return
        }
        let limit = min(400, Int(query["limit"] ?? "") ?? 120)
        let before = query["before"].flatMap(Double.init)
        let after = query["after"].flatMap(Double.init).map { (at: $0, session: query["sess"] ?? "") }
        // With `wait=` and the tag of what the page has, the answer waits until it would differ
        // (LongPoll) — what the page's chat now does instead of asking every 3 s. Each look takes the
        // spec again: the card's status is part of the answer.
        let held = HTTPReply.etags(request?.headers["if-none-match"])
        let wait = held.isEmpty ? 0 : (Double(query["wait"] ?? "") ?? 0)
        func look(_ give: @escaping ((ConversationSpec?, Data, String)) -> Void) {
            DispatchQueue.main.async { [weak self] in
                guard let app = self?.app else { give((nil, Data(), "")); return }
                let spec = MainActor.assumeIsolated {
                    archived == nil ? app.conversationSpec(id) : app.archivedConversationSpec(id)
                }
                guard let spec else { give((nil, Data(), "")); return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let body = spec.respond(limit: limit, whole: query["full"] == "1", before: before,
                                            prompts: query["prompts"] == "1", after: after,
                                            slim: query["slim"] == "1")
                    give((spec, body, HTTPReply.etag(body)))
                }
            }
        }
        LongPoll.run(wait: wait, queue: queue, check: { give in
            look { r in give(r, r.0 == nil || !held.contains(r.2)) }
        }, answer: { r in
            guard r.0 != nil else {
                answer("404 Not Found", Data(#"{"error":"no such removed card"}"#.utf8)); return
            }
            answer("200 OK", r.1, tag: r.2)
        })
    }

    /// GET /state — the board. With `wait=` and the tag of the board the page has, the answer waits
    /// until the board differs (LongPoll); the tag leaves the running clocks out (AppState.webState).
    private func handleState(_ conn: NWConnection, _ query: [String: String], _ request: HTTPRequestHead?,
                             _ scope: WebAudit.Scope) {
        let held = HTTPReply.etags(request?.headers["if-none-match"])
        let wait = held.isEmpty ? 0 : (Double(query["wait"] ?? "") ?? 0)
        LongPoll.run(wait: wait, queue: queue, check: { give in
            Task { @MainActor [weak self] in
                guard let app = self?.app else { give(nil, true); return }
                _ = await app.remote.pollSessions()
                let r = AuditContext.with(scope.actor, trace: scope.trace) { app.webState() }
                give(r, !held.contains(r.etag))
            }
        }, answer: { [weak self] (r: (body: Data, etag: String)?) in
            guard let self, let r else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            WebAudit.shared.finish(scope, status: "200 OK", bytes: r.body.count, query: query)
            self.send(conn, status: "200 OK", type: "application/json", body: r.body,
                      setCookie: scope.setCookie, headers: [("ETag", r.etag)], cache: "no-cache")
        })
    }

    /// GET /conversation/image?id=|arch=&at=&n= — an image in a transcript (see ConvImage), decoded.
    /// A line never changes once written, so the answer can be kept: the chat redraws every few
    /// seconds, and each redraw would otherwise fetch every picture on screen again.
    private func handleConversationImage(_ conn: NWConnection, _ query: [String: String],
                                         _ scope: WebAudit.Scope) {
        func fail(_ status: String) {
            WebAudit.shared.finish(scope, status: status, bytes: 0, query: query)
            send(conn, status: status, type: "text/plain", body: Data(), setCookie: scope.setCookie)
        }
        let archived = query["arch"].flatMap(UUID.init(uuidString:))
        guard let id = archived ?? query["id"].flatMap(UUID.init(uuidString:)),
              let at = query["at"].flatMap(Double.init).map({ Int($0) }),
              let n = query["n"].flatMap(Int.init) else { fail("400 Bad Request"); return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else { fail("503 Service Unavailable"); return }
            let path = MainActor.assumeIsolated {
                (archived == nil ? app.conversationSpec(id) : app.archivedConversationSpec(id))?.path
            }
            guard let path else { fail("404 Not Found"); return }
            DispatchQueue.global(qos: .userInitiated).async {
                guard let img = ConversationPages.image(path: path, at: at, n: n) else { fail("404 Not Found"); return }
                WebAudit.shared.finish(scope, status: "200 OK", bytes: img.data.count, query: query)
                self.send(conn, status: "200 OK", type: img.mime, body: img.data, setCookie: scope.setCookie,
                          cache: "private, max-age=604800, immutable")
            }
        }
    }

    /// `/fleet-triggers…` (see AppState.fleetTriggerResponse). Its own route only because `add`
    /// carries a JSON body and the generic path does not pass one on; the work is on the main actor.
    private func handleFleetTriggers(_ conn: NWConnection, _ head: HTTPRequestHead?, _ body: Data,
                                     _ query: [String: String], _ scope: WebAudit.Scope) {
        let path = head?.path ?? "/fleet-triggers"
        let method = head?.method.uppercased() ?? "GET"
        let caller = head?.headers["x-fv-caller"]
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            let (status, data) = MainActor.assumeIsolated {
                AuditContext.with(scope.actor, trace: scope.trace) {
                    app.fleetTriggerResponse(path: path, method: method, query: query, body: body, caller: caller)
                }
            }
            WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query)
            self.queue.async {
                self.send(conn, status: status, type: "application/json", body: data, setCookie: scope.setCookie)
            }
        }
    }

    /// POST /share?title= — the body is a finished conversation page (the web chat builds it); it
    /// goes to the share service in `~/.fleetview/share.json` and the public link comes back.
    /// POST /share?del=<id> takes one down. Off the main actor: it is a network round trip.
    private func handleShare(_ conn: NWConnection, _ head: HTTPRequestHead?, _ body: Data,
                             _ query: [String: String], _ scope: WebAudit.Scope) {
        @Sendable func answer(_ status: String, _ payload: [String: Any],
                              facts: [String: AuditValue] = [:]) {
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query, facts: facts)
            send(conn, status: status, type: "application/json", body: data, setCookie: scope.setCookie)
        }
        guard head?.method.uppercased() == "POST" else {
            answer("405 Method Not Allowed", ["error": "POST only"]); return
        }
        if let id = query["del"], !id.isEmpty {
            ShareService.withdraw(id: id) { result in
                switch result {
                case .success: answer("200 OK", ["ok": true], facts: ["share.id": .string(id)])
                case .failure(let f): answer("502 Bad Gateway", ["error": f.message],
                                             facts: ["share.id": .string(id)])
                }
            }
            return
        }
        guard !body.isEmpty, String(data: body, encoding: .utf8) != nil else {
            answer("400 Bad Request", ["error": "the body has to be the page, as UTF-8"]); return
        }
        let title = query["title"] ?? ""
        // What went out, and where it can be read: the record of what this LAN made public.
        let facts: [String: AuditValue] = ["share.title": .string(title), "file.bytes": .int(body.count),
                                           "file.sha256": .string(AuditDigest.sha256(data: body))]
        ShareService.publish(html: body, title: title) { result in
            switch result {
            case .success(let p):
                answer("200 OK", ["id": p.id, "url": p.url],
                       facts: facts.merging(["share.id": .string(p.id), "share.url": .string(p.url)]) { $1 })
            case .failure(let f):
                let status = f.isNotConfigured ? "503 Service Unavailable" : "502 Bad Gateway"
                answer(status, ["error": f.message, "unconfigured": f.isNotConfigured], facts: facts)
            }
        }
    }

    /// GET /commits?id= — one card's commits, in every repository, and the files it wrote that are
    /// still uncommitted (AppState.gitReport). The ledger catches up first, so a commit from a few
    /// minutes ago is in it; one answered in the last half minute is not matched yet.
    private func handleCommits(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: "application/json", body: body, setCookie: scope.setCookie)
        }
        guard let s = query["id"], let id = UUID(uuidString: s) else {
            answer("400 Bad Request", Data(#"{"error":"bad id"}"#.utf8)); return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            let (book, card) = MainActor.assumeIsolated { () -> (AppState.CardBook, (String, String)?) in
                let t = app.terminals.first { $0.id == id }
                return (app.cardBook(), t.map { t in (t.name, app.projects.first { $0.id == t.projectId }?.name ?? "") })
            }
            guard let card else { answer("404 Not Found", Data(#"{"error":"no such terminal"}"#.utf8)); return }
            MainActor.assumeIsolated {
                app.refreshCommitLedger {
                    DispatchQueue.global(qos: .userInitiated).async {
                        answer("200 OK", AppState.gitReport(card: id, name: card.0, project: card.1, book))
                    }
                }
            }
        }
    }

    /// GET /writers?path= — which card wrote a file, or each uncommitted file under a folder
    /// (AppState.writersReport). An absolute path on this machine.
    private func handleWriters(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: "application/json", body: body, setCookie: scope.setCookie)
        }
        guard let path = query["path"], path.hasPrefix("/") else {
            answer("400 Bad Request", Data(#"{"error":"give an absolute path"}"#.utf8)); return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            MainActor.assumeIsolated {
                let book = app.cardBook()
                app.refreshCommitLedger {
                    DispatchQueue.global(qos: .userInitiated).async { answer("200 OK", AppState.writersReport(path: path, book)) }
                }
            }
        }
    }

    /// GET /repo?path=&limit=&sha= — a repository's newest commits (or one) with the card that made
    /// each, and its uncommitted files with the card that wrote each (AppState.repoReport).
    private func handleRepo(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: "application/json", body: body, setCookie: scope.setCookie)
        }
        guard let path = query["path"], path.hasPrefix("/") else {
            answer("400 Bad Request", Data(#"{"error":"give an absolute path"}"#.utf8)); return
        }
        let limit = min(500, max(1, Int(query["limit"] ?? "") ?? 30))
        let sha = query["sha"].flatMap { $0.isEmpty ? nil : $0 }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            MainActor.assumeIsolated {
                let book = app.cardBook()
                app.refreshCommitLedger {
                    DispatchQueue.global(qos: .userInitiated).async {
                        answer("200 OK", AppState.repoReport(path: path, limit: limit, sha: sha, book))
                    }
                }
            }
        }
    }

    /// GET /triggers?id= — what will make a terminal's agent act on its own (see AgentTrigger),
    /// with what its transcript adds: whole prompts, fire counts, which one-shots are /loop wakeups.
    private func handleTriggers(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: "application/json", body: body, setCookie: scope.setCookie)
        }
        guard let s = query["id"], let id = UUID(uuidString: s) else {
            answer("400 Bad Request", Data(#"{"error":"bad id"}"#.utf8)); return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            guard let spec = MainActor.assumeIsolated({ app.triggersSpec(id) }) else {
                answer("404 Not Found", Data(#"{"error":"no such terminal"}"#.utf8)); return
            }
            DispatchQueue.global(qos: .userInitiated).async { answer("200 OK", spec.respond()) }
        }
    }

    /// GET /capture?id=&lines= — a terminal's screen and recent scrollback as text, for
    /// `project-manager show`, its submit check and its error scan.
    private func handleCapture(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ type: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            send(conn, status: status, type: type, body: body, setCookie: scope.setCookie)
        }
        guard let s = query["id"], let id = UUID(uuidString: s) else {
            answer("400 Bad Request", "text/plain", Data("bad id".utf8)); return
        }
        let lines = Int(query["lines"] ?? "") ?? 200
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            let (tmux, session) = MainActor.assumeIsolated {
                (app.remote.tmuxPath, RemoteServer.sessionName(for: id))
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let text = tmux.flatMap { RemoteServer.capturePane($0, session: session, lines: lines) } ?? ""
                answer("200 OK", "text/plain; charset=utf-8", Data(text.utf8))
            }
        }
    }

    /// GET /pm?argv=<JSON array>&color=0|1&origin=<caller's URL for this instance> — run one of
    /// project-manager's file-reading commands here and answer `{"code","stdout","stderr"}`. See
    /// PMRunner for why the script runs rather than a Swift copy of it.
    private func handlePM(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        let port = self.port
        let argv = (query["argv"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
                    as? [String]) ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (status, result) = PMRunner.run(argv: argv, port: port, color: query["color"] == "1",
                                                origin: query["origin"],
                                                caller: scope.actor.extra["caller.terminal.id"]?.displayString,
                                                callerHost: scope.actor.extra["caller.host"]?.displayString)
            let body = (try? JSONEncoder().encode(result)) ?? Data(#"{"code":1}"#.utf8)
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query,
                                   facts: WebAudit.shared.pmFacts(argv: argv).merging([
                                       "pm.exit_code": .int(Int(result.code)),
                                       "pm.stdout_bytes": .int(result.stdout.utf8.count),
                                       "pm.stderr_bytes": .int(result.stderr.utf8.count),
                                   ]) { own, _ in own })
            self?.send(conn, status: status, type: "application/json", body: body,
                       setCookie: scope.setCookie)
        }
    }

    /// GET /rewind?id=&text=&nth= — take the card's conversation back to before the `nth`-latest
    /// prompt (1 = the latest) whose text is `text`, through the agent's own Esc Esc (Rewind).
    /// `{"ok":true}`, or `{"ok":false,"error":"busy"|"notIdle"|"draft"|"noComposer"|"noMenu"|
    /// "notFound"|"unconfirmed"|"noRestore"|"noTerminal"}`. Answered when the agent has finished
    /// rewinding — a few seconds, walking its list a row at a time.
    private func handleRewind(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        @Sendable func answer(_ outcome: Rewind.Outcome) {
            let body: Data
            switch outcome {
            case .done: body = Data(#"{"ok":true}"#.utf8)
            case .failed(let why): body = Data(#"{"ok":false,"error":"\#(why)"}"#.utf8)
            }
            let facts: [String: AuditValue] = ["rewind.outcome": .string({
                if case .failed(let why) = outcome { return why } else { return "done" }
            }())]
            WebAudit.shared.finish(scope, status: "200 OK", bytes: body.count, query: query, facts: facts)
            Self.write(conn, status: "200 OK", type: "application/json", body: body, setCookie: scope.setCookie)
        }
        guard let s = query["id"], let id = UUID(uuidString: s),
              let text = query["text"], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            WebAudit.shared.finish(scope, status: "400 Bad Request", bytes: 0, query: query)
            send(conn, status: "400 Bad Request", type: "application/json", body: Data(#"{"error":"bad request"}"#.utf8))
            return
        }
        let nth = max(1, Int(query["nth"] ?? "") ?? 1)
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data()); return
            }
            MainActor.assumeIsolated {
                AuditContext.with(scope.actor, trace: scope.trace) {
                    app.webRewind(id, prompt: text, nth: nth, done: answer)
                }
            }
        }
    }

    /// GET /type?…&wait=1 — the same typing as plain `/type`, answered only once the submit has been
    /// checked: `{"ok":true,"submit":"submitted"|"stuck"|"sent"|"typed"|"superseded"}`.
    ///
    /// Plain `/type` answers before tmux has even run, so "ok" there only ever meant "queued" — and
    /// a prompt left sitting in Codex's composer looked exactly like one that ran. A caller that
    /// reports back (`project-manager send`, the web's Send) needs the difference. The wait is
    /// spent on the terminal's write queue, never on the main actor. An older FleetView ignores
    /// `wait` and answers `{"ok":true}` at once, so callers treat a missing `submit` as "unknown".
    private func handleTypeAndWait(_ conn: NWConnection, _ query: [String: String],
                                   _ scope: WebAudit.Scope) {
        @Sendable func answer(_ status: String, _ body: Data) {
            WebAudit.shared.finish(scope, status: status, bytes: body.count, query: query)
            Self.write(conn, status: status, type: "application/json", body: body,
                       setCookie: scope.setCookie)
        }
        guard let s = query["id"], let id = UUID(uuidString: s) else {
            answer("400 Bad Request", Data(#"{"error":"bad id"}"#.utf8)); return
        }
        // A retry of a send already typed is answered with the first one's outcome, not typed again.
        let key = query["nonce"].flatMap { $0.isEmpty ? nil : s + "/" + $0 }
        if let key, !Self.claimSend(key, answer: { outcome in
            answer("200 OK", Self.typeReply(TypeReply(ok: true, submit: TypeOutcome(rawValue: outcome), repeat: true)))
        }) { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                if let key { Self.settleSend(key, "unknown") }
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data())
                return
            }
            MainActor.assumeIsolated {
                AuditContext.with(scope.actor, trace: scope.trace) {
                    app.webType(id, text: query["text"] ?? "", enter: query["enter"] == "1") { outcome in
                        if let key { Self.settleSend(key, outcome.rawValue) }
                        answer("200 OK", Self.typeReply(TypeReply(ok: true, submit: outcome)))
                    }
                }
            }
        }
    }

    /// The `/type` answer, encoded with the shared wire type. Sorted keys, as every JSON this server
    /// sends: the plain answer is byte-for-byte `{"ok":true,"submit":"…"}` as it has always been.
    private static func typeReply(_ reply: TypeReply) -> Data {
        (try? wireEncoder.encode(reply)) ?? Data(#"{"ok":false}"#.utf8)
    }

    private static let wireEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    /// Sends by nonce (`/type?…&nonce=`): the outcome once known, and who is waiting for it until then.
    ///
    /// The web's Send retries when a request fails, and a request can fail after the Mac has done
    /// the work — the answer lost on the way back, a phone that slept mid-request. Typed again, the
    /// prompt would reach the agent twice. So the page sends one nonce per message, and a repeat of
    /// one already seen waits for, or is handed, the first outcome. Kept ten minutes: a retry comes
    /// within seconds, but a phone can sleep through its last one.
    private static var sends: [String: (outcome: String?, waiting: [@Sendable (String) -> Void], at: Date)] = [:]
    private static let sendsLock = NSLock()

    /// True when this is the first sight of `key` — go ahead and type. False when it is a repeat:
    /// `answer` has been, or will be, called with the first try's outcome.
    private static func claimSend(_ key: String, answer: @escaping @Sendable (String) -> Void) -> Bool {
        sendsLock.lock()
        let now = Date()
        sends = sends.filter { now.timeIntervalSince($0.value.at) < 600 }
        if let seen = sends[key] {
            if let outcome = seen.outcome {
                sendsLock.unlock()
                answer(outcome)
            } else {
                sends[key]?.waiting.append(answer)
                sendsLock.unlock()
            }
            return false
        }
        sends[key] = (nil, [], now)
        sendsLock.unlock()
        return true
    }

    private static func settleSend(_ key: String, _ outcome: String) {
        sendsLock.lock()
        let waiting = sends[key]?.waiting ?? []
        sends[key]?.outcome = outcome
        sends[key]?.waiting = []
        sendsLock.unlock()
        for w in waiting { w(outcome) }
    }

    /// POST /upload — the raw bytes of one image, answered with the absolute path it was written to.
    ///
    /// The point is to get a picture from a phone into a prompt: the file lands on this Mac and only
    /// its path is typed into the composer, so the agent opens it exactly as it would one you had
    /// dropped into a desktop terminal.
    ///
    /// The name is always generated here and never taken from the client. That is what the caller
    /// asked for, and it also means a request cannot choose where it writes: no path separators, no
    /// traversal, no collision with an existing upload. The type is decided by sniffing the bytes
    /// rather than believing Content-Type, so a mislabelled photo still gets the right extension and
    /// anything that isn't an image is refused outright.
    private func handleUpload(_ conn: NWConnection, _ head: HTTPRequestHead?, _ body: Data,
                              _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ type: String, _ data: Data, facts: [String: AuditValue] = [:]) {
            WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query, facts: facts)
            send(conn, status: status, type: type, body: data, setCookie: scope.setCookie)
        }
        guard head?.method.uppercased() == "POST" else {
            answer("405 Method Not Allowed", "text/plain", Data("POST only".utf8)); return
        }
        guard !body.isEmpty else {
            answer("400 Bad Request", "application/json", Data(#"{"error":"empty body"}"#.utf8)); return
        }
        // Any file, not just an image: a log, a CSV, a PDF are all things you might want to hand an
        // agent from a phone. The extension is what an agent keys off, so it is worth getting right —
        // sniffed when the bytes say what they are, otherwise taken from the client's filename and
        // scrubbed to a bare token. The basename is still always ours.
        let ext = Self.imageExtension(body) ?? Self.safeExtension(query["name"]) ?? "bin"
        let url = FV.uploadsDir.appendingPathComponent("\(UUID().uuidString.lowercased()).\(ext)")
        do {
            try FileManager.default.createDirectory(at: FV.uploadsDir, withIntermediateDirectories: true)
            try body.write(to: url, options: .atomic)
        } catch {
            FV.log("upload failed: \(error.localizedDescription)")
            answer("500 Internal Server Error", "application/json",
                   Data(#"{"error":"could not save"}"#.utf8)); return
        }
        FV.log("upload: \(body.count) bytes → \(url.lastPathComponent)")
        let payload = ["path": url.path, "name": url.lastPathComponent, "bytes": "\(body.count)"]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        // The client's own filename is kept for the record only; the file on disk is named by us.
        answer("200 OK", "application/json", data,
               facts: AuditValue.compact(["file.name": query["name"].map { .string($0) },
                                          "file.path": .string(url.path),
                                          "file.bytes": .int(body.count),
                                          "file.sha256": .string(AuditDigest.sha256(data: body))]))
    }

    // MARK: - Outbox (agent → phone)

    /// GET /files — what agents have handed over, newest first.
    ///
    /// The push side is deliberately not an endpoint: `fleetview-send` runs on this Mac and writes
    /// straight into the outbox, so handing over a file needs no server, no request size limit, and
    /// works while the dashboard has never been opened. This only reads what is there.
    private func handleFileList(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        var out: [[String: Any]] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: FV.outboxDir.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            let url = FV.outboxDir.appendingPathComponent(name)
            guard let d = try? Data(contentsOf: url),
                  let meta = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let id = meta["id"] as? String, let ext = meta["ext"] as? String else { continue }
            // Drop an entry whose blob has been removed by hand rather than serving a broken row.
            guard FileManager.default.fileExists(
                atPath: FV.outboxDir.appendingPathComponent("\(id).\(ext)").path) else { continue }
            // `from` stays a terminal id. Naming it is the page's job — it already polls /state for
            // every terminal, and this handler runs on the server's queue, not the main actor.
            out.append(meta)
        }
        out.sort { ($0["ts"] as? String ?? "") > ($1["ts"] as? String ?? "") }
        // Sorted keys, or the same list comes out in another order and its tag never matches. The
        // meta is passed through raw, not re-encoded as `OutboxFile` (FleetViewClient): the rows
        // are written by `fleetview-send`, a Python script outside this repo, so an entry with an
        // extra key must still reach the phone byte-identically — the ETag above is over these
        // bytes. `OutboxFile` is the shape the app decodes them with (unknown keys ignored).
        let data = (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])) ?? Data("[]".utf8)
        WebAudit.shared.finish(scope, status: "200 OK", bytes: data.count, query: query)
        // Asked every 4 s and almost never different: the browser keeps it and gets a 304.
        send(conn, status: "200 OK", type: "application/json", body: data, setCookie: scope.setCookie,
             headers: [("ETag", HTTPReply.etag(data))], cache: "no-cache")
    }

    /// GET /file?id=<uuid> — the bytes of one offered file.
    private func handleFileGet(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        func answer(_ status: String, _ type: String, _ data: Data, disposition: String? = nil,
                    facts: [String: AuditValue] = [:]) {
            WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query, facts: facts)
            send(conn, status: status, type: type, body: data, setCookie: scope.setCookie,
                 disposition: disposition)
        }
        // A UUID and nothing else: the id indexes into a directory, so it must not be able to be a
        // path. Rebuilding it from the parsed value drops anything that isn't one.
        guard let raw = query["id"], let uuid = UUID(uuidString: raw) else {
            answer("400 Bad Request", "text/plain", Data("bad id".utf8)); return
        }
        let id = uuid.uuidString.lowercased()
        guard let d = try? Data(contentsOf: FV.outboxDir.appendingPathComponent("\(id).json")),
              let meta = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let ext = meta["ext"] as? String,
              let body = try? Data(contentsOf: FV.outboxDir.appendingPathComponent("\(id).\(ext)"))
        else {
            answer("404 Not Found", "text/plain", Data("no such file".utf8)); return
        }
        let name = (meta["name"] as? String) ?? "\(id).\(ext)"
        let type = Self.mimeType(forExtension: ext)
        // Known types open in the browser (the point is usually to LOOK at it on the phone);
        // anything else downloads, under the name the agent gave it.
        let inline = type != nil && query["dl"] != "1"
        answer("200 OK", type ?? "application/octet-stream", body,
               disposition: "\(inline ? "inline" : "attachment"); filename=\"\(Self.headerSafe(name))\"",
               facts: AuditValue.compact(["file.id": .string(id),
                                          "file.name": .string(name),
                                          "file.bytes": .int(body.count),
                                          "file.from": (meta["from"] as? String).map { .string($0) },
                                          "download": .bool(!inline)]))
    }

    // MARK: - Project file browser

    /// The project directories a browse request may look inside. Read where app state lives and
    /// handed back on the server's own queue: everything that follows is file I/O, and the main
    /// actor is busy drawing the desktop window.
    private func projectRoots(_ conn: NWConnection, _ work: @escaping ([String]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else {
                self?.send(conn, status: "503 Service Unavailable", type: "text/plain", body: Data())
                return
            }
            let roots = MainActor.assumeIsolated { app.projects.map(\.path) }
            self.queue.async { work(roots) }
        }
    }

    /// Resolve a requested path and confine it to one of the project directories, returning it with
    /// the root it belongs to — which is where "go up" has to stop.
    ///
    /// The page only ever asks for paths it was given by `/state`, but a query parameter is the
    /// client's to write, so the check is made here rather than assumed. Symlinks are resolved on
    /// both sides first: a link inside a project is otherwise a door straight out of it, and a plain
    /// prefix test walks through it without noticing.
    static func confine(_ raw: String, roots: [String]) -> (url: URL, root: URL)? {
        guard !raw.isEmpty else { return nil }
        let target = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            .standardizedFileURL.resolvingSymlinksInPath()
        for root in roots where !root.isEmpty {
            let base = URL(fileURLWithPath: (root as NSString).expandingTildeInPath)
                .standardizedFileURL.resolvingSymlinksInPath()
            if target.path == base.path || target.path.hasPrefix(base.path + "/") { return (target, base) }
        }
        return nil
    }

    /// GET /browse?path=<dir> — one directory listing, so a project can be walked from the phone.
    private func handleBrowse(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        projectRoots(conn) { [weak self] roots in
            guard let self else { return }
            func answer(_ status: String, _ data: Data, facts: [String: AuditValue] = [:]) {
                WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query,
                                       facts: facts)
                self.send(conn, status: status, type: "application/json", body: data,
                          setCookie: scope.setCookie)
            }
            guard let raw = query["path"], let target = Self.confine(raw, roots: roots) else {
                answer("403 Forbidden", Data(#"{"error":"that path is not inside a project"}"#.utf8)); return
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: target.url.path, isDirectory: &isDir),
                  isDir.boolValue else {
                answer("404 Not Found", Data(#"{"error":"no such directory"}"#.utf8)); return
            }
            let listed = Self.listing(target.url, root: target.root)
            answer("200 OK", listed.data,
                   facts: ["dir.root": .string(target.root.path),
                           "dir.entries": .int(listed.entries),
                           "dir.truncated": .bool(listed.truncated)])
        }
    }

    /// One directory as JSON: directories first, then files, each with what the row shows. Encoded
    /// with the shared wire type (`BrowseListing`, FleetViewClient).
    ///
    /// Capped, because a project contains `node_modules` and a phone does not want ninety thousand
    /// rows — and the cap is reported rather than silently applied, so a short list can be trusted
    /// to be the whole list. The names are sorted before the cap so which 3000 you get is stable.
    static func listing(_ dir: URL, root: URL) -> (data: Data, entries: Int, truncated: Bool) {
        struct Row { let name: String; let dir: Bool; let size: Int; let mtime: Int }
        let all = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let capped = all.prefix(3000)
        var rows: [Row] = []
        for name in capped {
            let u = dir.appendingPathComponent(name)
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey,
                                                    .contentModificationDateKey])
            rows.append(Row(name: name, dir: v?.isDirectory ?? false, size: v?.fileSize ?? 0,
                            mtime: Int(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)))
        }
        // Two passes rather than one sort: Swift's sort is not stable, and a `dir` comparison alone
        // would shuffle the name order inside each half.
        let ordered = rows.filter(\.dir) + rows.filter { !$0.dir }
        let payload = BrowseListing(
            path: dir.path, root: root.path,
            parent: dir.path == root.path ? "" : dir.deletingLastPathComponent().path,
            truncated: all.count > capped.count,
            entries: ordered.map { BrowseEntry(name: $0.name, dir: $0.dir, size: $0.size, mtime: $0.mtime) })
        return (FleetWire.encode(payload), all.count, all.count > capped.count)
    }

    /// GET /read?path=<file> — the bytes of one file inside a project.
    ///
    /// Source is what this is for, so anything without a binary type of its own comes back as UTF-8
    /// text. Images and PDFs keep their own type and the page just shows them; a file that turns out
    /// to be binary is refused with its size, and `?dl=1` fetches it as a download instead.
    private func handleRead(_ conn: NWConnection, _ query: [String: String], _ scope: WebAudit.Scope) {
        projectRoots(conn) { [weak self] roots in
            guard let self else { return }
            func answer(_ status: String, _ type: String, _ data: Data, disposition: String? = nil,
                        headers: [(String, String)] = []) {
                WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query)
                self.send(conn, status: status, type: type, body: data, setCookie: scope.setCookie,
                          disposition: disposition, headers: headers)
            }
            guard let raw = query["path"], let target = Self.confine(raw, roots: roots) else {
                answer("403 Forbidden", "text/plain; charset=utf-8",
                       Data("that path is not inside a project".utf8)); return
            }
            let url = target.url
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                answer("404 Not Found", "text/plain; charset=utf-8", Data("no such file".utf8)); return
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
            let type = Self.mimeType(forExtension: url.pathExtension)
            let binary = type != nil && !(type!.hasPrefix("text/") || type! == "application/json")

            if binary || query["dl"] == "1" {
                guard size <= Self.maxBody else {
                    answer("413 Payload Too Large", "text/plain; charset=utf-8",
                           Data("\(size / 1_048_576) MB is too large to send".utf8)); return
                }
                guard let body = try? Data(contentsOf: url) else {
                    answer("500 Internal Server Error", "text/plain; charset=utf-8",
                           Data("could not read it".utf8)); return
                }
                let inline = query["dl"] != "1" && type != nil
                answer("200 OK", type ?? "application/octet-stream", body,
                       disposition: "\(inline ? "inline" : "attachment")"
                                  + "; filename=\"\(Self.headerSafe(url.lastPathComponent))\"")
                return
            }

            // A prefix, not the file: a 200 MB log opened by accident should cost one read of half a
            // megabyte, not the whole thing in memory on its way to a phone.
            let limit = 512 * 1024
            let head = Self.head(url, limit: limit)
            // A NUL in the first few KB is what tells a `.dat` or an extensionless binary apart from
            // source — serving it as text paints a screenful of replacement characters instead.
            if head.prefix(4096).contains(0) {
                answer("415 Unsupported Media Type", "text/plain; charset=utf-8",
                       Data("binary file (\(size) bytes) — download it to open".utf8)); return
            }
            var text = String(decoding: head, as: UTF8.self)
            if size > limit {
                text += "\n\n… truncated at \(limit / 1024) KB of \(size / 1024) KB"
                     + " — open it on the Mac for the rest\n"
            }
            // What the web editor needs to save this text back (see handleSave): which version of the
            // file it is, and whether it can be edited at all. Only a whole file can — a truncated one
            // saved back would cut it off at 512 KB — and only valid UTF-8, or the replacement
            // characters the decoding above put in would be written over the real bytes.
            var headers: [(String, String)] = []
            if Self.editable.contains(url.pathExtension.lowercased()) {
                let why = size > limit ? "large"
                    : String(data: head, encoding: .utf8) == nil ? "encoding"
                    : !FileManager.default.isWritableFile(atPath: url.path) ? "readonly" : nil
                headers.append(("X-FV-Editable", why ?? "1"))
                if why == nil { headers.append(("X-FV-Version", AuditDigest.sha256(data: head))) }
            }
            answer("200 OK", "text/plain; charset=utf-8", Data(text.utf8), headers: headers)
        }
    }

    /// What the web editor may write: notes, plans and docs. Not source — an edit to a script from a
    /// phone is one an agent should be making, with a diff and a test run behind it.
    static let editable: Set<String> = ["md", "markdown"]

    /// POST /save?path=<file>&base=<version> — a markdown file written back from the web editor.
    ///
    /// Only a file that already exists, inside a project, with an `editable` extension: this is for
    /// editing what agents and you keep in a project, not a way to put new files on the Mac (that is
    /// /upload, into a folder of its own). `base` is the version /read handed out with the text. If
    /// the file has changed since — an agent wrote to it while you were typing — the save is refused
    /// with 409 and the current version, and the page asks before `force=1` overwrites. Last writer
    /// wins silently would throw away whichever edit landed first without either side knowing.
    private func handleSave(_ conn: NWConnection, _ head: HTTPRequestHead?, _ body: Data,
                            _ query: [String: String], _ scope: WebAudit.Scope) {
        projectRoots(conn) { [weak self] roots in
            guard let self else { return }
            // Typed wire replies (`SaveReply`/`ErrorReply`, FleetViewClient) so the phone and the
            // page decode the same shape.
            func answer(_ status: String, _ payload: some Encodable, facts: [String: AuditValue] = [:]) {
                let data = FleetWire.encode(payload)
                WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query,
                                       facts: facts)
                self.send(conn, status: status, type: "application/json", body: data,
                          setCookie: scope.setCookie)
            }
            guard head?.method.uppercased() == "POST" else {
                answer("405 Method Not Allowed", ErrorReply(error: "POST only")); return
            }
            guard let raw = query["path"], let target = Self.confine(raw, roots: roots) else {
                answer("403 Forbidden", ErrorReply(error: "that path is not inside a project")); return
            }
            let url = target.url
            guard Self.editable.contains(url.pathExtension.lowercased()) else {
                answer("403 Forbidden", ErrorReply(error: "only markdown files can be edited here")); return
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
                  let current = try? Data(contentsOf: url) else {
                answer("404 Not Found", ErrorReply(error: "no such file")); return
            }
            guard String(data: body, encoding: .utf8) != nil else {
                answer("400 Bad Request", ErrorReply(error: "not UTF-8 text")); return
            }
            let was = AuditDigest.sha256(data: current), now = AuditDigest.sha256(data: body)
            let forced = query["force"] == "1"
            let facts = AuditValue.compact(["path": .string(url.path),
                                            "file.bytes": .int(body.count),
                                            "file.bytes_before": .int(current.count),
                                            "file.sha256": .string(now),
                                            "file.sha256_before": .string(was),
                                            "file.base": query["base"].map { .string($0) },
                                            "forced": .bool(forced)])
            if !forced, query["base"] != was {
                answer("409 Conflict", SaveReply(version: was, error: "changed"), facts: facts); return
            }
            // The desktop file window's save: checked against `base` again at the moment of writing,
            // written beside the project rather than in it, swapped in with the file's mode, ACL and
            // extended attributes, and undone if an agent wrote in between (see FileSave). It replaced
            // `Data.write(.atomic)`, which left its temporary file in the project mid-write.
            // In place never: a hard link inside a project would let the LAN write its other name.
            switch FileSave.save(body, to: url.path, base: forced ? nil : was, force: forced, allowInPlace: false) {
            case .saved:
                FV.log("save: \(body.count) bytes → \(url.path)")
                answer("200 OK", SaveReply(version: now, bytes: body.count), facts: facts)
            case .conflict(let current):
                answer("409 Conflict", SaveReply(version: current ?? was, error: "changed"), facts: facts)
            case .failed(let why):
                FV.log("save failed: \(url.path): \(why)")
                answer("500 Internal Server Error", ErrorReply(error: "could not write it"), facts: facts)
            }
        }
    }

    /// GET /raw/<absolute path> — a project file as the browser itself shows it, for "open in a new
    /// tab": an HTML report rendered rather than listed as source, an image or a PDF at full size.
    ///
    /// The path is in the URL's path, not its query, so that a page's relative references resolve:
    /// `style.css` beside `report.html` is `/raw/…/style.css`, served by this same route and confined
    /// the same way. HTML and SVG come with a CSP `sandbox` that leaves out `allow-same-origin`. A
    /// file in a project is not the dashboard and must not run as it: on this origin its scripts
    /// could read /state and type into any terminal. Its own scripts still run, in an origin of
    /// their own.
    private func handleRaw(_ conn: NWConnection, _ path: String, _ query: [String: String],
                           _ scope: WebAudit.Scope) {
        let file = String(path.dropFirst("/raw".count)).removingPercentEncoding ?? ""
        projectRoots(conn) { [weak self] roots in
            guard let self else { return }
            let facts: [String: AuditValue] = ["path": .string(file)]
            func answer(_ status: String, _ type: String, _ data: Data, headers: [(String, String)] = []) {
                WebAudit.shared.finish(scope, status: status, bytes: data.count, query: query,
                                       facts: facts)
                self.send(conn, status: status, type: type, body: data, setCookie: scope.setCookie,
                          headers: [("X-Content-Type-Options", "nosniff")] + headers)
            }
            guard let target = Self.confine(file, roots: roots) else {
                answer("403 Forbidden", "text/plain; charset=utf-8",
                       Data("that path is not inside a project".utf8)); return
            }
            let url = target.url
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                answer("404 Not Found", "text/plain; charset=utf-8", Data("no such file".utf8)); return
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
            guard size <= Self.maxBody else {
                answer("413 Payload Too Large", "text/plain; charset=utf-8",
                       Data("\(size / 1_048_576) MB is too large to send".utf8)); return
            }
            guard let body = try? Data(contentsOf: url) else {
                answer("500 Internal Server Error", "text/plain; charset=utf-8",
                       Data("could not read it".utf8)); return
            }
            let ext = url.pathExtension.lowercased()
            // Untyped is shown as text when it reads as text (a NUL says it does not): source,
            // configs and extensionless scripts are most of what a project holds.
            let type = Self.mimeType(forExtension: ext)
                ?? (body.prefix(4096).contains(0) ? "application/octet-stream" : "text/plain; charset=utf-8")
            var headers: [(String, String)] = []
            if ["html", "htm", "svg"].contains(ext) {
                headers.append(("Content-Security-Policy",
                                "sandbox allow-scripts allow-popups allow-forms allow-modals allow-downloads"))
            }
            if type == "application/octet-stream" {
                headers.append(("Content-Disposition",
                                "attachment; filename=\"\(Self.headerSafe(url.lastPathComponent))\""))
            }
            answer("200 OK", type, body, headers: headers)
        }
    }

    /// The first `limit` bytes of a file (empty if it can't be opened).
    static func head(_ url: URL, limit: Int) -> Data {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? fh.close() }
        return (try? fh.read(upToCount: limit)) ?? Data()
    }

    /// A filename that cannot break out of a header value — quotes and newlines would end the
    /// Content-Disposition line early and let the rest of the name become another header.
    static func headerSafe(_ s: String) -> String {
        let clean = s.filter { $0 != "\"" && $0 != "\r" && $0 != "\n" && $0 != "\\" }
        return clean.isEmpty ? "file" : clean
    }

    /// The extension out of a client-supplied filename, reduced to something that cannot escape the
    /// uploads directory or surprise a shell: letters and digits only, and short. nil if there is
    /// nothing usable left.
    static func safeExtension(_ name: String?) -> String? {
        guard let name, let dot = name.lastIndex(of: "."), dot != name.index(before: name.endIndex)
        else { return nil }
        let raw = name[name.index(after: dot)...].lowercased()
        let clean = raw.filter { $0.isLetter || $0.isNumber }
        guard !clean.isEmpty, clean.count <= 12 else { return nil }
        return String(clean)
    }

    /// Content-Type for a file we are handing back, by extension. Anything unrecognised is served as
    /// a download rather than guessed at.
    static func mimeType(forExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "avif": return "image/avif"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "txt", "log", "md": return "text/plain; charset=utf-8"
        case "csv": return "text/csv; charset=utf-8"
        case "json": return "application/json"
        case "html", "htm": return "text/html; charset=utf-8"
        // What a rendered HTML page pulls in beside it, through /raw.
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "mp4", "mov": return "video/mp4"
        case "mp3": return "audio/mpeg"
        default: return nil
        }
    }

    /// The file extension for an image, from its magic bytes. nil ⇒ not an image we accept.
    static func imageExtension(_ d: Data) -> String? {
        func at(_ i: Int) -> UInt8? { i < d.count ? d[d.index(d.startIndex, offsetBy: i)] : nil }
        func matches(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
            for (i, b) in bytes.enumerated() where at(offset + i) != b { return false }
            return true
        }
        func ascii(_ s: String, at offset: Int) -> Bool { matches(Array(s.utf8), at: offset) }

        if matches([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if matches([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if matches([0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if ascii("RIFF", at: 0), ascii("WEBP", at: 8) { return "webp" }
        // HEIC/HEIF: an ISO-BMFF box whose brand says so. iPhones send these unless the browser
        // transcodes, and getting the extension wrong is what stops an agent from opening it.
        if ascii("ftyp", at: 4) {
            for brand in ["heic", "heix", "heim", "heis", "hevc", "mif1", "msf1"]
            where ascii(brand, at: 8) { return "heic" }
            if ascii("avif", at: 8) { return "avif" }
        }
        return nil
    }

    private func send(_ conn: NWConnection, status: String = "200 OK", type: String, body: Data,
                      setCookie: String? = nil, disposition: String? = nil,
                      headers: [(String, String)] = [], cache: String = "no-store") {
        Self.write(conn, status: status, type: type, body: body, setCookie: setCookie,
                   disposition: disposition, headers: headers, cache: cache)
    }

    /// `send` without the instance, for replies composed off every queue this server owns.
    private static func write(_ conn: NWConnection, status: String, type: String, body: Data,
                              setCookie: String? = nil, disposition: String? = nil,
                              headers: [(String, String)] = [], cache: String = "no-store") {
        HTTPReply.write(conn, status: status, type: type, body: body, setCookie: setCookie,
                        disposition: disposition, headers: headers, cache: cache)
    }

    static func parsePath(_ raw: String) -> (String, [String: String]) {
        guard let q = raw.firstIndex(of: "?") else { return (raw, [:]) }
        let path = String(raw[raw.startIndex..<q])
        var dict: [String: String] = [:]
        for pair in raw[raw.index(after: q)...].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            let k = decodeQuery(String(kv[0]))
            let v = kv.count > 1 ? decodeQuery(String(kv[1])) : ""
            dict[k] = v
        }
        return (path, dict)
    }

    /// Decode one form-urlencoded query token: "+" is a space, then percent-decode the rest.
    private static func decodeQuery(_ s: String) -> String {
        (s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding) ?? s
    }
}
