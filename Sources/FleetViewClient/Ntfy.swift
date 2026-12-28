import Foundation

/// The optional ntfy hook for `attn` events (docs/design/2026-12-25-ios-client.md, "Without a paid
/// developer account"): a Mac-side setting that posts a card's attention events to an ntfy topic
/// (ntfy.sh or self-hosted), so the ntfy app on the phone shows them without APNs.
///
/// Off by default — it sends card names and prompts through a third party — and persisted in
/// state.json as the Optional `ntfy` field: absent or null means off. Sent from the StreamHub's
/// attn path, so it works headless.

/// The setting. `topic` empty or absent ⇒ off; `server` absent ⇒ ntfy.sh.
public struct NtfySetting: Codable, Sendable, Equatable {
    public var topic: String?
    public var server: String?

    public init(topic: String? = nil, server: String? = nil) {
        self.topic = topic; self.server = server
    }

    public static let defaultServer = "https://ntfy.sh"

    public var isOn: Bool {
        guard let t = topic?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return false }
        return t.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// The URL the event is POSTed to: `<server>/<topic>`. nil when off, or when the server is
    /// not an absolute http(s) URL — `URL(string:)` alone accepts almost anything (it percent-
    /// encodes spaces into a schemeless relative reference), so the scheme and host are checked.
    public func postURL() -> URL? {
        guard isOn, let topic else { return nil }
        let base = (server?.trimmingCharacters(in: .whitespaces).isEmpty == false
                    ? server! : Self.defaultServer)
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/\(topic)"),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }
}

/// `/ntfy` — what the route answers on every request (GET reports, POST may set): `ok`, and the
/// setting as it now stands.
public struct NtfyState: Codable, Sendable, Equatable {
    public let ok: Bool
    public let ntfy: NtfySetting?
    public init(ok: Bool, ntfy: NtfySetting? = nil) { self.ok = ok; self.ntfy = ntfy }
}

/// The `/ntfy` route's mutation rule, as a pure function so it is pinned by tests: what setting a
/// request leaves behind, or nil when the request changes nothing.
///
/// Mutations are POST-only and body-only: `topic`/`server`/`off` count only when they arrive in
/// the POST's JSON body, never in the query string. A GET is what a drive-by page can make the
/// Mac issue (`<img src="http://mac:8080/ntfy?topic=…&server=https://evil">`), and a cross-site
/// HTML form can put the same keys in a POST's action URL (`<form method=post
/// action="http://mac:8080/ntfy?topic=evil&server=https://evil">`) — either one in the query
/// would repoint the hook, and the hub would then POST card names and prompts to that server.
/// So the server hands this rule only the body's own keys (WebBodyParams.bodyParams, kept apart
/// from the query); a GET, or a POST with the keys only in the query, changes nothing, and every
/// request is answered with the current `NtfyState` either way.
public enum NtfyRoute {
    public static func mutation(method: String, body: [String: String]) -> NtfySetting? {
        guard method.uppercased() == "POST" else { return nil }
        if body["off"] == "1" { return .init() }
        if let topic = body["topic"] {
            return NtfySetting(topic: topic.isEmpty ? nil : topic, server: body["server"])
        }
        return nil
    }
}

public enum NtfyError: Error, Sendable, Equatable {
    /// The setting is off — no request is built.
    case disabled
    /// The setting is on but no URL could be built from it.
    case badURL
}

/// Posts one event to the topic. Fire-and-forget by construction: `post` hands the request to a
/// task on `queue` and returns at once, so a slow or dead ntfy server can never hold up the stream
/// hub's tick — the hub calls it from the attn path and does not wait.
public enum Ntfy {
    /// The publish request: `POST <server>/<topic>`, the event as the body, and `Title`/`Priority`/
    /// `Tags` as headers — ntfy's plain-publish shape. Built separately from `post` so tests can pin
    /// the exact request without a network.
    public static func request(_ setting: NtfySetting, title: String, message: String,
                               priority: String = "default", tags: String = "",
                               timeout: TimeInterval = 5) -> URLRequest? {
        guard let url = setting.postURL() else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(title, forHTTPHeaderField: "Title")
        req.setValue(priority, forHTTPHeaderField: "Priority")
        if !tags.isEmpty { req.setValue(tags, forHTTPHeaderField: "Tags") }
        req.httpBody = Data(message.utf8)
        return req
    }

    /// Post one event, if the setting is on. `done` (on `queue`) says how it went; the caller is
    /// never kept waiting. A dedicated session with a short timeout when none is given — the
    /// default session's timeouts are for the Mac, not for a notification.
    public static func post(_ setting: NtfySetting, title: String, message: String,
                            priority: String = "default", tags: String = "",
                            session: URLSession? = nil,
                            queue: DispatchQueue = DispatchQueue(label: "fun.puzhen.fleetview.ntfy"),
                            done: (@Sendable (Result<Void, Error>) -> Void)? = nil) {
        guard let req = request(setting, title: title, message: message, priority: priority, tags: tags)
        else {
            let why: NtfyError = setting.isOn ? .badURL : .disabled
            queue.async { done?(.failure(why)) }
            return
        }
        let session = session ?? Ntfy.session
        queue.async {
            let task = session.dataTask(with: req) { _, response, error in
                if let error { done?(.failure(error)); return }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                done?(code >= 200 && code < 300 ? .success(()) : .failure(NtfyError.badURL))
            }
            task.resume()
        }
    }

    /// The shared short-timeout session (per call site caching is the session's own job).
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.timeoutIntervalForResource = 8
        return URLSession(configuration: c)
    }()
}
