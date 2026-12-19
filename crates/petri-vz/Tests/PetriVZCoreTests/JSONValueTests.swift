import XCTest
@testable import PetriVZCore

/// `JSONValue` is the helper's pass-through representation for dispatch
/// frames: the Rust side encodes a request, the helper decodes it into
/// `JSONValue` and re-encodes it onto the guest vsock, and petri-guest parses
/// the result with serde. Anything this type loses or rewrites in the middle
/// is a wire break between two languages that never see each other's types.
final class JSONValueTests: XCTestCase {
    private func roundTrip(_ json: String) throws -> String {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try XCTUnwrap(String(bytes: try encoder.encode(value), encoding: .utf8))
    }

    /// The one that would bite hardest. `JSONValue.number` is a `Double`, so
    /// an integer survives only if the encoder writes it back without a
    /// fractional part: serde rejects `1.0` for a `u64`, so `protocol_version`
    /// arriving as `1.0` would fail every dispatch on the guest.
    func testIntegersDoNotAcquireAFractionalPart() throws {
        XCTAssertEqual(try roundTrip(#"{"protocol_version":1}"#), #"{"protocol_version":1}"#)
        XCTAssertEqual(try roundTrip(#"{"timeout_ms":30000}"#), #"{"timeout_ms":30000}"#)
        XCTAssertEqual(try roundTrip(#"{"exit_code":0}"#), #"{"exit_code":0}"#)
        XCTAssertEqual(try roundTrip(#"{"exit_code":-1}"#), #"{"exit_code":-1}"#)
    }

    /// Booleans must not decay into numbers. `Bool` is tried before `Double`
    /// in the decoder for exactly this reason.
    func testBooleansStayBooleans() throws {
        XCTAssertEqual(try roundTrip(#"{"output_truncated":true}"#), #"{"output_truncated":true}"#)
        XCTAssertEqual(try roundTrip(#"{"output_truncated":false}"#), #"{"output_truncated":false}"#)
    }

    func testNullIsPreservedRatherThanDropped() throws {
        XCTAssertEqual(try roundTrip(#"{"stdin":null}"#), #"{"stdin":null}"#)
    }

    func testStringsWithJSONSignificantCharactersRoundTrip() throws {
        XCTAssertEqual(try roundTrip(#"{"a":"quote\" brace} newline\n"}"#), #"{"a":"quote\" brace} newline\n"}"#)
    }

    /// A frame carrying a literal newline inside a string is the case that
    /// would break newline-delimited framing if it were emitted raw. JSON
    /// escaping is what keeps one frame on one line.
    func testEncodedFramesNeverContainARawNewline() throws {
        let encoded = try roundTrip(#"{"command":"echo one\ntwo"}"#)
        XCTAssertFalse(encoded.contains("\n"), "a raw newline would split the frame in two")
    }

    func testNestedStructureIsPreserved() throws {
        let json = #"{"args":{"argv":["sh","-c","true"],"env":{"HOME":"~"}},"id":"req-1"}"#
        XCTAssertEqual(try roundTrip(json), json)
    }

    /// Foundation's `JSONEncoder` escapes forward slashes, so `/bin` goes out
    /// as `\/bin`. That is valid JSON and serde unescapes it back to `/bin`,
    /// so the guest is unaffected — but nearly every dispatch frame carries a
    /// path (`cwd`, `PATH`, file arguments), so the transformation is on the
    /// hot path and pinned here rather than discovered while reading a log.
    func testForwardSlashesAreEscapedButSemanticallyUnchanged() throws {
        let encoded = try roundTrip(#"{"cwd":"/workspace/src"}"#)
        XCTAssertEqual(encoded, #"{"cwd":"\/workspace\/src"}"#)

        let reparsed = try JSONSerialization.jsonObject(with: Data(encoded.utf8))
        let fields = try XCTUnwrap(reparsed as? [String: Any])
        XCTAssertEqual(fields["cwd"] as? String, "/workspace/src")
    }

    func testEmptyContainersRoundTrip() throws {
        XCTAssertEqual(try roundTrip(#"{"argv":[],"env":{}}"#), #"{"argv":[],"env":{}}"#)
    }

    func testTopLevelArrayRoundTrips() throws {
        XCTAssertEqual(try roundTrip(#"[1,"two",null,true]"#), #"[1,"two",null,true]"#)
    }

    /// The precision ceiling, pinned rather than fixed. Doubles carry 53 bits
    /// of integer precision, so a u64 above 2^53 would come back changed. No
    /// petri protocol field is that large today — this test exists so that if
    /// one is ever added, the failure names the cause instead of surfacing as
    /// a corrupted value on the guest.
    func testIntegersWithinDoublePrecisionAreExact() throws {
        let maxExact = Int64(1) << 53
        XCTAssertEqual(try roundTrip(#"{"n":\#(maxExact)}"#), #"{"n":\#(maxExact)}"#)
    }
}
