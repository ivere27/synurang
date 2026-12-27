// swift-tools-version:5.9
import Foundation
import PackageDescription

let synurangPath = ProcessInfo.processInfo.environment["SYNURANG_SWIFT_PACKAGE"] ?? "../../../swift"

let package = Package(
    name: "SwiftPeer",
    platforms: [
        .macOS(.v10_15),
    ],
    dependencies: [
        .package(name: "Synurang", path: synurangPath),
    ],
    targets: [
        .executableTarget(
            name: "SwiftPeer",
            dependencies: [
                .product(name: "SynurangLite", package: "Synurang"),
            ],
            path: "Sources"
        ),
    ]
)
