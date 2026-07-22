import Darwin

/// A helper-level failure carrying a human-readable message. The message is
/// what reaches the Rust side inside an `error` control response, so it is
/// written to be actionable on its own.
public struct HelperError: Error, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// A failed syscall, capturing `errno` at construction time.
///
/// The capture has to happen in `init` rather than lazily in `description`:
/// `errno` is thread-local and clobbered by the next failing call, so reading
/// it later would report an unrelated error.
struct POSIXError: Error, CustomStringConvertible {
    let operation: String
    let code: Int32

    init(_ operation: String) {
        self.operation = operation
        self.code = errno
    }

    var description: String {
        "\(operation) failed: \(String(cString: strerror(code)))"
    }
}
