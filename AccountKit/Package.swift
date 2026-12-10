// swift-tools-version:5.9
import PackageDescription

// Stage A of the in-app memory-limit support. The package has no dependencies yet: it exists so the
// framework build, the embedding step and the dlopen from Settings can be proven on their own before
// any Apple ID code lands here.
let package = Package(
    name: "AmethystAccount",
    platforms: [.iOS(.v14)],
    products: [
        .library(name: "AmethystAccount", type: .dynamic, targets: ["AmethystAccount"]),
    ],
    targets: [
        .target(name: "AmethystAccount", path: "Sources/AmethystAccount"),
    ]
)
