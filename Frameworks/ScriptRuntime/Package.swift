// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScriptRuntime",
    platforms: [.iOS(.v17), .macCatalyst(.v17), .macOS(.v14)],
    products: [.library(name: "ScriptRuntime", type: .dynamic, targets: ["ScriptRuntime"])],
    targets: [.target(name: "ScriptRuntime", linkerSettings: [.linkedFramework("JavaScriptCore")])]
)
