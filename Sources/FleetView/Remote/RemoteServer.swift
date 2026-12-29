import FleetViewAudit
import Foundation

/// Everything the TerminalWindowController needs to run a terminal *inside* a FleetView tmux
/// session (so a second client — the web view via ttyd — can attach to the very same session).
struct TmuxSpec {
    let tmuxPath: String
    let socket: String
    let confPath: String
    let session: String
}

/// What `ask` needs to run a forked, context-aware side query for a terminal's agent.
struct AskSpec: Sendable {
    let sessionId: String   // the agent session: Claude's transcript name, Codex's thread id
    let cwd: String
    let agent: String       // "claude" / "codex" / ""
    let command: String     // the CLI to run it with: "claude", "sp-claude", "codex", "sp-codex"
}

/// Serves FleetView terminals to other devices over the LAN.
///
/// Each terminal runs inside a private tmux session (see `TmuxSpec`). The local SwiftTerm window is
/// one attached client; `ttyd` (bundled xterm.js) is another. Both mirror the same session, so what
/// you see and type on the web is exactly what's in the desktop window. Only the web client needs ttyd.
/// Local windows can persist and reattach with tmux alone.
@MainActor
final class RemoteServer {
    /// Dedicated tmux socket so FleetView's server never collides with the user's own tmux.
    nonisolated static let socket = "fleetview"
    private static let basePort = 7681

    let tmuxPath: String?
    let ttydPath: String?

    private var instances: [UUID: (port: Int, proc: Process)] = [:]
    private var nextPort = RemoteServer.basePort

    struct Endpoint { let url: String; let port: Int; let session: String }

    init() {
        tmuxPath = Tooling.find("tmux")
        ttydPath = Tooling.find("ttyd")
    }

    var available: Bool { tmuxPath != nil && ttydPath != nil }

    var unavailableReason: String {
        switch (tmuxPath == nil, ttydPath == nil) {
        case (true, true):  return "brew install tmux ttyd"
        case (true, false): return "brew install tmux"
        case (false, true): return "brew install ttyd"
        default:            return ""
        }
    }

    /// Stable tmux session name for a terminal (hex, no dashes — tmux-safe, collision-free).
    /// `nonisolated` because it is pure and the off-main-actor probe below needs it
    /// (sessionExists(tmuxPath:id:)).
    nonisolated static func sessionName(for id: UUID) -> String {
        "fv_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// What to hand a TerminalWindowController so it launches under tmux (nil ⇒ plain shell).
    func tmuxSpec(for id: UUID) -> TmuxSpec? {
        guard let tmuxPath else { return nil }
        return TmuxSpec(tmuxPath: tmuxPath, socket: RemoteServer.socket,
                        confPath: FV.tmuxConf.path, session: RemoteServer.sessionName(for: id))
    }

    private(set) var sessionCache: Set<String> = []
    private var sessionCacheAt = Date.distantPast
    private var sessionPoll: Task<Set<String>?, Never>?
    private var sessionGeneration = 0

    nonisolated private static func listSessions(_ path: String) -> Set<String>? {
        guard let out = runTmux(path, ["list-sessions", "-F", "#{session_name}"],
                                timeout: tmuxTimeout, capture: true, sessionList: true) else { return nil }
        return Set(out.split(separator: "\n").map(String.init))
    }

    /// Synchronous only for initial reattachment and an explicit Close All.
    func liveSessions() -> Set<String> {
        if Date().timeIntervalSince(sessionCacheAt) < 2 { return sessionCache }
        if let tmuxPath, let names = Self.listSessions(tmuxPath) {
            sessionCache = names
            sessionCacheAt = Date()
        }
        return sessionCache
    }

    /// Headless cards and long polls share one read. A failed read is inconclusive,
    /// never evidence of an exit. A list taken before a card attached cannot close it.
    func pollSessions(since attached: Date = .distantPast) async -> Set<String>? {
        guard let path = tmuxPath else { return nil }
        if sessionCacheAt >= attached, Date().timeIntervalSince(sessionCacheAt) < 2 {
            return sessionCache
        }
        if sessionPoll == nil {
            let generation = sessionGeneration
            let started = Date()
            sessionPoll = Task { [weak self] in
                let result = await Task.detached(priority: .utility) { Self.listSessions(path) }.value
                guard let self, self.sessionGeneration == generation else { return nil }
                self.sessionPoll = nil
                guard let result else {
                    FV.log("tmux list-sessions failed; keeping the last known sessions")
                    return nil
                }
                if started >= self.sessionCacheAt {
                    self.sessionCache = result
                    self.sessionCacheAt = started
                }
                return self.sessionCache
            }
        }
        guard let result = await sessionPoll?.value, sessionCacheAt >= attached else { return nil }
        return result
    }

    /// True if the tmux session already exists (⇒ we're re-attaching, so don't re-type `claude`).
    func sessionExists(_ id: UUID) -> Bool {
        guard let tmuxPath else { return false }
        return Self.sessionExists(tmuxPath: tmuxPath, id: id)
    }

    /// The same probe as a static, `nonisolated` — so a route can run it off the main actor
    /// (WebServer.handleTerm does one per attach; a synchronous tmux spawn must not sit on the
    /// main thread). Capped at `tmuxTimeout` like every other tmux call: a wedged tmux answers
    /// "no" here instead of hanging the caller.
    nonisolated static func sessionExists(tmuxPath: String, id: UUID) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxPath)
        p.arguments = ["-L", RemoteServer.socket, "has-session", "-t", sessionName(for: id)]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard let waitForExit = try? p.runForExit() else { return false }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + tmuxTimeout, execute: killer)
        waitForExit()
        killer.cancel()
        return p.terminationReason == .exit && p.terminationStatus == 0
    }

    /// Start (or reuse) a ttyd serving this terminal's session, and return its LAN URL.
    func endpoint(for id: UUID, name: String) -> Endpoint? {
        guard let ttydPath, let tmuxPath, let ip = Tooling.preferredIP() else { return nil }
        let session = RemoteServer.sessionName(for: id)

        if let inst = instances[id], inst.proc.isRunning {
            return Endpoint(url: "http://\(ip):\(inst.port)/", port: inst.port, session: session)
        }

        var port = nextPort
        while !Tooling.isPortFree(port) { port += 1 }
        nextPort = port + 1

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ttydPath)
        proc.arguments = [
            "-p", "\(port)",
            "-6",                                   // dual-stack, see below
            "-W",                                   // writable: let the browser type, not just watch
            "-t", "titleFixed=\(name) · FleetView",
            "-t", "disableLeaveAlert=true",
            tmuxPath, "-L", RemoteServer.socket, "-u", "attach", "-t", session,   // -u: force UTF-8 to this client (CJK)
        ]
        // `-6` because without it ttyd listens on IPv4 only, while FleetView's own dashboard socket
        // is dual-stack. A client that reaches the dashboard over IPv6 therefore gets a working Chat
        // tab (same origin) and a terminal iframe pointing at a port nothing answers on — the page
        // rebuilds that URL from `location.hostname`, so it inherits the address family it arrived
        // on. It costs one extra listening socket and makes the two servers agree.
        //
        // ttyd inherits the GUI app's minimal PATH; make sure it can still find tmux's deps.
        // A GUI app launched from Finder has no LANG, so tmux would treat this client as non-UTF-8
        // and replace Chinese with "?"; set a UTF-8 locale so the web renders CJK correctly.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["LANG"] = "en_US.UTF-8"
        env["LC_CTYPE"] = "en_US.UTF-8"
        proc.environment = env
        if let log = appendHandle() {
            proc.standardOutput = log
            proc.standardError = log
        }
        do { try proc.run() } catch { return nil }
        instances[id] = (port, proc)
        // Do not answer until it is actually listening. `run()` returns at spawn, ttyd binds ~20ms
        // later, and the browser opens the iframe the instant this response lands — losing that race
        // is a blank terminal that never retries on its own. Typically a ~20ms wait; the cap is
        // there so a ttyd that fails to start cannot hold the main actor.
        if !Tooling.waitForPort(port, timeout: 2.0) {
            FV.log("ttyd on :\(port) did not start listening within 2s — serving the URL anyway")
        }
        // A terminal becoming reachable from other devices is a security-relevant fact, and one no
        // state diff would show — the model is unchanged, a listener simply appeared.
        AppAudit.shared.auditor.emit("fleetview.ttyd.started",
                                     categories: ["network"],
                                     message: "terminal \"\(name)\" is now served on :\(port)",
                                     target: AuditTarget(kind: "terminal", id: id.uuidString, name: name),
                                     data: ["port": .int(port),
                                            "pid": .int(Int(proc.processIdentifier)),
                                            "writable": .bool(true),
                                            "tmux_session": .string(session)])
        return Endpoint(url: "http://\(ip):\(port)/", port: port, session: session)
    }

    /// Inject literal text into a session (used by the web input bar — robust CJK/IME input that
    /// bypasses xterm.js). `enter` also submits it, and checks that it did: see `Submit` for why a
    /// Return sent straight after the text is not enough. `done` hears the outcome, on the write
    /// queue, once the checking is over.
    /// `clearingReturned` is the card's last prompt: if the agent gave it back to its composer (an
    /// Escape from its window or the terminal mirror, which `reclaimComposer` never saw), it is
    /// taken out before typing — or this text would be typed on the end of it and sent as one —
    /// and handed to `onCleared`.
    func sendText(_ id: UUID, text: String, enter: Bool, clearingReturned: String? = nil,
                  onCleared: (@Sendable (String) -> Void)? = nil,
                  done: (@Sendable (Submit.Outcome) -> Void)? = nil) {
        guard let tmuxPath else { done?(.typed); return }
        let session = RemoteServer.sessionName(for: id)
        let mine = ledger.bump(session)
        let ledger = ledger
        writeQueue(for: session).async {
            if enter, !text.isEmpty, let prompt = clearingReturned, !prompt.isEmpty {
                let tmux: Submit.Tmux = { args, capture in
                    Self.spawnTmux(tmuxPath, args, timeout: Self.tmuxTimeout, capture: capture)
                }
                if let c = Submit.composerDraft(tmux(["capture-pane", "-p", "-e", "-t", session], true)),
                   Submit.isReturned(c, prompt: prompt) {
                    Submit.clearComposer(lines: c.components(separatedBy: "\n").count, session: session, tmux: tmux)
                    Thread.sleep(forTimeInterval: 0.2)
                    onCleared?(c)
                }
            }
            let outcome = Submit.run(text: text, enter: enter, session: session,
                                     superseded: { ledger.current(session) != mine },
                                     tmux: { args, capture in
                                         Self.spawnTmux(tmuxPath, args, timeout: Self.tmuxTimeout,
                                                        capture: capture)
                                     })
            if outcome == .stuck {
                FV.log("type: \(session) still holds its text after \(Submit.retries) extra Enters")
            }
            done?(outcome)
        }
    }

    /// Take the conversation back to before one of its prompts (see Rewind). On the terminal's write
    /// queue like every other write to it, and it bumps the ledger, so a `/type` still checking its
    /// Enter stops pressing keys into a list this has opened.
    func rewind(_ id: UUID, agent: Rewind.Agent, prompt: String, nth: Int,
                done: @escaping @Sendable (Rewind.Outcome) -> Void) {
        guard let tmuxPath else { done(.failed("noTerminal")); return }
        let session = RemoteServer.sessionName(for: id)
        ledger.bump(session)
        writeQueue(for: session).async {
            done(Rewind.run(agent: agent, prompt: prompt, nth: nth, session: session,
                            tmux: { args, capture in
                                Self.spawnTmux(tmuxPath, args, timeout: Self.tmuxTimeout, capture: capture)
                            }))
        }
    }

    /// After an Escape: if the agent gave the prompt it was interrupted on back into its composer,
    /// take it out again and report it. Left there, it is invisible from the web and the next
    /// message typed in is appended to it (2026-11-11, the PM: "帮我用threejs的ultra" sat in its
    /// composer after an Esc). `done` gets the text taken out, or nil. On the terminal's write queue,
    /// after the Escape itself, so nothing typed meanwhile is mistaken for the returned prompt.
    func reclaimComposer(_ id: UUID, prompt: String, after delay: TimeInterval = 1.0,
                         done: @escaping @Sendable (String?) -> Void) {
        guard let tmuxPath, !prompt.isEmpty else { done(nil); return }
        let session = RemoteServer.sessionName(for: id)
        writeQueue(for: session).async {
            let tmux: Submit.Tmux = { args, capture in
                Self.spawnTmux(tmuxPath, args, timeout: Self.tmuxTimeout, capture: capture)
            }
            var found: String?
            // Claude takes a moment to unwind the request; look a few times.
            for wait in [delay, 0.6, 0.8] {
                Thread.sleep(forTimeInterval: wait)
                if let c = Submit.composerDraft(tmux(["capture-pane", "-p", "-e", "-t", session], true)),
                   Submit.isReturned(c, prompt: prompt) { found = c; break }
            }
            guard let text = found else { done(nil); return }
            Submit.clearComposer(lines: text.components(separatedBy: "\n").count, session: session, tmux: tmux)
            done(text)
        }
    }

    /// What is really typed in the composer right now (Claude's dim suggestion counts as nothing),
    /// after anything queued for this terminal — nil when there is no composer on screen. For
    /// deciding whether typing would land on someone's leftovers.
    func peekComposer(_ id: UUID, done: @escaping @Sendable (String?) -> Void) {
        guard let tmuxPath else { done(nil); return }
        let session = RemoteServer.sessionName(for: id)
        writeQueue(for: session).async {
            done(Submit.composerDraft(Self.spawnTmux(tmuxPath, ["capture-pane", "-p", "-e", "-t", session],
                                                     timeout: Self.tmuxTimeout, capture: true)))
        }
    }

    /// Scroll a terminal for the web view's on-screen buttons (phones can't wheel-scroll).
    /// A full-screen TUI (Claude/Codex) runs on the alternate screen and grabs the mouse itself, so
    /// tmux copy-mode can't touch it — instead we feed it real SGR wheel events and IT scrolls its own
    /// view. A plain shell (main screen, no mouse) uses tmux copy-mode scrollback.
    func scroll(_ id: UUID, up: Bool) {
        guard tmuxPath != nil else { return }
        let session = RemoteServer.sessionName(for: id)
        if displayFlag(session, "#{mouse_any_flag}") == "1" {
            // A full-screen mouse app (Claude/Codex enabled SGR mouse): feed it discrete wheel events
            // just like a real trackpad. ESC [ < 64 ; 40 ; 15 M  (64 = wheel up, 65 = wheel down).
            let button: [UInt8] = up ? [0x36, 0x34] : [0x36, 0x35]
            let seq = ([0x1b, 0x5b, 0x3c] + button + [0x3b, 0x34, 0x30, 0x3b, 0x31, 0x35, 0x4d])
                .map { String(format: "%02x", $0) }
            for _ in 0..<4 { runTmux(["send-keys", "-t", session, "-H"] + seq, session: session) }
        } else {
            runTmux(["copy-mode", "-e", "-t", session], session: session)
            runTmux(["send-keys", "-X", "-t", session, up ? "halfpage-up" : "halfpage-down"],
                    session: session)
        }
    }

    /// Read one tmux format string for a session (e.g. "#{mouse_any_flag}").
    private func displayFlag(_ session: String, _ fmt: String) -> String {
        guard let tmuxPath else { return "" }
        return Self.spawnTmux(tmuxPath, ["display-message", "-p", "-t", session, fmt],
                              timeout: Self.tmuxTimeout, capture: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Send a named key (Escape, Enter, arrows, C-c…) — the web quick-keys for driving an agent.
    /// Whitelisted so a query param can't inject an arbitrary tmux command.
    func sendKey(_ id: UUID, _ key: String) {
        let allowed: Set<String> = ["Escape", "Enter", "Tab", "Space", "BSpace",
                                    "Up", "Down", "Left", "Right", "PageUp", "PageDown",
                                    "C-c", "C-d", "C-z", "C-l", "C-u", "C-a", "C-e"]
        guard allowed.contains(key), tmuxPath != nil else { return }
        let session = RemoteServer.sessionName(for: id)
        runTmux(["send-keys", "-t", session, key], session: session)
    }

    /// Ask the terminal's agent a one-off question using the SAME conversation context but WITHOUT
    /// touching the live session — Claude `--fork-session` (print mode) forks into a throwaway session,
    /// so the running terminal keeps going undisturbed. Returns the agent's answer text. Blocking;
    /// callers must run it off the main thread. `nonisolated` so it can run on a background queue.
    nonisolated static func ask(_ spec: AskSpec, question: String) -> String {
        // Run through a LOGIN shell so the agent inherits the user's real environment (PATH + auth) —
        // a GUI-launched app's env lacks it, and claude/codex would report "Not logged in". The prompt,
        // session id and cwd are passed as env vars (referenced quoted) so arbitrary text can't inject.
        // `spec.command` is one of AgentHome's four names, never text from a request, so it is safe
        // to put in the line itself. An `sp-claude` session has to be asked through `sp-claude`:
        // plain `claude` would answer from whatever account ~/.claude is logged into, if any.
        // Codex's counterpart is `exec fork`: `exec resume` would continue the live thread itself
        // and write the question into the conversation the terminal is in the middle of. And
        // `--ephemeral`, or the fork's rollout — same cwd, newest — becomes what the card is
        // attributed to (`CodexSession.resolve`) until the real thread writes again.
        let tool = spec.agent == "codex"
            ? spec.command + #" exec fork --ephemeral "$FV_SID" "$FV_Q""#
            : spec.command + #" -p --resume "$FV_SID" --fork-session "$FV_Q""#
        let p = Process()
        p.executableURL = URL(fileURLWithPath: FV.userShell)
        p.arguments = ["-lc", #"cd "$FV_CWD" && "# + tool]
        var env = ProcessInfo.processInfo.environment
        env["FV_SID"] = spec.sessionId
        env["FV_CWD"] = spec.cwd
        env["FV_Q"] = question
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return "(failed to launch shell)" }
        let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        p.waitUntilExit()
        if !o.isEmpty { return o }
        return e.isEmpty ? "(no answer)" : e
    }

    /// Capture a terminal's visible screen + `lines` of scrollback as plain text (for `fleetctl`
    /// to show the conversation and scan for error-terminated sessions, and for the web chat's
    /// answer buttons). Static and nonisolated because both callers run off the main actor; capped
    /// like every other tmux call, because it had no limit at all when it ran on the main thread,
    /// where a tmux that stopped answering would have frozen the board with it.
    nonisolated static func capturePane(_ tmuxPath: String, session: String, lines: Int) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxPath)
        p.arguments = ["-L", RemoteServer.socket, "capture-pane", "-p", "-t", session,
                       "-S", "-\(max(0, lines))"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard let waitForExit = try? p.runForExit() else { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + tmuxTimeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        waitForExit()
        killer.cancel()
        guard p.terminationReason == .exit, p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stop a terminal's web server and destroy its tmux session (called on Remove Terminal).
    ///
    /// The kill is a hangup, and an agent can survive one — so what was running is written down
    /// first and finished off afterwards if it is still there (`ProcessReaper`).
    func stop(_ id: UUID) {
        if let inst = instances.removeValue(forKey: id) {
            if inst.proc.isRunning { inst.proc.terminate() }
            AppAudit.shared.auditor.emit("fleetview.ttyd.stopped",
                                         categories: ["network"],
                                         message: "stopped serving a terminal on :\(inst.port)",
                                         target: AuditTarget(kind: "terminal", id: id.uuidString),
                                         data: ["port": .int(inst.port)])
        }
        let session = RemoteServer.sessionName(for: id)
        let plan = reapPlan(["list-panes", "-s", "-t", session], label: session, terminal: id)
        runTmuxSync(["kill-session", "-t", session])
        if let plan { reaper.reap(plan, auditor: AppAudit.shared.auditor) }
    }

    /// On quit, stop the web servers (free the ports) but LEAVE the tmux sessions running, so an
    /// agent keeps working while FleetView is closed and reattaches when you reopen the terminal.
    /// Sessions are only destroyed by closing a terminal (`stop`) or by Close All (`killAllSessions`).
    /// Orphan ttyd from a hard kill self-resolve — the next launch just picks fresh ports.
    func stopAll() {
        for (_, inst) in instances where inst.proc.isRunning { inst.proc.terminate() }
        instances.removeAll()
    }

    /// Destroy every FleetView tmux session at once (Close All Terminals).
    ///
    /// One `kill-server` rather than a `kill-session` per terminal: with a fleet open that is one
    /// process spawn instead of thirty, and the socket is FleetView's own — there is nothing else
    /// on it that could be caught by it. It also reaches sessions this instance never attached to,
    /// which is exactly what "close everything" has to mean after a relaunch left some behind.
    func killAllSessions() {
        stopAll()                       // the ttyd processes that were serving those sessions
        let plan = reapPlan(["list-panes", "-a"], label: "all sessions", terminal: nil)
        runTmuxSync(["kill-server"])
        if let plan { reaper.reap(plan, auditor: AppAudit.shared.auditor) }
        sessionGeneration &+= 1
        sessionPoll = nil
        sessionCache = []
        sessionCacheAt = .distantPast   // the 2s cache would otherwise report the dead as live
    }

    /// Block until every close has been seen through (see `ProcessReaper`). Quitting needs it: the
    /// checks run on timers, and those die with the app.
    func waitForReaping() { reaper.waitForPending(timeout: 10) }

    /// Write down what is running in these panes, before the kill that is supposed to end it.
    private func reapPlan(_ listPanes: [String], label: String, terminal: UUID?) -> ProcessReaper.Plan? {
        guard let tmuxPath else { return nil }
        let out = Self.spawnTmux(tmuxPath, listPanes + ["-F", "#{pane_pid}"],
                                 timeout: Self.tmuxTimeout, capture: true)
        let panes = out.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
        return panes.isEmpty ? nil : ProcessReaper.plan(panes: panes, label: label, terminal: terminal)
    }

    // MARK: - Setup

    /// Write FleetView's tmux config (idempotent; call once at launch). A dedicated socket + config
    /// keeps tmux invisible: no prefix key stealing, no status bar, instant Escape (Claude interrupt),
    /// and multi-client resize that follows whichever client is active.
    static func installConfig() {
        FV.ensureSupportDir()
        let conf = """
        # FleetView tmux — a transparent multiplexer so the desktop window (SwiftTerm) and the
        # web view (ttyd) share ONE session. Loaded only on FleetView's private `-L fleetview` socket.
        set -g escape-time 0          # forward Escape instantly (Claude's interrupt key)
        set -g status off             # no green status bar — looks like a plain terminal
        set -g prefix None            # disable the Ctrl-b prefix entirely: zero key interception
        set -g prefix2 None
        # Scrolling: mouse ON so the wheel scrolls tmux's scrollback (copy-mode) on the desktop and
        # in a desktop browser. With it OFF, the outer terminal (on tmux's alt screen) turns the wheel
        # into Up/Down arrow keys — the "scroll acts like arrow keys" bug. Phones can't wheel-scroll,
        # so the web view has explicit scroll buttons (see /scroll). Drag-select copies to the clipboard.
        set -g mouse on
        set -g set-clipboard on
        bind -T copy-mode-vi MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel "pbcopy"
        bind -T copy-mode    MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel "pbcopy"
        # Canonical smart wheel: forward a REAL wheel to full-screen mouse apps (Claude/Codex scroll
        # themselves), send arrows to alt-screen pagers (less), copy-mode for a plain shell. This makes
        # the desktop window and a desktop browser scroll correctly with no synthetic events.
        bind -n WheelUpPane   if -F "#{mouse_any_flag}" "send -M" { if -F "#{alternate_on}" "send -N3 Up" "copy-mode -e" }
        bind -n WheelDownPane if -F "#{mouse_any_flag}" "send -M" { if -F "#{alternate_on}" "send -N3 Down" "send -M" }
        set -g window-size latest     # multi-client size follows the most-recently-active client
        setw -g aggressive-resize on
        set -g history-limit 50000
        set -g focus-events on
        set -g destroy-unattached off # keep the session alive when the desktop window closes
        set -g default-terminal "tmux-256color"
        set -ga terminal-overrides ",*:Tc"   # truecolor passthrough
        """
        try? conf.write(to: FV.tmuxConf, atomically: true, encoding: .utf8)
        // Reload into an already-running server so open sessions pick up the change immediately
        // (a running server keeps its old options; only new servers read the file fresh).
        if let tmux = Tooling.find("tmux") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tmux)
            p.arguments = ["-L", socket, "source-file", FV.tmuxConf.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
    }

    // MARK: - Private

    /// Fire-and-forget tmux writes, off the caller's thread.
    ///
    /// `/type`, `/key` and `/scroll` are answered on the main actor, and a tmux write is not
    /// reliably fast: `send-keys` writes into the pane's pty, and a pane whose process has stopped
    /// reading — a TUI that crashed without exiting, which leaves the panel filling with raw escape
    /// bytes — lets that write block. Run inline with `waitUntilExit()` that froze the whole app,
    /// which is what "messaging another terminal hung FleetView" was.
    ///
    /// Serial per terminal, so a key still lands after the text typed before it. Every write counts
    /// in the ledger — that is how a submit check in flight learns it has been overtaken.
    private func runTmux(_ args: [String], session: String) {
        guard let tmuxPath else { return }
        ledger.bump(session)
        writeQueue(for: session).async { Self.spawnTmux(tmuxPath, args, timeout: Self.tmuxTimeout) }
    }

    /// One serial queue per terminal. It used to be one for all of them, which was fine while a
    /// write was a single spawn; a submit now waits on the TUI for up to a few seconds, and that
    /// must not hold up an Escape aimed at a different agent.
    private func writeQueue(for session: String) -> DispatchQueue {
        if let q = writeQueues[session] { return q }
        let q = DispatchQueue(label: "fun.puzhen.fleetview.tmux-write.\(session)")
        writeQueues[session] = q
        return q
    }

    /// For the callers that must not return before tmux has acted — closing a terminal, Close All.
    /// Still capped: a wedged tmux may cost seconds, never the session.
    private func runTmuxSync(_ args: [String]) {
        guard let tmuxPath else { return }
        Self.spawnTmux(tmuxPath, args, timeout: Self.tmuxTimeout)
    }

    /// Run a tmux command under a hard time limit, optionally capturing stdout.
    ///
    /// `Process.waitUntilExit()` has no timed variant, so this arms a terminate ahead of the wait.
    /// The order matters when capturing: `readDataToEndOfFile` blocks until EOF, which a wedged
    /// tmux never sends, so a limit applied after the read would never be reached.
    @discardableResult
    nonisolated private static func spawnTmux(_ tmuxPath: String, _ args: [String],
                                  timeout: TimeInterval, capture: Bool = false) -> String {
        runTmux(tmuxPath, args, timeout: timeout, capture: capture) ?? ""
    }

    struct Pane {
        let pid: pid_t
        let command: String
        let title: String
        var isShell: Bool { ["zsh", "bash", "fish", "sh", "nu", "tcsh"].contains(command) }
    }

    /// One bounded query for the entire fleet. App-server holds the rollout open outside
    /// the pane, but the TUI still sets the pane title to the active thread's name.
    nonisolated static func panes(_ path: String) -> [String: Pane] {
        let args = ["list-panes", "-a", "-F", "#{session_name}\t#{pane_pid}\t#{pane_current_command}\t#{pane_title}"]
        guard let text = runTmux(path, args, timeout: tmuxTimeout, capture: true) else { return [:] }
        var result: [String: Pane] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, let pid = pid_t(fields[1]) else { continue }
            result[String(fields[0])] = Pane(pid: pid, command: String(fields[2]), title: String(fields[3]))
        }
        return result
    }

    /// `spawnTmux` that tells "tmux answered" from "tmux never answered": nil when it could not be
    /// started or was killed at the time limit. A tmux that ran and printed nothing (no server, so no
    /// sessions) is still an answer, "".
    nonisolated private static func runTmux(_ tmuxPath: String, _ args: [String],
                                            timeout: TimeInterval, capture: Bool,
                                            sessionList: Bool = false) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxPath)
        p.arguments = ["-L", RemoteServer.socket] + args
        let pipe = capture ? Pipe() : nil
        p.standardOutput = pipe ?? FileHandle.nullDevice
        p.standardError = sessionList ? pipe : FileHandle.nullDevice
        guard let waitForExit = try? p.runForExit() else { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        var out = ""
        if let pipe {
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            out = String(data: d, encoding: .utf8) ?? ""
        }
        waitForExit()
        killer.cancel()
        guard p.terminationReason == .exit else { return nil }
        if sessionList && p.terminationStatus != 0 {
            // tmux exits nonzero when its last session has gone and the socket
            // disappeared. Other diagnostics must not mark the entire fleet exited.
            if out.hasPrefix("no server running on ") ||
               (out.hasPrefix("error connecting to ") && out.contains("No such file or directory")) {
                return ""
            }
            return nil
        }
        return out
    }

    /// Ordering within one terminal is the whole contract of `send-keys` + `Enter`; see `writeQueue`.
    private var writeQueues: [String: DispatchQueue] = [:]
    private let ledger = WriteLedger()
    private let reaper = ProcessReaper()

    /// Long enough that a busy tmux still completes, short enough that a wedged one is an
    /// inconvenience rather than a hang.
    nonisolated private static let tmuxTimeout: TimeInterval = 5

    private func prepareLog() -> URL {
        let url = FV.remoteLog
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        return url
    }

    /// A write handle every ttyd can share. O_APPEND matters: each instance used to get its own
    /// handle seeked to the end, and "seek then write" is two steps — concurrent instances wrote
    /// over each other, leaving lines spliced together mid-word. 4% of this log was torn that way,
    /// and it is the only record of which client actually reached a terminal.
    private func appendHandle() -> FileHandle? {
        let fd = open(prepareLog().path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        return fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
    }
}
