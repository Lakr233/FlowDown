// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.
import PackageDescription

let package = Package(
    name: "Storage",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .macCatalyst(.v17),
    ],
    products: [
        .library(name: "Storage", type: .dynamic, targets: ["Storage"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-collections", from: "1.4.1"),
        .package(path: "../Logger"),
    ],
    targets: [
        .target(name: "Storage", dependencies: [
            .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "Logger", package: "Logger"),
        ]),
        .testTarget(
            name: "StorageTests",
            dependencies: [
                "Storage",
            ],
        ),
    ],
)
