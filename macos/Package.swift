// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OrpheusApp",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "OrpheusApp", targets: ["OrpheusApp"])
    ],
    targets: [
        .executableTarget(
            name: "OrpheusApp",
            path: "Sources/OrpheusApp"
        )
    ]
)
