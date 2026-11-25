// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SlotIt",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "SlotItStore", targets: ["SlotItStore", "SlotItDomain"]),
        .library(name: "SlotItPoCDomain", targets: ["SlotItPoCDomain"]),
        .library(name: "SlotItPoCStore", targets: ["SlotItPoCStore"]),
        .library(name: "SlotItPoCSync", targets: ["SlotItPoCSync"]),
        .library(name: "SlotItPoCHarness", targets: ["SlotItPoCHarness"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(name: "SlotItDomain", path: "Packages/SlotItDomain"),
        .target(
            name: "SlotItStore",
            dependencies: ["SlotItDomain", .product(name: "GRDB", package: "GRDB.swift")],
            path: "Packages/SlotItStore"
        ),
        .testTarget(
            name: "SlotItStoreTests",
            dependencies: ["SlotItStore", "SlotItDomain", .product(name: "GRDB", package: "GRDB.swift")],
            path: "Packages/SlotItStoreTests"
        ),
        .target(name: "SlotItPoCDomain", dependencies: ["SlotItDomain"], path: "Packages/SlotItPoCDomain"),
        .target(
            name: "SlotItPoCStore",
            dependencies: [
                "SlotItPoCDomain",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Packages/SlotItPoCStore"
        ),
        .target(
            name: "SlotItPoCSync",
            dependencies: ["SlotItPoCDomain", "SlotItPoCStore"],
            path: "Packages/SlotItPoCSync"
        ),
        .target(
            name: "SlotItPoCHarness",
            dependencies: ["SlotItPoCDomain", "SlotItPoCStore", "SlotItPoCSync"],
            path: "Packages/SlotItPoCHarness"
        ),
        .executableTarget(
            name: "SlotItPoCMac",
            dependencies: ["SlotItPoCHarness"],
            path: "Apps/SlotItPoCMac"
        ),
        .executableTarget(
            name: "SlotItPoCIOS",
            dependencies: ["SlotItPoCHarness"],
            path: "Apps/SlotItPoCIOS"
        ),
        .testTarget(
            name: "SlotItPoCDomainTests",
            dependencies: ["SlotItPoCDomain"],
            path: "Packages/SlotItPoCDomainTests"
        ),
        .testTarget(
            name: "SlotItPoCStoreTests",
            dependencies: ["SlotItPoCStore"],
            path: "Packages/SlotItPoCStoreTests"
        ),
        .testTarget(
            name: "SlotItPoCSyncTests",
            dependencies: ["SlotItPoCSync", "SlotItPoCHarness"],
            path: "Packages/SlotItPoCSyncTests"
        ),
    ]
)
