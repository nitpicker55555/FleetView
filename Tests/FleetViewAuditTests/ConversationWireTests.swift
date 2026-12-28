import FleetViewClient
import Foundation

/// The exact bytes the server puts on the wire for /conversation-shaped payloads and /state, pinned
/// BEFORE the conversation wire types moved out of the server into FleetViewClient. The move had to
/// be verbatim: the server encodes with a sorted-keys encoder and the chat's ETag is taken over
/// exactly these bytes, so a renamed property, a changed type, or a different escaping would change
/// every ETag on the LAN. These literals were captured from the old encoder; encoding the moved
/// types must reproduce them byte for byte (JSONEncoder's default escaping of "/" included).
final class ConversationWireTests: XCTestCase {

    private static func sorted() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    /// A /conversation answer with every field of ConvInfo and both message shapes present.
    static let pinnedRich = #"{"info":{"anchor":12345.5,"branches":1,"contextTokens":42000,"contextWindow":200000,"model":"claude-sonnet-4-5","more":true,"options":[{"label":"Yes","n":"1"},{"label":"No","n":"2"}],"pendingText":"run tests","pendingTool":"Bash","permissionMode":"bypassPermissions","question":"Allow?","reset":false,"session":"abc-123","shared":2,"shell":false,"status":"needsYou"},"messages":[{"at":12345.5,"cat":"edit","detail":"{\"file_path\":\"src\/a.swift\"}","edits":[{"new":"let a = 2","old":"let a = 1"}],"file":"src\/a.swift","images":[{"at":12345,"mime":"image\/png","n":0}],"kind":"tool","lazy":true,"ok":true,"output":"ok","pending":false,"queued":false,"role":"tool","stat":[3,1],"sub":false,"text":"Edit src\/a.swift","tool":"Edit","ts":"2026-12-25T10:00:00.000Z"},{"kind":"compact","pending":true,"queued":true,"role":"system","sub":false,"text":"summary","tokens":180000,"trigger":"auto"}]}"#
    /// A shell card's answer: the non-Optional ConvInfo fields, empty messages, no paging fields.
    static let pinnedShell = #"{"info":{"branches":0,"contextTokens":0,"contextWindow":0,"options":[],"shared":0,"shell":true,"status":"shell"},"messages":[]}"#
    /// The prompts=1 answer.
    static let pinnedPrompts = #"{"prompts":[{"at":10,"text":"hi","ts":"2026-12-25T10:00:00.000Z"}],"session":"s1"}"#
    /// WireTests.full decoded as WebSnapshot and re-encoded with sorted keys: the /state ETag input.
    static let pinnedState = ##"{"api":1,"askGeo":false,"clusters":[{"id":"c1","name":"Cluster"}],"dark":true,"fleetTriggers":2,"fleetTriggersRunning":1,"machine":{"host":"studio","id":"0123456789abcdef","lan":"192.168.1.9","name":"Studio","port":8080,"tailscale":"100.101.7.23"},"needs":1,"notes":[{"id":"n1","text":"\/compact"}],"pm":{"id":"t9","projectId":"p1","status":"idle"},"projects":[{"history":3,"id":"p1","name":"FleetView","path":"\/Users\/x\/FleetView"},{"id":"p2","name":"Other","path":"\/Users\/x\/Other"}],"remoteHint":"","remoteOK":true,"seed":"#3366ff","terminals":[{"agent":"claude","canOpen":true,"clusterId":"c1","cut":"half a prompt","cwd":"\/Users\/x\/FleetView","done":false,"finished":-1,"id":"t1","idle":12,"lastRun":30,"name":"one","pmw":true,"projectId":"p1","prompt":"fix it","running":5,"status":"working","statusLabel":"running","tokens":1234,"transcript":"\/Users\/x\/.claude\/projects\/a\/b.jsonl","trig":2,"trigTimed":1,"window":"open"},{"agent":"","canOpen":false,"cwd":"\/","done":true,"finished":-1,"id":"t2","idle":-1,"lastRun":-1,"name":"two","projectId":"p2","prompt":"","running":-1,"status":"closed","statusLabel":"closed","tokens":0,"window":"none"}],"working":1}"##

    static func richResult() -> ConvResult {
        ConvResult(messages: [
            ConvMsg(role: "tool", kind: "tool", text: "Edit src/a.swift", tool: "Edit", cat: "edit",
                    detail: #"{"file_path":"src/a.swift"}"#,
                    output: "ok", ok: true, ts: "2026-12-25T10:00:00.000Z",
                    file: "src/a.swift", edits: [ConvEdit(old: "let a = 1", new: "let a = 2")],
                    pending: false, queued: false, at: 12345.5,
                    images: [ConvImage(at: 12345, n: 0, mime: "image/png")],
                    lazy: true, stat: [3, 1]),
            ConvMsg(role: "system", kind: "compact", text: "summary",
                    pending: true, queued: true, trigger: "auto", tokens: 180000),
        ], info: ConvInfo(model: "claude-sonnet-4-5", permissionMode: "bypassPermissions",
                          contextTokens: 42000, contextWindow: 200000, status: "needsYou",
                          shared: 2, branches: 1, session: "abc-123",
                          pendingTool: "Bash", pendingText: "run tests", question: "Allow?",
                          options: [ConvOption(n: "1", label: "Yes"), ConvOption(n: "2", label: "No")],
                          more: true, anchor: 12345.5, reset: false))
    }

    func testRichConversationEncodesToThePinnedBytes() throws {
        let data = try Self.sorted().encode(Self.richResult())
        XCTAssertEqual(String(decoding: data, as: UTF8.self), Self.pinnedRich)
    }

    func testShellConversationEncodesToThePinnedBytes() throws {
        let result = ConvResult(messages: [], info: ConvInfo(status: "shell", shell: true))
        let data = try Self.sorted().encode(result)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), Self.pinnedShell)
    }

    func testPromptsEncodeToThePinnedBytes() throws {
        let p = ConvPrompts(prompts: [ConvPrompt(at: 10, text: "hi", ts: "2026-12-25T10:00:00.000Z")],
                           session: "s1")
        let data = try Self.sorted().encode(p)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), Self.pinnedPrompts)
    }

    func testStateEncodesToThePinnedBytes() throws {
        let snap = try JSONDecoder().decode(WebSnapshot.self, from: Data(WireTests.full.utf8))
        let data = try Self.sorted().encode(snap)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), Self.pinnedState)
    }

    func testPinnedPayloadsDecodeAndReencodeIdentically() throws {
        for pinned in [Self.pinnedRich, Self.pinnedShell] {
            let value = try JSONDecoder().decode(ConvResult.self, from: Data(pinned.utf8))
            let again = try Self.sorted().encode(value)
            XCTAssertEqual(String(decoding: again, as: UTF8.self), pinned)
        }
        let prompts = try JSONDecoder().decode(ConvPrompts.self, from: Data(Self.pinnedPrompts.utf8))
        let again = try Self.sorted().encode(prompts)
        XCTAssertEqual(String(decoding: again, as: UTF8.self), Self.pinnedPrompts)
        let state = try JSONDecoder().decode(WebSnapshot.self, from: Data(Self.pinnedState.utf8))
        XCTAssertEqual(String(decoding: try Self.sorted().encode(state), as: UTF8.self), Self.pinnedState)
    }

    func testAPartialAnswerStillDecodes() throws {
        // The paging fields (more/anchor/reset) are Optional: an older FleetView without them
        // answers, and the app still reads it.
        let old = Data(#"{"info":{"branches":0,"contextTokens":0,"contextWindow":0,"options":[],"shared":0,"shell":true,"status":"shell"},"messages":[]}"#.utf8)
        let value = try JSONDecoder().decode(ConvResult.self, from: old)
        XCTAssertNil(value.info.more)
        XCTAssertNil(value.info.anchor)
        XCTAssertNil(value.info.reset)
    }

    func testTypeReplyShapes() throws {
        let enc = Self.sorted()
        // The plain wait answer: exactly these bytes.
        XCTAssertEqual(String(decoding: try enc.encode(TypeReply(ok: true, submit: .submitted)), as: UTF8.self),
                       #"{"ok":true,"submit":"submitted"}"#)
        // A retried send (same nonce) adds repeat; an older server's bare {"ok":true} decodes too.
        let retried = try JSONDecoder().decode(TypeReply.self, from: Data(#"{"ok":true,"repeat":true,"submit":"stuck"}"#.utf8))
        XCTAssertEqual(retried, TypeReply(ok: true, submit: .stuck, repeat: true))
        let old = try JSONDecoder().decode(TypeReply.self, from: Data(#"{"ok":true}"#.utf8))
        XCTAssertEqual(old, TypeReply(ok: true))
        XCTAssertEqual(TypeOutcome.allCases.map { $0.rawValue }, ["typed", "sent", "submitted", "stuck", "superseded"])
    }

    /// A real /conversation, when one is given: FV_WIRE_CONV=<file> swift run FleetViewAuditTests.
    /// Skipped (passes) without the variable, like WireTests' FV_WIRE_STATE.
    func testARealConversationRoundTripsWhenGiven() throws {
        guard let path = ProcessInfo.processInfo.environment["FV_WIRE_CONV"] else { return }
        let json = try Data(contentsOf: URL(fileURLWithPath: path))
        let value = try JSONDecoder().decode(ConvResult.self, from: json)
        let again = try Self.sorted().encode(value)
        let a = try JSONSerialization.jsonObject(with: json) as? NSDictionary
        let b = try JSONSerialization.jsonObject(with: again) as? NSDictionary
        XCTAssertEqual(a, b, "re-encoding changed the JSON")
    }

    /// The moved types against REAL data: the prompts actually typed on this Mac, from a copy of
    /// its state.json (FV_WIRE_STATECOPY=<copy of ~/.fleetview/state.json>; the copy is
    /// persisted-state shaped, not /state shaped, so WireTests' FV_WIRE_STATE is a different
    /// variable — this one feeds the terminals' lastPrompt texts through ConvMsg). Skipped
    /// (passes) without the variable.
    func testRealPromptTextRoundTripsThroughConvMsg() throws {
        guard let path = ProcessInfo.processInfo.environment["FV_WIRE_STATECOPY"] else { return }
        let json = try Data(contentsOf: URL(fileURLWithPath: path))
        let obj = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        let terminals = obj?["terminals"] as? [[String: Any]] ?? []
        let prompts = terminals.compactMap { $0["lastPrompt"] as? String }.filter { !$0.isEmpty }
        XCTAssertGreaterThan(prompts.count, 0, "the real state.json has no prompt text to exercise")
        let result = ConvResult(messages: prompts.map { ConvMsg(role: "user", kind: "text", text: $0) },
                                info: ConvInfo(status: "working"))
        let data = try Self.sorted().encode(result)
        let back = try JSONDecoder().decode(ConvResult.self, from: data)
        XCTAssertEqual(back.messages.map(\.text), prompts)
        // And byte-identical after a decode/encode cycle: the ETag input is stable.
        XCTAssertEqual(String(decoding: try Self.sorted().encode(back), as: UTF8.self),
                       String(decoding: data, as: UTF8.self))
    }
}
