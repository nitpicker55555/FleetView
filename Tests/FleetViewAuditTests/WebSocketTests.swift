import FleetViewClient
import Foundation

/// The server's WebSocket framing, against RFC 6455's own examples where it has them.
final class WebSocketTests: XCTestCase {
    func testAcceptKeyMatchesTheRFC() {
        // RFC 6455 §1.3.
        XCTAssertEqual(WebSocketCodec.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testUpgradeHeadersAreRecognised() {
        let ok = ["upgrade": "websocket", "connection": "keep-alive, Upgrade",
                  "sec-websocket-key": "x", "sec-websocket-version": "13"]
        XCTAssertTrue(WebSocketCodec.isUpgrade(ok))
        var old = ok; old["sec-websocket-version"] = "8"
        XCTAssertFalse(WebSocketCodec.isUpgrade(old))
        var plain = ok; plain["upgrade"] = nil
        XCTAssertFalse(WebSocketCodec.isUpgrade(plain))
    }

    /// The Origin rule on /stream and /term upgrades: a request that carries an Origin must be
    /// same-origin with the Host it asked for (scheme-agnostic, port included); one without an
    /// Origin — the iOS app, curl, the CLI — stays allowed.
    func testOriginMustMatchTheHostWhenPresent() {
        let host = "mini.local:8080"
        XCTAssertTrue(WebSocketCodec.checkOrigin("http://mini.local:8080", host: host))
        XCTAssertTrue(WebSocketCodec.checkOrigin("https://mini.local:8080", host: host), "scheme-agnostic")
        XCTAssertTrue(WebSocketCodec.checkOrigin("http://MINI.local:8080", host: host), "host names are case-insensitive")
        XCTAssertTrue(WebSocketCodec.checkOrigin(nil, host: host), "no Origin: the app, curl, the CLI")
        XCTAssertTrue(WebSocketCodec.checkOrigin("", host: host))
        XCTAssertFalse(WebSocketCodec.checkOrigin("http://evil.example", host: host), "another site")
        XCTAssertFalse(WebSocketCodec.checkOrigin("http://mini.local:8081", host: host), "a different port")
        XCTAssertFalse(WebSocketCodec.checkOrigin("http://mini.local", host: host), "port 80 is not 8080")
        XCTAssertFalse(WebSocketCodec.checkOrigin("null", host: host), "a sandboxed frame's Origin")
        XCTAssertFalse(WebSocketCodec.checkOrigin("not a url", host: host))
        XCTAssertFalse(WebSocketCodec.checkOrigin("http://mini.local:8080", host: nil), "Origin but no Host")
        // A Host without a port is port 80; bracketed IPv6 literals keep their port.
        XCTAssertTrue(WebSocketCodec.checkOrigin("http://mini.local", host: "mini.local"))
        XCTAssertTrue(WebSocketCodec.checkOrigin("http://[::1]:8080", host: "[::1]:8080"))
        XCTAssertFalse(WebSocketCodec.checkOrigin("http://[::1]:8081", host: "[::1]:8080"))
        XCTAssertTrue(WebSocketCodec.checkOrigin("http://192.168.1.9:8080", host: "192.168.1.9:8080"))
        XCTAssertFalse(WebSocketCodec.checkOrigin("http://192.168.1.9:8080", host: "192.168.1.9:9090"))
    }

    func testRFCExampleFrames() throws {
        // §5.7: a single-frame unmasked "Hello", and the same masked with 37 fa 21 3d.
        XCTAssertEqual([UInt8](WebSocketCodec.encode(.text("Hello"))), [0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f])
        let masked: [UInt8] = [0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58]
        XCTAssertEqual([UInt8](WebSocketCodec.encode(.text("Hello"), mask: [0x37, 0xfa, 0x21, 0x3d])), masked)
        var server = WebSocketCodec.Parser(requireMask: true)
        XCTAssertEqual(try server.push(Data(masked)), [.text("Hello")])
        // §5.7: a fragmented unmasked text message, "Hel" + "lo".
        var client = WebSocketCodec.Parser(requireMask: false)
        XCTAssertEqual(try client.push(Data([0x01, 0x03, 0x48, 0x65, 0x6c])), [])
        XCTAssertEqual(try client.push(Data([0x80, 0x02, 0x6c, 0x6f])), [.text("Hello")])
    }

    func testLengthsAcrossTheirEncodingsAndBytesArrivingOneAtATime() throws {
        for n in [0, 125, 126, 65535, 65536, 200_000] {
            let payload = Data((0..<n).map { UInt8($0 & 0xFF) })
            let wire = WebSocketCodec.encode(.binary(payload), mask: [1, 2, 3, 4])
            var p = WebSocketCodec.Parser(requireMask: true)
            if n <= 126 {
                var got: [WebSocketCodec.Message] = []
                for byte in wire { got += try p.push(Data([byte])) }
                XCTAssertEqual(got, [.binary(payload)], "n=\(n), byte by byte")
            } else {
                XCTAssertEqual(try p.push(wire), [.binary(payload)], "n=\(n)")
            }
        }
    }

    func testControlFramesInterleaveWithFragments() throws {
        var p = WebSocketCodec.Parser(requireMask: true)
        let m: [UInt8] = [9, 9, 9, 9]
        var wire = WebSocketCodec.encode(.text, Data("ab".utf8), fin: false, mask: m)
        wire += WebSocketCodec.encode(.ping(Data("hi".utf8)), mask: m)
        wire += WebSocketCodec.encode(.continuation, Data("cd".utf8), fin: true, mask: m)
        XCTAssertEqual(try p.push(wire), [.ping(Data("hi".utf8)), .text("abcd")])
    }

    func testCloseCarriesItsCode() throws {
        var p = WebSocketCodec.Parser(requireMask: false)
        XCTAssertEqual(try p.push(WebSocketCodec.encode(.close(code: 1001, reason: "going away"))),
                       [.close(code: 1001, reason: "going away")])
    }

    func testWhatTheServerMustRefuse() {
        var p = WebSocketCodec.Parser(requireMask: true)
        XCTAssertThrowsError(try p.push(WebSocketCodec.encode(.text("x")))) { XCTAssertEqual($0 as? WebSocketCodec.ProtocolError, .unmasked) }
        var big = WebSocketCodec.Parser(requireMask: true, maxMessage: 10)
        XCTAssertThrowsError(try big.push(WebSocketCodec.encode(.binary(Data(count: 11)), mask: [0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? WebSocketCodec.ProtocolError, .tooBig(11))
        }
        var stray = WebSocketCodec.Parser(requireMask: true)
        XCTAssertThrowsError(try stray.push(WebSocketCodec.encode(.continuation, Data(), mask: [0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? WebSocketCodec.ProtocolError, .unexpectedContinuation)
        }
        var badText = WebSocketCodec.Parser(requireMask: true)
        XCTAssertThrowsError(try badText.push(WebSocketCodec.encode(.text, Data([0xff, 0xfe]), mask: [0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? WebSocketCodec.ProtocolError, .badUTF8)
        }
    }
}

/// `/stream`'s messages and the rule for which status changes ring a notification.
final class StreamEventTests: XCTestCase {
    func testWhichChangesRing() {
        XCTAssertEqual(StreamEvent.attention(from: "working", to: "needsYou"), .needsYou)
        XCTAssertEqual(StreamEvent.attention(from: "idle", to: "needsYou"), .needsYou)
        XCTAssertEqual(StreamEvent.attention(from: "working", to: "idle"), .finished)
        XCTAssertEqual(StreamEvent.attention(from: "idle", to: "exited"), .exited)
        // Not news: no change, the first sight of a card, a card starting work, a shell going idle.
        XCTAssertNil(StreamEvent.attention(from: "idle", to: "idle"))
        XCTAssertNil(StreamEvent.attention(from: nil, to: "needsYou"))
        XCTAssertNil(StreamEvent.attention(from: "idle", to: "working"))
        XCTAssertNil(StreamEvent.attention(from: "shell", to: "idle"))
    }

    func testEventsRoundTripAndLeaveOutWhatTheyDoNotCarry() throws {
        let e = StreamEvent(t: .attn, id: "t1", attn: .finished, name: "one", prompt: "fix it")
        let data = try JSONEncoder().encode(e)
        XCTAssertEqual(try JSONDecoder().decode(StreamEvent.self, from: data), e)
        let keys = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(Set(keys.keys), ["t", "id", "attn", "name", "prompt"])
        let sub = try JSONDecoder().decode(StreamCommand.self, from: Data(#"{"t":"sub","ids":["a","b"]}"#.utf8))
        XCTAssertEqual(sub, .subscribe(["a", "b"]))
    }
}
