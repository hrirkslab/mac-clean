// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacClean",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacClean", targets: ["MacClean"]),
        .executable(name: "ClipHistory", targets: ["ClipHistory"]),
    ],
    targets: [
        .target(name: "MacCleanCore"),
        .executableTarget(name: "MacClean", dependencies: ["MacCleanCore"]),
        .testTarget(name: "MacCleanCoreTests", dependencies: ["MacCleanCore"]),
        .target(name: "ClipboardCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "ClipHistory", dependencies: ["ClipboardCore"]),
        .testTarget(name: "ClipboardCoreTests", dependencies: ["ClipboardCore"]),
    ]
)
