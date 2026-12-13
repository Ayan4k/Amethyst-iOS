// swift-tools-version: 6.0
//
//  MemoryLimitBridge
//
//  Swift bridge between the Objective-C launcher and SideSign, used by the
//  in-launcher "Memory Limit" settings section to enable the Increased
//  Memory Limit capability on the user's own App ID. Built by
//  scripts/build-sidesign-bridge.sh into MemoryLimitBridge.framework.
//
//  SideSign is pinned to an exact revision so CI builds are reproducible;
//  bump it deliberately, not implicitly. AnisetteKit must stay on branch
//  "main": SideSign itself requires it that way, and SwiftPM rejects the
//  same package being required by two different revision-based
//  requirements (build 62 failed exactly that way when we pinned it).
//

import PackageDescription

let package = Package(
    name: "MemoryLimitBridge",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "MemoryLimitBridge",
            type: .dynamic,
            targets: ["MemoryLimitBridge"]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/SideStore/SideSign.git",
            revision: "752d1ef602aa792a432ffa1e71646dc1ecf7363c"
        ),
        .package(
            url: "https://github.com/mahee96/AnisetteKit.git",
            branch: "main"
        )
    ],
    targets: [
        .target(
            name: "MemoryLimitBridge",
            dependencies: [
                .product(name: "SideSign", package: "SideSign"),
                .product(name: "AnisetteKit", package: "AnisetteKit")
            ],
            path: "Sources/MemoryLimitBridge"
        )
    ],
    swiftLanguageModes: [.v5]
)
