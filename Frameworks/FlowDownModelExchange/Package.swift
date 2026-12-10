// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FlowDownModelExchange",
    platforms: [.iOS(.v13), .macOS(.v11), .macCatalyst(.v13), .tvOS(.v13), .visionOS(.v1)],
    products: [.library(name: "FlowDownModelExchange", targets: ["FlowDownModelExchange"])],
    targets: [.target(name: "FlowDownModelExchange"), .testTarget(name: "FlowDownModelExchangeTests", dependencies: ["FlowDownModelExchange"])]
)
