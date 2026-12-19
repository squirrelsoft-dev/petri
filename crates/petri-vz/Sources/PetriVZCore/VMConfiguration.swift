import Foundation
import Virtualization

/// Builds the `VZVirtualMachineConfiguration` described by parsed `Args`.
///
/// This is deliberately separate from `VMController`. Instantiating a
/// `VZVirtualMachine` requires the `com.apple.security.virtualization`
/// entitlement, which the unsigned test binary does not carry — but building
/// and validating a configuration does not. Splitting the two is what makes
/// the device layout (disk order, network presence, shares) testable without
/// a signed helper or a real guest.
struct VMConfigurationBuilder {
    let args: Args

    /// A built configuration plus the attachment delegates that must outlive
    /// it. `VZNetworkBlockDeviceStorageDeviceAttachment.delegate` is a weak
    /// reference, so these are handed back for the caller to retain rather
    /// than dropped on the floor here.
    struct Built {
        let configuration: VZVirtualMachineConfiguration
        let bootDiskDelegate: NBDAttachmentLogger?
        let dataDiskDelegates: [NBDAttachmentLogger]
    }

    /// Construct the configuration.
    ///
    /// Does **not** call `VZVirtualMachineConfiguration.validate()`. That is
    /// where the entitlement seam falls: constructing the configuration and
    /// every attachment works in an unsigned process, but `validate()` itself
    /// fails with `VZErrorDomain` code 2 ("The process doesn't have the
    /// com.apple.security.virtualization entitlement") — so validation lives
    /// with the caller that goes on to instantiate the VM, and tests exercise
    /// the device layout up to that line.
    func build() throws -> Built {
        let configuration = VZVirtualMachineConfiguration()
        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = VZGenericMachineIdentifier()
        configuration.platform = platform
        configuration.cpuCount = 2
        configuration.memorySize = 1_073_741_824

        configuration.bootLoader = try bootLoader()

        let boot = try bootDiskAttachment()
        let storage = try storageDevices(bootAttachment: boot.attachment)
        configuration.storageDevices = storage.devices
        configuration.directorySharingDevices = directoryShares()
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        configuration.networkDevices = networkDevices()
        configuration.serialPorts = [try serialPort(path: args.consoleLog!)]
        configuration.consoleDevices = [try consoleDevice(path: args.consoleLog!)]
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        configuration.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        return Built(
            configuration: configuration,
            bootDiskDelegate: boot.delegate,
            dataDiskDelegates: storage.delegates
        )
    }

    /// Disk attachment order determines guest device names, so it is fixed:
    ///   vda:  --disk or --nbd-disk (boot disk, exactly one required)
    ///   vdb+: --auxiliary-disk entries in flag order (read-only image files)
    ///   next: --data-disk entries in flag order (read-write, image or NBD URL)
    private func storageDevices(
        bootAttachment: VZStorageDeviceAttachment
    ) throws -> (devices: [VZStorageDeviceConfiguration], delegates: [NBDAttachmentLogger]) {
        var devices: [VZStorageDeviceConfiguration] = [
            VZVirtioBlockDeviceConfiguration(attachment: bootAttachment),
        ]
        for auxiliaryDisk in args.auxiliaryDisks {
            let attachment = try diskAttachment(path: auxiliaryDisk, readOnly: true)
            devices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
        }

        var delegates: [NBDAttachmentLogger] = []
        for dataDisk in args.dataDisks {
            let attachment: VZStorageDeviceAttachment
            if let url = Self.nbdURL(dataDisk) {
                log("attaching NBD data disk: \(dataDisk)")
                let delegate = NBDAttachmentLogger()
                delegates.append(delegate)
                attachment = try nbdAttachment(url: url, delegate: delegate)
            } else {
                log("attaching local data disk image: \(dataDisk)")
                attachment = try diskAttachment(path: dataDisk, readOnly: false)
            }
            devices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
        }
        return (devices, delegates)
    }

    private func directoryShares() -> [VZDirectorySharingDeviceConfiguration] {
        var shares = [
            directoryShare(tag: workspaceTag, path: args.workspace!, readOnly: false),
            directoryShare(tag: configTag, path: args.configDir!, readOnly: true),
        ]
        // Optional read-only artifacts share for the bootstrap builder: carries
        // the provision script and petri-guest at tag "petri-artifacts".
        if let artifactsDir = args.artifactsDir, !artifactsDir.isEmpty {
            shares.append(directoryShare(tag: artifactsTag, path: artifactsDir, readOnly: true))
        }
        return shares
    }

    /// Networking is opt-in: when policy disables it the VM gets no network
    /// device at all, rather than a detached one the guest might bring up.
    private func networkDevices() -> [VZNetworkDeviceConfiguration] {
        guard args.networkEnabled else {
            log("policy disables networking; omitting network device")
            return []
        }
        log("policy enables networking; attaching NAT network device")
        let config = VZVirtioNetworkDeviceConfiguration()
        config.attachment = VZNATNetworkDeviceAttachment()
        return [config]
    }

    /// The NBD URL for `spec`, or nil if it names a local image path.
    static func nbdURL(_ spec: String) -> URL? {
        guard spec.hasPrefix("nbd://") || spec.hasPrefix("nbd+unix://") else {
            return nil
        }
        return URL(string: spec)
    }

    private func bootLoader() throws -> VZBootLoader {
        switch args.bootMode {
        case "linux":
            log("linux boot kernel path: \(args.kernel!)")
            log("linux boot initrd path: \(String(describing: args.initrd))")
            log("linux boot command line: \(args.commandLine!)")
            let bootLoader = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: args.kernel!))
            bootLoader.commandLine = args.commandLine!
            if let initrd = args.initrd {
                bootLoader.initialRamdiskURL = URL(fileURLWithPath: initrd)
            }
            return bootLoader
        case "efi":
            let bootLoader = VZEFIBootLoader()
            let storeURL = URL(fileURLWithPath: args.efiVariableStore!)
            if FileManager.default.fileExists(atPath: storeURL.path) {
                bootLoader.variableStore = VZEFIVariableStore(url: storeURL)
            } else {
                bootLoader.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: storeURL, options: [])
            }
            return bootLoader
        default:
            throw HelperError("invalid boot mode '\(args.bootMode)'")
        }
    }

    private func diskAttachment(path: String, readOnly: Bool) throws -> VZDiskImageStorageDeviceAttachment {
        try VZDiskImageStorageDeviceAttachment(
            url: URL(fileURLWithPath: path),
            readOnly: readOnly
        )
    }

    private func nbdAttachment(
        url: URL,
        delegate: NBDAttachmentLogger
    ) throws -> VZNetworkBlockDeviceStorageDeviceAttachment {
        let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
            url: url,
            timeout: 30,
            isForcedReadOnly: false,
            synchronizationMode: .full
        )
        attachment.delegate = delegate
        return attachment
    }

    /// The read-write boot disk, attached either from a local image (`--disk`)
    /// or over NBD (`--nbd-disk`). Writes against an NBD-backed disk are routed
    /// by the petri-nbd server into the per-run scratch overlay.
    private func bootDiskAttachment() throws -> (attachment: VZStorageDeviceAttachment,
                                                 delegate: NBDAttachmentLogger?) {
        if let nbdURLString = args.nbdDisk, !nbdURLString.isEmpty {
            guard let url = URL(string: nbdURLString) else {
                throw HelperError("invalid --nbd-disk URL '\(nbdURLString)'")
            }
            do {
                try VZNetworkBlockDeviceStorageDeviceAttachment.validate(url)
            } catch {
                throw HelperError("invalid NBD URL '\(nbdURLString)': \(error)")
            }
            log("attaching NBD boot disk: \(nbdURLString)")
            let delegate = NBDAttachmentLogger()
            return (try nbdAttachment(url: url, delegate: delegate), delegate)
        }
        log("attaching local boot disk image: \(args.disk!)")
        return (try diskAttachment(path: args.disk!, readOnly: false), nil)
    }

    private func serialPort(path: String) throws -> VZVirtioConsoleDeviceSerialPortConfiguration {
        let config = VZVirtioConsoleDeviceSerialPortConfiguration()
        let url = URL(fileURLWithPath: path)
        config.attachment = try VZFileSerialPortAttachment(url: url, append: false)
        return config
    }

    private func consoleDevice(path: String) throws -> VZVirtioConsoleDeviceConfiguration {
        let device = VZVirtioConsoleDeviceConfiguration()
        let port = VZVirtioConsolePortConfiguration()
        let url = URL(fileURLWithPath: path)
        port.attachment = try VZFileSerialPortAttachment(url: url, append: true)
        port.isConsole = true
        device.ports[0] = port
        return device
    }

    private func directoryShare(tag: String, path: String, readOnly: Bool) -> VZVirtioFileSystemDeviceConfiguration {
        let sharedDirectory = VZSharedDirectory(url: URL(fileURLWithPath: path), readOnly: readOnly)
        let singleShare = VZSingleDirectoryShare(directory: sharedDirectory)
        let config = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        config.share = singleShare
        return config
    }
}

/// Logs NBD attachment connect/error transitions so the smoke test can see
/// whether Apple's NBD client successfully reached the petri-nbd server.
final class NBDAttachmentLogger: NSObject, VZNetworkBlockDeviceStorageDeviceAttachmentDelegate {
    func attachmentWasConnected(_ attachment: VZNetworkBlockDeviceStorageDeviceAttachment) {
        log("NBD client connected to server at \(attachment.url)")
    }

    func attachment(_ attachment: VZNetworkBlockDeviceStorageDeviceAttachment, didEncounterError error: Error) {
        log("NBD client non-recoverable error for \(attachment.url): \(error)")
    }
}
