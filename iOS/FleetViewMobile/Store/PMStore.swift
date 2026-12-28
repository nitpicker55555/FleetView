import FleetViewClient
import Foundation
import Observation

/// The PM tab's model: `/manager` (the PM card, its status, the side-question threads, the
/// roster), one thread's turns (`/manager/thread`), asking (`/manager/ask`) and reforking
/// (`/manager/refork`). The web dock (`/?dock=pm`) draws the same answers.
///
/// Reloaded on appear, on pull, and when the stream's `pm` doorbell rings
/// (`BoardStore.lastPMRing`) — the PM's inbox.jsonl changed on the Mac.
@MainActor @Observable
final class PMStore {
    private let board: BoardStore
    private(set) var summary: PMSummary?
    /// The open thread with its turns, nil until one is tapped.
    private(set) var thread: PMThread?
    private(set) var error: String?
    private(set) var busy = false

    init(board: BoardStore) { self.board = board }

    /// The PM card's id, when it has one — the Chat segment attaches to it like any other card.
    var pmId: String? { summary?.id }

    func reload() {
        Task {
            guard let api = board.api() else { return }
            do {
                summary = try await api.manager()
                board.pmThreads = summary?.threads ?? []
                error = nil
                // A reload can drop the open thread (it was answered, say); keep showing what
                // was loaded rather than flashing an empty view.
                if let t = thread, summary?.threads.contains(where: { $0.key == t.key }) == true {
                    thread = try? await api.managerThread(key: t.key)
                }
            } catch {
                self.error = Self.text(error)
            }
        }
    }

    /// Start the PM card if it is not running (`/manager/start`), then the summary.
    func start() {
        Task {
            guard let api = board.api() else { return }
            busy = true
            defer { busy = false }
            do {
                summary = try await api.managerStart()
                error = nil
            } catch {
                self.error = Self.text(error)
            }
        }
    }

    func openThread(_ key: String) {
        Task {
            guard let api = board.api() else { return }
            do {
                thread = try await api.managerThread(key: key)
                error = nil
            } catch {
                self.error = Self.text(error)
            }
        }
    }

    /// Ask a side question. A 4xx (`busy`, `nosession`, `unknown`) comes back as the reply's
    /// `error`, shown next to the box rather than as a thrown failure.
    func ask(_ key: String, _ q: String) async -> PMReply? {
        guard let api = board.api() else { return nil }
        do {
            let r = try await api.managerAsk(key: key, q: q)
            if r.ok == true { openThread(key) }
            return r
        } catch let e {
            error = Self.text(e)
            return nil
        }
    }

    func refork(_ key: String) {
        Task {
            guard let api = board.api() else { return }
            _ = try? await api.managerRefork(key: key)
            openThread(key)
        }
    }

    // MARK: - The tab badge

    /// Threads updated since the tab was last open. The seen instant is in UserDefaults (ms since
    /// 1970, like the wire's `updated`); the threads are the ones the last `/manager` carried,
    /// cached on the board so the tab bar can count them without the tab's own store.
    static func unseenCount(_ board: BoardStore) -> Int {
        let seen = UserDefaults.standard.double(forKey: seenKey(board.machineId))
        return board.pmThreads.filter { $0.updated > seen }.count
    }

    static func markSeen(_ board: BoardStore) {
        UserDefaults.standard.set(Date().timeIntervalSince1970 * 1000, forKey: seenKey(board.machineId))
    }

    private static func seenKey(_ machineId: String) -> String { "fv.pm.seen.\(machineId)" }

    private static func text(_ error: Error) -> String {
        (error as? APIClient.Failure).map { String(describing: $0) } ?? String(describing: error)
    }
}
