// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AppleSiliconPersonalAgent",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "SiliconAgentCore",
            targets: ["SiliconAgentCore"]
        ),
        .executable(
            name: "SiliconAgentApp",
            targets: ["SiliconAgentApp"]
        ),
        .executable(
            name: "SiliconAgentSelfTest",
            targets: ["SiliconAgentSelfTest"]
        )
    ],
    targets: [
        .target(
            name: "SiliconAgentCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Metal"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreML"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Security"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "SiliconAgentApp",
            dependencies: ["SiliconAgentCore"]
        ),
        .executableTarget(
            name: "SiliconAgentSelfTest",
            dependencies: ["SiliconAgentCore"]
        )
    ]
)
