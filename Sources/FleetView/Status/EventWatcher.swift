import FleetViewAgents
import FleetViewAudit
import FleetViewFiles
import Foundation

/// Watches ~/.fleetview/events for hook event files dropped by hook.sh (atomic writes),
/// parses them, and delivers extracted (Sendable) fields. A simple timer poll keeps the
/// code trivial and reliable — events are infrequent (one per prompt / turn).
final class EventWatcher {
    struct Event: Sendable {
        let event: String
        let term: String
        let sessionId: String?
        /// Where the transcript really is (`AgentHome.canonical`), not the path as reported: under
        /// sub-pool that runs through a temp dir which is gone once the session ends.
        let transcriptPath: String?
        /// The home of the agent behind the event, read off the path *as reported* — the one thing
        /// that tells `sp-claude` from `claude` when both file into the same folder.
        let reporter: AgentHome?
        let cwd: String?
        let prompt: String?
        let message: String?
        let source: String?     // SessionStart: "startup" | "resume" | "compact" | "clear"
        let command: String?    // ShellCommand: the shell command line

        // The hook script forwards the agent's raw payload verbatim, so these have always been in
        // the pipeline — they were simply discarded here. They are what lets the panel archive say
        // which conversation wrote a given version, with no change to hook.sh at all.
        let toolName: String?
        /// Decided at parse time: `tool_input` is a `[String: Any]` and so not `Sendable`, and this
        /// is the only question anyone asks of it.
        let writesPanel: Bool
        /// Files this tool call is about to write (absolute), for the file window's "who changed it".
        /// Read at parse time for the same reason as `writesPanel`.
        let writtenPaths: [String]

        /// ShellCommand pairing: a command reports itself when it starts and again when it ends.
        let cmdId: String?
        let exitCode: Int?
        let durationMs: Int?
        let tty: String?
        let pid: Int?
        /// `claude` reports its own command line so that starting an agent is audited, but its
        /// status is owned by its hooks — this flag keeps the card from being dragged to "shell".
        let quiet: Bool

        /// Stop: what the session has scheduled and what it left running (see AgentTrigger). nil
        /// when the payload does not say, which is not the same as saying "nothing".
        let crons: [AgentTrigger]?
        let background: [AgentTrigger]?
    }

    private let dir: URL
    private let queue = DispatchQueue(label: "fleetview.events")
    private var timer: DispatchSourceTimer?
    var onEvent: ((Event) -> Void)?
    /// What a CLI with an adapter said of itself (`*.agent` files, see AgentReport).
    var onReport: ((AgentReport) -> Void)?

    init() {
        dir = FV.supportDir.appendingPathComponent("events", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.12)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private func scan() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return }

        // Both kinds in one queue: a command starting and its agent's first report must stay in order.
        let jsons = files.filter { $0.pathExtension == "json" || $0.pathExtension == "agent" }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }

        for f in jsons {
            defer { try? fm.removeItem(at: f) }
            if f.pathExtension == "agent" {
                do {
                    if let r = try AgentReport.parse(Data(contentsOf: f)) { onReport?(r) }
                } catch { FV.log("adapter: a report was refused — \(error)") }
                continue
            }
            guard let data = try? Data(contentsOf: f),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = obj["event"] as? String,
                  let term = obj["term"] as? String else { continue }
            let p = (obj["payload"] as? [String: Any]) ?? [:]
            let reported = p["transcript_path"] as? String
            let ev = Event(event: event,
                           term: term,
                           sessionId: p["session_id"] as? String,
                           transcriptPath: reported.map(AgentHome.canonical),
                           reporter: reported.flatMap(AgentHome.reporting),
                           cwd: p["cwd"] as? String,
                           prompt: p["prompt"] as? String,
                           message: p["message"] as? String,
                           source: p["source"] as? String,
                           command: p["command"] as? String,
                           toolName: p["tool_name"] as? String,
                           writesPanel: PanelToolMatcher.isPanelWrite(
                               tool: p["tool_name"] as? String,
                               input: p["tool_input"] as? [String: Any],
                               panelPath: FV.panelHTML.path),
                           writtenPaths: event == "PreToolUse"
                               ? EditedPaths.paths(tool: p["tool_name"] as? String, input: p["tool_input"] as? [String: Any],
                                                   cwd: p["cwd"] as? String)
                               : [],
                           cmdId: p["cmd_id"] as? String,
                           exitCode: p["exit_code"].flatMap { $0 as? Int ?? Int("\($0)") },
                           durationMs: p["duration_ms"].flatMap { $0 as? Int ?? Int("\($0)") },
                           tty: p["tty"] as? String,
                           pid: p["pid"].flatMap { $0 as? Int ?? Int("\($0)") },
                           quiet: (p["quiet"] as? String).map { !$0.isEmpty } ?? false,
                           crons: AgentTrigger.crons(fromStop: p),
                           background: AgentTrigger.background(fromStop: p))
            onEvent?(ev)
        }
    }
}
