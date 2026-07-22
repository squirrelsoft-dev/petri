import Darwin
import Foundation
import PetriVZCore

// The composition root, kept to just this: everything testable lives in
// PetriVZCore, which the test target can import. Top-level code in an
// executable target is not reachable from tests, so nothing with logic worth
// asserting on belongs here.
do {
    setbuf(stderr, nil)
    let args = try Args.parse(CommandLine.arguments.dropFirst())
    log("starting helper for instance \(args.instanceID ?? "<unknown>")")
    let controller = VMController(args: args)
    let server = ControlServer(socketPath: args.controlSocket!, controller: controller)
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            try server.run()
        } catch {
            fputs("petri-vz: \(error)\n", stderr)
            exit(1)
        }
    }
    controller.start()
    RunLoop.main.run()
} catch {
    fputs("petri-vz: \(error)\n", stderr)
    exit(1)
}
