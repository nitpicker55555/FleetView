import Foundation

/// One agent CLI, described as data: `Adapters/<id>.json`, or `~/.fleetview/adapters/<id>.json` for
/// one of your own. Adapters/README.md is the guide; this is what holds a file to it.
///
/// Claude Code and Codex are not adapters. FleetView reads their transcripts — chat, search, branches,
/// token counts, commits — and that is code, in the app. An adapter is everything a card needs
/// *without* reading a transcript: that this CLI is an agent, what it is doing, and how its
/// conversation comes back. It is data so that supporting another CLI is one file somebody who has
/// that CLI can write and check, and cannot break the two built-in ones.
public struct AgentAdapter: Codable, Equatable, Sendable {
    public static let schema = 1

    public var schema: Int
    /// What `/state`, the audit log and state.json call it. Never change one that has shipped: cards
    /// on people's boards are filed under it.
    public var id: String
    public var name: String
    public var homepage: String?
    /// The words that start it, as typed: `mycli`, never a path.
    public var commands: [String]
    /// The CLI says what it is doing, in one of these dialects (see AgentReport).
    public var reports: Dialect?
    /// It says nothing, and is read off its screen.
    public var screen: Screen?
    /// What brings a conversation back, one argument per element, with `{session}` and `{cwd}`
    /// filled in. A command the CLI itself reported wins over this one.
    public var resume: [String]?
    /// The same for a branch of it — what duplicating the card types.
    public var fork: [String]?
    /// Arguments that make it a command rather than a conversation: `--version`, `login`, `exec`.
    public var oneShot: [String]?
    public var color: Ink?
    /// The mark itself (AgentIcon). Without one it is the name's first letter in a box.
    public var icon: String?

    public enum Dialect: String, Codable, Sendable {
        /// `~/.fleetview/bin/fleetview-agent report …`, given that `FLEETVIEW_TERM_ID` is set.
        case fleetview
        /// `$HERDR_BIN_PATH pane report-agent …`, which some CLIs already speak. FleetView then
        /// stands in for herdr towards this CLI, and only while it runs (see AgentShell).
        case herdr
    }

    /// The mark's colour. Identity only — it never colours a card.
    public struct Ink: Codable, Equatable, Sendable {
        public var light: String
        public var dark: String
    }

    /// Regular expressions over the bottom of the screen, ICU syntax, `^`/`$` at every line. Blocked
    /// is asked first: a question drawn under a spinner is still a question. Neither means idle.
    public struct Screen: Codable, Equatable, Sendable {
        public var blocked: [String]?
        public var working: [String]?
        /// How many lines from the bottom to look at, blank ones at the end not counted.
        public var lines: Int?

        public static let defaultLines = 15

        public init(blocked: [String]? = nil, working: [String]? = nil, lines: Int? = nil) {
            self.blocked = blocked; self.working = working; self.lines = lines
        }

        /// What the screen says, and the rule that said it (nil: none did, so idle).
        public func state(of text: String) -> (state: AgentReport.State, rule: String?) {
            var rows = text.components(separatedBy: "\n")
            while let last = rows.last, last.allSatisfy(\.isWhitespace) { rows.removeLast() }
            let bottom = rows.suffix(lines ?? Self.defaultLines).joined(separator: "\n")
            for (state, rules) in [(AgentReport.State.blocked, blocked ?? []), (.working, working ?? [])] {
                if let hit = rules.first(where: { Self.matches($0, bottom) }) { return (state, hit) }
            }
            return (.idle, nil)
        }

        static func compile(_ rule: String) -> NSRegularExpression? {
            lock.lock(); defer { lock.unlock() }
            if let hit = compiled[rule] { return hit }
            let made = try? NSRegularExpression(pattern: rule, options: [.anchorsMatchLines])
            compiled[rule] = made
            return made
        }
        // Asked once a second for every card read this way.
        private static let lock = NSLock()
        nonisolated(unsafe) private static var compiled: [String: NSRegularExpression] = [:]

        static func matches(_ rule: String, _ text: String) -> Bool {
            compile(rule)?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
    }

    // MARK: - Commands

    public func resumeArgv(session: String?, cwd: String) -> [String]? { Self.fill(resume, session, cwd) }
    public func forkArgv(session: String?, cwd: String) -> [String]? { Self.fill(fork, session, cwd) }

    /// nil when there is no template, or it needs a session nobody has named.
    private static func fill(_ template: [String]?, _ session: String?, _ cwd: String) -> [String]? {
        guard let template else { return nil }
        if session == nil, template.contains(where: { $0.contains("{session}") }) { return nil }
        // One pass over the template, so a folder called "{session}" is not filled in a second time.
        return template.map { word in
            var out = "", rest = Substring(word)
            while let open = rest.firstIndex(of: "{") {
                out += rest[..<open]
                rest = rest[open...]
                if rest.hasPrefix("{session}") { out += session ?? ""; rest = rest.dropFirst(9) }
                else if rest.hasPrefix("{cwd}") { out += cwd; rest = rest.dropFirst(5) }
                else { out += "{"; rest = rest.dropFirst() }
            }
            return out + rest
        }
    }

    // MARK: - Reading one

    /// The agents FleetView knows without an adapter, and the names it uses for having none.
    public static let builtIn: Set<String> = ["claude", "codex", "sp-claude", "sp-codex", "shell", "unknown"]

    /// Commands that run all sorts of things. As an adapter's they would make an agent of every script.
    static let tooGeneral: Set<String> = [
        "bash", "zsh", "sh", "fish", "node", "deno", "bun", "bunx", "npx", "npm", "pnpm", "yarn", "python", "python3",
        "uv", "uvx", "pipx", "poetry", "ruby", "go", "cargo", "java", "docker", "ssh", "tmux", "screen", "sudo", "env",
        "exec", "time", "nohup", "command", "cd", "make", "git",
    ]

    /// An adapter from its file, or everything wrong with it — all at once, because the reader is
    /// somebody writing one. Unknown keys are errors: a misspelt `"command"` would otherwise be an
    /// adapter that quietly never matches anything.
    public static func read(_ data: Data) -> (adapter: AgentAdapter?, problems: [String]) {
        let raw: Any
        do { raw = try JSONSerialization.jsonObject(with: data) } catch {
            let why = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String
            return (nil, ["not valid JSON: \(why ?? error.localizedDescription)"])
        }
        guard let obj = raw as? [String: Any] else { return (nil, ["the file must hold one JSON object"]) }
        if let v = obj["schema"] as? Int, v > schema {
            return (nil, ["schema \(v) is newer than this FleetView reads (\(schema))"])
        }
        var problems = strays(in: obj, allowed: ["schema", "id", "name", "homepage", "commands", "reports", "screen",
                                                 "resume", "fork", "oneShot", "color", "icon"], at: "")
        if let s = obj["screen"] as? [String: Any] {
            problems += strays(in: s, allowed: ["blocked", "working", "lines"], at: "screen.")
        }
        do {
            let adapter = try JSONDecoder().decode(AgentAdapter.self, from: data)
            problems += adapter.problems
            return (problems.isEmpty ? adapter : nil, problems)
        } catch let e as DecodingError {
            return (nil, problems + [say(e)])
        } catch {
            return (nil, problems + [error.localizedDescription])
        }
    }

    private static func strays(in obj: [String: Any], allowed: Set<String>, at prefix: String) -> [String] {
        Set(obj.keys).subtracting(allowed).sorted().map { "unknown key \"\(prefix)\($0)\"" }
    }

    private static func say(_ e: DecodingError) -> String {
        func at(_ c: DecodingError.Context) -> String {
            c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch e {
        case .keyNotFound(let k, let c): return "\"\((c.codingPath + [k]).map(\.stringValue).joined(separator: "."))\" is missing"
        case .typeMismatch(let t, let c), .valueNotFound(let t, let c): return "\"\(at(c))\" must be \(t)"
        case .dataCorrupted(let c): return "\"\(at(c))\": \(c.debugDescription)"
        @unknown default: return "\(e)"
        }
    }

    /// Everything wrong with it, in words its author can act on.
    var problems: [String] {
        var out: [String] = []
        if schema != Self.schema { out.append("\"schema\" must be \(Self.schema)") }
        if !Self.isId(id) { out.append("\"id\" must be 1–32 of a–z, 0–9, \".\", \"_\", \"-\", starting with a letter or digit") }
        if Self.builtIn.contains(id) { out.append("\"\(id)\" is built into FleetView") }
        if name.isEmpty || name.count > 40 || AgentCommandLine.hasControls(name) { out.append("\"name\" must be 1–40 printable characters") }

        if commands.isEmpty { out.append("\"commands\" needs at least one word that starts the CLI") }
        for c in commands {
            if !AgentCommandLine.isPlainWord(c) { out.append("command \"\(c)\" must be one plain word, not a path or a command line") }
            else if Self.builtIn.contains(c) { out.append("command \"\(c)\" belongs to an agent built into FleetView") }
            else if Self.tooGeneral.contains(c) { out.append("command \"\(c)\" runs all sorts of things; name the CLI itself") }
        }

        if reports == nil, screen == nil {
            out.append("give \"reports\" or \"screen\": with neither, a card cannot say what the agent is doing")
        }
        if let s = screen {
            if (s.blocked ?? []).isEmpty, (s.working ?? []).isEmpty { out.append("\"screen\" has no rules") }
            if let n = s.lines, !(1...60).contains(n) { out.append("\"screen.lines\" must be 1–60") }
            for rule in (s.blocked ?? []) + (s.working ?? []) {
                if Screen.compile(rule) == nil { out.append("screen rule \"\(rule)\" is not a regular expression") }
                else if Screen.matches(rule, "") { out.append("screen rule \"\(rule)\" matches an empty screen") }
            }
        }

        for (key, argv) in [("resume", resume), ("fork", fork)] {
            guard let argv else { continue }
            if let why = AgentCommandLine.problem(with: argv) { out.append("\"\(key)\" \(why)") }
            for word in argv {
                let rest = word.replacingOccurrences(of: "{session}", with: "").replacingOccurrences(of: "{cwd}", with: "")
                if rest.contains("{") || rest.contains("}") {
                    out.append("\"\(key)\" has \"\(word)\"; only {session} and {cwd} are filled in")
                }
            }
        }
        // Without it, "duplicate" would branch whatever the CLI happens to think is the latest.
        if let fork, !fork.contains(where: { $0.contains("{session}") }) { out.append("\"fork\" must name the {session} it branches") }

        for hex in [color?.light, color?.dark].compactMap({ $0 })
        where hex.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) == nil {
            out.append("colour \"\(hex)\" must be #RRGGBB")
        }
        if let icon, let why = AgentIcon.problem(with: icon) { out.append("\"icon\" \(why)") }
        return out
    }

    public static func isId(_ s: String) -> Bool {
        s.range(of: "^[a-z0-9][a-z0-9._-]{0,31}$", options: .regularExpression) != nil
    }
}
