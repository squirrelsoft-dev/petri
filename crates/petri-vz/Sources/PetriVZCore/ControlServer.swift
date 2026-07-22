import Darwin
import Foundation

/// Accepts newline-delimited JSON requests on a Unix domain socket and answers
/// them from the `VMController`. One connection per request; the `petri` CLI
/// connects, writes a frame, reads a frame, and closes.
public final class ControlServer {
    private let socketPath: String
    private let controller: VMController
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(socketPath: String, controller: VMController) {
        self.socketPath = socketPath
        self.controller = controller
    }

    public func run() throws {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError("socket")
        }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        try withPathBytes(socketPath) { bytes in
            guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
                throw HelperError("control socket path is too long")
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { dest in
                dest.copyBytes(from: bytes)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw POSIXError("bind")
        }

        guard listen(fd, 128) == 0 else {
            throw POSIXError("listen")
        }

        log("control socket listening at \(socketPath)")
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                continue
            }

            DispatchQueue.global(qos: .userInitiated).async {
                self.handle(client)
            }
        }
    }

    func handle(_ fd: Int32) {
        defer { close(fd) }

        do {
            let reader = BufferedReader(fd: fd)
            let line = try reader.readLine()
            let request = try decoder.decode(HelperRequest.self, from: line)
            let response: HelperResponse

            switch request {
            case .status:
                response = controller.currentResponse()
            case .dispatch(let frame):
                response = controller.dispatch(frame)
            case .stop:
                response = controller.stop()
            case .teardown:
                response = controller.teardown()
            }

            try writeResponse(response, fd: fd)
        } catch {
            let response = HelperResponse.error("\(error)")
            try? writeResponse(response, fd: fd)
        }
    }

    private func writeResponse(_ response: HelperResponse, fd: Int32) throws {
        let data = try encoder.encode(response) + Data([0x0A])
        try writeAll(fd: fd, data: data)
    }
}
