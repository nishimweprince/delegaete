// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DelegaeteMac",
    platforms: [.macOS("15.5")],
    dependencies: [.package(path: "../../packages/DelegaeteKit")],
    targets: [
        .executableTarget(name: "Delegaete", dependencies: [.product(name: "DelegaeteKit", package: "DelegaeteKit")],
                          path: "Delegaete/App"),
    ]
)
