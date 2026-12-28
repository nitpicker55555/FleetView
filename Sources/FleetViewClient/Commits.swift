import Foundation

/// The `/commits`, `/writers` and `/repo` wire types — what a card committed, which card wrote a
/// file, and a repository seen from its cards (AppState+Commits encodes with these).

/// One commit. `/commits` fills `repo`; `/repo` fills `transcript`/`card` (the conversation and
/// card that made it, when the ledger knows).
public struct CommitRow: Codable, Sendable, Equatable, Identifiable {
    public let sha: String
    /// The repository's toplevel (`/commits` only).
    public let repo: String?
    /// Committed at, seconds since 1970.
    public let committed: Int
    public let author: String
    public let subject: String
    public let transcript: String?
    public let card: CommitCard?

    public var id: String { sha }

    public init(sha: String, repo: String? = nil, committed: Int, author: String, subject: String,
                transcript: String? = nil, card: CommitCard? = nil) {
        self.sha = sha; self.repo = repo; self.committed = committed; self.author = author
        self.subject = subject; self.transcript = transcript; self.card = card
    }
}

/// A card as the commit reports name it: its uuid, name, and whether it is still on the board.
public struct CommitCard: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let removed: Bool
    public init(id: String, name: String, removed: Bool) {
        self.id = id; self.name = name; self.removed = removed
    }
}

/// `GET /commits?id=` — one card's commits, in every repository, and the files it wrote that are
/// still uncommitted.
public struct CommitsReport: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let project: String
    public let commits: [CommitRow]
    public let uncommitted: [UncommittedRepo]

    public init(id: String, name: String, project: String, commits: [CommitRow],
                uncommitted: [UncommittedRepo]) {
        self.id = id; self.name = name; self.project = project
        self.commits = commits; self.uncommitted = uncommitted
    }
}

/// The uncommitted files of one repository a card wrote: paths relative to the repo, and which of
/// them are untracked (new).
public struct UncommittedRepo: Codable, Sendable, Equatable, Identifiable {
    public let repo: String
    public let files: [String]
    public let untracked: [String]
    public var id: String { repo }
    public init(repo: String, files: [String], untracked: [String]) {
        self.repo = repo; self.files = files; self.untracked = untracked
    }
}

/// `GET /writers?path=` — which card wrote a file (or each uncommitted file under a folder), latest
/// writer first. `path` is absolute on the Mac; the file rows are relative to `repo`.
public struct WritersReport: Codable, Sendable, Equatable {
    /// The repository's toplevel ("" when the path is in none).
    public let repo: String
    public let path: String
    public let files: [WriterRow]

    public init(repo: String, path: String, files: [WriterRow]) {
        self.repo = repo; self.path = path; self.files = files
    }
}

public struct WriterRow: Codable, Sendable, Equatable, Identifiable {
    /// Relative to `repo`.
    public let path: String
    /// git's mark: "M", "A", "??", … — "clean" when it is not in the status, "missing" when the
    /// file is not there at all.
    public let status: String
    public let writers: [WriterAt]

    public var id: String { path }

    public init(path: String, status: String, writers: [WriterAt]) {
        self.path = path; self.status = status; self.writers = writers
    }
}

/// One card that wrote a file, with when and in which conversation.
public struct WriterAt: Codable, Sendable, Equatable {
    /// Seconds since 1970.
    public let at: Int
    public let transcript: String
    public let id: String?
    public let name: String?
    public let removed: Bool?

    public init(at: Int, transcript: String, id: String? = nil, name: String? = nil, removed: Bool? = nil) {
        self.at = at; self.transcript = transcript; self.id = id; self.name = name; self.removed = removed
    }
}

/// `GET /repo?path=&limit=&sha=` — a repository's newest commits (or the one `sha`) each with the
/// card that made it, and its uncommitted files each with the card that wrote it last. `sha` asks
/// about one commit, and then `uncommitted` is left out. `error` is set when the path is in no
/// repository ("not in a git repository") or the sha does not exist.
public struct RepoReport: Codable, Sendable, Equatable {
    public let repo: String
    public let commits: [CommitRow]
    public let uncommitted: [WriterRow]?
    public let error: String?

    public init(repo: String = "", commits: [CommitRow] = [], uncommitted: [WriterRow]? = nil,
                error: String? = nil) {
        self.repo = repo; self.commits = commits; self.uncommitted = uncommitted; self.error = error
    }
}
