// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Underlay",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        // bootstrap_check_in and friends are not visible to Swift.
        .target(name: "CMach"),
        .executableTarget(
            name: "Underlay",
            dependencies: [
                "CMach",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // Info.plist in the binary, for running it outside the bundle:
            // macOS stops a process that uses the microphone without a
            // usage string.
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                "-Xlinker", "__info_plist", "-Xlinker", Context.packageDirectory + "/Info.plist",
            ])]
        ),
        .executableTarget(
            name: "underlay-usb", path: "Sources/UnderlayUSB",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "USBTests", dependencies: ["underlay-usb"]),
        .testTarget(name: "UnderlayTests", dependencies: ["Underlay"]),
    ]
)
