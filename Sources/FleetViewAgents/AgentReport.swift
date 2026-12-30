import Foundation

/// What an agent CLI said about itself, to the card it runs in.
///
/// It says it by running a program that `AgentShell.reporter` writes, which only drops its own
/// arguments into the events folder; all the reading is here. Two dialects:
///
///     fleetview-agent report --agent ID --state working|blocked|idle
///                            [--session ID] [--prompt TEXT] [--message TEXT] [--seq N] [-- RESUME…]
///     fleetview-agent release --agent ID
///
/// and herdr's, for the CLIs that already speak it (https://herdr.dev/tui/docs/add-herdr-support/):
///
///     … pane report-agent PANE --source S --agent A --state idle|working|blocked|unknown
///                         [--message TEXT] [--seq N] [--agent-session-id ID] [-- RESUME…]
///     … pane report-agent-session PANE --source S --agent A [--agent-session-id ID] [-- RESUME…]
///     … pane release-agent PANE --source S --agent A [--seq N]
public struct AgentReport: Equatable, Sendable {
    public enum State: String, Sendable { case idle, working, blocked }

    public var term: UUID
    public var agent: String
    /// Whose sequence numbers these are.
    public var source: String
    /// nil: this report is about something else and the state stands.
    public var state: State?
    /// The CLI is gone from the card.
    public var released = false
    public var session: String?
    public var resume: [String]?
    public var prompt: String?
    public var message: String?
    /// Reports are separate processes and can land out of order. One not above the last is stale.
    public var seq: UInt64?

    public struct Refused: Error, Equatable, CustomStringConvertible {
        public let description: String
        init(_ s: String) { description = s }
    }

    public static let maxBytes = 65536

    /// A dropped file: the card's id and then the arguments, each ended by a NUL — the one byte an
    /// argument cannot hold, which is what spares the script any quoting. nil for a herdr command
    /// that is understood and asks nothing of a card.
    public static func parse(_ data: Data) throws -> AgentReport? {
        guard data.count <= maxBytes else { throw Refused("over \(maxBytes) bytes") }
        guard data.last == 0 else { throw Refused("cut short") }
        var fields = data.dropLast().split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        let first = fields.removeFirst()
        guard let term = UUID(uuidString: first) else { throw Refused("no card \"\(first)\"") }

        var herdr = false, verb = fields.first ?? ""
        fields = Array(fields.dropFirst())
        if verb == "pane" {
            herdr = true
            verb = fields.first ?? ""
            fields = Array(fields.dropFirst(2))        // the verb, and the pane, which is `term`
            if verb == "report-metadata" { return nil }
        }
        guard herdr ? ["report-agent", "report-agent-session", "release-agent"].contains(verb)
                    : ["report", "release"].contains(verb) else { throw Refused("unknown command \"\(verb)\"") }

        var options: [String: String] = [:], resume: [String]?
        var i = 0
        while i < fields.count {
            let f = fields[i]
            if f == "--" { resume = Array(fields[(i + 1)...]); break }
            guard f.hasPrefix("--") else { throw Refused("stray argument \"\(f)\"") }
            if let eq = f.firstIndex(of: "=") {
                options[String(f[f.index(f.startIndex, offsetBy: 2)..<eq])] = String(f[f.index(after: eq)...])
                i += 1
            } else {
                guard i + 1 < fields.count, fields[i + 1] != "--" else { throw Refused("\(f) has no value") }
                options[String(f.dropFirst(2))] = fields[i + 1]
                i += 2
            }
        }

        guard let label = options["agent"] else { throw Refused("--agent is missing") }
        // herdr's label is for people, "Kiro CLI"; an id is not.
        let agent = label.lowercased().replacingOccurrences(of: " ", with: "-")
        guard AgentAdapter.isId(agent) else { throw Refused("--agent \"\(label)\" is not a usable id") }
        var out = AgentReport(term: term, agent: agent, source: options["source"] ?? agent)

        if let s = options["seq"] {
            guard let n = UInt64(s) else { throw Refused("--seq \"\(s)\" is not a number") }
            out.seq = n
        }
        if verb.hasPrefix("release") { out.released = true; return out }

        if let s = options["state"] {
            if let known = State(rawValue: s) { out.state = known }
            else if !(herdr && s == "unknown") { throw Refused("--state \"\(s)\" is not working, blocked or idle") }
        } else if verb == "report-agent" {
            throw Refused("--state is missing")
        }
        if let s = options[herdr ? "agent-session-id" : "session"], !s.isEmpty {
            // It is typed after `--resume`: one that begins with a dash would be read as an option.
            guard s.utf8.count <= 512, !s.hasPrefix("-"), !AgentCommandLine.hasControls(s) else { throw Refused("the session id is unusable") }
            out.session = s
        }
        if let argv = resume, !argv.isEmpty {
            if let why = AgentCommandLine.problem(with: argv) { throw Refused("the resume command \(why)") }
            out.resume = argv
        }
        out.prompt = options["prompt"]
        out.message = options["message"]
        return out
    }
}
