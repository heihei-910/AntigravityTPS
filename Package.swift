// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AntigravityTPS",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TPSCore", targets: ["TPSCore"]),
        .library(name: "TPSCollectors", targets: ["TPSCollectors"]),
        .executable(name: "AntigravityTPS", targets: ["AntigravityTPS"]),
        .executable(name: "TPSBench", targets: ["TPSBench"])
    ],
    targets: [
        .target(
            name: "TPSCore",
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .unsafeFlags(["/opt/homebrew/opt/zstd/lib/libzstd.a"])
            ]
        ),
        .target(
            name: "TPSCollectors",
            dependencies: ["TPSCore"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("CoreServices"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "AntigravityTPS",
            dependencies: ["TPSCore", "TPSCollectors"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Charts")
            ]
        ),
        .executableTarget(
            name: "TPSBench",
            dependencies: ["TPSCore", "TPSCollectors"]
        ),
        .testTarget(
            name: "TPSTests",
            dependencies: ["TPSCore", "TPSCollectors"]
        )
    ]
)
