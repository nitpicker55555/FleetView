import FleetViewClient
import Foundation
import Network

/// The server's end of one WebSocket, on a connection that has already been upgraded.
///
/// Everything happens on the web server's queue. It answers pings, echoes a close, pings the client
/// every `pingEvery` and drops it after `deadAfter` of silence — a phone that went into a lift or was
/// locked does not say goodbye, and a dead peer would otherwise be written to until TCP gave up,
/// minutes later.
final class WebSocketConnection {
    static let pingEvery: TimeInterval = 15
    static let deadAfter: TimeInterval = 40

    let conn: NWConnection
    private let queue: DispatchQueue
    private var parser: WebSocketCodec.Parser
    private var lastHeard = Date()
    private var pinger: DispatchSourceTimer?
    private(set) var closed = false

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: (() -> Void)?

    init(conn: NWConnection, queue: DispatchQueue, maxMessage: Int = 1 << 20) {
        self.conn = conn
        self.queue = queue
        self.parser = WebSocketCodec.Parser(requireMask: true, maxMessage: maxMessage)
    }

    /// Start reading. `leftover`: bytes that came in behind the upgrade request.
    func start(leftover: Data = Data()) {
        if !leftover.isEmpty { feed(leftover) }
        receive()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.pingEvery, repeating: Self.pingEvery)
        t.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            if Date().timeIntervalSince(self.lastHeard) > Self.deadAfter {
                self.close(code: 1001, reason: "no answer")
            } else {
                self.write(WebSocketCodec.encode(.ping(Data())))
            }
        }
        t.resume()
        pinger = t
    }

    func send(text: String) { write(WebSocketCodec.encode(.text(text))) }
    func send(binary: Data) { write(WebSocketCodec.encode(.binary(binary))) }

    func send<T: Encodable>(json value: T) {
        guard let data = try? Self.encoder.encode(value) else { return }
        send(text: String(decoding: data, as: UTF8.self))
    }

    func close(code: UInt16 = 1000, reason: String = "") {
        guard !closed else { return }
        closed = true
        pinger?.cancel(); pinger = nil
        // Best effort: say why, then let go whether or not it got there.
        conn.send(content: WebSocketCodec.encode(.close(code: code, reason: reason)),
                  completion: .contentProcessed { [conn] _ in conn.cancel() })
        onClose?()
        onClose = nil; onText = nil; onBinary = nil
    }

    // MARK: -

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.feed(data) }
            if isComplete || error != nil {
                self.close(code: 1001, reason: "gone")
                return
            }
            if !self.closed { self.receive() }
        }
    }

    private func feed(_ data: Data) {
        lastHeard = Date()
        do {
            for message in try parser.push(data) {
                switch message {
                case .ping(let d): write(WebSocketCodec.encode(.pong(d)))
                case .pong: break
                case .close(let code, _): close(code: code ?? 1000)
                case .text(let s): onText?(s)
                case .binary(let d): onBinary?(d)
                }
                if closed { return }
            }
        } catch {
            close(code: 1002, reason: "protocol error")
        }
    }

    private func write(_ frame: Data) {
        guard !closed else { return }
        conn.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard error != nil, let self else { return }
            self.queue.async { self.close(code: 1001, reason: "write failed") }
        })
    }
}
