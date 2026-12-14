# PWASim dependencies

PWASim has **no third-party code dependencies**: the Swift package declares none. It needs the toolchain, Apple system frameworks, and the downloaded WebKit builds, which are optional and loaded at run time.

Every version below was read with a tool on 2026-12-14.

| Dependency | Version | How it was checked | Note |
|---|---|---|---|
| Xcode | 27.1 (27A9275) | `xcodebuild -version` | [toolchain.md](toolchain.md) |
| Swift | 6.4 (swiftlang-6.4.0.34.1) | `swift --version` | Package uses tools 6.0, Swift 5 language mode |
| macOS (build host) | 27.0.1 (26A434) | `sw_vers` | App minimum is macOS 14 |
| WebKit.framework (system) | 22625.1.29.11.28 | `Info.plist` of `/System/Library/Frameworks/WebKit.framework` | The "System WebKit" engine |
| Playwright WebKit builds | r1668, r1860, r2035, r2083, r2182, r2248, r2287, r2405 | `gh api` on each Playwright release's `packages/playwright-core/browsers.json`, plus HEAD on each zip | [playwright-webkit.md](playwright-webkit.md) |
| AppKit, WebKit, QuartzCore, CryptoKit, Network, Security | come with the macOS SDK | linked by `Package.swift` or imported | No separate versions |
| `actions/checkout`, `actions/upload-artifact` (CI only) | v7.0.1, v7.0.2 | `gh api repos/actions/<name>/releases/latest` | [github-actions.md](github-actions.md); runner `macos-26` with Xcode 26.6 |
