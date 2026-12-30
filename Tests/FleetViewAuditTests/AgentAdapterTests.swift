import FleetViewAgents
import Foundation

/// The adapters in this repository, held to the rules in Adapters/README.md. A pull request that adds
/// one needs no test of its own: it is picked up here, with any screens it brought along.
final class ShippedAdapterTests: XCTestCase {
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let catalog = AgentCatalog.load(shipped: repo.appendingPathComponent("Adapters"), users: nil)

    func testEveryAdapterIsSound() {
        for p in Self.catalog.problems { XCTFail("\((p.path as NSString).lastPathComponent): \(p.text)") }
    }

    /// The guide's own examples, which are what people start from.
    func testTheGuidesExamplesAreSound() throws {
        let guide = try String(contentsOf: Self.repo.appendingPathComponent("Adapters/README.md"), encoding: .utf8)
        var blocks: [String] = [], open: [String]?
        for line in guide.components(separatedBy: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s == "```json" { open = [] } else if s == "```", let o = open { blocks.append(o.joined(separator: "\n")); open = nil } else { open?.append(line) }
        }
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(AgentAdapter.read(Data(blocks[0].utf8)).problems, [])
        let read = AgentAdapter.read(Data("{\"schema\":1,\"id\":\"m\",\"name\":\"M\",\"commands\":[\"m\"],\(blocks[1])}".utf8))
        XCTAssertEqual(read.problems, [])
        XCTAssertEqual(read.adapter?.screen?.state(of: "  Allow this command? [y/n] \n").state, .blocked)
        XCTAssertEqual(read.adapter?.screen?.state(of: "  ⠙ thinking (esc to interrupt)\n").state, .working)
    }

    /// `Tests/AdapterScreens/<id>/<state>-<what>.txt`: a screen, and what it must be read as.
    func testScreensReadAsTheirNamesSay() throws {
        let root = Self.repo.appendingPathComponent("Tests/AdapterScreens")
        let fm = FileManager.default
        for id in try fm.contentsOfDirectory(atPath: root.path).sorted() where !id.hasPrefix(".") && !id.hasSuffix(".md") {
            guard let screen = Self.catalog[id]?.screen else { XCTFail("AdapterScreens/\(id): no adapter \(id) with \"screen\""); continue }
            for file in try fm.contentsOfDirectory(atPath: root.appendingPathComponent(id).path).sorted() where file.hasSuffix(".txt") {
                let wanted = String(file.prefix { $0 != "-" && $0 != "." })
                let read = screen.state(of: try String(contentsOf: root.appendingPathComponent("\(id)/\(file)"), encoding: .utf8))
                XCTAssertEqual(read.state.rawValue, wanted, "\(id)/\(file), by rule \(read.rule ?? "none")")
            }
        }
        // Rules nobody can check are rules nobody dares to change.
        for (id, e) in Self.catalog.entries where e.adapter.screen != nil {
            XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(id).path), "\(id) reads the screen but has no Tests/AdapterScreens/\(id)")
        }
    }
}

final class AgentAdapterTests: FileTestCase {
    private func problems(_ json: String) -> [String] { AgentAdapter.read(Data(json.utf8)).problems }

    func testAMinimalAdapter() throws {
        let (a, wrong) = AgentAdapter.read(Data(#"{"schema":1,"id":"kite","name":"Kite","commands":["kite"],"reports":"fleetview"}"#.utf8))
        XCTAssertEqual(wrong, [])
        XCTAssertEqual(a?.reports, .fleetview)
        XCTAssertNil(a?.resumeArgv(session: "1", cwd: "/x"))
    }

    func testMistakesAreNamedAllAtOnce() {
        let wrong = problems(#"""
        {"schema":1,"id":"Kite!","name":"","commands":["/usr/bin/kite","python","claude"],"comands":[],
         "screen":{"working":["(", ".*"],"line":3},"resume":["kite","--at={dir}"],"fork":["kite","fork"],
         "color":{"light":"red","dark":"#000000"}}
        """#).joined(separator: "\n")
        for part in ["unknown key \"comands\"", "unknown key \"screen.line\"", "\"id\" must be", "\"name\" must be",
                     "\"/usr/bin/kite\" must be one plain word", "\"python\" runs all sorts", "\"claude\" belongs to",
                     "\"(\" is not a regular expression", "\".*\" matches an empty screen", "only {session} and {cwd}",
                     "\"fork\" must name the {session}", "\"red\" must be #RRGGBB"] {
            XCTAssertTrue(wrong.contains(part), "no word of: \(part)\n\(wrong)")
        }
        XCTAssertEqual(problems(#"{"schema":1,"id":"k","name":"K","commands":["k"]}"#).count, 1)          // nothing says its state
        XCTAssertEqual(problems(#"{"schema":1,"id":"k","commands":["k"]}"#), ["\"name\" is missing"])
        XCTAssertEqual(problems(#"{"schema":9,"shape":"of things to come"}"#), ["schema 9 is newer than this FleetView reads (1)"])
        XCTAssertTrue(problems("{").first?.hasPrefix("not valid JSON") == true)
    }

    func testTemplates() {
        let a = AgentAdapter.read(Data(#"""
        {"schema":1,"id":"k","name":"K","commands":["k"],"reports":"herdr",
         "resume":["k","--in={cwd}","--session={session}"],"fork":["k","fork","{session}"]}
        """#.utf8)).adapter
        XCTAssertEqual(a?.resumeArgv(session: "s1", cwd: "/a b/{session}"), ["k", "--in=/a b/{session}", "--session=s1"])
        XCTAssertNil(a?.resumeArgv(session: nil, cwd: "/a"))
        XCTAssertEqual(a?.forkArgv(session: "s1", cwd: "/a"), ["k", "fork", "s1"])
    }

    func testIcons() {
        let ring = "M12 2a10 10 0 100 20 10 10 0 000-20zm0 4a6 6 0 110 12 6 6 0 010-12Z"     // flags run together
        XCTAssertNil(AgentIcon.problem(with: ring))
        XCTAssertNil(AgentIcon.problem(with: "M3,3 21 3V21H3z M6-1e-1.5.5L.5.5"))
        func why(_ d: String) -> String { AgentIcon.problem(with: d) ?? "accepted" }
        XCTAssertEqual(why("M0 0H512V512H0z"), "reaches from 0 to 512; it must be drawn on a 24×24 grid")
        XCTAssertEqual(why("M0 0H16V16H0z"), "only reaches 16 of the 24×24 grid; scale it up")
        XCTAssertEqual(why(#"M0 0H24"/><script>"#), "is not SVG path data: cannot read it at character 8 (\"\"/><script>\")")
        for d in ["", " ", "L1 1", "M1", "M1 1 L2", "M1 1a1 1 0 2 0 1 1", "M1 1 url(#x)", "<path d='M0 0H24'/>"] {
            XCTAssertTrue(why(d).hasPrefix("is not SVG path data"), "\(d): \(why(d))")
        }
        XCTAssertTrue(why("M0 0" + String(repeating: "H24", count: 900)).hasPrefix("is over 2048"))
        let (a, wrong) = AgentAdapter.read(Data(#"{"schema":1,"id":"k","name":"K","commands":["k"],"reports":"herdr","icon":"M0 0H24V24z"}"#.utf8))
        XCTAssertEqual(wrong, [])
        XCTAssertEqual(a?.icon, "M0 0H24V24z")
    }

    func testTheUsersOwnWinsAndABadFileCostsOnlyItself() {
        let users = dir + "/users", shipped = dir + "/shipped"
        for d in [users, shipped] { try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true) }
        func adapter(_ id: String, _ name: String, _ command: String) -> String {
            #"{"schema":1,"id":"\#(id)","name":"\#(name)","commands":["\#(command)"],"reports":"herdr"}"#
        }
        _ = write("shipped/kite.json", adapter("kite", "Shipped", "kite"))
        _ = write("shipped/owl.json", adapter("owl", "Owl", "owl"))
        _ = write("users/kite.json", adapter("kite", "Mine", "kite2"))
        _ = write("users/broken.json", "{")
        _ = write("users/other.json", adapter("elsewhere", "X", "x"))
        _ = write("users/thief.json", adapter("thief", "Thief", "kite2"))
        let c = AgentCatalog.load(shipped: URL(fileURLWithPath: shipped), users: URL(fileURLWithPath: users))
        XCTAssertEqual(c.entries.keys.sorted(), ["kite", "owl", "thief"])
        XCTAssertEqual(c.name(of: "kite"), "Mine")
        XCTAssertEqual(c.name(of: "nobody"), "nobody")
        XCTAssertNil(c.launched(by: "kite"))                    // the shipped one is replaced whole
        XCTAssertEqual(c.launched(by: "kite2")?.id, "kite")
        XCTAssertEqual(c.problems.map { ($0.path as NSString).lastPathComponent }, ["broken.json", "other.json", "thief.json"])
        XCTAssertEqual(c.herdrCommands, ["kite2", "kite2", "owl"])
    }

    func testScreens() {
        let s = AgentAdapter.Screen(blocked: ["^ *◆ (input|approval) · "], working: ["^ *[^●◆ ] .* · ctx "], lines: 4)
        func bar(_ status: String) -> String {
            "  › write a.txt hello\n  ✦ done\n────\n  › Ask Kite anything\n────\n  \(status) · manual · proj · ctx unknown\n\n\n"
        }
        XCTAssertEqual(s.state(of: bar("● ready")).state, .idle)
        XCTAssertNil(s.state(of: bar("● ready")).rule)
        XCTAssertEqual(s.state(of: bar("◆ approval")).state, .blocked)
        XCTAssertEqual(s.state(of: bar("⠋ thinking")).state, .working)
        // The same words further up are the conversation, not the status.
        XCTAssertEqual(s.state(of: "  ◆ input · x\n1\n2\n3\n4\n  ● ready · ctx \n").state, .idle)
        XCTAssertEqual(s.state(of: "").state, .idle)
    }
}

final class AgentCommandLineTests: FileTestCase {
    private func start(_ line: String) -> String? {
        AgentCommandLine.launched(by: line, commands: ["kite", "kite-cli"]).map { ([$0.command] + $0.arguments).joined(separator: " ") }
    }

    func testWhatStartsIt() {
        XCTAssertEqual(start("kite-cli --demo"), "kite-cli --demo")
        XCTAssertEqual(start("cd '/a b' && FOO=1 exec ~/bin/kite -s kyoto"), "kite -s kyoto")
        XCTAssertEqual(start("uv run kite --demo"), "kite --demo")
        XCTAssertEqual(start("uv run --project ../x --frozen kite"), "kite")
        XCTAssertEqual(start("npx -y @scope/kite@latest go"), "kite go")
        XCTAssertEqual(start("true; kite 'a && b'"), "kite a && b")
    }

    func testWhatOnlyMentionsIt() {
        for line in ["grep kite README.md", "git commit -m 'kite && kite'", "echo x | tee kite", "uv run pytest kite",
                     "uv sync kite", "cat kite.md", "", "'", "\\"] { XCTAssertNil(start(line), line) }
    }

    func testOneShots() {
        _ = write("kite.json", #"{"schema":1,"id":"kite","name":"Kite","commands":["kite"],"reports":"herdr","oneShot":["login"]}"#)
        let c = AgentCatalog.load(shipped: URL(fileURLWithPath: dir), users: nil)
        XCTAssertEqual(c.launched(by: "uv run kite --demo")?.id, "kite")
        for line in ["kite --version", "kite login"] { XCTAssertNil(c.launched(by: line), line) }
    }

    func testQuoting() throws {
        let argv = ["kite", "--in=/a b/it's", "=ls", "$HOME", "`id`", "!!", "~", "", "中文", "plain-1.2:/x"]
        XCTAssertEqual(AgentCommandLine.line(["kite", "--in=/a/b", "s1"]), "kite --in=/a/b s1")
        // What a shell makes of the line is the only opinion that counts.
        let out = try run("/bin/zsh", ["-fc", "print -rN -- " + AgentCommandLine.line(argv)])
        XCTAssertEqual(out.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }, argv)
    }

    func testWhatIsNeverTyped() {
        XCTAssertNil(AgentCommandLine.problem(with: ["/opt/x y/kite", "a b"]))
        for argv in [[], ["kite", "a\u{1b}[A"], ["kite", "a\rrm -rf /"], ["-kite"], ["./kite"], ["a b"], ["kite", String(repeating: "x", count: 9000)],
                     Array(repeating: "k", count: 65)] {
            XCTAssertNotNil(AgentCommandLine.problem(with: argv), "\(argv.prefix(2))")
        }
    }
}

final class AgentReportTests: FileTestCase {
    private let card = "0F0F0F0F-1111-2222-3333-444444444444"

    private func parse(_ args: [String], card: String? = nil) throws -> AgentReport? {
        try AgentReport.parse(Data(([card ?? self.card] + args).flatMap { Array($0.utf8) + [0] }))
    }

    private func refusal(_ args: [String]) -> String {
        do { _ = try parse(args); return "accepted" } catch { return "\(error)" }
    }

    /// A CLI that already reports to herdr, saying what herdr's own integrations say.
    func testHerdrsDialect() throws {
        let head = ["pane", "report-agent", card, "--source", "kite", "--agent", "kite", "--seq"]
        let tail = ["--agent-session-id=048555a051ba", "--", "kite", "--project=/tmp/proj", "--session=048555a051ba", "--demo"]
        let working = try XCTUnwrap(parse(head + ["1798607850843085000", "--state", "working"] + tail))
        XCTAssertEqual(working.term.uuidString, card)
        XCTAssertEqual(working.agent, "kite")
        XCTAssertEqual(working.state, .working)
        XCTAssertEqual(working.seq, 1_798_607_850_843_085_000)
        XCTAssertEqual(working.session, "048555a051ba")
        XCTAssertEqual(working.resume, ["kite", "--project=/tmp/proj", "--session=048555a051ba", "--demo"])
        let asks = try XCTUnwrap(parse(head + ["1798607927722825000", "--state", "blocked", "--message", "Permission requested"] + tail))
        XCTAssertEqual(asks.state, .blocked)
        XCTAssertEqual(asks.message, "Permission requested")
        let gone = try XCTUnwrap(parse(["pane", "release-agent", card, "--source", "kite", "--agent", "kite", "--seq", "1798607990000000000"]))
        XCTAssertTrue(gone.released)
        XCTAssertNil(gone.state)
    }

    /// Recorded from lumopaw 0.1.0 (`lumopaw-cli --demo`), folder shortened.
    func testLumopawAsRecorded() throws {
        let head = ["pane", "report-agent", card, "--source", "lumopaw", "--agent", "lumopaw", "--seq"]
        let tail = ["--agent-session-id=048555a051ba", "--", "lumopaw-cli", "--project=/tmp/proj", "--session=048555a051ba", "--demo"]
        let working = try XCTUnwrap(parse(head + ["1798607850843085000", "--state", "working"] + tail))
        XCTAssertEqual(working.term.uuidString, card)
        XCTAssertEqual(working.agent, "lumopaw")
        XCTAssertEqual(working.state, .working)
        XCTAssertEqual(working.seq, 1_798_607_850_843_085_000)
        XCTAssertEqual(working.session, "048555a051ba")
        XCTAssertEqual(working.resume, ["lumopaw-cli", "--project=/tmp/proj", "--session=048555a051ba", "--demo"])
        let gone = try XCTUnwrap(parse(["pane", "release-agent", card, "--source", "lumopaw", "--agent", "lumopaw", "--seq", "1798607990000000000"]))
        XCTAssertTrue(gone.released)
        // What its adapter would type is what it asks for itself, without the options of that one start.
        XCTAssertEqual(ShippedAdapterTests.catalog["lumopaw"]?.resumeArgv(session: "048555a051ba", cwd: "/tmp/proj"),
                       working.resume?.filter { $0 != "--demo" })
    }

    func testOurOwnDialect() throws {
        let r = try XCTUnwrap(parse(["report", "--agent", "kite", "--state=working", "--session", "s/1", "--prompt", "two\nlines", "--", "kite", "-r", "s/1"]))
        XCTAssertEqual([r.agent, r.source, r.session, r.prompt], ["kite", "kite", "s/1", "two\nlines"])
        XCTAssertEqual(r.resume, ["kite", "-r", "s/1"])
        XCTAssertNil(r.seq)
        XCTAssertNil(try XCTUnwrap(parse(["report", "--agent", "kite", "--session", "s2"])).state)
        XCTAssertTrue(try XCTUnwrap(parse(["release", "--agent", "kite"])).released)
    }

    func testTheRestOfHerdr() throws {
        XCTAssertNil(try parse(["pane", "report-metadata", card, "--source", "x", "--title", "t"]))
        let r = try XCTUnwrap(parse(["pane", "report-agent", card, "--source", "k", "--agent", "Kiro CLI", "--state", "unknown"]))
        XCTAssertEqual(r.agent, "kiro-cli")
        XCTAssertNil(r.state)
        XCTAssertEqual(try parse(["pane", "report-agent-session", card, "--agent", "k", "--agent-session-id", "9"])?.session, "9")
    }

    func testRefusals() {
        XCTAssertEqual(refusal(["report", "--state", "working"]), "--agent is missing")
        XCTAssertEqual(refusal(["report", "--agent", "k", "--state", "busy"]), "--state \"busy\" is not working, blocked or idle")
        XCTAssertEqual(refusal(["report", "--agent", "k", "--seq", "-1"]), "--seq \"-1\" is not a number")
        XCTAssertEqual(refusal(["report", "--agent"]), "--agent has no value")
        XCTAssertEqual(refusal(["report", "--agent", "k", "--session", "--dangerous"]), "the session id is unusable")
        XCTAssertEqual(refusal(["report", "--agent", "k", "--", "k", "a\nb"]), "the resume command has a control character in it")
        XCTAssertEqual(refusal(["agent", "list"]), "unknown command \"agent\"")
        XCTAssertThrowsError(try parse(["report", "--agent", "k"], card: "w1:p1"))
        XCTAssertThrowsError(try AgentReport.parse(Data("no terminator".utf8)))
        XCTAssertThrowsError(try AgentReport.parse(Data()))
        XCTAssertThrowsError(try AgentReport.parse(Data(repeating: 0, count: AgentReport.maxBytes + 1)))
    }

    /// The script as it is installed, run as a CLI runs it, read back as FleetView reads it.
    func testThroughTheScript() throws {
        let script = write("fleetview-agent", AgentShell.reporter)
        chmod(script, 0o755)
        func dropped() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir + "/.fleetview/events")) ?? []).sorted()
        }
        let prompt = "it's \"quoted\"\n$HOME `id` \\ 中文"
        _ = try run(script, ["report", "--agent", "kite", "--state", "working", "--prompt", prompt], ["HOME": dir, "FLEETVIEW_TERM_ID": card])
        XCTAssertEqual(dropped().count, 1)
        let file = try XCTUnwrap(dropped().first)
        XCTAssertTrue(file.hasSuffix(".agent"), file)
        XCTAssertEqual(try AgentReport.parse(read(dir + "/.fleetview/events/" + file))?.prompt, prompt)

        // A CLI may pass only HOME, PATH and herdr's variables on, so the card is the pane it names.
        _ = try run(script, ["pane", "report-agent", card, "--agent", "kite", "--state", "idle"], ["HOME": dir])
        XCTAssertEqual(dropped().count, 2)
        // Not in a card, or not something it knows: nothing is left behind.
        _ = try run(script, ["report", "--agent", "kite", "--state", "idle"], ["HOME": dir])
        _ = try run(script, ["agent", "list"], ["HOME": dir, "FLEETVIEW_TERM_ID": card])
        XCTAssertEqual(dropped().count, 2)
    }

    /// herdr's variables are there for the CLI that asked for them, and for nothing after it.
    func testTheVariablesComeAndGo() throws {
        let file = write("adapters.zsh", AgentShell.zsh(herdrCommands: ["kite", "kite-cli"]))
        func env(_ line: String, expanded: String = "") throws -> String {
            let body = #"source "$1"; fleetview_adapter_enter "$2" "$3"; print -r -- "$HERDR_ENV|$HERDR_PANE_ID|${HERDR_BIN_PATH#$HOME}"; "#
                + #"/usr/bin/env | grep -c '^HERDR_'; fleetview_adapter_leave; print -r -- "after:$HERDR_ENV$HERDR_PANE_ID$HERDR_BIN_PATH$HERDR_SOCKET_PATH""#
            let out = try run("/bin/zsh", ["-fc", body, "zsh", file, line, expanded], ["HOME": dir, "PATH": "/usr/bin:/bin", "FLEETVIEW_TERM_ID": card])
            return String(decoding: out, as: UTF8.self).split(separator: "\n").joined(separator: " ")
        }
        let on = "1|\(card)|/.fleetview/bin/fleetview-agent 4 after:"
        XCTAssertEqual(try env("kite-cli --demo"), on)
        XCTAssertEqual(try env("cd '/a b' && uv run kite"), on)
        XCTAssertEqual(try env("npx @scope/kite@1.2"), on)
        XCTAssertEqual(try env("k", expanded: "/opt/bin/kite-cli"), on)
        for line in ["claude", "herdr", "ls 'unbalanced", "cat kite.md"] { XCTAssertEqual(try env(line), "|| 0 after:", line) }
    }
}

/// Run a program and hand back what it printed.
private func run(_ path: String, _ args: [String], _ env: [String: String]? = nil) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let env { p.environment = env }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return data
}
