import FleetViewTerm
import Foundation

/// The /term PTY bridge, driven against a SCRATCH tmux socket (`fv-test-<pid>`) that the test creates
/// and kills itself. The production `fleetview` socket is never touched from a test — the socket name
/// is asserted below. Everything skips (passes) when no tmux is installed.
final class TermBridgeTests: XCTestCase {
    private var tmux: String?
    private var socket: String!

    override func setUp() {
        for p in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux", "/bin/tmux"]
            where FileManager.default.isExecutableFile(atPath: p) { tmux = p; break }
        if tmux == nil {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/which")
            probe.arguments = ["tmux"]
            let pipe = Pipe()
            probe.standardOutput = pipe
            if (try? probe.run()) != nil {
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                probe.waitUntilExit()
                let found = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !found.isEmpty { tmux = found }
            }
        }
        socket = "fv-test-\(ProcessInfo.processInfo.processIdentifier)"
        // Hard rule: a test must never point anything at the production socket.
        precondition(socket != "fleetview" && socket.hasPrefix("fv-test-"))
    }

    override func tearDown() {
        if let tmux, let socket { Self.run(tmux, ["-L", socket, "kill-server"]) }
        tmux = nil
    }

    /// Run a command, returning (exit status, stdout+stderr).
    @discardableResult
    private static func run(_ exe: String, _ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        guard (try? p.run()) != nil else { return (-1, "could not run \(exe)") }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        return (p.terminationStatus, out)
    }

    private func waitFor(_ timeout: TimeInterval = 8, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            usleep(20_000)
        }
        return cond()
    }

    // MARK: - The argv, pinned

    func testAttachArgs() {
        let base = ["-L", "sock", "-u", "attach"]
        let takeover = TermBridge.attachArgs(tmuxPath: tmux ?? "/nonexistent/tmux", socket: "sock",
                                             session: "fv_x", takeover: true)
        XCTAssertEqual(takeover, base + ["-t", "fv_x"])
        // Without takeover the ignore-size flag is added when (and only when) the tmux supports it.
        let watch = TermBridge.attachArgs(tmuxPath: tmux ?? "/nonexistent/tmux", socket: "sock",
                                          session: "fv_x", takeover: false)
        if let tmux, TermBridge.supportsIgnoreSizeFlag(tmux) {
            XCTAssertEqual(watch, base + ["-f", "ignore-size", "-t", "fv_x"])
        } else {
            XCTAssertEqual(watch, base + ["-t", "fv_x"])
        }
    }

    func testTheIgnoreSizeFlagCheckParsesVersions() throws {
        // Fake tmux binaries that only answer -V: the flag exists on attach from tmux 3.2 on, and an
        // unparsable answer omits it (the safe direction — a known flag an old tmux rejects would
        // fail the whole attach).
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fv-tmux-probe-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func fake(_ name: String, _ versionLine: String) -> String {
            let path = dir.appendingPathComponent(name).path
            try! ("#!/bin/sh\necho '\(versionLine)'\n").write(toFile: path, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(fake("t32", "tmux 3.2")))
        XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(fake("t38", "tmux 3.8")))
        XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(fake("t40", "tmux 4.0")))
        XCTAssertFalse(TermBridge.supportsIgnoreSizeFlag(fake("t31", "tmux 3.1a")))
        XCTAssertFalse(TermBridge.supportsIgnoreSizeFlag(fake("t30", "tmux 3.0")))
        XCTAssertFalse(TermBridge.supportsIgnoreSizeFlag(fake("tnext", "tmux next-3.9")))
        XCTAssertFalse(TermBridge.supportsIgnoreSizeFlag("/nonexistent/tmux"))
        // The installed tmux here is 3.8, whose man page documents `attach -f ignore-size`.
        if let tmux { XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(tmux)) }
    }

    func testTheVersionProbeIsCachedPerPath() throws {
        // A fake tmux that records every invocation: the verdict is probed once per binary path,
        // not once per /term attach — the probe is a synchronous Process on the server's
        // connection queue, which is what the cache is for.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fv-tmux-cache-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func countingFake(_ name: String, _ versionLine: String) -> (path: String, countFile: URL) {
            let countFile = dir.appendingPathComponent("\(name).count")
            let path = dir.appendingPathComponent(name).path
            try! ("#!/bin/sh\necho x >> '\(countFile.path)'\necho '\(versionLine)'\n")
                .write(toFile: path, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return (path, countFile)
        }
        func probes(_ countFile: URL) -> Int {
            ((try? String(contentsOf: countFile, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        let a = countingFake("a", "tmux 3.8")
        XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(a.path))
        XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(a.path))
        XCTAssertTrue(TermBridge.supportsIgnoreSizeFlag(a.path))
        XCTAssertEqual(probes(a.countFile), 1, "the same path is probed once, however often it is asked")
        let b = countingFake("b", "tmux 3.1a")
        XCTAssertFalse(TermBridge.supportsIgnoreSizeFlag(b.path))
        XCTAssertFalse(TermBridge.supportsIgnoreSizeFlag(b.path))
        XCTAssertEqual(probes(b.countFile), 1, "each path gets its own probe, and its own verdict")
        XCTAssertEqual(probes(a.countFile), 1)
    }

    // MARK: - Against a scratch socket

    /// Spawn a scratch session, attach through the bridge, type into it, resize it, prove a second
    /// watch-only client cannot resize the desktop's window, close both, and prove the session
    /// survived — closing a bridge kills only its own attach client.
    func testAttachTypeResizeCloseAndTheSessionSurvives() throws {
        guard let tmux else { return }   // no tmux installed: skipped
        let sock = socket!
        // A scratch server with the same options FV.tmuxConf sets for production: window-size
        // latest (the most recent client sets the window), destroy-unattached off (the session is
        // the server's, not any client's), and no status line so the window is exactly the client
        // size, which makes the resize assertions exact.
        var (st, out) = Self.run(tmux, ["-L", sock, "new-session", "-d", "-s", "t", "-x", "100", "-y", "30", "cat"])
        XCTAssertEqual(st, 0, out)
        Self.run(tmux, ["-L", sock, "set-option", "-g", "window-size", "latest"])
        Self.run(tmux, ["-L", sock, "set-option", "-t", "t", "destroy-unattached", "off"])
        Self.run(tmux, ["-L", sock, "set-option", "-t", "t", "status", "off"])
        defer { Self.run(tmux, ["-L", sock, "kill-server"]) }

        func windowSize() -> String {
            let (s, o) = Self.run(tmux, ["-L", sock, "display-message", "-p", "-t", "t",
                                         #"#{window_width}x#{window_height}"#])
            XCTAssertEqual(s, 0, o)
            return o.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        XCTAssertEqual(windowSize(), "100x30")

        // Bridge 1 takes over (takeover=1 drops the ignore-size flag) and owns the size.
        // The output buffer is a small @unchecked Sendable box: the callbacks are @Sendable and the
        // lock serializes every touch.
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
            func text() -> String { lock.lock(); defer { lock.unlock() }
                return String(data: data, encoding: .utf8) ?? "" }
        }
        let output = Box()
        let exit1 = DispatchSemaphore(value: 0)
        let b1 = TermBridge(tmuxPath: tmux, socket: sock, session: "t", takeover: true,
                            onOutput: { output.append($0) },
                            onExit: { _ in exit1.signal() })
        XCTAssertTrue(b1.start(cols: 100, rows: 30))
        XCTAssertTrue(waitFor { !output.text().isEmpty }, "the attach drew nothing")

        // Keys go in as raw PTY bytes; `cat` echoes them back out.
        b1.write(Data("hello fleetview\n".utf8))
        XCTAssertTrue(waitFor { output.text().contains("hello fleetview") },
                      "the typed line never came back")

        // A text-frame resize lands as TIOCSWINSZ: the window follows the taking-over client.
        b1.resize(cols: 60, rows: 20)
        XCTAssertTrue(waitFor { windowSize() == "60x20" }, "resize did not reach the window: \(windowSize())")

        // Bridge 2 only watches (no takeover ⇒ -f ignore-size): its size must not touch the window.
        let exit2 = DispatchSemaphore(value: 0)
        let b2 = TermBridge(tmuxPath: tmux, socket: sock, session: "t", takeover: false,
                            onOutput: { _ in }, onExit: { _ in exit2.signal() })
        XCTAssertTrue(b2.start(cols: 50, rows: 15))
        usleep(500_000)
        XCTAssertEqual(windowSize(), "60x20", "a watch-only client resized the window")

        // Closing a bridge kills only that attach client; the session is owned by the tmux server
        // (destroy-unattached off), so it survives.
        b2.close()
        XCTAssertEqual(exit2.wait(timeout: .now() + 8), .success, "the second attach did not exit")
        let (hs1, hs1out) = Self.run(tmux, ["-L", sock, "has-session", "-t", "t"])
        XCTAssertEqual(hs1, 0, hs1out)
        let (cl1, cl1out) = Self.run(tmux, ["-L", sock, "list-clients", "-t", "t"])
        XCTAssertEqual(cl1, 0, cl1out)
        XCTAssertFalse(cl1out.contains("50x15"), "the closed watch-only client is still listed: \(cl1out)")

        b1.close()
        XCTAssertEqual(exit1.wait(timeout: .now() + 8), .success, "the first attach did not exit")
        let (hs2, hs2out) = Self.run(tmux, ["-L", sock, "has-session", "-t", "t"])
        XCTAssertEqual(hs2, 0, hs2out)
        let (cl2, cl2out) = Self.run(tmux, ["-L", sock, "list-clients", "-t", "t"])
        XCTAssertEqual(cl2, 0, cl2out)
        XCTAssertEqual(cl2out.trimmingCharacters(in: .whitespacesAndNewlines), "", "clients remain after both bridges closed")
        // The session still runs `cat`: one more client can attach to it.
        let (st2, out2) = Self.run(tmux, ["-L", sock, "new-window", "-t", "t", "-d", "echo still-alive"])
        XCTAssertEqual(st2, 0, out2)
    }

    /// A bridge against a session that does not exist fails cleanly: start() spawns the attach, the
    /// attach exits at once, and onExit fires — the server's /term route checks has-session first,
    /// this is the backstop.
    func testAttachToAMissingSessionExits() throws {
        guard let tmux else { return }
        let sock = socket!
        let (st, out) = Self.run(tmux, ["-L", sock, "new-session", "-d", "-s", "keep", "cat"])
        XCTAssertEqual(st, 0, out)
        defer { Self.run(tmux, ["-L", sock, "kill-server"]) }

        let exit = DispatchSemaphore(value: 0)
        let bridge = TermBridge(tmuxPath: tmux, socket: sock, session: "no-such-session",
                                onOutput: { _ in }, onExit: { _ in exit.signal() })
        _ = bridge.start(cols: 80, rows: 24)
        XCTAssertEqual(exit.wait(timeout: .now() + 8), .success, "attach to a dead session never exited")
        bridge.close()
        let (hs, hsOut) = Self.run(tmux, ["-L", sock, "has-session", "-t", "keep"])
        XCTAssertEqual(hs, 0, hsOut)
    }
}
