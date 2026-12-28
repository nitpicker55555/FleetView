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
        lastTag = nil; lastStatus = [:]
    }

    private struct Card: Sendable {
        let id: String, status: String, name: String, prompt: String, transcript: String?, pm: Bool
    }

    private func tick() {
        guard !ticking, !clients.isEmpty else { return }
        ticking = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let app = self.app else { self?.queue.async { self?.ticking = false }; return }
            let (tag, cards): (String, [Card]) = MainActor.assumeIsolated {
                let pmId = app.pm.terminalId
                let cards = app.terminals.map { t in
                    Card(id: t.id.uuidString, status: t.status.rawValue, name: t.name, prompt: t.lastPrompt,
                         transcript: t.transcriptPath, pm: t.id == pmId || app.pm.isWorker(t.id))
                }
                return (app.webState().etag, cards)
            }
            self.queue.async { self.ring(tag: tag, cards: cards) }
        }
    }

    private func ring(tag: String, cards: [Card]) {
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
                broadcast(StreamEvent(t: .attn, id: card.id, attn: attn, name: card.name,
                                      prompt: String(card.prompt.prefix(200)), pm: card.pm ? true : nil))
            }
        }
        lastStatus = status
        transcripts = Dictionary(cards.compactMap { c in c.transcript.map { (c.id, $0) } }) { a, _ in a }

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
