import Foundation

/// The fleet triggers — the ⚡ list — moved here from the server (`Sources/FleetView/State/
/// FleetTriggers.swift`) so the server encodes `/fleet-triggers` and `~/.fleetview/
/// fleet-triggers.json` with the very type the app decodes them with. Property names are
/// load-bearing: both are keyed on them.
///
/// Every field added after the first release is Optional, as in state.json — a non-optional field
/// would make every row written before it undecodable.

/// What starts a fleet trigger. One shape for every kind, so the file and the HTTP API stay flat:
///
/// - `cron`  — a five-field cron expression, local time (`cron`)
/// - `every` — every `every` seconds
/// - `at`    — once, at `at`
/// - `watch` — when the file at `path` changes, or the direct contents of the folder there
/// - `check` — when the command `check` starts succeeding (exit 0), looked at every `interval` s
/// - `manual`— only when fired: `project-manager trigger fire`, `POST /fleet-triggers/fire`
public struct FleetTriggerWhen: Codable, Sendable, Equatable {
    public var kind: String
    public var cron: String?
    public var every: Double?
    public var at: Date?
    public var path: String?
    public var check: String?
    public var interval: Double?

    public init(kind: String, cron: String? = nil, every: Double? = nil, at: Date? = nil,
                path: String? = nil, check: String? = nil, interval: Double? = nil) {
        self.kind = kind; self.cron = cron; self.every = every; self.at = at; self.path = path
        self.check = check; self.interval = interval
    }

    public static let kinds = ["cron", "every", "at", "watch", "check", "manual"]
    public var isTimed: Bool { kind == "cron" || kind == "every" || kind == "at" }
}

/// One run: what fired it, how it ended, and the end of what it printed.
public struct FleetTriggerRun: Codable, Sendable, Equatable {
    public var at: Date
    public var reason: String
    /// nil while it runs, and for a run that never started (then `note` says why).
    public var exit: Int32?
    public var seconds: Double?
    public var tail: String?
    public var note: String?

    public init(at: Date, reason: String, exit: Int32? = nil, seconds: Double? = nil,
                tail: String? = nil, note: String? = nil) {
        self.at = at; self.reason = reason; self.exit = exit; self.seconds = seconds
        self.tail = tail; self.note = note
    }
}

/// A trigger FleetView itself holds.
///
/// The agents' own schedules (`AgentTrigger`) live inside a CLI process and die with its card.
/// These do not belong to any card: the FleetView process runs them, they survive every card being
/// closed, and what they run is any program — typically `project-manager`, opening or resuming an
/// agent, handing it a prompt and removing the card when it is done.
public struct FleetTrigger: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var when: FleetTriggerWhen
    /// A shell command, run with `zsh -lc` so it sees the login PATH (`project-manager`, `claude`).
    public var run: String
    public var cwd: String?
    public var timeout: Double?
    /// The card whose agent created it (its `FLEETVIEW_TERM_ID`), with that card's name and
    /// conversation at the time — the way back to it when the card has since been removed.
    public var source: String?
    public var sourceName: String?
    public var sourceTranscript: String?
    public var createdAt: Date
    public var paused: Bool?
    /// The next time-based fire. Persisted, so one that fell while FleetView was not running can be
    /// caught up when it starts again.
    public var due: Date?
    public var last: FleetTriggerRun?
    public var runs: Int?

    public init(id: String, name: String, when: FleetTriggerWhen, run: String, cwd: String? = nil,
                timeout: Double? = nil, source: String? = nil, sourceName: String? = nil,
                sourceTranscript: String? = nil, createdAt: Date, paused: Bool? = nil,
                due: Date? = nil, last: FleetTriggerRun? = nil, runs: Int? = nil) {
        self.id = id; self.name = name; self.when = when; self.run = run; self.cwd = cwd
        self.timeout = timeout; self.source = source; self.sourceName = sourceName
        self.sourceTranscript = sourceTranscript; self.createdAt = createdAt; self.paused = paused
        self.due = due; self.last = last; self.runs = runs
    }

    public static let defaultTimeout: Double = 3600
}

/// `GET /fleet-triggers` — the list: each stored trigger plus `running` (the engine knows) and
/// `sourceCard` (what has become of the card that made it: still on the board, removed, or gone).
public struct FleetTriggerList: Codable, Sendable, Equatable {
    public let triggers: [FleetTriggerEntry]
    public init(triggers: [FleetTriggerEntry]) { self.triggers = triggers }
}

/// One row of the ⚡ list, as the API shows it.
public struct FleetTriggerEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var when: FleetTriggerWhen
    public var run: String
    public var cwd: String?
    public var timeout: Double?
    public var source: String?
    public var sourceName: String?
    public var sourceTranscript: String?
    public var createdAt: Date
    public var paused: Bool?
    public var due: Date?
    public var last: FleetTriggerRun?
    public var runs: Int?
    /// Whether it is running right now.
    public var running: Bool
    public var sourceCard: SourceCard?

    public init(trigger: FleetTrigger, running: Bool, sourceCard: SourceCard? = nil) {
        self.id = trigger.id; self.name = trigger.name; self.when = trigger.when; self.run = trigger.run
        self.cwd = trigger.cwd; self.timeout = trigger.timeout; self.source = trigger.source
        self.sourceName = trigger.sourceName; self.sourceTranscript = trigger.sourceTranscript
        self.createdAt = trigger.createdAt; self.paused = trigger.paused; self.due = trigger.due
        self.last = trigger.last; self.runs = trigger.runs
        self.running = running; self.sourceCard = sourceCard
    }

    /// The stored trigger, for the engine's own bookkeeping.
    public var trigger: FleetTrigger {
        FleetTrigger(id: id, name: name, when: when, run: run, cwd: cwd, timeout: timeout,
                     source: source, sourceName: sourceName, sourceTranscript: sourceTranscript,
                     createdAt: createdAt, paused: paused, due: due, last: last, runs: runs)
    }
}

/// What has become of the card a trigger was made from.
public struct SourceCard: Codable, Sendable, Equatable {
    /// "board" (still a live card, with `status`), "removed" (in the archive drawer, with `name`),
    /// or "gone".
    public let state: String
    public let name: String?
    public let status: String?
    public init(state: String, name: String? = nil, status: String? = nil) {
        self.state = state; self.name = name; self.status = status
    }
}

/// `GET /fleet-triggers/log?id=&n=` — the tail of a trigger's log.
public struct FleetTriggerLog: Codable, Sendable, Equatable {
    public let log: String
    public init(log: String) { self.log = log }
}
