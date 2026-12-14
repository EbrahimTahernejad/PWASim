# Playwright WebKit builds

- **What:** stock WebKit compiled by the Playwright project for each macOS major version (and Windows x64), published as zips. Each zip holds `WebKit.framework`, `WebCore.framework`, `JavaScriptCore.framework`, the WebKit XPC services and Playwright's launcher.
- **Source:** https://github.com/microsoft/playwright. Revisions are pinned in `packages/playwright-core/browsers.json` of each release, and the zips are at `https://cdn.playwright.dev/builds/webkit/<revision>/webkit-<platform>.zip` (platforms used: `mac-12-arm64` … `mac-26-arm64`, `win64`).
- **Checked:** 2026-12-14, with `gh api repos/microsoft/playwright/releases` and each release's `browsers.json` (revision and `browserVersion`), plus `curl -I` on every zip listed in [`shared/engines.json`](../../shared/engines.json).

| Engine label | Revision | Latest Playwright browserVersion label it shipped under | Builds present |
|---|---|---|---|
| iOS 15.4 | 1668 | 15.4 | mac-12-arm64 |
| iOS 16.4 | 1860 | 16.4 | mac-12-arm64, mac-13-arm64 |
| iOS 17.4 | 2035 | 17.4 | mac-13-arm64, mac-14-arm64 |
| iOS 18.0 | 2083 | 18.0 | mac-13/14/15-arm64 |
| iOS 18.5 | 2182 | 18.5 | mac-14/15-arm64 |
| iOS 26.0 | 2248 | 26.0 | mac-14/15-arm64 |
| iOS 26.4 | 2287 | 26.4 | mac-15-arm64 |
| iOS 27.2 | 2405 | 27.2 | mac-15-arm64, mac-26-arm64; win64 |

**API used:** none at the code level. PWASim loads the framework in place of the system one with `DYLD_FRAMEWORK_PATH` and `DYLD_LIBRARY_PATH` (and `__XPC_`-prefixed copies for WebKit's XPC services), then uses the normal `WKWebView` API. Version-specific behaviour is feature-detected, never assumed.

**Downloaded on this machine so far:** r2405 (WebKit 627.1.10+, mac-26-arm64) and r1860 (WebKit 616.1.17+, mac-13-arm64), into `~/Library/Application Support/PWASim/engines/`. Both load and render through the DYLD swap on macOS 27.0.1 (see [../engines.md](../engines.md)).
