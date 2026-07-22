import Darwin
import XCTest
@testable import PetriVZCore

/// End-to-end coverage of one control-socket exchange: bytes in, bytes out,
/// through the real decoder, the real `VMController`, and the real encoder.
///
/// No VM is ever started. A freshly constructed controller sits in `.starting`
/// with no `VZVirtualMachine`, which is enough to exercise every request type
/// — and is the only state reachable without the virtualization entitlement.
final class ControlServerTests: XCTestCase {
    /// Run one request through `ControlServer.handle` over a socket pair and
    /// return the raw response bytes.
    ///
    /// The request is written before `handle` runs, so its read is satisfied
    /// immediately; `handle` closes its own end, which is what lets the read
    /// below terminate.
    private func exchange(_ request: String, controller: VMController) throws -> String {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0, "socketpair() failed")
        addTeardownBlock { close(fds[1]) }

        try writeAll(fd: fds[1], data: Data(request.utf8))
        let server = ControlServer(socketPath: "/unused", controller: controller)
        server.handle(fds[0])

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fds[1], &buffer, buffer.count)
            if count <= 0 {
                break
            }
            response.append(contentsOf: buffer[0..<count])
        }
        return try XCTUnwrap(String(bytes: response, encoding: .utf8))
    }

    private func controller() throws -> VMController {
        VMController(args: try Args.parse(baseLinuxArgv()[...]))
    }

    private func fields(_ raw: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        return try XCTUnwrap(object as? [String: Any])
    }

    /// Every response is one line terminated by a newline — the framing the
    /// `petri` side reads with the same delimiter.
    func testResponseIsASingleNewlineTerminatedFrame() throws {
        let raw = try exchange(#"{"type":"status"}"# + "\n", controller: try controller())

        XCTAssertTrue(raw.hasSuffix("\n"), "response must be newline-terminated")
        XCTAssertEqual(raw.filter { $0 == "\n" }.count, 1, "response must be exactly one frame")
    }

    func testStatusOnAFreshControllerReportsStarting() throws {
        let raw = try exchange(#"{"type":"status"}"# + "\n", controller: try controller())
        XCTAssertEqual(try fields(raw)["status"] as? String, "starting")
    }

    /// Stopping a controller that never started a VM still settles it into
    /// `stopped`, so `petri` sees a terminal state instead of a hang.
    func testStopSettlesTheControllerIntoStopped() throws {
        let controller = try controller()

        let stopped = try exchange(#"{"type":"stop"}"# + "\n", controller: controller)
        XCTAssertEqual(try fields(stopped)["status"] as? String, "stopped")

        let after = try exchange(#"{"type":"status"}"# + "\n", controller: controller)
        XCTAssertEqual(try fields(after)["status"] as? String, "stopped")
    }

    func testTeardownReportsCompletionAndStopsTheController() throws {
        let controller = try controller()

        let teardown = try exchange(#"{"type":"teardown"}"# + "\n", controller: controller)
        XCTAssertEqual(try fields(teardown)["status"] as? String, "teardown_complete")

        let after = try exchange(#"{"type":"status"}"# + "\n", controller: controller)
        XCTAssertEqual(try fields(after)["status"] as? String, "stopped")
    }

    /// Dispatching before the guest is ready is refused rather than attempted
    /// against a VM that does not exist.
    func testDispatchBeforeReadyIsRefused() throws {
        let request = #"{"type":"dispatch","request":{"id":"req-1"}}"# + "\n"
        let raw = try exchange(request, controller: try controller())

        let response = try fields(raw)
        XCTAssertEqual(response["status"] as? String, "error")
        XCTAssertEqual(response["message"] as? String, "VM is not ready")
    }

    /// A malformed or unknown request produces an error *response*, not a
    /// dropped connection: the caller is blocked reading a frame, so failing
    /// silently would hang it until its own timeout.
    func testMalformedRequestsStillGetAnErrorFrame() throws {
        for request in [
            "not json\n",
            #"{"type":"restart"}"# + "\n",
            #"{"missing":"type"}"# + "\n",
            #"{"type":"dispatch"}"# + "\n",
        ] {
            let raw = try exchange(request, controller: try controller())
            XCTAssertTrue(raw.hasSuffix("\n"), "\(request) got an unterminated response")
            XCTAssertEqual(
                try fields(raw)["status"] as? String,
                "error",
                "\(request) should produce an error response"
            )
        }
    }

    func testUnknownRequestTypeIsNamedInTheErrorMessage() throws {
        let raw = try exchange(#"{"type":"restart"}"# + "\n", controller: try controller())
        let message = try XCTUnwrap(try fields(raw)["message"] as? String)
        XCTAssertTrue(message.contains("unknown request type 'restart'"), "got \(message)")
    }
}
