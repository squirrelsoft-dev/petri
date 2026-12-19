import Darwin
import Foundation

/// Writes a diagnostic line to stderr. stdout is reserved for nothing at all —
/// the helper's only structured output goes over the control socket — but the
/// `petri` CLI captures stderr to `petri-vz.stderr.log`, so this is where
/// anything worth reading after a failed boot ends up.
public func log(_ message: String) {
    fputs("petri-vz: \(message)\n", stderr)
    fflush(stderr)
}

/// Runs `body` over `path` as NUL-terminated bytes, for the C socket APIs.
func withPathBytes<T>(_ path: String, _ body: ([UInt8]) throws -> T) rethrows -> T {
    var bytes = Array(path.utf8)
    bytes.append(0)
    return try body(bytes)
}

/// Writes all of `data`, looping over partial writes and retrying on `EINTR`.
func writeAll(fd: Int32, data: Data) throws {
    try data.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else {
            return
        }

        var written = 0
        while written < data.count {
            let result = Darwin.write(fd, base.advanced(by: written), data.count - written)
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw POSIXError("write")
            }
            written += result
        }
    }
}

/// Reads newline-delimited frames from a file descriptor, buffering each
/// `read()` into a chunk and scanning for the `\n` delimiter rather than
/// issuing one syscall per byte. Bytes read past a frame's delimiter are
/// retained for the next `readLine()` call.
final class BufferedReader {
    private let fd: Int32
    private let chunkSize: Int
    private var pending = Data()

    init(fd: Int32, chunkSize: Int = 64 * 1024) {
        self.fd = fd
        self.chunkSize = chunkSize
    }

    func readLine() throws -> Data {
        while true {
            if let newline = pending.firstIndex(of: 0x0A) {
                let line = pending.subdata(in: pending.startIndex..<newline)
                pending.removeSubrange(pending.startIndex...newline)
                return line
            }

            var chunk = Data(count: chunkSize)
            let result = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, chunkSize)
            }
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw POSIXError("read")
            }
            if result == 0 {
                // EOF. A trailing unterminated frame is still a frame; only an
                // empty buffer means the peer hung up with nothing to say.
                if pending.isEmpty {
                    throw HelperError("connection closed before a response frame")
                }
                let line = pending
                pending.removeAll()
                return line
            }
            pending.append(chunk.prefix(result))
        }
    }
}
