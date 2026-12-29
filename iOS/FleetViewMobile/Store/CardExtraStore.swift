import FleetViewClient
import Foundation
import Observation

/// The card's More tab's model: what will make its agent act on its own (`/triggers`), what it
/// committed and left uncommitted (`/commits`, `/writers`), the files under its cwd, and side
/// questions to its agent (`/ask`). Loaded on appear and on pull; each section reports its own
/// error so one failing route does not blank the rest.
@MainActor @Observable
final class CardExtraStore {
    let board: BoardStore
    let termId: String

    private(set) var triggers: TriggerList?
    private(set) var triggersError: String?
    private(set) var commits: CommitsReport?
    private(set) var commitsError: String?
    private(set) var writers: WritersReport?
    private(set) var files: BrowseListing?
    private(set) var askAnswer: String?
    private(set) var askBusy = false
    private(set) var busy = false

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
    }

    var term: WebSnapshot.Term? { board.snapshot?.terminals.first { $0.id == termId } }

    var termUUID: UUID? { UUID(uuidString: termId) }

    func reload() {
        Task {
            busy = true
            defer { busy = false }
            guard let id = termUUID else { return }
            async let t: () = loadTriggers(id)
            async let c: () = loadCommits(id)
            _ = await (t, c)
            loadFiles()
        }
    }

    private func loadTriggers(_ id: UUID) async {
        guard let api = board.api() else { return }
        do { triggers = try await api.triggers(id: id); triggersError = nil }
        catch { triggersError = Self.text(error) }
    }

    func cancelTrigger(_ item: TriggerItem) {
        guard let api = board.api(), let id = termUUID else { return }
        Task {
            _ = try? await api.triggerCancel(id: id, key: item.key, wakeup: item.wakeup)
            await loadTriggers(id)
        }
    }

    private func loadCommits(_ id: UUID) async {
        guard let api = board.api() else { return }
        do {
            commits = try await api.commits(id: id)
            if let cwd = term?.cwd, !cwd.isEmpty { writers = try? await api.writers(path: cwd) }
            commitsError = nil
        } catch {
            commitsError = Self.text(error)
        }
    }

    /// The card's working directory as a listing — the files it works among.
    private func loadFiles() {
        guard let cwd = term?.cwd, !cwd.isEmpty, let api = board.api() else { return }
        Task {
            files = try? await api.browse(path: cwd)
        }
    }

    /// `GET /ask` — a side question forked off the card's agent session; the answer is plain text
    /// and takes as long as the agent takes.
    func ask(_ q: String) {
        guard let api = board.api(), let id = termUUID else { return }
        Task {
            askBusy = true
            defer { askBusy = false }
            askAnswer = try? await api.ask(id: id, q: q)
        }
    }

    private static func text(_ error: Error) -> String {
        (error as? APIClient.Failure).map { String(describing: $0) } ?? String(describing: error)
    }
}
