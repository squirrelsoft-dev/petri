import Darwin
import XCTest
@testable import PetriVZCore

/// Framing tests for `BufferedReader`, which turns a byte stream into
/// newline-delimited frames on both the control socket and the guest vsock.
final class BufferedReaderTests: XCTestCase {
    /// A reader over a pipe already holding `payload`, with the write end
    /// closed.
    ///
    /// Everything is written up front and the writer closed before the first
    /// read, so every `readLine()` either returns or hits EOF. A test that
    /// wrote concurrently could block forever on a regression instead of
    /// failing, which is worse than a wrong answer.
    private func reader(over payload: String, chunkSize: Int = 64 * 1024) throws -> BufferedReader {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0, "pipe() failed")
        addTeardownBlock { close(fds[0]) }

        let data = Data(payload.utf8)
        XCTAssertLessThan(data.count, 16 * 1024, "payload must fit the pipe buffer to avoid blocking")
        try writeAll(fd: fds[1], data: data)
        close(fds[1])

        return BufferedReader(fd: fds[0], chunkSize: chunkSize)
    }

    /// The failable initializer is deliberate: a frame that is not valid
    /// UTF-8 should fail the test loudly rather than arrive carrying
    /// replacement characters.
    private func line(_ reader: BufferedReader) throws -> String {
        try XCTUnwrap(String(bytes: try reader.readLine(), encoding: .utf8))
    }

    func testReadsASingleFrame() throws {
        let reader = try reader(over: "{\"type\":\"status\"}\n")
        XCTAssertEqual(try line(reader), #"{"type":"status"}"#)
    }

    /// The delimiter is stripped and bytes past it are retained, so two frames
    /// delivered in one `read()` come back as two frames.
    func testRetainsBytesPastTheDelimiterForTheNextCall() throws {
        let reader = try reader(over: "first\nsecond\nthird\n")
        XCTAssertEqual(try line(reader), "first")
        XCTAssertEqual(try line(reader), "second")
        XCTAssertEqual(try line(reader), "third")
    }

    /// A frame longer than one `read()` has to be assembled across chunks.
    /// This is the case a naive implementation gets wrong, and the real chunk
    /// size (64 KiB) is large enough that it would never show up in practice
    /// until a genuinely large dispatch payload arrived.
    func testAssemblesAFrameSpanningManyChunks() throws {
        let payload = String(repeating: "abcdefghij", count: 40)
        let reader = try reader(over: payload + "\n", chunkSize: 4)
        XCTAssertEqual(try line(reader), payload)
    }

    func testAssemblesMultipleFramesAcrossChunkBoundaries() throws {
        let reader = try reader(over: "alpha\nbravo\ncharlie\n", chunkSize: 3)
        XCTAssertEqual(try line(reader), "alpha")
        XCTAssertEqual(try line(reader), "bravo")
        XCTAssertEqual(try line(reader), "charlie")
    }

    func testAnEmptyFrameIsAFrame() throws {
        let reader = try reader(over: "\nafter\n")
        XCTAssertEqual(try line(reader), "")
        XCTAssertEqual(try line(reader), "after")
    }

    /// A peer that writes a frame and closes without a trailing newline still
    /// delivered a frame.
    func testUnterminatedTrailingDataIsReturnedAtEOF() throws {
        let reader = try reader(over: "terminated\nunterminated")
        XCTAssertEqual(try line(reader), "terminated")
        XCTAssertEqual(try line(reader), "unterminated")
    }

    func testEOFWithNothingBufferedThrows() throws {
        let reader = try reader(over: "")
        XCTAssertThrowsError(try reader.readLine()) { error in
            XCTAssertTrue(
                String(describing: error).contains("connection closed before a response frame"),
                "got \(error)"
            )
        }
    }

    /// Reading past the last frame reports the hangup rather than returning an
    /// empty frame, which would otherwise be indistinguishable from a real
    /// empty one and get handed to the JSON decoder.
    func testReadingPastTheLastFrameThrows() throws {
        let reader = try reader(over: "only\n")
        XCTAssertEqual(try line(reader), "only")
        XCTAssertThrowsError(try reader.readLine())
    }

    /// `writeAll` loops over partial writes; a payload well past a typical
    /// single-write size exercises that loop end to end.
    func testWriteAllDeliversEveryByte() throws {
        let payload = String(repeating: "0123456789", count: 800)
        let reader = try reader(over: payload + "\n", chunkSize: 1024)
        XCTAssertEqual(try line(reader), payload)
    }
}
