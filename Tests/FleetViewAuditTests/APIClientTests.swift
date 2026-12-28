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
}
