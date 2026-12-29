import Foundation
import FleetViewClient

/// The wire types in FleetViewClient are what the server encodes `/state` with and what the iPhone
/// app decodes it with. What has to hold: a server's JSON goes through them without losing or
/// inventing a key (or the web page and the ETags see something new), and an older server's JSON —
/// fields missing that were added later — still decodes.
final class WireTests: XCTestCase {

    /// A /state with every field present, one card with every Optional left out.
    static let full = #"""
    {"api":1,"askGeo":false,"clusters":[{"id":"c1","name":"Cluster"}],"dark":true,"fleetTriggers":2,
     "fleetTriggersRunning":1,
     "machine":{"host":"studio","id":"0123456789abcdef","lan":"192.168.1.9","name":"Studio","port":8080,
                "tailscale":"100.101.7.23"},
     "needs":1,"notes":[{"id":"n1","text":"/compact"}],
     "pm":{"id":"t9","projectId":"p1","status":"idle"},
     "projects":[{"history":3,"id":"p1","name":"FleetView","path":"/Users/x/FleetView"},
                 {"id":"p2","name":"Other","path":"/Users/x/Other"}],
     "remoteHint":"","remoteOK":true,"seed":"#3366ff",
     "terminals":[
      {"agent":"claude","canOpen":true,"clusterId":"c1","cut":"half a prompt","cwd":"/Users/x/FleetView",
       "done":false,"finished":-1,"id":"t1","idle":12,"lastRun":30,"name":"one","pmw":true,
       "projectId":"p1","prompt":"fix it","running":5,"status":"working","statusLabel":"running",
       "tokens":1234,"transcript":"/Users/x/.claude/projects/a/b.jsonl","trig":2,"trigTimed":1,
       "window":"open"},
      {"agent":"","canOpen":false,"cwd":"/","done":true,"finished":-1,"id":"t2","idle":-1,"lastRun":-1,
       "name":"two","projectId":"p2","prompt":"","running":-1,"status":"closed","statusLabel":"closed",
       "tokens":0,"window":"none"}],
     "working":1}
    """#

    func testFullStateRoundTripsWithoutLosingAKey() throws {
        try Self.assertRoundTrips(Data(Self.full.utf8))
    }

    func testStateFromAnOlderServerDecodes() throws {
        // Before machine, seed, pm, api and a project's history existed.
        let old = #"""
        {"askGeo":false,"clusters":[],"dark":false,"fleetTriggers":0,"fleetTriggersRunning":0,"needs":0,
         "notes":[],"projects":[{"id":"p1","name":"A","path":"/a"}],"remoteHint":"brew install ttyd",
         "remoteOK":false,"terminals":[],"working":0}
        """#
        let snap = try JSONDecoder().decode(WebSnapshot.self, from: Data(old.utf8))
        XCTAssertNil(snap.machine)
        XCTAssertNil(snap.api)
        XCTAssertNil(snap.projects[0].history)
    }

    func testPingNamesTheMachineAndAnOlderPingStillDecodes() throws {
        let now = try JSONDecoder().decode(PingReply.self,
            from: Data(#"{"scope":"tailscale","node":"phone","direct":true,"id":"0123456789abcdef","api":1}"#.utf8))
        XCTAssertEqual(now, PingReply(scope: "tailscale", node: "phone", direct: true, id: "0123456789abcdef", api: 1))
        let old = try JSONDecoder().decode(PingReply.self, from: Data(#"{"scope":"lan"}"#.utf8))
        XCTAssertNil(old.id)
    }

    /// A real board, when one is given: `FV_WIRE_STATE=<file> swift run FleetViewAuditTests`.
    /// A synthetic fixture only proves the fields someone remembered to put in it; this proves the
    /// fields a running FleetView actually sends. Skipped (passes) without the variable — the file
    /// holds the user's cards and is never committed.
    func testARealStateRoundTripsWhenGiven() throws {
        guard let path = ProcessInfo.processInfo.environment["FV_WIRE_STATE"] else { return }
        try Self.assertRoundTrips(try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    static func assertRoundTrips(_ json: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let snap = try JSONDecoder().decode(WebSnapshot.self, from: json)
        let again = try JSONEncoder().encode(snap)
        // Compared as parsed objects: JSONEncoder's key order is not stable between calls, so bytes
        // would differ for nothing. NSDictionary equality is deep and order-free.
        let a = try JSONSerialization.jsonObject(with: json) as? NSDictionary
        let b = try JSONSerialization.jsonObject(with: again) as? NSDictionary
        XCTAssertNotNil(a, file: file, line: line)
        XCTAssertEqual(a, b, "re-encoding changed the JSON", file: file, line: line)
    }
}
