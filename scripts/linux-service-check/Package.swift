// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ServiceCheck",
    dependencies: [.package(path: "../ShareXAgent")],
    targets: [
        .executableTarget(name: "Driver", dependencies: [.product(name: "ShareXAgent", package: "ShareXAgent")])
    ]
)
