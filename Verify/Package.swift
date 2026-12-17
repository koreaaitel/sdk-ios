// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoreaAITelVerify",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "KoreaAITelVerify", targets: ["KoreaAITelVerify"])],
    targets: [
        .target(name: "KoreaAITelVerify"),
        .testTarget(name: "KoreaAITelVerifyTests", dependencies: ["KoreaAITelVerify"])
    ]
)
