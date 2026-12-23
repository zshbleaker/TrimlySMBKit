// swift-tools-version: 6.2
import PackageDescription

// What "Approachable Concurrency" turns on in an Xcode project, so that a project
// which compiles these sources itself gets the same semantics.
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "TrimlySMBKit",
    platforms: [.macOS(.v26), .iOS(.v26), .tvOS(.v26), .visionOS(.v26)],
    products: [
        // Dynamic, with libsmb2 inside. Whoever has an app can replace it with one
        // built from changed sources, which the LGPL of libsmb2 asks for.
        .library(name: "TrimlySMBKit", type: .dynamic, targets: ["TrimlySMBKit"]),
    ],
    dependencies: [
        // An exact version: the fork carries fixes the library depends on, and
        // the library reads private fields of libsmb2.
        .package(url: "https://github.com/zshbleaker/libsmb2", exact: "7.0.0-trimly.2"),
    ],
    targets: [
        .target(
            name: "TrimlySMBKit",
            dependencies: [.product(name: "libsmb2", package: "libsmb2")],
            resources: [.process("PrivacyInfo.xcprivacy")],
            swiftSettings: swiftSettings
        ),
        // The measurements of `smbprobe` and of the app in Examples/ProbeApp,
        // which compiles these sources itself. Not a product: it is a tool, not
        // part of the library.
        .target(
            name: "SMBProbeCore",
            dependencies: ["TrimlySMBKit"],
            swiftSettings: swiftSettings
        ),
        .executableTarget(
            name: "smbprobe",
            dependencies: ["SMBProbeCore", "TrimlySMBKit"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "TrimlySMBKitTests",
            dependencies: ["TrimlySMBKit"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SMBProbeTests",
            dependencies: ["SMBProbeCore", "smbprobe", "TrimlySMBKit"],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
