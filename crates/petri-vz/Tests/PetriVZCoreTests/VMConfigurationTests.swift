import Darwin
import Virtualization
import XCTest
@testable import PetriVZCore

/// Covers the device layout `VMConfigurationBuilder` produces.
///
/// These stop short of `VZVirtualMachineConfiguration.validate()`, which
/// requires `com.apple.security.virtualization` and so cannot run in an
/// unsigned test binary. What they do cover is everything the helper decides:
/// which attachments exist, in what order, and with which flags. Whether
/// Virtualization then accepts the layout is exercised by the VM smoke tests
/// under `crates/petri-nbd/examples`.
final class VMConfigurationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        // Short name on purpose: `sockaddr_un.sun_path` caps a Unix socket
        // path at 104 bytes on macOS, and the system temp directory already
        // spends about half of that. A full UUID here would push the
        // `nbd+unix://` socket below past the limit.
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pvz-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        root = nil
    }

    /// A directory under the fixture root.
    private func directory(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// A 1 MiB zero-filled file, large enough that Virtualization accepts it
    /// as a disk image.
    private func image(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try Data(count: 1 << 20).write(to: url)
        return url.path
    }

    private func path(_ name: String) -> String {
        root.appendingPathComponent(name).path
    }

    /// A bound, listening Unix socket under the fixture root, returned as the
    /// `nbd+unix://` URL petri-nbd advertises for it.
    ///
    /// The socket has to genuinely exist: `VZNetworkBlockDeviceStorageDevice`
    /// `Attachment` rejects a URL pointing at one that does not. That mirrors
    /// the real ordering, where petri-nbd is already listening before the VM
    /// is configured.
    private func nbdUnixURL(_ name: String, export: String) throws -> String {
        let socketPath = path(name)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "socket() failed")
        addTeardownBlock { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8) + [0]
        XCTAssertLessThan(
            bytes.count,
            MemoryLayout.size(ofValue: addr.sun_path),
            "\(socketPath) exceeds sun_path"
        )
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }

        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0, "bind() failed for \(socketPath)")
        XCTAssertEqual(listen(fd, 1), 0, "listen() failed for \(socketPath)")

        return "nbd+unix:///\(export)?socket=\(socketPath)"
    }

    /// A valid linux-boot argument list rooted in the fixture directory.
    private func linuxArgv(_ extra: [String] = []) throws -> [String] {
        [
            "--instance-id", "inst-1",
            "--control-socket", path("control.sock"),
            "--workspace", try directory("workspace"),
            "--config-dir", try directory("config"),
            "--console-log", path("console.log"),
            "--disk", try image("boot.img"),
            "--kernel", try image("vmlinuz"),
            "--command-line", "console=hvc0",
        ] + extra
    }

    private func build(_ argv: [String]) throws -> VMConfigurationBuilder.Built {
        try VMConfigurationBuilder(args: try Args.parse(argv[...])).build()
    }

    private func attachments(
        _ built: VMConfigurationBuilder.Built
    ) throws -> [VZStorageDeviceAttachment] {
        try built.configuration.storageDevices.map { device in
            try XCTUnwrap(device as? VZVirtioBlockDeviceConfiguration).attachment
        }
    }

    // MARK: - Disk ordering

    func testABareConfigurationHasOnlyTheBootDisk() throws {
        let built = try build(try linuxArgv())
        let disks = try attachments(built)

        XCTAssertEqual(disks.count, 1)
        let boot = try XCTUnwrap(disks[0] as? VZDiskImageStorageDeviceAttachment)
        XCTAssertEqual(boot.url.path, path("boot.img"))
        XCTAssertFalse(boot.isReadOnly, "the boot disk is read-write")
        XCTAssertNil(built.bootDiskDelegate, "a local boot disk needs no NBD delegate")
    }

    /// Attachment order decides guest device names: vda is the boot disk, then
    /// auxiliary disks, then data disks — each group in flag order. A guest
    /// that mounts /dev/vdb by name depends on this exact sequence, so it is
    /// asserted positionally rather than by set membership.
    func testDiskOrderIsBootThenAuxiliaryThenData() throws {
        let argv = try linuxArgv([
            "--data-disk", try image("data-1.img"),
            "--auxiliary-disk", try image("aux-1.img"),
            "--data-disk", try image("data-2.img"),
            "--auxiliary-disk", try image("aux-2.img"),
        ])
        let disks = try attachments(try build(argv))

        let paths = try disks.map { attachment -> String in
            try XCTUnwrap(attachment as? VZDiskImageStorageDeviceAttachment).url.path
        }
        XCTAssertEqual(paths, [
            path("boot.img"),
            path("aux-1.img"),
            path("aux-2.img"),
            path("data-1.img"),
            path("data-2.img"),
        ])
    }

    /// Auxiliary disks carry shareable base layers, so they must be attached
    /// read-only; data disks are the writable ones.
    func testAuxiliaryDisksAreReadOnlyAndDataDisksAreNot() throws {
        let argv = try linuxArgv([
            "--auxiliary-disk", try image("aux.img"),
            "--data-disk", try image("data.img"),
        ])
        let disks = try attachments(try build(argv))

        let auxiliary = try XCTUnwrap(disks[1] as? VZDiskImageStorageDeviceAttachment)
        let data = try XCTUnwrap(disks[2] as? VZDiskImageStorageDeviceAttachment)
        XCTAssertTrue(auxiliary.isReadOnly)
        XCTAssertFalse(data.isReadOnly)
    }

    // MARK: - NBD attachments

    func testNbdBootDiskBecomesANetworkAttachmentWithARetainedDelegate() throws {
        var argv = try linuxArgv()
        argv = dropping("--disk", from: argv) + ["--nbd-disk", "nbd://127.0.0.1:10809/boot"]
        let built = try build(argv)

        let disks = try attachments(built)
        let boot = try XCTUnwrap(disks[0] as? VZNetworkBlockDeviceStorageDeviceAttachment)
        XCTAssertEqual(boot.url.absoluteString, "nbd://127.0.0.1:10809/boot")
        // The framework holds attachment delegates weakly, so the builder has
        // to hand this back or NBD errors would go unlogged.
        XCTAssertNotNil(built.bootDiskDelegate)
        XCTAssertIdentical(boot.delegate as? NBDAttachmentLogger, built.bootDiskDelegate)
    }

    func testDataDiskUrlsChooseNetworkAttachmentsAndPathsChooseImages() throws {
        let argv = try linuxArgv([
            "--data-disk", "nbd://127.0.0.1:10809/scratch",
            "--data-disk", try image("data.img"),
            "--data-disk", try nbdUnixURL("nbd.sock", export: "scratch"),
        ])
        let built = try build(argv)
        let disks = try attachments(built)

        XCTAssertNotNil(disks[1] as? VZNetworkBlockDeviceStorageDeviceAttachment)
        XCTAssertNotNil(disks[2] as? VZDiskImageStorageDeviceAttachment)
        XCTAssertNotNil(disks[3] as? VZNetworkBlockDeviceStorageDeviceAttachment)
        XCTAssertEqual(built.dataDiskDelegates.count, 2, "one delegate per NBD data disk")
    }

    func testNbdUrlClassificationAcceptsBothSchemesAndRejectsPaths() {
        XCTAssertNotNil(VMConfigurationBuilder.nbdURL("nbd://127.0.0.1:10809/export"))
        // The form petri-nbd actually advertises: the socket rides in a query
        // parameter, not the URL path.
        XCTAssertNotNil(VMConfigurationBuilder.nbdURL("nbd+unix:///scratch?socket=/run/petri/nbd.sock"))
        XCTAssertNil(VMConfigurationBuilder.nbdURL("/images/data.img"))
        XCTAssertNil(VMConfigurationBuilder.nbdURL("nbd.img"))
        // Near-misses must not be treated as URLs, or the path would be handed
        // to the NBD client instead of being opened as a file.
        XCTAssertNil(VMConfigurationBuilder.nbdURL("nbd:/127.0.0.1/export"))
        XCTAssertNil(VMConfigurationBuilder.nbdURL("/images/nbd://not-a-url.img"))
    }

    func testAnUnusableNbdBootUrlIsRejectedByName() throws {
        var argv = try linuxArgv()
        argv = dropping("--disk", from: argv) + ["--nbd-disk", "http://127.0.0.1/boot"]

        XCTAssertThrowsError(try build(argv)) { error in
            XCTAssertTrue(
                String(describing: error).contains("http://127.0.0.1/boot"),
                "the rejected URL should appear in the message, got \(error)"
            )
        }
    }

    // MARK: - Shares, network, and boot loader

    func testWorkspaceAndConfigSharesAreTaggedAndScoped() throws {
        let built = try build(try linuxArgv())
        let shares = built.configuration.directorySharingDevices
            .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }

        XCTAssertEqual(shares.map(\.tag), ["workspace", "petri-config"])
    }

    /// The artifacts share is optional and only appears when a directory was
    /// supplied — the bootstrap builder needs it, a normal boot must not get it.
    func testArtifactsShareIsAddedOnlyWhenRequested() throws {
        let without = try build(try linuxArgv())
        XCTAssertEqual(without.configuration.directorySharingDevices.count, 2)

        let with = try build(try linuxArgv(["--artifacts-dir", try directory("artifacts")]))
        let tags = with.configuration.directorySharingDevices
            .compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
        XCTAssertEqual(tags, ["workspace", "petri-config", "petri-artifacts"])
    }

    /// Networking is opt-in. When policy disables it the VM gets no network
    /// device at all, rather than a device left detached — the guest must not
    /// be able to bring up an interface the policy denied.
    func testNetworkDeviceIsPresentOnlyWithEnableNetwork() throws {
        let disabled = try build(try linuxArgv())
        XCTAssertEqual(disabled.configuration.networkDevices.count, 0)

        let enabled = try build(try linuxArgv(["--enable-network"]))
        XCTAssertEqual(enabled.configuration.networkDevices.count, 1)
        XCTAssertNotNil(enabled.configuration.networkDevices[0].attachment as? VZNATNetworkDeviceAttachment)
    }

    func testLinuxBootLoaderCarriesKernelAndCommandLine() throws {
        let built = try build(try linuxArgv())
        let bootLoader = try XCTUnwrap(built.configuration.bootLoader as? VZLinuxBootLoader)

        XCTAssertEqual(bootLoader.kernelURL.path, path("vmlinuz"))
        XCTAssertEqual(bootLoader.commandLine, "console=hvc0")
        XCTAssertNil(bootLoader.initialRamdiskURL)
    }

    func testInitrdIsAttachedWhenSupplied() throws {
        let built = try build(try linuxArgv(["--initrd", try image("initrd.img")]))
        let bootLoader = try XCTUnwrap(built.configuration.bootLoader as? VZLinuxBootLoader)

        XCTAssertEqual(bootLoader.initialRamdiskURL?.path, path("initrd.img"))
    }

    func testEFIBootLoaderCreatesAVariableStoreThatDoesNotExistYet() throws {
        let store = path("efi-vars.bin")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store))

        let argv = [
            "--instance-id", "inst-1",
            "--control-socket", path("control.sock"),
            "--workspace", try directory("workspace"),
            "--config-dir", try directory("config"),
            "--console-log", path("console.log"),
            "--disk", try image("boot.img"),
            "--boot-mode", "efi",
            "--efi-variable-store", store,
        ]
        let built = try build(argv)

        let bootLoader = try XCTUnwrap(built.configuration.bootLoader as? VZEFIBootLoader)
        XCTAssertEqual(bootLoader.variableStore?.url.path, store)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store), "the store should have been created")
    }

    /// An existing variable store is reused rather than recreated: EFI boot
    /// entries written on a previous run live there, and recreating it would
    /// silently reset them.
    func testEFIBootLoaderReusesAnExistingVariableStore() throws {
        let store = path("efi-vars.bin")
        let argv = [
            "--instance-id", "inst-1",
            "--control-socket", path("control.sock"),
            "--workspace", try directory("workspace"),
            "--config-dir", try directory("config"),
            "--console-log", path("console.log"),
            "--disk", try image("boot.img"),
            "--boot-mode", "efi",
            "--efi-variable-store", store,
        ]
        _ = try build(argv)
        let created = try Data(contentsOf: URL(fileURLWithPath: store))

        _ = try build(argv)
        let reused = try Data(contentsOf: URL(fileURLWithPath: store))
        XCTAssertEqual(created, reused, "the existing store must survive a second build")
    }

    // MARK: - Fixed devices

    /// The guest dispatch channel rides a virtio socket device, and the
    /// console log is how a failed boot is diagnosed. Both are unconditional.
    func testEveryConfigurationGetsASocketDeviceAndConsoleLog() throws {
        let built = try build(try linuxArgv())

        XCTAssertEqual(built.configuration.socketDevices.count, 1)
        XCTAssertEqual(built.configuration.serialPorts.count, 1)
        XCTAssertEqual(built.configuration.consoleDevices.count, 1)
        XCTAssertEqual(built.configuration.entropyDevices.count, 1)
        XCTAssertEqual(built.configuration.memoryBalloonDevices.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("console.log")))
    }

    func testCPUAndMemoryAreTheFixedMicroVMSize() throws {
        let built = try build(try linuxArgv())

        XCTAssertEqual(built.configuration.cpuCount, 2)
        XCTAssertEqual(built.configuration.memorySize, 1_073_741_824)
    }
}
