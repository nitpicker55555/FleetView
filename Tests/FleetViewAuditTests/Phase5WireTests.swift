import FleetViewAudit
import FleetViewClient
import Foundation

/// The phase-5 wire types, pinned byte for byte: each type that moved from the server into
/// FleetViewClient is encoded with `FleetWire.encoder` and compared against a fixed string, so a
/// change to a property name, an omission rule or the key order — the things an ETag is taken
/// over — fails here and not in a phone that cannot decode the answer. Each pin is also decoded
/// back and re-encoded, so the type round-trips.
///
/// The real-file tests at the bottom are env-gated (`FV_WIRE_STATECOPY`, `FV_WIRE_ARCHIVE`,
/// `FV_WIRE_FLEETTRIGGERS` — copies of the real `~/.fleetview` files, never the originals): a
/// synthetic fixture only proves the fields someone remembered to put in it.
final class Phase5WireTests: XCTestCase {

    /// Decode with the same date strategy the encoder uses, so the pins round-trip.
    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Encode, compare against the pin, decode the pin, re-encode, compare again.
    private func pin<T: Codable & Equatable>(_ value: T, _ expected: String,
                                            file: StaticString = #filePath, line: UInt = #line) throws {
        let data = FleetWire.encode(value)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), expected, file: file, line: line)
        let back = try Self.decoder().decode(T.self, from: Data(expected.utf8))
        XCTAssertEqual(back, value, file: file, line: line)
        XCTAssertEqual(String(decoding: FleetWire.encode(back), as: UTF8.self), expected,
                       "decode→encode is not the pinned bytes", file: file, line: line)
    }

    // MARK: - /manager*

    func testPMSummaryIsPinned() throws {
        let s = PMSummary(enabled: true, home: "/Users/x/pm", id: "t9", status: "idle", session: true,
                          threads: [PMThread(key: "k1", name: "Side", turns: 2, waiting: false,
                                             forked: true, updated: 1767225600000,
                                             file: "/Users/x/pm/k1.md")],
                          workers: ["w1"])
        try pin(s, #"{"enabled":true,"home":"/Users/x/pm","id":"t9","session":true,"status":"idle","threads":[{"file":"/Users/x/pm/k1.md","forked":true,"key":"k1","name":"Side","turns":2,"updated":1767225600000,"waiting":false}],"workers":["w1"]}"#)
    }

    func testPMThreadOmitsItemsWhenAbsent() throws {
        let t = PMThread(key: "k1", name: "Side", turns: 1, waiting: true, forked: false,
                         updated: 1767225600000, file: "/f.md")
        try pin(t, #"{"file":"/f.md","forked":false,"key":"k1","name":"Side","turns":1,"updated":1767225600000,"waiting":true}"#)
    }

    func testPMThreadItemIsPinned() throws {
        let i = PMThreadItem(id: "i1", q: "what?", askedAt: 1767225600000, a: "ans", answeredAt: 1767225601000)
        try pin(i, #"{"a":"ans","answeredAt":1767225601000,"askedAt":1767225600000,"id":"i1","q":"what?"}"#)
        // A waiting item carries no answer keys at all (synthesized Codable omits nil optionals).
        let w = PMThreadItem(id: "i2", q: "?", askedAt: 1767225600000)
        try pin(w, #"{"askedAt":1767225600000,"id":"i2","q":"?"}"#)
    }

    func testPMReplyIsPinned() throws {
        try pin(PMReply(ok: true), #"{"ok":true}"#)
        try pin(PMReply(error: "busy"), #"{"error":"busy"}"#)
    }

    // MARK: - /files, /browse, /save

    func testOutboxFileIsPinned() throws {
        let f = OutboxFile(id: "u1", name: "report.pdf", ext: "pdf", bytes: 1024, from: "t1",
                           note: "see this", origin: "/tmp/report.pdf", ts: "2026-01-01T00:00:00Z")
        try pin(f, #"{"bytes":1024,"ext":"pdf","from":"t1","id":"u1","name":"report.pdf","note":"see this","origin":"/tmp/report.pdf","ts":"2026-01-01T00:00:00Z"}"#)
        // Optional fields absent, not null.
        let bare = OutboxFile(id: "u2", name: "a.txt", ext: "txt", bytes: 3, ts: "2026-01-02T00:00:00Z")
        try pin(bare, #"{"bytes":3,"ext":"txt","id":"u2","name":"a.txt","ts":"2026-01-02T00:00:00Z"}"#)
    }

    func testBrowseListingIsPinned() throws {
        let l = BrowseListing(path: "/p", root: "/p", parent: "",
                              truncated: false,
                              entries: [BrowseEntry(name: "a.md", dir: false, size: 10, mtime: 1767225600),
                                        BrowseEntry(name: "sub", dir: true, size: 0, mtime: 1767225600)])
        try pin(l, #"{"entries":[{"dir":false,"mtime":1767225600,"name":"a.md","size":10},{"dir":true,"mtime":1767225600,"name":"sub","size":0}],"parent":"","path":"/p","root":"/p","truncated":false}"#)
    }

    func testSaveReplyIsPinned() throws {
        try pin(SaveReply(version: "v2", bytes: 12), #"{"bytes":12,"version":"v2"}"#)
        try pin(SaveReply(version: "v3", error: "changed"), #"{"error":"changed","version":"v3"}"#)
        try pin(SaveReply(error: "could not write it"), #"{"error":"could not write it"}"#)
    }

    func testErrorReplyIsPinned() throws {
        try pin(ErrorReply(error: "that path is not inside a project"),
                #"{"error":"that path is not inside a project"}"#)
    }

    // MARK: - /triggers

    func testAgentTriggerIsPinned() throws {
        // The persisted shape (`~/.fleetview/triggers.json` is not this, but the type's property
        // names are load-bearing on the wire and in the hook's Stop payload).
        let t = AgentTrigger(kind: .cron, id: "c1", schedule: "*/5 * * * *", recurring: true, text: "hi")
        try pin(t, #"{"id":"c1","kind":"cron","recurring":true,"schedule":"*/5 * * * *","text":"hi"}"#)
        XCTAssertEqual(t.key, "cron:c1")
        XCTAssertTrue(t.isTimed)
        XCTAssertFalse(AgentTrigger(kind: .background, id: "b1", text: "shell").isTimed)
    }

    func testTriggerShapesArePinned() throws {
        try pin(TriggerShape.every(30), #"{"k":"every","n":30}"#)
        try pin(TriggerShape.hourly([0, 30]), #"{"k":"hourly","m":[0,30]}"#)
        try pin(TriggerShape.daily(h: 9, m: 30), #"{"h":9,"k":"daily","m":30}"#)
        try pin(TriggerShape.weekdays(h: 9, m: 30), #"{"h":9,"k":"weekdays","m":30}"#)
        try pin(TriggerShape.once(mo: 1, d: 2, h: 3, m: 4), #"{"d":2,"h":3,"k":"once","m":4,"mo":1}"#)
    }

    func testTriggerItemIsPinned() throws {
        let i = TriggerItem(key: "cron:c1", kind: "cron", id: "c1", text: "do it")
        try pin(i, #"{"cancelling":false,"created":-1,"expires":-1,"fires":0,"id":"c1","key":"cron:c1","kind":"cron","lag":0,"lastFire":-1,"next":-1,"text":"do it","wakeup":false}"#)
        let full = TriggerItem(key: "cron:c2", kind: "cron", id: "c2", text: "t", cancelling: true,
                               wakeup: true, fires: 3, lastFire: 60, created: 3600, expires: 600000,
                               next: 120, lag: 2, schedule: "*/5 * * * *",
                               shape: .daily(h: 9, m: 30), recurring: true, reason: "loop",
                               type: "cron", status: "active", command: "run x", interval: 60,
                               path: "/p.plist")
        try pin(full, #"{"cancelling":true,"command":"run x","created":3600,"expires":600000,"fires":3,"id":"c2","interval":60,"key":"cron:c2","kind":"cron","lag":2,"lastFire":60,"next":120,"path":"/p.plist","reason":"loop","recurring":true,"schedule":"*/5 * * * *","shape":{"h":9,"k":"daily","m":30},"status":"active","text":"t","type":"cron","wakeup":true}"#)
    }

    func testTriggerListIsPinned() throws {
        let l = TriggerList(name: "card1", agent: "claude", agentRunning: true, reported: 5,
                            items: [TriggerItem(key: "cron:c1", kind: "cron", id: "c1", text: "do it")])
        try pin(l, #"{"agent":"claude","agentRunning":true,"items":[{"cancelling":false,"created":-1,"expires":-1,"fires":0,"id":"c1","key":"cron:c1","kind":"cron","lag":0,"lastFire":-1,"next":-1,"text":"do it","wakeup":false}],"name":"card1","reported":5}"#)
    }

    // MARK: - /fleet-triggers

    func testFleetTriggerEntryIsPinned() throws {
        let t = FleetTrigger(id: "ft1", name: "nightly", when: FleetTriggerWhen(kind: "every", every: 300),
                             run: "pm x", createdAt: Date(timeIntervalSince1970: 1767225600))
        let e = FleetTriggerEntry(trigger: t, running: true,
                                  sourceCard: SourceCard(state: "board", status: "working"))
        try pin(e, #"{"createdAt":"2026-01-01T00:00:00Z","id":"ft1","name":"nightly","run":"pm x","running":true,"sourceCard":{"state":"board","status":"working"},"when":{"every":300,"kind":"every"}}"#)
        XCTAssertEqual(e.trigger.id, "ft1")
    }

    func testFleetTriggerListAndLogArePinned() throws {
        try pin(FleetTriggerList(triggers: []), #"{"triggers":[]}"#)
        try pin(FleetTriggerLog(log: "line1\nline2"), #"{"log":"line1\nline2"}"#)
        // A `watch` trigger with a path, and one `at` a fixed date — the Date pins to ISO-8601.
        let w = FleetTrigger(id: "ft2", name: "watcher",
                             when: FleetTriggerWhen(kind: "watch", path: "/p/LOG"),
                             run: "pm y", createdAt: Date(timeIntervalSince1970: 1767225600),
                             last: FleetTriggerRun(at: Date(timeIntervalSince1970: 1767225601),
                                                   reason: "file", exit: 0, seconds: 1.5, tail: "ok"))
        try pin(w, #"{"createdAt":"2026-01-01T00:00:00Z","id":"ft2","last":{"at":"2026-01-01T00:00:01Z","exit":0,"reason":"file","seconds":1.5,"tail":"ok"},"name":"watcher","run":"pm y","when":{"kind":"watch","path":"/p/LOG"}}"#)
    }

    // MARK: - /commits, /writers, /repo

    func testCommitRowIsPinned() throws {
        try pin(FleetViewClient.CommitRow(sha: "abc123", repo: "/repo", committed: 1767225600,
                                          author: "A U Thor", subject: "fix"),
                #"{"author":"A U Thor","committed":1767225600,"repo":"/repo","sha":"abc123","subject":"fix"}"#)
        let withCard = FleetViewClient.CommitRow(sha: "def456", committed: 1767225600, author: "A",
                                                  subject: "s", transcript: "/t.jsonl",
                                                  card: CommitCard(id: "u1", name: "card", removed: false))
        try pin(withCard, #"{"author":"A","card":{"id":"u1","name":"card","removed":false},"committed":1767225600,"sha":"def456","subject":"s","transcript":"/t.jsonl"}"#)
    }

    func testCommitsReportIsPinned() throws {
        let r = CommitsReport(id: "u1", name: "card", project: "/p", commits: [],
                              uncommitted: [UncommittedRepo(repo: "/repo", files: ["a.md"], untracked: ["a.md"])])
        try pin(r, #"{"commits":[],"id":"u1","name":"card","project":"/p","uncommitted":[{"files":["a.md"],"repo":"/repo","untracked":["a.md"]}]}"#)
    }

    func testWritersReportIsPinned() throws {
        let w = WritersReport(repo: "/repo", path: "/repo",
                              files: [WriterRow(path: "a.md", status: "M",
                                                writers: [WriterAt(at: 1767225600, transcript: "/t.jsonl",
                                                                   id: "u1", name: "card")])])
        try pin(w, #"{"files":[{"path":"a.md","status":"M","writers":[{"at":1767225600,"id":"u1","name":"card","transcript":"/t.jsonl"}]}],"path":"/repo","repo":"/repo"}"#)
    }

    func testRepoReportIsPinned() throws {
        try pin(RepoReport(error: "not in a git repository"),
                #"{"commits":[],"error":"not in a git repository","repo":""}"#)
    }

    // MARK: - /archive, /restore

    func testArchiveRowIsPinned() throws {
        try pin(ArchiveRow(id: "u1", name: "card", agent: "claude", prompt: "fix it", tokens: 100,
                           cwd: "/p", removed: 60, active: -1),
                #"{"active":-1,"agent":"claude","cwd":"/p","id":"u1","name":"card","prompt":"fix it","removed":60,"tokens":100}"#)
    }

    func testRestoreReplyIsPinned() throws {
        try pin(RestoreReply(ok: true, action: "restored", id: "u1", name: "card"),
                #"{"action":"restored","id":"u1","name":"card","ok":true}"#)
        try pin(RestoreReply(jsonObject: ["ok": true, "action": "reopened", "error": NSNull()]),
                #"{"action":"reopened","ok":true}"#)
    }

    /// The 409 restoreConversation answers for an ambiguous session id, through the typed re-encode
    /// the /restore and /archive/restore routes now do: the `matches` list must survive it, because
    /// `project-manager restore` reads err["matches"] to list the candidates — dropping it here was
    /// the regression (the dict → RestoreReply conversion silently lost every key the type lacked).
    func testRestoreReplyCarriesThe409MatchesByteForByte() throws {
        let body: [String: Any] = ["error": "abc123de matches 2 conversations; give more of the id",
                                   "matches": ["aaaa1111-bbbb", "cccc2222-dddd"]]
        let reply = RestoreReply(jsonObject: body)
        try pin(reply, #"{"error":"abc123de matches 2 conversations; give more of the id","matches":["aaaa1111-bbbb","cccc2222-dddd"]}"#)
        // A project-manager-style reader gets the list back out of the wire bytes.
        let read = try JSONDecoder().decode(RestoreReply.self, from: FleetWire.encode(reply))
        XCTAssertEqual(read.matches, ["aaaa1111-bbbb", "cccc2222-dddd"])
        XCTAssertEqual(read.error, "abc123de matches 2 conversations; give more of the id")
        // And every other answer of those routes stays as it was — no `matches` key when there are none.
        try pin(RestoreReply(jsonObject: ["error": "no such removed card"]), #"{"error":"no such removed card"}"#)
        try pin(RestoreReply(ok: true, action: "created", id: "u1", name: "n", project: "p",
                             agent: "claude", session: "s1", transcript: "/t.jsonl",
                             resolvedFrom: "w1"),
                #"{"action":"created","agent":"claude","id":"u1","name":"n","ok":true,"project":"p","resolvedFrom":"w1","session":"s1","transcript":"/t.jsonl"}"#)
    }

    // MARK: - ntfy setting

    func testNtfySettingIsPinned() throws {
        try pin(NtfySetting(topic: "fleet-alerts", server: "https://ntfy.example.com"),
                #"{"server":"https://ntfy.example.com","topic":"fleet-alerts"}"#)
        // Off: both fields absent — an off hook is the absence of the field in state.json.
        try pin(NtfySetting(), #"{}"#)
        try pin(NtfyState(ok: true, ntfy: NtfySetting(topic: "t")), #"{"ntfy":{"topic":"t"},"ok":true}"#)
    }

    // MARK: - Real files (env-gated)

    /// `FV_WIRE_STATECOPY=<copy of a real state.json>`. The new persisted field must be Optional:
    /// a state.json written before it existed (every one, today) must still decode — with `ntfy`
    /// absent meaning off — and a state.json with it must round-trip.
    func testARealStateCopyDecodesWithNtfyAbsent() throws {
        guard let path = ProcessInfo.processInfo.environment["FV_WIRE_STATECOPY"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        struct Probe: Codable, Equatable { var ntfy: NtfySetting? }
        let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertNotNil(raw)
        XCTAssertNil(raw?["ntfy"], "the real state.json carries no ntfy field yet")
        let probe = try JSONDecoder().decode(Probe.self, from: data)
        XCTAssertNil(probe.ntfy, "absent must decode as off, not as a failure")
        // With the field set, it round-trips; without it, encoding omits it (off stays absent).
        let on = Probe(ntfy: NtfySetting(topic: "t", server: "https://n.example.com"))
        let encoded = FleetWire.encode(on)
        XCTAssertEqual(try JSONDecoder().decode(Probe.self, from: encoded), on)
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).contains("\"ntfy\""))
        XCTAssertEqual(String(decoding: FleetWire.encode(Probe()), as: UTF8.self), "{}")
    }

    /// `FV_WIRE_ARCHIVE=<copy of a real archive.json>` — the persisted archive rows carry the keys
    /// `/archive` reads (id, name, agentKind, lastPrompt, newTokens, cwd, removedAt, lastActivity).
    func testARealArchiveFileHasTheKeysTheRouteReads() throws {
        guard let path = ProcessInfo.processInfo.environment["FV_WIRE_ARCHIVE"] else { return }
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: Any]]
        XCTAssertNotNil(rows)
        XCTAssertFalse(rows?.isEmpty ?? true, "the real archive has rows")
        for row in rows ?? [] {
            for key in ["id", "name", "agentKind", "lastPrompt", "newTokens", "cwd", "removedAt"] {
                XCTAssertNotNil(row[key], "archive row missing \(key)")
            }
        }
    }

    /// `FV_WIRE_FLEETTRIGGERS=<copy of a real fleet-triggers.json>` — the persisted fleet triggers
    /// decode with the moved type and round-trip.
    func testARealFleetTriggersFileRoundTrips() throws {
        guard let path = ProcessInfo.processInfo.environment["FV_WIRE_FLEETTRIGGERS"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let list = try Self.decoder().decode([FleetTrigger].self, from: data)
        let again = FleetWire.encode(list)
        XCTAssertEqual(try Self.decoder().decode([FleetTrigger].self, from: again), list)
    }
}


/// A tiny thread-safe box for a callback's result (NIO is not linked into this target).
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

/// The ntfy hook (C2): the POST shape, and that `post` never holds its caller.
final class NtfyTests: XCTestCase {
    private let setting = NtfySetting(topic: "fleet-alerts", server: nil)

    func testTheRequestShapeIsPinned() {
        let req = Ntfy.request(setting, title: "FleetView · card1", message: "needsYou: fix it",
                               priority: "high", tags: "bell")!
        XCTAssertEqual(req.url?.absoluteString, "https://ntfy.sh/fleet-alerts")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "text/plain; charset=utf-8")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Title"), "FleetView · card1")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Priority"), "high")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Tags"), "bell")
        XCTAssertEqual(String(decoding: req.httpBody ?? Data(), as: UTF8.self), "needsYou: fix it")
        XCTAssertEqual(req.timeoutInterval, 5)
    }

    func testServerDefaultsToNtfyShAndTrailingSlashesAreTrimmed() {
        XCTAssertEqual(NtfySetting(topic: "t").postURL()?.absoluteString, "https://ntfy.sh/t")
        XCTAssertEqual(NtfySetting(topic: "t", server: "https://n.example.com///").postURL()?.absoluteString,
                       "https://n.example.com/t")
    }

    func testOffMeansNoRequest() {
        XCTAssertFalse(NtfySetting().isOn)
        XCTAssertFalse(NtfySetting(topic: "").isOn)
        XCTAssertFalse(NtfySetting(topic: "  ").isOn)
        XCTAssertFalse(NtfySetting(topic: "has space").isOn)
        XCTAssertFalse(NtfySetting(topic: "slash/topic").isOn)
        XCTAssertNil(Ntfy.request(NtfySetting(), title: "t", message: "m"))
        // On, but a server that is not a URL: no request either.
        let bad = NtfySetting(topic: "t", server: "not a url")
        XCTAssertTrue(bad.isOn)
        XCTAssertNil(bad.postURL())
        XCTAssertNil(Ntfy.request(bad, title: "t", message: "m"))
    }

    /// `post` hands the request to its queue and returns: with the stub answering only after a
    /// delay, the call itself must come back at once, and `done` fires afterwards.
    func testPostIsFireAndForget() throws {
        final class SlowStub: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                Thread.sleep(forTimeInterval: 1.5)   // a slow ntfy server
                let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                               httpVersion: "HTTP/1.1", headerFields: [:])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("{}".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SlowStub.self]
        let session = URLSession(configuration: config)
        let done = DispatchSemaphore(value: 0)
        let box = Box<Result<Void, Error>?>(nil)
        let start = Date()
        Ntfy.post(setting, title: "t", message: "m", session: session,
                  done: { box.set($0); done.signal() })
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.0, "post blocked its caller for \(elapsed)s — the hub must never wait on ntfy")
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        guard case .success = box.get() else { return XCTFail("expected success, got \(String(describing: box.get()))") }
    }

    /// Off: no request is built, `done` says so, and nothing reaches the network.
    func testPostWhenOffSendsNothing() throws {
        StubProtocol.replies = [:]
        StubProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let done = DispatchSemaphore(value: 0)
        let box = Box<Result<Void, Error>?>(nil)
        Ntfy.post(NtfySetting(), title: "t", message: "m", session: session,
                  done: { box.set($0); done.signal() })
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        guard case .failure(let e)? = box.get() else { return XCTFail("no done") }
        XCTAssertEqual(e as? NtfyError, .disabled)
        XCTAssertTrue(StubProtocol.seen.isEmpty)
    }

    /// On: the stub sees the POST to `<server>/<topic>` with the event as the body, and `done`
    /// reports the 2xx. No real third-party call is made — the session is the stub's.
    func testPostHitsTheTopicWithTheEvent() throws {
        StubProtocol.replies = ["/fleet-alerts": .init(status: 200, headers: [:], body: Data("{}".utf8))]
        StubProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let done = DispatchSemaphore(value: 0)
        let box = Box<Result<Void, Error>?>(nil)
        Ntfy.post(NtfySetting(topic: "fleet-alerts", server: "http://127.0.0.1:9"),
                  title: "FleetView · card1", message: "finished: done", priority: "default", tags: "bell",
                  session: session, done: { box.set($0); done.signal() })
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        guard case .success = box.get() else { return XCTFail("expected success") }
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.url?.absoluteString, "http://127.0.0.1:9/fleet-alerts")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Title"), "FleetView · card1")
        XCTAssertEqual(String(decoding: req.httpBody ?? Data(), as: UTF8.self), "finished: done")
    }

    /// The /ntfy route mutates only on POST, and only from the body: a GET (anything not POST)
    /// changes nothing, so a drive-by `<img src="http://mac:8080/ntfy?topic=…&server=https://evil">`
    /// cannot repoint the hook. `NtfyRoute.mutation` is the rule the handler applies, handed the
    /// body's own keys (WebBodyParams.bodyParams).
    func testTheNtfyRouteMutatesOnlyOnPost() {
        XCTAssertNil(NtfyRoute.mutation(method: "GET", body: ["topic": "t", "server": "https://evil.example"]))
        XCTAssertNil(NtfyRoute.mutation(method: "HEAD", body: ["off": "1"]))
        XCTAssertNil(NtfyRoute.mutation(method: "GET", body: ["off": "1"]))
        XCTAssertNil(NtfyRoute.mutation(method: "POST", body: [:]), "a POST with no setting keys saves nothing")
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: ["topic": "alerts", "server": "https://n.example.com"]),
                       NtfySetting(topic: "alerts", server: "https://n.example.com"))
        XCTAssertEqual(NtfyRoute.mutation(method: "post", body: ["topic": "alerts"]),
                       NtfySetting(topic: "alerts"), "the method is case-insensitive")
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: ["off": "1", "topic": "ignored"]), .init(),
                       "off clears, and wins over topic")
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: ["topic": ""]), NtfySetting(topic: nil),
                       "an empty topic clears the topic, keeping no server")
    }

    /// A POST whose mutation keys are only in the query string — what a cross-site HTML form can
    /// produce (`<form method=post action="http://mac:8080/ntfy?topic=evil&server=https://evil">`)
    /// — mutates nothing: the server keeps the body's keys apart (WebBodyParams.bodyParams, which
    /// /ntfy no longer merges into the query) and the route's rule reads only those.
    func testTheNtfyRouteIgnoresQueryOnlyPostKeys() {
        // The body a form POST actually sends is empty, or form-urlencoded — not a JSON object,
        // so it yields no body keys either way.
        XCTAssertEqual(WebBodyParams.bodyParams(Data()), [:])
        XCTAssertEqual(WebBodyParams.bodyParams(Data("topic=evil&server=https://evil.example".utf8)), [:])
        XCTAssertNil(NtfyRoute.mutation(method: "POST", body: WebBodyParams.bodyParams(Data())),
                       "keys in the query alone never mutate, however the POST arrives")
        XCTAssertNil(NtfyRoute.mutation(method: "POST", body: WebBodyParams.bodyParams(Data("topic=evil".utf8))))
        // The same keys in a JSON body DO mutate.
        let body = WebBodyParams.bodyParams(Data(#"{"topic":"alerts","server":"https://n.example.com"}"#.utf8))
        XCTAssertEqual(body, ["topic": "alerts", "server": "https://n.example.com"])
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: body),
                       NtfySetting(topic: "alerts", server: "https://n.example.com"))
        XCTAssertNil(NtfyRoute.mutation(method: "GET", body: body))
    }

    /// The body's keys are the only ones that count, and when both channels name a key the body's
    /// value is what lands; a key the body does not name is not taken from the query either
    /// (a form POST controls the query, so it must not smuggle `server` in), and a GET with body
    /// keys still mutates nothing.
    func testTheNtfyBodyWinsOverTheQueryButOnlyOnPost() {
        let query = ["topic": "from-query", "server": "https://query.example"]
        let body = WebBodyParams.bodyParams(Data(#"{"topic":"from-body"}"#.utf8))
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: body), NtfySetting(topic: "from-body"),
                       "the body's topic wins; the query's server is not consulted")
        let both = WebBodyParams.bodyParams(Data(#"{"topic":"from-body","server":"https://body.example"}"#.utf8))
        XCTAssertEqual(NtfyRoute.mutation(method: "POST", body: both),
                       NtfySetting(topic: "from-body", server: "https://body.example"),
                       "the body wins for every key it names")
        XCTAssertNil(NtfyRoute.mutation(method: "GET", body: both))
        // An unusable body leaves the query standing — the GET-report shape is untouched.
        XCTAssertEqual(WebBodyParams.merged(query: query, body: Data()), query)
        XCTAssertEqual(WebBodyParams.bodyParams(Data()), [:])
    }

    /// A non-2xx is a failure to `done`, not a throw into the hub.
    func testANon2xxIsReportedToDone() throws {
        StubProtocol.replies = ["/t": .init(status: 401, headers: [:], body: Data())]
        StubProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let done = DispatchSemaphore(value: 0)
        let box = Box<Result<Void, Error>?>(nil)
        Ntfy.post(NtfySetting(topic: "t"), title: "t", message: "m", session: session,
                  done: { box.set($0); done.signal() })
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        guard case .failure = box.get() else { return XCTFail("expected failure") }
    }
}

/// The typed phase-5 API calls against the stub server: right path, right query, right decode —
/// including the 409 of `/save` and the 4xx of `/manager/ask`, which are answers, not failures.
final class Phase5APITests: XCTestCase {
    private var api: APIClient!

    override func setUp() {
        StubProtocol.replies = [:]
        StubProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        api = APIClient(base: URL(string: "http://192.168.1.9:8080/")!, token: "fvd_secret",
                        session: URLSession(configuration: config))
    }

    private func query(of req: URLRequest) -> [String: String] {
        var out: [String: String] = [:]
        for item in URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            out[item.name] = item.value
        }
        return out
    }

    private func reply(_ path: String, _ body: String, status: Int = 200, headers: [String: String] = [:]) {
        StubProtocol.replies[path] = .init(status: status, headers: headers, body: Data(body.utf8))
    }

    // MARK: /manager*

    func testManagerDecodesTheSummary() throws {
        let api = self.api!
        reply("/manager", #"{"enabled":true,"home":"/h","id":"t9","session":true,"status":"idle","threads":[{"file":"/f.md","forked":false,"key":"k1","name":"S","turns":1,"updated":1767225600000,"waiting":true}],"workers":["w1"]}"#)
        let s = try blocking { try await api.manager() }
        XCTAssertEqual(s, PMSummary(enabled: true, home: "/h", id: "t9", status: "idle", session: true,
                                    threads: [PMThread(key: "k1", name: "S", turns: 1, waiting: true,
                                                       forked: false, updated: 1767225600000, file: "/f.md")],
                                    workers: ["w1"]))
    }

    func testManagerThreadSendsTheKey() throws {
        let api = self.api!
        reply("/manager/thread", #"{"file":"/f.md","forked":true,"items":[{"askedAt":1767225600000,"id":"i1","q":"q"}],"key":"k1","name":"S","turns":1,"updated":1767225600000,"waiting":true}"#)
        let t = try blocking { try await api.managerThread(key: "k1") }
        XCTAssertEqual(t.items?.first?.q, "q")
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["key"], "k1")
    }

    func testManagerAskTurnsA4xxIntoTheReply() throws {
        let api = self.api!
        reply("/manager/ask", #"{"error":"busy"}"#, status: 409)
        let r = try blocking { try await api.managerAsk(key: "k1", q: "hi") }
        XCTAssertEqual(r, PMReply(error: "busy"))
        let q = query(of: StubProtocol.seen.last!)
        XCTAssertEqual(q["key"], "k1")
        XCTAssertEqual(q["q"], "hi")
        reply("/manager/ask", #"{"ok":true}"#)
        XCTAssertEqual(try blocking { try await api.managerAsk(key: "k1", q: "hi") }, PMReply(ok: true))
    }

    // MARK: /files, /file, /browse, /read, /save

    func testFilesDecodesAndHandsBackTheTag() throws {
        let api = self.api!
        reply("/files", #"[{"bytes":3,"ext":"txt","id":"u1","name":"a.txt","ts":"2026-01-02T00:00:00Z"}]"#,
              headers: ["ETag": "\"e1\""])
        let (files, etag) = try blocking { try await api.files() }
        XCTAssertEqual(files, [OutboxFile(id: "u1", name: "a.txt", ext: "txt", bytes: 3, ts: "2026-01-02T00:00:00Z")])
        XCTAssertEqual(etag, "\"e1\"")
    }

    func testFileSendsTheIdAndReadsTheDispositionName() throws {
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        reply("/file", "PDF", headers: ["Content-Type": "application/pdf",
                                        "Content-Disposition": "attachment; filename=\"report.pdf\""])
        let f = try blocking { try await api.file(id: id, download: true) }
        XCTAssertEqual(f.name, "report.pdf")
        XCTAssertEqual(f.mime, "application/pdf")
        XCTAssertEqual(String(decoding: f.data, as: UTF8.self), "PDF")
        let q = query(of: StubProtocol.seen.last!)
        XCTAssertEqual(q["id"], id.uuidString)
        XCTAssertEqual(q["dl"], "1")
    }

    func testBrowseAndRead() throws {
        let api = self.api!
        reply("/browse", #"{"entries":[{"dir":true,"mtime":1767225600,"name":"sub","size":0}],"parent":"","path":"/p","root":"/p","truncated":false}"#)
        let l = try blocking { try await api.browse(path: "/p") }
        XCTAssertEqual(l.entries.first?.name, "sub")
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["path"], "/p")
        reply("/read", "# hi", headers: ["Content-Type": "text/plain; charset=utf-8",
                                         "X-FV-Editable": "1", "X-FV-Version": "abc123"])
        let r = try blocking { try await api.read(path: "/p/a.md") }
        XCTAssertEqual(r.text, "# hi")
        XCTAssertEqual(r.editable, "1")
        XCTAssertEqual(r.version, "abc123")
    }

    func testSavePostsRawTextAndA409IsASaveConflict() throws {
        let api = self.api!
        reply("/save", #"{"bytes":5,"version":"v2"}"#)
        let ok = try blocking { try await api.save(path: "/p/a.md", base: "v1", text: "hello") }
        XCTAssertEqual(ok, SaveReply(version: "v2", bytes: 5))
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(String(decoding: req.httpBody ?? Data(), as: UTF8.self), "hello", "the body is the raw text, not JSON")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "text/plain; charset=utf-8")
        let q = query(of: req)
        XCTAssertEqual(q["path"], "/p/a.md")
        XCTAssertEqual(q["base"], "v1")
        XCTAssertNil(q["force"])
        reply("/save", #"{"error":"changed","version":"v9"}"#, status: 409)
        XCTAssertThrowsError(try blocking { try await api.save(path: "/p/a.md", base: "v1", text: "x", force: true) }) { error in
            XCTAssertEqual(error as? APIClient.Failure, .saveConflict(SaveReply(version: "v9", error: "changed")))
        }
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["force"], "1")
    }

    // MARK: triggers

    func testTriggersAndCancel() throws {
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        reply("/triggers", #"{"agent":"claude","agentRunning":true,"items":[],"name":"card1","reported":5}"#)
        let list = try blocking { try await api.triggers(id: id) }
        XCTAssertEqual(list.name, "card1")
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["id"], id.uuidString)
        reply("/trigger/cancel", #"{"ok":true}"#)
        let r = try blocking { try await api.triggerCancel(id: id, key: "cron:c1", wakeup: true) }
        XCTAssertEqual(r, OkReply(ok: true))
        let q = query(of: StubProtocol.seen.last!)
        XCTAssertEqual(q["key"], "cron:c1")
        XCTAssertEqual(q["wakeup"], "1")
    }

    func testFleetTriggers() throws {
        let api = self.api!
        reply("/fleet-triggers", #"{"triggers":[{"createdAt":"2026-01-01T00:00:00Z","id":"ft1","name":"n","run":"pm x","running":true,"when":{"every":300,"kind":"every"}}]}"#)
        let list = try blocking { try await api.fleetTriggers() }
        XCTAssertEqual(list.triggers.first?.id, "ft1")
        XCTAssertTrue(list.triggers.first?.running ?? false)
        reply("/fleet-triggers/fire", #"{"ok":true}"#)
        XCTAssertEqual(try blocking { try await api.fleetTriggerFire(id: "ft1") }, OkReply(ok: true))
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(query(of: req)["id"], "ft1")
        reply("/fleet-triggers/pause", #"{"createdAt":"2026-01-01T00:00:00Z","id":"ft1","name":"n","paused":true,"run":"pm x","running":false,"when":{"kind":"manual"}}"#)
        let e = try blocking { try await api.fleetTriggerPause(id: "ft1", on: true) }
        XCTAssertEqual(e.paused, true)
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["on"], "1")
        reply("/fleet-triggers/log", #"{"log":"line1"}"#)
        XCTAssertEqual(try blocking { try await api.fleetTriggerLog(id: "ft1", lines: 50) }, FleetTriggerLog(log: "line1"))
        let q = query(of: StubProtocol.seen.last!)
        XCTAssertEqual(q["n"], "50")
    }

    // MARK: commits

    func testCommitsWritersRepo() throws {
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        reply("/commits", #"{"commits":[],"id":"01234567-89ab-cdef-0123-456789abcdef","name":"card","project":"/p","uncommitted":[]}"#)
        let c = try blocking { try await api.commits(id: id) }
        XCTAssertEqual(c.name, "card")
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["id"], id.uuidString)
        reply("/writers", #"{"files":[],"path":"/p","repo":"/p"}"#)
        _ = try blocking { try await api.writers(path: "/p") }
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["path"], "/p")
        reply("/repo", #"{"commits":[],"repo":"/p"}"#)
        _ = try blocking { try await api.repo(path: "/p", limit: 10) }
        let q = query(of: StubProtocol.seen.last!)
        XCTAssertEqual(q["limit"], "10")
        XCTAssertNil(q["sha"])
        _ = try blocking { try await api.repo(path: "/p", sha: "abc") }
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["sha"], "abc")
    }

    // MARK: archive, ask

    func testArchiveAndRestore() throws {
        let api = self.api!
        let pid = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        reply("/archive", #"[{"active":-1,"agent":"claude","cwd":"/p","id":"u1","name":"card","prompt":"fix","removed":60,"tokens":100}]"#)
        let rows = try blocking { try await api.archive(projectId: pid) }
        XCTAssertEqual(rows.first?.name, "card")
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["projectId"], pid.uuidString)
        reply("/archive/restore", #"{"action":"restored","id":"u1","name":"card","ok":true}"#)
        let r = try blocking { try await api.archiveRestore(id: pid) }
        XCTAssertEqual(r, RestoreReply(ok: true, action: "restored", id: "u1", name: "card"))
        reply("/restore", #"{"ok":true}"#)
        XCTAssertEqual(try blocking { try await api.restore(sid: "s1") }, RestoreReply(ok: true))
        XCTAssertEqual(query(of: StubProtocol.seen.last!)["sid"], "s1")
    }

    func testAskReturnsPlainTextWithALongTimeout() throws {
        let api = self.api!
        reply("/ask", "the answer")
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let a = try blocking { try await api.ask(id: id, q: "what happened?") }
        XCTAssertEqual(a, "the answer")
        let req = StubProtocol.seen.last!
        XCTAssertEqual(query(of: req)["q"], "what happened?")
        XCTAssertEqual(req.timeoutInterval, 120)
    }
}
