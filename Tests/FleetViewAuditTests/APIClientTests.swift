import FleetViewClient
import Foundation

/// Answers every request from a table, and remembers what was asked.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { let status: Int; let headers: [String: String]; let body: Data }
    nonisolated(unsafe) static var replies: [String: Reply] = [:]     // by path
    nonisolated(unsafe) static var seen: [URLRequest] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        var r = request
        // URLSession moves a body into a stream before it reaches a protocol; read it back.
        if r.httpBody == nil, let stream = r.httpBodyStream {
            stream.open(); var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
            stream.close(); r.httpBody = data
        }
        Self.seen.append(r)
        let reply = Self.replies[request.url!.path] ?? Reply(status: 404, headers: [:], body: Data())
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class APIClientTests: XCTestCase {
    private var api: APIClient!

    override func setUp() {
        StubProtocol.replies = [:]
        StubProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        api = APIClient(base: URL(string: "http://192.168.1.9:8080/")!, token: "fvd_secret",
                        session: URLSession(configuration: config))
    }

    func testEveryRequestCarriesTheToken() throws {
        StubProtocol.replies["/ping"] = .init(status: 200, headers: [:], body: Data(#"{"scope":"lan","id":"abc","api":1}"#.utf8))
        let api = self.api!
        let ping = try blocking { try await api.ping() }
        XCTAssertEqual(ping.id, "abc")
        XCTAssertEqual(StubProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fvd_secret")
    }

    func testALongPollSendsItsTagAndA304IsNotModified() throws {
        StubProtocol.replies["/state"] = .init(status: 304, headers: [:], body: Data())
        let api = self.api!
        let result = try blocking { try await api.state(etag: "\"abc\"", wait: 25) }
        guard case .notModified = result else { return XCTFail("304 was not notModified") }
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.value(forHTTPHeaderField: "If-None-Match"), "\"abc\"")
        XCTAssertEqual(req.url?.query, "wait=25")
        // The server may hold it 25 s; the timeout is for silence beyond that.
        XCTAssertEqual(req.timeoutInterval, 40)
    }

    func testFreshStateDecodesWithItsTag() throws {
        StubProtocol.replies["/state"] = .init(status: 200, headers: ["ETag": "\"t1\""], body: Data(WireTests.full.utf8))
        let api = self.api!
        let result = try blocking { try await api.state() }
        guard case .fresh(let snap, let etag) = result else { return XCTFail("no snapshot") }
        XCTAssertEqual(etag, "\"t1\"")
        XCTAssertEqual(snap.terminals.count, 2)
    }

    func testA401MeansPairAgain() throws {
        StubProtocol.replies["/state"] = .init(status: 401, headers: [:], body: Data())
        let api = self.api!
        XCTAssertThrowsError(try blocking { try await api.state() }) { error in
            XCTAssertEqual(error as? APIClient.Failure, .unauthorized)
        }
    }

    func testAPairingRefusalSaysWhyAndHowManyTriesAreLeft() throws {
        StubProtocol.replies["/pair"] = .init(status: 403, headers: [:],
                                              body: Data(#"{"error":"wrongCode","remaining":3}"#.utf8))
        let api = self.api!
        XCTAssertThrowsError(try blocking { try await api.pair(PairRequest(code: "x", name: "n", model: "m")) }) { error in
            XCTAssertEqual(error as? APIClient.Failure, .pairing(.wrongCode, remaining: 3))
        }
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "pairing sent a token it should not have")
        let body = try JSONDecoder().decode(PairRequest.self, from: req.httpBody ?? Data())
        XCTAssertEqual(body, PairRequest(code: "x", name: "n", model: "m"))
    }

    // MARK: - The routes the app uses

    private func query(of req: URLRequest) -> [String: String] {
        var out: [String: String] = [:]
        for item in URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            out[item.name] = item.value
        }
        return out
    }

    private func bodyDict(_ req: URLRequest) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as! [String: Any]
    }

    func testTypePostsAJSONBody() throws {
        StubProtocol.replies["/type"] = .init(status: 200, headers: [:],
                                              body: Data(#"{"ok":true,"submit":"submitted"}"#.utf8))
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let reply = try blocking { try await api.type(id: id, text: "run the tests", enter: true, wait: true, nonce: "n1") }
        XCTAssertEqual(reply, TypeReply(ok: true, submit: .submitted))
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fvd_secret")
        XCTAssertNil(req.url?.query, "the prompt must not sit in the URL")
        XCTAssertEqual(req.timeoutInterval, 30)
        let body = bodyDict(req)
        XCTAssertEqual(body["id"] as? String, id.uuidString)
        XCTAssertEqual(body["text"] as? String, "run the tests")
        XCTAssertEqual(body["enter"] as? Bool, true)
        XCTAssertEqual(body["wait"] as? Bool, true)
        XCTAssertEqual(body["nonce"] as? String, "n1")
    }

    func testTypeGetKeepsTheQueryFormForThePageAndTheCLI() throws {
        StubProtocol.replies["/type"] = .init(status: 200, headers: [:], body: Data(#"{"ok":true}"#.utf8))
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let reply = try blocking { try await api.typeGet(id: id, text: "hi", enter: false, wait: true, nonce: "n2") }
        XCTAssertEqual(reply, TypeReply(ok: true))
        let req = StubProtocol.seen.last!
        XCTAssertTrue(req.httpMethod == nil || req.httpMethod == "GET")
        XCTAssertNil(req.httpBody)
        XCTAssertEqual(query(of: req), ["id": id.uuidString, "text": "hi", "enter": "0", "wait": "1", "nonce": "n2"])
    }

    func testConversationSendsPagingParamsAndRemembersItsTagPerURL() throws {
        StubProtocol.replies["/conversation"] = .init(status: 200, headers: ["ETag": "\"e1\""],
                                                      body: Data(ConversationWireTests.pinnedShell.utf8))
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let first = try blocking { try await api.conversation(id: id, after: 12.5, session: "s1", wait: 25) }
        guard case .result(let conv, let etag) = first else { return XCTFail("no result") }
        XCTAssertEqual(etag, "\"e1\"")
        XCTAssertEqual(conv.info.status, "shell")
        let req = StubProtocol.seen.last!
        XCTAssertEqual(query(of: req), ["id": id.uuidString, "after": "12.5", "sess": "s1", "wait": "25"])
        XCTAssertEqual(req.timeoutInterval, 40)   // wait + the silence allowance, as /state does
        XCTAssertNil(req.value(forHTTPHeaderField: "If-None-Match"), "no tag held yet")

        // The next poll of the same URL carries the remembered tag; a 304 keeps it (not wipes it).
        StubProtocol.replies["/conversation"] = .init(status: 304, headers: [:], body: Data())
        let second = try blocking { try await api.conversation(id: id, after: 12.5, session: "s1", wait: 25) }
        guard case .notModified = second else { return XCTFail("304 was not notModified") }
        let req2 = StubProtocol.seen.last!
        XCTAssertEqual(req2.value(forHTTPHeaderField: "If-None-Match"), "\"e1\"")
        XCTAssertEqual(api.etags.tag(for: req2.url!), "\"e1\"")

        // A different window of the same card is a different URL with its own tag.
        _ = try blocking { try await api.conversation(id: id, before: 9) }
        XCTAssertNil(StubProtocol.seen.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func testConversationPromptsAndImages() throws {
        StubProtocol.replies["/conversation"] = .init(status: 200, headers: [:],
                                                      body: Data(ConversationWireTests.pinnedPrompts.utf8))
        let api = self.api!
        let prompts = try blocking { try await api.conversation(prompts: true) }
        guard case .prompts(let p, _) = prompts else { return XCTFail("no prompts") }
        XCTAssertEqual(p, ConvPrompts(prompts: [ConvPrompt(at: 10, text: "hi", ts: "2026-12-25T10:00:00.000Z")],
                                      session: "s1"))
        XCTAssertEqual(query(of: StubProtocol.seen.last!), ["prompts": "1"])

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        StubProtocol.replies["/conversation/image"] = .init(status: 200,
                                                            headers: ["Content-Type": "image/png"], body: png)
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let img = try blocking { try await api.conversationImage(id: id, at: 12345, n: 0) }
        XCTAssertEqual(img.data, png)
        XCTAssertEqual(img.mime, "image/png")
        XCTAssertEqual(query(of: StubProtocol.seen.last!), ["at": "12345", "n": "0", "id": id.uuidString])
    }

    func testKeyAndActionPostBodies() throws {
        StubProtocol.replies["/key"] = .init(status: 200, headers: [:], body: Data(#"{"ok":true}"#.utf8))
        StubProtocol.replies["/action"] = .init(status: 200, headers: [:], body: Data(#"{"ok":true}"#.utf8))
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        XCTAssertEqual(try blocking { try await api.key(id: id, "C-c") }, OkReply(ok: true))
        var req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(bodyDict(req)["k"] as? String, "C-c")
        XCTAssertEqual(bodyDict(req)["id"] as? String, id.uuidString)

        XCTAssertEqual(try blocking { try await api.action(id: id, do: "stop", name: "one", extra: ["why": "x"]) },
                       OkReply(ok: true))
        req = StubProtocol.seen.last!
        let body = bodyDict(req)
        XCTAssertEqual(body["do"] as? String, "stop")
        XCTAssertEqual(body["name"] as? String, "one")
        XCTAssertEqual(body["why"] as? String, "x")
    }

    func testUploadPostsRawBytes() throws {
        StubProtocol.replies["/upload"] = .init(status: 200, headers: [:],
            body: Data(#"{"path":"/tmp/fv-up/x.png","name":"x.png","bytes":"4"}"#.utf8))
        let api = self.api!
        let payload = Data([1, 2, 3, 4])
        let reply = try blocking { try await api.upload(name: "x.png", payload) }
        XCTAssertEqual(reply, UploadReply(path: "/tmp/fv-up/x.png", name: "x.png", bytes: "4"))
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.httpBody, payload)
        XCTAssertEqual(query(of: req), ["name": "x.png"])
    }

    func testCaptureAndRewind() throws {
        StubProtocol.replies["/capture"] = .init(status: 200, headers: [:], body: Data("screen text".utf8))
        StubProtocol.replies["/rewind"] = .init(status: 200, headers: [:], body: Data(#"{"ok":true}"#.utf8))
        let api = self.api!
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        XCTAssertEqual(try blocking { try await api.capture(id: id, lines: 50) }, "screen text")
        XCTAssertEqual(query(of: StubProtocol.seen.last!), ["id": id.uuidString, "lines": "50"])
        XCTAssertEqual(try blocking { try await api.rewind(id: id, text: "hi", nth: 2) }, RewindReply(ok: true))
        let req = StubProtocol.seen.last!
        XCTAssertEqual(query(of: req), ["id": id.uuidString, "text": "hi", "nth": "2"])
        XCTAssertEqual(req.timeoutInterval, 30)
    }

    func testNewTerminalAsksForACardInTheProjectAndDecodesItsId() throws {
        StubProtocol.replies["/new"] = .init(status: 200, headers: [:],
                                            body: Data(#"{"id":"01234567-89AB-CDEF-0123-456789ABCDEF"}"#.utf8))
        let api = self.api!
        let pid = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let reply = try blocking { try await api.newTerminal(projectId: pid) }
        XCTAssertEqual(reply, NewTerminalReply(id: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        XCTAssertEqual(query(of: StubProtocol.seen.last!), ["projectId": pid.uuidString])
    }

    func testProjectMoveSendsBothIds() throws {
        StubProtocol.replies["/project/move"] = .init(status: 200, headers: [:], body: Data(#"{"ok":true}"#.utf8))
        let api = self.api!
        let a = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let b = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        XCTAssertEqual(try blocking { try await api.moveProject(id: a, onto: b) }, OkReply(ok: true))
        XCTAssertEqual(query(of: StubProtocol.seen.last!), ["id": a.uuidString, "onto": b.uuidString])
    }

    func testWithBaseSharesTheETagMemory() {
        let other = api.with(base: URL(string: "http://100.101.7.23:8080/")!)
        XCTAssertTrue(other.etags === api.etags)
        XCTAssertEqual(other.base.absoluteString, "http://100.101.7.23:8080/")
        XCTAssertEqual(other.token, api.token)
    }
}
