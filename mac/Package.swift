// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OpenSkydive",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "SkydiveKit", targets: ["SkydiveKit"]),
        .library(name: "SkydiveMac", targets: ["SkydiveMac"]),
        .executable(name: "skydive", targets: ["skydive"]),
        .executable(name: "SkydiveApp", targets: ["SkydiveApp"]),
    ],
    targets: [
        // Cross-platform core: protocol, bridge, session, simulated desktop. Foundation only.
        .target(name: "SkydiveKit"),
        // macOS accessibility/CGEvent desktop. Compiles to an empty module elsewhere.
        .target(name: "SkydiveMac", dependencies: ["SkydiveKit"]),
        .executableTarget(name: "skydive", dependencies: ["SkydiveKit", "SkydiveMac"]),
        // SwiftUI HUD (macOS only; prints a notice elsewhere).
        .executableTarget(name: "SkydiveApp", dependencies: ["SkydiveKit", "SkydiveMac"]),
        .testTarget(name: "SkydiveKitTests", dependencies: ["SkydiveKit", "SkydiveMac"]),
    ]
)
