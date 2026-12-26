// swift-tools-version:5.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import Foundation
import PackageDescription

var dependencies: [Package.Dependency] = []
var products: [Product] = []
var targetDependencies: [Target.Dependency] = []
var targets: [Target] = []

// Which system the package is built on decides what it contains:
// - Apple platforms: everything;
// - Linux: no Wired Server application, and the compression libraries of the system;
// - Windows: the library alone, see WINDOWS.md;
// - Android: the library alone, see ANDROID.md. It is always built from another system, which
//   `#if os` tells of here: WIRED_PLATFORM=android says what is being built.
let forAndroid = ProcessInfo.processInfo.environment["WIRED_PLATFORM"] == "android"
#if os(Windows)
let hasServer = false
let hasAppleFrameworks = false
#elseif os(Linux)
let hasServer = !forAndroid
let hasAppleFrameworks = false
#else
let hasServer = !forAndroid
let hasAppleFrameworks = !forAndroid
#endif

dependencies.append(.package(name: "AEXML", url: "https://github.com/tadija/AEXML.git", from: "4.5.0"))
dependencies.append(.package(name: "CryptoSwift", url: "https://github.com/krzyzanowskim/CryptoSwift.git", from: "1.9.0")) // 1.3.0
dependencies.append(.package(name: "Queuer", url: "https://github.com/FabrizioBrancati/Queuer.git", from: "2.0.0"))
if hasAppleFrameworks {
    dependencies.append(.package(name: "DataCompression", url: "https://github.com/mw99/DataCompression.git", from: "3.9.0"))
}
if hasServer {
    dependencies.append(.package(url: "https://github.com/apple/swift-argument-parser", from: "0.4.0"))
    dependencies.append(.package(url: "https://github.com/groue/GRDB.swift.git", from: "6.0.0"))
}
dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"))
#if !os(Windows)
if !forAndroid {
    dependencies.append(.package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.1.0"))
}
#if os(macOS)
// Updates the Wired Server application. Pinned to one version, the one Wired Client pins too:
// moving to another is a decision, taken after reading its release notes and security advisories.
if !forAndroid {
    dependencies.append(.package(name: "Sparkle", url: "https://github.com/sparkle-project/Sparkle", .exact("2.11.1")))
}
#endif
#endif

targetDependencies.append(.byName(name: "AEXML"))
targetDependencies.append(.byName(name: "CryptoSwift"))
targetDependencies.append(.byName(name: "SocketSwift"))
targetDependencies.append(.byName(name: "Queuer"))
#if os(Windows)
targetDependencies.append(.byName(name: "CWiredWindows"))
targetDependencies.append(.byName(name: "CWiredZlib"))
let socketDependencies: [Target.Dependency] = [.byName(name: "CWiredWindows")]
#elseif os(Linux)
if forAndroid {
    targetDependencies.append(.byName(name: "CWiredZlib"))
} else {
    targetDependencies.append(.byName(name: "CZlib"))
    targetDependencies.append(.byName(name: "CLZ4"))
}
let socketDependencies: [Target.Dependency] = []
#else
targetDependencies.append(.byName(name: forAndroid ? "CWiredZlib" : "DataCompression"))
let socketDependencies: [Target.Dependency] = []
#endif
targetDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
targetDependencies.append(.byName(name: "CWiredPQ"))
// Note: GRDB is added directly to the wired3 target below, not to WiredSwift lib

targets.append(
    .target(
        name: "SocketSwift",
        dependencies: socketDependencies,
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
        cSettings: [.headerSearchPath(".")],
        linkerSettings: [.linkedLibrary("bcrypt", .when(platforms: [.windows]))]
    )
)
#if os(Windows)
targets.append(
    .target(
        name: "CWiredWindows",
        cSettings: [.define("_CRT_SECURE_NO_WARNINGS")],
        linkerSettings: [.linkedLibrary("ws2_32"), .linkedLibrary("bcrypt"), .linkedLibrary("advapi32")]
    )
)
#endif
#if os(Windows)
let hasOwnZlib = true
#else
let hasOwnZlib = forAndroid
#endif
if hasOwnZlib {
    targets.append(
        .target(
            name: "CWiredZlib",
            path: "Vendor/Zlib",
            exclude: ["LICENSE", "README.md", "vendored-zlib.version"],
            cSettings: [.define("_CRT_SECURE_NO_WARNINGS")]
        )
    )
}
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
if hasServer {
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
}

#if os(macOS)
let serverAppUpdateDependencies: [Target.Dependency] = [.product(name: "Sparkle", package: "Sparkle")]
#else
let serverAppUpdateDependencies: [Target.Dependency] = []
#endif
if hasAppleFrameworks {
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
}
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
if hasServer {
    products.append(
        .executable(
            name: "wired3",
            targets: ["wired3"])
    )
}
if hasAppleFrameworks {
    products.append(
        .executable(
            name: "WiredServerApp",
            targets: ["WiredServerApp"])
    )
}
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
