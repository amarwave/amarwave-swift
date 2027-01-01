// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AmarWave",
    platforms: [
        .iOS(.v14),
        .macOS(.v11),
        .watchOS(.v7),
        .tvOS(.v14),
    ],
    products: [
        .library(
            name: "AmarWave",
            targets: ["AmarWave"]
        ),
        // Audio and video calls, for iPhone and iPad.
        .library(
            name: "AmarWaveCalls",
            targets: ["AmarWaveCalls"]
        ),
    ],
    dependencies: [
        // Only for AmarWaveCalls. Xcode does not load it for apps without calls.
        .package(url: "https://github.com/livekit/client-sdk-swift.git", from: "2.21.0"),
    ],
    targets: [
        .target(
            name: "AmarWave",
            path: "Sources/AmarWave"
        ),
        .target(
            name: "AmarWaveRinging",
            path: "Sources/AmarWaveRinging"
        ),
        .target(
            name: "AmarWaveCalls",
            dependencies: [
                "AmarWave",
                .target(name: "AmarWaveRinging", condition: .when(platforms: [.iOS, .macCatalyst])),
                .product(name: "LiveKit", package: "client-sdk-swift", condition: .when(platforms: [.iOS, .macOS, .macCatalyst])),
            ],
            path: "Sources/AmarWaveCalls"
        ),
        .testTarget(
            name: "AmarWaveTests",
            dependencies: ["AmarWave"],
            path: "Tests/AmarWaveTests"
        ),
        .testTarget(
            name: "AmarWaveCallsTests",
            dependencies: ["AmarWaveCalls"],
            path: "Tests/AmarWaveCallsTests"
        ),
    ]
)
