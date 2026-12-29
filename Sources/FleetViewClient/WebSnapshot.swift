import Foundation

/// A live snapshot of the dashboard, serialized to the web page as JSON (`GET /state`).
///
/// Lives here, not in the app, so the server encodes with the very type the iPhone app decodes
/// with — two hand-kept copies of a wire format drift without anyone noticing until a field reads
/// as missing (docs/design/2026-12-25-ios-client.md). Everything a newer server added after the
/// first version is Optional, so a client still decodes an older FleetView's /state.
public struct WebSnapshot: Codable, Sendable {
    public struct Term: Codable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let projectId: String
        public let clusterId: String?
        public let status: String        // raw TermStatus (drives the dot colour)
        public let statusLabel: String   // human label ("running", "needs you", …)
        public let agent: String         // "claude" / "codex" / ""
        public let prompt: String
        public let tokens: Int
        public let canOpen: Bool         // is a live session attachable over the web right now?
        public let done: Bool            // subtask marked done
        public var idle: Int             // seconds since last real interaction, -1 if never
        public var running: Int          // seconds the current run has been going, -1 if it isn't running
        public let lastRun: Int          // seconds the last finished run took, -1 if it has never run
        public var finished: Int         // seconds since a run last ended back at idle, -1 if it is not idle after one
        public let cwd: String
        public let transcript: String?   // agent conversation-history file (Claude/Codex), if a hook reported it
        public let window: String        // its desktop window: "open", "hidden" (agent running unseen), "none"
        /// How many triggers it has, and how many of them are timed (see AgentTrigger) — the chip.
        /// Left out when there are none, so a board without any is byte-for-byte what it was.
        public let trig: Int?
        public let trigTimed: Int?
        /// Started by the PM (its `/new`), for the badge such a card wears. Left out otherwise.
        public let pmw: Bool?
        /// The prompt an Escape cut off, taken back out of the agent's composer — the web offers it
        /// to its own composer. Left out otherwise.
        public let cut: String?

        public init(id: String, name: String, projectId: String, clusterId: String?, status: String,
                    statusLabel: String, agent: String, prompt: String, tokens: Int, canOpen: Bool,
                    done: Bool, idle: Int, running: Int, lastRun: Int, finished: Int, cwd: String,
                    transcript: String?, window: String, trig: Int?, trigTimed: Int?, pmw: Bool?,
                    cut: String?) {
            self.id = id; self.name = name; self.projectId = projectId; self.clusterId = clusterId
            self.status = status; self.statusLabel = statusLabel; self.agent = agent
            self.prompt = prompt; self.tokens = tokens; self.canOpen = canOpen; self.done = done
            self.idle = idle; self.running = running; self.lastRun = lastRun; self.finished = finished
            self.cwd = cwd; self.transcript = transcript; self.window = window; self.trig = trig
            self.trigTimed = trigTimed; self.pmw = pmw; self.cut = cut
        }
    }
    /// The PM card, which the board leaves out and pins on its own. nil when there is none.
    public struct PMInfo: Codable, Sendable {
        public let id: String
        public let projectId: String
        public let status: String
        public init(id: String, projectId: String, status: String) {
            self.id = id; self.projectId = projectId; self.status = status
        }
    }
    public struct Proj: Codable, Sendable, Identifiable {
        public let id: String; public let name: String; public let path: String
        /// Removed cards that can come back (`/archive`), the project's history; nil when none, so a
        /// project without any is byte-for-byte what it was, and an older peer's /state still decodes.
        public let history: Int?
        public init(id: String, name: String, path: String, history: Int?) {
            self.id = id; self.name = name; self.path = path; self.history = history
        }
    }
    public struct Clust: Codable, Sendable, Identifiable {
        public let id: String; public let name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }
    /// Doubles as the web quick-command list.
    public struct NoteJ: Codable, Sendable, Identifiable {
        public let id: String; public let text: String
        public init(id: String, text: String) { self.id = id; self.text = text }
    }

    public let projects: [Proj]
    public var terminals: [Term]
    public let clusters: [Clust]
    public let notes: [NoteJ]
    public let working: Int
    public let needs: Int
    public let remoteOK: Bool            // tmux + ttyd present → terminals are interactive
    public let remoteHint: String        // install hint when they're not
    public let askGeo: Bool              // whether the page should ask the device for its position
    public let fleetTriggers: Int        // triggers FleetView itself runs (the header's ⚡ count)
    public let fleetTriggersRunning: Int
    /// The appearance the desktop window is drawing right now. The dashboard follows the Mac rather
    /// than the phone's own dark mode: it is a mirror of that window, and the two disagreeing reads
    /// as a bug rather than a preference.
    public let dark: Bool
    /// The seed the desktop's palette is generated from (`#rrggbb`). When it changes the page fetches
    /// `/theme.css` and lays it over its own variables. Optional so an older peer's /state still
    /// decodes.
    public let seed: String?
    /// Which Mac this board is, so a client that paired over one address can find the same board
    /// over another when that one stops answering. Optional so an older peer's /state still decodes.
    public let machine: Machine?
    /// The PM (see PMCoordinator). Optional so an older peer's /state still decodes.
    public let pm: PMInfo?
    /// The API generation this server speaks (`FleetAPI.version`), so a client can tell which
    /// endpoints exist without probing each. nil from a server older than the field — treat as 0.
    public let api: Int?

    public init(projects: [Proj], terminals: [Term], clusters: [Clust], notes: [NoteJ], working: Int,
                needs: Int, remoteOK: Bool, remoteHint: String, askGeo: Bool, fleetTriggers: Int,
                fleetTriggersRunning: Int, dark: Bool, seed: String?, machine: Machine?, pm: PMInfo?,
                api: Int?) {
        self.projects = projects; self.terminals = terminals; self.clusters = clusters
        self.notes = notes; self.working = working; self.needs = needs; self.remoteOK = remoteOK
        self.remoteHint = remoteHint; self.askGeo = askGeo; self.fleetTriggers = fleetTriggers
        self.fleetTriggersRunning = fleetTriggersRunning; self.dark = dark; self.seed = seed
        self.machine = machine; self.pm = pm; self.api = api
    }

    /// A phone pairs by scanning the QR, which carries one address — usually the Tailscale one. The
    /// evening the tailnet is down at home, the same Mac is a room away on the Wi-Fi, but nothing
    /// told the phone what to look for there (Josie, 2026-11-08). So the board says who it is:
    /// `id` is the same from every address it is reached on and across relaunches, and tells it
    /// apart from any other FleetView on the network (another Mac, another account on this one);
    /// `host` is the Bonjour name, so `<host>.local` finds it on the LAN with no tailnet and after
    /// DHCP has moved `lan`; `lan` and `tailscale` are the addresses it has right now.
    ///
    /// How the server fills it in (IOKit, SystemConfiguration) stays in the app: this target is
    /// Foundation only so it builds for iOS.
    public struct Machine: Codable, Sendable, Hashable {
        public let id: String
        public let name: String          // the Mac's Computer Name, for showing
        public let host: String?         // LocalHostName → `<host>.local`
        public let lan: String?
        public let tailscale: String?
        public let port: Int
        public init(id: String, name: String, host: String?, lan: String?, tailscale: String?, port: Int) {
            self.id = id; self.name = name; self.host = host; self.lan = lan
            self.tailscale = tailscale; self.port = port
        }
    }
}
