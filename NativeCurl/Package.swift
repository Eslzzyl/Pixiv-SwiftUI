// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NativeCurl",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "NativeCurl", targets: ["NativeCurl"])],
    targets: [
        .binaryTarget(
            name: "NativeCurlCore",
            url: "https://github.com/Eslzzyl/Pixiv-SwiftUI/releases/download/native-0.1.2/NativeCurlCore.xcframework.zip",
            checksum: "bb25cbfb7665c233edcb3c2dbb0fe81cdd6c9af9cab09985b0b8907b7c4fb601"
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
