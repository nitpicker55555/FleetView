import FleetViewAudit
import Foundation

/// A POST JSON body as query-shaped params (`WebBodyParams`), the merge the server applies to
/// /type, /key and /action: the body wins over the query, and a GET (no body) is exactly what it
/// always was. `/ntfy` instead reads `bodyParams` — the body's keys alone — so a key in the query
/// string never counts there.
final class PostBodyTests: XCTestCase {

    func testStringsPassThroughAsTheyAre() {
        XCTAssertEqual(WebBodyParams.params(Data(#"{"text":"hi there","empty":""}"#.utf8)),
                       ["text": "hi there", "empty": ""])
    }

    func testBooleansBecomeOneAndZeroNotTrueAndFalse() {
        // The handlers compare against "1"/"0"; JSON true/false must not arrive as "true"/"false".
        XCTAssertEqual(WebBodyParams.params(Data(#"{"enter":true,"wait":false}"#.utf8)),
                       ["enter": "1", "wait": "0"])
    }

    func testWholeNumbersHaveNoDecimalPoint() {
        XCTAssertEqual(WebBodyParams.params(Data(#"{"limit":120,"nth":2}"#.utf8)),
                       ["limit": "120", "nth": "2"])
    }

    func testFractionalNumbersUseTheirShortestForm() {
        XCTAssertEqual(WebBodyParams.params(Data(#"{"after":12.5}"#.utf8)), ["after": "12.5"])
    }

    func testNestedValuesAndArraysAreSkipped() {
        // None of these routes read one; stringifying it would be a surprise in the handler.
        XCTAssertEqual(WebBodyParams.params(Data(#"{"opts":{"a":1},"list":[1,2],"text":"x"}"#.utf8)),
                       ["text": "x"])
    }

    func testAnUnusableBodyIsNil() {
        XCTAssertNil(WebBodyParams.params(Data()))                    // GET: no body at all
        XCTAssertNil(WebBodyParams.params(Data([0xff, 0xfe])))        // not UTF-8
        XCTAssertNil(WebBodyParams.params(Data(#"[1,2]"#.utf8)))      // not an object
        XCTAssertNil(WebBodyParams.params(Data(#""just a string""#.utf8)))
        XCTAssertNil(WebBodyParams.params(Data(#"{"a":1"#.utf8)))     // not valid JSON
    }

    func testTheBodyWinsOverTheQuery() {
        let merged = WebBodyParams.merged(query: ["id": "from-query", "text": "from-query"],
                                          body: Data(#"{"id":"from-body"}"#.utf8))
        XCTAssertEqual(merged, ["id": "from-body", "text": "from-query"])
    }

    func testAnUnusableBodyLeavesTheQueryExactlyAsItWas() {
        // This is what keeps the web page and the CLI unchanged: their GET carries no body.
        let query = ["id": "abc", "text": "hello", "enter": "1"]
        XCTAssertEqual(WebBodyParams.merged(query: query, body: Data()), query)
        XCTAssertEqual(WebBodyParams.merged(query: query, body: Data(#"not json"#.utf8)), query)
    }

    func testTheBodyParamsViewIsTheBodyAlone() {
        // What /ntfy's rule reads: the body's keys without the query's, so a key in the query
        // alone (a cross-site form's action URL) can never mutate. Empty without a usable body,
        // which is exactly a GET.
        XCTAssertEqual(WebBodyParams.bodyParams(Data(#"{"topic":"t","server":"https://n.example"}"#.utf8)),
                       ["topic": "t", "server": "https://n.example"])
        XCTAssertEqual(WebBodyParams.bodyParams(Data()), [:], "no body ⇒ no body keys, like a GET")
        XCTAssertEqual(WebBodyParams.bodyParams(Data(#"not json"#.utf8)), [:])
        XCTAssertEqual(WebBodyParams.bodyParams(Data(#"[1,2]"#.utf8)), [:])
    }
}
