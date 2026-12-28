import FleetViewClient
import Foundation
import Observation

/// The Files tab's model: the outbox (`/files`, `/file` — what agents handed over) and the project
/// browser (`/browse`, `/read`, `/save`). The outbox reloads on the stream's `files` doorbell
/// (`BoardStore.lastFilesRing`) as well as on pull; the browser is loaded on demand per directory.
@MainActor @Observable
final class FilesStore {
    private let board: BoardStore
    private(set) var outbox: [OutboxFile] = []
    private(set) var outboxETag: String?
    private(set) var error: String?
    /// Listings by path, so navigating back is instant and a `files` ring does not wipe the drill.
    private(set) var listings: [String: BrowseListing] = [:]

    init(board: BoardStore) { self.board = board }

    /// The project roots browsing starts from — the board's projects' paths.
    var roots: [WebSnapshot.Proj] { board.snapshot?.projects ?? [] }

    func reloadOutbox() {
        Task {
            guard let api = board.api() else { return }
            do {
                let (files, tag) = try await api.files()
                outbox = files
                outboxETag = tag
                error = nil
            } catch {
                self.error = Self.text(error)
            }
        }
    }

    /// One directory. Cached per path; `refresh` re-asks (pull-to-refresh).
    func browse(_ path: String, refresh: Bool = false) async throws -> BrowseListing {
        if !refresh, let cached = listings[path] { return cached }
        guard let api = board.api() else { throw APIClient.Failure.http(0, "offline") }
        let l = try await api.browse(path: path)
        listings[path] = l
        return l
    }

    /// One file's bytes plus the edit headers. `X-FV-Editable`/`X-FV-Version` come back on the
    /// text answer; the editor quotes the version as `base` on save.
    func read(_ path: String) async throws -> FileRead {
        guard let api = board.api() else { throw APIClient.Failure.http(0, "offline") }
        return try await api.read(path: path)
    }

    /// Write a markdown file back. A 409 arrives as `Failure.saveConflict` carrying the version
    /// now on disk — the view offers "overwrite" (`force: true`).
    func save(_ path: String, base: String?, text: String, force: Bool = false) async throws -> SaveReply {
        guard let api = board.api() else { throw APIClient.Failure.http(0, "offline") }
        return try await api.save(path: path, base: base, text: text, force: force)
    }

    /// One outbox entry's bytes, written to a temp file for Quick Look / share-out.
    func fetch(_ f: OutboxFile) async throws -> URL {
        guard let api = board.api(), let id = UUID(uuidString: f.id) else {
            throw APIClient.Failure.http(0, "offline")
        }
        let bytes = try await api.file(id: id, download: true)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension((bytes.name as NSString).pathExtension)
        try bytes.data.write(to: url)
        return url
    }

    // MARK: - The tab badge

    /// Whether the outbox changed since the tab was last open — the `files` doorbell is a single
    /// instant, so the badge is a dot, not a count.
    static func unseen(_ board: BoardStore) -> Bool {
        guard let ring = board.lastFilesRing else { return false }
        return ring.timeIntervalSince1970 > UserDefaults.standard.double(forKey: seenKey(board.machineId))
    }

    static func markSeen(_ board: BoardStore) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: seenKey(board.machineId))
    }

    private static func seenKey(_ machineId: String) -> String { "fv.files.seen.\(machineId)" }

    private static func text(_ error: Error) -> String {
        (error as? APIClient.Failure).map { String(describing: $0) } ?? String(describing: error)
    }
}
