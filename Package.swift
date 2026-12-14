// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "NostrKit",
    platforms: [
        // Floor is iOS 18 / macOS 15 / Mac Catalyst 18 — what's needed
        // for Swift 6.2 language features used here (isolated deinit from
        // SE-0371, Sendable URLSession tasks, @Observable MainActor classes).
        // Widens reach vs. requiring the current OS major.
        //
        // tvOS and watchOS are not listed: NostrKit does not build for them.
        // Its key stores use LocalAuthentication — tvOS has no such framework,
        // watchOS has no biometric policy — and watchOS keeps ordinary apps
        // from opening the WebSockets that relays need (TN3135). A platform
        // that is not listed is not forbidden (SwiftPM cannot do that); it is
        // only no longer promised.
        .macOS(.v15),
        .iOS(.v18),
        .macCatalyst(.v18)
    ],
    products: [
        .library(
            name: "NostrKit",
            targets: ["NostrKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/SparrowTek/CoreNostr.git", branch: "main"),
//        .package(url: "https://github.com/SparrowTek/CoreNostr.git", from: "4.0.0"),
//        .package(path: "../CoreNostr"),
    ],
    targets: [
        .target(
            name: "NostrKit",
            dependencies: [
                "CoreNostr",
            ],
            resources: [
                // What the library does that an app has to account for:
                // `EventCache` reads the dates and sizes of its own files.
                .process("PrivacyInfo.xcprivacy"),
            ]),
        .testTarget(
            name: "NostrKitTests",
            dependencies: ["NostrKit"]
        ),
    ]
)
