// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SubKo",
    defaultLocalization: "ko",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SubKoCore", targets: ["SubKoCore"]),
        .library(name: "SubKoEngines", targets: ["SubKoEngines"]),
        .executable(name: "subko", targets: ["subko"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.1.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    ],
    targets: [
        .target(name: "SubKoCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(
            name: "SubKoEngines",
            dependencies: ["SubKoCore", .product(name: "WhisperKit", package: "WhisperKit")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "subko",
            dependencies: [
                "SubKoCore", "SubKoEngines",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "SubKoCoreTests", dependencies: ["SubKoCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
