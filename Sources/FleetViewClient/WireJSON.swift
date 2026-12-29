import Foundation

/// The encoders the server's JSON answers are built with, shared so a moved wire type is encoded
/// the same way on both sides.
///
/// `.withoutEscapingSlashes`: `JSONSerialization` escapes `/` as `\/` by default — it does not
/// leave it alone — and so does `JSONEncoder`'s default, which is still what builds the
/// ETag-pinned `/state` and `/conversation` answers. So the phase-5 answers encoded here emit `/`
/// where the old JSONSerialization-built answers wrote `\/`; no ETag drifts from that, because
/// only `/state` and `/conversation` (unchanged encoder, bytes pinned including the `\/`) and
/// `/files` (raw passthrough of `fleetview-send`'s bytes) carry ETags. `.sortedKeys` is what the
/// ETags are taken over (see `HTTPReply.etag`): a server's answer has to come out in the same
/// order on every call.
public enum FleetWire {
    /// The wire encoder: sorted keys, slashes as they are, ISO-8601 dates (fleet triggers carry
    /// `Date`s; the two-step JSONSerialization round trip used to stringify them the same way).
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    /// Encode one wire value; `Data("{}".utf8)` if encoding somehow fails (it cannot for these
    /// types, but a route must never crash on an answer).
    public static func encode<T: Encodable>(_ value: T) -> Data {
        (try? encoder.encode(value)) ?? Data("{}".utf8)
    }
}

/// The `{"error":"…"}` a route answers with a 4xx/5xx — what the app shows as the failure's text.
public struct ErrorReply: Codable, Sendable, Equatable {
    public let error: String
    public init(error: String) { self.error = error }
}
