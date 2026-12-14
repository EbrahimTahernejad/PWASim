# WebKit engines

## Decision

PWASim renders with **WebKit, swapped per iOS version**: the macOS system WebKit, or a downloaded WebKit build that matches a landmark iOS release. Chromium is never used.

`WKWebView` stays as the API. The engine behind it is whichever `WebKit.framework` the process loads, and that's chosen at launch:

1. Engine menu › pick a version. If the build isn't on disk, PWASim offers to download it (size shown, from a HEAD request) and unpacks it into `~/Library/Application Support/PWASim/engines/r<revision>/`.
2. PWASim saves the choice and re-executes itself (`execv`) with these variables set:
   - `DYLD_FRAMEWORK_PATH` and `DYLD_LIBRARY_PATH` point at that folder;
   - the same two again with the `__XPC_` prefix, so WebKit's XPC services (WebContent, Networking, GPU) load the same frameworks;
   - `PWASIM_ENGINE`.
3. On launch PWASim checks which `WebKit.framework` actually loaded (`Bundle(for: WKWebView.self)`). If it isn't the one asked for, it says so.

One process can hold only one WebKit, so a relaunch is unavoidable. The page state survives it: URL, device, posture, zoom and window position are restored.

`build-macos.sh` signs ad hoc **without the hardened runtime**. The hardened runtime (and library validation) strips `DYLD_*` variables, so with it the swap would silently fall back to the system WebKit.

## Builds

The builds are [Playwright's WebKit builds](https://github.com/microsoft/playwright), stock WebKit compiled per macOS major version and hosted at `https://cdn.playwright.dev/builds/webkit/<revision>/webkit-<platform>.zip`.

Each Playwright release pins one WebKit revision, and that release's `browsers.json` names the Safari version the revision corresponds to. For each label, the table uses the last revision published with it. Both were read from every release's `browsers.json` with `gh api` on 2026-12-14. Which zips exist was checked with HEAD requests on the same day.

| Engine | Revision | Builds that exist | Why this version |
|---|---|---|---|
| iOS 15.4 | r1668 | mac-12-arm64 | Before Web Push; baseline for old devices |
| iOS 16.4 | r1860 | mac-12-arm64, mac-13-arm64 | Web Push for Home Screen apps (only after a user tap), Badging, manifest `id`, Wake Lock in WebKit |
| iOS 17.4 | r2035 | mac-13-arm64, mac-14-arm64 | |
| iOS 18.0 | r2083 | mac-13/14/15-arm64 | |
| iOS 18.5 | r2182 | mac-14/15-arm64 | After 18.4: Declarative Web Push, `window.pushManager`, Wake Lock working in web apps |
| iOS 26.0 | r2248 | mac-14/15-arm64 | Every Home Screen site opens as a web app |
| iOS 26.4 | r2287 | mac-15-arm64 | |
| iOS 27.2 | r2405 | mac-15-arm64, mac-26-arm64 | Current |

PWASim picks the newest build whose macOS major version is at or below this Mac's. A version with no such build is greyed out in the menu.

Sizes checked: r2405 mac-26-arm64 is 88.8 MB, r2035 mac-14 is 70.6 MB.

The full landmark research, with sources, is in [research-ios-webkit-landmarks.md](research-ios-webkit-landmarks.md).

## Limits (stated, not hidden)

- **These are WebKit trunk snapshots, not iOS's WebKit.** They're the same engine generation as the iOS release they're labelled with, but not Apple's shipping build. Feature-detect; don't treat a version as bit-for-bit iOS.
- **The iOS-only behaviour comes from PWASim**, not from the build: safe areas, standalone mode, the iPhone UA, push permission rules, missing Fullscreen and orientation lock. `pwasim-apis.js` gates it by the chosen iOS version: Push, Notifications and Badging from 16.4; `window.pushManager` and usable Wake Lock from 18.4.
- **Builds made for an older macOS.** PWASim allows any build made for this Mac's macOS or older. The macOS 13 build of iOS 16.4 loads on macOS 27 (below); the macOS 12-only iOS 15.4 build hasn't been tried. If a build doesn't load, dyld falls back and PWASim reports that the requested engine didn't load.
- **Verified on macOS 27.0.1 (2026-12-14):** a WKWebView process started with the `DYLD_*` and `__XPC_DYLD_*` variables loaded the downloaded framework and rendered a page in its WebContent process, for both builds tried:

  | Engine | `Bundle(for: WKWebView.self)` | Version | View Transitions | CSS anchor positioning |
  |---|---|---|---|---|
  | System | /System/Library/Frameworks/WebKit.framework | 22625.1.29.11.28 | yes | yes |
  | iOS 27.2 (r2405, mac-26-arm64) | …/engines/r2405/WebKit.framework | 627.1.10+ | yes | yes |
  | iOS 16.4 (r1860, mac-13-arm64) | …/engines/r1860/WebKit.framework | 616.1.17+ | no | no |

  So a build made for macOS 13 still loads on macOS 27. The other builds haven't been tried.
