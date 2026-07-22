import XCTest
@testable import PetriVZCore

/// The control-socket request and response shapes. Both sides of this wire are
/// hand-written — `crates/petri` matches on these exact strings — so the
/// spellings are asserted literally rather than left to the encoder.
final class ControlProtocolTests: XCTestCase {
    private func decodeRequest(_ json: String) throws -> HelperRequest {
        try JSONDecoder().decode(HelperRequest.self, from: Data(json.utf8))
    }

    private func encode(_ response: HelperResponse) throws -> [String: Any] {
        let data = try JSONEncoder().encode(response)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }

    // MARK: - Requests

    func testValuelessRequestTypesDecode() throws {
        guard case .status = try decodeRequest(#"{"type":"status"}"#) else {
            return XCTFail("expected .status")
        }
        guard case .stop = try decodeRequest(#"{"type":"stop"}"#) else {
            return XCTFail("expected .stop")
        }
        guard case .teardown = try decodeRequest(#"{"type":"teardown"}"#) else {
            return XCTFail("expected .teardown")
        }
    }

    func testDispatchRequestCarriesItsPayload() throws {
        let request = try decodeRequest(#"{"type":"dispatch","request":{"id":"req-1"}}"#)
        guard case .dispatch(let payload) = request else {
            return XCTFail("expected .dispatch")
        }
        guard case .object(let fields) = payload, case .string(let requestID)? = fields["id"] else {
            return XCTFail("expected an object payload with a string id")
        }
        XCTAssertEqual(requestID, "req-1")
    }

    /// Extra keys are ignored rather than rejected, so the Rust side can add a
    /// field without requiring a lockstep helper release.
    func testUnknownKeysAreIgnored() throws {
        guard case .status = try decodeRequest(#"{"type":"status","extra":true}"#) else {
            return XCTFail("expected .status")
        }
    }

    func testUnknownRequestTypeIsRejectedByName() {
        XCTAssertThrowsError(try decodeRequest(#"{"type":"restart"}"#)) { error in
            XCTAssertTrue(
                String(describing: error).contains("unknown request type 'restart'"),
                "expected the rejected type to be named, got \(error)"
            )
        }
    }

    func testDispatchWithoutARequestPayloadIsRejected() {
        XCTAssertThrowsError(try decodeRequest(#"{"type":"dispatch"}"#))
    }

    func testRequestWithoutATypeIsRejected() {
        XCTAssertThrowsError(try decodeRequest(#"{"request":{}}"#))
    }

    // MARK: - Responses

    func testSimpleStatusResponsesUseTheirExactSpellings() throws {
        XCTAssertEqual(try encode(.starting)["status"] as? String, "starting")
        XCTAssertEqual(try encode(.ready)["status"] as? String, "ready")
        XCTAssertEqual(try encode(.stopped)["status"] as? String, "stopped")
    }

    /// The only response whose wire spelling differs from its Swift case name.
    /// `teardownComplete` would encode as camelCase under any default the
    /// encoder picked, and the Rust side matches on snake_case.
    func testTeardownCompleteIsSnakeCaseOnTheWire() throws {
        XCTAssertEqual(try encode(.teardownComplete)["status"] as? String, "teardown_complete")
    }

    func testDispatchResultCarriesTheGuestPayloadUnderResult() throws {
        let payload = JSONValue.object(["status": .string("success")])
        let encoded = try encode(.dispatchResult(payload))

        XCTAssertEqual(encoded["status"] as? String, "dispatch_result")
        let result = try XCTUnwrap(encoded["result"] as? [String: Any])
        XCTAssertEqual(result["status"] as? String, "success")
    }

    func testErrorCarriesItsMessage() throws {
        let encoded = try encode(.error("VM is not ready"))

        XCTAssertEqual(encoded["status"] as? String, "error")
        XCTAssertEqual(encoded["message"] as? String, "VM is not ready")
        XCTAssertNil(encoded["result"], "an error response carries no result")
    }

    /// Responses that carry nothing beyond their status must not emit null
    /// placeholders for the unused keys.
    func testStatusOnlyResponsesCarryNoOtherKeys() throws {
        XCTAssertEqual(try encode(.ready).count, 1)
        XCTAssertEqual(try encode(.teardownComplete).count, 1)
    }
}
