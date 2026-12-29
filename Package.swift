// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskClean",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CDirScan", cSettings: [.unsafeFlags(["-O2"])]),
        .target(
            name: "DiskCleanCore",
            dependencies: ["CDirScan"],
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("NetFS")]
        ),
        .executableTarget(name: "DiskClean", dependencies: ["DiskCleanCore"]),
        // Development tool: checks scan speed and verdicts without a window (read-only)
        .executableTarget(name: "scanbench", dependencies: ["DiskCleanCore"]),
        .testTarget(name: "DiskCleanCoreTests", dependencies: ["DiskCleanCore", "DiskClean"]),
    ],
    swiftLanguageModes: [.v5]
)
