// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TokenBar",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TokenBarCore", targets: ["TokenBarCore"]),
        .library(name: "TokenBarSharedUI", targets: ["TokenBarSharedUI"]),
        .library(name: "TokenBarAppUI", targets: ["TokenBarAppUI"]),
        .executable(name: "TokenBar", targets: ["TokenBar"]),
        .executable(name: "tokenbar-cli", targets: ["TokenBarCLI"]),
    ],
    targets: [
        .target(
            name: "TokenBarCore",
            path: "Sources/TokenBarCore",
            resources: [
                .copy("Resources/remote_collect.py"),
                .copy("Resources/model_prices.json"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "TokenBarSharedUI",
            dependencies: ["TokenBarCore"],
            path: "Sources/TokenBarSharedUI",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "TokenBarAppUI",
            dependencies: ["TokenBarCore", "TokenBarSharedUI"],
            path: "Sources/TokenBarAppUI",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "TokenBar",
            dependencies: ["TokenBarCore", "TokenBarAppUI"],
            path: "Sources/TokenBar",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-parse-as-library"]),
            ]
        ),
        .executableTarget(
            name: "TokenBarCLI",
            dependencies: ["TokenBarCore", "TokenBarAppUI"],
            path: "Sources/TokenBarCLI",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-parse-as-library"]),
            ]
        ),
        .testTarget(
            name: "TokenBarTests",
            dependencies: ["TokenBarCore", "TokenBarAppUI"],
            path: "Tests/TokenBarTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
