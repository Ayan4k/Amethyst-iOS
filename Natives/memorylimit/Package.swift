// swift-tools-version: 6.0
//
//  MemoryLimitBridge
//
//  Swift bridge between the Objective-C launcher and SideSign, used by the
//  in-launcher "Memory Limit" settings section to enable the Increased
//  Memory Limit capability on the user's own App ID. Built by
//  scripts/build-sidesign-bridge.sh into MemoryLimitBridge.framework.
//
//  SideSign and AnisetteKit are pinned to exact revisions (the same ones
//  iRAM-Plus ships) so CI builds are reproducible; bump them deliberately,
//  not implicitly.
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
            revision: "db8b41022697b6c19be8a5f01a1ce834145a2a26"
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
