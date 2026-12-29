import Foundation

/// The `/files`, `/file`, `/browse`, `/read` and `/save` wire types — the outbox agents hand files
/// over through (`fleetview-send`), and the project file browser.
///
/// The outbox meta is written by `scripts/fleetview-send` (a Python script outside this repo), so
/// `OutboxFile` is the shape every entry it writes has; the server passes the raw meta through
/// rather than re-encoding it, so a hand-written entry with extra keys still reaches the phone
/// byte-identically (its ETag is over the raw bytes) — this type is what the app decodes it with.

/// One entry of `GET /files` — the `.json` beside each blob in `~/.fleetview/outbox`, newest first.
public struct OutboxFile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    /// The name the agent gave the file — what the phone saves it under.
    public let name: String
    public let ext: String
    public let bytes: Int
    /// The terminal id it came from (`FLEETVIEW_TERM_ID`), empty for a plain shell.
    public let from: String?
    /// The note given with `-m`, if any.
    public let note: String?
    /// Where the file was on the Mac before it was copied in.
    public let origin: String?
    /// When it was offered, ISO-8601 UTC.
    public let ts: String

    public init(id: String, name: String, ext: String, bytes: Int, from: String? = nil,
                note: String? = nil, origin: String? = nil, ts: String) {
        self.id = id; self.name = name; self.ext = ext; self.bytes = bytes; self.from = from
        self.note = note; self.origin = origin; self.ts = ts
    }
}

/// `GET /browse?path=` — one directory listing, confined to a project on the Mac. Directories
/// first, then files, each name-sorted; capped at 3000 entries with `truncated` saying so.
public struct BrowseListing: Codable, Sendable, Equatable {
    public let path: String
    /// The project root the listing is confined to — where "go up" stops.
    public let root: String
    /// The parent directory, "" when this is the root itself.
    public let parent: String
    public let truncated: Bool
    public let entries: [BrowseEntry]

    public init(path: String, root: String, parent: String, truncated: Bool, entries: [BrowseEntry]) {
        self.path = path; self.root = root; self.parent = parent; self.truncated = truncated
        self.entries = entries
    }
}

public struct BrowseEntry: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let dir: Bool
    /// Bytes; 0 for a directory.
    public let size: Int
    /// Modification time, seconds since 1970.
    public let mtime: Int

    public var id: String { name }

    public init(name: String, dir: Bool, size: Int, mtime: Int) {
        self.name = name; self.dir = dir; self.size = size; self.mtime = mtime
    }
}

/// What `GET /read?path=` hands back, as the client sees it: the body plus the two headers the web
/// editor needs — `X-FV-Editable` ("1", or why not: "large" | "encoding" | "readonly") and
/// `X-FV-Version`, the SHA-256 of the bytes as served, which `/save` checks as `base`.
public struct FileRead: Sendable, Equatable {
    public let data: Data
    public let mime: String
    /// nil when the route sent no `X-FV-Editable` (not an editable extension).
    public let editable: String?
    /// The version `/save` must quote as `base`; nil when not editable.
    public let version: String?
    /// The text, when the answer was `text/plain`.
    public var text: String? { mime.hasPrefix("text/") ? String(decoding: data, as: UTF8.self) : nil }

    public init(data: Data, mime: String, editable: String?, version: String?) {
        self.data = data; self.mime = mime; self.editable = editable; self.version = version
    }
}

/// `POST /save`'s answer: on success the new `version` (SHA-256) and `bytes` written; on a conflict
/// `error:"changed"` with the `version` now on disk; any other failure just `error`.
public struct SaveReply: Codable, Sendable, Equatable {
    public let version: String?
    public let bytes: Int?
    public let error: String?
    public init(version: String? = nil, bytes: Int? = nil, error: String? = nil) {
        self.version = version; self.bytes = bytes; self.error = error
    }
}
