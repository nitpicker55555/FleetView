import FleetViewFiles
import AppKit
import FleetViewAgents
import FleetViewAudit
import SwiftUI

/// Single source of truth for the dashboard. Owns terminal window controllers (runtime,
/// not persisted) and the persisted projects/terminals/clusters.
@MainActor
final class AppState: ObservableObject {
    @Published var projects: [Project] = [] { didSet { archivedCounts.removeAll() } }
    // Structural writes still publish to the whole app. Live figures have much
    // narrower readers, so the two update paths below write the same storage
    // directly and notify only the affected card and project.
    private var terminalRows: [TerminalSession] = []
    var terminals: [TerminalSession] {
        get { terminalRows }
        set {
            objectWillChange.send()
            terminalRows = newValue
        }
    }
    let boardScroll = BoardScroll()
    private var figureSignals: [UUID: FigureSignal] = [:]

    func figures(for id: UUID) -> FigureSignal {
        if let signal = figureSignals[id] { return signal }
        let signal = FigureSignal()
        figureSignals[id] = signal
        return signal
    }

    private func figuresChanged(_ id: UUID) {
        guard let signal = figureSignals[id] else { return }
        if !boardScroll.deferDisplay(of: signal, draw: { signal.objectWillChange.send() }) {
            signal.objectWillChange.send()
        }
    }
    /// Terminals that have been removed, newest first. The board forgets a card the moment it is
    /// removed; this is what remembers the name, uuid and session it had (see `TerminalArchive`).
    @Published var terminalArchive: [TerminalArchive] = [] { didSet { archivedCounts.removeAll() } }
    /// Every folder that has been a project here and when it was last used, kept after it leaves
    /// the board — what the toolbar's recent-projects menu lists (see `RecentProject`).
    @Published var recentProjects: [RecentProject] = []
    /// The highest default number each project name has handed out (`<name>-<n>`). Stored rather
    /// than recounted, because what is on the board and in the drawer is not the whole history:
    /// the drawer keeps no shell-only card and only so many per project, and a count of either
    /// started again at 1 once they emptied — eight different cards were called FleetView-2.
    var terminalNumbers: [String: Int] = [:]
    @Published var clusters: [Cluster] = []
    @Published var selectedProjectId: UUID? = nil   // nil == All Projects
    @Published var sidebarWidth: Double = 236
    /// The sidebar is folded away and the board has the whole window (`DashboardView`). Kept
    /// across a relaunch: it is a way of using the window, not a passing look.
    @Published var sidebarHidden: Bool = false

    // Sidebar sections
    @Published var notes: [Note] = []
    @Published var tasksCollapsed: Bool = false
    @Published var notesCollapsed: Bool = false
    /// Show only marked terminals on the board and in the sidebar. A focus filter, not a mode: it
    /// hides cards, never touches the mark itself, and every count outside the filtered lists still
    /// speaks for the whole fleet — a fleet that is quietly half-hidden is worse than no filter.
    @Published var showOnlyMarked: Bool = false

    /// Whether the RECENTLY USED strip is on. Defaults to on, and the toggle for it lives in the
    /// toolbar rather than on the strip itself — a control inside the thing it hides leaves no way
    /// back once it has hidden it.
    @Published var showRecentStrip: Bool = true

    /// Projects whose section is folded shut on the board.
    ///
    /// Held here as a set of ids rather than as a field on `Project`, because `Project` is decoded
    /// from `state.json` and Swift's synthesized decoder does not fall back to a property's default
    /// value for a missing key — it throws. A new non-optional field on `Project` would therefore
    /// fail the whole `Persisted` decode against every state.json already on disk, and `load()`
    /// returns empty-handed on a decode failure: the entire board, gone on the next launch. The
    /// optional-field-on-Persisted shape below is what the rest of the settings use for the same
    /// reason.
    @Published var collapsedProjects: Set<UUID> = []

    /// Close every terminal when FleetView quits. Off by default, and deliberately so: sessions
    /// outliving the app is what lets a long run keep going while FleetView is updated or relaunched
    /// (see `reconnectLiveTerminals`). Turning it on makes quitting mean "stop the fleet too".
    @Published var closeTerminalsOnQuit: Bool = false
    /// Only the terminal window in front stays on screen; every other one is hidden as soon as
    /// another window of this app comes to the front (see `hideTerminalWindows(except:)`). On by
    /// default, off from the gear menu. Stored only when off.
    @Published private(set) var autoHideTerminals: Bool = true

    /// Point size for terminal windows. One size for the fleet rather than one per window: cards are
    /// opened and closed constantly, so a size that lived on the window would have to be re-chosen
    /// every time — "how big is terminal text on this Mac" is a preference, not a property of a
    /// session. Pinching one window therefore settles it for all of them (on gesture end, so the
    /// other windows are not resized once per frame) and for every terminal opened afterwards.
    @Published var terminalFontSize: Double = TerminalWindowController.defaultFontSize

    /// Set once the app is tearing down. Terminal windows disappearing during a quit must not be
    /// read as the user closing a terminal, which now kills the session behind it — that would make
    /// every quit a fleet-wide kill regardless of the setting above.
    var isQuitting = false

    // Per-terminal cumulative new-token curve, rebuilt from transcripts (not persisted — recomputed).
    private(set) var tokenSeries: [UUID: [TokenSample]] = [:]
    private var lastParsedTranscriptSize: [UUID: Int] = [:]
    private var lastTokenRefreshAt: [UUID: Date] = [:]

    // Sidebar → dashboard focus: highlight (not raise) the matching card/cluster.
    @Published var highlightedTerminalId: UUID?
    @Published var highlightedClusterId: UUID?
    @Published var scrollToId: UUID?

    private var controllers: [UUID: TerminalHost] = [:]
    private var cascadePoint = NSPoint(x: 60, y: 60)
    /// Where each hidden terminal's window was, to put it back there (`showTerminal`).
    private var hiddenFrames: [UUID: NSRect] = [:]
    var hookPort: Int? = nil

    /// Serves terminals to other devices over the LAN (tmux + ttyd). Terminals run under tmux only
    /// when this is available; otherwise they fall back to a plain shell and remote access is off.
    let remote = RemoteServer()

    /// Serves the web dashboard (a mirror of this window, viewable + interactive from any device).
    let web = WebServer()

    /// FleetView's project manager: the card kept running in the column at the board's right edge.
    let pm = PMCoordinator()
    /// Cards whose agent is neither Claude nor Codex but one with an adapter.
    let adapters = AdapterCoordinator()
    /// Prompts an Escape cut off before they were answered, taken back out of the agent's composer
    /// (`RemoteServer.reclaimComposer`) and offered to the web's composer instead. Until the card's
    /// next prompt, or ten minutes.
    var returnedPrompts: [UUID: (text: String, at: Date)] = [:]
    /// Whether that column is shown. A look, kept per Mac rather than in state.json.
    @Published var pmDockShown: Bool = UserDefaults.standard.object(forKey: "pmDockShown") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pmDockShown, forKey: "pmDockShown") }
    }

    // MARK: - Session tree (desktop panel)

    @Published var treePanelTerminalId: UUID?
    @Published var treePanelWidth: Double = 460

    // MARK: - Triggers (see AppState+Triggers)

    /// What each terminal's agent last said it has scheduled or left running, from its Stop hook.
    @Published var triggerReports: [UUID: TriggerReport] = [:]
    /// The triggers FleetView itself runs, as the engine last published them (see FleetTriggers).
    @Published var fleetTriggers: [FleetTriggerStatus] = []
    /// LaunchAgents that name a terminal, from the last look at ~/Library/LaunchAgents.
    @Published var launchdTriggers: [UUID: [AgentTrigger]] = [:]
    /// Cancellations sent to an agent and not yet carried out, by `terminal/trigger key`.
    @Published var triggerCancels: [String: Date] = [:]
    @Published var triggersPanelTerminalId: UUID?

    // MARK: - Fresh changes

    /// When each terminal's last run ended by going back to idle. Kept only in memory: it drives the
    /// few seconds a card that just finished stays tinted, and after a relaunch nothing is fresh.
    @Published var runEndedAt: [UUID: Date] = [:]
    /// How many commits each card on the board has made, for the git chip on its card
    /// (AppState+Commits). Absent for a card that has made none.
    @Published var cardCommitCounts: [UUID: Int] = [:]
    /// How many files each card's agent wrote that are still uncommitted (AppState+Commits).
    @Published var cardUncommittedCounts: [UUID: Int] = [:]
    var commitCountWork: DispatchWorkItem?
    /// When an agent CLI was last started in each terminal, and the command line that started it,
    /// from the shell's report. Only rollouts written since then — or the one it was told to resume
    /// — can be that agent's (see `transcriptPath(for:)`). Memory only: after a relaunch the agents'
    /// files already exist and are found the usual way.
    var agentStarted: [UUID: (at: Date, command: String, cwd: String, cmdID: String?)] = [:]
    /// How long a change counts as fresh: a run that started this recently draws in the strong
    /// primary tone, one that ended this recently in the tertiary container, then both settle.
    /// Terminals start and stop on their own (hooks, auto-recover, scheduled pings), and a
    /// one-off animation is missed by anyone not looking at that moment; this is long enough to
    /// catch with a glance and short enough not to become a second state to read.
    static let freshFor: TimeInterval = 10
    /// How soon after a run stops a new one carries on its clock instead of starting from zero.
    /// An interrupted turn comes straight back — Esc and "继续" by hand or by the auto-recover
    /// daemon, a Codex retry, a status that dips to idle between two hooks — and each of those used
    /// to put the card's clock back to 0:00 in the middle of what was one piece of work.
    static let resumeWindow: TimeInterval = 20
    /// The run each terminal last finished, while a new one may still pick it up (`resumeWindow`).
    /// Memory only, like `runEndedAt`.
    private var lastFinishedRun: [UUID: (start: Date, end: Date)] = [:]
    let treeModel = SessionTreeModel()

    // MARK: - Conversation search (⌘K)

    @Published var searchOpen = false
    let searchModel = SearchModel()

    /// The centred dialog that is up, if any (see DialogHost).
    @Published var dialog: AppDialog?

    /// Offers a newer release when there is one (see UpdateCheck).
    let updates = UpdateCheck()

    // MARK: - Other FleetViews on the LAN
    //
    // Discovery lives in `peerFleet`; the two bits the content column switches on live here, because
    // a change published by a sub-object does not redraw a view observing AppState.

    let peerFleet = PeerFleet()
    /// nil == this Mac's own board. Set to a peer and the content column shows that machine.
    @Published var peerSelected: Peer?
    @Published var peerStripVisible = false
    /// Other machines' notes, mirrored into the sidebar list. Not persisted: they belong to those
    /// machines, and a copy surviving a relaunch would go on claiming to be current long after the
    /// machine it came from had been closed.
    @Published var peerNotes: [MirroredNote] = []
    @Published var peerNotesLoading = false
    /// The selected peer's terminals, so the sidebar's TASKS list can show that machine's work
    /// while you are looking at it. Only ever the one being viewed — holding every peer's would
    /// mean polling machines nobody is looking at.
    @Published var peerTerminals: [PeerTerminal] = []

    /// Open the switcher, scanning the first time. Deliberately not on a timer: sweeping ~760
    /// addresses in the background forever is how an app ends up looking like a port scanner.
    func togglePeerStrip() {
        peerStripVisible.toggle()
        if !peerStripVisible { peerSelected = nil; return }
        guard !peerFleet.scanned else { return }
        Task { await rescanPeers() }
    }

    func rescanPeers() async {
        let live = await peerFleet.scan()
        // A peer that went away — laptop closed, FleetView quit — must not stay selected showing a
        // page that will never load again. One that only moved — a new lease, the tailnet down — is
        // followed to its new address; while the old one still answers it is left alone, since
        // changing it would reload the page under whatever is open there.
        if let sel = peerSelected {
            let now = live.first { $0.sameBoard(as: sel) }
            if now == nil || (now?.host != sel.host && now?.also.contains(sel.host) == false) { peerSelected = now }
        }
        await refreshPeerNotes()
    }

    /// Pull every known peer's notes into the sidebar list.
    ///
    /// Separate from the scan so it can be repeated cheaply: re-reading a handful of `/state`
    /// responses costs nothing next to sweeping a subnet, and notes are the part that actually
    /// changes while you work. Peers found in an earlier scan are reused, so the sidebar's refresh
    /// never has to sweep the network again.
    /// Turn the sidebar to a peer — or back to this Mac with nil.
    func selectPeer(_ peer: Peer?) {
        peerSelected = peer
        peerNotes = []
        peerTerminals = []
        guard peer != nil else { return }
        Task { await refreshPeerNotes() }
    }

    /// Read the selected peer's notes and terminals.
    ///
    /// Only the selected one. Reading every peer as soon as the scan found them is what put other
    /// people's notes into this machine's list uninvited — and it polled machines nobody had asked
    /// to look at. Finding a machine and going to look at it are different acts.
    func refreshPeerNotes() async {
        guard let p = peerSelected else { peerNotes = []; peerTerminals = []; return }
        peerNotesLoading = true
        defer { peerNotesLoading = false }
        guard let d = await PeerFleet.detail(for: p) else { return }   // asleep or gone: keep what we had
        peerNotes = d.notes.map {
            MirroredNote(id: "\(p.id)/\($0.id)", text: $0.text, from: p.label,
                         peerURL: p.url, noteId: $0.id)
        }
        peerTerminals = d.terminals
    }

    /// Edit a mirrored note on the machine it lives on, then re-read so the row shows what that
    /// machine actually holds rather than what we hoped it would.
    func updatePeerNote(_ note: MirroredNote, text: String) {
        Task {
            await PeerFleet.writeNote(peerURL: note.peerURL,
                                      query: ["upd": note.noteId, "text": text])
            await refreshPeerNotes()
        }
    }

    func addPeerNote(to peer: Peer, text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Task {
            await PeerFleet.writeNote(peerURL: peer.url, query: ["add": t])
            await refreshPeerNotes()
        }
    }

    func removePeerNote(_ note: MirroredNote) {
        Task {
            await PeerFleet.writeNote(peerURL: note.peerURL, query: ["del": note.noteId])
            await refreshPeerNotes()
        }
    }

    /// A node being dragged toward the board — from the tree panel, or from a search result.
    /// A search drag carries the hit instead of a uuid: it has to be resolved against its own
    /// project (which may have no terminal open at all), not against the tree panel's.
    struct TreeDrag {
        let nodeUuid: String
        let nativeSid: String?
        let prompt: String
        var location: CGPoint
        var hit: SearchIndex.Hit? = nil
    }
    @Published var treeDrag: TreeDrag?
    @Published var treeDropCardId: UUID?      // same-project card under the cursor → join its cluster
    @Published var treeBoardHot = false       // over the board → open standalone
    @Published var boardFrame: CGRect = .zero   // reported by MainArea; drives the inspector's placement
    /// Where each card is on screen. A list per terminal — a running card is drawn twice (see
    /// CardFramesKey), and both copies have to be droppable.
    var cardFrames: [UUID: [CGRect]] = [:]
    /// Where each cluster box is on screen (see ClusterFramesKey).
    var clusterFrames: [UUID: [CGRect]] = [:]
    /// Where each project's section is on screen (see ProjectFramesKey). A card dropped anywhere
    /// inside another project's section moves house — see `moveTerminal(_:toProject:)`.
    var projectFrames: [UUID: [CGRect]] = [:]
    /// A card, a tree node or a search hit is being dragged over the board. The three frame maps
    /// above are reported only then: nothing else reads them, and reported all the time every card,
    /// group and section sent a new frame on every frame of a scroll. The first move of a drag
    /// therefore finds no targets; the next, a frame later, finds them all.
    var boardDragActive: Bool { draggingTerminalId != nil || treeDrag != nil }

    /// Open the tree panel for a terminal's current session (project-dir scoped, treeflow-style).
    func openSessionTree(_ id: UUID) {
        triggersPanelTerminalId = nil           // one panel on the right at a time
        treePanelTerminalId = id
        guard let path = transcriptPath(for: id) else {
            treeModel.showEmpty(L(.treeNoAgent))
            return
        }
        if AgentHome.isCodex(path) {
            // Codex has no project directory to scope by — its rollouts are filed by date — so the
            // conversation is identified by the cwd the session itself recorded, not by the
            // terminal's, which may have moved since (see CodexTree).
            let cwd = CodexSession.rolloutCwd(path)
                ?? terminals.first { $0.id == id }?.cwd ?? ""
            guard !cwd.isEmpty else {
                treeModel.showEmpty(L(.treeNoCodexCwd))
                return
            }
            treeModel.open(source: .codex(cwd: cwd),
                           boundSessionId: CodexTree.sessionId(fromRollout: path),
                           sessions: codexSessionsInfo(cwd: cwd))
            return
        }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let sid = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        treeModel.open(source: .claude(projectDir: dir), boundSessionId: sid,
                       sessions: treeSessionsInfo(projectDir: dir))
    }

    func closeSessionTree() {
        treePanelTerminalId = nil
        treeDrag = nil
        treeDropCardId = nil
        treeBoardHot = false
        treeModel.close()
    }

    /// sid → terminals currently on that session (name + status), for the panel's placement chips.
    private func treeSessionsInfo(projectDir: URL) -> [String: [(name: String, status: TermStatus)]] {
        var out: [String: [(String, TermStatus)]] = [:]
        for t in terminals {
            guard let p = hookSessionPath(for: t.id) ?? t.transcriptPath,
                  URL(fileURLWithPath: p).deletingLastPathComponent().path == projectDir.path
            else { continue }
            let sid = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
            out[sid, default: []].append((t.name, t.status))
        }
        return out
    }

    /// sid → terminals sitting on that Codex session. Scoped by the cwd the ROLLOUT recorded, which
    /// is what CodexTree groups by — a terminal that cd'd elsewhere still belongs to its session.
    private func codexSessionsInfo(cwd: String) -> [String: [(name: String, status: TermStatus)]] {
        var out: [String: [(String, TermStatus)]] = [:]
        for t in terminals {
            guard let p = transcriptPath(for: t.id), AgentHome.isCodex(p),
                  CodexSession.rolloutCwd(p) == cwd else { continue }
            out[CodexTree.sessionId(fromRollout: p), default: []].append((t.name, t.status))
        }
        return out
    }

    /// Keep the panel's terminal chips truthful as statuses/sessions move.
    func refreshTreeChips() {
        guard treePanelTerminalId != nil, let source = treeModel.source else { return }
        switch source {
        case .claude(let dir): treeModel.updateSessions(treeSessionsInfo(projectDir: dir))
        case .codex(let cwd):  treeModel.updateSessions(codexSessionsInfo(cwd: cwd))
        }
    }

    // MARK: Tree drag → drop targets

    func treeDragChanged(nodeUuid: String, nativeSid: String?, prompt: String, location: CGPoint) {
        if treeDrag == nil {
            treeDrag = TreeDrag(nodeUuid: nodeUuid, nativeSid: nativeSid, prompt: prompt, location: location)
        } else {
            treeDrag?.location = location
        }
        let srcProject = terminals.first { $0.id == treePanelTerminalId }?.projectId
        // Only cards inside the visible board (see clusterTarget).
        let card = !boardFrame.contains(location) ? nil : cardFrames.first { entry in
            entry.value.contains { $0.contains(location) }
                && terminals.first(where: { $0.id == entry.key })?.projectId == srcProject
                && entry.key != treePanelTerminalId   // dropping back onto the source card means "cluster with it" too — allow
        }?.key ?? cardFrames.first { entry in
            entry.value.contains { $0.contains(location) }
                && terminals.first(where: { $0.id == entry.key })?.projectId == srcProject
        }?.key
        treeDropCardId = card
        treeBoardHot = card == nil && boardFrame.contains(location)
    }

    /// A search result being dragged. Drop targets are scoped to the hit's OWN project — joining
    /// a cluster in some unrelated project would put the conversation in the wrong place.
    func searchDragChanged(hit: SearchIndex.Hit, location: CGPoint) {
        let prompt = hit.body.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if treeDrag?.hit?.id == hit.id {
            treeDrag?.location = location
        } else {
            treeDrag = TreeDrag(nodeUuid: hit.node, nativeSid: nil, prompt: prompt,
                                location: location, hit: hit)
        }
        let card = !boardFrame.contains(location) ? nil : cardFrames.first { entry in
            entry.value.contains { $0.contains(location) }
                && project(terminals.first(where: { $0.id == entry.key })?.projectId)?.path == hit.project
        }?.key
        treeDropCardId = card
        treeBoardHot = card == nil && boardFrame.contains(location)
    }

    func treeDragEnded(at location: CGPoint) {
        let drag = treeDrag
        let card = treeDropCardId
        let boardHot = treeBoardHot
        treeDrag = nil
        treeDropCardId = nil
        treeBoardHot = false
        guard let d = drag, card != nil || boardHot else { return }
        if let hit = d.hit {
            // Resolving a hit reads transcripts and may synthesise a fork, so it runs off the main
            // actor; the model owns that path (and the spinner) already.
            searchModel.open(hit, in: self, joinClusterOf: card)
        } else if let card {
            forkOpenNode(nodeUuid: d.nodeUuid, nativeSid: d.nativeSid, prompt: d.prompt, joinClusterOf: card)
        } else {
            forkOpenNode(nodeUuid: d.nodeUuid, nativeSid: d.nativeSid, prompt: d.prompt, joinClusterOf: nil)
        }
    }

    // MARK: Fork-open (tree node → new terminal)

    /// Open a new terminal resuming the given node: native sessions resume directly, everything else
    /// gets a synthesized fork file (treeflow's algorithm — the original session is never modified).
    func forkOpenNode(nodeUuid: String, nativeSid: String?, prompt: String, joinClusterOf targetCard: UUID?) {
        guard let srcId = treePanelTerminalId,
              let src = terminals.first(where: { $0.id == srcId }),
              let source = treeModel.source else { return }

        var clusterId: UUID?
        if let target = targetCard { clusterId = ensureCluster(for: target) }

        let shortPrompt = prompt.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = "⑂ " + String(shortPrompt.prefix(12))
        guard let newT = newTerminal(projectId: src.projectId, name: name,
                                     clusterId: clusterId, autoRunClaude: false) else { return }
        let createdAt = Date()

        // Codex nodes are addressed as treeflow addresses them (CodexTree), so opening one is the
        // same call the search panel already makes for a Codex hit — there is no second copy of
        // that logic here, and none of SessionForge's Claude-shaped fork synthesis applies.
        if case .codex(let cwd) = source {
            let srcSubPool = src.subPool
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let plan = try SearchOpen.planCodexNode(node: nodeUuid, cwd: cwd, label: name,
                                                            subPool: srcSubPool)
                    Task { @MainActor in
                        guard let self else { return }
                        FV.log("tree fork: \(plan.detail)")
                        let elapsed = Date().timeIntervalSince(createdAt)
                        self.typeIntoTerminal(newT.id, plan.command, after: max(0.2, 1.4 - elapsed))
                    }
                } catch {
                    Task { @MainActor in
                        // Loud, unlike the Claude path's log line: the only way this fails in
                        // practice is treeflow missing, and the fix is one pip command the error
                        // itself spells out — silence would leave a terminal sitting at a bare
                        // prompt with no idea why.
                        FV.log("tree fork FAILED (codex): \(error.localizedDescription)")
                        guard !Headless.active else { return }   // nobody to show a dialog to
                        let a = NSAlert()
                        a.messageText = L(.treeCodexOpenFailed)
                        a.informativeText = error.localizedDescription
                        a.runModal()
                    }
                }
            }
            return
        }
        guard let dir = treeModel.projectDir else { return }

        let tmuxPath = remote.tmuxPath
        let srcSession = RemoteServer.sessionName(for: srcId)
        let srcTranscript = transcriptPath(for: srcId)
        let termCwd = src.cwd
        let srcSubPool = src.subPool
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let flags = tmuxPath.map {
                SessionForge.inheritedFlags(tmuxPath: $0, tmuxSocket: RemoteServer.socket,
                                            sessionName: srcSession)
            } ?? []
            do {
                let fork = try SessionForge.fork(projectDir: dir, targetUuid: nodeUuid,
                                                 nativeSessionId: nativeSid)
                // The fork file was written into `dir`, so the terminal has to start somewhere whose
                // project slug IS `dir` — `--resume` searches by the current directory's slug, and a
                // recorded `cwd` is often a subdirectory the agent cd'd into, which lands under a
                // different slug and answers "No conversation found".
                let recorded = SessionForge.sessionCwd(
                    transcriptPath: dir.appendingPathComponent("\(fork.sessionId).jsonl").path)
                    ?? SessionForge.sessionCwd(transcriptPath: srcTranscript ?? "")
                let sessionCwd = (recorded.map {
                    SessionForge.slugify($0) == dir.lastPathComponent
                } == true) ? recorded : (SessionForge.projectCwd(projectDir: dir) ?? recorded)
                // The fork lands beside its source, so whichever CLI resumes the source resumes it.
                let home = AgentHome.resuming(dir.appendingPathComponent("\(fork.sessionId).jsonl").path,
                                              kind: .claude, subPool: srcSubPool,
                                              forkedFrom: fork.sourceSessionId)
                let cmd = SessionForge.resumeCommand(sessionId: fork.sessionId, inheritedFlags: flags,
                                                     skipPermissions: true,
                                                     cwd: sessionCwd == termCwd ? nil : sessionCwd,
                                                     command: home.command)
                Task { @MainActor in
                    guard let self else { return }
                    FV.log("tree fork: node=\(nodeUuid.prefix(8)) sid=\(fork.sessionId.prefix(8)) " +
                           "native=\(fork.wroteFile == nil) chain=\(fork.chainLength)")
                    // Give the fresh tmux session a moment to reach a ready shell before typing.
                    let elapsed = Date().timeIntervalSince(createdAt)
                    self.typeIntoTerminal(newT.id, cmd, after: max(0.2, 1.4 - elapsed))
                }
            } catch {
                Task { @MainActor in
                    FV.log("tree fork FAILED: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Put text into a terminal's input without pressing Return — the file window's "reference in
    /// card". Through tmux when the terminal runs under it, so a hidden card takes it too; typed into
    /// the window otherwise. Audited: it is typing into someone's session.
    func insertText(_ id: UUID, _ text: String, why: String) {
        let name = terminals.first { $0.id == id }?.name ?? id.uuidString
        audited(AuditIntent("terminal.\(why)", event: "fleetview.terminal.text_inserted", categories: ["process"],
                            target: auditTarget(terminal: id), data: ["chars": .int(text.count)],
                            message: "put a file reference into \(name)'s input")) {
            if remote.tmuxPath != nil {
                remote.sendText(id, text: text, enter: false)
            } else {
                controllers[id]?.type(text)
            }
            markActivity(id)
        }
    }

    /// Type a command into a terminal's shell after a delay (used by fork/duplicate flows).
    func typeIntoTerminal(_ id: UUID, _ command: String, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.controllers[id]?.type(command + "\r")
        }
    }

    /// The terminal's cluster, creating one (named after it) when it has none — shared by
    /// duplicate, tree-drop-on-card and search-drop-on-card.
    func ensureCluster(for id: UUID) -> UUID? {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return nil }
        if let c = terminals[idx].clusterId { return c }
        let cluster = Cluster(name: terminals[idx].name)
        clusters.append(cluster)
        terminals[idx].clusterId = cluster.id
        return cluster.id
    }

    // MARK: - Dynamic panel (agent-authored UI pinned to the top)

    @Published var panelExists = false
    @Published var panelMtime: TimeInterval = 0
    /// UUIDv7 of the archived version currently on screen. Reloading on this rather than on mtime
    /// means `touch panel.html` no longer reflows the panel for nothing.
    @Published var panelVersion: String = ""
    private var panelTimer: Timer?
    /// A Codex status refresh is out on a background queue. Not @Published — nothing draws it, and
    /// a flag that re-renders the board every second would undo the point of moving the work off.
    private var codexRefreshInFlight = false
    /// Terminals whose "needs you" a Codex worker raised, and so only a worker may clear (see
    /// `applyWorkerEvent`). In memory only: an approval does not outlive the process asking for it.
    private var workerNeedsYou: Set<UUID> = []
    /// The pending debounced save (see `save()`).
    private var saveWork: DispatchWorkItem?
    /// What was last written, so a save that would write the same thing again doesn't (`persist`).
    private var savedState: Persisted?
    private var savedArchive: [TerminalArchive]?
    /// A write of nothing but soft changes, waiting its turn (see `Persisted.hard`).
    private var softSaveWork: DispatchWorkItem?

    /// Watch `~/.fleetview/ui/panel.html` so an agent can create / update / remove the panel *while*
    /// FleetView runs — it appears, reloads and disappears live, no relaunch. The polling lives here
    /// rather than in the view because a SwiftUI view that currently renders nothing (no panel yet)
    /// never receives timer events, which would make the panel appear only after a restart.
    func startPanelWatch() {
        try? FileManager.default.createDirectory(at: FV.uiDir, withIntermediateDirectories: true)
        refreshPanel()
        panelTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPanel()
                self?.refreshCodexStatus()
                self?.adapters.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)   // keep ticking during menu tracking / scrolling
        panelTimer = t
    }

    /// Hooks are optional for Codex. Apply the same binding to status, card, tokens,
    /// history and resume. A shell which used to run Codex must not follow an agent
    /// working in a different pane.
    private var codexProgress: [UUID: (path: String, bytes: UInt64)] = [:]
    private var codexScreenApproval: Set<UUID> = []

    private func refreshCodexStatus() {
        guard !codexRefreshInFlight else { return }
        let targets = terminals.filter {
            $0.agentKind == .codex && $0.status.isOpen && ($0.status != .shell || agentStarted[$0.id] != nil)
        }.map { t in
            CodexSession.Target(id: t.id, cwd: agentStarted[t.id]?.cwd ?? t.cwd,
                                home: t.subPool.map { AgentHome(kind: .codex, subPool: $0) },
                                hook: hookSessionPath(for: t.id), stored: t.transcriptPath,
                                launch: agentStarted[t.id]?.at,
                                resume: agentStarted[t.id].flatMap { CodexRollout.resumedID($0.command) },
                                session: RemoteServer.sessionName(for: t.id))
        }
        guard !targets.isEmpty else { return }
        let claimed = Set(terminals.compactMap { $0.transcriptPath })
        let tmux = remote.tmuxPath
        let checkingApproval = codexScreenApproval
        codexRefreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let panes = tmux.map(RemoteServer.panes) ?? [:]
            var results: [(CodexSession.Target, String?, CodexRollout.Snapshot?, Bool?)] = []
            var taken = claimed
            for t in targets {
                let pane = panes[t.session]
                if pane?.isShell == true {
                    if t.launch.map({ Date().timeIntervalSince($0) > 2 }) ?? true {
                        results.append((t, nil, nil, nil))
                    }
                    continue
                }
                let launches = targets.reduce(into: [String: Date]()) { dates, other in
                    if t.cwd == other.cwd && t.home == other.home { dates[other.id.uuidString] = other.launch }
                }
                guard let path = CodexSession.resolve(t, pane: pane, claimed: taken, launches: launches),
                      let progress = CodexSession.snapshot(path) else { continue }
                taken.insert(path)
                var approval: Bool?
                if let tmux, pane != nil, progress.working == true || checkingApproval.contains(t.id) {
                    approval = RemoteServer.capturePane(tmux, session: t.session, lines: 0)
                        .map(CodexRollout.approvalVisible)
                }
                results.append((t, path, progress, approval))
            }
            Task { @MainActor in
                guard let self else { return }
                self.codexRefreshInFlight = false
                var changed = false
                for (target, path, progress, approval) in results {
                    let id = target.id
                    // A close, a new command, or a hook can win the race with a disk read.
                    guard let i = self.terminals.firstIndex(where: { $0.id == id }),
                          self.terminals[i].agentKind == .codex, self.terminals[i].status.isOpen,
                          self.agentStarted[id]?.at == target.launch,
                          self.terminals[i].transcriptPath == target.stored else { continue }
                    guard let path, let progress else {
                        self.agentStarted[id] = nil
                        self.enterStatus(.shell, at: i)
                        continue
                    }
                    if target.stored != path {
                        self.terminals[i].transcriptPath = path
                        changed = true
                    }
                    let sid = CodexTree.sessionId(fromRollout: path)
                    if self.terminals[i].sessionId != sid { self.terminals[i].sessionId = sid }
                    let previous = self.codexProgress[id]
                    if previous?.path != path || previous?.bytes != progress.bytes {
                        self.codexProgress[id] = (path, progress.bytes)
                        if let prompt = progress.prompt, self.terminals[i].lastPrompt != prompt {
                            self.terminals[i].lastPrompt = prompt
                            changed = true
                        }
                        if previous?.path == path { self.noteHookActivity(at: i) }
                        // A new byte count warrants a read even within the throttle
                        // interval. Only a new binding or a finished turn needs an
                        // immediate commit of its figures.
                        self.refreshTokens(id, path: path, mode:
                            previous?.path != path || progress.working == false ? .immediate : .changed)
                    }
                    if approval == true && self.terminals[i].status != .needsYou {
                        self.codexScreenApproval.insert(id)
                        self.enterStatus(.needsYou, at: i)
                    }
                    if self.terminals[i].status == .needsYou {
                        // Only dismiss our own screen signal. A worker hook owns its approval.
                        guard approval == false, self.codexScreenApproval.remove(id) != nil else { continue }
                    }
                    guard let working = progress.working else { continue }
                    let next: TermStatus = working ? .working : .idle
                    if self.terminals[i].status != next { self.enterStatus(next, at: i) }
                }
                if changed { self.refreshTreeChips(); self.save() }
            }
        }
    }

    private func refreshPanel() {
        // Archive the version before publishing the change, so `panelVersion` never names a uuid
        // that has not been written yet.
        PanelVersions.shared.check(auditor: audit) { [weak self] in
            guard let self else { return .unknown }
            return AppAudit.shared.panelAttribution(active: self.panelWriteCandidates(), at: Date())
        }
        if panelVersion != (PanelVersions.shared.currentUUID ?? "") {
            panelVersion = PanelVersions.shared.currentUUID ?? ""
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: FV.panelHTML.path)
        let exists = attrs != nil
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if exists != panelExists {
            panelExists = exists
            FV.log("panel \(exists ? "appeared" : "removed")")
        }
        if mtime != panelMtime { panelMtime = mtime }
    }

    // MARK: - Persistence

    private struct Persisted: Codable, Equatable {
        var projects: [Project] = []
        var terminals: [TerminalSession] = []
        var clusters: [Cluster] = []
        var selectedProjectId: UUID?
        var sidebarWidth: Double?
        var notes: [Note]?
        var tasksCollapsed: Bool?
        var notesCollapsed: Bool?
        var treePanelWidth: Double?
        var showOnlyMarked: Bool?
        var closeTerminalsOnQuit: Bool?
        var collapsedProjects: [UUID]?
        var terminalFontSize: Double?
        var terminalArchive: [TerminalArchive]?
        var showRecentStrip: Bool?
        var terminalNumbers: [String: Int]?
        var recentProjects: [RecentProject]?
        var sidebarHidden: Bool?
        var autoHideTerminals: Bool?

        /// Every field decoded on its own, and a field that will not decode is dropped rather than
        /// taken as a corrupt file.
        ///
        /// This is not defensive tidiness. Synthesised `Codable` treats a missing key as an error
        /// even for a property with a default, so adding one non-optional field to a struct already
        /// on disk made the whole of `Persisted` fail to decode — and `load()`, seeing no decodable
        /// state, started from nothing and saved that over every project, terminal and note the
        /// file held. One new field cost the entire board. The blast radius of a schema slip
        /// belongs to the field that slipped.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func get<T: Decodable>(_ k: CodingKeys, _ t: T.Type) -> T? {
                (try? c.decodeIfPresent(T.self, forKey: k)) ?? nil
            }
            projects = get(.projects, [Project].self) ?? []
            terminals = get(.terminals, [TerminalSession].self) ?? []
            clusters = get(.clusters, [Cluster].self) ?? []
            selectedProjectId = get(.selectedProjectId, UUID.self)
            sidebarWidth = get(.sidebarWidth, Double.self)
            notes = get(.notes, [Note].self)
            tasksCollapsed = get(.tasksCollapsed, Bool.self)
            notesCollapsed = get(.notesCollapsed, Bool.self)
            treePanelWidth = get(.treePanelWidth, Double.self)
            showOnlyMarked = get(.showOnlyMarked, Bool.self)
            closeTerminalsOnQuit = get(.closeTerminalsOnQuit, Bool.self)
            collapsedProjects = get(.collapsedProjects, [UUID].self)
            terminalFontSize = get(.terminalFontSize, Double.self)
            terminalArchive = get(.terminalArchive, [TerminalArchive].self)
            showRecentStrip = get(.showRecentStrip, Bool.self)
            terminalNumbers = get(.terminalNumbers, [String: Int].self)
            recentProjects = get(.recentProjects, [RecentProject].self)
            sidebarHidden = get(.sidebarHidden, Bool.self)
            autoHideTerminals = get(.autoHideTerminals, Bool.self)
        }

        init(projects: [Project], terminals: [TerminalSession], clusters: [Cluster],
             selectedProjectId: UUID?, sidebarWidth: Double?, notes: [Note]?,
             tasksCollapsed: Bool?, notesCollapsed: Bool?, treePanelWidth: Double?,
             showOnlyMarked: Bool?, closeTerminalsOnQuit: Bool?, collapsedProjects: [UUID]?,
             terminalFontSize: Double?, terminalArchive: [TerminalArchive]?,
             showRecentStrip: Bool?, terminalNumbers: [String: Int]?,
             recentProjects: [RecentProject]?, sidebarHidden: Bool?, autoHideTerminals: Bool?) {
            self.projects = projects; self.terminals = terminals; self.clusters = clusters
            self.selectedProjectId = selectedProjectId; self.sidebarWidth = sidebarWidth
            self.notes = notes; self.tasksCollapsed = tasksCollapsed
            self.notesCollapsed = notesCollapsed; self.treePanelWidth = treePanelWidth
            self.showOnlyMarked = showOnlyMarked; self.closeTerminalsOnQuit = closeTerminalsOnQuit
            self.collapsedProjects = collapsedProjects; self.terminalFontSize = terminalFontSize
            self.terminalArchive = terminalArchive; self.showRecentStrip = showRecentStrip
            self.terminalNumbers = terminalNumbers
            self.recentProjects = recentProjects
            self.sidebarHidden = sidebarHidden
            self.autoHideTerminals = autoHideTerminals
        }

        /// This with the soft fields blanked: what is left is what a crash must not lose. Soft is
        /// when a terminal last did something, its token total and how long its last run took —
        /// moved by nearly every hook event, and worth nothing after a crash: the token total is
        /// rebuilt from the transcript at launch, and a clean quit writes them all.
        var hard: Persisted {
            var h = self
            for i in h.terminals.indices {
                h.terminals[i].lastActivity = nil
                h.terminals[i].newTokens = 0
                h.terminals[i].lastRunSeconds = nil
            }
            return h
        }
    }

    /// A first run — no `state.json` at all — opens the checkout this bundle was built from, so a
    /// fresh install lands on something instead of an empty board. `package_app.sh` records the path
    /// as `FVSourceRepo`, since the copy in /Applications has no other way to know where it came from.
    ///
    /// Keyed on the file being *absent*, not on `projects` being empty: someone who deliberately
    /// removes every project would otherwise be handed FleetView back at every launch.
    private func seedFirstProject() {
        guard let repo = Bundle.main.object(forInfoDictionaryKey: "FVSourceRepo") as? String,
              !repo.isEmpty else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: repo, isDirectory: &isDir), isDir.boolValue
        else { return }   // the checkout was moved or deleted since packaging
        addProject(path: repo)
    }

    func load() {
        FV.ensureSupportDir()
        guard let data = try? Data(contentsOf: FV.stateFile),
              let p = try? JSONDecoder().decode(Persisted.self, from: data) else {
            seedFirstProject()
            return
        }
        projects = p.projects
        terminals = p.terminals.map { row in
            var t = row
            t.status = .closed        // live processes are gone after a relaunch
            t.runningSince = nil      // …so any run clock stored with them is meaningless now
            t.sessionId = nil
            return t                   // keep transcriptPath so we can rebuild the token curve
        }
        clusters = p.clusters
        // Rows without a transcript predate the rule that stopped recording shell-only cards — but
        // for an adapter's, which has none and is resumed by its session.
        // Dropped on the way in rather than filtered forever, so the stored file converges too.
        terminalArchive = loadArchive(carried: p.terminalArchive).filter { $0.transcriptPath != nil || $0.adapted?.session != nil }
        // Re-attach rows written before the path was recorded. Their project id may already be
        // dead — closing and reopening a folder mints a new one — so they are matched by the
        // deepest project their terminal's cwd sits inside, which is where that terminal ran.
        for i in terminalArchive.indices where (terminalArchive[i].projectPath ?? "").isEmpty {
            let cwd = terminalArchive[i].cwd
            let owner = projects
                .filter { !$0.path.isEmpty && (cwd == $0.path || cwd.hasPrefix($0.path + "/")) }
                .max { $0.path.count < $1.path.count }
            if let owner { terminalArchive[i].projectPath = owner.path }
        }
        // Builds before `applyWorkerEvent` saved whichever Codex worker spoke last as the card's
        // transcript, and a reopen resumes what is saved here. Put back on the conversation.
        func conversation(_ p: String?) -> String? {
            guard let p, CodexTree.isWorkerRollout(p) else { return p }
            return CodexTree.mainLineRollout(of: p) ?? p
        }
        for i in terminals.indices { terminals[i].transcriptPath = conversation(terminals[i].transcriptPath) }
        for i in terminalArchive.indices {
            terminalArchive[i].transcriptPath = conversation(terminalArchive[i].transcriptPath)
        }
        selectedProjectId = p.selectedProjectId
        if let w = p.sidebarWidth { sidebarWidth = min(520, max(180, w)) }
        notes = p.notes ?? []
        tasksCollapsed = p.tasksCollapsed ?? false
        notesCollapsed = p.notesCollapsed ?? false
        showOnlyMarked = p.showOnlyMarked ?? false
        showRecentStrip = p.showRecentStrip ?? true
        closeTerminalsOnQuit = p.closeTerminalsOnQuit ?? false
        autoHideTerminals = p.autoHideTerminals ?? true
        terminalNumbers = p.terminalNumbers ?? [:]
        recentProjects = p.recentProjects ?? []
        sidebarHidden = p.sidebarHidden ?? false
        // Clamped on the way in as well as on the way out: state.json is a file on disk that people
        // do edit, and a 400pt terminal is a window with one character in it.
        if let s = p.terminalFontSize {
            terminalFontSize = min(TerminalWindowController.fontSizeRange.upperBound,
                                   max(TerminalWindowController.fontSizeRange.lowerBound, s))
        }
        // Intersected with what actually exists: a project removed while collapsed would otherwise
        // leave its id here forever, and if a future one were ever created with that id it would
        // open folded for no reason anybody could explain.
        collapsedProjects = Set(p.collapsedProjects ?? []).intersection(projects.map(\.id))
        if let w = p.treePanelWidth { treePanelWidth = min(720, max(380, w)) }
        // Rebuild each terminal's token curve from its transcript (background; badge shows meanwhile).
        for t in terminals { if let tp = t.transcriptPath { refreshTokens(t.id, path: tp) } }
        for t in terminals where t.agentKind == .codex || (!t.lastPrompt.isEmpty && PromptText.clean(t.lastPrompt) == nil) {
            if let tp = t.transcriptPath { loadLatestPrompt(termId: t.id, path: tp) }
        }
        recoverMissingCodexSessions()
    }

    private func recoverMissingCodexSessions() {
        let missing = Set(terminals.filter { $0.agentKind == .codex && lastSessionFile(for: $0) == nil }.map(\.id))
        guard !missing.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let recovered = CodexRecovery.recover(missing)
            Task { @MainActor in
                guard let self else { return }
                for (id, path) in recovered {
                    guard let i = self.terminals.firstIndex(where: { $0.id == id }),
                          self.terminals[i].agentKind == .codex, self.agentStarted[id] == nil,
                          self.lastSessionFile(for: self.terminals[i]) == nil else { continue }
                    self.terminals[i].transcriptPath = path
                    self.loadLatestPrompt(termId: id, path: path)
                    self.refreshTokens(id, path: path, mode: .immediate)
                    self.save()
                }
            }
        }
    }

    /// Persist soon, not now.
    ///
    /// Every hook event ends in a save, and a save is a JSONEncoder pass over the whole model plus a
    /// write — on the main actor, in the middle of a burst of events, while you are scrolling.
    /// Nothing reads this file until the next launch, so the only real requirements are "soon" and
    /// "definitely before we quit"; `saveNow()` is the second one and is called from
    /// applicationWillTerminate.
    func save() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persist(deferSoft: true) }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Everything, now: for quitting, where nothing can be left for later.
    func saveNow() {
        flushLive()          // the live figures still waiting for their batch (see `liveBatch`)
        persist(deferSoft: false)
    }

    /// How long a change to nothing but soft fields (`Persisted.hard`) may wait to be written.
    private static let softSaveDelay: TimeInterval = 120

    /// Write what changed, and only that.
    ///
    /// macOS flagged FleetView twice for writing more than its disk budget (24.86 KB/s over a day):
    /// 81.79 KB/s and 27.25 KB/s, with `saveNow` in 185 of 204 and 216 of 238 of the sampled
    /// stacks. Every save rewrote the whole of state.json, 463 KB, of which 448 KB was the archive
    /// of removed cards — 339 rows, each with its last prompt — which changes only when a card is
    /// removed or restored. And a save came after every hook event, though most of them changed
    /// nothing a relaunch keeps: a status, which `load` resets, or a soft field. So the archive
    /// has a file of its own, written when it changes; the status fields are not stored; a write
    /// that would put the same bytes back is skipped; and soft changes wait their turn.
    private func persist(deferSoft: Bool) {
        saveWork?.cancel()
        saveWork = nil
        FV.ensureSupportDir()
        // The archive before state.json. The other order, with a crash between the two, leaves a
        // removed card in neither file; this one at worst leaves it in both.
        if terminalArchive != savedArchive,
           let data = try? JSONEncoder().encode(terminalArchive),
           (try? data.write(to: FV.archiveFile, options: .atomic)) != nil {
            savedArchive = terminalArchive
        }
        let snapshot = terminals.map { t -> TerminalSession in
            var c = t
            c.status = .closed        // all three are reset by `load`, so storing them only
            c.runningSince = nil      // turned every status change into a write
            c.sessionId = nil
            return c
        }
        let p = Persisted(projects: projects, terminals: snapshot,
                          clusters: clusters, selectedProjectId: selectedProjectId,
                          sidebarWidth: sidebarWidth, notes: notes,
                          tasksCollapsed: tasksCollapsed, notesCollapsed: notesCollapsed,
                          treePanelWidth: treePanelWidth, showOnlyMarked: showOnlyMarked,
                          closeTerminalsOnQuit: closeTerminalsOnQuit,
                          collapsedProjects: Array(collapsedProjects),
                          terminalFontSize: terminalFontSize,
                          // Still carried here while archive.json does not hold it, so that a
                          // failed write can never be what drops it.
                          terminalArchive: savedArchive == terminalArchive ? nil : terminalArchive,
                          showRecentStrip: showRecentStrip,
                          terminalNumbers: terminalNumbers.isEmpty ? nil : terminalNumbers,
                          recentProjects: recentProjects.isEmpty ? nil : recentProjects,
                          sidebarHidden: sidebarHidden ? true : nil,
                          autoHideTerminals: autoHideTerminals ? nil : false)
        if p == savedState {
            softSaveWork?.cancel()
            softSaveWork = nil
            return
        }
        if deferSoft, let saved = savedState, p.hard == saved.hard {
            if softSaveWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.softSaveWork = nil
                    self?.persist(deferSoft: false)
                }
                softSaveWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.softSaveDelay, execute: work)
            }
            return
        }
        softSaveWork?.cancel()
        softSaveWork = nil
        // .atomic: without it a crash or a full disk mid-write leaves a truncated state.json, and
        // that file IS the board — every project, terminal and cluster.
        if let data = try? JSONEncoder().encode(p),
           (try? data.write(to: FV.stateFile, options: .atomic)) != nil {
            savedState = p
        }
    }

    /// The archive from archive.json, together with any a state.json still carries: one written
    /// before the archive moved out, one written while archive.json could not be, or one from an
    /// older build after a downgrade — which knows nothing of archive.json and so starts its archive
    /// again from nothing. A row that is in both is the same row.
    private func loadArchive(carried: [TerminalArchive]?) -> [TerminalArchive] {
        var own: [TerminalArchive]?
        if let data = try? Data(contentsOf: FV.archiveFile) {
            own = try? JSONDecoder().decode([TerminalArchive].self, from: data)
            if own == nil {
                // Not a fresh start. Read as one, the next save would write an empty archive over
                // rows nobody can read back; moved aside, they can still be recovered by hand.
                let aside = FV.supportDir.appendingPathComponent(
                    "archive.unreadable-\(Int(Date().timeIntervalSince1970)).json")
                try? FileManager.default.moveItem(at: FV.archiveFile, to: aside)
                FV.log("archive.json did not decode; moved it to \(aside.lastPathComponent)")
            }
        }
        guard let carried, !carried.isEmpty else { return own ?? [] }
        guard let own else { return carried }
        let ids = Set(carried.map(\.id))
        return (carried + own.filter { !ids.contains($0.id) }).sorted { $0.removedAt > $1.removedAt }
    }

    // MARK: - Projects

    func addProject(path: String) {
        let url = URL(fileURLWithPath: path)
        let id: UUID
        if let existing = projects.first(where: { $0.path == path }) {
            selectedProjectId = existing.id
            id = existing.id
        } else {
            let isGit = FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
            let proj = Project(name: url.lastPathComponent, path: path, isGit: isGit)
            projects.append(proj)
            selectedProjectId = proj.id
            id = proj.id
        }
        noteProjectOpened(path: path, name: project(id)?.name ?? url.lastPathComponent)
        // Take the board to it. A new project is appended, so it lands at the very bottom — past
        // however many sections are already open — and opening a folder that then appears nowhere
        // on screen reads as nothing having happened. Deferred by one turn so the section exists
        // to scroll to: `scrollToId` is consumed by MainArea's `onChange`, which fires as this
        // mutation lands, before the new ProjectSection has been built. Cleared first so opening a
        // folder that is already on the board still counts as a change and still scrolls.
        scrollToId = nil
        DispatchQueue.main.async { [weak self] in self?.scrollToId = id }
        save()
    }

    /// Clone a repository onto the board without holding anything up.
    ///
    /// The sheet closes the moment this is called. A clone is minutes of network on a machine whose
    /// whole job is watching agents run, and behind a modal sheet those minutes were minutes of
    /// FleetView being unusable — including the board, the terminals and the fleet the clone has
    /// nothing to do with. Everything after the start is reported by the job row, failures included:
    /// the sheet that used to show them is no longer on screen by the time git gets round to them.
    func cloneRepository(_ repo: String, into parentDir: String) {
        let jobs = BackgroundJobs.shared
        let id = jobs.start(.clone, title: L(.jobCloneTitle(Git.repoName(from: repo))), detail: L(.jobPreparing))
        let task = Task { [weak self] in
            do {
                let dest = try await Git.clone(repo: repo, into: parentDir) { fraction, line in
                    Task { @MainActor in jobs.progress(id, fraction, line) }
                }
                self?.addProject(path: dest)
                jobs.finish(id, dest)
            } catch is CancellationError {
                // The row went the moment ✕ was pressed, and Git.clone has already swept up the
                // half-written directory. Nothing left to say.
            } catch {
                jobs.fail(id, error.localizedDescription, recoverLabel: L(.jobRetry)) {
                    BackgroundJobs.shared.dismiss(id)
                    self?.cloneRepository(repo, into: parentDir)
                }
            }
        }
        jobs.setCancel(id) { task.cancel() }
    }

    func project(_ id: UUID?) -> Project? { projects.first { $0.id == id } }

    /// The project whose section is currently being dragged on the board (nil when none is).
    /// A system drag has no "cancelled" callback, so a stranded value has to stay harmless: it is
    /// only ever read together with a live drop, and the next drag overwrites it.
    @Published var draggingProjectId: UUID?

    /// Reorder the board: put `id` where `target` sits now. `projects` is the only ordering there
    /// is — the board sections and the sidebar's task groups both iterate it — so this moves both.
    /// Runs mid-drag (the board rearranges under the cursor), hence idempotent on repeat hovers.
    func moveProject(_ id: UUID, onto target: UUID) {
        guard id != target,
              let from = projects.firstIndex(where: { $0.id == id }),
              let to = projects.firstIndex(where: { $0.id == target }) else { return }
        let p = projects.remove(at: from)
        projects.insert(p, at: to)
        save()
    }

    func removeProject(_ id: UUID) {
        if let p = project(id) { noteProjectClosing(p) }   // before its cards, and their activity, go
        for t in terminals.filter({ $0.projectId == id }) { removeTerminal(t.id) }
        projects.removeAll { $0.id == id }
        figureSignals[id] = nil
        if selectedProjectId == id { selectedProjectId = nil }
        collapsedProjects.remove(id)
        save()
    }

    /// Fold a project's section shut, hiding its cards behind its header.
    ///
    /// A view-only fold: it hides cards, it does not touch a terminal or what it is doing, and every
    /// count outside the section still speaks for the whole fleet. Same rule as the mark filter —
    /// a board that is quietly hiding work is worse than one that is not hiding any.
    func toggleProjectCollapsed(_ id: UUID) {
        if collapsedProjects.contains(id) { collapsedProjects.remove(id) }
        else { collapsedProjects.insert(id) }
        save()
    }

    func isCollapsed(_ id: UUID) -> Bool { collapsedProjects.contains(id) }

    // MARK: - Terminals

    /// `id` and `cwd` are for a card coming back (see `restoreConversation`): its own uuid, so the
    /// audit trail and the hook pointer stay one terminal's, and the folder it was working in.
    @discardableResult
    func newTerminal(projectId: UUID, name: String? = nil, clusterId: UUID? = nil,
                     autoRunClaude: Bool = false, id: UUID? = nil, cwd: String? = nil) -> TerminalSession? {
        guard let proj = project(projectId) else {
            audit.failure("fleetview.terminal.create_failed", reason: "unknown project",
                          categories: ["process"],
                          data: ["project.id": .string(projectId.uuidString)])
            return nil
        }
        return audited(AuditIntent("terminal.create",
                                   data: ["name_source": .string(name == nil ? "auto" : "user")])) {
            let unique = TerminalNames.unique(name ?? defaultTerminalName(for: proj),
                                              taken: takenTerminalNames(except: id))
            var t = TerminalSession(projectId: projectId, name: unique,
                                    clusterId: clusterId, cwd: cwd ?? proj.path, autoRunClaude: autoRunClaude)
            if let id { t.id = id }
            // Counted when a card is made, not when a name is offered: the new-terminal sheet asks
            // for the default and may be cancelled, or the name typed over with one of the user's.
            if let n = TerminalNames.defaultNumber(unique, project: proj.name) {
                terminalNumbers[proj.name] = max(terminalNumbers[proj.name] ?? 0, n)
            }
            t.status = .shell
            terminals.append(t)
            openWindow(for: t)
            save()
            return t
        }
    }

    /// Reopen a closed terminal — and put it back into the conversation it was in.
    ///
    /// Closing a terminal now really closes it, so a card left on the board is a session that
    /// exists only as a transcript. Clicking it has to mean "carry on where we were": a fresh
    /// `claude` that has forgotten the last two hours is a worse answer than not reopening at all.
    /// A session that is still alive (FleetView was relaunched, the tmux session outlived it) is
    /// reattached instead, and nothing is typed — that terminal already has its agent.
    ///
    /// `conversation` names the transcript to resume instead of the card's last one — a restore by
    /// session id — and becomes the card's conversation from here on.
    func reopenTerminal(_ id: UUID, resuming conversation: String? = nil) {
        if controllers[id] != nil { raiseTerminal(id); return }
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        if let conversation {
            terminals[idx].transcriptPath = conversation
            terminals[idx].adapted = nil        // Claude's or Codex's again, whoever ran here last
        }
        let t = terminals[idx]
        let live = remote.sessionExists(id)
        let resumeFrom = live ? nil : (conversation ?? lastSessionFile(for: t))
        let adapterLine = live ? nil : adapters.resumeLine(t)
        enterStatus(.shell, at: idx)
        // Suppress the automatic `claude` only when there is something to resume — otherwise a
        // terminal that never ran an agent would come back as a bare shell.
        openWindow(for: t, autoRun: resumeFrom == nil && adapterLine == nil ? nil : false)
        if let path = resumeFrom { resumeSession(t, transcript: path) }
        else if let adapterLine { typeIntoTerminal(id, adapterLine, after: 1.4) }
        save()
    }

    /// The transcript this card last had, and the one a reopen must resume.
    ///
    /// Deliberately not `transcriptPath(for:)`: that falls back to the newest unclaimed session in
    /// the cwd, which is a fine guess for a *live* terminal and a bad one here — for a closed card
    /// it is as likely to be a conversation some other terminal started since.
    func lastSessionFile(for t: TerminalSession) -> String? {
        if t.adapted != nil { return nil }
        if t.agentKind == .codex {
            if let path = t.transcriptPath, AgentHome.isCodex(path),
               FileManager.default.fileExists(atPath: path) { return path }
            guard let path = hookSessionPath(for: t.id), AgentHome.isCodex(path) else { return nil }
            return path
        }
        if let p = hookSessionPath(for: t.id) { return p }
        if let p = t.transcriptPath, FileManager.default.fileExists(atPath: p) { return p }
        return nil
    }

    /// Work out the resume command off the main actor (it reads transcripts and can walk the
    /// filesystem looking for the session's project folder), then type it into the fresh shell.
    private func resumeSession(_ t: TerminalSession, transcript path: String,
                               pinnedCwd: String? = nil) {
        let createdAt = Date()
        let kind = t.agentKind
        let subPool = t.subPool
        let termCwd = t.cwd
        let id = t.id
        let name = t.name
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let cmd = AppState.resumeCommand(transcript: path, kind: kind, subPool: subPool,
                                                   termCwd: termCwd, pinnedCwd: pinnedCwd) else {
                FV.log("reopen: nothing resumable for \(name) (\(path))")
                return
            }
            Task { @MainActor in
                guard let self else { return }
                FV.log("reopen: resuming \(name) — \(cmd)")
                // Same handoff as the fork paths: the shell (and, under tmux, the session) needs a
                // moment to be ready before it can be typed into.
                let elapsed = Date().timeIntervalSince(createdAt)
                self.typeIntoTerminal(id, cmd, after: max(0.2, 1.4 - elapsed))
            }
        }
    }

    /// `claude --resume <sid>` / `codex resume <sid>` for a transcript on disk, with the `cd` that
    /// makes it resolve. Pure and off-actor: it only touches the filesystem.
    /// `codex resume <id>` or `codex fork <id>` for a rollout, run from the cwd it was recorded in.
    ///
    /// One function for both verbs so the two cannot drift: a rollout is named
    /// `rollout-<timestamp>-<uuid>.jsonl` and the CLI wants the UUID alone — handing it the whole
    /// filename opens the session picker instead, which looks like the command being ignored.
    ///
    /// `codex` or `sp-codex` by where the rollout is filed: each finds only the rollouts under its
    /// own home, so the other one would answer that there is no such session. `subPool` decides
    /// only when both file into one folder.
    nonisolated static func codexCommand(transcript path: String, termCwd: String,
                                         verb: String, pinnedCwd: String? = nil,
                                         subPool: Bool? = nil) -> String? {
        // A revert's segment is named `…-<thread>_<rollout>.jsonl`; the thread is what resumes.
        let sid = CodexTree.sessionId(fromRollout: path)
        guard UUID(uuidString: sid) != nil else { return nil }
        // The rollout says where the session ran, which is the right answer everywhere except
        // after a deliberate move — there the card has been told it belongs somewhere else, and
        // `cd`-ing back into the project it just left would undo the gesture.
        let cwd = pinnedCwd ?? CodexSession.rolloutCwd(path) ?? termCwd
        let tool = AgentHome.resuming(path, kind: .codex, subPool: subPool).command
        let cmd = "\(tool) \(verb) \(sid)"
        return cwd == termCwd ? cmd : "cd \(SessionForge.shellQuote(cwd)) && \(cmd)"
    }

    nonisolated static func resumeCommand(transcript path: String, kind: AgentKind, subPool: Bool?,
                                          termCwd: String, pinnedCwd: String? = nil) -> String? {
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard !base.isEmpty else { return nil }

        if kind == .codex || AgentHome.isCodex(path) {
            return codexCommand(transcript: path, termCwd: termCwd, verb: "resume",
                                pinnedCwd: pinnedCwd, subPool: subPool)
        }

        // Claude resolves `--resume <sid>` against the *current* folder's project slug, so the
        // terminal has to start somewhere that slugifies to the directory the transcript is filed
        // under — the session's own recorded cwd is often a subdirectory the agent cd'd into, which
        // lands under a different slug and answers "No conversation found". Same rule as the fork
        // paths, and the reason this is worth a filesystem walk.
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let recorded = SessionForge.sessionCwd(transcriptPath: path)
        // `pinnedCwd` is only ever passed by a caller that has just filed this transcript under
        // that folder's slug itself, so it needs none of the searching below.
        let cwd = pinnedCwd
            ?? ((recorded.map { SessionForge.slugify($0) == dir.lastPathComponent } == true)
                ? recorded : (SessionForge.projectCwd(projectDir: dir) ?? recorded))
        // `skipPermissions`, like every other path that reopens an existing conversation: the flags
        // the original process ran with died with it (`inheritedFlags` reads a live process tree),
        // so without this a resumed terminal stops on its first tool call — asking permission for
        // work the session was already trusted to do.
        return SessionForge.resumeCommand(sessionId: base, inheritedFlags: [],
                                          skipPermissions: true,
                                          cwd: cwd == termCwd ? nil : cwd,
                                          command: AgentHome.resuming(path, kind: .claude,
                                                                      subPool: subPool).command)
    }

    /// Move a terminal into another project — folder, conversation and all.
    ///
    /// Dragging a card onto a different project's section is a statement about where this work
    /// belongs, and the folder it opens in is only half of it. Claude files a transcript under a
    /// slug of the directory it ran in and `--resume` looks it up the same way (see
    /// `resumeCommand`), so a card whose cwd moved while its transcript stayed behind is a card
    /// that can never resume its own conversation again. The file moves with it.
    ///
    /// Codex has no such link — rollouts are filed by date, not by project — so there is nothing to
    /// move there. What does have to be corrected is the folder `codex resume` would otherwise `cd`
    /// back into: the rollout records where it ran, which is the project this card just left.
    ///
    /// The session is killed and reopened rather than carried across. A running agent holds an open
    /// handle on the transcript and a cwd of its own, and neither of those follows a rename — the
    /// conversation comes back because it is resumed, not because the process survived.
    func moveTerminal(_ id: UUID, toProject target: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }),
              let project = projects.first(where: { $0.id == target }),
              terminals[idx].projectId != target else { return }
        audited(AuditIntent("terminal.move_project",
                            categories: ["configuration"],
                            target: auditTarget(terminal: id),
                            data: ["to": .string(project.name), "cwd": .string(project.path)],
                            message: "moved to \(project.name)")) {
            let was = terminals[idx]
            // Resolved before anything is torn down: a running agent's transcript is known from the
            // hook pointer, and the kill below is what stops that pointer being written.
            //
            // `lastSessionFile`, deliberately, and not `transcriptPath(for:)` — that one falls back
            // to the newest unclaimed session in the folder, which is a reasonable guess for
            // *reading* a live terminal and an unacceptable one here. This path moves a file; a
            // wrong guess would carry somebody else's conversation into another project.
            let transcript = lastSessionFile(for: was)
            let live = controllers[id] != nil || remote.sessionExists(id)
            let isCodex = was.agentKind == .codex || transcript.map(AgentHome.isCodex) == true

            // We own the status from here. `onClose` fires on the next main-actor turn — after the
            // reopen below — and would mark a terminal that is on screen as closed.
            let ctrl = controllers.removeValue(forKey: id)
            ctrl?.onClose = nil
            ctrl?.closeWindow()
            remote.stop(id)

            let moved = isCodex ? nil : transcript.flatMap { relocateTranscript($0, to: project.path) }
            if let moved { rewriteSessionPointer(id, transcript: moved, cwd: project.path) }

            terminals[idx].projectId = target
            terminals[idx].cwd = project.path
            // A cluster is a group inside one project — `clustersInProject` places a cluster by its
            // members — so a card that leaves the project leaves the group with it.
            terminals[idx].clusterId = nil
            if let moved { terminals[idx].transcriptPath = moved }

            let resumeFrom = moved ?? transcript
            // An adapter's conversation stays in the folder it was in, and is resumed there: only its
            // CLI knows how it is filed. So this is asked after the card has its new folder.
            let adapterLine = adapters.resumeLine(terminals[idx])
            // Reopened even when the card was already closed: the drag said this work belongs over
            // there, and a card that answers by staying dark gives no sign the conversation
            // survived the trip. Nothing to reopen for a card that never ran anything.
            let reopen = live || resumeFrom != nil || adapterLine != nil
            enterStatus(reopen ? .shell : .closed, at: idx)
            pruneClusters()
            save()
            guard reopen else { return }

            openWindow(for: terminals[idx], autoRun: resumeFrom == nil && adapterLine == nil ? nil : false)
            if let adapterLine { typeIntoTerminal(id, adapterLine, after: 1.4) }
            if let resumeFrom {
                // Pin the new folder only where it is true. Codex resumes from anywhere, so the
                // move is the newer statement of where this work belongs. Claude resolves against
                // the current folder's slug, so pinning is honest exactly when the transcript
                // actually landed under it — if the move failed, the conversation still lives in
                // the old project and resuming it there beats not resuming at all.
                resumeSession(terminals[idx], transcript: resumeFrom,
                              pinnedCwd: (isCodex || moved != nil) ? project.path : nil)
            }
        }
    }

    /// Move a Claude transcript into the project its terminal just moved to; returns where it
    /// landed, or nil when there was nothing to move or the move failed.
    ///
    /// The destination is the slug of the new folder because that is the only place `--resume` will
    /// ever look. A file already sitting there is left alone rather than overwritten: the same
    /// session id under two projects should be impossible, and if it ever happens the file already
    /// there is somebody's conversation.
    ///
    /// It stays in the `projects` folder it is in — `~/.claude`'s, or sub-pool's when that is a
    /// folder of its own — because that is the only one the CLI that wrote it looks in.
    private func relocateTranscript(_ path: String, to projectPath: String) -> String? {
        let src = URL(fileURLWithPath: path)
        guard src.pathExtension == "jsonl",
              let root = AgentHome.roots(.claude).first(where: { path.hasPrefix($0.url.path + "/") })
        else { return nil }
        let dir = root.url
            .appendingPathComponent(SessionForge.slugify(projectPath), isDirectory: true)
        let dest = dir.appendingPathComponent(src.lastPathComponent)
        guard dest.path != src.path else { return src.path }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard !FileManager.default.fileExists(atPath: dest.path) else {
                FV.log("move: \(dest.path) already exists — transcript left where it was")
                return nil
            }
            try FileManager.default.moveItem(at: src, to: dest)
        } catch {
            FV.log("move: could not move transcript — \(error.localizedDescription)")
            return nil
        }
        // Search keys conversations by path, so without this the one conversation becomes two: a
        // dead hit at the old path, whose file is gone, and a fresh read of the same messages at
        // the new one.
        SearchIndex.relocate(from: src.path, to: dest.path, project: projectPath)
        FV.log("move: transcript \(src.lastPathComponent) → \(dir.lastPathComponent)")
        return dest.path
    }

    /// Keep hook.sh's pointer pointing at the transcript after it moves.
    ///
    /// A stale pointer is survivable — `hookSessionPath` drops one whose file is gone — but it is
    /// what every reader asks first, and the next hook event is a whole turn away.
    private func rewriteSessionPointer(_ id: UUID, transcript: String, cwd: String) {
        let url = FV.sessionPointer(for: id)
        guard let data = try? Data(contentsOf: url),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        obj["transcript_path"] = transcript
        obj["cwd"] = cwd
        // Edited rather than rewritten: hook.sh puts the whole event in here — permission mode,
        // last message, background tasks — and this knows about two of those keys.
        guard let out = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? out.write(to: url, options: .atomic)
    }

    /// Terminals with a window open right now — what "close all" would actually close.
    var openTerminalCount: Int { terminals.filter { $0.status.isOpen }.count }

    /// Close every terminal: the windows go away and the agents behind them stop for real.
    ///
    /// The cards stay on the board, which is what makes this recoverable rather than destructive —
    /// clicking one reopens it and resumes the conversation it was in (see `reopenTerminal`).
    @discardableResult
    func closeAllTerminals(reason: String) -> Int {
        let open = openTerminalCount
        let live = remote.liveSessions().count
        guard open > 0 || live > 0 else { return 0 }
        let count = max(open, live)
        audited(AuditIntent("terminal.close_all",
                            event: "fleetview.terminals.closed_all",
                            categories: ["process"],
                            data: ["terminals": .int(count), "reason": .string(reason)],
                            message: "closed all terminals (\(reason))")) {
            // Drop the controllers *first*: that is also how `handleWindowClosed` is told to skip
            // its per-terminal kill, so the whole fleet costs one `kill-server` rather than one
            // tmux invocation per card.
            let ctrls = controllers
            controllers.removeAll()
            for (_, c) in ctrls { c.closeWindow() }
            remote.killAllSessions()
            for i in terminals.indices where terminals[i].status != .closed {
                enterStatus(.closed, at: i)
            }
            FV.log("closed all terminals (\(reason)): \(count)")
            save()
        }
        return count
    }

    /// Empty the board: every terminal closed, every project and cluster gone.
    ///
    /// The one action here that cannot be undone by dragging something back. `closeAllTerminals`
    /// leaves the cards behind precisely so a closed terminal can be reopened into its conversation;
    /// this throws those cards away, along with the names, marks and cluster structure that only
    /// ever existed in `state.json`. The conversations themselves are untouched — they live in the
    /// agents' own transcripts, and ⌘K still finds every one of them — so what is lost is the board,
    /// not the work. Callers confirm first.
    func clearBoard(reason: String) {
        audited(AuditIntent("board.clear",
                            event: "fleetview.board.cleared",
                            categories: ["configuration"],
                            data: ["projects": .int(projects.count),
                                   "terminals": .int(terminals.count),
                                   "reason": .string(reason)],
                            message: "cleared the board (\(reason))")) {
            closeSessionTree()
            // Nested audit on purpose: the process teardown is attributed to `terminal.close_all`
            // and only what is left — the removals — lands under this intent.
            closeAllTerminals(reason: reason)
            FV.log("board cleared (\(reason)): \(projects.count) project(s), \(terminals.count) terminal(s)")
            retireLaunchdJobs(for: terminals.map(\.id))
            triggerReports.removeAll()
            saveTriggerReports()
            closeTriggers()
            // The board goes, the memory of what was on it stays: clearing it is exactly when the
            // recent-projects menu is the way back.
            for p in projects { noteProjectClosing(p) }
            terminals.removeAll()
            projects.removeAll()
            clusters.removeAll()
            // The per-terminal caches are keyed by an id that no longer exists; left behind they
            // would be a slow leak across a long-running app.
            tokenSeries.removeAll()
            tokenChartable.removeAll()
            figureSignals.removeAll()
            pendingTokens.removeAll()
            pendingActivity.removeAll()
            lastParsedTranscriptSize.removeAll()
            lastTokenRefreshAt.removeAll()
            selectedProjectId = nil
            highlightedTerminalId = nil
            highlightedClusterId = nil
            save()
        }
    }

    /// On launch, silently reattach every terminal whose tmux session is still alive (FleetView was
    /// closed/updated but the shells + agents kept running under tmux). Each gets its window back,
    /// attached to the exact same session — no `claude` is re-typed (the session already exists).
    /// Terminals whose shell had exited leave no session and are simply left `closed`.
    func reconnectLiveTerminals() {
        defer {
            // Hidden when FleetView quit but its session did not survive: a closed card now.
            for i in terminals.indices
            where terminals[i].windowHidden == true && controllers[terminals[i].id] == nil {
                terminals[i].windowHidden = nil
            }
        }
        guard remote.tmuxPath != nil else { return }
        let live = remote.liveSessions()
        guard !live.isEmpty else { return }
        var reattached = 0
        for t in terminals where controllers[t.id] == nil
              && live.contains(RemoteServer.sessionName(for: t.id)) {
            // A terminal hidden when FleetView quit comes back hidden: putting every window back on
            // screen at launch is exactly what hiding it was for. With `autoHideTerminals` every
            // one does — the board comes to the front at launch, which would hide them anyway, one
            // window opened and closed at a time.
            if t.windowHidden == true || autoHideTerminals, !Headless.active, let spec = remote.tmuxSpec(for: t.id),
               let stand = HeadlessTerminal(termId: t.id, cwd: t.cwd, autoRunClaude: false,
                                            port: hookPort, tmux: spec, remote: remote) {
                adopt(stand, for: t.id)
                if let i = terminals.firstIndex(where: { $0.id == t.id }) { terminals[i].windowHidden = true }
            } else {
                openWindow(for: t)
            }
            if let i = terminals.firstIndex(where: { $0.id == t.id }) {
                // A reconnected agent is most likely idle (waiting); a plain shell shows as shell.
                // Live hook events refine this within a turn.
                enterStatus(t.hasAgent ? .idle : .shell, at: i)
            }
            reattached += 1
        }
        if reattached > 0 { FV.log("reconnected \(reattached) live terminal(s) on launch"); save() }
    }

    /// Duplicate → both terminals belong to one cluster (they serve the same task).
    /// When the source has a live Claude session, the duplicate FORKS it — same conversation
    /// context in a brand-new session (`--resume <sid> --fork-session`), original untouched.
    /// `blank: true` keeps the old behaviour (fresh empty terminal).
    func duplicateTerminal(_ id: UUID, blank: Bool = false) {
        guard let src = terminals.first(where: { $0.id == id }) else { return }
        let clusterId = ensureCluster(for: id)

        let livePath = !blank ? lastSessionFile(for: src) : nil
        let onDisk = livePath.map { FileManager.default.fileExists(atPath: $0) } == true

        // Codex forks natively now, and a duplicate is exactly the case it covers — a branch from
        // the tip. This used to be excluded, back when it could not, and the exclusion outlived the
        // reason: duplicating a Codex card silently handed you an empty terminal. (Branching from a
        // turn in the *middle* is still treeflow's synthesised rollout; `codex fork` has no way to
        // land on one.)
        if let path = livePath, onDisk, AgentHome.isCodex(path),
           let cmd = Self.codexCommand(transcript: path, termCwd: src.cwd, verb: "fork",
                                       subPool: src.subPool) {
            guard let newT = newTerminal(projectId: src.projectId, name: src.name + " ⑂",
                                         clusterId: clusterId, autoRunClaude: false) else { return }
            if let idx = terminals.firstIndex(where: { $0.id == newT.id }) {
                terminals[idx].agentKind = .codex
                terminals[idx].subPool = src.subPool
            }
            typeIntoTerminal(newT.id, cmd, after: 1.4)
            return
        }

        if !blank, let line = adapters.forkLine(src) {
            guard let newT = newTerminal(projectId: src.projectId, name: src.name + " ⑂",
                                         clusterId: clusterId, autoRunClaude: false) else { return }
            typeIntoTerminal(newT.id, line, after: 1.4)
            return
        }

        var forkSid: String?
        if let path = livePath, onDisk, !AgentHome.isCodex(path) {
            forkSid = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        guard let sid = forkSid else {
            _ = newTerminal(projectId: src.projectId, name: src.name,
                            clusterId: clusterId, autoRunClaude: src.autoRunClaude)
            return
        }

        guard let newT = newTerminal(projectId: src.projectId, name: src.name + " ⑂",
                                     clusterId: clusterId, autoRunClaude: false) else { return }
        let createdAt = Date()
        let tmuxPath = remote.tmuxPath
        let srcSession = RemoteServer.sessionName(for: id)
        let srcTranscript = lastSessionFile(for: src)
        if let i = terminals.firstIndex(where: { $0.id == newT.id }) { terminals[i].forkedFrom = srcTranscript }
        let termCwd = src.cwd
        let srcSubPool = src.subPool
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let flags = tmuxPath.map {
                SessionForge.inheritedFlags(tmuxPath: $0, tmuxSocket: RemoteServer.socket,
                                            sessionName: srcSession)
            } ?? []
            let sessionCwd = srcTranscript.flatMap { SessionForge.sessionCwd(transcriptPath: $0) }
            let home = AgentHome.resuming(srcTranscript, kind: .claude, subPool: srcSubPool)
            let cmd = SessionForge.resumeCommand(sessionId: sid, inheritedFlags: flags, forkSession: true,
                                                 cwd: sessionCwd == termCwd ? nil : sessionCwd,
                                                 command: home.command)
            Task { @MainActor in
                guard let self else { return }
                let elapsed = Date().timeIntervalSince(createdAt)
                self.typeIntoTerminal(newT.id, cmd, after: max(0.2, 1.4 - elapsed))
            }
        }
    }

    func raiseTerminal(_ id: UUID) {
        // Raising changes no model state, so the audit diff cannot see it — clicking a card would
        // vanish from the log without this declared intent.
        let wasOpen = controllers[id] != nil
        let wasHidden = windowState(id) == .hidden
        audited(AuditIntent("terminal.raise",
                            event: "fleetview.terminal.raised",
                            categories: ["process"],
                            target: auditTarget(terminal: id),
                            data: ["was_open": .bool(wasOpen), "was_hidden": .bool(wasHidden)],
                            message: "raised \(terminals.first { $0.id == id }?.name ?? "terminal")")) {
            if wasHidden { revealHidden(id) }
            else if let c = controllers[id] { c.raise() }
            else { reopenTerminal(id) }
        }
    }

    func removeTerminal(_ id: UUID) {
        audited(AuditIntent("terminal.remove")) { removeTerminalUnaudited(id) }
    }

    /// How many removed terminals a project keeps. Old enough entries stop being something you are
    /// looking for and start being weight in state.json, which is rewritten on every hook event.
    static let archiveCap = 200

    /// End a terminal's session and keep its card (`/action?do=close`, `project-manager close`,
    /// `subagent --close`): what closing its window does, for a card that may have no window — a
    /// job a trigger started, a headless run. The agent stops (`remote.stop` kills the session and
    /// sees off what outlives the hangup); the card stays on the board, closed, and a click on it
    /// resumes its conversation. Removing would put it in the drawer, out of sight.
    func closeTerminal(_ id: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        audit.emit("fleetview.terminal.closed", categories: ["process"],
                   message: "closed \"\(terminals[idx].name)\"", target: auditTarget(terminal: id))
        if let c = controllers.removeValue(forKey: id) {
            c.onClose = nil             // closed here, once — not again by the window's own handler
            c.closeWindow()
        }
        hiddenFrames[id] = nil
        terminals[idx].windowHidden = nil
        forgetReportedTriggers(id)
        remote.stop(id)
        if terminals[idx].status != .exited { enterStatus(.closed, at: idx) }
        save()
    }

    private func removeTerminalUnaudited(_ id: UUID) {
        if draggingTerminalId == id { cancelDrag() }
        // Archive before anything is torn down — `transcriptPath(for:)` needs the terminal to still
        // be in `terminals`, and after this line the session id is unrecoverable.
        if let t = terminals.first(where: { $0.id == id }) { archive(t) }
        retireLaunchdJobs(for: [id])
        if treePanelTerminalId == id { closeSessionTree() }
        if triggersPanelTerminalId == id { closeTriggers() }
        forgetReportedTriggers(id)
        controllers[id]?.closeWindow()
        controllers[id] = nil
        remote.stop(id)                 // kill this terminal's web server + tmux session
        terminals.removeAll { $0.id == id }
        tokenSeries[id] = nil
        figureSignals[id] = nil
        pendingTokens[id] = nil
        pendingActivity[id] = nil
        lastParsedTranscriptSize[id] = nil
        lastTokenRefreshAt[id] = nil
        agentStarted[id] = nil
        adapters.forget(id)
        pruneClusters()
        save()
    }

    /// Record a terminal on its way out.
    ///
    /// The transcript is resolved here rather than trusted from the card: a terminal that ran an
    /// agent may never have had `transcriptPath` written back, and once the row is gone there is no
    /// second chance to look. Same id every time, so removing a restored terminal updates its row
    /// instead of leaving two claiming to be the same uuid.
    private func archive(_ t: TerminalSession) {
        // A card that only ever held a shell has nothing to come back to — no transcript, nothing
        // to resume, nothing to read. Keeping those rows would fill the drawer with entries whose
        // only possible answer is "shell only", and push out the ones you would actually reopen.
        // An adapter's card has its session instead, and `project-manager restore` can use that.
        let transcript = t.transcriptPath ?? lastSessionFile(for: t)
        guard transcript != nil || t.adapted?.session != nil else { return }
        let entry = TerminalArchive(id: t.id, projectId: t.projectId,
                                    projectPath: project(t.projectId)?.path,
                                    name: t.name, cwd: t.cwd,
                                    agentKind: t.agentKind,
                                    sessionId: t.sessionId,
                                    transcriptPath: transcript,
                                    newTokens: t.newTokens, lastPrompt: t.lastPrompt,
                                    removedAt: Date(), subPool: t.subPool, adapted: t.adapted,
                                    lastActivity: t.lastActivity)
        terminalArchive.removeAll { $0.id == t.id }
        terminalArchive.insert(entry, at: 0)          // newest first, which is how it is read
        // Trimmed per project, so a busy project cannot push a quiet one's history out.
        var kept: [UUID: Int] = [:]
        terminalArchive = terminalArchive.filter { row in
            let n = (kept[row.projectId] ?? 0) + 1
            kept[row.projectId] = n
            return n <= Self.archiveCap
        }
    }

    /// `archived(inProject:).count`, remembered until the archive or the projects change. The
    /// header's archive button asked for it — twice — on every redraw of every project section,
    /// that is on every write anywhere in this object, and each answer sorted and filtered every
    /// row ever archived (4% of a board update, 2026-11-10).
    func archivedCount(inProject id: UUID) -> Int {
        if let n = archivedCounts[id] { return n }
        let n = archived(inProject: id).count
        archivedCounts[id] = n
        return n
    }
    private var archivedCounts: [UUID: Int] = [:]

    /// Whether a project has a token chart to show (`projectTokenDeltas` has more than one bar), for
    /// the header's chart button. Remembered per project and its member cards until the token
    /// curves change, for the same reason as `archivedCount`. As bars age out of the hour it can be
    /// late to notice there is nothing left; the chart itself is always drawn from the real figures.
    func hasTokenChart(_ projectId: UUID) -> Bool {
        let members = terminals.filter { $0.projectId == projectId }.map(\.id)
        if let c = tokenChartable[projectId], c.members == members { return c.value }
        let value = projectTokenDeltas(projectId).count > 1
        tokenChartable[projectId] = (members, value)
        return value
    }
    private var tokenChartable: [UUID: (members: [UUID], value: Bool)] = [:]

    /// The rows the drawer lists — which is also what the button should count. A row with no
    /// transcript cannot be reopened and is never shown, so counting it made the badge disagree
    /// with the list it opens.
    func archived(inProject id: UUID) -> [TerminalArchive] {
        let path = project(id)?.path
        let mine = terminalArchive.filter { row in
            guard row.transcriptPath != nil else { return false }
            // Path first, id only for rows written before the path was recorded.
            if let rowPath = row.projectPath, !rowPath.isEmpty, let path { return rowPath == path }
            return row.projectId == id
        }
        // One row per conversation, newest first. Restoring a row from the drawer resumes the same
        // session, so removing that card archives a second row pointing at the same transcript —
        // two entries, one conversation. Counting both made the badge promise more than the list
        // shows, since the list collapses them.
        var seen = Set<String>()
        return mine.sorted { $0.removedAt > $1.removedAt }
            .filter { seen.insert($0.transcriptPath ?? "").inserted }
    }

    /// The node a dragged archive row resolves to: the last message of its transcript, which is
    /// what "resume this conversation" means when you are holding a file rather than a search hit.
    ///
    /// Cached because a drag's `onChanged` fires every frame, and a SQLite round trip per frame is
    /// the difference between a drag and a stutter. Misses are cached too — a transcript the index
    /// has never seen will not appear on the next frame either.
    private var archivedHits: [String: SearchIndex.Hit?] = [:]

    func archivedHit(for path: String) -> SearchIndex.Hit? {
        if let cached = archivedHits[path] { return cached }
        let hit = SearchIndex.lastHit(path: path)
        archivedHits[path] = hit
        return hit
    }

    func forgetArchived(_ id: UUID) {
        terminalArchive.removeAll { $0.id == id }
        save()
    }

    func renameTerminal(_ id: UUID, to name: String) {
        audited(AuditIntent("terminal.rename")) {
            guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
            let unique = TerminalNames.unique(name, taken: takenTerminalNames(except: id))
            terminals[idx].name = unique
            controllers[id]?.setTitle(unique)
            save()
        }
    }

    func toggleSubtaskDone(_ id: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        terminals[idx].subtaskDone.toggle()
        save()
    }

    // MARK: - Clusters (visual task grouping)

    func renameCluster(_ id: UUID, to name: String) {
        guard let i = clusters.firstIndex(where: { $0.id == id }) else { return }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { clusters[i].name = n; save() }
    }

    /// Pop a terminal out of its cluster (becomes standalone again).
    func removeFromCluster(_ termId: UUID) {
        guard let i = terminals.firstIndex(where: { $0.id == termId }) else { return }
        terminals[i].clusterId = nil
        pruneClusters()
        save()
    }

    /// Add a fresh terminal to an existing cluster (another agent on the same task).
    func addToCluster(_ clusterId: UUID) {
        guard let anyMember = terminals.first(where: { $0.clusterId == clusterId }) else { return }
        _ = newTerminal(projectId: anyMember.projectId, name: cluster(clusterId)?.name, clusterId: clusterId)
    }

    /// The terminals a list should actually show, given the "only marked" filter. Applied at the
    /// display edges rather than inside the accessors below, so nothing that reasons about the
    /// fleet — status counts, the web snapshot, drag targets — can be silently narrowed by a
    /// setting about what is on screen.
    func visible(_ list: [TerminalSession]) -> [TerminalSession] {
        // The PM has its own column; drawn on the board as well it would be in 进行中 half the day.
        let shown = pm.terminalId.map { id in list.filter { $0.id != id } } ?? list
        return showOnlyMarked ? shown.filter(\.subtaskDone) : shown
    }

    /// How many terminals the filter is currently hiding (0 when it is off).
    var hiddenByMarkFilter: Int {
        showOnlyMarked ? terminals.filter { !$0.subtaskDone }.count : 0
    }

    /// The projects the board should draw. Under the filter a project with nothing marked is left
    /// out entirely rather than drawn as an empty frame: the point of the filter is a board with
    /// only the work you are tracking on it, and six empty headers is not that.
    var visibleProjects: [Project] {
        let board = projects.filter { !pm.isPMProject($0) }      // the PM's folder is not a project
        guard showOnlyMarked else { return board }
        return board.filter { !visible(terminals(inProject: $0.id)).isEmpty }
    }

    /// How long a project can go untouched before the board folds it into one line.
    static let dormantAfter: TimeInterval = 2 * 3600

    /// Nothing in this project has happened in two hours and nothing in it wants you.
    ///
    /// The board is read top-down by priority — what needs you, what is running, what you were just
    /// doing — and a project last touched yesterday is not on that list. Folding it to one line
    /// (and to one line in the sidebar) keeps the projects in use within the first screen. A project
    /// with no terminals is never dormant: its empty row is the way to start one.
    func isDormant(_ projectId: UUID, now: Date = Date()) -> Bool {
        let ts = terminals(inProject: projectId)
        guard !ts.isEmpty else { return false }
        if ts.contains(where: { $0.status == .working || $0.status == .needsYou }) { return false }
        guard let last = ts.compactMap(\.lastActivity).max() else { return true }
        return now.timeIntervalSince(last) > Self.dormantAfter
    }

    /// Dormant projects opened from their one-line row for this session. Not persisted: it is a
    /// look, not a setting, and the next launch should fold them again.
    @Published var wokenProjects: Set<UUID> = []

    func clustersInProject(_ projectId: UUID) -> [Cluster] {
        let ids = Set(terminals.filter { $0.projectId == projectId && $0.clusterId != nil }
                               .compactMap { $0.clusterId })
        return clusters.filter { ids.contains($0.id) }
    }

    func members(ofCluster clusterId: UUID) -> [TerminalSession] {
        terminals.filter { $0.clusterId == clusterId }
    }

    func standaloneTerminals(inProject projectId: UUID) -> [TerminalSession] {
        terminals.filter { $0.projectId == projectId && $0.clusterId == nil }
    }

    // MARK: - Tasks (sidebar) — standalone terminals + clusters

    /// The sidebar follows the board's filter: the two are the same list of work seen twice, and
    /// one of them quietly disagreeing about what exists is how you lose a terminal.
    var tasks: [TaskItem] {
        taskGroups.flatMap(\.tasks)
    }

    /// Tasks grouped by project (only projects that have at least one task).
    var taskGroups: [TaskGroup] {
        projects.filter { !pm.isPMProject($0) }.compactMap { p in
            var items: [TaskItem] = []
            for c in clustersInProject(p.id) where !visible(members(ofCluster: c.id)).isEmpty {
                items.append(.cluster(c.id))
            }
            for t in visible(standaloneTerminals(inProject: p.id)) { items.append(.terminal(t.id)) }
            return items.isEmpty ? nil : TaskGroup(project: p, tasks: items)
        }
    }

    /// Worst-case status across a cluster's members (needs-you > running > returned > shell > gone).
    func clusterAggregateStatus(_ id: UUID) -> TermStatus {
        let m = members(ofCluster: id)
        if m.contains(where: { $0.status == .needsYou }) { return .needsYou }
        if m.contains(where: { $0.status == .working })  { return .working }
        if m.contains(where: { $0.status == .idle })     { return .idle }
        if m.contains(where: { $0.status == .shell })    { return .shell }
        if m.contains(where: { $0.status == .exited })   { return .exited }
        return .closed
    }

    func clusterDone(_ id: UUID) -> Bool {
        let m = members(ofCluster: id)
        return !m.isEmpty && m.allSatisfy { $0.subtaskDone }
    }

    /// Highlight and scroll to a task's card(s) in the dashboard — does NOT raise the window.
    func focusTask(_ task: TaskItem) {
        switch task {
        case .terminal(let id):
            highlightedTerminalId = id
            highlightedClusterId = nil
            scrollToId = id
        case .cluster(let id):
            highlightedClusterId = id
            highlightedTerminalId = nil
            scrollToId = id
        }
    }

    // MARK: - Notes

    func addNote(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        notes.append(Note(text: t))
        save()
    }

    /// Commit an edit. Committing empty text deletes the note (a simple, discoverable delete path).
    func updateNote(_ id: UUID, text: String) {
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { notes.remove(at: i) } else { notes[i].text = t }
        save()
    }

    func removeNote(_ id: UUID) {
        notes.removeAll { $0.id == id }
        save()
    }

    // MARK: - Finder

    func openInFinder(_ projectId: UUID) {
        guard let p = project(projectId) else { return }
        audited(AuditIntent("project.reveal",
                            event: "fleetview.project.revealed",
                            categories: ["configuration"],
                            target: AuditTarget(kind: "project", id: p.id.uuidString, name: p.name,
                                                fields: ["project.path": .string(p.path)]),
                            message: "revealed \(p.name) in Finder")) {
            NSWorkspace.shared.open(URL(fileURLWithPath: p.path))
        }
    }

    // MARK: - Name sheet (create / rename)

    enum NameSheetKind: Equatable { case newTerminal(UUID); case rename(UUID); case renameCluster(UUID) }
    struct NameSheetRequest: Identifiable {
        let id = UUID()
        let kind: NameSheetKind
        let initialName: String
        let title: String
        let confirmLabel: String
    }
    @Published var nameSheet: NameSheetRequest?

    func requestNewTerminal(projectId: UUID) {
        guard let proj = project(projectId) else { return }
        nameSheet = NameSheetRequest(kind: .newTerminal(projectId),
                                     initialName: defaultTerminalName(for: proj),
                                     title: L(.sheetNewTerminal), confirmLabel: L(.sheetOpen))
    }

    func requestRename(_ termId: UUID) {
        guard let t = terminals.first(where: { $0.id == termId }) else { return }
        nameSheet = NameSheetRequest(kind: .rename(termId), initialName: t.name,
                                     title: L(.sheetRenameTerminal), confirmLabel: L(.sheetRename))
    }

    func requestRenameCluster(_ clusterId: UUID) {
        guard let c = cluster(clusterId) else { return }
        nameSheet = NameSheetRequest(kind: .renameCluster(clusterId), initialName: c.name,
                                     title: L(.sheetRenameCluster), confirmLabel: L(.sheetRename))
    }

    func confirmName(_ name: String) {
        guard let req = nameSheet else { return }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty {
            switch req.kind {
            case .newTerminal(let pid):  _ = newTerminal(projectId: pid, name: n)
            case .rename(let id):        renameTerminal(id, to: n)
            case .renameCluster(let id): renameCluster(id, to: n)
            }
        }
        nameSheet = nil
    }

    // MARK: - Drag-to-act (self-managed gesture + manual hit-testing)

    enum DragZone: String, CaseIterable, Identifiable {
        case done, duplicate, rename, tree, share, leaveCluster, remove
        var id: String { rawValue }
    }

    /// Opening a terminal's session tree by drag is a zone in the dock now. It used to be the
    /// board's right 96pt, which could not be seen until you happened to drag over it, and which
    /// covered the cards in the rightmost column so they could not be dropped on.
    @Published var hoveredTreeZone = false

    @Published var draggingTerminalId: UUID?
    private var dragReleaseTimer: Timer?
    private var dragButtonReleased = false
    @Published var dragLocation: CGPoint = .zero      // in the "fleet" coordinate space
    @Published var hoveredZone: DragZone?
    /// What a dragged card would land on, the way an icon dropped on a phone's home screen either
    /// makes a folder or falls into one.
    enum ClusterDrop: Equatable {
        case card(UUID)        // another loose card → the two become a cluster
        case cluster(UUID)     // anywhere inside a cluster box → join that task
        case leaveCluster      // empty board, dragged out of the cluster it was in → standalone
        case project(UUID)     // another project's section → the terminal moves there, history and all
    }
    /// The target under the cursor right now — nil when releasing here would do nothing.
    @Published var clusterDrop: ClusterDrop?
    var zoneFrames: [DragZone: CGRect] = [:]          // reported by the dock, not published

    func availableZones(for id: UUID) -> [DragZone] {
        var zones: [DragZone] = [.done, .duplicate, .rename, .tree]
        // Only a card with a conversation has anything to share; a plain shell card has none. The
        // stored path, not `lastSessionFile`: this runs on every frame of a drag, and that one reads
        // a pointer file and stats the transcript.
        if terminals.first(where: { $0.id == id })?.transcriptPath != nil { zones.append(.share) }
        if terminals.first(where: { $0.id == id })?.clusterId != nil { zones.append(.leaveCluster) }
        zones.append(.remove)
        return zones
    }

    func setZoneFrames(_ frames: [DragZone: CGRect]) { zoneFrames = frames }

    /// The share flow for one card, in a window of its own (see ShareWindows).
    func openShareWindow(_ id: UUID) {
        guard let t = terminals.first(where: { $0.id == id }) else { return }
        ShareWindows.shared.open(terminal: id, name: t.name, port: web.port)
    }

    func dragChanged(_ id: UUID, to point: CGPoint) {
        if draggingTerminalId != id {
            if draggingTerminalId != nil { cancelDrag() }
            draggingTerminalId = id
            watchDragRelease()
        }
        dragLocation = point
        hoveredZone = zoneAt(point)
        // The dock's zones win and a card takes what is left: the dock appears *for* this drag and
        // lights up under the cursor, and a card that quietly outranked it would steal a drop aimed
        // at something the user can see they are aiming at.
        clusterDrop = (hoveredZone == nil && !dockFrame.contains(point))
            ? clusterTarget(for: id, at: point) : nil
    }

    /// The dock's whole footprint, not just its zones. It is a floating panel with padding around
    /// and between them, so `hoveredZone == nil` is also true in the gaps — and a card lying under
    /// the dock would become the drop target through one of them, lit up underneath a panel that
    /// covers it.
    private var dockFrame: CGRect {
        let union = zoneFrames.values.reduce(CGRect.null) { $0.union($1) }
        return union.isNull ? .null : union.insetBy(dx: -14, dy: -14)
    }

    /// What the drop indicator should draw: the box being landed in, or — when the card is on its
    /// way out — the cluster it is leaving. `leaving` is what tells the two apart visually; they
    /// are opposite outcomes and must not look alike.
    struct DropIndicator {
        var rect: CGRect
        var radius: CGFloat
        var leaving: Bool = false
    }

    /// Where to draw it. Corner radii match what they are ringing, and a card is looked up by the
    /// copy the cursor is actually inside — a running terminal is on the board twice (RUNNING NOW
    /// and its project section).
    var clusterDropFrame: DropIndicator? {
        switch clusterDrop {
        case .cluster(let id):
            guard let r = clusterFrames[id]?.first(where: { $0.contains(dragLocation) }) else { return nil }
            return DropIndicator(rect: r, radius: 14)   // ClusterContainer's own corner radius
        case .card(let id):
            guard let r = cardFrames[id]?.first(where: { $0.contains(dragLocation) }) else { return nil }
            return DropIndicator(rect: r, radius: 12)   // TerminalCardView's
        case .project(let id):
            // Falls back to the section's frame when the cursor is not inside it — dropping onto a
            // foreign card in the RUNNING NOW strip lands in that card's project, and the ring
            // showing where it is going is worth more there than one drawn around the cursor.
            guard let r = projectFrames[id]?.first(where: { $0.contains(dragLocation) })
                       ?? projectFrames[id]?.first else { return nil }
            return DropIndicator(rect: r, radius: 14)
        case .leaveCluster:
            // Ring the cluster being left, not the empty space being dropped into: the point of the
            // gesture is which task this card is walking out of. Absent when that box is scrolled
            // out of view, where the cursor chip is the only thing that can still speak.
            guard let id = draggingTerminalId,
                  let c = terminals.first(where: { $0.id == id })?.clusterId,
                  let r = clusterFrames[c]?.first else { return nil }
            return DropIndicator(rect: r, radius: 14, leaving: true)
        case nil:
            return nil
        }
    }

    /// The card being dragged, where it still sits. The real card never moves — a chip follows the
    /// cursor instead — so without marking it the board gives no sign of *which* one was picked up.
    /// Both copies, when it is a running terminal drawn twice.
    var dragSourceCardFrames: [CGRect] {
        guard let id = draggingTerminalId else { return [] }
        return cardFrames[id] ?? []
    }

    /// The cluster the dragged card is currently in — the task it would be leaving.
    ///
    /// Withheld once the drop would actually leave it: the "leaving" indicator rings the same box,
    /// and two outlines on one rectangle is not two pieces of information.
    var dragSourceClusterFrame: CGRect? {
        guard let id = draggingTerminalId, clusterDrop != .leaveCluster,
              let c = terminals.first(where: { $0.id == id })?.clusterId,
              let r = clusterFrames[c]?.first else { return nil }
        return r
    }

    /// What is under the cursor that this card could join.
    ///
    /// A cluster box wins over the member cards inside it: the task is what you are aiming at, and
    /// which member card happens to sit under the cursor changes nothing about where the drop lands.
    /// It also means the gaps between member cards, the cluster header and its padding all work,
    /// instead of being dead space inside a target that looks like one box.
    ///
    /// Same project only, in both cases: `members(ofCluster:)` collects by cluster id alone while
    /// `clustersInProject` places a cluster by its members, so a cluster spanning two projects
    /// renders in full under both of their headers — the same cards, twice.
    private func clusterTarget(for id: UUID, at point: CGPoint) -> ClusterDrop? {
        guard let src = terminals.first(where: { $0.id == id }) else { return nil }
        // Card frames are reported in window space and are not clipped by the board's scroll view,
        // so a card scrolled up under the top bar still has a frame there. Only what you can see
        // is something you can be aiming at.
        guard boardFrame.contains(point) else { return nil }

        // Inside a cluster box: join that task — or, if it is the one this card is already in,
        // nothing at all. Returning here rather than falling through matters: every member card is
        // inside the box, so the card branch below would otherwise re-answer the same question.
        if let hit = clusterFrames.first(where: { $0.value.contains { $0.contains(point) } })?.key {
            if hit == src.clusterId { return nil }
            guard let owner = members(ofCluster: hit).first?.projectId else { return nil }
            // Another project's cluster is not a group this card can join — a cluster lives inside
            // one project — so what it names is that project.
            return owner == src.projectId ? .cluster(hit) : .project(owner)
        }

        if let hit = cardFrames.first(where: { entry in
               entry.key != id && entry.value.contains { $0.contains(point) }
           })?.key,
           let target = terminals.first(where: { $0.id == hit }) {
            return target.projectId == src.projectId ? .card(hit) : .project(target.projectId)
        }

        // Anywhere in another project's section. Below the two branches above so a drop inside your
        // own project still means exactly what it always did, and above the board branch so the
        // whole area of a section works rather than only the gaps between its cards.
        if let hit = projectFrames.first(where: { $0.value.contains { $0.contains(point) } })?.key,
           hit != src.projectId {
            return .project(hit)
        }

        // Empty board. For a card that belongs to a cluster this is the other half of the phone
        // gesture: dragged out of the folder and left standing on its own. For one that doesn't,
        // there is nothing here to do — which is what releasing on the board has always meant.
        if src.clusterId != nil, boardFrame.contains(point) { return .leaveCluster }
        return nil
    }

    /// Carry out what the drag was aiming at: join a task, form one, or walk out of the one it was
    /// in. Dropped on a cluster it joins that one; dropped on a loose card, `ensureCluster` makes a
    /// fresh cluster named after that card and both end up in it.
    func applyClusterDrop(_ dragged: UUID, _ drop: ClusterDrop) {
        // The same operation the dock's Leave Cluster zone performs, reached by the other gesture.
        if drop == .leaveCluster { removeFromCluster(dragged); return }
        if case .project(let p) = drop { moveTerminal(dragged, toProject: p); return }
        audited(AuditIntent("terminal.group",
                            categories: ["configuration"],
                            target: auditTarget(terminal: dragged),
                            message: "grouped into a cluster")) {
            let cluster: UUID?
            switch drop {
            case .cluster(let c): cluster = c
            case .card(let t):    cluster = ensureCluster(for: t)
            case .leaveCluster,
                 .project:        cluster = nil     // both returned above
            }
            guard let cluster,
                  let i = terminals.firstIndex(where: { $0.id == dragged }),
                  terminals[i].clusterId != cluster else { return }
            terminals[i].clusterId = cluster
            pruneClusters()          // the card it left behind may have emptied its old cluster
            save()
        }
    }

    /// SwiftUI can discard the source (e.g. it leaves Running Now mid-drag) without
    /// delivering onEnded. Watch the physical button only while a card is lifted.
    /// Two released samples give the normal mouse-up callback time to commit the drop.
    private func watchDragRelease() {
        dragButtonReleased = false
        let timer = Timer(timeInterval: 0.075, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.dragReleaseTimer === timer else { timer.invalidate(); return }
                let up = NSEvent.pressedMouseButtons & 1 == 0
                if up && self.dragButtonReleased { self.cancelDrag() }
                self.dragButtonReleased = up
            }
        }
        dragReleaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func dragEnded(_ id: UUID, at point: CGPoint) {
        guard draggingTerminalId == id else { return }
        let zone = zoneAt(point)
        // What was highlighted, not what a fresh hit-test says: the drop belongs to the thing the
        // user could see was lit.
        let drop = boardFrame.contains(point) && !dockFrame.contains(point) ? clusterDrop : nil
        cancelDrag()
        guard terminals.contains(where: { $0.id == id }) else { return }
        if let zone { perform(zone, on: id) }
        else if let drop { applyClusterDrop(id, drop) }
    }

    func cancelDrag() {
        dragReleaseTimer?.invalidate()
        dragReleaseTimer = nil
        guard draggingTerminalId != nil else { return }
        draggingTerminalId = nil
        hoveredZone = nil
        hoveredTreeZone = false
        clusterDrop = nil
        zoneFrames.removeAll()
    }

    private func zoneAt(_ p: CGPoint) -> DragZone? {
        zoneFrames.first(where: { $0.value.contains(p) })?.key
    }

    private func perform(_ zone: DragZone, on id: UUID) {
        switch zone {
        case .done:         toggleSubtaskDone(id)
        case .duplicate:    duplicateTerminal(id)
        case .rename:       requestRename(id)
        case .tree:         openSessionTree(id)
        case .share:        openShareWindow(id)
        case .leaveCluster: removeFromCluster(id)
        case .remove:       removeTerminal(id)
        }
    }

    func setStatus(_ id: UUID, _ s: TermStatus) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        enterStatus(s, at: idx)
    }

    /// The one place a terminal's status changes, so the run clock cannot drift from it.
    ///
    /// The clock belongs to the *turn*, not to the status. It starts when work starts, survives a
    /// permission prompt in the middle of that work — approving must not restart the count at zero —
    /// and only stops when the turn does. The transition is what matters, not the assignment:
    /// `PreToolUse`/`PostToolUse` restate `working` many times per turn, and restarting on each
    /// would report the age of the last tool call instead of the run.
    func enterStatus(_ s: TermStatus, at idx: Int) {
        if s == .closed || s == .exited || s == .shell {
            let id = terminals[idx].id
            agentStarted[id] = nil
            codexProgress[id] = nil
            codexScreenApproval.remove(id)
            adapters.stopped(id)
            if s != .shell { adapters.closed(id) }
        }
        switch s {
        case .working:
            if terminals[idx].runningSince == nil { terminals[idx].runningSince = runStart(at: idx) }
        case .needsYou:
            break                                   // same turn, waiting on you — keep counting
        case .idle, .shell, .closed, .exited:
            // Only a run that came back to the prompt "finished"; one cut off by a closed window
            // or an exited process is drawn as what it became.
            if s == .idle, terminals[idx].runningSince != nil { runEndedAt[terminals[idx].id] = Date() }
            finishRun(at: idx, endedBy: s.label)
        }
        let old = terminals[idx].status
        if old != s {
            if old == .working || old == .needsYou { flushLive(only: terminals[idx].id) }
            terminals[idx].status = s
            pm.statusChanged(terminals[idx], from: old, to: s)
        }
    }

    /// A run ended: freeze its length on the card and write it down.
    ///
    /// Logged here rather than derived later because this is the only moment it is known — the
    /// transcript records what the agent did, never how long it took, and the start time is about
    /// to be cleared. `endedBy` says what stopped it (returned, needs-you never appears here, the
    /// window closed, a new prompt arrived), which is the difference between a turn that finished
    /// and one that was cut off.
    func finishRun(at idx: Int, endedBy: String) {
        guard let since = terminals[idx].runningSince else { return }
        let seconds = max(0, Int(Date().timeIntervalSince(since)))
        terminals[idx].runningSince = nil
        lastFinishedRun[terminals[idx].id] = (since, Date())
        scheduleCommitCounts()           // a turn that ended may have committed
        terminals[idx].lastRunSeconds = seconds
        let t = terminals[idx]
        FV.log("run finished: term=\(t.name) after=\(RelativeTime.clock(seconds: seconds)) " +
               "(\(seconds)s) ended=\(endedBy)")
        audit.emit("fleetview.terminal.run_finished",
                   categories: ["process"],
                   message: "\(t.name) ran for \(RelativeTime.clock(seconds: seconds))",
                   target: auditTarget(terminal: t.id),
                   data: ["run.seconds": .int(seconds), "run.ended_by": .string(endedBy)],
                   durationNanos: seconds * 1_000_000_000)
    }

    /// When a run starting now began: now — or, when this terminal's last run stopped less than
    /// `resumeWindow` ago, that run's start, so the clock goes on from where it was.
    ///
    /// The stop has already been logged as `run_finished` by then, with the seconds so far. The
    /// resumption is logged too, so the next `run_finished` — which counts from the same start — is
    /// read as covering that one rather than as a second run.
    private func runStart(at idx: Int) -> Date {
        let id = terminals[idx].id, now = Date()
        guard let last = lastFinishedRun.removeValue(forKey: id),
              now.timeIntervalSince(last.end) < Self.resumeWindow else { return now }
        let gap = Int(now.timeIntervalSince(last.end)), carried = Int(last.end.timeIntervalSince(last.start))
        FV.log("run resumed: term=\(terminals[idx].name) after a \(gap)s gap, clock carries \(carried)s")
        audit.emit("fleetview.terminal.run_resumed",
                   categories: ["process"],
                   message: "\(terminals[idx].name) carried on after \(gap)s",
                   target: auditTarget(terminal: id),
                   data: ["run.gap_seconds": .int(gap), "run.carried_seconds": .int(carried)])
        return last.start
    }

    /// The user pressed Escape (Claude's interrupt) — if the agent was working, the turn just ended,
    /// so clear the stuck "working" immediately (no Stop hook fires on an interrupt).
    func handleInterrupt(_ id: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        terminals[idx].lastActivity = Date()   // pressing Esc is a real interaction
        // Whether Escape interrupts is up to the CLI; one with an adapter says so itself.
        guard terminals[idx].status == .working, terminals[idx].adapted == nil else { return }
        enterStatus(.idle, at: idx)
        save()
    }

    /// Apply a Claude Code hook event (delivered by EventWatcher) to the matching terminal.
    func handleHookEvent(_ ev: EventWatcher.Event) {
        guard let uid = UUID(uuidString: ev.term),
              let idx = terminals.firstIndex(where: { $0.id == uid }) else { return }
        if adapters.intercepts(ev, at: idx) { return }
        // A Codex multi-agent worker is a thread inside this terminal's own codex process, so it
        // inherits FLEETVIEW_TERM_ID and its hooks arrive as this terminal's — carrying the
        // conversation's session_id but the WORKER's rollout as transcript_path. Only that
        // rollout's head tells them apart; hook.sh cannot, and neither can the session id.
        let worker = ev.transcriptPath.map(CodexTree.isWorkerRollout) ?? false
        if !ev.writtenPaths.isEmpty { FileEdits.shared.note(ev.writtenPaths, terminal: terminals[idx]) }
        // Everything this hook provokes is the agent's (or the shell's) doing, not the user's at the
        // keyboard — declaring it once here attributes the whole cascade correctly.
        AuditContext.with(hookActor(ev, terminal: terminals[idx])) {
            auditHookEvent(ev, terminal: uid, worker: worker)
            if worker { applyWorkerEvent(ev, idx: idx) } else { applyHookEvent(ev, uid: uid, idx: idx) }
        }
        if !worker { pm.hookEvent(ev, terminal: uid) }      // the PM's transcript copy
    }

    /// An agent CLI with an adapter spoke (delivered by EventWatcher).
    func handleAgentReport(_ r: AgentReport) {
        guard let t = terminals.first(where: { $0.id == r.term }) else { return }
        AuditContext.with(AuditActor(kind: .agent, id: r.session ?? t.adapted?.session, name: t.name, agentKind: r.agent)) {
            adapters.report(r)
        }
    }

    /// A hook fired → real agent/shell activity in this terminal. Written at a 5s granularity,
    /// because a normal write to `terminals` publishes and a fresh Date is never value-equal. Doing it on
    /// every event re-rendered the WHOLE board, and PreToolUse/PostToolUse arrive in bursts many
    /// times a second (they are ~95% of the event log). Nothing displays it more finely than
    /// that — the card's age label is in whole minutes. And put on the board with the other live
    /// figures (`queueLive`), not on its own.
    func noteHookActivity(at idx: Int) {
        let now = Date()
        let id = terminals[idx].id
        if (pendingActivity[id] ?? terminals[idx].lastActivity).map({ now.timeIntervalSince($0) >= 5 }) ?? true {
            pendingActivity[id] = now
            queueLive()
        }
    }

    // MARK: Live figures, put on the board together

    /// Token curves and activity stamps that have arrived and are not on the board yet.
    private var pendingTokens: [UUID: (path: String, series: [TokenSample], total: Int)] = [:]
    private var pendingActivity: [UUID: Date] = [:]
    private var liveFlush: DispatchWorkItem?

    /// How long a running card's token count and activity stamp may wait to be shown.
    ///
    /// Coalesce bursts across all cards. A turn's end flushes just that card.
    static let liveBatch: TimeInterval = 2

    private func queueLive() {
        guard liveFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.liveFlush = nil
            self?.flushLive()
        }
        liveFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveBatch, execute: work)
    }

    private func flushLive(only target: UUID? = nil) {
        let ids = target.map { Set([$0]) } ?? Set(pendingTokens.keys).union(pendingActivity.keys)
        for id in ids {
            let tokens = pendingTokens.removeValue(forKey: id)
            let stamp = pendingActivity.removeValue(forKey: id)
            guard let i = terminals.firstIndex(where: { $0.id == id }) else { continue }
            // A resume can replace the conversation between parsing and this batch.
            if let tokens, terminals[i].transcriptPath == tokens.path {
                applyTokenRefresh(id, series: tokens.series, total: tokens.total)
            }
            if let stamp { applyActivity(id, at: stamp) }
        }
    }

    func applyActivity(_ id: UUID, at stamp: Date) {
        guard let i = terminals.firstIndex(where: { $0.id == id }),
              stamp > (terminals[i].lastActivity ?? .distantPast) else { return }
        if terminals[i].status == .working, terminals[i].runningSince != nil {
            // A working card shows its running clock and is absent from Recent.
            terminalRows[i].lastActivity = stamp
            figuresChanged(terminalRows[i].projectId)
        } else {
            terminals[i].lastActivity = stamp   // Recent may need to reorder
        }
    }

    /// A hook from one of the terminal's Codex workers: activity, and nothing else.
    ///
    /// Applied like any other hook, a worker's event rebound the card to the worker's rollout and
    /// set it "working", so the card's conversation, status, token count and resume target followed
    /// whichever worker had acted last. One run on 2026-09-24 rebound its card 20,477 times in two
    /// days, every event also queuing a rewrite of state.json. The card belongs to the conversation;
    /// the conversation's own hooks and rollout keep deciding all of that.
    ///
    /// The one thing a worker can need is you: an approval it waits on is shown, and only that
    /// worker's next tool call — not the conversation's, which carries on meanwhile — clears it.
    private func applyWorkerEvent(_ ev: EventWatcher.Event, idx: Int) {
        let id = terminals[idx].id
        let thread = ev.transcriptPath.map { CodexTree.sessionId(fromRollout: $0) } ?? "-"
        FV.log("evt=\(ev.event) term=\(terminals[idx].name) worker=\(thread.prefix(8))")
        noteHookActivity(at: idx)
        switch ev.event {
        case "PermissionRequest":
            guard terminals[idx].status != .needsYou else { break }
            enterStatus(.needsYou, at: idx)
            workerNeedsYou.insert(id)
            save()
        case "PreToolUse", "PostToolUse":
            // Through to `working` rather than to a guess: the status poll settles working/idle
            // from the conversation's rollout within the second.
            guard workerNeedsYou.remove(id) != nil, terminals[idx].status == .needsYou else { break }
            enterStatus(.working, at: idx)
            save()
        default:
            break
        }
    }

    private func applyHookEvent(_ ev: EventWatcher.Event, uid: UUID, idx: Int) {
        FV.log("evt=\(ev.event) term=\(terminals[idx].name) src=\(ev.source ?? "-") msg=\(ev.message ?? "-")")
        noteHookActivity(at: idx)
        if let sid = ev.sessionId, terminals[idx].sessionId != sid { terminals[idx].sessionId = sid }
        if let tp = ev.transcriptPath {
            if terminals[idx].transcriptPath != tp { terminals[idx].transcriptPath = tp }
            // Tell Claude vs Codex apart by where the transcript lives (drives the card's colour cue),
            // and `sp-claude` from `claude` by the path it was reported under — the transcript itself
            // may sit in a folder both of them share.
            if let home = ev.reporter {
                if terminals[idx].agentKind != home.kind { terminals[idx].agentKind = home.kind }
                if terminals[idx].subPool != home.viaSubPool { terminals[idx].subPool = home.viaSubPool }
                if terminals[idx].adapted != nil { terminals[idx].adapted = nil }
            }
        }

        switch ev.event {
        case "UserPromptSubmit":
            // A new prompt closes the run before it out — otherwise its length would be overwritten
            // unrecorded — even when the card never left `working` (a queued follow-up). The clock
            // then starts again, unless that run stopped within `resumeWindow`: "继续" after an Esc
            // is the same piece of work, and so is a follow-up sent while the agent was still going.
            finishRun(at: idx, endedBy: "new prompt")
            // Offered until it is sent again (or ten minutes): the prompt that cleared it out of the
            // composer is usually a different one, sent on top of it.
            if let r = returnedPrompts[uid], let p = ev.prompt, Submit.squeeze(p) == Submit.squeeze(r.text) {
                returnedPrompts[uid] = nil
            }
            terminals[idx].runningSince = runStart(at: idx)
            terminals[idx].status = .working
            if let p = ev.prompt.flatMap(PromptText.clean) {
                terminals[idx].lastPrompt = p.replacingOccurrences(of: "\n", with: " ")
            }
        case "PreToolUse", "PostToolUse":
            // A tool is starting/finishing → the agent is actively working. Crucially this clears a
            // prior "needs you" the moment the user approves a permission prompt (Claude & Codex).
            if terminals[idx].status != .working { enterStatus(.working, at: idx) }
        case "PermissionRequest":
            // Codex fires this before an approval prompt (Claude uses "Notification", handled below).
            // The conversation's own approval now — a worker's tool call must not be what clears it.
            workerNeedsYou.remove(uid)
            enterStatus(.needsYou, at: idx)
        case "Stop":
            enterStatus(.idle, at: idx)
            noteReportedTriggers(ev, terminal: uid)
        case "Notification":
            // The Notification hook fires for BOTH permission requests and idle "waiting for input".
            // Only a permission/approval request is a genuine "needs you"; idle just means returned.
            let msg = (ev.message ?? "").lowercased()
            if msg.contains("permission") || msg.contains("approve") || msg.contains("approval") || msg.contains("confirm") {
                enterStatus(.needsYou, at: idx)
            } else if msg.contains("waiting") || msg.contains("finished") || msg.contains("idle") {
                enterStatus(.idle, at: idx)   // explicit idle signal clears a stuck "working" (e.g. after an interrupt)
            } else if terminals[idx].status != .working {
                enterStatus(.idle, at: idx)
            }
        case "SessionStart":
            // A Claude session is now active → leave "shell", show as an agent terminal.
            if terminals[idx].status != .working && terminals[idx].status != .needsYou {
                enterStatus(.idle, at: idx)
            }
            // A new process holds none of the old one's crons or background work.
            if ev.source == "startup" || ev.source == "resume" { forgetReportedTriggers(uid) }
            // Any session but the fork itself is past it: a `/clear` in a fork that has its own file
            // by then must read as the empty conversation it is, not as the one it was forked from.
            if ev.source != "fork" { terminals[idx].forkedFrom = nil }
            if ev.source == "startup" {
                terminals[idx].lastPrompt = ""                    // brand-new session, no prompt yet
            } else if let tp = ev.transcriptPath {
                loadLatestPrompt(termId: uid, path: tp)           // resume/compact/clear → recover latest prompt
            }
        case "ShellCommandDone":
            if let command = ev.cmdId, agentStarted[uid]?.cmdID == command {
                agentStarted[uid] = nil
                if terminals[idx].agentKind == .codex && terminals[idx].status.isOpen {
                    enterStatus(.shell, at: idx)
                }
            }
        case "ShellCommand":
            // Which Codex is starting is read first, quiet or not. For `sp-codex`, whose hooks never
            // fire (see CodexHookInstaller), this command line is the only word the card ever gets
            // that it is a Codex terminal at all — and so the only thing that starts its status poll.
            // Not for Claude: its hooks say which CLI ran which conversation, and a command line only
            // says what was typed — `claude update` in an `sp-claude` card would relabel the card.
            if let c = ev.command, let home = AgentHome.launched(by: c) {
                agentStarted[uid] = (Date(), c, ev.cwd ?? terminals[idx].cwd, ev.cmdId)
                codexProgress[uid] = nil
                if home.kind == .codex {
                    terminals[idx].agentKind = .codex
                    terminals[idx].subPool = home.viaSubPool
                    terminals[idx].adapted = nil
                    enterStatus(.idle, at: idx)
                    break
                }
            }
            // A plain (non-claude) command ran at the zsh prompt → back to "shell", show the command.
            // `claude` still reports itself so the *act of starting an agent* is audited, but it must
            // not drag the card back to "shell" — its own hooks own the status from here.
            guard !ev.quiet else { break }
            enterStatus(.shell, at: idx)
            if let c = ev.command, !c.isEmpty { terminals[idx].lastPrompt = c }
        default:
            break
        }
        // Refresh the token curve from the transcript as the turn progresses (skipped if unchanged).
        if let tp = terminals[idx].transcriptPath,
           ["Stop", "PostToolUse", "PreToolUse", "SessionStart"].contains(ev.event) {
            refreshTokens(uid, path: tp, mode: ev.event == "Stop" ? .immediate : .periodic)
        }
        refreshTreeChips()
        save()
    }

    /// Read a resumed session's transcript off the main thread and show its latest user prompt.
    private func loadLatestPrompt(termId: UUID, path: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let prompt = Transcript.latestUserPrompt(path: path), !prompt.isEmpty else { return }
            Task { @MainActor in
                guard let self, let i = self.terminals.firstIndex(where: { $0.id == termId }) else { return }
                guard self.terminals[i].transcriptPath == path else { return }
                self.terminals[i].lastPrompt = prompt
                self.save()
            }
        }
    }

    // MARK: - Token usage

    /// One at a time. A first read of a long session is a second or more of parsing, and at launch
    /// every terminal asks at once — on the shared concurrent queue those ran side by side and their
    /// peaks added up. After the first read each one is incremental and takes milliseconds.
    private static let tokenQueue = DispatchQueue(label: "fun.puzhen.fleetview.tokens", qos: .utility)

    /// Re-read a terminal's transcript off the main thread and update its new-token curve + total.
    /// Cheap: debounced to ~1s (force-through on turn end), and skips the parse when the file is unchanged.
    enum TokenRefresh { case periodic, changed, immediate }

    func refreshTokens(_ termId: UUID, path: String, mode: TokenRefresh = .periodic) {
        let now = Date()
        if mode == .periodic, let last = lastTokenRefreshAt[termId], now.timeIntervalSince(last) < 1.0 { return }
        lastTokenRefreshAt[termId] = now
        let prev = lastParsedTranscriptSize[termId]
        Self.tokenQueue.async { [weak self] in
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
            if mode == .periodic, let size, let prev, size == prev { return }
            let series = TokenUsage.series(path: path).map { TokenSample(t: $0.t, newTokens: $0.cumulativeNew) }
            let total = series.last?.newTokens ?? 0
            Task { @MainActor in
                guard let self, self.terminals.first(where: { $0.id == termId })?.transcriptPath == path else { return }
                if let size { self.lastParsedTranscriptSize[termId] = size }
                self.pendingTokens[termId] = (path, series, total)
                if mode == .immediate { self.flushLive(only: termId) }
                else { self.queueLive() }
            }
        }
    }

    /// A re-read transcript's token curve and total, onto the board.
    func applyTokenRefresh(_ termId: UUID, series: [TokenSample], total: Int) {
        // Most re-reads find the curve as it was — the transcript grew by a tool result, not by a
        // reply — and an equal write is still an update of the whole board.
        guard let i = terminals.firstIndex(where: { $0.id == termId }) else { return }
        let projectID = terminalRows[i].projectId
        let curveChanged = tokenSeries[termId] != series
        let totalChanged = terminalRows[i].newTokens != total
        if curveChanged {
            tokenSeries[termId] = series
            tokenChartable[projectID] = nil
        }
        if totalChanged {
            terminalRows[i].newTokens = total
            figuresChanged(termId)
        }
        if totalChanged || curveChanged { figuresChanged(projectID) }
    }

    /// Total new tokens used across a project's terminals.
    func projectNewTokens(_ projectId: UUID) -> Int {
        terminals.filter { $0.projectId == projectId }.reduce(0) { $0 + $1.newTokens }
    }

    /// Merge every member terminal's cumulative curve into one project curve over time (sum of
    /// sessions): diff each session to per-interval deltas, merge by time, re-accumulate.
    func projectTokenCurve(_ projectId: UUID) -> [TokenSample] {
        let ids = terminals.filter { $0.projectId == projectId }.map { $0.id }
        var deltas: [(Date, Int)] = []
        for id in ids {
            guard let s = tokenSeries[id], !s.isEmpty else { continue }
            var prev = 0
            for pt in s { deltas.append((pt.t, pt.newTokens - prev)); prev = pt.newTokens }
        }
        guard !deltas.isEmpty else { return [] }
        deltas.sort { $0.0 < $1.0 }
        var cum = 0
        return deltas.map { entry in cum += entry.1; return TokenSample(t: entry.0, newTokens: cum) }
    }

    /// New tokens a project accrued in the last `seconds` (default 60) — a live "tokens/min" rate.
    func projectTokensRecent(_ projectId: UUID, now: Date, seconds: TimeInterval = 60) -> Int {
        let cutoff = now.addingTimeInterval(-seconds)
        var sum = 0
        for t in terminals where t.projectId == projectId {
            guard let s = tokenSeries[t.id], let last = s.last else { continue }
            let base = s.last(where: { $0.t <= cutoff })?.newTokens ?? 0
            sum += max(0, last.newTokens - base)
        }
        return sum
    }

    /// Per-turn token *increments* aggregated into FIXED absolute-time buckets over the last `window`
    /// (default 1h). Fixed buckets (not data-relative) keep every bar in a stable x position — new data
    /// only grows the rightmost bar instead of reshuffling the whole chart. Each sample's `newTokens`
    /// is the increment, not a running total.
    func projectTokenDeltas(_ projectId: UUID, window: TimeInterval = 3600, bars: Int = 40) -> [TokenSample] {
        let cutoff = Date().addingTimeInterval(-window)
        let width = max(1, window / Double(bars))
        var sums: [Double: Int] = [:]   // bucket-start (ref-date seconds) → tokens
        for t in terminals where t.projectId == projectId {
            guard let s = tokenSeries[t.id], !s.isEmpty else { continue }
            var prev = 0
            for pt in s {
                let d = pt.newTokens - prev; prev = pt.newTokens
                guard d > 0, pt.t >= cutoff else { continue }
                let slot = (pt.t.timeIntervalSinceReferenceDate / width).rounded(.down) * width
                sums[slot, default: 0] += d
            }
        }
        return sums.keys.sorted().map {
            TokenSample(t: Date(timeIntervalSinceReferenceDate: $0 + width / 2), newTokens: sums[$0]!)
        }
    }

    /// Most recent token-event time across a project (for the chart's "updated" caption).
    func projectLastTokenTime(_ projectId: UUID) -> Date? {
        terminals.filter { $0.projectId == projectId }.compactMap { tokenSeries[$0.id]?.last?.t }.max()
    }

    // MARK: - Remote (web) access

    /// One address the web dashboard answers on.
    struct WebAddress: Identifiable, Equatable {
        let label: String
        let reach: String     // who can actually open it
        let url: String
        var id: String { url }
    }

    /// Every address the dashboard answers on, best first.
    ///
    /// Both, not the better one. `Tooling.preferredIP` collapses these to Tailscale whenever the
    /// tailnet is up, which hid the LAN address on exactly the machine that has both — and on the
    /// same Wi-Fi the LAN address is the one worth having: it needs nothing installed on the phone,
    /// it does not leave the house, and it still works on the evening the tailnet does not.
    var webDashboardAddresses: [WebAddress] {
        guard web.port > 0 else { return [] }
        var out: [WebAddress] = []
        if let ip = Tooling.tailscaleIP() {
            out.append(WebAddress(label: "Tailscale", reach: L(.webReachTailscale),
                                  url: "http://\(ip):\(web.port)/"))
        }
        if let ip = Tooling.lanIP() {
            out.append(WebAddress(label: L(.webLabelLAN), reach: L(.webReachLAN),
                                  url: "http://\(ip):\(web.port)/"))
        }
        return out
    }

    /// The address to lead with (for the QR and anything that can only hold one). nil until the
    /// server is up.
    var webDashboardURL: String? { webDashboardAddresses.first?.url }

    /// Route a web request to (httpStatus, contentType, body). Called on the main actor by WebServer.
    func webResponse(path: String, query: [String: String]) -> (String, String, Data) {
        if path == "/manager" || path.hasPrefix("/manager/") { return pm.webResponse(path: path, query: query) }
        switch path {
        case "/", "/index.html":
            // The seed's colours go in with the page, so its first paint is already right; after that
            // the page follows `seed` in /state through /theme.css.
            let theme = ThemeStore.shared
            let html = WebDashboardPage.html.replacingOccurrences(
                of: "</head>",
                with: "<style id=\"seedcss\" data-seed=\"\(ThemeStore.hex(theme.seed))\">\(theme.dashboardCSS())</style>\n</head>",
                options: [], range: WebDashboardPage.html.range(of: "</head>"))
            return ("200 OK", "text/html; charset=utf-8", Data(html.utf8))
        case "/theme.css":
            // `?seed=` is one device's own choice (the dashboard's 配色 sheet); without it, the Mac's.
            if let seed = query["seed"].flatMap(ThemeStore.parseHex) {
                return ("200 OK", "text/css; charset=utf-8",
                        Data(ThemeStore.dashboardCSS(MaterialScheme(seed: seed)).utf8))
            }
            return ("200 OK", "text/css; charset=utf-8", Data(ThemeStore.shared.dashboardCSS().utf8))
        case "/theme.json":
            // The sheet's choices: the Mac's seed and the presets, each with its swatch.
            var presets = MaterialScheme.presets.map { p -> [String: Any] in
                var sw = ThemeStore.swatch(p.seed)
                sw["name"] = p.name
                return sw
            }
            presets.insert(ThemeStore.swatch(ThemeStore.shared.seed).merging(["name": "mac"]) { $1 }, at: 0)
            let body = try? JSONSerialization.data(withJSONObject: ["presets": presets])
            return ("200 OK", "application/json", body ?? Data("{}".utf8))
        case "/state":
            return ("200 OK", "application/json", webState().body)
        case "/update":
            func orNull(_ v: Any?) -> Any { v ?? NSNull() }
            // The self-update from afar — the only way a headless board can update, and the way to
            // update a Mac nobody is sitting at (`project-manager update`). `?check=1` asks GitHub now
            // (the answer shows up in the next GET); `?install=<version>` installs what is on offer.
            if query["check"] == "1" { updates.check(force: true) }
            if let v = query["install"] {
                let err = SelfUpdate.installRemotely(v, updates: updates)
                let o: [String: Any] = ["started": err == nil, "error": orNull(err)]
                return (err == nil ? "200 OK" : "409 Conflict", "application/json",
                        (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8))
            }
            var o: [String: Any] = ["current": FV.shortVersion, "version": FV.version, "headless": Headless.active,
                                    "status": orNull(updates.status), "log": SelfUpdate.logTail(20)]
            if let r = updates.available {
                o["available"] = ["version": r.version, "url": r.url, "asset": orNull(r.assetURL),
                                  "blocked": orNull(SelfUpdate.precheck(r)?.localizedDescription)] as [String: Any]
            } else {
                o["available"] = NSNull()
            }
            return ("200 OK", "application/json", (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8))
        case "/open":
            guard let s = query["id"], let id = UUID(uuidString: s) else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            if let ep = webOpenTerminal(id),
               let body = try? JSONEncoder().encode(["url": ep.url, "port": String(ep.port)]) {
                return ("200 OK", "application/json", body)   // client rebuilds URL from its own host (LAN / Tailscale)
            }
            return ("409 Conflict", "application/json", Data(#"{"error":"not open"}"#.utf8))
        case "/new":
            guard let s = query["projectId"], let pid = UUID(uuidString: s) else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            let t = newTerminal(projectId: pid)
            if let t { pm.noteCreated(t) }        // the PM's worker, when the PM's card asked for it
            let body = try? JSONEncoder().encode(["id": t?.id.uuidString ?? ""])
            return ("200 OK", "application/json", body ?? Data("{}".utf8))
        case "/workspace":
            // Folders the web may open as projects (see AppState+Workspace).
            return ("200 OK", "application/json", workspaceListing())
        case "/project/open":
            guard let raw = query["path"], let path = workspaceFolder(raw) else {
                return ("400 Bad Request", "application/json",
                        Data(#"{"error":"only folders directly inside ~/PycharmProjects"}"#.utf8))
            }
            addProject(path: path)                 // dedupes by path: opening twice is a no-op
            let id = projects.first(where: { $0.path == path })?.id.uuidString ?? ""
            let body = try? JSONEncoder().encode(["id": id])
            return ("200 OK", "application/json", body ?? Data("{}".utf8))
        case "/project/close":
            // Take a project off the board again — what `subagent` does after a job it opened the
            // project for, so a job leaves the board as it found it. Refused while anything in it is
            // still running: that is someone's work, and removing the project would kill it.
            guard let s = query["id"], let pid = UUID(uuidString: s), let proj = project(pid) else {
                return ("404 Not Found", "application/json", Data(#"{"error":"no such project"}"#.utf8))
            }
            let live = terminals.filter { $0.projectId == pid && $0.status != .closed && $0.status != .exited }
            if !live.isEmpty {
                let body = try? JSONSerialization.data(withJSONObject: [
                    "error": "\(proj.name) has \(live.count) card(s) still running: " + live.map(\.name).joined(separator: ", ")])
                return ("409 Conflict", "application/json", body ?? Data("{}".utf8))
            }
            removeProject(pid)                     // its closed cards go to the drawer, as on the board
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/action":
            guard let s = query["id"], let id = UUID(uuidString: s), let act = query["do"] else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            webAction(id, act, name: query["name"], query: query)
            if act == "show", windowState(id) != .open {
                return ("409 Conflict", "application/json", Data(#"{"error":"no terminal window"}"#.utf8))
            }
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/type":
            guard let s = query["id"], let id = UUID(uuidString: s) else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            // `wait=1` is answered by WebServer once the submit is confirmed; this is the
            // fire-and-forget form, for callers that do not need to know.
            webType(id, text: query["text"] ?? "", enter: query["enter"] == "1")
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/key":
            guard let s = query["id"], let id = UUID(uuidString: s), let k = query["k"] else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            remote.sendKey(id, k)
            markActivity(id)
            // Interrupting ends the turn without any hook firing (there's no Stop event for a
            // cancelled turn), so the card and the chat would sit on "running" forever. The desktop
            // Esc monitor already corrects this locally; do the same for a remote interrupt.
            if k == "Escape" || k == "C-c" { handleInterrupt(id) }
            // Claude gives a prompt it was interrupted on before answering back to its composer,
            // where the web cannot see it and the next message would be typed on the end of it.
            if k == "Escape", let t = terminals.first(where: { $0.id == id }), t.adapted == nil, case let prompt = t.lastPrompt, !prompt.isEmpty {
                remote.reclaimComposer(id, prompt: prompt) { text in
                    guard let text else { return }
                    // The prompt as sent, unless more had been typed after it (a message sent on top
                    // of an earlier returned one): then all of it, its screen wrapping undone.
                    let back = Submit.squeeze(text).count > Submit.squeeze(prompt).count + 1
                        ? AppState.unwrap(text) : prompt
                    Task { @MainActor [weak self] in
                        self?.returnedPrompts[id] = (back, Date())
                        FV.log("esc: took the returned prompt back out of \(id.uuidString.prefix(8))'s composer")
                    }
                }
            }
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/scroll":
            guard let s = query["id"], let id = UUID(uuidString: s) else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            remote.scroll(id, up: query["dir"] != "down")
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/note":
            // Manage the shared Notes list from the web (it drives the quick-command chips) and,
            // through the same route, from another FleetView mirroring this list in its sidebar.
            // `upd` exists so an edit stays an edit: delete-then-add would give the note a new id
            // and move it to the end of everyone's list for a change of one character.
            if let add = query["add"] { addNote(add) }
            else if let u = query["upd"], let nid = UUID(uuidString: u) {
                updateNote(nid, text: query["text"] ?? "")
            }
            else if let d = query["del"], let nid = UUID(uuidString: d) { removeNote(nid) }
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/trigger/cancel":
            // `key` is what `/triggers` listed; `wakeup` is what it worked out from the transcript,
            // passed back so this answer does not have to read the transcript on the main actor.
            guard let s = query["id"], let id = UUID(uuidString: s), let key = query["key"] else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            guard let trig = triggers(for: id).first(where: { $0.key == key }) else {
                return ("404 Not Found", "application/json", Self.errorJSON(L(.trigGone)))
            }
            if let why = cancelTrigger(trig, on: id, wakeup: query["wakeup"] == "1") {
                return ("409 Conflict", "application/json", Self.errorJSON(why))
            }
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/archive":
            // A project's removed cards — the desktop's 🗃 drawer, which `history` in /state counts.
            guard let s = query["projectId"], let pid = UUID(uuidString: s) else {
                return ("400 Bad Request", "application/json", Data(#"{"error":"bad id"}"#.utf8))
            }
            let now = Date()
            let rows: [[String: Any]] = archived(inProject: pid).map { row in
                [
                    "id": row.id.uuidString, "name": row.name, "agent": row.agentKind.label,
                    "prompt": row.lastPrompt, "tokens": row.newTokens, "cwd": row.cwd,
                    // Elapsed seconds rather than dates, as /state does: the phone's clock is its own.
                    "removed": max(0, Int(now.timeIntervalSince(row.removedAt))),
                    "active": row.lastActivity.map { max(0, Int(now.timeIntervalSince($0))) } ?? -1,
                ]
            }
            return ("200 OK", "application/json",
                    (try? JSONSerialization.data(withJSONObject: rows)) ?? Data("[]".utf8))
        case "/archive/restore":
            // Back onto the board with its conversation resumed — what dragging a row out of the
            // desktop drawer does (restoreConversation finds the row by its transcript).
            guard let s = query["id"], let id = UUID(uuidString: s),
                  let row = terminalArchive.first(where: { $0.id == id }), let path = row.transcriptPath else {
                return ("404 Not Found", "application/json", Data(#"{"error":"no such removed card"}"#.utf8))
            }
            let sid = row.sessionId ?? (AgentHome.isCodex(path)
                ? CodexTree.sessionId(fromRollout: path)
                : ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
            let (status, body) = restoreConversation(path: path, sid: sid)
            return (status, "application/json",
                    (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8))
        case "/adapters":
            return ("200 OK", "application/json", adapters.listing())
        case "/favicon.ico":
            // Answer once instead of 404-ing forever: browsers ask unprompted and keep retrying.
            return ("204 No Content", "image/x-icon", Data())
        case "/select":
            // A beacon: the web page tells the server which terminal the user opened. Without it,
            // "what were they looking at" would have to be guessed from a polling endpoint, whose
            // meaning would drift the moment the poll interval changed.
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/restore":
            // `project-manager restore <session-id>` (see restoreConversation).
            let (status, body) = restoreConversation(query["sid"] ?? "")
            return (status, "application/json",
                    (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8))
        case "/geo":
            // The page's location report — a fix, a refusal, or "insecure context". WebAudit logs it
            // only for a 2xx, and this route did not exist: every report since July came back 404
            // and was filed as a denied request, so not one session_geo was ever written.
            return ("200 OK", "application/json", Data(#"{"ok":true}"#.utf8))
        case "/panel":
            // The agent-authored dynamic panel (self-contained HTML). Empty page if none written yet.
            // `?v=<uuid>` replays an archived version instead of the current one.
            if let uuid = query["v"], !uuid.isEmpty {
                guard let html = PanelVersions.shared.html(uuid: uuid) else {
                    return ("404 Not Found", "text/plain", Data("no such panel version".utf8))
                }
                return ("200 OK", "text/html; charset=utf-8", Data(html.utf8))
            }
            let html = (try? String(contentsOf: FV.panelHTML, encoding: .utf8)) ?? "<!doctype html><body></body>"
            return ("200 OK", "text/html; charset=utf-8", Data(html.utf8))
        case "/panel-versions":
            // Newest first; each line is one archived version with its provenance.
            let lines = PanelVersions.shared.recentVersions(limit: min(200, Int(query["limit"] ?? "") ?? 50))
            return ("200 OK", "application/json", Data("[\(lines.joined(separator: ","))]".utf8))
        case "/panel-data":
            // Fast-changing data the panel's own JS polls via fetch('/panel-data').
            let data = (try? Data(contentsOf: FV.panelJSON)) ?? Data("{}".utf8)
            return ("200 OK", "application/json", data)
        case "/panel-meta":
            // Container polls this to know whether a panel exists and when to reload (html changed).
            let attrs = try? FileManager.default.attributesOfItem(atPath: FV.panelHTML.path)
            let exists = attrs != nil
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            // `uuid` is the reliable reload signal: mtime moves when the file is merely touched.
            let body = try? JSONSerialization.data(withJSONObject: [
                "exists": exists ? 1 : 0,
                "mtime": Int(mtime),
                "uuid": PanelVersions.shared.currentUUID ?? "",
            ])
            return ("200 OK", "application/json", body ?? Data(#"{"exists":0,"mtime":0}"#.utf8))
        default:
            return ("404 Not Found", "text/plain", Data("not found".utf8))
        }
    }

    /// What `/conversation` needs from app state. Only this runs on the main actor: reading the
    /// transcript and the screen and encoding the answer are done off it (`ConversationSpec`).
    func conversationSpec(_ id: UUID) -> ConversationSpec {
        let t = terminals.first(where: { $0.id == id })
        // Codex can be ready for input before the first rollout exists. A pointer
        // left by Claude in this same pane belongs to the previous conversation.
        let codex = t?.agentKind == .codex
        let path = transcriptPath(for: id)
            ?? (!codex && t?.status.isAgent == true ? reportedSessionPath(for: id) : nil)
        return ConversationSpec(path: path, cwd: t?.cwd ?? "", ownPrompt: t?.lastPrompt ?? "",
                                status: t?.status.rawValue, shared: path.map(terminalsSharing) ?? 0,
                                tmuxPath: remote.tmuxPath, tmuxSession: RemoteServer.sessionName(for: id),
                                liveCodex: codex && t?.status.isAgent == true, codexSubPool: t?.subPool)
    }

    /// The same for a removed card (`/conversation?arch=`): its transcript as it was left, with no
    /// terminal and so no screen. nil when the drawer has no such row.
    func archivedConversationSpec(_ id: UUID) -> ConversationSpec? {
        guard let row = terminalArchive.first(where: { $0.id == id }) else { return nil }
        let path = row.transcriptPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        return ConversationSpec(path: path, cwd: row.cwd, ownPrompt: row.lastPrompt, status: nil,
                                shared: 0, tmuxPath: nil, tmuxSession: "")
    }

    /// Resolve what `/ask` needs for a terminal: the agent session id (from its transcript), cwd, and
    /// agent kind. nil if no agent session has been captured yet (nothing to fork a query from).
    func askSpec(_ id: UUID) -> AskSpec? {
        guard let t = terminals.first(where: { $0.id == id }), let path = transcriptPath(for: id) else { return nil }
        // A Claude transcript is named for its session; a Codex rollout only carries the thread id
        // inside `rollout-<ts>-<id>[_<rollout>].jsonl`, and the whole stem is no id Codex knows.
        let sid = AgentHome.isCodex(path)
            ? CodexTree.sessionId(fromRollout: path)
            : ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard !sid.isEmpty else { return nil }
        return AskSpec(sessionId: sid, cwd: t.cwd, agent: t.agentKind.rawValue,
                       command: AgentHome.resuming(path, kind: t.agentKind, subPool: t.subPool).command)
    }

    /// The agent transcript file for a terminal: the path its own hooks reported, else — only when
    /// nothing else has claimed it — the newest unclaimed session for that cwd (covers a session
    /// started before hooks caught up).
    ///
    /// The fallback must never hand back another terminal's transcript: several terminals usually
    /// share a project directory, so "newest file in this cwd" would show a brand-new terminal the
    /// conversation belonging to a completely different one.
    func transcriptPath(for id: UUID) -> String? {
        guard let t = terminals.first(where: { $0.id == id }), t.adapted == nil else { return nil }
        // A single resolver binds the card off the main thread. Guessing a second time
        // here used to make the web chat differ from the card and the resume target.
        if t.agentKind == .codex {
            guard let path = lastSessionFile(for: t), AgentHome.isCodex(path) else { return nil }
            if let started = agentStarted[id], t.status.isOpen,
               codexProgress[id]?.path != path,
               !Self.continues(path, since: started.at.addingTimeInterval(-2), command: started.command) {
                return nil
            }
            return path
        }
        // The pointer hook.sh writes for this terminal wins for Claude: it is rewritten on every
        // hook event, so it survives a missed event or a `--resume` that switched sessions.
        if let live = hookSessionPath(for: id) { return live }
        // It names a session whose file does not exist yet: Claude has started and nothing has
        // been said, so there is no conversation — and above all not someone else's. Guessing past
        // this point handed a fresh card the newest unclaimed transcript in its folder.
        //
        // Except a fork, which has said nothing new but carries a whole conversation: until its
        // first message it is the one it was forked from, and that is what its terminal shows.
        if reportedSessionPath(for: id) != nil {
            if let origin = t.forkedFrom, FileManager.default.fileExists(atPath: origin) { return origin }
            return nil
        }
        if let tp = t.transcriptPath, FileManager.default.fileExists(atPath: tp) { return tp }
        // A plain shell has no conversation at all — never guess one for it, or it would inherit
        // some unrelated session from the same project.
        guard t.agentKind != .unknown || t.status.isAgent else { return nil }
        let claimed = Set(terminals.filter { $0.id != id }.compactMap { $0.transcriptPath })
        // Every `projects` folder this card's CLI could be writing into — both, when it has not
        // said which it runs.
        let home = t.subPool.map { AgentHome(kind: .claude, subPool: $0) }
        let files = AgentHome.roots(.claude).filter { home.map($0.homes.contains) ?? true }.flatMap {
            (try? FileManager.default.contentsOfDirectory(
                at: $0.url.appendingPathComponent(FV.claudeSlug(for: t.cwd), isDirectory: true),
                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        let newest = files.filter { $0.pathExtension == "jsonl" && !claimed.contains($0.path) }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
        return newest?.path
    }

    /// The transcript this terminal's agent is writing *right now*, per the pointer its own hook
    /// maintains at ~/.fleetview/sessions/<termId>.json. nil when the terminal has never run an
    /// agent, or the file it names has since been removed.
    ///
    /// hook.sh rewrites that pointer on every event, a Codex worker's included, so after a
    /// multi-agent run it names whichever worker acted last. Read back as is, that sent a reopen to
    /// `codex resume` the worker and a fork to fork it; it is walked up to the conversation instead.
    ///
    /// hook.sh stores the path as the agent reported it, which under sub-pool runs through a temp
    /// dir that is deleted when the session ends — read back as is, every `sp-claude` card would
    /// lose its conversation the moment its agent exited.
    func hookSessionPath(for id: UUID) -> String? {
        // The pointer is from before the adapter's agent, or from a Claude that agent ran.
        guard terminals.first(where: { $0.id == id })?.adapted == nil, let data = try? Data(contentsOf: FV.sessionPointer(for: id)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reported = obj["transcript_path"] as? String else { return nil }
        let path = AgentHome.canonical(reported)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return AgentHome.isCodex(path) ? CodexTree.mainLineRollout(of: path) : path
    }

    /// Is `rollout` what a Codex started at `since` by `command` is writing: touched since, or the
    /// thread the command resumed?
    nonisolated static func continues(_ rollout: String, since: Date, command: String) -> Bool {
        if (CodexSession.modified(rollout) ?? .distantPast) >= since { return true }
        let sid = CodexTree.sessionId(fromRollout: rollout)
        return CodexRollout.resumedID(command) == sid
    }

    /// The Claude session this terminal's hook last named, whether or not its file exists yet —
    /// Claude creates it with the first message, well after SessionStart reports it.
    func reportedSessionPath(for id: UUID) -> String? {
        guard terminals.first(where: { $0.id == id })?.adapted == nil, let data = try? Data(contentsOf: FV.sessionPointer(for: id)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reported = obj["transcript_path"] as? String else { return nil }
        let path = AgentHome.canonical(reported)
        return AgentHome.isCodex(path) ? nil : path
    }

    /// How many terminals point at the same transcript. >1 means the conversation genuinely belongs
    /// to a session several terminals share, so identical chat content is expected, not a bug.
    func terminalsSharing(_ path: String) -> Int {
        terminals.filter { (hookSessionPath(for: $0.id) ?? $0.transcriptPath) == path }.count
    }

    func webQueueCodex(_ id: UUID, side: String?, thread: String, text: String,
                       done: @escaping @Sendable (String) -> Void) {
        remote.queueCodex(id, card: conversationSpec(id), side: side, thread: thread, text: text) { [weak self] result in
            if result == "queued" {
                Task { @MainActor [weak self] in self?.markActivity(id) }
            }
            done(result)
        }
    }

    /// Text from the web or `project-manager` into a terminal. Both `/type` forms come through
    /// here; only `wait=1` passes `done`, to hear whether the prompt actually submitted.
    func webType(_ id: UUID, text: String, enter: Bool,
                 done: (@Sendable (Submit.Outcome) -> Void)? = nil) {
        // Clearing is Claude's habit undone; what the keys for it do in another CLI is anyone's guess.
        let prompt = terminals.first(where: { $0.id == id }).flatMap { $0.adapted == nil ? $0.lastPrompt : nil } ?? ""
        if enter { adapters.sent(text, to: id) }
        remote.sendText(id, text: text, enter: enter, clearingReturned: prompt, onCleared: { cleared in
            let back = Submit.squeeze(cleared).count > Submit.squeeze(prompt).count + 1 ? AppState.unwrap(cleared) : prompt
            Task { @MainActor [weak self] in
                self?.returnedPrompts[id] = (back, Date())
                FV.log("type: cleared a returned prompt out of \(id.uuidString.prefix(8))'s composer before typing")
            }
        }, done: done)
        markActivity(id)
    }

    /// The web's "edit from here": rewind the card's conversation to before the `nth`-latest prompt
    /// whose text is `prompt` (see Rewind). Only while the agent is idle — the Escapes that open the
    /// agent's list would interrupt a turn in progress, and answer a permission prompt "no".
    func webRewind(_ id: UUID, prompt: String, nth: Int,
                   done: @escaping @Sendable (Rewind.Outcome) -> Void) {
        guard let t = terminals.first(where: { $0.id == id }) else { done(.failed("noTerminal")); return }
        guard t.status == .idle else { done(.failed(t.status == .working ? "busy" : "notIdle")); return }
        guard t.adapted == nil else { done(.failed("notFound")); return }      // no list of its own to work
        let codex = t.agentKind == .codex
            || (t.agentKind == .unknown && transcriptPath(for: id).map(AgentHome.isCodex) == true)
        remote.rewind(id, agent: codex ? .codex : .claude, prompt: prompt, nth: nth, done: done)
        markActivity(id)
    }

    /// Typing/keys from the web are real interaction — record it (drives "3m ago").
    private func markActivity(_ id: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        terminals[idx].lastActivity = Date()
    }

    /// Perform a card action requested from the web (mirrors the desktop drag-to-act zones).
    private func webAction(_ id: UUID, _ act: String, name: String?, query: [String: String] = [:]) {
        // Wrapped so that an action naming a terminal that no longer exists still leaves a trace:
        // it changes nothing, so the state diff alone would show a silent no-op.
        let onto = query["card"].map { "card \($0)" } ?? query["cluster"].map { "cluster \($0)" }
            ?? query["project"].map { "project \($0)" }
        audited(AuditIntent("web.action",
                            categories: ["web"],
                            target: auditTarget(terminal: id),
                            data: AuditValue.compact(["do": .string(act), "name": name.map { .string($0) },
                                                      "onto": onto.map { .string($0) }]),
                            message: "web action \(act)")) {
            performWebAction(id, act, name: name, query: query)
        }
    }

    /// What a card dropped on the web board lands on — the desktop's rules (`clusterTarget`) over
    /// the thing the page says it was dropped on. Decided here rather than trusted from the page:
    /// the page aims at a board drawn a poll ago, and this is what makes "drop it there" mean the
    /// same thing on both boards.
    private func webDrop(_ id: UUID, _ query: [String: String]) -> ClusterDrop? {
        guard let src = terminals.first(where: { $0.id == id }) else { return nil }
        func joining(_ cluster: UUID) -> ClusterDrop? {
            if cluster == src.clusterId { return nil }
            guard let owner = members(ofCluster: cluster).first?.projectId else { return nil }
            return owner == src.projectId ? .cluster(cluster) : .project(owner)
        }
        if let c = query["cluster"].flatMap(UUID.init(uuidString:)) { return joining(c) }
        if let t = query["card"].flatMap(UUID.init(uuidString:)), t != id,
           let target = terminals.first(where: { $0.id == t }) {
            if target.projectId != src.projectId { return .project(target.projectId) }
            if let c = target.clusterId { return joining(c) }   // a grouped card means its group
            return .card(t)
        }
        if let p = query["project"].flatMap(UUID.init(uuidString:)), p != src.projectId,
           project(p) != nil {
            return .project(p)
        }
        return nil
    }

    private func performWebAction(_ id: UUID, _ act: String, name: String?, query: [String: String] = [:]) {
        switch act {
        case "drop":         if let drop = webDrop(id, query) { applyClusterDrop(id, drop) }
        case "done":         toggleSubtaskDone(id)
        case "duplicate":    duplicateTerminal(id)
        case "remove":       removeTerminal(id)
        case "close":        closeTerminal(id)
        case "leaveCluster": removeFromCluster(id)
        case "rename":       if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { renameTerminal(id, to: n) }
        case "hide":         hideTerminal(id)
        case "show":         showTerminal(id)
        default:             break
        }
    }

    /// Build the live snapshot the web page renders.
    /// `/state`, and a tag that changes only when something in it does (see HTTPReply, LongPoll).
    ///
    /// Its clocks are elapsed seconds (`idle`, `running`, `finished`) — the phone's clock is its own,
    /// so a start time sent across would be read against it — and they make every answer different
    /// from the last, a second later. The tag is taken over the same snapshot with those clocks as the
    /// moments they count from, which stand still until something happens: a quiet board answers 304
    /// and the page goes on counting from what it has.
    func webState() -> (body: Data, etag: String) {
        var snap = webSnapshot(absoluteClocks: true)
        // Sorted keys: the tag is of the bytes, and an encoder's own key order changes between calls.
        let tag = HTTPReply.etag((try? ConversationSpec.encoder.encode(snap)) ?? Data())
        let now = Int(Date().timeIntervalSince1970)
        func elapsed(_ at: Int) -> Int { at < 0 ? at : max(0, now - at) }
        for i in snap.terminals.indices {
            snap.terminals[i].idle = elapsed(snap.terminals[i].idle)
            snap.terminals[i].running = elapsed(snap.terminals[i].running)
            snap.terminals[i].finished = elapsed(snap.terminals[i].finished)
        }
        return ((try? JSONEncoder().encode(snap)) ?? Data("{}".utf8), tag)
    }

    /// `absoluteClocks`: the clocks as the epoch second they count from, for `webState`'s tag.
    private func webSnapshot(absoluteClocks: Bool = false) -> WebSnapshot {
        let now = Date()
        func since(_ d: Date?) -> Int {
            guard let d else { return -1 }
            return absoluteClocks ? Int(d.timeIntervalSince1970) : max(0, Int(now.timeIntervalSince(d)))
        }
        // The /state handler refreshes this off the main thread before taking the snapshot.
        let live = remote.sessionCache
        let terms = terminals.map { t in
            let trig = triggers(for: t)
            return WebSnapshot.Term(id: t.id.uuidString, name: t.name, projectId: t.projectId.uuidString,
                             clusterId: t.clusterId?.uuidString, status: t.status.rawValue,
                             statusLabel: t.status.apiLabel, agent: t.agentId,
                             prompt: t.lastPrompt, tokens: t.newTokens,
                             canOpen: live.contains(RemoteServer.sessionName(for: t.id)),  // authoritative: only if THIS instance has the session
                             done: t.subtaskDone,
                             idle: since(t.lastActivity),
                             // Elapsed seconds, not a timestamp: the phone's clock is its own, and a
                             // start time sent across would be read against it.
                             running: t.status == .working ? since(t.runningSince) : -1,
                             lastRun: t.lastRunSeconds ?? -1,
                             finished: t.status == .idle ? since(runEndedAt[t.id]) : -1,
                             cwd: t.cwd,
                             transcript: t.transcriptPath,
                             window: windowState(t.id).rawValue,
                             trig: trig.isEmpty ? nil : trig.count,
                             trigTimed: trig.isEmpty ? nil : trig.filter(\.isTimed).count,
                             pmw: pm.isWorker(t.id) ? true : nil,
                             cut: returnedPrompts[t.id].flatMap { Date().timeIntervalSince($0.at) < 600 ? $0.text : nil })
        }
        let pmInfo = pm.terminalId.flatMap { id in terminals.first { $0.id == id } }
            .map { WebSnapshot.PMInfo(id: $0.id.uuidString, projectId: $0.projectId.uuidString,
                                      status: $0.status.rawValue) }
        return WebSnapshot(
            projects: projects.map { p in
                let history = archived(inProject: p.id).count
                return .init(id: p.id.uuidString, name: p.name, path: p.path, history: history > 0 ? history : nil)
            },
            terminals: terms,
            clusters: clusters.map { .init(id: $0.id.uuidString, name: $0.name) },
            notes: notes.map { .init(id: $0.id.uuidString, text: $0.text) },
            working: terminals.filter { $0.status == .working }.count,
            needs: terminals.filter { $0.status == .needsYou }.count,
            remoteOK: remote.available,
            remoteHint: remote.unavailableReason,
            askGeo: AuditConfig.current.wantsBrowserLocation,
            fleetTriggers: fleetTriggers.count,
            fleetTriggersRunning: fleetTriggers.filter(\.running).count,
            dark: Theme.isDark,
            seed: ThemeStore.hex(ThemeStore.shared.seed),
            machine: .current(port: web.port),
            pm: pmInfo,
            agents: webAgents)
    }

    /// Names and colours for the agents on the board that the page has no mark of its own for.
    private var webAgents: [String: WebSnapshot.Agent]? {
        let ids = Set(terminals.compactMap { $0.adapted?.id })
        guard !ids.isEmpty else { return nil }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            let a = adapters.catalog[id]
            return (id, WebSnapshot.Agent(name: adapters.catalog.name(of: id), light: a?.color?.light, dark: a?.color?.dark,
                                          icon: a?.icon))
        })
    }

    /// Start (or reuse) a web terminal for an open session and return its URL (nil if not attachable).
    private func webOpenTerminal(_ id: UUID) -> RemoteServer.Endpoint? {
        guard remote.available, let t = terminals.first(where: { $0.id == id }) else { return nil }
        guard remote.sessionExists(id) else { return nil }
        return remote.endpoint(for: id, name: t.name)
    }

    // MARK: - Window plumbing

    /// `autoRun` overrides the terminal's own setting — a reopen that is about to type a `--resume`
    /// command has to make sure nothing else is typed first.
    private func openWindow(for t: TerminalSession, autoRun: Bool? = nil, frame: NSRect? = nil) {
        // Run under tmux when remote access is available (so the web view can attach to the same
        // session). Only auto-type `claude` when we're *creating* the session — re-attaching to a
        // persisted one (reopen after the window was closed) would spawn a second claude.
        let spec = remote.tmuxSpec(for: t.id)
        let autoRun = autoRun ?? (t.autoRunClaude && !(spec != nil && remote.sessionExists(t.id)))
        let ctrl: TerminalHost
        if Headless.active {
            // No screen to put a window on: the session alone is the terminal. Without tmux there
            // is nothing to hold a shell at all, so the card stays closed rather than pretend.
            guard let spec, let h = HeadlessTerminal(termId: t.id, cwd: t.cwd, autoRunClaude: autoRun,
                                                     port: hookPort, tmux: spec, remote: remote) else {
                FV.log("headless: could not start a session for \(t.name) — is tmux installed?")
                return
            }
            ctrl = h
        } else {
            let window = TerminalWindowController(termId: t.id, title: t.name, cwd: t.cwd,
                                                  autoRunClaude: autoRun, port: hookPort, tmux: spec,
                                                  fontSize: terminalFontSize, boardScroll: boardScroll)
            window.onHide = { [weak self] id in
                Task { @MainActor in self?.hideTerminal(id) }
            }
            ctrl = window
        }
        adopt(ctrl, for: t.id)
        // A window on screen is not hidden, whichever path put it there.
        if !Headless.active, let i = terminals.firstIndex(where: { $0.id == t.id }) {
            terminals[i].windowHidden = nil
        }
        ctrl.show(cascadeFrom: &cascadePoint)
        // After `show`, which cascades: placing it first would only have been moved again.
        if let frame { (ctrl as? TerminalWindowController)?.place(at: frame) }
    }

    /// Put a terminal host on the board's books: its exit, close, interrupt and zoom report here.
    private func adopt(_ ctrl: TerminalHost, for id: UUID) {
        ctrl.onExit = { [weak self] id, _ in
            Task { @MainActor in self?.setStatus(id, .exited) }
        }
        ctrl.onClose = { [weak self] id in
            Task { @MainActor in self?.handleWindowClosed(id) }
        }
        ctrl.onInterrupt = { [weak self] id in
            Task { @MainActor in self?.handleInterrupt(id) }
        }
        ctrl.onZoomed = { [weak self] size in
            Task { @MainActor in self?.setTerminalFontSize(size) }
        }
        controllers[id] = ctrl
    }

    // MARK: - Hidden windows

    /// A terminal's window, as the board and the web need to know it: on screen, hidden with the
    /// agent still running, or none (a closed card, or a Mac with no screen at all).
    enum WindowState: String { case open, hidden, none }

    func windowState(_ id: UUID) -> WindowState {
        guard !Headless.active, let c = controllers[id] else { return .none }
        return c is HeadlessTerminal ? .hidden : .open
    }

    /// Hide a terminal's window and leave its agent running.
    ///
    /// A window costs memory and drawing whether or not anyone is looking at it: a backing surface
    /// of 9–18 MB, a tmux client, and a full repaint for every line its agent prints. Hidden, the
    /// window and its client go and the session stays; a HeadlessTerminal stands in for the window
    /// exactly as it does on a Mac with no screen, so the card's status, typing from the web and
    /// `project-manager`, and noticing the shell exit all carry on. Clicking the card brings the
    /// window back (`showTerminal`). Not a close: closing still ends the agent.
    func hideTerminal(_ id: UUID) {
        audited(AuditIntent("terminal.hide")) { hideUnaudited(id) }
    }

    func showTerminal(_ id: UUID) {
        // The PM column also sends "show" for a window behind the board or in
        // the Dock. A stale web request must never start a closed terminal.
        switch windowState(id) {
        case .open: raiseTerminal(id)
        case .hidden: audited(AuditIntent("terminal.show")) { revealHidden(id) }
        case .none: break
        }
    }

    // MARK: One terminal window at a time

    /// Turn `autoHideTerminals` on or off. Turned on, it applies at once: the gear menu it is
    /// turned on from is on the board, so every terminal window goes.
    func setAutoHideTerminals(_ on: Bool) {
        autoHideTerminals = on
        save()
        if on { scheduleAutoHide() }
    }

    private var mainWindowObserver: NSObjectProtocol?
    private var autoHidePending = false

    /// Start hiding terminal windows that are not in front (`autoHideTerminals`). Called once the
    /// main window exists.
    ///
    /// Why: a terminal window draws on the main thread for every line its agent prints, looked at
    /// or not — 50–110 ms a second with a dozen open behind the board (2026-11-10), on the thread
    /// the board scrolls on. Hidden, the session and its agent run on unchanged (`hideTerminal`)
    /// and a click on the card brings the window back where it was.
    ///
    /// Main, not key, is what "in front" means here: a sheet, an alert or a popover takes the
    /// keyboard without the window it belongs to stopping being the one in use, and none of them
    /// ever becomes main. Switching to another app changes nothing either — the terminal you left
    /// is still the one in front when you come back.
    func watchWindowFocus() {
        guard mainWindowObserver == nil, !Headless.active else { return }
        mainWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleAutoHide() }
        }
    }

    /// On the next turn of the run loop, not inside the notification: the window coming to the front
    /// is still being ordered in, and closing others in the middle of that is asking for trouble.
    /// Whichever window is main by then is the one kept, so two fronts in a row settle on the second.
    private func scheduleAutoHide() {
        guard autoHideTerminals, !autoHidePending else { return }
        autoHidePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.autoHidePending = false
            self.hideTerminalWindows(except: NSApp.mainWindow)
        }
    }

    /// Hide every terminal window but `front`'s — all of them when `front` is the board or any
    /// other window. Attributed to FleetView, not to the person at the Mac.
    private func hideTerminalWindows(except front: NSWindow?) {
        guard autoHideTerminals, !isQuitting, !Headless.active else { return }
        let others = controllers.compactMap { id, c -> UUID? in
            guard let w = c as? TerminalWindowController, w.window !== front else { return nil }
            return id
        }
        guard !others.isEmpty else { return }
        AuditContext.with(.system) {
            for id in others { hideTerminal(id) }
        }
    }

    private func hideUnaudited(_ id: UUID) {
        // Under tmux only, and only with the session still there: otherwise the window is all there
        // is of the shell, and closing it would end the agent this was meant to keep.
        guard !Headless.active, let idx = terminals.firstIndex(where: { $0.id == id }),
              let window = controllers[id] as? TerminalWindowController,
              let spec = remote.tmuxSpec(for: id), remote.sessionExists(id),
              let stand = HeadlessTerminal(termId: id, cwd: terminals[idx].cwd, autoRunClaude: false,
                                           port: hookPort, tmux: spec, remote: remote) else { return }
        hiddenFrames[id] = window.frame
        // Off the books before the window goes: its close is reported through `onClose`, and that
        // is what kills a terminal's session.
        window.onClose = nil
        window.onExit = nil
        window.closeWindow()          // ends this window's tmux client; the session runs on
        adopt(stand, for: id)
        terminals[idx].windowHidden = true
        save()
    }

    /// Composer lines rejoined: the TUI wraps at the pane's width, and the capture keeps the breaks.
    /// Words split across a wrap get their space back; CJK runs on without one.
    nonisolated static func unwrap(_ text: String) -> String {
        let ascii = { (c: Character?) in c.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0.isPunctuation) } ?? false }
        var out = ""
        for line in text.components(separatedBy: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if !out.isEmpty, ascii(out.last), ascii(l.first) { out += " " }
            out += l
        }
        return out
    }

    // MARK: A card that never has a window (the PM)

    /// The project a folder is on the board as, adding it quietly — no recent-projects entry, no
    /// scroll — when it is not. For FleetView's own folders, which are not something you opened.
    func ensureProject(path: String, name: String) -> UUID {
        if let p = projects.first(where: { $0.path == path }) { return p.id }
        let p = Project(name: name, path: path, isGit: false)
        projects.append(p)
        save()
        return p.id
    }

    /// A card with nothing running in it yet and no window to open: `startWithoutWindow` starts it.
    func makeCardWithoutWindow(projectId: UUID, name: String, cwd: String) -> TerminalSession? {
        guard project(projectId) != nil else { return nil }
        var t = TerminalSession(projectId: projectId, name: TerminalNames.unique(name, taken: takenTerminalNames(except: nil)),
                                clusterId: nil, cwd: cwd, autoRunClaude: false)
        t.status = .closed
        terminals.append(t)
        save()
        return t
    }

    /// Is something holding this terminal open — a window, or a session standing in for one?
    func hasHost(_ id: UUID) -> Bool { controllers[id] != nil }

    /// Start a card's session with no window, the way a hidden one runs: resuming the conversation it
    /// last had, or typing `freshCommand` when it never had one. A session still alive is attached
    /// as it is and nothing is typed.
    func startWithoutWindow(_ id: UUID, freshCommand: String) {
        guard controllers[id] == nil, let idx = terminals.firstIndex(where: { $0.id == id }),
              let spec = remote.tmuxSpec(for: id) else {
            if remote.tmuxSpec(for: id) == nil { FV.log("pm: no tmux, so no session for \(id.uuidString.prefix(8))") }
            return
        }
        let existed = remote.sessionExists(id)
        let t = terminals[idx]
        let resumeFrom = existed ? nil : lastSessionFile(for: t)
        guard let stand = HeadlessTerminal(termId: id, cwd: t.cwd, autoRunClaude: false,
                                           port: hookPort, tmux: spec, remote: remote) else { return }
        adopt(stand, for: id)
        terminals[idx].windowHidden = Headless.active ? nil : true
        enterStatus(existed && t.hasAgent ? .idle : .shell, at: idx)
        if !existed {
            if let path = resumeFrom { resumeSession(terminals[idx], transcript: path) }
            else { typeIntoTerminal(id, freshCommand, after: 1.2) }
        }
        save()
    }

    /// Put a hidden terminal's window back, attached to the session it left running.
    private func revealHidden(_ id: UUID) {
        guard !Headless.active, let stand = controllers[id] as? HeadlessTerminal,
              let idx = terminals.firstIndex(where: { $0.id == id }) else { return }
        stand.detach()
        controllers[id] = nil
        terminals[idx].windowHidden = nil
        let frame = hiddenFrames.removeValue(forKey: id)
        guard remote.sessionExists(id) else {
            // The agent ended while its window was hidden. The card is a closed one now, and
            // clicking a closed card means carrying on with its conversation.
            reopenTerminal(id)
            return
        }
        openWindow(for: terminals[idx], frame: frame)     // the session exists: nothing is typed
        save()
    }

    /// Adopt a terminal font size for the whole fleet: every open window, and every one opened from
    /// here on. Called by the ⌘+/⌘− menu items and by a pinch once the fingers lift.
    func setTerminalFontSize(_ size: Double) {
        let clamped = min(TerminalWindowController.fontSizeRange.upperBound,
                          max(TerminalWindowController.fontSizeRange.lowerBound, size.rounded()))
        // Not guarded on `clamped != terminalFontSize`: the window that was pinched is already at
        // this size while the others are not, so the setting agreeing does not mean the fleet does.
        terminalFontSize = clamped
        for c in controllers.values { c.setFontSize(clamped) }
        save()
    }

    /// A terminal window closed — so close the terminal.
    ///
    /// The session used to survive, on the theory that a window is only one view of it. But nothing
    /// on the board said so: the card read "closed" while the agent behind it kept working and
    /// spending tokens, and the only way to find out was `tmux ls`. Sessions that are *meant* to
    /// outlive their window still do — quitting FleetView leaves them alone unless
    /// `closeTerminalsOnQuit` says otherwise, and the next launch reattaches them.
    ///
    /// The kill is skipped when the controller has already been dropped, which is how the bulk
    /// paths opt out: `closeAllTerminals` clears them first and uses one `kill-server`, and
    /// `removeTerminal` has already stopped this one.
    private func handleWindowClosed(_ id: UUID) {
        // The PM's window is a view onto a card that is meant to stay: closing it puts the PM back
        // in its column, the way hiding does, instead of ending it.
        if !isQuitting, pm.isPM(id), remote.sessionExists(id), let spec = remote.tmuxSpec(for: id),
           let idx = terminals.firstIndex(where: { $0.id == id }),
           let stand = HeadlessTerminal(termId: id, cwd: terminals[idx].cwd, autoRunClaude: false,
                                        port: hookPort, tmux: spec, remote: remote) {
            controllers[id] = nil
            adopt(stand, for: id)
            terminals[idx].windowHidden = true
            save()
            return
        }
        let wasTracked = controllers.removeValue(forKey: id) != nil
        if wasTracked && !isQuitting { remote.stop(id); forgetReportedTriggers(id) }
        hiddenFrames[id] = nil
        if let idx = terminals.firstIndex(where: { $0.id == id }) {
            if !isQuitting { terminals[idx].windowHidden = nil }   // a closed card is not a hidden one
            if terminals[idx].status != .exited { enterStatus(.closed, at: idx) }
        }
        save()
    }

    /// The next `<project>-<n>`: one past the highest the project has ever had, so a number is
    /// never given to a second card. Read, not reserved — see `newTerminal`.
    ///
    /// Numbered per project *name*, not per project: names are one namespace, and two folders
    /// called `src` would otherwise each hand out `src-1`.
    private func defaultTerminalName(for proj: Project) -> String {
        // The board and the drawer as well as the counter: every card from before the counter
        // existed is only there, and so is a name someone typed in the default's shape.
        let seen = terminals.map(\.name) + terminalArchive.map(\.name)
        let highest = seen.compactMap { TerminalNames.defaultNumber($0, project: proj.name) }.max() ?? 0
        let taken = takenTerminalNames(except: nil)
        var n = max(highest, terminalNumbers[proj.name] ?? 0) + 1
        while taken.contains(TerminalNames.key("\(proj.name)-\(n)")) { n += 1 }
        return "\(proj.name)-\(n)"
    }

    /// Every name a card holds, as `TerminalNames.key`s: on the board and in the drawer, since both
    /// are where a card is looked up by name. `except` is the card being named — renaming a card to
    /// its own name, or a removed card coming back under its own uuid, is not a clash.
    func takenTerminalNames(except id: UUID?) -> Set<String> {
        var taken = Set<String>()
        for t in terminals where t.id != id { taken.insert(TerminalNames.key(t.name)) }
        for a in terminalArchive where a.id != id { taken.insert(TerminalNames.key(a.name)) }
        return taken
    }

    /// Give every name that more than one card holds back to one of them (`TerminalNames`).
    ///
    /// Who keeps it: a card on the board over one in the drawer — the board's are the names in use,
    /// and renaming one would change a window title under the user — then the earliest. The rest
    /// get the next free number (`TerminalNames.unique`).
    ///
    /// Run after the audit log has started, so each rename is on record.
    func deduplicateTerminalNames() {
        let archive = terminalArchive.indices.sorted { terminalArchive[$0].removedAt < terminalArchive[$1].removedAt }
        let claims = terminals.map { TerminalNames.Claim(id: $0.id, name: $0.name) }
            + archive.map { TerminalNames.Claim(id: terminalArchive[$0].id, name: terminalArchive[$0].name) }
        let renamed = TerminalNames.deduplicated(claims)
        guard renamed.contains(where: { $0 != nil }) else { return }
        audited(AuditIntent("terminal.deduplicate_names",
                            data: ["renamed": .int(renamed.compactMap { $0 }.count)])) {
            for (k, name) in renamed.enumerated() {
                guard let name else { continue }
                if k < terminals.count {
                    terminals[k].name = name
                    controllers[terminals[k].id]?.setTitle(name)
                } else {
                    terminalArchive[archive[k - terminals.count]].name = name
                }
            }
            save()
        }
    }

    private func pruneClusters() {
        clusters.removeAll { cl in !terminals.contains { $0.clusterId == cl.id } }
    }

    // MARK: - Derived

    func terminals(inProject id: UUID?) -> [TerminalSession] {
        guard let id = id else { return terminals }
        return terminals.filter { $0.projectId == id }
    }

    func cluster(_ id: UUID?) -> Cluster? { clusters.first { $0.id == id } }
}

// MARK: - Restore a conversation by its session id

extension AppState {

    enum ConversationLookup {
        case found(path: String, session: String)
        case missing
        case ambiguous([String])
    }

    /// The transcript of the conversation with this session id, or an unambiguous prefix of it
    /// (8+ characters). Claude files one as `<sid>.jsonl` under its project's slug directory, Codex
    /// as `rollout-<time>-<sid>.jsonl` under the day it started; both are looked through.
    nonisolated static func conversationFile(_ wanted: String) -> ConversationLookup {
        let fm = FileManager.default
        let full = wanted.count == 36
        var hits: [(path: String, sid: String)] = []
        for claude in AgentHome.roots(.claude).map(\.url) {
            for dir in (try? fm.contentsOfDirectory(atPath: claude.path)) ?? [] {
                let d = claude.appendingPathComponent(dir)
                if full {
                    let p = d.appendingPathComponent("\(wanted).jsonl").path
                    if fm.fileExists(atPath: p) { hits.append((p, wanted)) }
                } else {
                    for f in (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
                    where f.hasPrefix(wanted) && f.hasSuffix(".jsonl") {
                        hits.append((d.appendingPathComponent(f).path, String(f.dropLast(6))))
                    }
                }
            }
        }
        for p in CodexTree.rolloutPaths(roots: CodexSession.sessionRoots) {
            let id = CodexTree.sessionId(fromRollout: p)
            if full ? id == wanted : id.hasPrefix(wanted) { hits.append((p, id)) }
        }
        let ids = Set(hits.map(\.sid))
        if ids.isEmpty { return .missing }
        if ids.count > 1 { return .ambiguous(ids.sorted()) }
        // A reverted Codex thread is several files under one id; the newest name is the one it
        // continues in (the first holds what the revert threw away). Claude hits are one file.
        let pick = hits.max { ($0.path as NSString).lastPathComponent < ($1.path as NSString).lastPathComponent }!
        return .found(path: pick.path, session: pick.sid)
    }

    /// The folder a Claude conversation ran in, as `--resume` will need it: the recorded cwd when it
    /// slugifies to the directory the transcript is filed under, else that directory decoded.
    nonisolated static func claudeConversationCwd(_ path: String) -> String? {
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let recorded = SessionForge.sessionCwd(transcriptPath: path)
        if let recorded, SessionForge.slugify(recorded) == dir.lastPathComponent { return recorded }
        return SessionForge.projectCwd(projectDir: dir) ?? recorded
    }

    /// The board project a folder belongs to — the deepest one containing it — added when none does.
    private func boardProject(containing folder: String) -> UUID? {
        if let p = projects
            .filter({ !$0.path.isEmpty && (folder == $0.path || folder.hasPrefix($0.path + "/")) })
            .max(by: { $0.path.count < $1.path.count }) { return p.id }
        addProject(path: folder)
        return projects.first { $0.path == folder }?.id
    }

    /// `project-manager restore <session-id>`: the conversation back on the board, in its terminal,
    /// with its agent session resumed inside it.
    ///
    /// The card is looked for where it is most likely to be: one already showing this conversation
    /// (then nothing happens — a second terminal on the same session would only fight the first
    /// for the transcript), a closed card still on the board, a removed card in the drawer (it
    /// comes back under its own name, id and project), and failing those a new card in the folder
    /// the conversation ran in. A Codex worker id restores the conversation the worker belongs to.
    func restoreConversation(_ raw: String) -> (status: String, body: [String: Any]) {
        if let done = restoreAdapted(raw.trimmingCharacters(in: .whitespacesAndNewlines)) { return done }
        let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard wanted.count >= 8, wanted.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
            return ("400 Bad Request", ["error": "give a session id: a uuid, or at least its first 8 characters"])
        }
        let path: String, sid: String
        switch Self.conversationFile(wanted) {
        case .missing:
            return ("404 Not Found", ["error": "no Claude or Codex conversation \(wanted) on this Mac"])
        case .ambiguous(let ids):
            return ("409 Conflict", ["error": "\(wanted) matches \(ids.count) conversations; give more of the id",
                                     "matches": Array(ids.prefix(10))])
        case .found(let p, let s):
            path = p; sid = s
        }
        return restoreConversation(path: path, sid: sid)
    }

    /// The same for the session of an agent with an adapter, from the cards that have held it: the
    /// board's, then the removed ones. There is no folder of its conversations to look through. nil
    /// when no card knows the session, which then may be Claude's or Codex's.
    private func restoreAdapted(_ wanted: String) -> (status: String, body: [String: Any])? {
        guard wanted.count >= 8 else { return nil }
        func holds(_ a: AdaptedAgent?) -> Bool { a?.session?.hasPrefix(wanted) == true }
        func done(_ action: String, _ id: UUID) -> (status: String, body: [String: Any]) {
            let t = terminals.first { $0.id == id }
            audit.emit("fleetview.terminal.restored", categories: ["process"],
                       message: "\(action) \"\(t?.name ?? "?")\" — \(t?.agentId ?? "") session \(wanted)",
                       target: auditTarget(terminal: id), data: ["restore.action": .string(action)])
            return ("200 OK", ["ok": true, "action": action, "id": id.uuidString, "name": t?.name ?? "",
                               "project": project(t?.projectId)?.name ?? "", "agent": t?.agentId ?? "",
                               "session": t?.adapted?.session ?? wanted, "transcript": ""])
        }
        let held = Set((terminals.map(\.adapted) + terminalArchive.map(\.adapted)).filter(holds).compactMap { $0?.session })
        guard !held.isEmpty else { return nil }
        guard held.count == 1 else {
            return ("409 Conflict", ["error": "\(wanted) matches \(held.count) conversations; give more of the id", "matches": held.sorted()])
        }
        if let t = terminals.first(where: { holds($0.adapted) }) {
            if t.status.isOpen { return done("already_open", t.id) }
            if let dead = controllers.removeValue(forKey: t.id) {       // see `gone`, below
                dead.onClose = nil
                dead.closeWindow()
                if !remote.sessionExists(t.id) { remote.stop(t.id) }
            }
            reopenTerminal(t.id)
            return done("reopened", t.id)
        }
        guard let row = terminalArchive.first(where: { holds($0.adapted) }),
              let pid = boardProject(containing: row.projectPath ?? row.cwd),
              let t = newTerminal(projectId: pid, name: row.name, id: terminals.contains { $0.id == row.id } ? nil : row.id,
                                  cwd: FileManager.default.fileExists(atPath: row.cwd) ? row.cwd : nil),
              let i = terminals.firstIndex(where: { $0.id == t.id }) else {
            return ("500 Internal Server Error", ["error": "could not open a terminal for \(wanted)"])
        }
        terminals[i].adapted = row.adapted
        terminals[i].lastPrompt = row.lastPrompt
        if let line = adapters.resumeLine(terminals[i]) { typeIntoTerminal(t.id, line, after: 1.4) }
        terminalArchive.removeAll { holds($0.adapted) }
        save()
        return done("restored", t.id)
    }

    /// The same, for a conversation whose file is already known — a search result's "resume at
    /// the latest", which is this card coming back rather than a fork of it. `newName` is for the
    /// last resort, a card that never existed: what search calls it reads better than an id.
    func restoreConversation(path found: String, sid foundSid: String,
                             newName: String? = nil) -> (status: String, body: [String: Any]) {
        var path = found, sid = foundSid
        var resolvedFrom: String?
        if CodexTree.isWorkerRollout(path), let main = CodexTree.mainLineRollout(of: path) {
            resolvedFrom = sid
            path = main
            sid = CodexTree.sessionId(fromRollout: main)
        }
        let codex = AgentHome.isCodex(path)

        func done(_ action: String, _ id: UUID) -> (status: String, body: [String: Any]) {
            let t = terminals.first { $0.id == id }
            audit.emit("fleetview.terminal.restored", categories: ["process"],
                       message: "\(action) \"\(t?.name ?? "?")\" — \(codex ? "codex" : "claude") session \(sid.prefix(8))",
                       target: auditTarget(terminal: id),
                       data: AuditValue.compact(["restore.action": .string(action),
                                                 "agent.session.id": .string(sid),
                                                 "transcript.path": .string(path),
                                                 "restore.from": resolvedFrom.map { .string($0) }]))
            var body: [String: Any] = ["ok": true, "action": action, "id": id.uuidString,
                                       "name": t?.name ?? "", "project": project(t?.projectId)?.name ?? "",
                                       "agent": codex ? "codex" : "claude", "session": sid,
                                       "transcript": path]
            if let resolvedFrom { body["resolvedFrom"] = resolvedFrom }
            return ("200 OK", body)
        }
        func holds(_ t: TerminalSession) -> Bool {
            t.transcriptPath == path || hookSessionPath(for: t.id) == path
        }
        // A new or returning card shows what it was doing, the way a reopened one does.
        func bring(_ id: UUID, kind: AgentKind?, subPool: Bool?, lastPrompt: String?) {
            guard let i = terminals.firstIndex(where: { $0.id == id }) else { return }
            terminals[i].transcriptPath = path
            terminals[i].agentKind = kind ?? (codex ? .codex : .claude)
            terminals[i].subPool = subPool
            terminals[i].adapted = nil
            if let lastPrompt, !lastPrompt.isEmpty { terminals[i].lastPrompt = lastPrompt }
            else { loadLatestPrompt(termId: id, path: path) }
            resumeSession(terminals[i], transcript: path)
            save()
        }

        // `exited` is as gone as `closed`: the process ended and only the card is left — though its
        // window can still be up around the dead process, and reopening would then only raise
        // that. So the window goes first, as a move does it. The tmux session is left alone: a
        // card can read `exited` while its session (and agent) still run, and then reopening
        // reattaches it instead of resuming anything.
        func gone(_ t: TerminalSession) -> Bool { t.status == .closed || t.status == .exited }
        if let t = terminals.first(where: { !gone($0) && holds($0) }) {
            return done("already_open", t.id)
        }
        if let t = terminals.first(where: { gone($0) && holds($0) }) {
            if let dead = controllers.removeValue(forKey: t.id) {
                dead.onClose = nil
                dead.closeWindow()
                if !remote.sessionExists(t.id) { remote.stop(t.id) }   // its web view, if any
            }
            reopenTerminal(t.id, resuming: path)
            return done("reopened", t.id)
        }
        if let row = terminalArchive.filter({ $0.transcriptPath == path || $0.sessionId == sid })
            .max(by: { $0.removedAt < $1.removedAt }),
           let pid = boardProject(containing: row.projectPath ?? row.cwd) {
            let reuse = terminals.contains { $0.id == row.id } ? nil : row.id
            let cwd = FileManager.default.fileExists(atPath: row.cwd) ? row.cwd : nil
            guard let t = newTerminal(projectId: pid, name: row.name, id: reuse, cwd: cwd) else {
                return ("500 Internal Server Error", ["error": "could not open a terminal for \(row.name)"])
            }
            // Back on the board, so out of the drawer of things that could be brought back.
            terminalArchive.removeAll { $0.transcriptPath == path }
            bring(t.id, kind: row.agentKind == .unknown ? nil : row.agentKind, subPool: row.subPool,
                  lastPrompt: row.lastPrompt)
            return done("restored", t.id)
        }
        let folder = (codex ? CodexSession.rolloutCwd(path) : Self.claudeConversationCwd(path)) ?? ""
        // A conversation its card moved on from — a `/clear`, a reopen that could not resume — is
        // pointed at by neither the board nor the drawer, which keep a card's last one only; the
        // audit log has it bound (`transcript_bound`). It comes back as that card, under its name.
        // Without this it was named after the message search landed on ("⌕ 好。做法是：先停掉 su"):
        // on 2026-11-02, 407 of the 762 bound conversations still on disk would have come back so.
        // The card keeps its id too unless it is on the board, holding the conversation it moved on
        // to; then this one opens beside it as the next `name (n)`, as near as a unique name gets.
        if let card = CommitLedger.binding(path: AgentHome.canonical(path)) {
            let live = terminals.first { $0.id == card.terminal }
            let row = terminalArchive.filter { $0.id == card.terminal }.max { $0.removedAt < $1.removedAt }
            let home = live.flatMap { project($0.projectId)?.path } ?? row?.projectPath ?? row?.cwd ?? card.cwd ?? folder
            let cwd = [live?.cwd, row?.cwd, card.cwd].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
            if !home.isEmpty, let pid = boardProject(containing: home),
               let t = newTerminal(projectId: pid, name: live?.name ?? row?.name ?? card.name,
                                   id: live == nil ? card.terminal : nil, cwd: cwd) {
                // hook.sh's pointer for a reused id still names the conversation the card moved on
                // to, and it is what `transcriptPath` believes first — until the resumed agent's
                // first hook, the card would show that one.
                if t.id == card.terminal { rewriteSessionPointer(t.id, transcript: path, cwd: folder.isEmpty ? home : folder) }
                // Which CLI is the conversation's, not the card's: a card can have run both. Its
                // sub-pool setting carries over only where it ran the same one.
                let kind: AgentKind = codex ? .codex : .claude
                let held = [live?.agentKind, row?.agentKind].compactMap { $0 }.first { $0 != .unknown }
                bring(t.id, kind: kind, subPool: held == kind ? (live?.subPool ?? row?.subPool) : nil, lastPrompt: nil)
                return done("restored", t.id)
            }
        }
        guard !folder.isEmpty, let pid = boardProject(containing: folder) else {
            return ("422 Unprocessable Entity", ["error": "could not tell which folder \(sid) ran in"])
        }
        guard let t = newTerminal(projectId: pid, name: newName ?? "↺ " + String(sid.prefix(8))) else {
            return ("500 Internal Server Error", ["error": "could not open a terminal"])
        }
        bring(t.id, kind: nil, subPool: nil, lastPrompt: nil)
        return done("created", t.id)
    }
}

extension AppState {
    /// The top bar's button and View ▸ Hide Sidebar (⌃⌘S) both come here.
    func toggleSidebar() {
        sidebarHidden.toggle()
        save()
    }
}
