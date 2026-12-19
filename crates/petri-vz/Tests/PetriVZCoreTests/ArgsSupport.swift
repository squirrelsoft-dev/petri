import XCTest
@testable import PetriVZCore

/// A complete, valid linux-boot argument list, plus `extra`.
///
/// `Args.validate()` only checks that these strings are non-empty, so the
/// paths do not have to exist — parsing tests stay off the filesystem.
/// `VMConfigurationTests` supplies real files where the Virtualization
/// attachments require them.
func baseLinuxArgv(_ extra: [String] = []) -> [String] {
    [
        "--instance-id", "inst-1",
        "--control-socket", "/run/petri/inst-1.sock",
        "--workspace", "/run/petri/inst-1/workspace",
        "--config-dir", "/run/petri/inst-1/config",
        "--console-log", "/run/petri/inst-1/console.log",
        "--disk", "/images/base.img",
        "--kernel", "/images/vmlinuz",
        "--command-line", "console=hvc0 root=/dev/vda",
    ] + extra
}

/// The same, for efi boot mode: no kernel or command line, plus a variable store.
func baseEFIArgv(_ extra: [String] = []) -> [String] {
    [
        "--instance-id", "inst-1",
        "--control-socket", "/run/petri/inst-1.sock",
        "--workspace", "/run/petri/inst-1/workspace",
        "--config-dir", "/run/petri/inst-1/config",
        "--console-log", "/run/petri/inst-1/console.log",
        "--disk", "/images/base.img",
        "--boot-mode", "efi",
        "--efi-variable-store", "/images/efi-vars.bin",
    ] + extra
}

/// `argv` without `flag` and the value that follows it.
func dropping(_ flag: String, from argv: [String]) -> [String] {
    guard let index = argv.firstIndex(of: flag), index + 1 < argv.count else {
        return argv
    }
    var copy = argv
    copy.removeSubrange(index...(index + 1))
    return copy
}

/// `argv` with `flag`'s value replaced by `value`.
func setting(_ flag: String, to value: String, in argv: [String]) -> [String] {
    guard let index = argv.firstIndex(of: flag), index + 1 < argv.count else {
        return argv + [flag, value]
    }
    var copy = argv
    copy[index + 1] = value
    return copy
}

/// Assert that parsing `argv` fails with a message containing `needle`.
///
/// The message is asserted on, not just the throw: these strings are what an
/// operator sees when the helper refuses to start, and a test that only
/// checked "it threw" would pass with the wrong diagnostic.
func assertParseFails(
    _ argv: [String],
    contains needle: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertThrowsError(try Args.parse(argv[...]), file: file, line: line) { error in
        let message = String(describing: error)
        XCTAssertTrue(
            message.contains(needle),
            "expected an error mentioning \"\(needle)\", got \"\(message)\"",
            file: file,
            line: line
        )
    }
}
