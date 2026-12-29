import FleetViewClient
import Foundation

/// The client end of the /stream doorbell: decoding the server's text frames into the shared wire
/// types, and the URL the socket goes to. The socket itself needs a server, so these tests pin the
/// codec; the round trip against a live hub is the app's job.
final class StreamClientTests: XCTestCase {

    private static func sorted() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    func testTheSocketGoesToWsOrWssOnStream() {
        let http = StreamClient(base: URL(string: "http://192.168.1.9:8080/")!, token: "t")
        XCTAssertEqual(http.url, URL(string: "ws://192.168.1.9:8080/stream"))
        let https = StreamClient(base: URL(string: "https://studio.tailnet.ts.net:8080/base")!, token: "t")
        XCTAssertEqual(https.url, URL(string: "wss://studio.tailnet.ts.net:8080/stream"))
    }

    func testDecodeEventReadsEveryKindTheHubSends() {
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"hello","api":2,"machine":{"id":"m","name":"Studio","port":8080}}"#),
                       StreamEvent(t: .hello, api: 2,
                                   machine: WebSnapshot.Machine(id: "m", name: "Studio",
                                                                 host: nil, lan: nil, tailscale: nil, port: 8080)))
        XCTAssertEqual(StreamClient.decodeEvent(##"{"t":"state","etag":"\"abc\""}"##),
                       StreamEvent(t: .state, etag: "\"abc\""))
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"conv","id":"t1"}"#), StreamEvent(t: .conv, id: "t1"))
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"attn","attn":"needsYou","id":"t1","name":"one","pm":true,"prompt":"fix it"}"#),
                       StreamEvent(t: .attn, id: "t1", attn: .needsYou, name: "one", prompt: "fix it", pm: true))
        // The two new events: bare, exactly what StreamHub broadcasts when they change.
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"files"}"#), StreamEvent(t: .files))
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"pm"}"#), StreamEvent(t: .pm))
    }

    func testDecodeEventIgnoresWhatIsNotAnEvent() {
        XCTAssertNil(StreamClient.decodeEvent(#"{"t":"ping"}"#))   // unknown kind
        XCTAssertNil(StreamClient.decodeEvent(#"{"t":"conv"}"# + "x"))  // not JSON — ignored, not fatal
        XCTAssertNil(StreamClient.decodeEvent(""))
    }

    func testTheNewEventsEncodeToExactlyTheseBytes() throws {
        // StreamHub broadcasts StreamEvent(t: .files) with nothing else set; the frame on the wire.
        XCTAssertEqual(String(decoding: try Self.sorted().encode(StreamEvent(t: .files)), as: UTF8.self),
                       #"{"t":"files"}"#)
        XCTAssertEqual(String(decoding: try Self.sorted().encode(StreamEvent(t: .pm)), as: UTF8.self),
                       #"{"t":"pm"}"#)
    }

    func testSubscribeCommandEncodes() throws {
        let data = try Self.sorted().encode(StreamCommand.subscribe(["a", "b"]))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"ids":["a","b"],"t":"sub"}"#)
        XCTAssertEqual(try JSONDecoder().decode(StreamCommand.self, from: data), .subscribe(["a", "b"]))
    }

    func testTermControlFrames() throws {
        let enc = Self.sorted()
        XCTAssertEqual(String(decoding: try enc.encode(TermControl.resize(cols: 80, rows: 24)), as: UTF8.self),
                       #"{"cols":80,"rows":24,"t":"resize"}"#)
        let back = try JSONDecoder().decode(TermControl.self, from: Data(#"{"t":"resize","cols":60,"rows":20}"#.utf8))
        XCTAssertEqual(back, TermControl(t: .resize, cols: 60, rows: 20))
    }
}
