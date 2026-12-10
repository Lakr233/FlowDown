// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Logger",
    platforms: [.macOS(.v11), .iOS(.v16), .macCatalyst(.v16)],
    products: [.library(name: "Logger", targets: ["Logger"])],
    targets: [.target(name: "Logger"), .testTarget(name: "LoggerTests", dependencies: ["Logger"])]
)
