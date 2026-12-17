// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DelegaeteKit",
    platforms: [.macOS("15.5")],
    products: [
        .library(name: "DelegaeteKit", targets: [
            "Domain", "AudioCapture", "Screenshots", "Persistence", "Session", "Generation", "ContextIndex",
            "CompanionServer", "Transcription", "WhisperBridge",
        ]),
        .executable(name: "delegaete-platform-probe", targets: ["PlatformProbe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.7.1"),
        .package(url: "https://github.com/vapor/vapor.git", exact: "4.115.1"),
        .package(url: "https://github.com/jpsim/Yams.git", exact: "5.4.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.23.0"),
        // Keep the transitive collection library compatible with the Xcode 26 toolchain.
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.7.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.8.1"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.39.1"),
    ],
    targets: [
        .target(name: "Domain"),
        .target(name: "AudioCapture", dependencies: ["Domain"]),
        .target(name: "Screenshots"),
        .target(name: "Persistence", dependencies: ["Domain", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "Session", dependencies: ["Domain", "Persistence", "Generation", "Transcription", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "Generation", dependencies: ["Domain"]),
        .target(name: "ContextIndex", dependencies: ["Domain", "Persistence", "Generation", .product(name: "Yams", package: "Yams")]),
        .target(name: "CompanionServer", dependencies: [
            "Domain", "Session", .product(name: "Vapor", package: "vapor"),
            .product(name: "X509", package: "swift-certificates"), .product(name: "SwiftASN1", package: "swift-asn1"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
        ]),
        .target(name: "WhisperBridge", dependencies: ["Domain"], exclude: ["native"]),
        .target(name: "Transcription", dependencies: ["Domain", "WhisperBridge"]),
        .executableTarget(name: "PlatformProbe", dependencies: ["Domain", "AudioCapture", "Screenshots", "Transcription"]),
        .testTarget(name: "DelegaeteKitTests", dependencies: [
            "Domain", "AudioCapture", "Persistence", "Session", "Generation", "ContextIndex", "CompanionServer",
            "Transcription", .product(name: "GRDB", package: "GRDB.swift"), .product(name: "Vapor", package: "vapor"),
        ]),
    ]
)
