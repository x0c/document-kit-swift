// swift-tools-version: 6.0
import PackageDescription

/// Shared document persistence, autosave scheduling, file observation,
/// three-way text merge, exclusive conflict publication, and coordinated I/O
/// primitives for Apple platforms (macOS & iOS).
///
/// Foundation-only, zero third-party dependencies.
let package = Package(
    name: "DocumentKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(name: "DocumentKit", targets: ["DocumentKit"])
    ],
    targets: [
        .target(name: "DocumentKit"),
        .testTarget(
            name: "DocumentKitTests",
            dependencies: ["DocumentKit"]
        )
    ],
    swiftLanguageModes: [.v6]
)
