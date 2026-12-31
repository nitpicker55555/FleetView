import FleetViewFiles
import Foundation

/// One normalized message in the web conversation view. Both Claude and Codex transcripts are
/// parsed into this shape so the page renders a single, simple format.
/// One before/after pair from an edit tool — the web view renders it as a diff.
struct ConvEdit: Codable {
    let old: String
    let new: String
}

/// An image in a transcript line: the line's position and which image of that line it is, counted
/// the way `Conversation.imageBlocks` counts them.
struct ConvImage: Codable {
    let at: Double
    let n: Int
    let mime: String?
}

struct ConvMsg: Codable {
    let role: String        // "user" | "assistant" | "tool" | "system"
    let kind: String        // "text" | "thinking" | "tool"
    var text: String        // message text, or a one-line tool summary
    var tool: String?       // tool name (kind == "tool")
    var cat: String?        // terminal | edit | read | search | web | task | other
    var detail: String?     // tool input detail (when there's nothing better to show)
    var output: String?     // tool result (truncated)
    var ok: Bool?           // tool succeeded
    var ts: String?         // ISO timestamp
    var sub: Bool           // from a subagent / sidechain
    var file: String? = nil       // file an edit touched
    var edits: [ConvEdit]? = nil  // Edit / MultiEdit / Write → rendered as a diff
    var patch: String? = nil      // Codex apply_patch → already a patch, just colourised
    var pending: Bool = false     // tool call with no result yet → still running, or awaiting approval
    var queued: Bool = false      // typed mid-turn: a queued_command in the transcript, or else prompt history
    /// Where the message sits in the conversation: the byte offset of the transcript line it came
    /// from, plus a fraction for the second and later message of one line (see `Conversation.build`).
    /// Positions only grow as the file does, so the page can keep a message that slid out of the
    /// polled window and ask for the ones before its oldest (`before=`) without overlap or a gap.
    var at: Double? = nil
    /// Images the message carries — pasted into a prompt, or in a tool's result (a screenshot, an
    /// image file read). Only where they are; the page fetches each from `/conversation/image`, so
    /// the 3 s poll does not carry megabytes of base64.
    var images: [ConvImage]? = nil
    var trigger: String? = nil    // kind == "compact": "auto" or "manual", when the transcript says
    var tokens: Int? = nil        // kind == "compact": how full the context was when it ran
    /// A tool call sent without its input and output (`slim=1`): the page fetches them when the card
    /// is opened. `stat` is the +added/−removed its collapsed card shows for an edit or a patch.
    var lazy: Bool? = nil
    var stat: [Int]? = nil
}

/// One tappable choice parsed off the agent's on-screen prompt (e.g. "1. Yes"), so a permission
/// request can be answered from the web with a button instead of guessing a digit.
struct ConvOption: Codable {
    let n: String
    let label: String
}

/// Session-level facts shown around the conversation: which model, what permission mode, how full
/// the context window is, and what (if anything) the agent is blocked on.
struct ConvInfo: Codable {
    var model: String? = nil
    var permissionMode: String? = nil
    var contextTokens: Int = 0
    var contextWindow: Int = 0
    var status: String? = nil          // terminal status, so the composer can offer Stop while working
    var shared: Int = 0                // terminals sharing this session (>1 ⇒ same chat by design)
    var branches: Int = 0              // branch points in the session tree (abandoned attempts)
    var session: String? = nil         // session id, so it's clear WHICH conversation this is
    var sides: [CodexSideChats.Entry]? = nil
    var queueThread: String? = nil      // exact Codex destination while a /side is open
    var shell: Bool = false            // no agent conversation — show the pane's scrollback instead
    var pendingTool: String? = nil     // tool the agent is running or waiting on approval for
    var pendingText: String? = nil
    var question: String? = nil        // the prompt line shown on screen
    var options: [ConvOption] = []     // choices parsed off the screen
    /// Whether anything comes before the first message — what the page asks for with `before=`.
    /// nil from an older FleetView, which has no paging.
    var more: Bool? = nil
    /// Where the next poll should start (`after=`): the first message here that can still change.
    var anchor: Double? = nil
    /// The page's anchor was not in the window: this is a fresh start, not more of what it has.
    var reset: Bool? = nil
}

struct ConvResult: Codable {
    var messages: [ConvMsg]
    var info: ConvInfo
}

/// What `GET /conversation` needs from app state, taken on the main actor (`AppState
/// .conversationSpec`). Everything after that — the transcript, the screen, the encoding — is done
/// off it by `respond`: an open web chat asks every 3 s, and parsing a long session's tail on the
/// main thread was 20–75 ms of a frozen board each time, 126–375 ms when the machine was busy.
struct ConversationSpec: Sendable {
    /// nil: no agent conversation — a plain shell, or one that has not started yet.
    var path: String?
    var cwd: String
    var ownPrompt: String
    var status: String?
    var shared: Int
    var tmuxPath: String?
    var tmuxSession: String
    var liveCodex: Bool = false
    var codexSubPool: Bool? = nil
    var sides: [CodexSideChats.Entry]? = nil
    var queueThread: String? = nil

    /// - Parameter whole: the entire transcript rather than its tail — what a "share the whole
    ///   conversation" needs. Not cached and not on the 3 s poll: it runs once per share.
    /// - Parameter before: the page of messages before this position instead of the tail (see
    ///   ConversationPages) — what the chat asks for when it is scrolled up to its oldest message.
    /// - Parameter prompts: only the conversation's prompts, every one (ConversationPages.prompts).
    /// - Parameter after: what the page already holds — the anchor it was last given
    ///   (`info.anchor`), in the session it names. The answer then starts there (see `since`).
    /// - Parameter slim: tool calls without their input and output (see `slimmed`).
    func respond(limit: Int, whole: Bool = false, before: Double? = nil, prompts: Bool = false,
                 after: (at: Double, session: String)? = nil, slim: Bool = false) -> Data {
        guard let path else {
            // A new Codex chat has no messages yet. Showing tmux history here
            // would mix the previous CLI's output with the full-screen TUI.
            let info = ConvInfo(status: status, shell: !liveCodex)
            return (try? Self.encoder.encode(ConvResult(messages: [], info: info)))
                ?? Data(#"{"messages":[],"info":{}}"#.utf8)
        }
        if prompts {
            let session = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let list = ConversationPages.prompts(path: path, ownPrompt: ownPrompt)
            struct Out: Codable { let prompts: [ConvPrompt]; let session: String }
            return (try? Self.encoder.encode(Out(prompts: list, session: session))) ?? Data(#"{"prompts":[]}"#.utf8)
        }
        if let before {
            var page = ConversationPages.page(path: path, before: before, limit: limit, cwd: cwd,
                                              ownPrompt: ownPrompt)
            page.info.session = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if slim { page.messages = Self.slimmed(page.messages) }
            return (try? Self.encoder.encode(page)) ?? Data(#"{"messages":[]}"#.utf8)
        }
        // One window per transcript however much of it is asked for: the page opens on 40 and polls
        // 150, and `parseCached` keys on the limit, so two limits were two parses evicting each other.
        var result = whole
            ? Conversation.parse(path: path, cwd: cwd, limit: .max, ownPrompt: ownPrompt, whole: true)
            : Conversation.parseCached(path: path, cwd: cwd, limit: max(limit, Self.window), ownPrompt: ownPrompt)
        result.info.contextWindow = Conversation.contextWindow(model: result.info.model,
                                                              used: result.info.contextTokens)
        result.info.status = status
        result.info.session = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        result.info.shared = shared
        if !whole {
            result.info.sides = sides
            result.info.queueThread = queueThread
            Self.since(after.flatMap { $0.session == result.info.session ? $0.at : nil },
                       resetting: after != nil, limit: limit, into: &result)
            if slim { result.messages = Self.slimmed(result.messages) }
        }
        // Read the choices off the live screen so a prompt can be answered with real buttons.
        // Gated on the picker's cursor rather than on status, because trust/menu prompts don't
        // always raise "needs you" — the cursor is what actually means "waiting on you".
        if queueThread == nil, let tmuxPath, let screen = RemoteServer.capturePane(tmuxPath, session: tmuxSession, lines: 40) {
            let parsed = Conversation.options(fromScreen: screen)
            result.info.options = parsed.options
            result.info.question = parsed.question
        }
        return (try? Self.encoder.encode(result)) ?? Data(#"{"messages":[]}"#.utf8)
    }

    /// Keys in a fixed order: the answer is tagged by its bytes (HTTPReply.etag) for the chat's long
    /// poll, and an encoder left to itself orders them differently from one call to the next — every
    /// answer looked new, and the wait never waited.
    /// A new one each time: answers are encoded on several queues at once.
    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    /// Tools whose input is what the card is for: a question waiting on you, a plan to approve, the
    /// todo list. Kept whole; everything else finished is sent as its one-line summary.
    static let keptWhole: Set<String> = ["AskUserQuestion", "ExitPlanMode", "TodoWrite"]

    /// Tool calls without their input and output. Those were most of a window — 126 of 220 KB in one
    /// measured 150 messages — for cards that open collapsed and are mostly never opened; on a phone
    /// at 11 KB/s that was the difference between seconds and half a minute for a first page. A call
    /// still running keeps its input (it is what you would be approving).
    static func slimmed(_ msgs: [ConvMsg]) -> [ConvMsg] {
        msgs.map { m in
            guard m.kind == "tool", !m.pending, !keptWhole.contains(m.tool ?? ""),
                  m.detail != nil || m.output != nil || m.edits != nil || m.patch != nil else { return m }
            var s = m
            if let e = m.edits { s.stat = editStat(e) } else if let p = m.patch { s.stat = patchStat(p) }
            s.detail = nil; s.output = nil; s.edits = nil; s.patch = nil
            s.lazy = true
            return s
        }
    }

    /// The page's own count (`diffHTML`): lines in neither's longest common subsequence, or every line
    /// when the two sides are too big to compare.
    static func editStat(_ edits: [ConvEdit]) -> [Int] {
        var add = 0, del = 0
        for e in edits {
            let a = e.old.isEmpty ? [] : e.old.components(separatedBy: "\n")
            let b = e.new.isEmpty ? [] : e.new.components(separatedBy: "\n")
            guard a.count * b.count <= 200_000 else { del += a.count; add += b.count; continue }
            var next = [Int](repeating: 0, count: b.count + 1)
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                var row = [Int](repeating: 0, count: b.count + 1)
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    row[j] = a[i] == b[j] ? next[j + 1] + 1 : max(next[j], row[j + 1])
                }
                next = row
            }
            let common = next.first ?? 0
            del += a.count - common
            add += b.count - common
        }
        return [add, del]
    }

    /// The page's count for a Codex patch (`patchHTML`).
    static func patchStat(_ patch: String) -> [Int] {
        var add = 0, del = 0
        for l in patch.components(separatedBy: "\n") where !(l.hasPrefix("***") || l.hasPrefix("@@")) {
            if l.hasPrefix("+") { add += 1 } else if l.hasPrefix("-") { del += 1 }
        }
        return [add, del]
    }

    /// What is parsed of a transcript's tail, whatever a request asks for (see `respond`).
    static let window = 150
    /// What a page gets when its list no longer lines up with the transcript (see `since`).
    static let restart = 40

    /// Cut the window down to what the page needs, and name the next anchor.
    ///
    /// Every 3 s poll used to carry the full window — 150 messages, ~300 KB for a busy session —
    /// whether or not a line had been written; on a phone at 11 KB/s that was 26 s a poll, cut off
    /// by the page's 12 s deadline every time, so a card the phone had no copy of never came up
    /// (2026-11-13). Now the answer says where the next one should start (`info.anchor`, see
    /// `Conversation.anchor`) and the page sends that back: from the anchor on is all that can
    /// have changed, since nothing before it does once written. The page merges by position
    /// (`convMerge` keeps what lies before the first message), so a short answer and a long one
    /// read the same way.
    ///
    /// An anchor not in the window — the window slid past it, a rewind or a branch switch took it
    /// off the path — means the page's list no longer lines up. It is answered `reset` with the
    /// latest `restart` messages, and the page starts over from them, older ones fetched on scroll;
    /// the whole window was 70–100 KB gzipped, close to what that 12 s allows on such a line.
    static func since(_ anchor: Double?, resetting: Bool, limit: Int, into result: inout ConvResult) {
        var msgs = result.messages
        if let anchor, let i = msgs.firstIndex(where: { $0.at.map { abs($0 - anchor) < 1e-6 } ?? false }) {
            msgs = Array(msgs[i...])
            if i > 0 { result.info.more = true }
        } else {
            let keep = resetting ? min(limit, restart) : limit
            if msgs.count > keep { msgs = Array(msgs.suffix(keep)); result.info.more = true }
            if resetting { result.info.reset = true }
        }
        result.messages = msgs
        result.info.anchor = Conversation.anchor(msgs)
    }
}

/// Reads an agent transcript (Claude Code `.jsonl` or Codex rollout `.jsonl`) and turns it into a
/// plain list of messages for the web "conversation" view. This is what makes remote reading work on
/// a phone: structured messages render with native scrolling instead of mirroring a full-screen TUI.
enum Conversation {
    /// Only the tail of the file is parsed — Codex rollouts reach tens of MB and we just want the
    /// recent conversation. 1.5 MB comfortably covers hundreds of messages.
    private static let tailBytes: UInt64 = 1_500_000
    /// How far the tail may grow to fill `limit` (see `parse`). Parsing is about 650 MB/s here, so
    /// this is ~20 ms, and only while the agent is writing — an unchanged file is a cache hit.
    private static let maxTailBytes: UInt64 = 12_000_000
    private static var windowNeeded: [String: UInt64] = [:]
    private static let windowLock = NSLock()

    /// - Parameter ownPrompt: this terminal's last submitted prompt (recorded per terminal by the
    ///   hooks). When several terminals resume the SAME session they all append to one file and each
    ///   grows its own branch, so this is what tells us which branch belongs to this terminal.
    /// Prompts typed WHILE the agent is working never reach the transcript — Claude folds them
    /// into the running turn and no `UserPromptSubmit` hook fires either, so the web chat simply
    /// lost them. `~/.claude/history.jsonl` is the only record left.
    ///
    /// It is a record of the *input box*, though, not of what was sent: recalling an old prompt with
    /// the up arrow appends it again with a fresh timestamp, and a half-typed line can be snapshotted
    /// before you finish it. Both have to be filtered out or they surface as things you never said.
    private struct QueuedPrompt { let text: String; let ms: Double }

    /// The history file logs everything the box was submitted with — including slash commands and
    /// the wrappers the CLI expands them into, none of which belong in a conversation.
    private static let queuedSkip = ["<local-command", "<command-name", "<command-message",
                                     "<command-args", "[Request interrupted"]

    private static func flatten(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Is `earlier` the same line as `later`, caught before it was finished? Prefix matching alone
    /// misses the usual case — a word fixed in the middle — so the shared head and tail are measured
    /// together: a draft keeps nearly all of itself inside the line that supersedes it.
    private static func isDraft(_ earlier: String, of later: String) -> Bool {
        let a = Array(earlier), b = Array(later)
        guard b.count > a.count, a.count >= 8 else { return false }
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head,
              a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        return Double(min(head + tail, a.count)) >= 0.8 * Double(a.count)
    }

    /// Every prompt in `~/.claude/history.jsonl`, parsed once per version of the file.
    ///
    /// This runs on the main actor for every `/conversation`, which each open web conversation polls
    /// every 3 s — and the file is megabytes of every prompt ever typed, so re-reading and
    /// re-parsing it per request was a fixed ~270 ms of main-thread work no matter how small the
    /// transcript being viewed. Keyed on size+mtime, so an append is picked up and nothing else is.
    private struct HistoryLine { let session: String; let text: String; let ms: Double }
    private static var historyCache: (size: Int, mtime: TimeInterval, lines: [HistoryLine])?
    private static let historyLock = NSLock()

    /// `sp-claude` keeps its own input history in sub-pool's home, beside the rest of its state (see
    /// AgentHome), so a prompt queued in an `sp-claude` session is only ever written there.
    private static var historyFiles: [URL] {
        var seen = Set<String>()
        return [AgentHome.claude, .subPoolClaude].map { $0.dir.appendingPathComponent("history.jsonl") }
            .filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }

    /// What tells that some history file changed: sizes summed, newest mtime.
    private static func historySignature() -> (size: Int, mtime: TimeInterval) {
        historyFiles.reduce(into: (0, 0)) { acc, url in
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            acc.0 += (attrs?[.size] as? Int) ?? 0
            acc.1 = max(acc.1, (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        }
    }

    private static func historyLines() -> [HistoryLine] {
        let (size, mtime) = historySignature()

        historyLock.lock()
        if let c = historyCache, c.size == size, c.mtime == mtime {
            historyLock.unlock()
            return c.lines
        }
        historyLock.unlock()

        let text = historyFiles.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        guard !text.isEmpty else { return [] }
        var out: [HistoryLine] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.first == "{", let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let session = obj["sessionId"] as? String,
                  let display = obj["display"] as? String, !display.isEmpty else { continue }
            let t = display.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, !t.hasPrefix("/"),
                  !queuedSkip.contains(where: { t.hasPrefix($0) }) else { continue }
            // JSON writes it as a number; some builds quote it. Accept both.
            let ms = (obj["timestamp"] as? NSNumber)?.doubleValue
                ?? Double(obj["timestamp"] as? String ?? "") ?? 0
            guard ms > 0 else { continue }
            out.append(HistoryLine(session: session, text: t, ms: ms))
        }
        historyLock.lock()
        historyCache = (size, mtime, out)
        historyLock.unlock()
        return out
    }

    private static func queuedPrompts(sessionId: String, after: Double) -> [QueuedPrompt] {
        // The whole file, not a tail: the earliest sighting of a prompt is what says whether a later
        // one is a recall, and that can predate any window.
        var all = historyLines()
            .filter { $0.session == sessionId }
            .map { QueuedPrompt(text: $0.text, ms: $0.ms) }
        all.sort { $0.ms < $1.ms }

        // Keep the first sighting of each text only — a second one is the up-arrow bringing an old
        // prompt back into the box, which is not something that was said again.
        var firstSeen = Set<String>()
        var fresh: [QueuedPrompt] = []
        for q in all where firstSeen.insert(flatten(q.text)).inserted { fresh.append(q) }

        // Drop a line a later one supersedes: that is a snapshot of typing in progress, not a prompt
        // of its own. (Bounded in time so an unrelated later message can't swallow one.)
        var out: [QueuedPrompt] = []
        for (i, q) in fresh.enumerated() {
            let k = flatten(q.text)
            let superseded = fresh[(i + 1)...].contains {
                $0.ms - q.ms < 600_000 && isDraft(k, of: flatten($0.text))
            }
            if !superseded, q.ms >= after { out.append(q) }
        }
        return out
    }

    /// Splice history-only prompts into the message list at the moment they were typed.
    private static func mergeQueued(_ msgs: [ConvMsg], sessionId: String?, everSaid: [String]) -> [ConvMsg] {
        guard let sessionId, !msgs.isEmpty else { return msgs }
        let stamps = msgs.compactMap { $0.ts.flatMap(isoMillis) }
        guard let first = stamps.first else { return msgs }

        // Every prompt in the FILE, not just the branch being rendered: a compaction leaves the
        // earlier branch out of `msgs`, and a prompt from it must not come back as a new one.
        let shown = msgs.filter { $0.role == "user" && $0.kind == "text" }.map { flatten($0.text) }
            + everSaid
        /// Is this prompt already on screen? Exact match for short ones; for anything long enough to
        /// be distinctive, a shared opening or a containment counts too — a pasted-in prompt reads
        /// as "[Pasted text #1 +40 lines]" here and as the full text there, and matching only
        /// exactly put it on screen a second time.
        func alreadyShown(_ k: String) -> Bool {
            if k.isEmpty { return true }
            if shown.contains(k) { return true }
            guard k.count >= 12 else { return false }
            let head = String(k.prefix(12))
            return shown.contains { $0.hasPrefix(head) || $0.contains(k) }
        }
        // A prompt the user queued and then re-sent lands in the history twice; keep the first.
        var taken = Set<String>()
        var queued: [QueuedPrompt] = []
        for q in queuedPrompts(sessionId: sessionId, after: first) {
            let key = flatten(q.text)
            if taken.contains(key) || alreadyShown(key) { continue }
            taken.insert(key)
            queued.append(q)
        }
        guard !queued.isEmpty else { return msgs }

        // Chronologically these belong in the middle of a turn, but reading them there is wrong:
        // the turn's own output carries on underneath them. They are shown at the end of the turn
        // they interrupted — right before the next thing you said, which is where the agent
        // actually picks them up.
        var out: [ConvMsg] = []
        var pending = queued.sorted { $0.ms < $1.ms }
        for m in msgs {
            let at = m.ts.flatMap(isoMillis) ?? .greatestFiniteMagnitude
            let boundary = m.role == "user" && m.kind == "text" && !m.sub
            while boundary, let q = pending.first, q.ms <= at {
                pending.removeFirst()
                // Half a byte before the line it is shown above: between that line and the one
                // before it, which is at least a byte and a newline earlier.
                var put = ConvMsg(role: "user", kind: "text", text: q.text, tool: nil, cat: nil,
                                  detail: nil, output: nil, ok: nil,
                                  ts: isoString(q.ms), sub: false, queued: true)
                put.at = m.at.map { $0.rounded(.down) - 0.5 }
                out.append(put)
            }
            out.append(m)
        }
        let end = msgs.last?.at.map { $0 + 0.5 }
        for q in pending {
            var put = ConvMsg(role: "user", kind: "text", text: q.text, tool: nil, cat: nil,
                              detail: nil, output: nil, ok: nil,
                              ts: isoString(q.ms), sub: false, queued: true)
            put.at = end
            out.append(put)
        }
        return out
    }

    /// The first message in `msgs` that a later parse can still change — where the next poll starts.
    /// A tool call with no result yet (its result, and any image in it, are still to come); a
    /// prompt put back from the input history in the last quarter of an hour (a later parse can still
    /// drop it as a draft of the next one, or as a repeat — see `queuedPrompts`, which looks ten
    /// minutes ahead); or else the last message, which the next line of the same reply extends.
    /// Everything before it is final.
    static func anchor(_ msgs: [ConvMsg], now: Date = Date()) -> Double? {
        let young = now.timeIntervalSince1970 * 1000 - 15 * 60 * 1000
        let moving = msgs.first { m in
            m.pending || (m.queued && (m.ts.flatMap(isoMillis) ?? .greatestFiniteMagnitude) > young)
        }
        // The earlier of the two: a prompt queued at the very end sits after the last message, which
        // can still grow.
        let last = (msgs.last(where: { !$0.queued }) ?? msgs.last)?.at
        guard let m = moving?.at else { return last }
        return last.map { min($0, m) } ?? m
    }

    private static let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    private static func isoMillis(_ s: String) -> Double? {
        guard let d = isoParser.date(from: s) ?? isoPlain.date(from: s) else { return nil }
        return d.timeIntervalSince1970 * 1000
    }
    private static func isoString(_ ms: Double) -> String {
        isoParser.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    /// The last parse of each transcript, handed back while nothing it was read from has changed.
    ///
    /// The web chat re-asks every 3 s, and every answer was a fresh parse of up to 1.5 MB of JSON
    /// even when the agent had not written a line in an hour. The key is everything `parse` reads:
    /// the transcript (an append moves its size and mtime, a rewrite its inode), the prompt history
    /// that queued prompts come from, and the arguments.
    private struct ParseKey: Equatable {
        let size: UInt64, mtime: Double, inode: UInt64
        let historySize: UInt64, historyMtime: Double
        let cwd: String, limit: Int, ownPrompt: String
    }
    private static var parsed: [String: (key: ParseKey, result: ConvResult, used: Date)] = [:]
    private static let parsedLock = NSLock()

    static func parseCached(path: String, cwd: String, limit: Int, ownPrompt: String) -> ConvResult {
        func stat(_ p: String) -> (size: UInt64, mtime: Double, inode: UInt64) {
            let a = try? FileManager.default.attributesOfItem(atPath: p)
            return ((a?[.size] as? NSNumber)?.uint64Value ?? 0,
                    (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                    (a?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        }
        let file = stat(path)
        let history = historySignature()
        let key = ParseKey(size: file.size, mtime: file.mtime, inode: file.inode,
                           historySize: UInt64(history.size), historyMtime: history.mtime,
                           cwd: cwd, limit: limit, ownPrompt: ownPrompt)
        parsedLock.lock()
        if let hit = parsed[path], hit.key == key {
            parsed[path]?.used = Date()
            parsedLock.unlock()
            return hit.result
        }
        parsedLock.unlock()

        let result = parse(path: path, cwd: cwd, limit: limit, ownPrompt: ownPrompt)
        parsedLock.lock()
        parsed[path] = (key, result, Date())
        // A handful of chats open at once is the most there is; past that, drop the stalest.
        if parsed.count > 8, let stale = parsed.min(by: { $0.value.used < $1.value.used })?.key {
            parsed[stale] = nil
        }
        parsedLock.unlock()
        return result
    }

    /// The tail of a transcript as chat: the last `limit` messages, read from the last `tailBytes`
    /// of the file — more when that came out short, because the window is bytes and a message is
    /// not. A Claude line carrying a screenshot or a long tool result runs to tens of kilobytes: in
    /// a 151 MB session the 1.5 MB tail held about fifty lines, and the web chat opened on a dozen
    /// messages with nothing above them. `info.more` says whether anything comes before the first
    /// message; the page asks for it with `before=` (ConversationPages).
    static func parse(path: String, cwd: String = "", limit: Int = 120,
                      ownPrompt: String = "", whole: Bool = false) -> ConvResult {
        // Start from the window this file needed last time: it is polled every 3 s, and growing
        // from 1.5 MB on every poll parsed the same tail three times over.
        windowLock.lock()
        var bytes = whole ? UInt64.max : max(tailBytes, windowNeeded[path] ?? 0)
        windowLock.unlock()
        while true {
            guard let window = readTail(path, bytes: bytes) else {
                return ConvResult(messages: [], info: ConvInfo())
            }
            var result = build(window.lines, path: path, cwd: cwd, ownPrompt: ownPrompt, live: true)
            if window.start > 0, result.messages.count < limit, bytes < maxTailBytes {
                bytes = min(maxTailBytes, bytes * 3)
                continue
            }
            if !whole {
                windowLock.lock()
                windowNeeded[path] = bytes
                if windowNeeded.count > 64 { windowNeeded.removeAll() }
                windowLock.unlock()
            }
            let cut = result.messages.count > limit
            if cut { result.messages = Array(result.messages.suffix(limit)) }
            result.info.more = window.start > 0 || cut || ConversationPages.hasBase(path)
            return result
        }
    }

    /// One transcript line: where it starts (its byte offset; negative inside a Codex history_base,
    /// see ConversationPages) and what it says.
    struct Line {
        let at: Int
        let obj: [String: Any]
    }

    /// Lines → chat. `live` is the tail being polled: tool calls without a result are running, and
    /// prompts typed mid-turn are put back from the input history. An older page is neither — its
    /// unanswered calls were interrupted long ago, and the history's timestamps cannot be placed in
    /// a slice of the conversation. `lookahead` lines are read only for the results of calls made
    /// before them, so a call just before a page's end does not show as never answered.
    static func build(_ lines: [Line], path: String, cwd: String, ownPrompt: String, live: Bool,
                      lookahead: [Line] = []) -> ConvResult {
        var info = ConvInfo()
        var msgs: [ConvMsg] = []
        var toolIndex: [String: Int] = [:]      // tool_use / call id → index in msgs

        // A Claude session is a TREE, not a list: rewinding or editing a prompt starts a new branch
        // and the old one stays in the file. Rendering the file linearly interleaves abandoned
        // attempts with the real conversation, so follow only the active branch.
        let active = ConversationPages.activePath(lines.map { TranscriptLink($0.obj, at: $0.at) },
                                                  ownPrompt: ownPrompt, branches: &info.branches)

        for line in lines {
            let obj = line.obj
            let first = msgs.count, lastText = msgs.last?.text.count
            if obj["payload"] != nil || (obj["type"] as? String) == "compacted" {
                parseCodex(obj, into: &msgs, toolIndex: &toolIndex)
            } else {
                if let active, !ConversationPages.onPath(obj, active) {
                    // Off the branch, but it may answer a call on it: a parallel batch's results are
                    // each hung off their own call, beside the next one (TranscriptLink.resultOnly).
                    // `toolIndex` holds only calls on the branch, so an abandoned branch's results
                    // attach to nothing.
                    applyResult(obj, to: &msgs, toolIndex: toolIndex)
                    continue
                }
                parseClaude(obj, into: &msgs, toolIndex: &toolIndex, cwd: cwd)
                collectInfo(obj, into: &info)
            }
            attachImages(obj, at: line.at, to: &msgs, first: first, merged: msgs.count == first
                         && msgs.last?.text.count != lastText, toolIndex: toolIndex)
            // Every message a line produced gets the line's position, and a fraction for the second
            // and later one — a reply's text, thinking and tool calls can share one line.
            for i in first..<msgs.count { msgs[i].at = Double(line.at) + Double(i - first) / 1024 }
        }
        for line in lookahead { applyResult(line.obj, to: &msgs, toolIndex: toolIndex) }
        guard live else { return ConvResult(messages: msgs, info: info) }

        // A tool call that never got a result is either still running or waiting for approval —
        // that's what drives the live spinner and the "needs you" card.
        for i in msgs.indices where msgs[i].kind == "tool" && msgs[i].ok == nil && msgs[i].output == nil {
            msgs[i].pending = true
        }
        if let last = msgs.last(where: { $0.pending }) {
            info.pendingTool = last.tool
            info.pendingText = last.text
        }
        // Put back the prompts that were typed while the agent was working (see mergeQueued).
        let sessionId = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        // Prompts from every branch in the file, so a compacted-away one is still recognised.
        let everSaid: [String] = lines.compactMap { line in
            let obj = line.obj
            if let q = queuedCommand(obj) { return flatten(q.text) }
            guard (obj["type"] as? String) == "user",
                  let m = obj["message"] as? [String: Any] else { return nil }
            if let str = m["content"] as? String { return flatten(str) }
            guard let blocks = m["content"] as? [[String: Any]] else { return nil }
            let t = blocks.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
                          .joined(separator: " ")
            return t.isEmpty ? nil : flatten(t)
        }
        return ConvResult(messages: mergeQueued(msgs, sessionId: sessionId, everSaid: everSaid), info: info)
    }

    /// A line's images, depth first: its own image blocks, and those inside its tool results.
    /// `data` is the base64 — cut short in a line parsed for the chat (see `shrunk`), whole in one
    /// parsed for `/conversation/image`, which is why the chat only takes their places from here.
    static func imageBlocks(_ obj: [String: Any]) -> [(tool: String?, mime: String?, data: String?)] {
        var out: [(tool: String?, mime: String?, data: String?)] = []
        func scan(_ blocks: [[String: Any]], tool: String?) {
            for b in blocks {
                switch b["type"] as? String {
                case "image":                         // Claude: {source: {media_type, data}}
                    let src = b["source"] as? [String: Any]
                    out.append((tool, src?["media_type"] as? String, src?["data"] as? String))
                case "input_image":                   // Codex: {image_url: "data:<mime>;base64,<data>"}
                    let url = (b["image_url"] as? String) ?? ""
                    guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { continue }
                    let head = url[url.index(url.startIndex, offsetBy: 5)..<comma]
                    out.append((tool, head.split(separator: ";").first.map(String.init),
                                String(url[url.index(after: comma)...])))
                case "tool_result":
                    if let inner = b["content"] as? [[String: Any]] { scan(inner, tool: b["tool_use_id"] as? String) }
                default:
                    continue
                }
            }
        }
        if let m = obj["message"] as? [String: Any], let c = m["content"] as? [[String: Any]] {
            scan(c, tool: nil)
        } else if let p = obj["payload"] as? [String: Any], (p["type"] as? String) == "message",
                  let c = p["content"] as? [[String: Any]] {
            scan(c, tool: nil)
        }
        return out
    }

    /// A line's images onto the messages they belong to: one in a tool result onto that tool's call,
    /// the rest onto the message the line made — or the one it added its text to, or, for a line of
    /// images and no words, a message of their own.
    private static func attachImages(_ obj: [String: Any], at: Int, to msgs: inout [ConvMsg], first: Int,
                                     merged: Bool, toolIndex: [String: Int]) {
        let blocks = imageBlocks(obj)
        guard !blocks.isEmpty else { return }
        var own: [ConvImage] = []
        for (n, b) in blocks.enumerated() {
            let ref = ConvImage(at: Double(at), n: n, mime: b.mime)
            if let t = b.tool, let i = toolIndex[t] { msgs[i].images = (msgs[i].images ?? []) + [ref] }
            else if b.tool == nil { own.append(ref) }
        }
        guard !own.isEmpty else { return }
        if first < msgs.count {
            msgs[first].images = (msgs[first].images ?? []) + own
        } else if merged, let i = msgs.indices.last {
            msgs[i].images = (msgs[i].images ?? []) + own
        } else {
            let role = ((obj["message"] as? [String: Any])?["role"] as? String)
                ?? ((obj["payload"] as? [String: Any])?["role"] as? String) ?? "user"
            var m = ConvMsg(role: role == "assistant" ? "assistant" : "user", kind: "text", text: "",
                            tool: nil, cat: nil, detail: nil, output: nil, ok: nil,
                            ts: obj["timestamp"] as? String, sub: (obj["isSidechain"] as? Bool) ?? false)
            m.images = own
            msgs.append(m)
        }
    }

    /// Only the tool results in a line, put on the calls they answer (see `build`'s lookahead).
    private static func applyResult(_ obj: [String: Any], to msgs: inout [ConvMsg], toolIndex: [String: Int]) {
        if let p = obj["payload"] as? [String: Any] {
            let t = p["type"] as? String
            guard t == "function_call_output" || t == "custom_tool_call_output",
                  let id = (p["call_id"] as? String) ?? (p["id"] as? String), let i = toolIndex[id] else { return }
            msgs[i].output = clip(flatten(p["output"] ?? p["result"]), 1200)
            msgs[i].ok = true
            return
        }
        guard (obj["type"] as? String) == "user", let m = obj["message"] as? [String: Any],
              let blocks = m["content"] as? [[String: Any]] else { return }
        for b in blocks where (b["type"] as? String) == "tool_result" {
            guard let id = b["tool_use_id"] as? String, let i = toolIndex[id] else { continue }
            msgs[i].output = clip(flatten(b["content"]), 1200)
            msgs[i].ok = !((b["is_error"] as? Bool) ?? false)
        }
    }

    /// Whitespace-collapsed comparison: the stored prompt has newlines flattened to spaces.
    static func normalized(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Either side may be truncated, so a long common prefix counts as a match.
    static func matches(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let n = min(a.count, b.count)
        guard n >= 12 else { return false }
        return a.prefix(n) == b.prefix(n)
    }

    /// Session facts that live in their own transcript records (Claude): the model in use, the
    /// current permission mode, and how much of the context window the last turn occupied.
    private static func collectInfo(_ obj: [String: Any], into info: inout ConvInfo) {
        switch obj["type"] as? String {
        case "permission-mode":
            if let m = obj["permissionMode"] as? String { info.permissionMode = m }
        case "assistant":
            guard let msg = obj["message"] as? [String: Any] else { return }
            if let m = msg["model"] as? String { info.model = m }
            if let u = msg["usage"] as? [String: Any] {
                let used = ((u["input_tokens"] as? Int) ?? 0)
                    + ((u["cache_read_input_tokens"] as? Int) ?? 0)
                    + ((u["cache_creation_input_tokens"] as? Int) ?? 0)
                if used > 0 { info.contextTokens = used }   // last turn wins — that's "how full it is now"
            }
        default:
            return
        }
    }

    /// Context window for the model in use. The transcript never states it, so: assume the standard
    /// 200k, and if a turn has already exceeded that the session must be a long-context variant.
    static func contextWindow(model: String?, used: Int) -> Int {
        let m = (model ?? "").lowercased()
        if m.contains("1m") || used > 200_000 { return 1_000_000 }
        return 200_000
    }

    /// Parse the numbered choices an agent prints when it needs a decision (Claude and Codex both
    /// use "1. Yes" style lists), so the web can render one button per option.
    /// A run of consecutive "N. label" lines, and whether the picker's cursor sits on one of them.
    private struct OptionRun { var hasCursor = false; var opts: [ConvOption] = []; var question: String? }

    static func options(fromScreen screen: String) -> (question: String?, options: [ConvOption]) {
        var runs: [OptionRun] = []
        var cur = OptionRun()
        var lastQuestion: String?

        for raw in screen.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }                       // blanks don't break a picker block
            // The cursor must be on THIS line for it to count — Claude's composer prompt is also
            // "❯", just with nothing after it, so "cursor anywhere on screen" matches every frame.
            let cursor = line.hasPrefix("❯") || line.hasPrefix("›")
            let body = line.drop(while: { "❯›".contains($0) || $0 == " " })

            if let sep = body.firstIndex(where: { $0 == "." || $0 == ")" }) {
                let num = String(body[body.startIndex..<sep])
                let label = String(body[body.index(after: sep)...]).trimmingCharacters(in: .whitespaces)
                if !num.isEmpty, num.count <= 2, num.allSatisfy({ $0.isNumber }),
                   !label.isEmpty, label.count < 120 {
                    if cur.opts.isEmpty { cur.question = lastQuestion }
                    if !cur.opts.contains(where: { $0.n == num }) {
                        cur.opts.append(ConvOption(n: num, label: clip(label, 90)))
                    }
                    if cursor { cur.hasCursor = true }
                    continue
                }
            }
            if !cur.opts.isEmpty { runs.append(cur); cur = OptionRun() }   // any other line ends the run
            if line.hasSuffix("?") && line.count > 8 { lastQuestion = line }
        }
        if !cur.opts.isEmpty { runs.append(cur) }

        // The live picker is the LAST block that has a highlighted choice. A numbered list the agent
        // merely printed has no cursor on it, so it can never be mistaken for a prompt.
        guard let picker = runs.last(where: { $0.hasCursor && $0.opts.count >= 2 }) else { return (nil, []) }
        return (picker.question, picker.opts)
    }

    // MARK: - Claude Code

    private static func parseClaude(_ obj: [String: Any], into msgs: inout [ConvMsg],
                                    toolIndex: inout [String: Int], cwd: String = "") {
        let type = obj["type"] as? String
        if type == "attachment" {
            if let queued = queuedCommand(obj) { append(&msgs, queued) }
            return
        }
        if type == "system", (obj["subtype"] as? String) == "compact_boundary" {
            // A divider rather than nothing: the chat runs on through a compaction (see
            // ConversationPages.activePath), and what is above it is what the agent no longer sees.
            let meta = obj["compactMetadata"] as? [String: Any]
            var m = ConvMsg(role: "system", kind: "compact", text: "", tool: nil, cat: nil, detail: nil,
                            output: nil, ok: nil, ts: obj["timestamp"] as? String, sub: false)
            m.trigger = meta?["trigger"] as? String
            m.tokens = (meta?["preTokens"] as? NSNumber)?.intValue
            msgs.append(m)
            return
        }
        guard type == "user" || type == "assistant" else { return }
        guard let message = obj["message"] as? [String: Any] else { return }
        if (obj["isCompactSummary"] as? Bool) == true {
            // The summary the compacted session starts from. It is written as a prompt, and shown as
            // one it was a screen of "This session is being continued…" under your name; it belongs
            // to the divider above it, folded.
            let text = clip(trim(flatten(message["content"])), 6000)
            if let i = msgs.indices.last, msgs[i].kind == "compact", msgs[i].text.isEmpty {
                msgs[i].text = text
            } else {
                msgs.append(ConvMsg(role: "system", kind: "compact", text: text, tool: nil, cat: nil,
                                    detail: nil, output: nil, ok: nil, ts: obj["timestamp"] as? String,
                                    sub: false))
            }
            return
        }
        let role = (message["role"] as? String) ?? type ?? "user"
        let ts = obj["timestamp"] as? String
        let sub = (obj["isSidechain"] as? Bool) ?? false

        if let s = message["content"] as? String {
            append(&msgs, ConvMsg(role: role, kind: "text", text: trim(s), tool: nil, cat: nil,
                                  detail: nil, output: nil, ok: nil, ts: ts, sub: sub))
            return
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return }
        for b in blocks {
            switch b["type"] as? String {
            case "text":
                if let t = b["text"] as? String, !trim(t).isEmpty {
                    append(&msgs, ConvMsg(role: role, kind: "text", text: trim(t), tool: nil, cat: nil,
                                          detail: nil, output: nil, ok: nil, ts: ts, sub: sub))
                }
            case "thinking":
                if let t = b["thinking"] as? String, !trim(t).isEmpty {
                    append(&msgs, ConvMsg(role: "assistant", kind: "thinking", text: trim(t), tool: nil,
                                          cat: nil, detail: nil, output: nil, ok: nil, ts: ts, sub: sub))
                }
            case "tool_use":
                let name = (b["name"] as? String) ?? "tool"
                let input = (b["input"] as? [String: Any]) ?? [:]
                let edits = editPairs(tool: name, input: input)
                var m = ConvMsg(role: "tool", kind: "tool",
                                text: rel(summary(tool: name, input: input), cwd),
                                tool: name, cat: category(name),
                                detail: edits == nil ? detail(input, tool: name) : nil,   // a diff beats raw JSON
                                output: nil, ok: nil, ts: ts, sub: sub,
                                file: rel(input["file_path"] as? String ?? "", cwd), edits: edits)
                m.text = m.text.isEmpty ? name : m.text
                msgs.append(m)
                if let id = b["id"] as? String { toolIndex[id] = msgs.count - 1 }
            case "tool_result":
                guard let id = b["tool_use_id"] as? String, let i = toolIndex[id] else { continue }
                msgs[i].output = clip(flatten(b["content"]), 1200)
                msgs[i].ok = !((b["is_error"] as? Bool) ?? false)
            default:
                continue
            }
        }
    }

    /// A prompt you typed while the agent was mid-turn.
    ///
    /// Claude does not write those as user messages. It records a `queued_command` attachment at
    /// the point in the chain where the agent picked the prompt up, which is where it belongs on
    /// screen: above the reply it got. Read only from history.jsonl, a prompt had no position, and
    /// one sent in the last turn was appended at the very end, under its own answer. Background
    /// task notifications arrive the same way with `commandMode: "task-notification"`; they are not
    /// something you said and are left out.
    private static func queuedCommand(_ obj: [String: Any]) -> ConvMsg? {
        guard let a = obj["attachment"] as? [String: Any],
              (a["type"] as? String) == "queued_command",
              (a["commandMode"] as? String) == "prompt" else { return nil }
        let text: String
        if let s = a["prompt"] as? String {
            text = s
        } else if let blocks = a["prompt"] as? [[String: Any]] {
            text = blocks.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
        } else {
            return nil
        }
        guard !trim(text).isEmpty else { return nil }
        return ConvMsg(role: "user", kind: "text", text: trim(text), tool: nil, cat: nil,
                       detail: nil, output: nil, ok: nil,
                       ts: (obj["timestamp"] as? String) ?? (a["timestamp"] as? String),
                       sub: (obj["isSidechain"] as? Bool) ?? false, queued: true)
    }

    // MARK: - Codex

    private static func parseCodex(_ obj: [String: Any], into msgs: inout [ConvMsg],
                                   toolIndex: inout [String: Int]) {
        guard let p = obj["payload"] as? [String: Any] else { return }
        let ts = obj["timestamp"] as? String
        let outer = obj["type"] as? String
        if outer == "compacted" {
            // Codex compacts in place: this line, then the turn carries on in the same rollout.
            msgs.append(ConvMsg(role: "system", kind: "compact",
                                text: clip(trim((p["message"] as? String) ?? ""), 6000), tool: nil,
                                cat: nil, detail: nil, output: nil, ok: nil, ts: ts, sub: false))
            return
        }
        switch p["type"] as? String {
        // Messages come from `response_item`, not from the `event_msg` stream that used to carry a
        // copy of each one. Codex 0.147 stopped emitting that stream, so reading it meant a newer
        // session rendered empty — no prompts, no replies, only tool calls. Across the rollouts
        // here: 1,983 carry both (identical text, same count), 106 carry only `response_item`, and
        // exactly 1 carries only `event_msg`. Reading both would double every message in the 1,983,
        // since `append` merges adjacent same-role text rather than de-duplicating it — so this
        // reads the one stream that covers all but that single file.
        //
        // Matches what `SearchIndex` and `CodexTree` already do, which is why search could find
        // messages the conversation view could not show.
        case "message":
            guard outer == "response_item" else { return }
            let role = (p["role"] as? String) ?? ""
            // "developer" is the system prompt — it is not part of the conversation.
            guard role == "assistant" || role == "user" else { return }
            let t = trim(flatten(p["content"]))
            guard !t.isEmpty else { return }
            // Codex injects these into the same stream; they never appeared before because the
            // `event_msg` copy did not include them.
            guard !t.hasPrefix("<environment_context>") else { return }
            if role == "user", CodexRollout.isSideBoundary(t) { return }
            append(&msgs, ConvMsg(role: role, kind: "text", text: t, tool: nil, cat: nil,
                                  detail: nil, output: nil, ok: nil, ts: ts, sub: false))
        case "agent_reasoning":
            if let t = (p["text"] as? String) ?? (p["reasoning"] as? String), !trim(t).isEmpty {
                append(&msgs, ConvMsg(role: "assistant", kind: "thinking", text: trim(t), tool: nil,
                                      cat: nil, detail: nil, output: nil, ok: nil, ts: ts, sub: false))
            }
        case "function_call", "custom_tool_call":
            let name = (p["name"] as? String) ?? "tool"
            let args = p["arguments"] ?? p["input"]
            var input: [String: Any] = [:]
            if let s = args as? String, let d = s.data(using: .utf8),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { input = o }
            else if let o = args as? [String: Any] { input = o }
            // apply_patch carries a ready-made patch as a plain string — keep it for diff rendering.
            let raw = args as? String
            let isPatch = name == "apply_patch" && (raw?.contains("*** ") == true || raw?.contains("@@") == true)
            let sum = summary(tool: name, input: input)
            let m = ConvMsg(role: "tool", kind: "tool",
                            text: isPatch ? patchTitle(raw ?? "") : (sum.isEmpty ? name : sum), tool: name,
                            cat: category(name),
                            detail: (isPatch || !input.isEmpty) ? (input.isEmpty ? nil : detail(input))
                                                                : clip(flatten(args), 600),
                            output: nil, ok: nil, ts: ts, sub: false,
                            patch: isPatch ? clip(raw ?? "", 8000) : nil)
            msgs.append(m)
            if let id = (p["call_id"] as? String) ?? (p["id"] as? String) { toolIndex[id] = msgs.count - 1 }
        case "function_call_output", "custom_tool_call_output":
            guard let id = (p["call_id"] as? String) ?? (p["id"] as? String), let i = toolIndex[id] else { return }
            msgs[i].output = clip(flatten(p["output"] ?? p["result"]), 1200)
            msgs[i].ok = true
        default:
            return
        }
    }

    // MARK: - Helpers

    /// Read only the last `bytes` of the file, dropping a partial first line, and parse it line by
    /// line with each line's offset in the file — what a message's `at` is made of.
    ///
    /// The partial line is dropped as BYTES, before decoding. Decoding first and trimming after
    /// looks equivalent and is not: the window starts at an arbitrary offset, so in a transcript
    /// with any CJK in it that offset lands mid-character about two times in three, and decoding
    /// the whole window then fails — not partially, entirely. `String(data:encoding:)` returns nil
    /// for one bad byte anywhere, so the conversation came back empty and the web chat said there
    /// was none, for a 15 MB transcript that was perfectly readable. It also moved as the file grew,
    /// which is what made it look intermittent. Lines are now parsed one by one from the bytes, so
    /// there is no whole-window decode left to fail; a line that is not JSON (the one being written,
    /// usually) is skipped on its own.
    private static func readTail(_ path: String, bytes: UInt64) -> (start: UInt64, lines: [Line])? {
        guard let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return nil }
        let start = size > bytes ? size - bytes : 0
        try? h.seek(toOffset: start)
        guard var data = try? h.readToEnd() else { return nil }
        var base = Int(start)
        if start > 0, let nl = data.firstIndex(of: 0x0A) {
            base += nl + 1 - data.startIndex
            data = data.subdata(in: data.index(after: nl)..<data.endIndex)
        }
        var lines: [Line] = []
        var from = data.startIndex
        while from < data.endIndex {
            let nl = data[from...].firstIndex(of: 0x0A) ?? data.endIndex
            if nl > from {
                autoreleasepool {
                    if let obj = (try? JSONSerialization.jsonObject(with: shrunk(data.subdata(in: from..<nl)))) as? [String: Any] {
                        lines.append(Line(at: base + (from - data.startIndex), obj: obj))
                    }
                }
            }
            from = nl + 1
        }
        return (start, lines)
    }

    /// A transcript line with every string longer than `over` bytes cut to its first `keep`, still
    /// valid JSON — so a line can be parsed without materialising what it carries.
    ///
    /// Lines run to megabytes: a screenshot as base64, a tool's entire output, a whole file written.
    /// The chat shows 1,200 characters of a tool's output and none of an image, but JSONSerialization
    /// has to build every string in full before any of it can be dropped, and a page of a rollout
    /// whose lines reach 11 MB took the process from 78 MB to over 1 GB. A reply is never cut: no
    /// reply comes near `over`. The cut lands on a character boundary — never inside an escape, a
    /// surrogate pair or a UTF-8 sequence — and ends in "…".
    static func shrunk(_ line: Data, over: Int = 256 << 10, keep: Int = 64 << 10) -> Data {
        guard line.count > over else { return line }
        return line.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var out = Data(capacity: min(n, 8 << 20))
            var copied = 0                      // everything before this is already in `out`
            var i = 0
            while i < n {
                guard b[i] == 0x22 else { i += 1; continue }     // a string opens
                let s = i + 1
                var j = s
                while j < n, b[j] != 0x22 { j += b[j] == 0x5C ? 2 : 1 }
                if j - s > over {
                    // Step whole characters up to `keep`: an escape (a \u high surrogate with its
                    // pair), or one UTF-8 sequence.
                    var k = s
                    while k < s + keep {
                        let c = b[k]
                        if c == 0x5C {
                            if k + 1 < n, b[k + 1] == 0x75 {        // \uXXXX
                                // \uD800–\uDBFF opens a surrogate pair: take both halves.
                                let d = k + 3 < n ? b[k + 3] | 0x20 : 0
                                let high = k + 3 < n && (b[k + 2] | 0x20) == 0x64
                                    && (d == 0x38 || d == 0x39 || d == 0x61 || d == 0x62)
                                k += high ? 12 : 6
                            } else { k += 2 }
                        } else if c >= 0xF0 { k += 4 } else if c >= 0xE0 { k += 3 } else if c >= 0xC0 { k += 2 } else { k += 1 }
                    }
                    k = min(k, j)
                    out.append(b.baseAddress! + copied, count: k - copied)
                    out.append(contentsOf: [0xE2, 0x80, 0xA6, 0x22])    // "…" and the closing quote
                    copied = min(n, j + 1)
                }
                i = j + 1
            }
            if copied < n { out.append(b.baseAddress! + copied, count: n - copied) }
            return out
        }
    }

    /// Merge consecutive same-role text so a streamed reply reads as one message.
    private static func append(_ msgs: inout [ConvMsg], _ m: ConvMsg) {
        if let last = msgs.last, last.role == m.role, last.kind == m.kind, m.kind != "tool",
           last.sub == m.sub, m.text.count < 4000 {
            msgs[msgs.count - 1].text += "\n" + m.text
            return
        }
        var m = m
        // The agent's reply is what the chat is for, so it is never clipped: a 7,100-character
        // final answer showed its first 6,000 and an ellipsis, and the rest was nowhere on the
        // page. The poll's payload stays bounded anyway — it reads only the last `tailBytes`.
        // Prompts and thinking keep the cap; there it is mostly task notifications carrying a
        // subagent's whole report.
        if !(m.role == "assistant" && m.kind == "text") { m.text = clip(m.text, 6000) }
        msgs.append(m)
    }

    /// Title for a Codex patch: the file it updates (its header line), so the card isn't just
    /// "apply_patch".
    private static func patchTitle(_ patch: String) -> String {
        for line in patch.split(separator: "\n") where line.hasPrefix("*** ") {
            if let colon = line.firstIndex(of: ":") {
                return clip(trim(String(line[line.index(after: colon)...])), 200)
            }
        }
        return "apply_patch"
    }

    /// Before/after pairs for the edit tools, so the web view can show a real diff instead of a JSON
    /// dump: Edit (one pair), MultiEdit (one per edit), Write (all-new content).
    private static func editPairs(tool: String, input: [String: Any]) -> [ConvEdit]? {
        switch tool {
        case "Edit":
            guard let o = input["old_string"] as? String, let n = input["new_string"] as? String else { return nil }
            return [ConvEdit(old: clip(o, 6000), new: clip(n, 6000))]
        case "MultiEdit":
            guard let arr = input["edits"] as? [[String: Any]] else { return nil }
            let pairs = arr.compactMap { e -> ConvEdit? in
                guard let o = e["old_string"] as? String, let n = e["new_string"] as? String else { return nil }
                return ConvEdit(old: clip(o, 4000), new: clip(n, 4000))
            }
            return pairs.isEmpty ? nil : pairs
        case "Write":
            guard let c = input["content"] as? String else { return nil }
            return [ConvEdit(old: "", new: clip(c, 6000))]
        default:
            return nil
        }
    }

    /// Tool families (mirrors the grouping Happy uses) — drives the icon in the web view.
    private static func category(_ name: String) -> String {
        switch name {
        case "Bash", "CodexBash", "GeminiBash", "shell", "execute", "local_shell", "exec_command":
            return "terminal"
        case "Edit", "MultiEdit", "Write", "NotebookEdit", "CodexPatch", "apply_patch", "write_file":
            return "edit"
        case "Read", "NotebookRead", "LS", "read", "read_file", "view_image": return "read"
        case "Grep", "Glob", "search", "WebSearch", "file_search": return "search"
        case "WebFetch", "fetch", "web_search": return "web"
        case "Task", "Agent", "spawn_agent", "wait_agent", "list_agents", "send_agent_message":
            return "task"
        default: return "other"
        }
    }

    /// A one-line "what this call does" label, e.g. the command for Bash/exec_command or the file
    /// for Read. Key names differ between Claude and Codex, so several are tried in priority order.
    private static func summary(tool: String, input: [String: Any]) -> String {
        // The agent's own one-line `description` reads better than a wrapped shell command on a
        // phone (the full command is still there when you expand the card).
        if let d = input["description"] as? String, !d.isEmpty { return clip(trim(d), 200) }
        for key in ["command", "cmd", "file_path", "path", "pattern", "url",
                    "task_name", "prompt", "query", "path_prefix"] {
            if let v = input[key] as? String, !v.isEmpty { return clip(trim(v), 200) }
        }
        return ""
    }

    /// Show paths relative to the project so a narrow card isn't all home-directory prefix.
    private static func rel(_ path: String, _ cwd: String) -> String {
        guard !path.isEmpty else { return "" }
        if !cwd.isEmpty, path.hasPrefix(cwd + "/") { return String(path.dropFirst(cwd.count + 1)) }
        let home = FV.home.path
        if path.hasPrefix(home + "/") { return "~/" + path.dropFirst(home.count + 1) }
        return path
    }

    /// Raw input JSON. Kept generous for the tools whose payload IS the content (a todo list, a
    /// plan, a question) — the web renders those specially and needs the whole thing.
    private static func detail(_ input: [String: Any], tool: String = "") -> String? {
        guard !input.isEmpty,
              let d = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return nil }
        let rich = ["TodoWrite", "ExitPlanMode", "AskUserQuestion", "Task"].contains(tool)
        return clip(s, rich ? 8000 : 800)
    }

    /// Tool results arrive as a string, or as blocks like [{type:"text", text:"…"}].
    private static func flatten(_ any: Any?) -> String {
        if let s = any as? String { return s }
        if let blocks = any as? [[String: Any]] {
            return blocks.compactMap { $0["text"] as? String ?? $0["content"] as? String }
                .joined(separator: "\n")
        }
        if let o = any, let d = try? JSONSerialization.data(withJSONObject: o),
           let s = String(data: d, encoding: .utf8) { return s }
        return ""
    }

    static func trim(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clip(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(n)) + "…"
    }
}
