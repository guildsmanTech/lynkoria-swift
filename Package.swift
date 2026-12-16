// swift-tools-version:6.0
import Foundation
import PackageDescription

// LynkoriaCore (Foundation only: messaging, presence, push payloads, tokens) builds on Linux so it
// can be tested in CI containers. The Lynkoria target adds LiveKit media, CallKit and PushKit and
// builds only for Apple platforms. Set LYNKORIA_CORE_ONLY=1 to skip resolving LiveKit (Linux CI).
let coreOnly = ProcessInfo.processInfo.environment["LYNKORIA_CORE_ONLY"] == "1"

var products: [Product] = [.library(name: "LynkoriaCore", targets: ["LynkoriaCore"])]
var dependencies: [Package.Dependency] = []
var targets: [Target] = [
    .target(name: "LynkoriaCore"),
    .testTarget(name: "LynkoriaCoreTests", dependencies: ["LynkoriaCore"], resources: [.copy("Fixtures")]),
]

if !coreOnly {
    products.append(.library(name: "Lynkoria", targets: ["Lynkoria"]))
    dependencies.append(.package(url: "https://github.com/livekit/client-sdk-swift.git", from: "2.19.0"))
    targets.append(
        .target(
            name: "Lynkoria",
            dependencies: ["LynkoriaCore", .product(name: "LiveKit", package: "client-sdk-swift")]
        )
    )
    // Media and CallKit tests: Apple platforms only (`swift test` on a Mac, or Xcode).
    targets.append(.testTarget(name: "LynkoriaTests", dependencies: ["Lynkoria"]))
}

let package = Package(
    name: "Lynkoria",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: products,
    dependencies: dependencies,
    targets: targets,
    // Swift 6 language mode; LynkoriaCore compiles and its tests pass with Swift 6.1 and 6.4 on Linux.
    swiftLanguageModes: [.v6]
)
