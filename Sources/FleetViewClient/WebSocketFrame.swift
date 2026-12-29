import CryptoKit
import Foundation

/// RFC 6455 framing (named apart from Network.framework's own `WebSocket`, which macOS 27 added), for the server's own WebSocket endpoints (`/stream`, `/term`).
///
/// Hand-rolled rather than `NWProtocolWebSocket` because that applies to every connection on a
/// listener and does not route by path — it would mean a second port for the phone to find, open
/// and keep track of (docs/design/2026-12-25-ios-client.md, "Hand-rolled WebSocket"). The app's
/// side is `URLSessionWebSocketTask`; this codec does the server's half, and its client half
/// (masking) exists so the tests can speak to it.
public enum WebSocketCodec {
    public static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// `Sec-WebSocket-Accept` for a client's `Sec-WebSocket-Key`.
    public static func acceptKey(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key.trimmingCharacters(in: .whitespaces) + guid).utf8))
        return Data(digest).base64EncodedString()
    }

    /// Whether request headers (lowercased names) ask for a WebSocket upgrade we can accept.
    public static func isUpgrade(_ headers: [String: String]) -> Bool {
        headers["upgrade"]?.lowercased() == "websocket"
            && (headers["connection"]?.lowercased().contains("upgrade") ?? false)
            && headers["sec-websocket-key"] != nil
            && headers["sec-websocket-version"] == "13"
    }

    /// Whether an upgrade request's `Origin` may proceed, against the `Host` it asked for.
    ///
    /// A browser sends Origin on every WebSocket — same-origin pages too — and it is the one
    /// statement a cross-site page cannot forge: without this check, any website could open
    /// ws://<mac>:8080/term?id=… and drive a terminal (cross-site WebSocket hijacking; the page's
    /// own JS is not needed, a plain `new WebSocket(...)` from any origin suffices). So a request
    /// that carries an Origin must be same-origin: the Origin's host and port equal to the Host
    /// header's. The scheme is ignored (http vs https, ws vs wss — only the authority matters).
    /// A request with no Origin — the iOS app's URLSessionWebSocketTask, curl, the CLI tools — is
    /// not a browser page and stays allowed, exactly as before. An Origin that cannot be parsed
    /// (including the literal `null`, which sandboxed frames send) is refused.
    public static func checkOrigin(_ origin: String?, host: String?) -> Bool {
        guard let origin, !origin.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        guard let host, !host.isEmpty else { return false }
        guard let url = URL(string: origin.trimmingCharacters(in: .whitespaces)),
              let originHost = url.host else { return false }
        let originPort = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        let (hostName, hostPort) = splitHostPort(host)
        return originHost.lowercased() == hostName.lowercased() && originPort == (hostPort ?? 80)
    }

    /// The `Host` header split into name and port: `mac.local:8080`, `[::1]:8080`, or a bare name
    /// (port 80). A bare IPv6 literal has several colons and no brackets, so a colon only counts as
    /// the port separator when everything after it is digits and nothing before it is a colon.
    private static func splitHostPort(_ host: String) -> (String, Int?) {
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return (host, nil) }
            // The literal without its brackets, the way `URL.host` reports it.
            let name = String(host[host.index(after: host.startIndex)..<close])
            let rest = host[host.index(after: close)...]
            if rest.hasPrefix(":"), let port = Int(rest.dropFirst()) { return (name, port) }
            return (name, nil)
        }
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            if !port.isEmpty, port.allSatisfy(\.isNumber), !host[..<colon].contains(":") {
                return (String(host[..<colon]), Int(port))
            }
        }
        return (host, nil)
    }

    /// The 101 response for an accepted upgrade.
    public static func handshakeResponse(key: String) -> Data {
        Data(("HTTP/1.1 101 Switching Protocols\r\n" +
              "Upgrade: websocket\r\n" +
              "Connection: Upgrade\r\n" +
              "Sec-WebSocket-Accept: \(acceptKey(for: key))\r\n\r\n").utf8)
    }

    public enum Opcode: UInt8, Sendable {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
        var isControl: Bool { rawValue & 0x8 != 0 }
    }

    /// A whole message: fragments already joined, control frames as they come.
    public enum Message: Equatable, Sendable {
        case text(String)
        case binary(Data)
        case ping(Data)
        case pong(Data)
        case close(code: UInt16?, reason: String)
    }

    /// One frame on the wire. `mask` is set by a client (it must mask) and nil from a server (it
    /// must not).
    public static func encode(_ opcode: Opcode, _ payload: Data, fin: Bool = true, mask: [UInt8]? = nil) -> Data {
        var out = Data()
        out.append((fin ? 0x80 : 0) | opcode.rawValue)
        let maskBit: UInt8 = mask == nil ? 0 : 0x80
        let n = payload.count
        if n < 126 {
            out.append(maskBit | UInt8(n))
        } else if n <= 0xFFFF {
            out.append(maskBit | 126)
            out.append(UInt8(n >> 8)); out.append(UInt8(n & 0xFF))
        } else {
            out.append(maskBit | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(n) >> UInt64(shift)) & 0xFF)) }
        }
        if let mask {
            precondition(mask.count == 4, "a WebSocket mask is 4 bytes")
            out.append(contentsOf: mask)
            var masked = [UInt8](payload)
            for i in masked.indices { masked[i] ^= mask[i & 3] }
            out.append(contentsOf: masked)
        } else {
            out.append(payload)
        }
        return out
    }

    public static func encode(_ message: Message, mask: [UInt8]? = nil) -> Data {
        switch message {
        case .text(let s): return encode(.text, Data(s.utf8), mask: mask)
        case .binary(let d): return encode(.binary, d, mask: mask)
        case .ping(let d): return encode(.ping, d, mask: mask)
        case .pong(let d): return encode(.pong, d, mask: mask)
        case .close(let code, let reason):
            var body = Data()
            if let code { body.append(UInt8(code >> 8)); body.append(UInt8(code & 0xFF)) }
            body.append(Data(reason.utf8.prefix(123)))
            return encode(.close, body, mask: mask)
        }
    }

    public enum ProtocolError: Error, Equatable, Sendable {
        case unmasked              // a client frame without a mask (RFC 6455 §5.1: close the connection)
        case tooBig(Int)
        case badControlFrame
        case unexpectedContinuation
        case badUTF8
        case reservedBits
        case unknownOpcode(UInt8)
    }

    /// Turns bytes as they arrive into messages. Feed it whatever the connection delivered; it keeps
    /// what is not yet a whole frame.
    public struct Parser: Sendable {
        /// Frames from a client must be masked; a parser for the server's side says so.
        public let requireMask: Bool
        public let maxMessage: Int
        private var buffer = Data()
        private var fragments: (opcode: Opcode, data: Data)?

        public init(requireMask: Bool, maxMessage: Int = 16 * 1024 * 1024) {
            self.requireMask = requireMask
            self.maxMessage = maxMessage
        }

        public mutating func push(_ bytes: Data) throws -> [Message] {
            buffer.append(bytes)
            var out: [Message] = []
            while let message = try next() { out.append(message) }
            return out
        }

        /// One message if the buffer holds one, consuming its bytes.
        private mutating func next() throws -> Message? {
            while true {
                let b = [UInt8](buffer.prefix(14))
                guard b.count >= 2 else { return nil }
                let fin = b[0] & 0x80 != 0
                guard b[0] & 0x70 == 0 else { throw ProtocolError.reservedBits }
                guard let opcode = Opcode(rawValue: b[0] & 0x0F) else { throw ProtocolError.unknownOpcode(b[0] & 0x0F) }
                let masked = b[1] & 0x80 != 0
                if requireMask && !masked { throw ProtocolError.unmasked }
                var length = Int(b[1] & 0x7F)
                var offset = 2
                if length == 126 {
                    guard b.count >= 4 else { return nil }
                    length = Int(b[2]) << 8 | Int(b[3]); offset = 4
                } else if length == 127 {
                    guard b.count >= 10 else { return nil }
                    var n: UInt64 = 0
                    for i in 2..<10 { n = n << 8 | UInt64(b[i]) }
                    guard n <= UInt64(maxMessage) else { throw ProtocolError.tooBig(Int(clamping: n)) }
                    length = Int(n); offset = 10
                }
                if opcode.isControl && (!fin || length > 125) { throw ProtocolError.badControlFrame }
                guard length <= maxMessage else { throw ProtocolError.tooBig(length) }
                let maskStart = offset
                if masked { offset += 4 }
                guard buffer.count >= offset + length else { return nil }

                let start = buffer.startIndex
                var payload = [UInt8](buffer[(start + offset)..<(start + offset + length)])
                if masked {
                    let key = [UInt8](buffer[(start + maskStart)..<(start + maskStart + 4)])
                    for i in payload.indices { payload[i] ^= key[i & 3] }
                }
                buffer.removeFirst(offset + length)
                let data = Data(payload)

                switch opcode {
                case .ping: return .ping(data)
                case .pong: return .pong(data)
                case .close:
                    let code = data.count >= 2 ? UInt16(data[data.startIndex]) << 8 | UInt16(data[data.startIndex + 1]) : nil
                    return .close(code: code, reason: String(decoding: data.dropFirst(2), as: UTF8.self))
                case .text, .binary:
                    if fragments != nil { throw ProtocolError.unexpectedContinuation }
                    if fin { return try Self.finish(opcode, data) }
                    fragments = (opcode, data)
                case .continuation:
                    guard var f = fragments else { throw ProtocolError.unexpectedContinuation }
                    f.data.append(data)
                    guard f.data.count <= maxMessage else { throw ProtocolError.tooBig(f.data.count) }
                    if fin { fragments = nil; return try Self.finish(f.opcode, f.data) }
                    fragments = f
                }
            }
        }

        private static func finish(_ opcode: Opcode, _ data: Data) throws -> Message {
            if opcode == .text {
                guard let s = String(data: data, encoding: .utf8) else { throw ProtocolError.badUTF8 }
                return .text(s)
            }
            return .binary(data)
        }
    }
}
