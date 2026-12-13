// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoreaAITelVoice",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "KoreaAITelVoice", targets: ["KoreaAITelVoice"])],
    dependencies: [
        .package(url: "https://github.com/stasel/WebRTC", exact: "156.0.0"),
    ],
    targets: [
        .target(
            name: "KoreaAITelVoice",
            dependencies: [.product(name: "WebRTC", package: "WebRTC")]
        ),
        .testTarget(
            name: "KoreaAITelVoiceTests",
            dependencies: [
                "KoreaAITelVoice",
                .product(name: "WebRTC", package: "WebRTC"),
            ]
        ),
    ]
)
