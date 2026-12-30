import Foundation

/// Turns a search hit into a command that opens that conversation *at that point* — treeflow
/// semantics, including branches that were later abandoned. Opening an old node is the whole
/// reason to search: finding the text is only half of it.
///
/// The two backends are resolved differently, for a concrete reason. FleetView already contains a
/// Swift port of treeflow's Claude forking (`SessionForge`), so Claude hits are resolved in-process
/// and open instantly. Nothing equivalent exists for Codex — rollouts are stored by date rather
/// than by project and branch via `forked_from_id` — but the `treeflow` CLI implements it already,
/// so Codex hits shell out to it rather than growing a second copy of that logic here.
enum SearchOpen {

    /// Everything a terminal needs to land on the hit.
    struct Plan {
        let command: String       // typed into a fresh shell
        let cwd: String           // where that terminal should start
        let label: String         // short terminal name
        let synthesized: Bool     // a fork file was written (vs. a plain resume)
        let detail: String        // one line for the log
    }

    enum OpenError: LocalizedError {
        case notClaudeProject(String)
        case treeflowMissing
        case treeflowUnusable
        case treeflow(String)
        case noCwd(String)

        var errorDescription: String? {
            switch self {
            case .notClaudeProject(let p): return L(.errNotClaudeProject(p))
            case .treeflowMissing:
                // Say the command, not just the name: this is the only thing standing between the
                // user and a Codex conversation opening, and it is one line.
                return L(.treeflowMissing) + "pipx install \(treeflowSource)"
            case .treeflowUnusable:
                // Not `pipx install --force`: with uv as its backend pipx 1.14 cannot replace a
                // virtual environment that already exists, and fails the same way every time.
                return L(.treeflowUnusable)
                     + "pipx uninstall treeflow; pipx install \(treeflowSource)"
            case .treeflow(let m): return "treeflow: \(m)"
            // Name the file: every remaining way to reach this is a property of one transcript
            // (deleted, or never recorded a cwd anywhere), and without it the report is unactionable.
            case .noCwd(let p): return L(.errNoCwd(p))
            }
        }
    }

    private static let treeflowSource = "git+https://github.com/nitpicker55555/Agent-Treeflow.git"

    // MARK: - Entry point

    /// Resolve a hit. Does file IO and may run a subprocess — call off the main thread.
    ///
    /// `subPool` is what the card that last held the conversation ran (`TerminalSession.subPool`),
    /// which decides between `claude` and `sp-claude` where the transcript's folder cannot.
    static func plan(for hit: SearchIndex.Hit, inheritedFlags: [String] = [],
                     subPool: Bool? = nil) throws -> Plan {
        switch hit.src {
        case .claude: return try planClaude(hit, inheritedFlags: inheritedFlags, subPool: subPool)
        case .codex: return try planCodex(hit, subPool: subPool)
        }
    }

    /// A short terminal name from the hit's text, so the card is recognisable on the board.
    static func label(_ hit: SearchIndex.Hit) -> String {
        let flat = hit.body.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "⌕ " + String(flat.prefix(12))
    }

    // MARK: - Claude

    private static func planClaude(_ hit: SearchIndex.Hit, inheritedFlags: [String],
                                   subPool: Bool?) throws -> Plan {
        guard let projectDir = claudeProjectDir(for: hit.path) else {
            throw OpenError.notClaudeProject(hit.path)
        }
        let anchor = anchorUuid(for: hit)
        // Ask first whether some session already resumes to exactly this node: stock
        // `claude --resume <sid>` then lands here and nothing has to be written. This matters more
        // than it looks — a synthetic fork copies the whole ancestor chain, which runs 9–14 MB on
        // this machine, and it also makes re-opening the same hit free, because the fork written
        // the first time is itself natively reachable afterwards.
        let native = SessionTreeBuilder.build(projectDir: projectDir, boundSessionId: nil)
            .nodes[anchor]?.nativeSessionId
        let fork = try SessionForge.fork(projectDir: projectDir, targetUuid: anchor,
                                         nativeSessionId: native)
        // Where to open the terminal. Two things have to hold, and only one of them was checked:
        //
        // 1. There has to *be* an answer. The index records the cwd it saw, but an incremental pass
        //    over pure tool traffic (Claude) or anything past line 0 (Codex) sees none — and that
        //    emptiness used to be written over the folder already stored. So a missing index value
        //    is normal, not a corruption, and the transcript is read directly instead.
        // 2. It has to be the folder this file is *filed under*. `--resume <sid>` looks the session
        //    up beneath the slug of the current directory, so a truthful-but-different cwd — the
        //    subdirectory a subagent was started in, say — opens the fork on "No conversation
        //    found" without ever mentioning the directory. Recorded cwds fail that test far more
        //    often than they pass it, so the slug is decoded when they disagree.
        let recorded = hit.project.isEmpty
            ? SessionForge.sessionCwd(transcriptPath: hit.path)
            : hit.project
        let filedUnder = projectDir.lastPathComponent
        let cwd = (recorded.map { SessionForge.slugify($0) == filedUnder } == true)
            ? recorded!
            : (SessionForge.projectCwd(projectDir: projectDir) ?? recorded ?? "")
        guard !cwd.isEmpty else { throw OpenError.noCwd(hit.path) }
        // A fork duplicates an existing conversation, so indexing it would show every prompt twice.
        // Registering it seeds the index's byte offset past the copied prefix — work done in the
        // resumed session *after* this point is new, and is indexed normally. Registered with the
        // resolved `cwd` rather than `hit.project`: a fork inherits its parent's folder, and writing
        // the empty string this hit may have carried would hand the same un-openable state to the
        // next drag — which is how one un-openable hit used to breed more of them.
        if let written = fork.wroteFile {
            SearchIndex.excludeCopiedPrefix(path: written.path, src: .claude,
                                            session: fork.sessionId, project: cwd)
        }
        let command = SessionForge.resumeCommand(sessionId: fork.sessionId,
                                                 inheritedFlags: inheritedFlags,
                                                 skipPermissions: true, cwd: cwd,
                                                 command: AgentHome.resuming(hit.path, kind: .claude,
                                                                             subPool: subPool,
                                                                             forkedFrom: fork.sourceSessionId
                                                                                 ?? hit.session).command)
        return Plan(command: command, cwd: cwd, label: label(hit),
                    synthesized: fork.wroteFile != nil,
                    detail: "claude node=\(anchor.prefix(8)) sid=\(fork.sessionId.prefix(8)) " +
                            "chain=\(fork.chainLength)")
    }

    /// The uuid to fork at. A prompt hit is already the anchor; a reply hit has to walk up to the
    /// prompt whose turn it belongs to, which is where treeflow anchors a node.
    private static func anchorUuid(for hit: SearchIndex.Hit) -> String {
        guard hit.role == .assistant else { return hit.node }
        let (records, _, _) = SessionTreeBuilder.parseFile(URL(fileURLWithPath: hit.path))
        var byUuid: [String: SlimRecord] = [:]
        for r in records { if byUuid[r.uuid] == nil { byUuid[r.uuid] = r } }

        var cur: String? = hit.node
        var seen = Set<String>()
        while let u = cur, !seen.contains(u), let r = byUuid[u] {
            seen.insert(u)
            if r.isPrompt { return u }
            cur = r.parent
        }
        // No prompt above it in this file (a chain that crosses files, or a subagent transcript):
        // forking at the record itself still lands on the right conversation.
        return hit.node
    }

    /// `~/.claude/projects/<slug>/…` → the `<slug>` directory, whatever layout the file is in
    /// (`<sid>.jsonl`, `<sid>/*.jsonl`, or `<sid>/subagents/agent-*.jsonl`). sub-pool's `projects`
    /// counts the same when it is a folder of its own.
    private static func claudeProjectDir(for path: String) -> URL? {
        for r in AgentHome.roots(.claude) {
            let root = r.url.standardizedFileURL.path
            var dir = URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent()
            while dir.path.hasPrefix(root + "/") {
                if dir.deletingLastPathComponent().path == root { return dir }
                dir = dir.deletingLastPathComponent()
            }
        }
        return nil
    }

    // MARK: - Codex

    private static func planCodex(_ hit: SearchIndex.Hit, subPool: Bool?) throws -> Plan {
        // A rollout's cwd is on its `session_meta` record — the very first line — so every
        // incremental index pass after the first one starts past it and learns nothing. Reading the
        // head here is the same fallback the Claude side gets from reading the tail, and without it
        // a Codex hit in a session that was still being written when it was first indexed could
        // never be opened at all.
        let cwd = hit.project.isEmpty ? (CodexSession.rolloutCwd(hit.path) ?? "") : hit.project
        guard !cwd.isEmpty else { throw OpenError.noCwd(hit.path) }
        return try planCodexNode(node: hit.node, cwd: cwd, label: label(hit), subPool: subPool)
    }

    /// Open a Codex node by its treeflow address (`<session-id>:<n>`).
    ///
    /// Split out from the search path because the session tree addresses nodes identically — see
    /// CodexTree, which numbers prompts the way treeflow does precisely so that a node dragged off
    /// the tree and a node dragged out of search results are the same string and open the same way.
    ///
    /// treeflow knows one sessions folder, `~/.codex/sessions` unless `CODEX_SESSIONS_DIR` says
    /// otherwise, and answers with a `codex` command. A node from an `sp-codex` session is in
    /// sub-pool's folder and resumes only through `sp-codex` (see AgentHome), so both are pointed
    /// there — treeflow also writes its synthesised rollout into the folder it was given, which is
    /// the one `sp-codex` will look in.
    static func planCodexNode(node: String, cwd: String, label: String,
                              subPool: Bool? = nil) throws -> Plan {
        guard let tool = treeflowPath() else { throw OpenError.treeflowMissing }
        // The address names the file the turn is in — a revert's segment has an id of its own.
        let rolloutId = String(node.split(separator: ":").first ?? "")
        let rollout = CodexTree.rolloutPath(ofRollout: rolloutId, roots: CodexSession.sessionRoots)
        let home = AgentHome.resuming(rollout, kind: .codex, subPool: subPool)
        // Always said, not only for sub-pool: treeflow follows `CODEX_HOME` too, and one inherited
        // from whatever shell started FleetView would send it somewhere else.
        var env: [String: String] = [:]
        if let root = AgentHome.roots(.codex).first(where: { $0.homes.contains(home) }) {
            env["CODEX_SESSIONS_DIR"] = root.url.path
        }
        // treeflow scopes Codex sessions by cwd and has no way to be told a session id directly,
        // so the project path is not optional here.
        let out = try run(tool, ["-p", cwd, "--codex", "resume", node, "--json"],
                          cwd: cwd, env: env)
        let answer = (try? JSONSerialization.jsonObject(with: out.answer)) as? [String: Any]
        guard let obj = answer, var command = obj["command"] as? String else {
            // The command being on PATH says nothing about it running: pipx leaves its launcher
            // behind when the package under it is gone, and every open then failed with the last
            // line of a Python traceback. `--version` came with 0.2.0, the first version that
            // reads what Codex writes now, so one question covers broken and too old.
            guard (try? run(tool, ["--version"], cwd: cwd))?.ok == true else {
                throw OpenError.treeflowUnusable
            }
            throw OpenError.treeflow(answer?["error"] as? String ?? out.complaint)
        }
        if home.viaSubPool, command.hasPrefix("codex ") {
            command = home.command + command.dropFirst("codex".count)
        }
        let synthesized = (obj["synthesized"] as? Bool) ?? false
        let chain = (obj["chain_length"] as? Int) ?? 0
        let sid = (obj["session_id"] as? String) ?? ""
        // Same reasoning as the Claude side: treeflow wrote a copy of the rollout, and it must not
        // come back as a second set of hits.
        if synthesized, let file = obj["file"] as? String {
            // `cwd`, not `hit.project`: registering the copy with the empty string this hit may have
            // carried would hand the same un-openable state straight to the next drag.
            SearchIndex.excludeCopiedPrefix(path: file, src: .codex, session: sid, project: cwd)
        }
        return Plan(command: "cd \(shellQuote(cwd)) && \(command)",
                    cwd: cwd, label: label, synthesized: synthesized,
                    detail: "codex node=\(node) sid=\(sid.prefix(8)) chain=\(chain)")
    }

    /// treeflow usually installs to `~/.local/bin`, which `Tooling.find` reaches via the login
    /// shell but does not probe directly.
    static func treeflowPath() -> String? {
        let local = FV.home.appendingPathComponent(".local/bin/treeflow").path
        if FileManager.default.isExecutableFile(atPath: local) { return local }
        return Tooling.find("treeflow")
    }

    /// stdout and stderr are kept apart: treeflow prints its notices to stderr, and one of those in
    /// front of the JSON would make a good answer unreadable.
    private static func run(_ tool: String, _ args: [String], cwd: String,
                            env: [String: String] = [:]) throws
        -> (ok: Bool, answer: Data, complaint: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        if !env.isEmpty {
            proc.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
        }
        let pipe = Pipe(), errors = Pipe()
        proc.standardOutput = pipe
        proc.standardError = errors
        do { try proc.run() } catch { throw OpenError.treeflow(error.localizedDescription) }
        // Read before waiting, and both at once: a full pipe buffer would deadlock the child.
        var complaint = Data()
        let reading = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: reading) {
            complaint = errors.fileHandleForReading.readDataToEndOfFile()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        proc.waitUntilExit()
        let said = [complaint, data].map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (proc.terminationStatus == 0, data, said)
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
