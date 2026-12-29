import Foundation

/// What a client can count on from a server, by generation. Bumped when an endpoint a client would
/// otherwise have to probe for appears; carried in `/state` (`api`) and `/ping` (`api`).
///
/// - 0: anything before the field (an older FleetView): the web page's endpoints, long polls.
/// - 1: `/ping` names the machine (`id`), so a client racing several routes can tell it reached
///      the Mac it paired with and not whoever has that LAN address now.
/// - 2: `/term` (a WebSocket PTY bridge to `tmux attach`), `/stream` rings `files` and `pm` too,
///      and `/type`, `/key`, `/action` accept a POST JSON body merged into the query params.
public enum FleetAPI {
    public static let version = 2
}

/// `GET /ping`: how this client reaches the Mac, answered off the main actor so it times the link.
public struct PingReply: Codable, Sendable, Equatable {
    /// "loopback", "lan", "tailscale", "public", "unknown".
    public let scope: String
    /// Tailscale only: the peer's node name, whether the path is direct, and the DERP relay if not.
    public let node: String?
    public let direct: Bool?
    public let relay: String?
    /// The answering Mac's `machine.id`. nil from a server older than api 1.
    public let id: String?
    public let api: Int?

    public init(scope: String, node: String? = nil, direct: Bool? = nil, relay: String? = nil,
                id: String? = nil, api: Int? = nil) {
        self.scope = scope; self.node = node; self.direct = direct; self.relay = relay
        self.id = id; self.api = api
    }
}
