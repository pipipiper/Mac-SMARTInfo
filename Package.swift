// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SMARTInfo",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SMARTInfo", targets: ["SMARTInfo"])
    ],
    targets: [
        .target(
            name: "CNVMeSMART",
            path: "Sources/CNVMeSMART",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("DiskArbitration")
            ]
        ),
        .executableTarget(
            name: "SMARTInfo",
            dependencies: ["CNVMeSMART"],
            path: "Sources/SMARTInfo",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("DiskArbitration"),
                .linkedFramework("AppKit")
            ]
        )
    ]
)
