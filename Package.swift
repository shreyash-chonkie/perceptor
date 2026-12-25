// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Perceptor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PerceptorCore",
            targets: ["PerceptorCore"]
        ),
        .executable(
            name: "perceptor-vision",
            targets: ["perceptor-vision"]
        ),
        .executable(
            name: "PerceptorApp",
            targets: ["PerceptorApp"]
        ),
        .executable(
            name: "perceptor",
            targets: ["perceptor"]
        )
    ],
    targets: [
        .target(
            name: "PerceptorCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .executableTarget(
            name: "perceptor-vision",
            dependencies: ["PerceptorCore"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia")
            ]
        ),
        .executableTarget(
            name: "PerceptorApp",
            dependencies: ["PerceptorCore"],
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "perceptor",
            dependencies: ["PerceptorCore"]
        ),
        .testTarget(
            name: "PerceptorCoreTests",
            dependencies: ["PerceptorCore"]
        )
    ]
)
