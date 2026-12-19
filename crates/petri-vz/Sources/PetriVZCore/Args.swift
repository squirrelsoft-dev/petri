import Foundation

public let dispatchPortDefault: UInt32 = 7777
let workspaceTag = "workspace"
let configTag = "petri-config"
let artifactsTag = "petri-artifacts"

/// The helper's command-line contract, as invoked by the `petri` CLI.
///
/// Only `instanceID` and `controlSocket` are public: the executable target
/// reads those two to log and to bind the control socket. Everything else is
/// consumed inside the module by `VMController`.
public struct Args {
    public var instanceID: String?
    public var controlSocket: String?
    var bootMode: String = "linux"
    var kernel: String?
    var initrd: String?
    var disk: String?
    var nbdDisk: String?
    var auxiliaryDisks: [String] = []
    var dataDisks: [String] = []
    var efiVariableStore: String?
    var workspace: String?
    var configDir: String?
    var artifactsDir: String?
    var consoleLog: String?
    var commandLine: String?
    var dispatchPort: UInt32 = dispatchPortDefault
    var guestReadyTimeoutSecs: TimeInterval = 60
    var networkEnabled: Bool = false
    var exitOnGuestStop: Bool = false

    public static func parse(_ values: ArraySlice<String>) throws -> Args {
        var args = Args()
        var iterator = values.makeIterator()

        while let arg = iterator.next() {
            func next(_ flag: String) throws -> String {
                guard let value = iterator.next() else {
                    throw HelperError("\(flag) requires a value")
                }
                return value
            }

            switch arg {
            case "--instance-id":
                args.instanceID = try next(arg)
            case "--control-socket":
                args.controlSocket = try next(arg)
            case "--boot-mode":
                args.bootMode = try next(arg)
            case "--kernel":
                args.kernel = try next(arg)
            case "--initrd":
                args.initrd = try next(arg)
            case "--disk":
                args.disk = try next(arg)
            case "--nbd-disk":
                args.nbdDisk = try next(arg)
            case "--auxiliary-disk":
                args.auxiliaryDisks.append(try next(arg))
            case "--data-disk":
                // Accepts a local image path or an nbd:// / nbd+unix:// URL; the
                // attachment kind is detected by prefix in buildConfiguration().
                args.dataDisks.append(try next(arg))
            case "--efi-variable-store":
                args.efiVariableStore = try next(arg)
            case "--workspace":
                args.workspace = try next(arg)
            case "--config-dir":
                args.configDir = try next(arg)
            case "--artifacts-dir":
                args.artifactsDir = try next(arg)
            case "--console-log":
                args.consoleLog = try next(arg)
            case "--enable-network":
                args.networkEnabled = true
            case "--exit-on-guest-stop":
                args.exitOnGuestStop = true
            case "--command-line":
                args.commandLine = try next(arg)
            case "--dispatch-port":
                let value = try next(arg)
                guard let port = UInt32(value), port > 0 else {
                    throw HelperError("invalid --dispatch-port '\(value)'")
                }
                args.dispatchPort = port
            case "--guest-ready-timeout-secs":
                let value = try next(arg)
                // `isFinite` is not redundant with `> 0`: TimeInterval is a
                // Double, so "inf" parses cleanly and compares greater than
                // zero. It would push the deadline past any reachable date and
                // disable the timeout entirely, turning a failed boot into a
                // hang — the outcome this flag exists to prevent.
                guard let timeout = TimeInterval(value), timeout.isFinite, timeout > 0 else {
                    throw HelperError("invalid --guest-ready-timeout-secs '\(value)'")
                }
                args.guestReadyTimeoutSecs = timeout
            default:
                throw HelperError("unknown argument '\(arg)'")
            }
        }

        try args.validate()
        return args
    }

    func validate() throws {
        for (name, value) in [
            ("--instance-id", instanceID),
            ("--control-socket", controlSocket),
            ("--workspace", workspace),
            ("--config-dir", configDir),
            ("--console-log", consoleLog),
        ] where value?.isEmpty ?? true {
            throw HelperError("\(name) is required")
        }

        // The boot disk is supplied either as a local image (--disk) or over
        // NBD (--nbd-disk), but exactly one of the two.
        let hasDisk = !(disk?.isEmpty ?? true)
        let hasNbdDisk = !(nbdDisk?.isEmpty ?? true)
        if hasDisk == hasNbdDisk {
            throw HelperError("exactly one of --disk or --nbd-disk is required")
        }

        switch bootMode {
        case "linux":
            for (name, value) in [
                ("--kernel", kernel),
                ("--command-line", commandLine),
            ] where value?.isEmpty ?? true {
                throw HelperError("\(name) is required for linux boot mode")
            }
        case "efi":
            if efiVariableStore?.isEmpty ?? true {
                throw HelperError("--efi-variable-store is required for efi boot mode")
            }
            if kernel != nil || initrd != nil || commandLine != nil {
                throw HelperError("efi boot mode does not accept --kernel, --initrd, or --command-line")
            }
        default:
            throw HelperError("invalid --boot-mode '\(bootMode)'")
        }
    }
}
