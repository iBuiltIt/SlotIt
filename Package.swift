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
        .library(name: "SlotItSync", targets: ["SlotItSync"]),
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
        .target(name: "SlotItSync", dependencies: ["SlotItStore"], path: "Packages/SlotItSync"),
        .target(
            name: "SlotItPresentation",
            dependencies: ["SlotItStore", "SlotItDomain"],
            path: "Apps/SlotItShared/Presentation"
        ),
        .testTarget(
            name: "SlotItPresentationTests",
            dependencies: ["SlotItPresentation", "SlotItStore", "SlotItDomain"],
            path: "Packages/SlotItPresentationTests"
        ),
        .testTarget(
            name: "SlotItStoreTests",
            dependencies: ["SlotItStore", "SlotItDomain", .product(name: "GRDB", package: "GRDB.swift")],
            path: "Packages/SlotItStoreTests"
        ),
        .testTarget(name: "SlotItSyncTests", dependencies: ["SlotItSync", "SlotItStore"], path: "Packages/SlotItSyncTests"),
    ]
)
