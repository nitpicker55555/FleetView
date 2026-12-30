import Foundation

/// The adapters in force: those shipped with FleetView, and the user's own, which win.
public struct AgentCatalog: Sendable {
    public struct Entry: Sendable {
        public let adapter: AgentAdapter
        public let path: String
        public let isUsers: Bool
    }

    public struct Problem: Equatable, Sendable {
        public let path: String
        public let text: String
    }

    /// By id.
    public private(set) var entries: [String: Entry] = [:]
    public private(set) var problems: [Problem] = []
    /// Command word → adapter id.
    private var owners: [String: String] = [:]

    public init() {}

    /// Read both folders. A file that will not do is left out and said so, never fatal: these are
    /// written by hand, and one typo must not take the other agents off the board.
    public static func load(shipped: URL?, users: URL?) -> AgentCatalog {
        var out = AgentCatalog()
        for (dir, isUsers) in [(users, true), (shipped, false)] {
            guard let dir else { continue }
            let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files {
                func refuse(_ text: String) { out.problems.append(Problem(path: file.path, text: text)) }
                guard let data = try? Data(contentsOf: file) else { refuse("cannot be read"); continue }
                let (adapter, wrong) = AgentAdapter.read(data)
                wrong.forEach(refuse)
                guard let adapter else { continue }
                guard file.deletingPathExtension().lastPathComponent == adapter.id else {
                    refuse("must be called \(adapter.id).json, after its id"); continue
                }
                // The user's was read first: it replaces the shipped one of the same id whole.
                if out.entries[adapter.id] != nil { continue }
                out.entries[adapter.id] = Entry(adapter: adapter, path: file.path, isUsers: isUsers)
                for c in adapter.commands {
                    if let owner = out.owners[c] { refuse("command \"\(c)\" already belongs to \(owner)") }
                    else { out.owners[c] = adapter.id }
                }
            }
        }
        return out
    }

    public subscript(id: String) -> AgentAdapter? { entries[id]?.adapter }

    /// What to call an agent, one with no adapter included: any CLI may report itself.
    public func name(of id: String) -> String { self[id]?.name ?? id }

    /// The adapter whose CLI this line starts a conversation with. nil for a one-shot use of it.
    public func launched(by line: String) -> AgentAdapter? {
        guard let hit = AgentCommandLine.launched(by: line, commands: Set(owners.keys)),
              let id = owners[hit.command], let adapter = self[id] else { return nil }
        let oneShot = Set((adapter.oneShot ?? []) + ["--version", "--help", "-h"])
        return hit.arguments.contains { oneShot.contains(String($0.prefix { $0 != "=" })) } ? nil : adapter
    }

    /// The commands whose CLI has to be spoken to as herdr would.
    public var herdrCommands: [String] {
        entries.values.filter { $0.adapter.reports == .herdr }.flatMap(\.adapter.commands).sorted()
    }
}
