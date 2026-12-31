import FleetViewFiles
import Foundation
import Darwin

/// Works out what a Codex terminal is doing by reading its rollout, without depending on hooks.
///
/// Codex has a hook-trust gate: a `[[hooks.*]]` block in `config.toml` is silently skipped unless
/// the hooks have been trusted, and there is no error to notice. Verified by running the same
/// prompt twice — identical config, identical environment, and only `--dangerously-bypass-hook-trust`
/// made them fire. So FleetView never received a single Codex event: the terminal→session pointer
/// was never written, the recorded transcript stayed at whatever was first guessed, and the status
/// never left `idle`. A conversation opened from the web showed a rollout from days earlier while
/// the terminal was actively working.
///
/// Everything needed is in the rollout itself, so that is where it now comes from. This also fixes
/// sessions that are *already running* — nothing has to be restarted for it to take effect.
enum CodexSession {

    /// Every folder Codex files rollouts in: `~/.codex/sessions`, and sub-pool's when `sp-codex` is
    /// in use (see AgentHome).
    static var sessionRoots: [URL] { AgentHome.roots(.codex).map(\.url) }

    /// How far back a rollout can have been touched and still count as this terminal's live one.
    /// A session idle for longer than this is not what the terminal is writing now.
    private static let staleAfter: TimeInterval = 48 * 3600

    // MARK: - Which rollout

    /// A rollout's `cwd`, and whether it is a worker's, from the `session_meta` record at its head.
    /// Cached by path because both are fixed for the life of the file, and resolving a terminal must
    /// not re-read every candidate.
    ///
    /// Its own cache rather than `CodexTree.meta`'s, which the tree panel empties whenever a rollout
    /// appears — every few seconds during a multi-agent run — while this is asked once a second for
    /// every Codex terminal.
    private static var headCache: [String: (cwd: String, isWorker: Bool, typedInto: Bool)] = [:]
    private static let lock = NSLock()

    static func rolloutCwd(_ path: String) -> String? { rolloutHead(path)?.cwd }

    private static func rolloutHead(_ path: String) -> (cwd: String, isWorker: Bool, typedInto: Bool)? {
        lock.lock()
        if let c = headCache[path] { lock.unlock(); return c }
        lock.unlock()

        guard let m = CodexTree.meta(path) else { return nil }
        let head = (m.cwd, m.isWorker, m.isTUI)
        lock.lock(); headCache[path] = head; lock.unlock()
        return head
    }

    /// The last walk, and when it was taken. The scan stats every rollout under `~/.codex/sessions`
    /// — 2000 files here, ~26ms — and it was being repeated per Codex terminal per second, on the
    /// main actor. It is cached rather than pruned by date because a rollout opened a week ago and
    /// still being appended to is a live session, and pruning by day-directory would lose it.
    ///
    /// Three seconds because of what this actually answers: *which* rollout a terminal is writing,
    /// which only changes when a new session starts. Whether that session is working right now is a
    /// separate read (`snapshot`) that is not cached this way. So the visible cost of the staleness
    /// is that a brand-new Codex session can take up to 3s to be attributed — while every existing
    /// one stays exact.
    ///
    /// One walk per sessions folder, so a card known to run one CLI never pays for the other's:
    /// sub-pool's folder held 7000 rollouts here against `~/.codex`'s 2400, and walking it took the
    /// scan from 9ms to 29ms.
    private static var rolloutScan: [String: (at: Date, list: [Recent])] = [:]
    private static let scanTTL: TimeInterval = 3.0

    /// A live-enough rollout, and the homes whose CLI could be writing it — two when `codex` and
    /// `sp-codex` share one folder.
    private struct Recent { let path: String; let mtime: Date; let homes: [AgentHome] }

    /// Rollouts touched recently enough to be live, newest first, from the folders `home` files
    /// into — every one of them when nil.
    private static func recentRollouts(home: AgentHome?) -> [Recent] {
        AgentHome.roots(.codex).filter { home.map($0.homes.contains) ?? true }
            .flatMap(recentRollouts(in:))
            .sorted { $0.mtime > $1.mtime }
    }

    /// Codex files rollouts under `sessions/YYYY/MM/DD/`.
    private static func recentRollouts(in root: AgentHome.Root) -> [Recent] {
        lock.lock()
        if let s = rolloutScan[root.url.path], Date().timeIntervalSince(s.at) < scanTTL {
            let cached = s.list; lock.unlock(); return cached
        }
        lock.unlock()
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-staleAfter)
        var out: [Recent] = []
        // Walk day directories rather than the whole tree: there are thousands of rollouts and only
        // the last couple of days can hold a live one.
        guard let years = try? fm.contentsOfDirectory(at: root.url, includingPropertiesForKeys: nil)
        else { return [] }
        for y in years {
            guard let months = try? fm.contentsOfDirectory(at: y, includingPropertiesForKeys: nil) else { continue }
            for m in months {
                guard let days = try? fm.contentsOfDirectory(at: m, includingPropertiesForKeys: nil) else { continue }
                for d in days {
                    guard let files = try? fm.contentsOfDirectory(
                        at: d, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                    for f in files where f.pathExtension == "jsonl" {
                        let t = (try? f.resourceValues(forKeys: [.contentModificationDateKey])
                            .contentModificationDate) ?? .distantPast
                        if t > cutoff { out.append(Recent(path: f.path, mtime: t, homes: root.homes)) }
                    }
                }
            }
        }
        lock.lock(); rolloutScan[root.url.path] = (Date(), out); lock.unlock()
        return out
    }

    /// App-server serves several terminals from one process. Its TUI sets a pane
    /// title, and session_index maps that name to a thread. Names are not unique.
    private static var indexes: [String: (Date, [String: Set<String>])] = [:]

    private static func namedThread(title: String, home: AgentHome?) -> String? {
        guard let name = CodexRollout.threadName(title) else { return nil }
        var ids = Set<String>()
        for h in home.map({ [$0] }) ?? [.codex, .subPoolCodex] {
            let url = h.dir.appendingPathComponent("session_index.jsonl")
            guard let mtime = modified(url.path) else { continue }
            lock.lock()
            let cached = indexes[url.path]
            lock.unlock()
            if let cached, cached.0 == mtime {
                ids.formUnion(cached.1[name] ?? [])
                continue
            }
            guard let data = try? Data(contentsOf: url) else { continue }
            var latest: [String: String] = [:]
            for line in data.split(separator: 10) {
                guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = row["id"] as? String, let label = row["thread_name"] as? String else { continue }
                latest[id] = label
            }
            var byName: [String: Set<String>] = [:]
            for (id, label) in latest { byName[label, default: []].insert(id) }
            lock.lock(); indexes[url.path] = (mtime, byName); lock.unlock()
            ids.formUnion(byName[name] ?? [])
        }
        return ids.count == 1 ? ids.first : nil
    }

    static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private static var snapshots: [String: CodexRollout.Snapshot] = [:]

    static func snapshot(_ path: String) -> CodexRollout.Snapshot? {
        lock.lock()
        var state = snapshots[path] ?? CodexRollout.Snapshot()
        lock.unlock()
        do { try state.update(path: path, clean: PromptText.clean) } catch { return nil }
        lock.lock(); snapshots[path] = state; lock.unlock()
        return state
    }

    struct Target {
        let id: UUID
        let cwd: String
        let home: AgentHome?
        let hook: String?
        let stored: String?
        let launch: Date?
        let resume: String?
        let session: String
    }

    /// Explicitly resumed threads may be old or come from another cwd. Only the
    /// time-based fallback needs an unclaimed, newly created rollout in this cwd.
    static func resolve(_ t: Target, pane: RemoteServer.Pane?,
                        claimed: Set<String>, launches: [String: Date]) -> String? {
        func valid(_ path: String) -> Bool {
            guard AgentHome.isCodex(path), FileManager.default.fileExists(atPath: path),
                  let head = rolloutHead(path), !head.isWorker else { return false }
            return t.home.map { AgentHome.homes(holding: path).contains($0) } ?? true
        }
        func recent(_ path: String) -> Bool {
            guard let launch = t.launch else { return true }
            return (modified(path) ?? .distantPast) >= launch.addingTimeInterval(-2)
        }
        let stored = t.stored.flatMap { valid($0) ? $0 : nil }
        let hook = t.hook.flatMap { valid($0) && recent($0) ? $0 : nil }
        let named = pane.flatMap { namedThread(title: $0.title, home: t.home) }
        // A newly selected thread can supersede the command which originally started the CLI.
        if let named, let path = CodexTree.rolloutPath(ofThread: named),
           valid(path), let head = rolloutHead(path), head.typedInto,
           (head.cwd == t.cwd || path == stored || named == t.resume) { return path }
        if let id = t.resume, let path = CodexTree.rolloutPath(ofThread: id), valid(path) { return path }
        if let hook, hook != stored, (modified(hook) ?? .distantPast) > (stored.flatMap(modified) ?? .distantPast) {
            return hook
        }
        if let stored, recent(stored) {
            // Esc Esc creates a new segment of the same thread.
            let sid = CodexTree.sessionId(fromRollout: stored)
            if let path = CodexTree.rolloutPath(ofThread: sid), path > stored, valid(path) { return path }
            return stored
        }
        if let hook { return hook }
        let candidates = recentRollouts(home: t.home).filter { row in
            guard !claimed.contains(row.path),
                  t.launch.map({ row.mtime >= $0.addingTimeInterval(-2) }) ?? true,
                  let head = rolloutHead(row.path) else { return false }
            return head.typedInto && !head.isWorker && head.cwd == t.cwd
        }
        if let pane, !candidates.isEmpty {
            let open = paneFiles(pane.pid)
            if let held = candidates.first(where: { open.contains(($0.path as NSString).resolvingSymlinksInPath) }) {
                return held.path
            }
        }
        guard t.launch != nil else { return nil }
        let starts = candidates.reduce(into: [String: Date]()) { result, row in
            if let meta = CodexTree.meta(row.path) { result[row.path] = date(meta.started) }
        }
        return CodexRollout.unambiguousMatches(launches: launches, starts: starts)[t.id.uuidString]
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    // MARK: - Whose rollout

    /// Legacy standalone CLIs keep their rollout open. Read the pane once for
    /// all candidates, and never cache a negative result across a new CLI launch.
    private static func paneFiles(_ pane: pid_t) -> Set<String> {
        let sid = getsid(pane)
        guard sid > 0, sid != getsid(0) else { return [] }
        let paths = ProcTable.read().filter { $0.sid == sid }.flatMap { openFiles($0.pid) }
        return Set(paths.filter { $0.hasSuffix(".jsonl") }.map { ($0 as NSString).resolvingSymlinksInPath })
    }

    /// A split TUI can keep several conversations open. Require the same foreground
    /// Codex process to hold the card's main rollout and any side we offer for input.
    static func liveRollouts(pane: pid_t, main: String) -> Set<String> {
        let sid = getsid(pane)
        guard sid > 0, sid != getsid(0) else { return [] }
        let parent = (main as NSString).resolvingSymlinksInPath
        for process in ProcTable.read() where process.sid == sid && process.comm == "codex" {
            guard ProcTable.hasTerminal(process.pid) == true else { continue }
            let paths = openFiles(process.pid).filter { $0.hasSuffix(".jsonl") }
                .map { ($0 as NSString).resolvingSymlinksInPath }
            if paths.contains(parent) { return Set(paths) }
        }
        return []
    }

    /// The paths of the regular files `pid` has open (libproc; this user's processes only).
    private static func openFiles(_ pid: pid_t) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let got = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard got > 0 else { return [] }
        var out: [String] = []
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let n = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info,
                                   Int32(MemoryLayout<vnode_fdinfowithpath>.size))
            guard n == Int32(MemoryLayout<vnode_fdinfowithpath>.size) else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !path.isEmpty { out.append(path) }
        }
        return out
    }
}
