// swift-tools-version:6.0
import PackageDescription

// Builds and tests the example's Foundation-only code (demo directory, backend client, timeline)
// on any platform, including Linux: `LYNKORIA_CORE_ONLY=1 swift test`. The app itself is the
// Xcode project generated from project.yml (macOS only).
let package = Package(
    name: "LynkoriaExample",
    platforms: [.iOS(.v17), .macOS(.v14)],
    dependencies: [.package(name: "Lynkoria", path: "../..")],
    targets: [
        .target(name: "DemoSupport", dependencies: [.product(name: "LynkoriaCore", package: "Lynkoria")], path: "App/Support"),
        .testTarget(name: "DemoSupportTests", dependencies: ["DemoSupport"], path: "Tests/DemoSupportTests"),
    ],
    swiftLanguageModes: [.v6]
)
