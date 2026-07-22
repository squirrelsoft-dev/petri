// swift-tools-version: 5.9
//
// Kept at 5.9 deliberately. Bumping to 6.0 switches the default language mode
// to Swift 6 strict concurrency, which this package does not satisfy — it
// captures non-Sendable state across DispatchQueue boundaries throughout the
// VM lifecycle. That is a separate piece of work from testing it.

import PackageDescription

let package = Package(
    name: "petri-vz",
    platforms: [
        // macOS 14 is required by VZNetworkBlockDeviceStorageDeviceAttachment.
        .macOS(.v14)
    ],
    products: [
        .executable(name: "petri-vz", targets: ["petri-vz"])
    ],
    targets: [
        // The helper's logic. Split out of the executable so the test target
        // can import it: XCTest cannot reach top-level code in an executable
        // target, and the test binary is unsigned, so anything requiring the
        // virtualization entitlement has to stay behind a seam.
        .target(name: "PetriVZCore"),
        .executableTarget(name: "petri-vz", dependencies: ["PetriVZCore"]),
        .testTarget(name: "PetriVZCoreTests", dependencies: ["PetriVZCore"]),
    ]
)
