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
