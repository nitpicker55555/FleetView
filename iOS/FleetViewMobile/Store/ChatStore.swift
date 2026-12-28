import FleetViewClient
import Foundation
import Observation
import UIKit

/// One card's conversation as the phone sees it: the messages with their transcript positions, the
/// session facts around them (`info`), and the composer's actions (send with the `wait=1` outcome,
/// stop, options, rewind, attachments).
///
/// The wire protocol is the web page's (WebDashboardPage.swift is the reference): the first fetch
/// is a short page (`limit=40`), then the poll sends `after=<anchor>` + the ETag and waits (`wait=`)
/// for what changed; `before=` pages older messages in on scroll-up; tool calls come `slim=1` and a
/// tap fetches that one message whole (`limit=1&before=at+0.0005`); `state`/`conv` doorbell events
/// from `StreamStore` make the poll answer at once instead of at its 25 s timeout.
///
/// Positions (`at`, the byte offset of the transcript line) only grow, so a message that slides out
/// of the polled window is kept as it was (except `pending`, which nothing old still is), and the
/// ones before the oldest come back with `before=` — no overlap, no gap.
@MainActor @Observable
final class ChatStore {
    /// One send on its way: shown under the transcript with how far it has got, retried with the
    /// same `nonce` so a lost answer cannot make the Mac type it twice.
    struct Outgoing: Identifiable, Equatable {
        enum State: Equatable { case sending, retry, sent, stuck, failed }
        let id = UUID().uuidString
        let text: String
        let nonce: String
        /// The position of the newest message when this was sent — a real message of the same words
        /// after it means this one landed.
        let after: Double?
        var state: State = .sending
        var tries = 0
    }

    let board: BoardStore
    let termId: String
    private let uuid: UUID?

    private(set) var messages: [ConvMsg] = []
    private(set) var info: ConvInfo?
    /// `before=` is worth asking again — there is more above the oldest message on screen.
    private(set) var more = false
    private(set) var loadingOlder = false
    private(set) var loadError: String?
    private(set) var prompts: [ConvPrompt]?
    /// Tool calls expanded by a tap; their full bodies are kept by position.
    private(set) var expanded: Set<Double> = []
    private var bodies: [Double: ConvMsg] = [:]
    private var expanding: Set<Double> = []
    private var imageCache: [String: UIImage] = [:]
    private(set) var outgoing: [Outgoing] = []
    /// The composer's text, kept here so a failed send or a rewind can put words back.
    var draft = ""
    /// A prompt an Escape cut off, offered back once (the Mac took it out of the agent's composer
    /// and `/state` carries it as the card's `cut`).
    private(set) var dismissedCut: String?
    /// A plain shell has no conversation (`info.shell`): the chat shows its scrollback from
    /// `/capture` instead, the web page's `shellview` does the same.
    private(set) var scrollback: String?
    private var loadingScrollback = false

    /// True while a view is showing this card; the poll runs and the stream subscribes only then.
    private(set) var active = false
    private var pollTask: Task<Void, Never>?
    private var fetching = false
    private var etag: String?
    private var anchor: Double?
    private var session = ""

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
        self.uuid = UUID(uuidString: termId)
    }

    // MARK: - Lifecycle

    func open() {
        guard !active else { return }
        active = true
        board.chatOpened(termId)
        pollTask = Task { await pollLoop() }
    }

    func close() {
        active = false
        pollTask?.cancel()
        pollTask = nil
        board.chatClosed(termId)
    }

    /// A doorbell said this card's transcript moved (or the route was re-won): fetch now, without
    /// waiting for the poll's timeout. Coalesced with an in-flight fetch.
    func refresh() {
        Task { await fetchOnce(wait: nil) }
    }

    // MARK: - Fetching

    private func pollLoop() async {
        while active, !Task.isCancelled {
            // A tag is what makes the server hold the answer (wait= only applies with
            // If-None-Match), so the first fetch is a plain GET and every later one long-polls.
            let ok = await fetchOnce(wait: etag == nil ? nil : 25)
            if !active || Task.isCancelled { return }
            if !ok { try? await Task.sleep(for: .seconds(2)) }
        }
    }

    @discardableResult
    private func fetchOnce(wait: Int?) async -> Bool {
        guard active, !fetching, let api = board.api(), let uuid else { return false }
        fetching = true
        defer { fetching = false }
        do {
            let result = try await api.conversation(id: uuid, limit: messages.isEmpty ? 40 : 150,
                                                    after: fetchAnchor, session: session.isEmpty ? nil : session,
                                                    slim: true, etag: etag, wait: wait)
            if Task.isCancelled { return true }
            switch result {
            case .result(let r, let tag):
                etag = tag
                merge(r)
                loadError = nil
                if info?.shell == true { await loadScrollback() }
                return true
            case .prompts:
                return true
            case .notModified:
                // A shell's scrollback changes without the conversation's ETag moving.
                if info?.shell == true { await loadScrollback() }
                return true
            }
        } catch APIClient.Failure.unauthorized {
            board.noteUnauthorized()
        } catch {
            if active { loadError = String(describing: error) }
        }
        return false
    }

    /// Where the next answer should start: the server's anchor when it is still on screen, else the
    /// page's own guess (the first still-pending tool call, or the last message).
    private var fetchAnchor: Double? {
        if messages.isEmpty { return nil }
        if let a = info?.anchor, messages.contains(where: { $0.at == a }) { return a }
        return Self.computedAnchor(messages)
    }

    static func computedAnchor(_ msgs: [ConvMsg]) -> Double? {
        guard msgs.allSatisfy({ $0.at != nil }) else { return nil }
        var last: Double?
        var firstPending: Double?
        for m in msgs {
            if m.pending && firstPending == nil { firstPending = m.at }
            if !m.queued { last = m.at }
        }
        guard let last else { return nil }
        return firstPending.map { min($0, last) } ?? last
    }

    private func merge(_ r: ConvResult) {
        let msgs = r.messages
        info = r.info
        anchor = r.info.anchor
        if r.info.shell != true { scrollback = nil }
        if r.info.reset == true { messages = [] }
        let src = r.info.session ?? ""
        if src != session {
            messages = []
            session = src
        }
        // No positions (an older FleetView): the window is all there is — replace, like the page.
        guard !msgs.isEmpty, msgs.allSatisfy({ $0.at != nil }) else {
            messages = msgs
            more = r.info.more ?? false
            return
        }
        let from = msgs[0].at!
        let prevLast = messages.last?.at
        // What slid out of the window stays — except running: nothing that old still is.
        let kept = messages.filter { ($0.at ?? .infinity) < from }.map { m in
            var m = m
            if m.pending { m.pending = false }
            return m
        }
        if kept.isEmpty { more = r.info.more ?? false }
        messages = kept + msgs
        if messages.count > 2000 {
            messages = Array(messages.suffix(2000))
            more = true
        }
        // The window jumped clean past what was on screen (a phone asleep, a line down): fetch
        // what lies between, or the list would read on across a silent gap.
        if let prevLast, !kept.isEmpty, prevLast < from { fillGap(after: prevLast, before: from) }
        hideRewound()
        reconcileOutgoing()
    }

    private func fillGap(after: Double, before: Double) {
        Task {
            var from = before
            for _ in 0..<20 {
                guard active, let api = board.api(), let uuid else { return }
                guard case .result(let r, _) = try? await api.conversation(id: uuid, limit: 150, before: from, slim: true)
                else { return }
                let page = r.messages.filter { ($0.at ?? 0) > after && ($0.at ?? 0) < from }
                guard let i = messages.firstIndex(where: { ($0.at ?? 0) >= from }), !page.isEmpty else { return }
                messages.insert(contentsOf: page, at: i)
                from = page[0].at ?? from
                if r.messages.count > page.count || r.info.more != true { break }
            }
        }
    }

    /// Scrolled up to the oldest message: the page before it.
    func loadOlder() {
        guard active, !loadingOlder, more, let first = messages.first?.at, let api = board.api(), let uuid else { return }
        loadingOlder = true
        Task {
            defer { loadingOlder = false }
            do {
                let result = try await api.conversation(id: uuid, limit: 100, before: first, slim: true)
                if case .result(let r, _) = result {
                    let page = r.messages.filter { ($0.at ?? .infinity) < first }
                    messages = page + messages
                    more = !page.isEmpty && (r.info.more ?? false)
                }
            } catch {
                if active { loadError = String(describing: error) }
            }
        }
    }

    /// The card's screen and scrollback as text (`GET /capture`) — what the chat shows for a
    /// plain shell, which has no transcript. Refreshed on every poll answer, since a shell's
    /// output does not move the conversation's ETag.
    private func loadScrollback() async {
        guard active, !loadingScrollback, let api = board.api(), let uuid else { return }
        loadingScrollback = true
        defer { loadingScrollback = false }
        do {
            scrollback = try await api.capture(id: uuid, lines: 1500)
        } catch {
            if active { loadError = String(describing: error) }
        }
    }

    // MARK: - Tool calls, images

    /// A tool row's body, once fetched whole (`slim=1` left it out): the page of one just before
    /// its position, where the full message is found by its `at`.
    func body(for m: ConvMsg) -> ConvMsg {
        guard let at = m.at, let b = bodies[at] else { return m }
        var full = m
        full.detail = b.detail ?? full.detail
        full.output = b.output ?? full.output
        full.edits = b.edits ?? full.edits
        full.patch = b.patch ?? full.patch
        full.images = b.images ?? full.images
        full.lazy = false
        return full
    }

    func expand(_ m: ConvMsg) {
        guard let at = m.at else { return }
        expanded.insert(at)
        guard bodies[at] == nil, !expanding.contains(at), let api = board.api(), let uuid else { return }
        expanding.insert(at)
        Task {
            defer { expanding.remove(at) }
            do {
                let result = try await api.conversation(id: uuid, limit: 1, before: at + 0.0005)
                if case .result(let r, _) = result, let full = r.messages.first(where: { $0.at == at }) {
                    bodies[at] = full
                }
            } catch {}
        }
    }

    func isExpanding(_ m: ConvMsg) -> Bool { m.at.map { expanding.contains($0) } ?? false }

    func image(for im: ConvImage) -> UIImage? { imageCache[Self.imageKey(im)] }

    func loadImage(_ im: ConvImage) {
        let key = Self.imageKey(im)
        guard imageCache[key] == nil, let api = board.api(), let uuid else { return }
        Task {
            do {
                let img = try await api.conversationImage(id: uuid, at: Int(im.at), n: im.n)
                if let ui = UIImage(data: img.data) { imageCache[key] = ui }
            } catch {}
        }
    }

    private static func imageKey(_ im: ConvImage) -> String { "\(im.at):\(im.n)" }

    // MARK: - Prompts / rewind

    func loadPrompts() {
        guard let api = board.api(), let uuid else { return }
        Task {
            if case .prompts(let p, _) = try? await api.conversation(id: uuid, prompts: true) {
                prompts = p.prompts
                if session.isEmpty { session = p.session }
            }
        }
    }

    /// Rewind the conversation to before the prompt at `at`, through the agent's own Esc Esc.
    /// Only an idle agent can be rewound; the reply says when it cannot (`busy`, `notIdle`, …).
    func rewind(text: String, at: Double) async -> RewindReply? {
        guard let api = board.api(), let uuid else { return nil }
        // Which of the prompts with this text, counted back from the latest — the way Rewind counts.
        var nth = 0
        for m in messages.reversed() {
            if m.role == "user", m.kind == "text", !m.queued, !m.sub, Self.squeeze(m.text) == Self.squeeze(text) { nth += 1 }
            if m.at == at { break }
        }
        do {
            let reply = try await api.rewind(id: uuid, text: text, nth: max(1, nth))
            if reply.ok {
                draft = text
                Self.noteRewound(session: session, from: at, to: messages.last?.at ?? at)
                hideRewound()
                refresh()
            }
            return reply
        } catch {
            return nil
        }
    }

    /// What a rewind took back stays in the transcript file (Claude keeps the old branch), so the
    /// next polls bring it again — hidden by position, per session, kept on the device.
    private func hideRewound() {
        guard let ranges = Self.rewoundRanges()[session], !ranges.isEmpty else { return }
        messages = messages.filter { m in
            guard let at = m.at else { return true }
            return !ranges.contains { at >= $0.0 && at <= $0.1 }
        }
    }

    private static func rewoundStoreKey() -> String { "fv_rewound" }

    private static func rewoundRanges() -> [String: [(Double, Double)]] {
        guard let data = UserDefaults.standard.data(forKey: rewoundStoreKey()),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [[Double]]] else { return [:] }
        var out: [String: [(Double, Double)]] = [:]
        for (k, v) in obj { out[k] = v.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil } }
        return out
    }

    private static func noteRewound(session: String, from: Double, to: Double) {
        guard !session.isEmpty else { return }
        var all = rewoundRanges()
        let list = (all[session] ?? []) + [(from, max(from, to))]
        all[session] = Array(list.suffix(20))
        if let data = try? JSONSerialization.data(withJSONObject: all.mapValues { $0.map { [$0.0, $0.1] } }) {
            UserDefaults.standard.set(data, forKey: rewoundStoreKey())
        }
    }

    private static func squeeze(_ s: String) -> String {
        String(s.filter { $0 != " " && $0 != "│" })
    }

    // MARK: - Sending

    private static let retryDelays: [Double] = [1.5, 3, 6, 10]

    /// Send a prompt: `wait=1` so the answer says how far it got (typed / submitted / stuck), and a
    /// `nonce` so a retry across a reconnect answers with the first try's outcome instead of typing
    /// twice. An empty composer while the agent works means Stop instead (the web's rule: a typed
    /// message always sends, never interrupts).
    func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { stop(); return }
        // The same words again replace the copy that failed rather than standing beside it.
        if let i = outgoing.firstIndex(where: { $0.state == .failed && Self.squeeze($0.text) == Self.squeeze(t) }) {
            outgoing.remove(at: i)
        }
        let o = Outgoing(text: t, nonce: UUID().uuidString, after: messages.last?.at)
        outgoing.append(o)
        draft = ""
        Task { await deliver(o.id) }
        // The hook is a beat behind; ask for the transcript soon so the send shows up.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await fetchOnce(wait: nil)
        }
    }

    private func deliver(_ id: String) async {
        guard let o = outgoing.first(where: { $0.id == id }), let uuid else { return }
        var tries = 0
        while !Task.isCancelled {
            tries += 1
            update(id) { $0.tries = tries; $0.state = tries > 1 ? .retry : .sending }
            do {
                guard let api = board.api() else { throw URLError(.notConnectedToInternet) }
                let reply = try await api.type(id: uuid, text: o.text, enter: true, wait: true, nonce: o.nonce)
                if Task.isCancelled { return }
                if !reply.ok { update(id) { $0.state = .failed }; return }
                // A missing `submit` from an older FleetView means "handed over", as far as it can say.
                update(id) { $0.state = reply.submit == .stuck ? .stuck : .sent }
                return
            } catch APIClient.Failure.unauthorized {
                board.noteUnauthorized()
                update(id) { $0.state = .failed }
                return
            } catch {
                if tries > Self.retryDelays.count {
                    update(id) { $0.state = .failed }
                    draft = o.text          // a failed send puts its words back in the box
                    return
                }
                try? await Task.sleep(for: .seconds(Self.retryDelays[tries - 1]))
            }
        }
    }

    /// "stuck" — typed but never submitted: press Enter for it.
    func pressEnter(_ o: Outgoing) {
        guard let uuid else { return }
        update(o.id) { $0.state = .sent }
        Task {
            _ = try? await board.api()?.key(id: uuid, "Enter")
            await fetchOnce(wait: nil)
        }
    }

    func retry(_ o: Outgoing) {
        update(o.id) { $0.state = .sending; $0.tries = 0 }
        Task { await deliver(o.id) }
    }

    private func update(_ id: String, _ change: (inout Outgoing) -> Void) {
        guard let i = outgoing.firstIndex(where: { $0.id == id }) else { return }
        change(&outgoing[i])
    }

    /// A send that reached the transcript gives way to the real message, matched only against
    /// messages newer than the conversation was when it was sent.
    private func reconcileOutgoing() {
        outgoing.removeAll { o in
            guard o.state == .sent, let after = o.after else { return false }
            return messages.contains { m in
                m.role == "user" && m.kind == "text" && !m.queued && !m.sub
                    && (m.at ?? 0) > after && Self.squeeze(m.text) == Self.squeeze(o.text)
            }
        }
    }

    /// Stop the current run: one Escape, as the web's Stop button sends.
    func stop() {
        guard let uuid else { return }
        Task { _ = try? await board.api()?.key(id: uuid, "Escape") }
    }

    /// One of the agent's on-screen options ("1. Yes"): typed and submitted, no wait — the next
    /// poll brings the answer.
    func choose(_ option: ConvOption) {
        guard let uuid else { return }
        Task {
            _ = try? await board.api()?.type(id: uuid, text: option.n, enter: true)
            try? await Task.sleep(for: .milliseconds(700))
            await fetchOnce(wait: nil)
        }
    }

    // MARK: - Attachments

    /// Upload bytes to the Mac (`POST /upload`) and hand back the absolute path, for the composer
    /// to insert where the cursor is.
    func upload(name: String?, _ data: Data) async throws -> UploadReply {
        guard let api = board.api() else { throw URLError(.notConnectedToInternet) }
        return try await api.upload(name: name, data)
    }

    // MARK: - The cut-off prompt

    /// The prompt an Escape cut off, as `/state` carries it on the card — offered back once.
    var cut: String? {
        guard dismissedCut == nil else { return nil }
        return board.snapshot?.terminals.first { $0.id == termId }?.cut
    }

    func putBackCut() {
        guard let cut, draft.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        draft = cut
        dismissedCut = cut
    }

    func dismissCut() {
        if let c = board.snapshot?.terminals.first(where: { $0.id == termId })?.cut { dismissedCut = c }
    }

    // MARK: - Convenience for the views

    var working: Bool { info?.status == "working" }
    var options: [ConvOption] { info?.options ?? [] }
    var pendingTool: String? { info?.pendingTool }
    var pendingText: String? { info?.pendingText }
    var question: String? { info?.question }
    var shell: Bool { info?.shell == true }
}
