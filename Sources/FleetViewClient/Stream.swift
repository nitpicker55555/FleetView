import Foundation

/// `/stream` (a WebSocket): the server rings when something changed; the client fetches it over the
/// HTTP endpoints it already uses, with the ETags it already holds.
///
/// A doorbell rather than an event stream: the HTTP side already answers "what changed since this"
/// (the `/state` ETag, `/conversation?after=`), so resuming after a dropped socket is a handful of
/// 304s, not a replay protocol with sequence numbers. Lose the socket and nothing is wrong, only
/// later (docs/design/2026-12-25-ios-client.md, "A doorbell, not an event stream").
public struct StreamEvent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// First message after connecting: who the Mac is and what it speaks.
        case hello
        /// The `/state` ETag changed (`etag`).
        case state
        /// A subscribed card's conversation changed (`id`).
        case conv
        /// A card needs attention (`id`, `attn`, `name`, `prompt`): what a notification is for.
        case attn
        /// The file outbox (`/files`) changed — an agent handed something over.
        case files
        /// The PM's inbox (`~/.fleetview/pm/inbox.jsonl`) changed — a status digest arrived.
        case pm
    }

    /// Why a card wants attention.
    public enum Attention: String, Codable, Sendable {
        case needsYou       // waiting on a permission prompt or a question
        case finished       // a run ended back at idle
        case exited         // the agent's process is gone
    }

    public let t: Kind
    public let api: Int?
    public let machine: WebSnapshot.Machine?
    public let etag: String?
    public let id: String?
    public let attn: Attention?
    public let name: String?
    public let prompt: String?
    /// The card is the PM's (its own turns, or a worker it started) — the app may file these apart.
    public let pm: Bool?

    public init(t: Kind, api: Int? = nil, machine: WebSnapshot.Machine? = nil, etag: String? = nil,
                id: String? = nil, attn: Attention? = nil, name: String? = nil, prompt: String? = nil,
                pm: Bool? = nil) {
        self.t = t; self.api = api; self.machine = machine; self.etag = etag; self.id = id
        self.attn = attn; self.name = name; self.prompt = prompt; self.pm = pm
    }

    public static func hello(machine: WebSnapshot.Machine) -> StreamEvent {
        StreamEvent(t: .hello, api: FleetAPI.version, machine: machine)
    }
}

/// What a client sends on `/stream`.
public struct StreamCommand: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Ring for these cards' conversations (replaces the previous set; empty for none).
        case sub
    }
    public let t: Kind
    public let ids: [String]?

    public init(t: Kind, ids: [String]? = nil) { self.t = t; self.ids = ids }
    public static func subscribe(_ ids: [String]) -> StreamCommand { StreamCommand(t: .sub, ids: ids) }
}

public extension StreamEvent {
    /// The rule for which status changes ring `attn`, shared so the server and its tests agree:
    /// anything into needsYou; a run ending (working → idle); the agent exiting.
    static func attention(from old: String?, to new: String) -> Attention? {
        guard let old, old != new else { return nil }
        switch (old, new) {
        case (_, "needsYou"): return .needsYou
        case ("working", "idle"): return .finished
        case (_, "exited"): return .exited
        default: return nil
        }
    }
}
