// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NativeCurl",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "NativeCurl", targets: ["NativeCurl"])],
    targets: [
        .binaryTarget(
            name: "NativeCurlCore",
            url: "https://github.com/Eslzzyl/Pixiv-SwiftUI/releases/download/native-0.1.1/NativeCurlCore.xcframework.zip",
            checksum: "bce624693a6b97d91bc70acf5a7fd20e0f9265f5d09a38385c49cfcac182f781"
        ),
        .target(
            name: "NativeCurl",
            dependencies: ["NativeCurlCore"],
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("icucore"),
                .linkedLibrary("iconv"),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("SystemConfiguration")
            ]
        )
    ]
)
