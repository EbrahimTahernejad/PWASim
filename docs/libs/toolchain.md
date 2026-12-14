# Toolchain

- **Xcode 27.1** (build 27A9275), from `xcodebuild -version`, checked 2026-12-14.
- **Swift 6.4** (swift-driver 1.168.6, swiftlang-6.4.0.34.1), from `swift --version`, checked 2026-12-14.
- **The package:** `pwasim/macos/Package.swift` uses `swift-tools-version: 6.0`, platform `.macOS(.v14)`, and `.swiftLanguageMode(.v5)`. The AppKit and WebKit delegate code relies on main-thread conventions that Swift 6's strict concurrency would make noisy, and nothing here runs on other threads except the push listener, which uses the main queue.
- **Build:** `pwasim/scripts/build-macos.sh` runs `swift build -c release`, assembles `PWASim.app`, and signs it with `codesign --force --sign -`. That's an ad-hoc signature with no hardened runtime, on purpose: see [../engines.md](../engines.md).
