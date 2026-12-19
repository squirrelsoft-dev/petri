import XCTest
@testable import PetriVZCore

/// Covers the rules `Args.validate()` enforces once every flag has parsed.
final class ArgsValidationTests: XCTestCase {
    private let alwaysRequired = [
        "--instance-id",
        "--control-socket",
        "--workspace",
        "--config-dir",
        "--console-log",
    ]

    func testEachAlwaysRequiredFlagIsRequired() {
        for flag in alwaysRequired {
            assertParseFails(dropping(flag, from: baseLinuxArgv()), contains: "\(flag) is required")
        }
    }

    /// Present-but-empty is treated as absent. This matters because the helper
    /// is invoked programmatically: an unset variable on the `petri` side
    /// expands to an empty string rather than dropping the flag, and an empty
    /// path would otherwise reach Virtualization as the current directory.
    func testAnEmptyValueCountsAsMissing() {
        for flag in alwaysRequired {
            assertParseFails(
                setting(flag, to: "", in: baseLinuxArgv()),
                contains: "\(flag) is required"
            )
        }
    }

    func testExactlyOneBootDiskIsRequired() {
        assertParseFails(
            dropping("--disk", from: baseLinuxArgv()),
            contains: "exactly one of --disk or --nbd-disk is required"
        )
        assertParseFails(
            baseLinuxArgv(["--nbd-disk", "nbd://127.0.0.1:10809/boot"]),
            contains: "exactly one of --disk or --nbd-disk is required"
        )
    }

    /// An empty `--disk` must not satisfy the boot-disk requirement, or the
    /// XOR would be checked against a value that later fails to open.
    func testAnEmptyBootDiskDoesNotSatisfyTheRequirement() {
        assertParseFails(
            setting("--disk", to: "", in: baseLinuxArgv()),
            contains: "exactly one of --disk or --nbd-disk is required"
        )
    }

    func testLinuxBootRequiresKernelAndCommandLine() {
        for flag in ["--kernel", "--command-line"] {
            assertParseFails(
                dropping(flag, from: baseLinuxArgv()),
                contains: "\(flag) is required for linux boot mode"
            )
            assertParseFails(
                setting(flag, to: "", in: baseLinuxArgv()),
                contains: "\(flag) is required for linux boot mode"
            )
        }
    }

    /// `--initrd` stays optional under linux boot: the direct-Linux images
    /// boot without one.
    func testLinuxBootDoesNotRequireInitrd() throws {
        let args = try Args.parse(baseLinuxArgv()[...])
        XCTAssertNil(args.initrd)
    }

    func testEFIBootRequiresAVariableStore() {
        assertParseFails(
            dropping("--efi-variable-store", from: baseEFIArgv()),
            contains: "--efi-variable-store is required for efi boot mode"
        )
        assertParseFails(
            setting("--efi-variable-store", to: "", in: baseEFIArgv()),
            contains: "--efi-variable-store is required for efi boot mode"
        )
    }

    /// EFI boot rejects the linux-only flags outright rather than ignoring
    /// them: silently dropping a `--kernel` would boot whatever the variable
    /// store points at, which is not what the caller asked for.
    func testEFIBootRejectsLinuxOnlyFlags() {
        let rejected = [
            "--kernel": "/images/vmlinuz",
            "--initrd": "/images/initrd.img",
            "--command-line": "console=hvc0",
        ]
        for (flag, value) in rejected {
            assertParseFails(
                baseEFIArgv([flag, value]),
                contains: "efi boot mode does not accept --kernel, --initrd, or --command-line"
            )
        }
    }

    /// Even an empty value trips the rejection, because the check is for the
    /// flag's presence rather than its content.
    func testEFIBootRejectsAnEmptyLinuxOnlyFlag() {
        assertParseFails(
            baseEFIArgv(["--kernel", ""]),
            contains: "efi boot mode does not accept"
        )
    }

    func testUnknownBootModeIsRejected() {
        assertParseFails(
            setting("--boot-mode", to: "bsd", in: baseEFIArgv()),
            contains: "invalid --boot-mode 'bsd'"
        )
    }

    func testBootModeIsCaseSensitive() {
        assertParseFails(
            setting("--boot-mode", to: "EFI", in: baseEFIArgv()),
            contains: "invalid --boot-mode 'EFI'"
        )
    }
}
