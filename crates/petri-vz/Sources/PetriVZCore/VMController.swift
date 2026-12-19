import Foundation
import Virtualization

enum HelperState: String {
    case starting
    case ready
    case stopped
    case failed
}

/// Owns the VM lifecycle and answers control-socket requests about it.
public final class VMController: NSObject, VZVirtualMachineDelegate {
    private let args: Args
    private let lock = NSLock()
    private var state: HelperState = .starting
    private var failureMessage: String?
    private var virtualMachine: VZVirtualMachine?
    // Retained because `VZNetworkBlockDeviceStorageDeviceAttachment.delegate`
    // is weak: one for the boot disk, one per NBD-backed --data-disk.
    private var nbdDelegate: NBDAttachmentLogger?
    private var dataDiskDelegates: [NBDAttachmentLogger] = []

    public init(args: Args) {
        self.args = args
    }

    public func start() {
        DispatchQueue.main.async {
            do {
                log("creating VM configuration")
                let vm = try self.createVirtualMachine()
                self.virtualMachine = vm
                vm.delegate = self

                log("starting VM")
                vm.start { result in
                    if case .failure(let error) = result {
                        log("failed to start VM: \(error)")
                        self.fail("failed to start VM: \(error)")
                        return
                    }

                    if self.args.exitOnGuestStop {
                        log("VM started; waiting for guest to stop (--exit-on-guest-stop)")
                    } else {
                        log("VM started; waiting for guest vsock port \(self.args.dispatchPort)")
                        DispatchQueue.global(qos: .userInitiated).async {
                            do {
                                try self.waitForGuestVsock()
                                log("guest vsock port is ready")
                                self.setState(.ready)
                            } catch {
                                log("guest vsock wait failed: \(error)")
                                self.fail("\(error)")
                            }
                        }
                    }
                }
            } catch {
                log("VM startup failed: \(error)")
                self.fail("\(error)")
            }
        }
    }

    func currentResponse() -> HelperResponse {
        lock.lock()
        defer { lock.unlock() }

        switch state {
        case .starting:
            return .starting
        case .ready:
            return .ready
        case .stopped:
            return .stopped
        case .failed:
            return .error(failureMessage ?? "VM failed")
        }
    }

    func dispatch(_ request: JSONValue) -> HelperResponse {
        lock.lock()
        let canDispatch = state == .ready
        let failure = failureMessage
        lock.unlock()

        guard canDispatch else {
            return .error(failure ?? "VM is not ready")
        }

        do {
            let requestData = try JSONEncoder().encode(request)
            let frame = requestData + Data([0x0A])
            let responseData = try sendFrameToGuest(frame)
            let result = try JSONDecoder().decode(JSONValue.self, from: responseData)
            return .dispatchResult(result)
        } catch {
            return .error("dispatch failed: \(error)")
        }
    }

    func stop() -> HelperResponse {
        guard let virtualMachine else {
            setState(.stopped)
            return .stopped
        }

        let semaphore = DispatchSemaphore(value: 0)
        var stopError: Error?
        DispatchQueue.main.async {
            virtualMachine.stop { error in
                stopError = error
                semaphore.signal()
            }
        }
        semaphore.wait()

        if let stopError {
            return .error("failed to stop VM: \(stopError)")
        }

        setState(.stopped)
        return .stopped
    }

    func teardown() -> HelperResponse {
        _ = stop()
        return .teardownComplete
    }

    public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        setState(.stopped)
        if args.exitOnGuestStop {
            log("guest stopped; exiting (--exit-on-guest-stop)")
            exit(0)
        }
    }

    private func setState(_ value: HelperState) {
        lock.lock()
        state = value
        lock.unlock()
    }

    private func fail(_ message: String) {
        log("failed: \(message)")
        lock.lock()
        state = .failed
        failureMessage = message
        lock.unlock()
    }

    private func createVirtualMachine() throws -> VZVirtualMachine {
        let built = try VMConfigurationBuilder(args: args).build()
        self.nbdDelegate = built.bootDiskDelegate
        self.dataDiskDelegates = built.dataDiskDelegates
        // Both of these require com.apple.security.virtualization, which is
        // why neither lives in the builder. A helper that lost its entitlement
        // fails right here — see crates/petri-nbd/examples/common/preflight.rs.
        try built.configuration.validate()
        return VZVirtualMachine(configuration: built.configuration)
    }

    private func socketDevice() throws -> VZVirtioSocketDevice {
        guard let device = virtualMachine?.socketDevices.compactMap({ $0 as? VZVirtioSocketDevice }).first else {
            throw HelperError("VM does not expose a virtio socket device")
        }
        return device
    }

    private func waitForGuestVsock() throws {
        let deadline = Date().addingTimeInterval(args.guestReadyTimeoutSecs)
        var lastError: Error?

        while Date() < deadline {
            do {
                let connection = try connectToGuest()
                connection.close()
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.25)
            }
        }

        let detail = lastError.map(String.init(describing:)) ?? "unknown error"
        throw HelperError(
            "guest vsock port \(args.dispatchPort) did not become ready: \(detail)"
        )
    }

    private func sendFrameToGuest(_ frame: Data) throws -> Data {
        let connection = try connectToGuest()
        defer { connection.close() }

        try writeAll(fd: connection.fileDescriptor, data: frame)
        let reader = BufferedReader(fd: connection.fileDescriptor)
        return try reader.readLine()
    }

    private func connectToGuest() throws -> VZVirtioSocketConnection {
        let semaphore = DispatchSemaphore(value: 0)
        var output: Result<VZVirtioSocketConnection, Error>?

        DispatchQueue.main.async {
            do {
                let device = try self.socketDevice()
                device.connect(toPort: self.args.dispatchPort) { result in
                    output = result
                    semaphore.signal()
                }
            } catch {
                output = .failure(error)
                semaphore.signal()
            }
        }
        semaphore.wait()

        return try output!.get()
    }
}
