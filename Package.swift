// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Connection",
    platforms: [.macOS(.v14)],
    targets: [
        // Thin C layer over the system libcurl (its setopt calls are variadic, so Swift can't call them).
        .target(name: "CCurl", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "FTPCore", dependencies: ["CCurl"]),
        .executableTarget(name: "Connection", dependencies: ["FTPCore"]),
        // End-to-end checks, run by scripts/test.sh against scripts/test_server.py.
        .executableTarget(name: "ftpcheck", dependencies: ["FTPCore"]),
    ]
)
