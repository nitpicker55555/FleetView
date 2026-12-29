import FleetViewClient
import Foundation

/// `/stream`'s server side: every connected client, and the tick that notices what changed.
///
/// One tick for all clients, only while there are any: every `every` seconds it takes the `/state`
/// ETag and each card's status on the main actor — the same work one long-polling page already
/// causes — and rings each client for what moved. Conversations are noticed by their transcript
/// file growing (a stat, not a parse), and only for the cards a client said it is looking at.
final class StreamHub {
    static let every: TimeInterval = 0.75

    private let queue: DispatchQueue
    weak var app: AppState?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var timer: DispatchSourceTimer?
    private var lastTag: String?
    private var lastStatus: [String: String] = [:]
    private var transcripts: [String: String] = [:]   // card id → transcript path, from the last tick
    private var lastOutbox: DirStamp?                  // the file outbox (`/files`), from the baseline tick
    private var lastPMInbox: FileStamp?                // the PM's inbox.jsonl, from the baseline tick
    private var baselined = false
    private var ticking = false

    private final class Client {
        let ws: WebSocketConnection
        var subs: Set<String> = []
        var seen: [String: FileStamp] = [:]           // card id → its transcript as last rung for
        init(_ ws: WebSocketConnection) { self.ws = ws }
    }

    private struct FileStamp: Equatable {
        let size: UInt64
        let mtime: TimeInterval
        static func of(_ path: String?) -> FileStamp? {
            guard let path, let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
            return FileStamp(size: (a[.size] as? NSNumber)?.uint64Value ?? 0,
                             mtime: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        }
    }

    /// A directory's stamp: its mtime plus how many entries it holds, so a replaced file (same count)
    /// still counts as a change. The outbox is write-once (`fleetview-send` adds `<id>.<ext>` beside
    /// `<id>.json`), so the directory's own mtime moves on every handover.
    private struct DirStamp: Equatable {
        let mtime: TimeInterval
        let count: Int
        static func of(_ dir: URL) -> DirStamp? {
            guard let a = try? FileManager.default.attributesOfItem(atPath: dir.path) else { return nil }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            return DirStamp(mtime: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                            count: names.count)
        }
    }

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// On the server's queue, with the upgrade already answered.
    func add(_ ws: WebSocketConnection, machine: WebSnapshot.Machine) {
        let client = Client(ws)
        let key = ObjectIdentifier(ws)
        clients[key] = client
        ws.onClose = { [weak self] in
            self?.clients[key] = nil
            self?.stopIfIdle()
        }
        ws.onText = { [weak self, weak client] text in
            guard let self, let client else { return }
            self.command(text, from: client)
        }
        ws.send(json: StreamEvent.hello(machine: machine))
        if let lastTag { ws.send(json: StreamEvent(t: .state, etag: lastTag)) }
        startIfNeeded()
    }

    var count: Int { clients.count }

    // MARK: -

    private func command(_ text: String, from client: Client) {
        guard let cmd = try? JSONDecoder().decode(StreamCommand.self, from: Data(text.utf8)) else { return }
        switch cmd.t {
        case .sub:
            let ids = Set((cmd.ids ?? []).prefix(64))
            client.subs = ids
            // Start from where each one is now: subscribing is not itself a change.
            client.seen = Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                FileStamp.of(transcripts[id]).map { (id, $0) }
            })
        }
    }

    private func startIfNeeded() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.every, repeating: Self.every)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func stopIfIdle() {
        guard clients.isEmpty else { return }
        timer?.cancel(); timer = nil
        // A client that comes back later is told the state afresh; old baselines would ring for
        // every change made while nobody was listening.
        lastTag = nil; lastStatus = [:]; lastOutbox = nil; lastPMInbox = nil; baselined = false
    }

    private struct Card: Sendable {
        let id: String, status: String, name: String, prompt: String, transcript: String?, pm: Bool
    }

    private func tick() {
        guard !ticking, !clients.isEmpty else { return }
        ticking = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else { self?.queue.async { self?.ticking = false }; return }
            // The ntfy setting rides along on the same main-actor read: it is an AppState
            // property, and reading it off the actor would need another hop.
            let (tag, cards, ntfy): (String, [Card], NtfySetting) = MainActor.assumeIsolated {
                let pmId = app.pm.terminalId
                let cards = app.terminals.map { t in
                    Card(id: t.id.uuidString, status: t.status.rawValue, name: t.name, prompt: t.lastPrompt,
                         transcript: t.transcriptPath, pm: t.id == pmId || app.pm.isWorker(t.id))
                }
                return (app.webState().etag, cards, app.ntfy)
            }
            self.queue.async { self.ring(tag: tag, cards: cards, ntfy: ntfy) }
        }
    }

    private func ring(tag: String, cards: [Card], ntfy: NtfySetting) {
        defer { ticking = false }
        if tag != lastTag {
            let first = lastTag == nil
            lastTag = tag
            if !first { broadcast(StreamEvent(t: .state, etag: tag)) }
        }
        var status: [String: String] = [:]
        for card in cards {
            status[card.id] = card.status
            if let attn = StreamEvent.attention(from: lastStatus[card.id], to: card.status) {
                let prompt = String(card.prompt.prefix(200))
                broadcast(StreamEvent(t: .attn, id: card.id, attn: attn, name: card.name,
                                      prompt: prompt, pm: card.pm ? true : nil))
                // The same event to ntfy, when the Mac is set up for it (AppState.ntfy, the `/ntfy`
                // route): this is the attn path, so it fires headless — no client needs to be
                // connected for the phone's ntfy app to see it. `Ntfy.post` is fire-and-forget on
                // its own queue with a short timeout, so a dead ntfy server cannot hold this tick.
                if ntfy.isOn {
                    Ntfy.post(ntfy,
                              title: "FleetView · \(card.name)",
                              message: "\(attn.rawValue): \(prompt)",
                              priority: attn == .needsYou ? "high" : (attn == .exited ? "low" : "default"),
                              tags: "bell")
                }
            }
        }
        lastStatus = status
        transcripts = Dictionary(cards.compactMap { c in c.transcript.map { (c.id, $0) } }) { a, _ in a }

        // The outbox (`/files`) and the PM's inbox, on the same tick: both are what the phone's Files
        // and PM tabs poll, and both change rarely — a stat each, not a read. The first tick only
        // sets the baseline (a client that connected mid-stream is not told about every file that
        // ever landed), the same rule as the state tag's first sight.
        if !baselined {
            lastOutbox = DirStamp.of(FV.outboxDir)
            lastPMInbox = FileStamp.of(PMPaths.inbox.path)
            baselined = true
        } else {
            let outbox = DirStamp.of(FV.outboxDir)
            if outbox != lastOutbox { lastOutbox = outbox; broadcast(StreamEvent(t: .files)) }
            let inbox = FileStamp.of(PMPaths.inbox.path)
            if inbox != lastPMInbox { lastPMInbox = inbox; broadcast(StreamEvent(t: .pm)) }
        }

        for client in clients.values where !client.subs.isEmpty {
            for id in client.subs {
                let now = FileStamp.of(transcripts[id])
                if now != client.seen[id] {
                    let had = client.seen[id] != nil
                    client.seen[id] = now
                    if had || now != nil { client.ws.send(json: StreamEvent(t: .conv, id: id)) }
                }
            }
        }
    }

    private func broadcast(_ event: StreamEvent) {
        for c in clients.values { c.ws.send(json: event) }
    }

}
