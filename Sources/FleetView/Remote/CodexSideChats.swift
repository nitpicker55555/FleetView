import Foundation

/// Codex /side keeps each question thread in its own rollout. A normal fork and a
/// worker can name exactly the same parent, so only tui_side_chat belongs here.
enum CodexSideChats {
    struct Entry: Codable, Sendable {
        let id: String
        let title: String
        let started: String
        let open: Bool
    }

    private struct Index {
        let updated: Date
        let byParent: [String: [CodexTree.Meta]]
    }

    private static let lock = NSLock()
    private static var indexes: [URL: Index] = [:]

    /// Long polls recheck even when nothing was written. Share one directory walk
    /// between all cards in a home, including cards with no side chats yet.
    private static func index(in root: URL) -> Index {
        lock.lock()
        defer { lock.unlock() }
        if let cached = indexes[root], Date().timeIntervalSince(cached.updated) < 5 { return cached }

        var latest: [String: CodexTree.Meta] = [:]
        for path in CodexTree.rolloutPaths(roots: [root]) {
            guard let meta = CodexTree.meta(path), meta.sideParent != nil else { continue }
            if let previous = latest[meta.sid], previous.path >= path { continue }
            latest[meta.sid] = meta
        }
        var byParent: [String: [CodexTree.Meta]] = [:]
        for side in latest.values {
            guard let parent = side.sideParent else { continue }
            byParent[parent, default: []].append(side)
        }
        for parent in byParent.keys {
            byParent[parent]?.sort { ($0.started, $0.sid) > ($1.started, $1.sid) }
        }
        let index = Index(updated: Date(), byParent: byParent)
        indexes[root] = index
        return index
    }

    /// Resolve both chat and image requests from the card's own transcript. The
    /// browser can select a listed child UUID, never a path or an unrelated thread.
    static func select(_ card: ConversationSpec, side: String?, list: Bool) -> ConversationSpec? {
        guard let path = card.path, AgentHome.isCodex(path), let bound = CodexTree.meta(path),
              let root = AgentHome.roots(.codex).first(where: { path.hasPrefix($0.url.path + "/") })
        else { return side == nil ? card : nil }

        var spec = card
        // The terminal hook may have most recently reported a tool call in /side.
        if let parent = bound.sideParent,
           let main = CodexTree.rolloutPath(ofThread: parent), main.hasPrefix(root.url.path + "/") {
            spec.path = main
        }
        guard list || side != nil else { return spec }
        let parent = bound.sideParent ?? bound.sid
        let children = index(in: root.url).byParent[parent] ?? []
        var open = Set<String>()
        if list, !children.isEmpty, card.liveCodex, let tmux = card.tmuxPath,
           let main = spec.path, CodexTree.meta(main)?.sid == parent,
           let pane = RemoteServer.panes(tmux)[card.tmuxSession], !pane.isShell {
            let held = CodexSession.liveRollouts(pane: pane.pid, main: main)
            for child in children where held.contains((child.path as NSString).resolvingSymlinksInPath) {
                open.insert(child.sid)
            }
        }
        if let side {
            guard let child = children.first(where: { $0.sid == side }),
                  FileManager.default.fileExists(atPath: child.path) else { return nil }
            spec = ConversationSpec(path: child.path, cwd: child.cwd, ownPrompt: "", status: nil,
                                    shared: 0, tmuxPath: nil, tmuxSession: "")
            if open.contains(side) {
                spec.queueThread = side
                spec.status = CodexSession.snapshot(child.path)?.working == true ? "working" : "idle"
            }
        } else if !open.isEmpty {
            // The TUI's cursor may be in either composer. Address both by UUID.
            spec.queueThread = parent
        }
        if list, !children.isEmpty {
            spec.sides = children.compactMap { child in
                let first = CodexTree.turns(of: child.path).first
                let live = open.contains(child.sid)
                guard first != nil || live else { return nil }
                return Entry(id: child.sid, title: String((first?.text ?? "").prefix(80)),
                             started: child.started, open: live)
            }
        }
        return spec
    }

    private static let codex = Tooling.find("codex")

    /// Recheck on the card's serial write queue. A stale tab must never type into
    /// the foreground pane or resume a conversation that the user has closed.
    static func enqueue(_ card: ConversationSpec, side: String?, thread: String, text: String) -> String {
        guard let executable = codex else { return "unavailable" }
        guard UUID(uuidString: thread) != nil,
              let current = select(card, side: side, list: true), current.queueThread == thread,
              let path = current.path else { return "closed" }
        let home = AgentHome.resuming(path, kind: .codex, subPool: card.codexSubPool)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["queue", "--thread", thread, "--message=" + text]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = home.dir.path
        // An npm installation launches node via /usr/bin/env. Finder's PATH omits it.
        env["PATH"] = (executable as NSString).deletingLastPathComponent + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        process.environment = env
        process.currentDirectoryURL = home.dir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard let wait = try? process.runForExit() else { return "unavailable" }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        wait()
        timeout.cancel()
        return process.terminationStatus == 0 ? "queued" : "unavailable"
    }
}
