import Foundation

/// The archive wire types — the removed cards a project can bring back (`/archive`,
/// `/archive/restore`, `/restore`). AppState.webResponse encodes with these.

/// `GET /archive?projectId=` — one project's removed cards, what the desktop's 🗃 drawer lists.
public struct ArchiveRow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let agent: String
    public let prompt: String
    public let tokens: Int
    public let cwd: String
    /// Seconds since it was removed.
    public let removed: Int
    /// Seconds since it last did something, -1 when never.
    public let active: Int

    public init(id: String, name: String, agent: String, prompt: String, tokens: Int, cwd: String,
                removed: Int, active: Int) {
        self.id = id; self.name = name; self.agent = agent; self.prompt = prompt; self.tokens = tokens
        self.cwd = cwd; self.removed = removed; self.active = active
    }
}

/// What `/archive/restore?id=` and `/restore?sid=` answer (restoreConversation): `ok` with what was
/// done — `action` is one of "already_open", "reopened", "restored", "created" — and the card that
/// came back, or just `error`, or on a 409 `error` with `matches`: the session ids the given prefix
/// matched, which `project-manager restore` lists.
public struct RestoreReply: Codable, Sendable, Equatable {
    public let ok: Bool?
    /// "already_open" | "reopened" | "restored" | "created"
    public let action: String?
    /// The card's id, when one came back.
    public let id: String?
    public let name: String?
    public let project: String?
    public let agent: String?
    public let session: String?
    public let transcript: String?
    /// Set when a worker rollout was resolved to its main line.
    public let resolvedFrom: String?
    public let error: String?
    /// On a 409, the candidate session ids an ambiguous prefix matched (up to 10).
    public let matches: [String]?

    public init(ok: Bool? = nil, action: String? = nil, id: String? = nil, name: String? = nil,
                project: String? = nil, agent: String? = nil, session: String? = nil,
                transcript: String? = nil, resolvedFrom: String? = nil, error: String? = nil,
                matches: [String]? = nil) {
        self.ok = ok; self.action = action; self.id = id; self.name = name; self.project = project
        self.agent = agent; self.session = session; self.transcript = transcript
        self.resolvedFrom = resolvedFrom; self.error = error; self.matches = matches
    }

    /// From the `[String: Any]` the restore paths build internally, so those routes can answer
    /// with this type on the wire.
    public init(jsonObject: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: jsonObject)) ?? Data("{}".utf8)
        self = (try? JSONDecoder().decode(RestoreReply.self, from: data)) ?? RestoreReply()
    }
}
