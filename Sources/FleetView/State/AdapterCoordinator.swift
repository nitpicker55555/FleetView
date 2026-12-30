import FleetViewAgents
import FleetViewAudit
import Foundation

/// The agent on a card that is neither Claude Code nor Codex, and what brings its conversation back.
///
/// Beside `agentKind`, which stays `.unknown` on such a card, and not a new case of it. That enum is
/// in every row of state.json, and `terminals` decodes as one array: a build that does not know the
/// case — the one before this, or this one after an adapter is gone — would fail on the row, take
/// the whole array for missing and save an empty board over it (docs/design/2026-08-19-state-json-wipe.md).
/// A key it does not know, a build passes over. The same goes for what is added here: Optional.
struct AdaptedAgent: Codable, Hashable {
    /// The adapter's id; or, for a CLI that reported itself without one, the name it gave.
    var id: String
    var session: String?
    /// The command the CLI itself gave for coming back. The adapter's template is used without it.
    var resume: [String]?
    /// Where it was started, which is where its conversation is; a card can be moved.
    var cwd: String?
}

extension TerminalSession {
    /// Which agent, as `/state` and the audit log name it; "" for a card that never ran one.
    var agentId: String { adapted?.id ?? agentKind.label }
}

/// Runs the cards whose agent comes from an adapter (Adapters/README.md).
///
/// Everything it knows of such an agent is what the CLI reported (AgentReport) or what is on its
/// screen, once a second, for a CLI that reports nothing. The files and their rules are in
/// FleetViewAgents; this is where they meet a card.
@MainActor
final class AdapterCoordinator {
    private weak var app: AppState?
    private(set) var catalog = AgentCatalog()

    /// An agent running in a card now. In memory: after a relaunch the next report or poll makes it
    /// again, and until then the card has its `adapted` and reads idle, as a Claude card does.
    private struct Life {
        let agent: String
        let since = Date()
        /// It has said what it is doing, so its screen is no longer asked. A report of the session alone
        /// does not count: the hooks of many CLIs know the session and miss how a turn ended.
        var reported = false
        var idlePolls = 0
    }
    private var lives: [UUID: Life] = [:]
    /// The last sequence number accepted, per card and source. Outlives `lives`: what is late is
    /// late whether or not the agent has gone meanwhile.
    private var seen: [UUID: [String: UInt64]] = [:]

    /// The command now running in a card, as its shell reported it.
    ///
    /// Only where there is one is it certain who is in front and who was run by it. After a relaunch
    /// of FleetView it is not, and whoever spoke last has the card: a `claude -p` can take it from
    /// the agent that ran it, and that agent takes it back when it next reports. Held to the first
    /// claim instead, the card would have stayed Claude's for good.
    private struct Launch {
        /// nil when the line names no adapter's CLI — which an alias or a script does not, so an
        /// agent that reports is believed whatever was typed.
        let agent: String?
        let line: String
        let at: Date
        let cwd: String
        /// What the card said before the line took its place; nil once that has been dealt with.
        var prompt: String?
    }
    private var launches: [UUID: Launch] = [:]

    // MARK: - Files

    nonisolated static var usersDir: URL { FV.supportDir.appendingPathComponent("adapters", isDirectory: true) }

    /// In the app bundle, or the checkout's for a binary run out of `.build` (as EditorResources).
    nonisolated static let shippedDir: URL? = {
        var candidates = [Bundle.main.resourceURL?.appendingPathComponent("adapters")].compactMap { $0 }
        if var dir = Bundle.main.executableURL?.deletingLastPathComponent() {
            for _ in 0..<6 {
                candidates.append(dir.appendingPathComponent("Adapters"))
                dir.deleteLastPathComponent()
            }
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }()

    func start(_ app: AppState) {
        self.app = app
        let fm = FileManager.default
        let bin = FV.supportDir.appendingPathComponent("bin", isDirectory: true)
        for d in [bin, Self.usersDir, ShellIntegration.dir] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let reporter = bin.appendingPathComponent("fleetview-agent")
        try? AgentShell.reporter.write(to: reporter, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: reporter.path)
        reload()
    }

    /// For the board drawn from sample data (Snapshot), which starts nothing.
    func useShippedOnly() { catalog = AgentCatalog.load(shipped: Self.shippedDir, users: nil) }

    private var signature: [String] = []

    private func reload() {
        signature = Self.usersSignature()
        catalog = AgentCatalog.load(shipped: Self.shippedDir, users: Self.usersDir)
        for p in catalog.problems { FV.log("adapter \(p.path): \(p.text)") }
        try? AgentShell.zsh(herdrCommands: catalog.herdrCommands)
            .write(to: ShellIntegration.dir.appendingPathComponent("adapters.zsh"), atomically: true, encoding: .utf8)
    }

    /// Names and times of the user's files. Whoever is writing an adapter saves it many times over, and
    /// restarting FleetView for each would be a restart of the board they are working on.
    nonisolated private static func usersSignature() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: usersDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }.map { f in
            let at = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return "\(f.lastPathComponent) \(at?.timeIntervalSince1970 ?? 0)"
        }.sorted()
    }

    /// `GET /adapters`: what is loaded, and what is wrong with what is not.
    func listing() -> Data {
        let rows: [[String: Any]] = catalog.entries.values.sorted { $0.adapter.id < $1.adapter.id }.map { e in
            ["id": e.adapter.id, "name": e.adapter.name, "commands": e.adapter.commands, "path": e.path, "yours": e.isUsers,
             "state": e.adapter.reports.map { "reports (\($0.rawValue))" } ?? "screen"]
        }
        let body: [String: Any] = ["adapters": rows, "problems": catalog.problems.map { ["path": $0.path, "text": $0.text] }]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    // MARK: - What the card's shell and hooks say

    /// Look at a hook event before the card does. True when it is not the card's to act on: Claude or
    /// Codex run *by* the agent in front, inside the same card and so under the same id. Applied,
    /// one `claude -p` from a tool call would make the card Claude's.
    ///
    /// Only under zsh, which says when the agent's own command ends. Elsewhere a life can outlast
    /// its agent, and the Claude started after it would never be heard.
    func intercepts(_ ev: EventWatcher.Event, at i: Int) -> Bool {
        guard let app else { return false }
        let t = app.terminals[i]
        switch ev.event {
        case "ShellCommand":
            lives[t.id] = nil
            launches[t.id] = ev.command.map {
                Launch(agent: catalog.launched(by: $0)?.id, line: $0, at: Date(), cwd: ev.cwd ?? t.cwd, prompt: t.lastPrompt)
            }
            return false
        case "ShellCommandDone":
            launches[t.id] = nil
            if t.adapted != nil, t.status.isAgent { left(t.id) }
            return false
        default:
            return lives[t.id] != nil && ShellIntegration.supportsCurrentShell
        }
    }

    func forget(_ id: UUID) {
        lives[id] = nil
        launches[id] = nil
        seen[id] = nil
    }

    /// The card is no agent's any more, by whatever road (`AppState.enterStatus`).
    func stopped(_ id: UUID) { lives[id] = nil }

    /// Its window and session were closed, so no command of it is running: a reopened card gets a new
    /// shell, whose first report need not come after a command heard from it.
    func closed(_ id: UUID) { launches[id] = nil }

    // MARK: - What the CLI says

    func report(_ r: AgentReport) {
        guard let app, let i = app.terminals.firstIndex(where: { $0.id == r.term }) else { return }
        // herdr's own integrations for the two CLIs FleetView reads for itself.
        guard !AgentAdapter.builtIn.contains(r.agent) else { return }
        let t = app.terminals[i]
        guard t.status.isOpen else { return }
        // The other way round from `intercepts`: this one was run by the agent in front.
        if launches[t.id] != nil,
           let front = lives[t.id]?.agent ?? (t.adapted == nil && t.agentKind != .unknown && t.status.isAgent ? t.agentKind.label : nil),
           front != r.agent {
            FV.log("adapter: \(r.agent) reported from \(t.name), which is \(front)'s — ignored")
            return
        }
        if let seq = r.seq {
            if let last = seen[t.id]?[r.source], seq <= last { return }
            seen[t.id, default: [:]][r.source] = seq
        }
        FV.log("adapter: \(r.agent) term=\(t.name) \(r.released ? "released" : r.state?.rawValue ?? "-") session=\(r.session ?? "-")")
        if r.released {
            if t.adapted?.id == r.agent { left(t.id) }
            return
        }
        take(i, for: r.agent, session: r.session)
        if r.state != nil { lives[t.id]?.reported = true }
        if let argv = r.resume, app.terminals[i].adapted?.resume != argv { app.terminals[i].adapted?.resume = argv }
        if let p = r.prompt.flatMap(PromptText.clean) {
            let line = p.replacingOccurrences(of: "\n", with: " ")
            if app.terminals[i].lastPrompt != line { app.terminals[i].lastPrompt = line }
        }
        if let state = r.state { enter(state, at: i) }
        app.noteHookActivity(at: i)
        app.save()
    }

    /// Text sent into the card from the web or `project-manager`. For a CLI that does not say what it
    /// was asked, this is the only prompt the card can show; one it does say comes after and wins.
    func sent(_ text: String, to id: UUID) {
        guard let app, lives[id] != nil, let i = app.terminals.firstIndex(where: { $0.id == id }),
              app.terminals[i].status != .needsYou,          // an answer, not a prompt
              let p = PromptText.clean(text) else { return }
        app.terminals[i].lastPrompt = p.replacingOccurrences(of: "\n", with: " ")
    }

    private func enter(_ state: AgentReport.State, at i: Int) {
        guard let app else { return }
        let next: TermStatus = switch state { case .working: .working; case .blocked: .needsYou; case .idle: .idle }
        if app.terminals[i].status != next { app.enterStatus(next, at: i) }
    }

    /// The card is this agent's from here on.
    ///
    /// What it held of a Claude or Codex conversation goes: read alongside, the chat, the tree and a
    /// reopen would all answer with the conversation from before. It is not lost, only no longer
    /// this card's; search has it.
    private func take(_ i: Int, for agent: String, session: String?) {
        guard let app else { return }
        var t = app.terminals[i]
        let before = t
        let launch = launches[t.id]
        if lives[t.id]?.agent != agent {
            lives[t.id] = Life(agent: agent)
            // Coming back to the conversation the card had, by the command FleetView typed or the
            // same one typed by hand, keeps what is known of it. Any other start is a new one.
            let known = t.adapted?.id == agent ? t.adapted?.session : nil
            let same = t.adapted?.id == agent
                && (launch == nil || known.map { $0 == session || launch!.line.contains($0) } == true)
            if !same { t.adapted = AdaptedAgent(id: agent, cwd: launch?.cwd ?? t.cwd) }
            // The card shows the command line by now, as for any command; a prompt is what it is for.
            if let prompt = launch?.prompt {
                t.lastPrompt = same ? prompt : ""
                launches[t.id]?.prompt = nil
            }
        }
        if let session, t.adapted?.session != session {
            if t.adapted?.session != nil { t.lastPrompt = "" }     // `/new`, in the same process
            t.adapted?.session = session
            t.adapted?.resume = nil
        }
        t.agentKind = .unknown
        t.sessionId = nil
        t.transcriptPath = nil
        t.subPool = nil
        t.forkedFrom = nil
        guard t != before else { return }
        app.terminals[i] = t
        if before.transcriptPath != nil { app.applyTokenRefresh(t.id, series: [], total: 0) }
        if before.adapted != t.adapted {
            app.audit.emit("fleetview.agent.session_started", categories: ["session"],
                           message: "\(agent) session \(t.adapted?.session?.prefix(12) ?? "started")",
                           target: app.auditTarget(terminal: t.id),
                           data: AuditValue.compact(["source": .string("adapter"),
                                                     "agent.session.id": t.adapted?.session.map { .string($0) }]))
        }
    }

    /// The agent has gone and the shell is back. What resumes it stays on the card.
    private func left(_ id: UUID) {
        lives[id] = nil
        guard let app, let i = app.terminals.firstIndex(where: { $0.id == id }), app.terminals[i].status.isAgent else { return }
        app.enterStatus(.shell, at: i)
        app.save()
    }

    // MARK: - What the screen says

    private struct Look: Sendable {
        let id: UUID
        let session: String
        let agent: String
        let screen: AgentAdapter.Screen?
    }
    private struct Seen: Sendable {
        let look: Look
        /// The card's shell has the terminal, so nothing else is running in it. nil: could not tell.
        let shellInFront: Bool?
        let state: AgentReport.State?
    }
    private var looking = false
    private var ticks = 0
    /// Long enough that `kite --version` is not taken for a conversation.
    private static let settle: TimeInterval = 3

    /// Once a second (`AppState.startPanelWatch`). Nothing is run while no card has such an agent, and
    /// for cards whose agents all report, one `list-panes` every five seconds — that an agent was
    /// killed is the one thing it cannot report.
    func tick() {
        ticks += 1
        if ticks % 3 == 0, Self.usersSignature() != signature { reload() }
        guard let app, !looking, let tmux = app.remote.tmuxPath else { return }
        let now = Date()
        var looks: [Look] = []
        for t in app.terminals where t.status.isOpen {
            let session = RemoteServer.sessionName(for: t.id)
            if let a = t.adapted, t.status.isAgent {
                looks.append(Look(id: t.id, session: session, agent: a.id, screen: lives[t.id]?.reported == true ? nil : catalog[a.id]?.screen))
            } else if let l = launches[t.id], let agent = l.agent, now.timeIntervalSince(l.at) >= Self.settle,
                      let screen = catalog[agent]?.screen {
                looks.append(Look(id: t.id, session: session, agent: agent, screen: screen))
            }
        }
        guard !looks.isEmpty, ticks % 5 == 0 || looks.contains(where: { $0.screen != nil }) else { return }
        looking = true
        DispatchQueue.global(qos: .utility).async { [weak self, looks] in
            let panes = RemoteServer.panes(tmux)
            let found = looks.map { look -> Seen in
                let front = panes[look.session].flatMap { ProcTable.hasTerminal($0.pid) }
                let text = look.screen != nil && front == false ? RemoteServer.capturePane(tmux, session: look.session, lines: 0) : nil
                return Seen(look: look, shellInFront: front, state: text.flatMap { look.screen?.state(of: $0).state })
            }
            Task { @MainActor in
                self?.looking = false
                for s in found { self?.apply(s, asOf: now) }
            }
        }
    }

    private func apply(_ s: Seen, asOf then: Date) {
        guard let app, let i = app.terminals.firstIndex(where: { $0.id == s.look.id }), app.terminals[i].status.isOpen else { return }
        let id = s.look.id
        // Something was typed, or reported, while this was being looked at.
        if let l = launches[id], l.at > then { return }
        if let life = lives[id], life.since > then || life.agent != s.look.agent { return }
        if s.shellInFront == true {
            if app.terminals[i].adapted?.id == s.look.agent { left(id) }
            return
        }
        guard let state = s.state, lives[id]?.reported != true else { return }
        if lives[id] == nil { take(i, for: s.look.agent, session: nil) }
        // A TUI between two frames shows neither spinner nor prompt. Ending a turn takes two looks.
        if state == .idle, app.terminals[i].status == .working {
            lives[id]?.idlePolls += 1
            guard (lives[id]?.idlePolls ?? 0) >= 2 else { return }
        }
        lives[id]?.idlePolls = 0
        let was = app.terminals[i].status
        enter(state, at: i)
        if app.terminals[i].status != was || app.terminals[i].status == .working { app.noteHookActivity(at: i) }
        if app.terminals[i].status != was { app.save() }
    }

    // MARK: - Bringing a conversation back

    /// What to type into a card's fresh shell to go on with its conversation. nil: nothing to go on with.
    func resumeLine(_ t: TerminalSession) -> String? {
        guard let a = t.adapted else { return nil }
        let home = a.cwd ?? t.cwd
        return line(a.resume ?? catalog[a.id]?.resumeArgv(session: a.session, cwd: home), from: home, in: t.cwd)
    }

    /// The same for a copy of the card, where the CLI can branch.
    func forkLine(_ t: TerminalSession) -> String? {
        guard let a = t.adapted else { return nil }
        let home = a.cwd ?? t.cwd
        return line(catalog[a.id]?.forkArgv(session: a.session, cwd: home), from: home, in: t.cwd)
    }

    private func line(_ argv: [String]?, from home: String, in cwd: String) -> String? {
        // Checked again though a report was: `argv` may come from state.json, or have a folder's name in it.
        guard let argv, AgentCommandLine.problem(with: argv) == nil, AgentCommandLine.problem(with: ["cd", home]) == nil else { return nil }
        let typed = AgentCommandLine.line(argv)
        return home == cwd ? typed : "cd \(AgentCommandLine.quoted(home)) && \(typed)"
    }
}
