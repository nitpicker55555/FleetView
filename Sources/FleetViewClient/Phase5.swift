import Foundation

/// The phase-5 endpoints, as typed calls — `/manager*`, the outbox and project browser (`/files`,
/// `/file`, `/browse`, `/read`, `/save`), triggers (`/triggers`, `/fleet-triggers`), commits
/// (`/commits`, `/writers`, `/repo`), the archive (`/archive*`, `/restore`) and `/ask`. The server
/// encodes the answers with the wire types in this target (Manager, Files, Triggers, FleetTriggers,
/// Commits, Archive), so what is decoded here is what was encoded there.
extension APIClient {

    /// The decoder matching `FleetWire.encoder` on the server: dates go over the wire as
    /// ISO-8601 strings (fleet triggers carry `Date`s), not as the epoch doubles a plain
    /// JSONDecoder expects.
    private static let wireDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// `decode`, but with the wire decoder — every answer this extension reads was encoded by
    /// the server with `FleetWire.encoder`.
    private func decodeWire<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try Self.wireDecoder.decode(type, from: data) }
        catch { throw Failure.decoding(String(describing: error)) }
    }


    // MARK: - The PM (/manager*)

    /// `GET /manager` — the PM's summary: its card, the side-question threads, the roster.
    public func manager() async throws -> PMSummary {
        try decodeWire(PMSummary.self, try await send(request("manager")).0)
    }

    /// `GET /manager/start` — make sure the PM card is running, then the summary.
    public func managerStart() async throws -> PMSummary {
        try decodeWire(PMSummary.self, try await send(request("manager/start", timeout: 20)).0)
    }

    /// `GET /manager/thread?key=` — one side thread with its turns.
    public func managerThread(key: String) async throws -> PMThread {
        let q = [URLQueryItem(name: "key", value: key)]
        return try decodeWire(PMThread.self, try await send(request("manager/thread", query: q)).0)
    }

    /// `GET /manager/ask?key=&q=` — ask a side question. 409 (`busy`, `nosession`) and 404
    /// (`unknown`) come back as the reply's `error`, not as a bare HTTP failure.
    public func managerAsk(key: String, q: String) async throws -> PMReply {
        let query = [URLQueryItem(name: "key", value: key), URLQueryItem(name: "q", value: q)]
        do {
            return try decodeWire(PMReply.self, try await send(request("manager/ask", query: query, timeout: 20)).0)
        } catch Failure.http(let status, let text) where (400..<500).contains(status) {
            if let r = try? Self.wireDecoder.decode(PMReply.self, from: Data(text.utf8)) { return r }
            throw Failure.http(status, text)
        }
    }

    /// `GET /manager/refork?key=` — fork the thread's follow-ups off the PM's current main line.
    public func managerRefork(key: String) async throws -> PMReply {
        let q = [URLQueryItem(name: "key", value: key)]
        return try decodeWire(PMReply.self, try await send(request("manager/refork", query: q, timeout: 20)).0)
    }

    // MARK: - The outbox (agent → phone) and the project browser

    /// `GET /files` — what agents have handed over, newest first. The route sends an ETag but no
    /// 304s (the page re-asks every few seconds), so this is a plain GET that hands the tag back.
    public func files() async throws -> (files: [OutboxFile], etag: String?) {
        let (data, response) = try await send(request("files", query: []))
        return (try decodeWire([OutboxFile].self, data), response.value(forHTTPHeaderField: "ETag"))
    }

    /// `GET /file?id=&dl=1` — the bytes of one offered file.
    public struct FileBytes: Sendable, Equatable {
        public let data: Data
        public let mime: String
        public let name: String
        public init(data: Data, mime: String, name: String) {
            self.data = data; self.mime = mime; self.name = name
        }
    }

    public func file(id: UUID, download: Bool = false) async throws -> FileBytes {
        var q = [URLQueryItem(name: "id", value: id.uuidString)]
        if download { q.append(URLQueryItem(name: "dl", value: "1")) }
        let (data, response) = try await send(request("file", query: q, timeout: 60))
        let name = response.value(forHTTPHeaderField: "Content-Disposition")
            .flatMap { Self.dispositionName($0) } ?? "\(id.uuidString)"
        return FileBytes(data: data, mime: response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream",
                         name: name)
    }

    /// The filename out of a `Content-Disposition` header, unquoted.
    static func dispositionName(_ header: String) -> String? {
        guard let range = header.range(of: "filename=\"") else { return nil }
        let rest = header[range.upperBound...]
        return rest.prefix(while: { $0 != "\"" }).isEmpty ? nil : String(rest.prefix(while: { $0 != "\"" }))
    }

    /// `GET /browse?path=` — one directory inside a project.
    public func browse(path: String) async throws -> BrowseListing {
        let q = [URLQueryItem(name: "path", value: path)]
        return try decodeWire(BrowseListing.self, try await send(request("browse", query: q, timeout: 30)).0)
    }

    /// `GET /read?path=` — one file inside a project: text (with the edit headers) or, with `dl=1`
    /// or a binary type, the raw bytes.
    public func read(path: String, download: Bool = false) async throws -> FileRead {
        var q = [URLQueryItem(name: "path", value: path)]
        if download { q.append(URLQueryItem(name: "dl", value: "1")) }
        let (data, response) = try await send(request("read", query: q, timeout: 30))
        return FileRead(data: data,
                        mime: response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream",
                        editable: response.value(forHTTPHeaderField: "X-FV-Editable"),
                        version: response.value(forHTTPHeaderField: "X-FV-Version"))
    }

    /// `POST /save?path=&base=&force=1` — a markdown file written back. The body is the raw UTF-8
    /// text (the route does not take a JSON body). A 409 means the file changed since `base` — the
    /// current version comes back in the reply.
    public func save(path: String, base: String?, text: String, force: Bool = false) async throws -> SaveReply {
        var q = [URLQueryItem(name: "path", value: path)]
        if let base { q.append(URLQueryItem(name: "base", value: base)) }
        if force { q.append(URLQueryItem(name: "force", value: "1")) }
        var req = request("save", query: q, timeout: 30)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(text.utf8)
        do {
            return try decodeWire(SaveReply.self, try await send(req).0)
        } catch Failure.http(409, let body) {
            if let r = try? Self.wireDecoder.decode(SaveReply.self, from: Data(body.utf8)) {
                throw Failure.saveConflict(r)
            }
            throw Failure.http(409, body)
        }
    }

    // MARK: - Triggers

    /// `GET /triggers?id=` — what will make this card's agent act on its own.
    public func triggers(id: UUID) async throws -> TriggerList {
        let q = [URLQueryItem(name: "id", value: id.uuidString)]
        return try decodeWire(TriggerList.self, try await send(request("triggers", query: q, timeout: 30)).0)
    }

    /// `GET /trigger/cancel?id=&key=&wakeup=1` — take one of a card's triggers away (the agent is
    /// told to CronDelete/TaskStop it; a LaunchAgent is removed outright).
    public func triggerCancel(id: UUID, key: String, wakeup: Bool = false) async throws -> OkReply {
        var q = [URLQueryItem(name: "id", value: id.uuidString), URLQueryItem(name: "key", value: key)]
        if wakeup { q.append(URLQueryItem(name: "wakeup", value: "1")) }
        return try decodeWire(OkReply.self, try await send(request("trigger/cancel", query: q, timeout: 20)).0)
    }

    /// `GET /fleet-triggers` — the ⚡ list: the triggers FleetView itself runs.
    public func fleetTriggers() async throws -> FleetTriggerList {
        return try decodeWire(FleetTriggerList.self, try await send(request("fleet-triggers")).0)
    }

    /// `POST /fleet-triggers/<action>?id=` — fire / rm / pause / restore one. `pause` answers with
    /// the entry; `restore` with what became of the source card.
    public func fleetTrigger(_ action: String, id: String, extra: [URLQueryItem] = []) async throws -> Data {
        let q = [URLQueryItem(name: "id", value: id)] + extra
        var req = request("fleet-triggers/\(action)", query: q, timeout: 30)
        req.httpMethod = "POST"
        return try await send(req).0
    }

    public func fleetTriggerFire(id: String) async throws -> OkReply {
        try decodeWire(OkReply.self, try await fleetTrigger("fire", id: id))
    }

    public func fleetTriggerRm(id: String) async throws -> OkReply {
        try decodeWire(OkReply.self, try await fleetTrigger("rm", id: id))
    }

    public func fleetTriggerPause(id: String, on: Bool) async throws -> FleetTriggerEntry {
        let extra = [URLQueryItem(name: "on", value: on ? "1" : "0")]
        return try decodeWire(FleetTriggerEntry.self, try await fleetTrigger("pause", id: id, extra: extra))
    }

    public func fleetTriggerRestore(id: String) async throws -> RestoreReply {
        try decodeWire(RestoreReply.self, try await fleetTrigger("restore", id: id))
    }

    /// `GET /fleet-triggers/log?id=&n=` — the tail of a trigger's log.
    public func fleetTriggerLog(id: String, lines: Int = 200) async throws -> FleetTriggerLog {
        let q = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "n", value: String(lines))]
        return try decodeWire(FleetTriggerLog.self, try await send(request("fleet-triggers/log", query: q)).0)
    }

    // MARK: - Commits, writers, repo

    /// `GET /commits?id=` — one card's commits and its uncommitted files.
    public func commits(id: UUID) async throws -> CommitsReport {
        let q = [URLQueryItem(name: "id", value: id.uuidString)]
        return try decodeWire(CommitsReport.self, try await send(request("commits", query: q, timeout: 60)).0)
    }

    /// `GET /writers?path=` — which card wrote a file, or each uncommitted file under a folder.
    public func writers(path: String) async throws -> WritersReport {
        let q = [URLQueryItem(name: "path", value: path)]
        return try decodeWire(WritersReport.self, try await send(request("writers", query: q, timeout: 60)).0)
    }

    /// `GET /repo?path=&limit=&sha=` — a repository's newest commits and uncommitted files, from its
    /// cards' point of view.
    public func repo(path: String, limit: Int = 30, sha: String? = nil) async throws -> RepoReport {
        var q = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "limit", value: String(limit))]
        if let sha { q.append(URLQueryItem(name: "sha", value: sha)) }
        return try decodeWire(RepoReport.self, try await send(request("repo", query: q, timeout: 60)).0)
    }

    // MARK: - The archive (removed cards)

    /// `GET /archive?projectId=` — a project's removed cards.
    public func archive(projectId: UUID) async throws -> [ArchiveRow] {
        let q = [URLQueryItem(name: "projectId", value: projectId.uuidString)]
        return try decodeWire([ArchiveRow].self, try await send(request("archive", query: q, timeout: 30)).0)
    }

    /// `GET /archive/restore?id=` — bring a removed card back onto the board, conversation resumed.
    public func archiveRestore(id: UUID) async throws -> RestoreReply {
        let q = [URLQueryItem(name: "id", value: id.uuidString)]
        return try decodeWire(RestoreReply.self, try await send(request("archive/restore", query: q, timeout: 60)).0)
    }

    /// `GET /restore?sid=` — the same by session id (`project-manager restore`).
    public func restore(sid: String) async throws -> RestoreReply {
        let q = [URLQueryItem(name: "sid", value: sid)]
        return try decodeWire(RestoreReply.self, try await send(request("restore", query: q, timeout: 60)).0)
    }

    // MARK: - Side question to a card's agent

    /// `GET /ask?id=&q=` — a "BTW" query forked off the card's agent session; the answer is plain
    /// text and takes as long as the agent takes (10-30 s), hence the long timeout.
    public func ask(id: UUID, q: String) async throws -> String {
        let query = [URLQueryItem(name: "id", value: id.uuidString), URLQueryItem(name: "q", value: q)]
        let (data, _) = try await send(request("ask", query: query, timeout: 120))
        return String(decoding: data, as: UTF8.self)
    }
}
