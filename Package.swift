// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoreaAITelVoice",
    platforms: [.iOS(.v15), .macOS(.v13)],
    products: [
        .library(name: "KoreaAITelVoice", targets: ["KoreaAITelVoice"]),
        .library(name: "KoreaAITelVerify", targets: ["KoreaAITelVerify"]),
    ],
    dependencies: [
        .package(url: "https://github.com/stasel/WebRTC", exact: "156.0.0"),
    ],
    targets: [
        .target(name: "KoreaAITelVerify", path: "Verify/Sources/KoreaAITelVerify"),
        .target(
            name: "KoreaAITelVoice",
            dependencies: [.product(name: "WebRTC", package: "WebRTC")],
            resources: [.copy("PrivacyInfo.xcprivacy")]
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
