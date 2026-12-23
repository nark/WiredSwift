// swift-tools-version:5.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

var dependencies: [Package.Dependency] = []
var products: [Product] = []
var targetDependencies: [Target.Dependency] = []
var targets: [Target] = []

    

dependencies.append(.package(name: "AEXML", url: "https://github.com/tadija/AEXML.git", from: "4.5.0"))
dependencies.append(.package(name: "CryptoSwift", url: "https://github.com/krzyzanowskim/CryptoSwift.git", from: "1.9.0")) // 1.3.0
dependencies.append(.package(name: "Queuer", url: "https://github.com/FabrizioBrancati/Queuer.git", from: "2.0.0"))
#if !os(Linux)
dependencies.append(.package(name: "DataCompression", url: "https://github.com/mw99/DataCompression.git", from: "3.9.0"))
#endif
dependencies.append(.package(url: "https://github.com/apple/swift-argument-parser", from: "0.4.0"))
dependencies.append(.package(url: "https://github.com/groue/GRDB.swift.git", from: "6.0.0"))
dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"))
dependencies.append(.package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.1.0"))
#if os(macOS)
// Updates the Wired Server application. Pinned to one version, the one Wired Client pins too:
// moving to another is a decision, taken after reading its release notes and security advisories.
dependencies.append(.package(name: "Sparkle", url: "https://github.com/sparkle-project/Sparkle", .exact("2.11.1")))
#endif

targetDependencies.append(.byName(name: "AEXML"))
targetDependencies.append(.byName(name: "CryptoSwift"))
targetDependencies.append(.byName(name: "SocketSwift"))
targetDependencies.append(.byName(name: "Queuer"))
#if !os(Linux)
targetDependencies.append(.byName(name: "DataCompression"))
#else
targetDependencies.append(.byName(name: "CZlib"))
targetDependencies.append(.byName(name: "CLZ4"))
#endif
targetDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
targetDependencies.append(.byName(name: "CWiredPQ"))
// Note: GRDB is added directly to the wired3 target below, not to WiredSwift lib

targets.append(
    .target(
        name: "SocketSwift",
        path: "Vendor/SocketSwift/Sources"
    )
)
// Post-quantum primitives (ML-KEM-768, ML-DSA-65): vendored C, built as two units that
// include the vendored sources, which are therefore left out of the target's own sources.
targets.append(
    .target(
        name: "CWiredPQ",
        path: "Sources/CWiredPQ",
        exclude: ["vendor"],
        cSettings: [.headerSearchPath(".")]
    )
)
targets.append(
    .target(
        name: "WiredSwift",
        dependencies: targetDependencies,
        resources: [.copy("Resources/wired.xml")]
    )
)
targets.append(
    .testTarget(
        name: "WiredSwiftTests",
        dependencies: ["WiredSwift"],
        exclude: ["Fixtures"]
    )
)
// Extended attributes are not part of the Glibc module on Linux.
#if os(Linux)
let wired3SystemDependencies: [Target.Dependency] = [.byName(name: "CXattr")]
#else
let wired3SystemDependencies: [Target.Dependency] = []
#endif
targets.append(
    .target(
        name: "wired3Lib",
        dependencies: [
            .byName(name: "WiredSwift"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
            .product(name: "GRDB", package: "GRDB.swift"),
        ] + wired3SystemDependencies,
        path: "Sources/wired3",
        exclude: ["main.swift"]
    )
)
targets.append(
    .executableTarget(
        name: "wired3",
        dependencies: ["wired3Lib"],
        path: "Sources/wired3",
        sources: ["main.swift"]
    )
)
targets.append(
    .testTarget(
        name: "wired3Tests",
        dependencies: [
            "wired3Lib",
            "WiredSwift",
            .product(name: "GRDB", package: "GRDB.swift"),
        ]
    )
)
targets.append(
    .testTarget(
        name: "wired3IntegrationTests",
        dependencies: [
            "wired3Lib",
            "WiredSwift",
        ]
    )
)

#if os(macOS)
let serverAppUpdateDependencies: [Target.Dependency] = [.product(name: "Sparkle", package: "Sparkle")]
#else
let serverAppUpdateDependencies: [Target.Dependency] = []
#endif
#if !os(Linux)
// Like wired3: everything in a library, that the tests can import, and a main.swift.
targets.append(
    .target(
        name: "WiredServerAppLib",
        dependencies: [
            .byName(name: "WiredSwift"),
            .byName(name: "CryptoSwift")
        ] + serverAppUpdateDependencies,
        path: "Sources/WiredServerApp",
        exclude: ["main.swift", "Resources"]
    )
)
targets.append(
    .executableTarget(
        name: "WiredServerApp",
        dependencies: ["WiredServerAppLib"],
        path: "Sources/WiredServerApp",
        sources: ["main.swift"],
        resources: [
            .process("Resources")
        ]
    )
)
targets.append(
    .testTarget(
        name: "WiredServerAppTests",
        dependencies: ["WiredServerAppLib"]
    )
)
#endif
products.append(
    .library(
        name: "WiredSwift",
        targets: ["WiredSwift"])
)
products.append(
    .library(
        name: "SocketSwift",
        targets: ["SocketSwift"])
)
products.append(
    .executable(
        name: "wired3",
        targets: ["wired3"])
)
#if !os(Linux)
products.append(
    .executable(
        name: "WiredServerApp",
        targets: ["WiredServerApp"])
)
#endif
#if os(Linux)
targets.append(
    .systemLibrary(
        name: "CZlib",
        pkgConfig: "zlib",
        providers: [
            .apt(["zlib1g-dev"]),
            .brew(["zlib"])
        ]
    )
)
targets.append(.systemLibrary(name: "CXattr"))
targets.append(
    .systemLibrary(
        name: "CLZ4",
        pkgConfig: "liblz4",
        providers: [
            .apt(["liblz4-dev"]),
            .brew(["lz4"])
        ]
    )
)
#endif

let package = Package(
    name: "WiredSwift",
    defaultLocalization: "en",
    platforms: [.iOS(.v13), .macOS("13.0")],
    products: products,
    dependencies: dependencies,
    targets: targets
)
