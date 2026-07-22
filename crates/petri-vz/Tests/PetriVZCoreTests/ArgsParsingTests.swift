import XCTest
@testable import PetriVZCore

/// Covers the flag-to-field mapping. `ArgsValidationTests` covers the rules
/// that reject an otherwise well-formed argument list.
final class ArgsParsingTests: XCTestCase {
    func testDefaultsWhenOnlyRequiredFlagsAreGiven() throws {
        let args = try Args.parse(baseLinuxArgv()[...])

        XCTAssertEqual(args.bootMode, "linux")
        XCTAssertEqual(args.dispatchPort, 7777)
        XCTAssertEqual(args.dispatchPort, dispatchPortDefault)
        XCTAssertEqual(args.guestReadyTimeoutSecs, 60)
        XCTAssertFalse(args.networkEnabled)
        XCTAssertFalse(args.exitOnGuestStop)
        XCTAssertEqual(args.auxiliaryDisks, [])
        XCTAssertEqual(args.dataDisks, [])
        XCTAssertNil(args.initrd)
        XCTAssertNil(args.artifactsDir)
        XCTAssertNil(args.nbdDisk)
    }

    func testEveryValueFlagLandsInItsOwnField() throws {
        let args = try Args.parse(baseLinuxArgv([
            "--initrd", "/images/initrd.img",
            "--artifacts-dir", "/run/petri/artifacts",
        ])[...])

        XCTAssertEqual(args.instanceID, "inst-1")
        XCTAssertEqual(args.controlSocket, "/run/petri/inst-1.sock")
        XCTAssertEqual(args.workspace, "/run/petri/inst-1/workspace")
        XCTAssertEqual(args.configDir, "/run/petri/inst-1/config")
        XCTAssertEqual(args.consoleLog, "/run/petri/inst-1/console.log")
        XCTAssertEqual(args.disk, "/images/base.img")
        XCTAssertEqual(args.kernel, "/images/vmlinuz")
        XCTAssertEqual(args.commandLine, "console=hvc0 root=/dev/vda")
        XCTAssertEqual(args.initrd, "/images/initrd.img")
        XCTAssertEqual(args.artifactsDir, "/run/petri/artifacts")
    }

    func testEFIFlagsLandInTheirOwnFields() throws {
        let args = try Args.parse(baseEFIArgv()[...])

        XCTAssertEqual(args.bootMode, "efi")
        XCTAssertEqual(args.efiVariableStore, "/images/efi-vars.bin")
        XCTAssertNil(args.kernel)
        XCTAssertNil(args.commandLine)
    }

    func testNbdDiskIsAnAlternativeBootDisk() throws {
        let argv = dropping("--disk", from: baseLinuxArgv()) + [
            "--nbd-disk", "nbd+unix:///run/petri/nbd.sock",
        ]
        let args = try Args.parse(argv[...])

        XCTAssertEqual(args.nbdDisk, "nbd+unix:///run/petri/nbd.sock")
        XCTAssertNil(args.disk)
    }

    /// The two repeatable flags accumulate independently and in flag order.
    /// Order is load-bearing: it decides guest device names (vda, vdb, ...),
    /// so an interleaved invocation must not shuffle either list.
    func testRepeatableDiskFlagsAccumulateInFlagOrder() throws {
        let args = try Args.parse(baseLinuxArgv([
            "--auxiliary-disk", "/images/aux-1.img",
            "--data-disk", "/images/data-1.img",
            "--auxiliary-disk", "/images/aux-2.img",
            "--data-disk", "nbd://127.0.0.1:10809/scratch",
        ])[...])

        XCTAssertEqual(args.auxiliaryDisks, ["/images/aux-1.img", "/images/aux-2.img"])
        XCTAssertEqual(args.dataDisks, ["/images/data-1.img", "nbd://127.0.0.1:10809/scratch"])
    }

    /// The boolean flags take no value, so they must not swallow the token
    /// that follows them.
    func testBooleanFlagsDoNotConsumeTheNextArgument() throws {
        let args = try Args.parse(baseLinuxArgv([
            "--enable-network",
            "--exit-on-guest-stop",
            "--dispatch-port", "9000",
        ])[...])

        XCTAssertTrue(args.networkEnabled)
        XCTAssertTrue(args.exitOnGuestStop)
        XCTAssertEqual(args.dispatchPort, 9000)
    }

    func testLaterOccurrenceOfAScalarFlagWins() throws {
        let args = try Args.parse(baseLinuxArgv(["--instance-id", "inst-2"])[...])
        XCTAssertEqual(args.instanceID, "inst-2")
    }

    func testUnknownArgumentIsRejected() {
        assertParseFails(baseLinuxArgv(["--nope"]), contains: "unknown argument '--nope'")
    }

    func testFlagMissingItsValueIsRejected() {
        assertParseFails(baseLinuxArgv(["--kernel"]), contains: "--kernel requires a value")
    }

    /// Characterization, not endorsement. The parser takes the next token
    /// verbatim, so omitting a value consumes the *following flag* as that
    /// value — and because the result is non-empty, `validate()` waves it
    /// through. The helper then fails later, trying to open a kernel at the
    /// path "--initrd". Worth knowing when reading a confusing boot failure.
    func testAnOmittedValueSwallowsTheFollowingFlag() throws {
        let argv = setting("--kernel", to: "--initrd", in: baseLinuxArgv())
        let args = try Args.parse(argv[...])
        XCTAssertEqual(args.kernel, "--initrd")
    }

    func testDispatchPortAcceptsTheFullUInt32Range() throws {
        let args = try Args.parse(baseLinuxArgv(["--dispatch-port", "4294967295"])[...])
        XCTAssertEqual(args.dispatchPort, UInt32.max)
    }

    func testDispatchPortRejectsNonPositiveAndNonNumericValues() {
        for value in ["0", "-1", "abc", "", "7777.5", "4294967296"] {
            assertParseFails(
                baseLinuxArgv(["--dispatch-port", value]),
                contains: "invalid --dispatch-port '\(value)'"
            )
        }
    }

    func testGuestReadyTimeoutAcceptsAFractionalValue() throws {
        let args = try Args.parse(baseLinuxArgv(["--guest-ready-timeout-secs", "2.5"])[...])
        XCTAssertEqual(args.guestReadyTimeoutSecs, 2.5)
    }

    /// `inf` parses as a `Double` and is greater than zero, so it would slip
    /// past a bare `> 0` check and disable the timeout entirely — turning a
    /// failed boot into a hang, which is the exact outcome the flag exists to
    /// prevent. `nan` fails `> 0` already, but is covered here so the two stay
    /// rejected together.
    func testGuestReadyTimeoutRejectsNonFiniteAndNonPositiveValues() {
        for value in ["0", "-5", "abc", "", "inf", "-inf", "nan"] {
            assertParseFails(
                baseLinuxArgv(["--guest-ready-timeout-secs", value]),
                contains: "invalid --guest-ready-timeout-secs '\(value)'"
            )
        }
    }

    func testEmptyArgumentListIsRejectedByValidation() {
        assertParseFails([], contains: "--instance-id is required")
    }
}
