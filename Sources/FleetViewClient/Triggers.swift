import Foundation

/// Something that will make an agent act later without anyone typing to it — moved here from the
/// server (`Sources/FleetView/Status/AgentTriggers.swift`) so the server encodes `/triggers` and
/// `~/.fleetview/triggers.json` with the very type the app decodes them with. Property names are
/// load-bearing: the persisted file and the wire answer are keyed on them.
///
/// Three sources, because there are three ways it happens on this board:
///  • **cron** — a Claude session's scheduled prompts: `CronCreate`, and the one-shot wakeups behind
///    `/loop` (`ScheduleWakeup`). They live only in the CLI's memory, so the only authority is the
///    CLI itself, which reports them in every Stop hook as `session_crons`.
///  • **background** — work the session left running: background shells, monitors, subagents
///    (same hook, `background_tasks`).
///  • **launchd** — a LaunchAgent whose command line names the terminal.
///
/// Codex CLI has no session scheduler at all, so a Codex card can only ever show the third kind.
public struct AgentTrigger: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case cron, background, launchd }

    public var kind: Kind
    /// The agent's own id for it (what `CronDelete` / `TaskStop` take), or the launchd label.
    public var id: String
    /// Five-field cron, local time. For launchd a `StartCalendarInterval` written the same way, and
    /// several of them joined by `;`.
    public var schedule: String?
    public var recurring: Bool?
    /// What it will say (a cron's prompt), what is running (a task's description), or for launchd
    /// the command it runs.
    public var text: String
    /// Background work: "shell", "monitor", "subagent", … and its state.
    public var taskType: String?
    public var status: String?
    /// A background shell's command line; a LaunchAgent's arguments.
    public var command: String?
    /// launchd `StartInterval`, seconds.
    public var interval: Int?
    /// The LaunchAgent's plist.
    public var path: String?

    public init(kind: Kind, id: String, schedule: String? = nil, recurring: Bool? = nil,
                text: String, taskType: String? = nil, status: String? = nil, command: String? = nil,
                interval: Int? = nil, path: String? = nil) {
        self.kind = kind; self.id = id; self.schedule = schedule; self.recurring = recurring
        self.text = text; self.taskType = taskType; self.status = status; self.command = command
        self.interval = interval; self.path = path
    }

    /// Unique across kinds, for lists and for remembering a cancellation in flight.
    public var key: String { kind.rawValue + ":" + id }

    /// Will it fire at a time (as opposed to when some work ends)?
    public var isTimed: Bool { kind != .background }
}

/// `GET /triggers?id=` — one card's triggers as the answer carries them: the reported trigger plus
/// what the transcript adds (whole prompts, fire counts, next fire). Times are seconds from now /
/// since then, -1 when not applicable, as the rest of the page's times are: the phone's clock is
/// its own.
public struct TriggerList: Codable, Sendable, Equatable {
    public let name: String
    public let agent: String
    public let agentRunning: Bool
    /// Seconds since the agent last reported its triggers, -1 when it has not.
    public let reported: Int
    public let items: [TriggerItem]

    public init(name: String, agent: String, agentRunning: Bool, reported: Int, items: [TriggerItem]) {
        self.name = name; self.agent = agent; self.agentRunning = agentRunning
        self.reported = reported; self.items = items
    }
}

public struct TriggerItem: Codable, Sendable, Equatable, Identifiable {
    public let key: String
    public let kind: String
    public let id: String
    /// The whole prompt when the transcript has it, else the hook's (clipped) one.
    public let text: String
    /// A cancellation was sent and the agent has not carried it out yet.
    public let cancelling: Bool
    /// A one-shot `/loop` wakeup rather than a standing cron.
    public let wakeup: Bool
    public let fires: Int
    /// Seconds since it last fired, -1 if never.
    public let lastFire: Int
    /// Seconds since it was made, -1 if unknown.
    public let created: Int
    /// Seconds until it expires (recurring crons live seven days), -1 if it does not.
    public let expires: Int
    /// Seconds until its next fire, -1 if none is scheduled.
    public let next: Int
    /// How late after its slot it actually fires, seconds.
    public let lag: Int
    public let schedule: String?
    public let shape: TriggerShape?
    public let recurring: Bool?
    /// Why a wakeup was scheduled.
    public let reason: String?
    public let type: String?
    public let status: String?
    public let command: String?
    public let interval: Int?
    public let path: String?

    public init(key: String, kind: String, id: String, text: String, cancelling: Bool = false,
                wakeup: Bool = false, fires: Int = 0, lastFire: Int = -1, created: Int = -1,
                expires: Int = -1, next: Int = -1, lag: Int = 0, schedule: String? = nil,
                shape: TriggerShape? = nil, recurring: Bool? = nil, reason: String? = nil,
                type: String? = nil, status: String? = nil, command: String? = nil,
                interval: Int? = nil, path: String? = nil) {
        self.key = key; self.kind = kind; self.id = id; self.text = text; self.cancelling = cancelling
        self.wakeup = wakeup; self.fires = fires; self.lastFire = lastFire; self.created = created
        self.expires = expires; self.next = next; self.lag = lag; self.schedule = schedule
        self.shape = shape; self.recurring = recurring; self.reason = reason; self.type = type
        self.status = status; self.command = command; self.interval = interval; self.path = path
    }
}

/// The schedule in words, as the panel says it (`{"k":"daily","h":9,"m":30}` and friends). A flat
/// object on the wire with `k` naming the shape and the rest of the keys varying by kind — `m` is a
/// list for `hourly` but a minute for `daily` — so it is a hand-rolled Codable rather than a
/// synthesized one.
public enum TriggerShape: Codable, Sendable, Equatable {
    case every(Int)                 // every N minutes
    case hourly([Int])              // at these minutes past every hour
    case daily(h: Int, m: Int)
    case weekdays(h: Int, m: Int)
    case once(mo: Int, d: Int, h: Int, m: Int)

    private enum Key: String, CodingKey { case k, n, m, h, d, mo }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .every(let n): try c.encode("every", forKey: .k); try c.encode(n, forKey: .n)
        case .hourly(let m): try c.encode("hourly", forKey: .k); try c.encode(m, forKey: .m)
        case .daily(let h, let m): try c.encode("daily", forKey: .k); try c.encode(h, forKey: .h); try c.encode(m, forKey: .m)
        case .weekdays(let h, let m): try c.encode("weekdays", forKey: .k); try c.encode(h, forKey: .h); try c.encode(m, forKey: .m)
        case .once(let mo, let d, let h, let m):
            try c.encode("once", forKey: .k)
            try c.encode(mo, forKey: .mo); try c.encode(d, forKey: .d)
            try c.encode(h, forKey: .h); try c.encode(m, forKey: .m)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .k) {
        case "every": self = .every(try c.decode(Int.self, forKey: .n))
        case "hourly": self = .hourly(try c.decode([Int].self, forKey: .m))
        case "daily": self = .daily(h: try c.decode(Int.self, forKey: .h), m: try c.decode(Int.self, forKey: .m))
        case "weekdays": self = .weekdays(h: try c.decode(Int.self, forKey: .h), m: try c.decode(Int.self, forKey: .m))
        case "once":
            self = .once(mo: try c.decode(Int.self, forKey: .mo), d: try c.decode(Int.self, forKey: .d),
                         h: try c.decode(Int.self, forKey: .h), m: try c.decode(Int.self, forKey: .m))
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown shape"))
        }
    }
}
