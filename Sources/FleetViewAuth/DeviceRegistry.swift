import CryptoKit
import FleetViewClient
import Foundation

/// The devices paired with this FleetView, and the pairing code currently on offer.
///
/// Foundation + CryptoKit only, like the audit engine and the file window's logic, so the test
/// executable exercises it without an app. The server (`WebServer`) owns one, backed by
/// `~/.fleetview/devices.json`.
///
/// What it promises:
/// - **The token is never stored here.** It is handed to the device once, at pairing; the file
///   holds its SHA-256. A copy of `devices.json` (a backup, a sync folder) cannot be replayed.
/// - **One code at a time, short-lived, few tries.** A new offer replaces the old one; a code
///   lives `codeLifetime` and is burnt after `maxAttempts` wrong guesses. 31⁸ codes against five
///   guesses is what makes a LAN-reachable `/pair` safe without any other gate.
/// - **A file it cannot read is not overwritten.** The `state.json` wipe
///   (docs/design/2026-08-19-state-json-wipe.md) came from reading "undecodable" as "empty" and
///   saving the emptiness. Here each device decodes on its own — one bad row costs that row — and if
///   the file as a whole cannot be read, nothing is ever written back over it this run.
public final class DeviceRegistry: @unchecked Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public let id: String
        public var name: String
        public var model: String
        /// Hex SHA-256 of the token.
        public let tokenHash: String
        public let created: Date
        // Optional, so a row written before a field existed still decodes (CLAUDE.md).
        public var lastSeen: Date?
        public var revoked: Date?

        public var info: DeviceInfo {
            DeviceInfo(id: id, name: name, model: model, created: created, lastSeen: lastSeen, revoked: revoked)
        }
    }

    public struct Offer: Equatable, Sendable {
        public let code: String
        public let expires: Date
    }

    public static let codeLifetime: TimeInterval = 5 * 60
    public static let maxAttempts = 5
    /// `lastSeen` is for the list on the Mac ("seen 3 min ago"), not an audit trail; writing the file
    /// on every request would be a write per long poll.
    public static let lastSeenResolution: TimeInterval = 60
    public static let tokenPrefix = "fvd_"

    private let file: URL
    private let now: () -> Date
    private let random: (Int) -> [UInt8]
    private let lock = NSLock()
    private var rows: [Device] = []
    private var offer: (code: String, expires: Date, attempts: Int)?
    /// Set when the file exists and could not be read at all: from then on this run never saves.
    public private(set) var readOnly = false
    /// Why the last load or save failed, for the log.
    public private(set) var lastError: String?

    public init(file: URL, now: @escaping () -> Date = Date.init,
                random: @escaping (Int) -> [UInt8] = DeviceRegistry.secureRandom) {
        self.file = file
        self.now = now
        self.random = random
        load()
    }

    public static func secureRandom(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return bytes
    }

    // MARK: - Pairing

    /// Put a new code on offer, replacing any other.
    public func newOffer() -> Offer {
        lock.lock(); defer { lock.unlock() }
        // Rejection sampling keeps every letter equally likely (256 is not a multiple of 31).
        let alphabet = PairingCode.alphabet
        let limit = UInt8(256 - 256 % alphabet.count)
        var code = ""
        while code.count < PairingCode.length {
            for b in random(16) where b < limit && code.count < PairingCode.length {
                code.append(alphabet[Int(b) % alphabet.count])
            }
        }
        let expires = now().addingTimeInterval(Self.codeLifetime)
        offer = (code, expires, 0)
        return Offer(code: code, expires: expires)
    }

    /// The code on offer, if it is still good — for a screen that is reopened.
    public var currentOffer: Offer? {
        lock.lock(); defer { lock.unlock() }
        guard let offer, offer.expires > now(), offer.attempts < Self.maxAttempts else { return nil }
        return Offer(code: offer.code, expires: offer.expires)
    }

    public func cancelOffer() {
        lock.lock(); offer = nil; lock.unlock()
    }

    public enum PairOutcome: Equatable {
        case paired(token: String, device: Device)
        case refused(PairError, remaining: Int?)
    }

    /// Trade the code on offer for a new device and its token. The code is used up either way it
    /// succeeds; a wrong guess counts against it.
    public func pair(code: String, name: String, model: String) -> PairOutcome {
        lock.lock(); defer { lock.unlock() }
        guard var current = offer else { return .refused(.noOffer, remaining: nil) }
        guard current.expires > now() else { offer = nil; return .refused(.expired, remaining: nil) }
        guard current.attempts < Self.maxAttempts else { return .refused(.exhausted, remaining: nil) }
        guard Self.constantTimeEqual(PairingCode.normalise(code), current.code) else {
            current.attempts += 1
            offer = current
            let left = Self.maxAttempts - current.attempts
            return left > 0 ? .refused(.wrongCode, remaining: left) : .refused(.exhausted, remaining: 0)
        }
        offer = nil

        let token = Self.tokenPrefix + Self.base64url(random(32))
        let device = Device(id: UUID().uuidString.lowercased(),
                            name: Self.clip(name, fallback: "Device"),
                            model: Self.clip(model, fallback: ""),
                            tokenHash: Self.hash(token), created: now(), lastSeen: now(), revoked: nil)
        rows.append(device)
        saveLocked()
        return .paired(token: token, device: device)
    }

    // MARK: - Using a token

    /// The device a bearer token belongs to, if it is one of ours and not revoked.
    public func authenticate(token: String) -> Device? {
        guard token.hasPrefix(Self.tokenPrefix) else { return nil }
        let h = Self.hash(token)
        lock.lock(); defer { lock.unlock() }
        guard let i = rows.firstIndex(where: { Self.constantTimeEqual($0.tokenHash, h) }),
              rows[i].revoked == nil else { return nil }
        let t = now()
        if rows[i].lastSeen.map({ t.timeIntervalSince($0) >= Self.lastSeenResolution }) ?? true {
            rows[i].lastSeen = t
            saveLocked()
        }
        return rows[i]
    }

    /// `Authorization: Bearer <token>` → the token; nil for anything else.
    public static func bearer(fromHeader value: String?) -> String? {
        guard let value else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    // MARK: - The list

    public var devices: [Device] {
        lock.lock(); defer { lock.unlock() }
        return rows
    }

    /// Revoked rows stay, marked, so the list can say when — and so a token that turns up again is
    /// recognised as revoked rather than unknown.
    @discardableResult
    public func revoke(id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let i = rows.firstIndex(where: { $0.id == id }), rows[i].revoked == nil else { return false }
        rows[i].revoked = now()
        saveLocked()
        return true
    }

    // MARK: - The file

    private struct FileBody: Codable {
        var devices: [Lossy]
    }
    /// One row that may not decode, without taking the others with it.
    private struct Lossy: Codable {
        let device: Device?
        init(_ d: Device) { device = d }
        init(from decoder: Decoder) throws { device = try? Device(from: decoder) }
        func encode(to encoder: Encoder) throws { try device?.encode(to: encoder) }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func load() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let body = try Self.decoder.decode(FileBody.self, from: Data(contentsOf: file))
            rows = body.devices.compactMap(\.device)
            let dropped = body.devices.count - rows.count
            if dropped > 0 {
                // Saving now would delete the rows that did not decode; they may be fine to a newer
                // build. Keep the file as it is for this run.
                readOnly = true
                lastError = "\(dropped) device row(s) in \(file.lastPathComponent) did not decode; not saving this run"
            }
        } catch {
            readOnly = true
            lastError = "\(file.lastPathComponent) unreadable (\(error)); not saving this run"
        }
    }

    private func saveLocked() {
        guard !readOnly else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try Self.encoder.encode(FileBody(devices: rows.map(Lossy.init)))
            try data.write(to: file, options: .atomic)
            // Hashes only, but still nobody else's business.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            lastError = nil
        } catch {
            lastError = "saving \(file.lastPathComponent) failed: \(error)"
        }
    }

    // MARK: - Helpers

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func base64url(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in x.indices { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    private static func clip(_ s: String, fallback: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? fallback : String(t.prefix(80))
    }
}
