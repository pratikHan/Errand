// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Errand",
    platforms: [
        .iOS(.v16),
        .visionOS(.v1),
        // macOS is listed so the package builds and tests on a Mac host with `swift test`.
        // A macOS scheduler backend is planned for v2.
        .macOS(.v13),
    ],
    products: [
        .library(name: "Errand", targets: ["Errand"]),
        .library(name: "ErrandTesting", targets: ["ErrandTesting"]),
    ],
    targets: [
        .target(name: "Errand"),
        .target(name: "ErrandTesting", dependencies: ["Errand"]),
        .testTarget(name: "ErrandTests", dependencies: ["Errand", "ErrandTesting"]),
        .testTarget(name: "ErrandTestingTests", dependencies: ["Errand", "ErrandTesting"]),
    ],
    swiftLanguageModes: [.v6]
)
