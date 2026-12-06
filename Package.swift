// swift-tools-version: 6.2
// SmartConnectMac — a native macOS peer for the stock Motorola Smart Connect Android app.
//
// Layout:
//   SmartConnectKit  – protocol, transport, discovery and feature actors (no UI state)
//   SmartConnectMac  – the MenuBarExtra app (UI, @Observable model, windows)
//
// The release .app bundle (Info.plist, entitlements, arm64-only) is produced by
// Scripts/make-app.sh, because SwiftPM alone cannot emit an app bundle.

import PackageDescription

let strictSwift6: [SwiftSetting] = [
    // Swift 6 language mode already implies complete strict concurrency checking;
    // these make the intent explicit and opt into the Swift 6.2 isolation improvements.
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "SmartConnectMac",
    platforms: [
        .macOS(.v15), // Sequoia → Tahoe (26) and later. Synchronization.Mutex needs 15+.
    ],
    products: [
        .executable(name: "SmartConnectMac", targets: ["SmartConnectMac"]),
        .executable(name: "SmartConnectDockProxy", targets: ["SmartConnectDockProxy"]),
        .library(name: "SmartConnectKit", targets: ["SmartConnectKit"]),
    ],
    dependencies: [
        // Google libwebrtc, prebuilt as an xcframework (macOS arm64 slice included).
        // Used strictly for the WebRTC media transport of screen mirroring / app streaming.
        .package(url: "https://github.com/stasel/WebRTC.git", from: "137.0.0"),
    ],
    targets: [
        .target(
            name: "SmartConnectKit",
            dependencies: [
                .product(name: "WebRTC", package: "WebRTC"),
            ],
            path: "Sources/SmartConnectKit",
            swiftSettings: strictSwift6
        ),
        .executableTarget(
            name: "SmartConnectMac",
            dependencies: ["SmartConnectKit"],
            path: "Sources/SmartConnectMac",
            exclude: ["Resources"],
            swiftSettings: strictSwift6 + [
                // Everything in the UI target is main-actor isolated unless stated otherwise.
                .defaultIsolation(MainActor.self),
            ]
        ),
        .executableTarget(
            name: "SmartConnectDockProxy",
            dependencies: [],
            path: "Sources/SmartConnectDockProxy",
            swiftSettings: strictSwift6 + [
                .defaultIsolation(MainActor.self),
            ]
        ),
        .testTarget(
            name: "SmartConnectKitTests",
            dependencies: ["SmartConnectKit"],
            path: "Tests/SmartConnectKitTests",
            swiftSettings: strictSwift6
        ),
    ],
    swiftLanguageModes: [.v6]
)
