import Foundation

/// The `/manager*` wire types — the PM card's side of the board, what the web dock (`/?dock=pm`)
/// and the phone's PM tab draw (PMCoordinator.webResponse encodes with these).
///
/// Times go out as milliseconds since 1970, as the rest of the PM's answers do. Fields an older
/// FleetView might not send are Optional, so its answer still decodes.

/// `GET /manager` and `GET /manager/start` — the PM's summary: whether it is enabled, its card, and
/// the side-question threads, newest first.
public struct PMSummary: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let home: String
    /// The PM card's terminal id, when it has one; `status` its current status.
    public let id: String?
    public let status: String?
    /// Whether the PM currently has an agent session to fork side questions from.
    public let session: Bool?
    public let threads: [PMThread]
    /// The workers the PM's roster currently lists (card names).
    public let workers: [String]

    public init(enabled: Bool, home: String, id: String? = nil, status: String? = nil,
                session: Bool? = nil, threads: [PMThread] = [], workers: [String] = []) {
        self.enabled = enabled; self.home = home; self.id = id; self.status = status
        self.session = session; self.threads = threads; self.workers = workers
    }
}

/// One side-question thread. In a summary `items` is left out (the list is enough); `GET
/// /manager/thread?key=` carries the turns.
public struct PMThread: Codable, Sendable, Equatable, Identifiable {
    public let key: String
    public let name: String
    /// How many turns the thread holds.
    public let turns: Int
    /// The last turn has no answer yet.
    public let waiting: Bool
    /// The first question forked the PM's main conversation.
    public let forked: Bool
    /// Last change, ms since 1970.
    public let updated: Double
    /// The markdown copy of the thread on the Mac.
    public let file: String
    /// The turns, only in the `full` (thread) answer.
    public let items: [PMThreadItem]?

    public var id: String { key }

    public init(key: String, name: String, turns: Int, waiting: Bool, forked: Bool, updated: Double,
                file: String, items: [PMThreadItem]? = nil) {
        self.key = key; self.name = name; self.turns = turns; self.waiting = waiting
        self.forked = forked; self.updated = updated; self.file = file; self.items = items
    }
}

/// One question and its answer in a side thread. `a`/`answeredAt` are absent while the PM is still
/// working on it; `failed` marks an answer that came back as an error.
public struct PMThreadItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let q: String
    /// Asked at, ms since 1970.
    public let askedAt: Double
    public let a: String?
    public let answeredAt: Double?
    public let failed: Bool?
    public let forked: Bool?

    public init(id: String, q: String, askedAt: Double, a: String? = nil, answeredAt: Double? = nil,
                failed: Bool? = nil, forked: Bool? = nil) {
        self.id = id; self.q = q; self.askedAt = askedAt; self.a = a; self.answeredAt = answeredAt
        self.failed = failed; self.forked = forked
    }
}

/// What `/manager/ask`, `/manager/refork` and the other one-word answers return: `{"ok":true}` on
/// success, `{"error":"busy"|"unknown"|"nosession"|…}` with a 4xx otherwise.
public struct PMReply: Codable, Sendable, Equatable {
    public let ok: Bool?
    public let error: String?
    public init(ok: Bool? = nil, error: String? = nil) { self.ok = ok; self.error = error }
}
