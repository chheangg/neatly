// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Neatly",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "NeatlyCore", targets: ["NeatlyCore"]),
        .executable(name: "neatly", targets: ["neatly"]),
    ],
    targets: [
        .target(name: "NeatlyCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "neatly", dependencies: ["NeatlyCore"]),
        .testTarget(name: "NeatlyCoreTests", dependencies: ["NeatlyCore"]),
    ]
)
