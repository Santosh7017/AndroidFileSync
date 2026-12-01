// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "QuickShareCore",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "QuickShareCore",
            targets: ["QuickShareCore"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.21.0"),
        .package(url: "https://github.com/leif-ibsen/SwiftECC.git", exact: "3.5.3"),
        .package(url: "https://github.com/leif-ibsen/BigInt", exact: "1.9.0"),
        .package(url: "https://github.com/leif-ibsen/ASN1", exact: "2.0.3")
    ],
    targets: [
        .target(
            name: "QuickShareCore",
            dependencies: [
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "SwiftECC", package: "SwiftECC"),
                .product(name: "BigInt", package: "BigInt"),
                .product(name: "ASN1", package: "ASN1")
            ],
            path: "Sources/QuickShareCore"
        ),
        .testTarget(
            name: "QuickShareCoreTests",
            dependencies: ["QuickShareCore"],
            path: "Tests/QuickShareCoreTests"
        )
    ]
)
