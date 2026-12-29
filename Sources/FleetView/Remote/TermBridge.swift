import Foundation
import Darwin

/// The PTY half of `/term`: one `tmux -L <socket> -u attach [-f ignore-size] -t <session>` running
/// under a pseudo-terminal, so a WebSocket client gets the raw terminal bytes (binary frames both
/// ways) and resizes with TIOCSWINSZ (text frame `{"t":"resize","cols":N,"rows":N}`).
///
/// The socket and session are parameters, never hard-coded: production passes FleetView's own
/// `fleetview` socket, and the tests drive this against a scratch `fv-test-*` socket they create and
/// kill themselves — the production socket is never touched from a test.
///
/// The attach is spawned with `forkpty`, not `Process` on a bare `posix_openpt` slave: the child
/// must have the pty as its CONTROLLING terminal, because TIOCSWINSZ delivers SIGWINCH to the tty's
/// foreground process group and a `Process`-spawned child never becomes one — without the signal
/// the tmux client never notices a resize (verified: a pty without TIOCSCTTY ignores TIOCSWINSZ on
/// the master). forkpty does setsid + TIOCSCTTY; the child branch then only calls execve.
///
/// Closing the bridge kills only the attach CLIENT, never the session: closing the PTY master makes
/// the `tmux attach` process see EOF on its terminal and exit, and the session survives because the
/// tmux server owns it (`destroy-unattached off` in FV.tmuxConf — the same reason quitting FleetView
/// leaves the terminals running). The integration test asserts exactly that with
/// `tmux -L <scratch> has-session` after the bridge is closed.
///
/// All PTY I/O runs on a dedicated serial queue (`readQueue`), never the main actor: the read loop
/// waits in `poll` there with the lock FREE (so a resize/write/close is never queued behind a
/// poll), reads and writes take the lock (the master is non-blocking, so neither can wedge the
/// close path), and the fd is only read under the lock, so a closed fd number can never be reused
/// underneath a late read.
public final class TermBridge: @unchecked Sendable {
    public let session: String
    private let tmuxPath: String
    private let socket: String
    private let takeover: Bool
    private let onOutput: @Sendable (Data) -> Void
    private let onExit: @Sendable (Int32) -> Void

    private let lock = NSLock()
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var closed = false
    private var exitReported = false
    private let readQueue: DispatchQueue

    public init(tmuxPath: String, socket: String, session: String, takeover: Bool = false,
                onOutput: @escaping @Sendable (Data) -> Void,
                onExit: @escaping @Sendable (Int32) -> Void) {
        self.tmuxPath = tmuxPath; self.socket = socket; self.session = session
        self.takeover = takeover; self.onOutput = onOutput; self.onExit = onExit
        self.readQueue = DispatchQueue(label: "fun.puzhen.fleetview.term.\(socket).\(session)")
    }

    /// The argv of the attach, factored out so a test can pin the flags. `-u` forces UTF-8 on this
    /// client (CJK), as the ttyd invocation does; `-f ignore-size` unless `takeover` — with the flag
    /// the phone watches the desktop-sized screen without resizing it (`window-size latest` in
    /// FV.tmuxConf otherwise lets every glance from the phone narrow the desktop window).
    public static func attachArgs(tmuxPath: String, socket: String, session: String,
                                  takeover: Bool) -> [String] {
        var args = ["-L", socket, "-u", "attach"]
        if !takeover, supportsIgnoreSizeFlag(tmuxPath) { args += ["-f", "ignore-size"] }
        args += ["-t", session]
        return args
    }

    /// Whether this tmux's `attach` accepts `-f ignore-size`. Client flags on `attach -f` landed in
    /// tmux 3.2, so the check is `tmux -V` >= 3.2 — a flag an older tmux does not know makes the
    /// whole attach fail, so anything unparsable omits the flag (the safe direction: the phone then
    /// resizes, which is annoying, not broken). Verified on the installed tmux 3.8, whose man page
    /// lists `ignore-size` under `attach -f flags`: "the client does not affect the size of other
    /// clients".
    ///
    /// The probe is a synchronous `Process` on the caller's queue — the server's connection queue on
    /// every /term attach — so its verdict is cached per binary path: one `tmux -V` per tmux per
    /// run of the app, not one per attach. A path whose output cannot be parsed caches `false`,
    /// which omits the flag exactly as an unprobed path would; a tmux upgraded under a long-lived
    /// app keeps the old verdict until relaunch, which errs the same safe way.
    public static func supportsIgnoreSizeFlag(_ tmuxPath: String) -> Bool {
        probeLock.lock()
        if let cached = probeCache[tmuxPath] { probeLock.unlock(); return cached }
        probeLock.unlock()
        let verdict = probeVersion(tmuxPath)
        probeLock.lock()
        probeCache[tmuxPath] = verdict
        probeLock.unlock()
        return verdict
    }

    private static let probeLock = NSLock()
    private static var probeCache: [String: Bool] = [:]

    /// The uncached probe: run `tmux -V` and parse it.
    private static func probeVersion(_ tmuxPath: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxPath)
        p.arguments = ["-V"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        // "tmux 3.8"; a "next"/dev build is not parsed and omits the flag.
        let version = out.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ").last.map(String.init) ?? ""
        let parts = version.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]) else { return false }
        let minor = Int(parts[1].prefix(while: { $0.isNumber })) ?? 0
        return major > 3 || (major == 3 && minor >= 2)
    }

    /// Fork the attach on a fresh PTY sized cols×rows, and start the read loop. False when the fork
    /// failed — the caller then closes the WebSocket without ever having upgraded its input.
    @discardableResult
    public func start(cols: Int, rows: Int) -> Bool {
        lock.lock()
        guard masterFD < 0, !closed else { lock.unlock(); return false }
        lock.unlock()

        var ws = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        // argv/envp are built (and strdup'd) BEFORE the fork: the child branch may only call
        // async-signal-safe functions before execve.
        let args = Self.attachArgs(tmuxPath: tmuxPath, socket: socket, session: session, takeover: takeover)
        let argv = ([tmuxPath] + args).map { strdup($0) }
        var env = ProcessInfo.processInfo.environment
        // A GUI-launched app has a minimal PATH and no LANG: make sure tmux finds its deps and
        // treats this client as UTF-8 (same as the ttyd invocation), and give the client a TERM.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["LANG"] = "en_US.UTF-8"
        env["LC_CTYPE"] = "en_US.UTF-8"
        env["TERM"] = "xterm-256color"
        let envp = env.map { k, v in strdup("\(k)=\(v)") }

        let pid = forkpty(&master, nil, nil, &ws)
        if pid == 0 {
            // Child: the slave is already the controlling terminal on fd 0/1/2 (forkpty did
            // setsid + TIOCSCTTY, which is exactly what makes SIGWINCH arrive on resize).
            argv.withUnsafeBufferPointer { abuf in
                envp.withUnsafeBufferPointer { ebuf in
                    var a = [UnsafeMutablePointer<CChar>?](abuf)
                    var e = [UnsafeMutablePointer<CChar>?](ebuf)
                    a.append(nil); e.append(nil)
                    execve(a[0], a, e)
                }
            }
            _exit(127)
        }
        for p in argv + envp { free(p) }
        guard pid > 0, master >= 0 else {
            if master >= 0 { Darwin.close(master) }
            return false
        }
        // Non-blocking master: the read loop polls it, and a write from the socket can never block
        // indefinitely on a client that stopped reading.
        _ = fcntl(master, F_SETFL, O_NONBLOCK)

        lock.lock()
        masterFD = master
        childPID = pid
        lock.unlock()
        readQueue.async { self.readLoop(master: master) }
        return true
    }

    /// Raw input bytes from the socket, straight into the PTY.
    public func write(_ data: Data) {
        guard !data.isEmpty else { return }
        let deadline = Date().addingTimeInterval(2)
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                // The lock is held across the write so a concurrent close() can never free the fd
                // number mid-write (a new bridge could reuse it).
                lock.lock()
                guard !closed, masterFD >= 0 else { lock.unlock(); return }
                let n = Darwin.write(masterFD, raw.baseAddress! + off, raw.count - off)
                lock.unlock()
                if n > 0 { off += n; continue }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    // The client is not draining; drop the tail rather than wedge the socket's
                    // close path on a full PTY buffer.
                    if Date() >= deadline { return }
                    usleep(10_000)
                    continue
                }
                return
            }
        }
    }

    /// `{"t":"resize"}`: TIOCSWINSZ on the master — the attach client gets SIGWINCH (it holds the
    /// pty as its controlling terminal, see start) and redraws; the window follows per
    /// `window-size latest` unless the client attached with `-f ignore-size`.
    public func resize(cols: Int, rows: Int) {
        guard (1...500).contains(cols), (1...200).contains(rows) else { return }
        lock.lock()
        guard !closed, masterFD >= 0 else { lock.unlock(); return }
        setSize(fd: masterFD, cols: cols, rows: rows)
        lock.unlock()
    }

    /// End this attach client only. See the class comment for why the session survives.
    public func close() {
        lock.lock()
        closed = true
        let fd = masterFD; masterFD = -1
        let pid = childPID
        lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
        // Belt and braces: EOF on the master is what ends the attach client; if it lingers past
        // that, SIGTERM the attach process — never the session, which lives in the tmux server.
        if pid > 0 { kill(pid, SIGTERM) }
    }

    // MARK: -

    private func setSize(fd: Int32, cols: Int, rows: Int) {
        var ws = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    /// Waits in `poll` on the dedicated read queue; every PTY byte that arrives goes to `onOutput`.
    ///
    /// The `poll` runs WITHOUT the lock: holding the lock across the wait let this loop re-acquire
    /// it before `write`/`resize`/`close` could, starving them for arbitrarily long (observed as
    /// the suite stalling inside the attach test's close). The lock is taken only to check the
    /// closed flag and to `read` the bytes poll announced — the master is non-blocking, so that
    /// critical section is a few instructions and can never wedge the lock. close() sets `closed`
    /// and clears `masterFD` under the lock BEFORE closing the fd, so the loop either sees the
    /// flag under the lock before touching the fd again, or poll returns POLLNVAL from the fd
    /// closed underneath it — handled below as shutdown, not an error.
    private func readLoop(master: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            // Lock-free wait: resize/write/close never queue behind a poll.
            var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, 100)
            // From here on the fd is only touched under the lock, so a concurrent close() can
            // never free the fd number mid-read (a new bridge could reuse it).
            lock.lock()
            if closed || masterFD != master { lock.unlock(); break }
            if r > 0, pfd.revents & Int16(POLLIN) != 0 {
                let n = read(master, &buf, buf.count)
                lock.unlock()
                if n > 0 { onOutput(Data(bytes: buf, count: n)); continue }
                if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { break }
                continue
            }
            let hungUp = r > 0 && pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0
            lock.unlock()
            if r < 0 && errno != EINTR { break }
            if hungUp { break }    // HUP/ERR: the attach client exited; NVAL: close() closed the fd under poll
        }
        finish()
    }

    /// Reap once, report the exit once — whichever of close() and the read loop got there first.
    private func finish() {
        lock.lock()
        if exitReported { lock.unlock(); return }
        exitReported = true
        let fd = masterFD; masterFD = -1
        let pid = childPID; childPID = -1
        closed = true
        lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
        guard pid > 0 else { onExit(-1); return }
        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(3)
        while waitpid(pid, &status, WNOHANG) == 0 {
            if Date() >= deadline {
                kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
                break
            }
            usleep(20_000)
        }
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
        onExit(code)
    }
}
