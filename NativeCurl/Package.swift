// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NativeCurl",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "NativeCurl", targets: ["NativeCurl"])],
    targets: [
        .binaryTarget(
            name: "NativeCurlCore",
            url: "https://github.com/Eslzzyl/Pixiv-SwiftUI/releases/download/native-0.1.3/NativeCurlCore.xcframework.zip",
            checksum: "d3f9624765ce34d7ffa8748bfd38dc297b07a823e6b4197c79f4f003b38ad580"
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
