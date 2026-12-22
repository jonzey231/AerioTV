// swift-tools-version:5.9
// The Apple modules the logic tests import, for Linux. CryptoKit is Apple's own open-source
// swift-crypto under the name the app uses, so hashes and pairing are checked with real code.
import PackageDescription

let package = Package(
    name: "LogicLinuxStubs",
    products: [.library(name: "LogicLinuxStubs", type: .dynamic, targets: ["Combine", "Compression", "CryptoKit", "Security"])],
    dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.3")],
    targets: [
        .target(name: "Combine"),
        .target(name: "Compression"),
        .target(name: "Security"),
        .target(name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")]),
    ]
)
