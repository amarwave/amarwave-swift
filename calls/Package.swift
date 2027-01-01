// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "amarwave-swift-calls",
    platforms: [.iOS(.v14), .macOS(.v11)],
    products: [
        .library(name: "AmarWaveCalls", targets: ["AmarWaveCalls"]),
    ],
    dependencies: [
        // Until the next version of the main package is out.
        .package(name: "amarwave-swift", path: ".."),
        .package(url: "https://github.com/livekit/client-sdk-swift.git", .upToNextMinor(from: "2.17.0")),
    ],
    targets: [
        .target(name: "AmarWaveRinging"),
        .target(
            name: "AmarWaveCalls",
            dependencies: [
                "AmarWaveRinging",
                .product(name: "AmarWave", package: "amarwave-swift"),
                .product(name: "LiveKit", package: "client-sdk-swift"),
            ]
        ),
        // `swift test` on a Mac. Calls themselves are only for iPhone and iPad.
        .testTarget(name: "AmarWaveCallsTests", dependencies: ["AmarWaveCalls"]),
    ]
)
