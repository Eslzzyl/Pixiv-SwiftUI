// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NativeCurl",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "NativeCurl", targets: ["NativeCurl"])],
    targets: [
        .binaryTarget(name: "NativeCurlCore", path: "Artifacts/NativeCurlCore.xcframework"),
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
