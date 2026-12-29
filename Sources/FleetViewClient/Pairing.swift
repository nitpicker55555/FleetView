import Foundation

/// What the Mac's pairing QR code carries, and what the phone sends back.
///
/// The QR holds everything the phone needs to find this Mac by more than one road — the machine id
/// it must find there, the Bonjour host, the LAN and Tailscale addresses, the port — plus a one-time
/// code. Being on the LAN or the tailnet is not what grants access; scanning the code is.
/// (docs/design/2026-12-25-ios-client.md, "Pairing and device tokens")
public struct PairingLink: Equatable, Sendable {
    public static let scheme = "fleetview"

    public let machineId: String
    public let name: String
    public let host: String?
    public let lan: String?
    public let tailscale: String?
    public let port: Int
    /// The one-time code, normalised (`PairingCode.normalise`). Also shown on screen, for a phone
    /// that cannot scan — the Mac mini reached over SSH has no screen to scan from.
    public let code: String

    public init(machineId: String, name: String, host: String?, lan: String?, tailscale: String?,
                port: Int, code: String) {
        self.machineId = machineId; self.name = name; self.host = host; self.lan = lan
        self.tailscale = tailscale; self.port = port; self.code = PairingCode.normalise(code)
    }

    /// `fleetview://pair?v=1&m=…&n=…&h=…&l=…&t=…&p=…&c=…` — short keys, so the QR stays a low
    /// version that a phone camera reads from across a desk.
    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "pair"
        var items = [URLQueryItem(name: "v", value: "1"), URLQueryItem(name: "m", value: machineId),
                     URLQueryItem(name: "n", value: name)]
        if let host { items.append(URLQueryItem(name: "h", value: host)) }
        if let lan { items.append(URLQueryItem(name: "l", value: lan)) }
        if let tailscale { items.append(URLQueryItem(name: "t", value: tailscale)) }
        items.append(URLQueryItem(name: "p", value: String(port)))
        items.append(URLQueryItem(name: "c", value: code))
        c.queryItems = items
        return c.url!
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ key: String) -> String? {
            items.first { $0.name == key }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        // A newer Mac may add keys; only a different `v` means the meaning of these ones changed.
        guard value("v") == "1", let m = value("m"), let c = value("c"),
              let p = value("p").flatMap(Int.init), (1...65535).contains(p) else { return nil }
        self.init(machineId: m, name: value("n") ?? "Mac", host: value("h"), lan: value("l"),
                  tailscale: value("t"), port: p, code: c)
    }
}

public enum PairingCode {
    /// No 0/O, 1/I/L: the code is also read off a screen and typed.
    public static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
    public static let length = 8

    /// Upper-cased, with the separators people type (space, dash) removed.
    public static func normalise(_ code: String) -> String {
        code.uppercased().filter { $0 != "-" && $0 != " " }
    }

    /// `ABCD-EFGH`, for showing.
    public static func display(_ code: String) -> String {
        let c = normalise(code)
        guard c.count == length else { return c }
        return String(c.prefix(4)) + "-" + String(c.suffix(4))
    }
}

/// `POST /pair` body.
public struct PairRequest: Codable, Sendable, Equatable {
    public let code: String
    /// What the device calls itself ("Yunfei's iPhone") and what it is ("iPhone17,1"), for the list
    /// on the Mac where a device is revoked.
    public let name: String
    public let model: String
    public init(code: String, name: String, model: String) {
        self.code = code; self.name = name; self.model = model
    }
}

/// `POST /pair` answer: the device's token — shown once, kept by the phone in its Keychain; the
/// Mac keeps only its hash — and the machine the phone has paired with.
public struct PairReply: Codable, Sendable, Equatable {
    public let token: String
    public let deviceId: String
    public let machine: WebSnapshot.Machine
    public init(token: String, deviceId: String, machine: WebSnapshot.Machine) {
        self.token = token; self.deviceId = deviceId; self.machine = machine
    }
}

/// Why `POST /pair` refused, as `{"error": <rawValue>, "remaining"?: Int}`.
public enum PairError: String, Codable, Sendable, Error {
    case noOffer      // no code is being shown on the Mac
    case expired      // the code was shown more than its lifetime ago
    case wrongCode    // not that code; `remaining` tries left before it is burnt
    case exhausted    // too many wrong tries; the Mac has to show a new code
    case badRequest
}

/// One paired device as `GET /devices` lists it — never the token or its hash.
public struct DeviceInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let model: String
    public let created: Date
    public let lastSeen: Date?
    public let revoked: Date?
    public init(id: String, name: String, model: String, created: Date, lastSeen: Date?, revoked: Date?) {
        self.id = id; self.name = name; self.model = model; self.created = created
        self.lastSeen = lastSeen; self.revoked = revoked
    }
}
