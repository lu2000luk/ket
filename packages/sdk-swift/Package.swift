// swift-tools-version:5.9
import PackageDescription

// KetTracing (plan 21 §6.3): standalone zero-config tracing for iOS until the full Swift SDK (#43) absorbs it.
let package = Package(
    name: "KetTracing",
    platforms: [.iOS(.v13), .macOS(.v12), .tvOS(.v13)],
    products: [.library(name: "KetTracing", targets: ["KetTracing"])],
    targets: [
        .target(name: "KetTracing"),
        .testTarget(name: "KetTracingTests", dependencies: ["KetTracing"]),
    ]
)
