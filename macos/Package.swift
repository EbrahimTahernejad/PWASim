// swift-tools-version:6.0
// PWASim for macOS: AppKit + the system WKWebView. No third-party dependencies.
import PackageDescription

let package = Package(
    name: "PWASim",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "PWASim",
            path: "Sources/PWASim",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("WebKit"), .linkedFramework("AppKit"), .linkedFramework("QuartzCore")]
        ),
    ]
)
