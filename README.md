# PWASim

PWASim previews a web app the way it runs **added to an iPhone or iPad Home Screen**: standalone, `viewport-fit=cover`, with the device's real safe areas, status bar, cut-out, home indicator or Home button, and rounded screen. It renders with WebKit: the system WebKit, or one of several downloaded WebKit builds that match landmark iOS versions.

It only models the installed-web-app case. A Safari tab, with its toolbars and browser chrome, is out of scope on purpose.

## Run it (macOS 14+, Apple silicon or Intel)

From this folder:

```bash
scripts/build-macos.sh --run
```

This builds `build/PWASim.app` (Swift Package, no third-party dependencies), signs it ad hoc and opens it. For a debug build: `cd macos && swift run`.

Check every device posture against the catalogue (builds first if needed):

```bash
scripts/selftest.py
```

Finger scrolling (mouse drags, glide, rubber band, long press) in a real WKWebView:

```bash
xcrun swiftc -O scripts/touch-selftest.swift -o build/touch-selftest && build/touch-selftest shared/runtime/pwasim-runtime.js
```

### Download a build

Every push to `main` builds the app in GitHub Actions (`.github/workflows/macos.yml`), runs `scripts/selftest.py` and `scripts/touch-selftest.swift`, and attaches `PWASim-macos-arm64.zip` and the posture screenshots to the run. A `v*` tag also publishes the zip as a release. The build is signed ad hoc, not notarized, so macOS quarantines the download; clear it once:

```bash
xattr -dr com.apple.quarantine PWASim.app
```

The bundled test page is served at `http://localhost:47811/test/` (File › Open Test Page, ⇧⌘T). It shows every value a PWA can read: `env(safe-area-inset-*)`, viewport units, `display-mode`, `navigator.standalone`, orientation, events and API availability.

## What it does

| Area | Behaviour |
|---|---|
| Devices | iPhone Duo (folded and unfolded; portrait and both landscapes on each screen, as the real device allows), iPhone 18 Pro (Dynamic Island), iPhone 17e (notch), iPhone SE (2nd generation) (Home button, classic status bar, upside-down), iPad Air 11-inch (M4) (Mac user agent, date and app name in the status bar, window-resize grabber, `screen.orientation.angle` 90 in portrait). Every number comes from the iOS Simulator; see [docs/devices.md](docs/devices.md). |
| Standalone | `display-mode: standalone` matches, `navigator.standalone === true`, iPhone UA and platform, touch events, `hover: none`/`pointer: coarse`, `apple-mobile-web-app-status-bar-style` (`default`, `black`, `black-translucent`), `theme-color`. |
| Safe areas | Real per-posture `env(safe-area-inset-*)`, `svh`/`lvh`/`dvh`, and `documentElement.clientHeight` (the small viewport, as on iOS). |
| Chrome | Status bar (live clock, signal, Wi-Fi, battery; Device › Clean Status Bar shows 9:41), Dynamic Island / notch / camera hole, home indicator or Home button, side buttons, rounded screen corners that clip the page. |
| Scrolling | iOS scroll indicators: no layout width, a thin indicator over the content while scrolling or when the pointer nears the edge, draggable. Mouse drags scroll like a finger: the page pans instead of selecting text, glides on after release with UIScrollView's deceleration, rubber-bands at the ends with the curve measured on iPadOS, and long press + drag selects. |
| Sizing | The device keeps its aspect ratio when you resize the window. Zoom presets: Physical Size ⌘1, Point Accurate ⌘2, Pixel Accurate ⌘3, Fit Screen ⌘4. Sharp at any Retina scale. |
| Motion | Rotate ⌘← / ⌘→ and Unfold/Fold ⇧⌘F animate and fire `resize`, `orientationchange` and `screen.orientation` `change`. A device only turns to positions it really allows. |
| Engines | Engine menu: System WebKit, or Playwright's WebKit builds for iOS 15.4, 16.4, 17.4, 18.0, 18.5, 26.0, 26.4, 27.2, downloaded on demand. iOS-version-gated APIs follow the chosen engine. See [docs/engines.md](docs/engines.md). |
| Web APIs | Notifications (iOS-style permission prompt, only from a tap), Web Push with a real local push endpoint that decrypts RFC 8291 payloads, Declarative Web Push (18.4+), Badging on the Dock icon, Wake Lock, Geolocation from Device › Location. iPhone gaps are enforced: no Fullscreen, no orientation lock, no Vibration, no Background Sync. See [docs/webkit-apis.md](docs/webkit-apis.md). |
| Feel | Remembers the device, posture, zoom, URL history, window position and engine. Web Inspector ⌥⌘I. Save Screenshot ⌘S (device pixels, chrome included). |

## Layout

| Path | What |
|---|---|
| `macos/` | The macOS app (AppKit + WKWebView). |
| `shared/devices.json` | Device geometry, measured. |
| `shared/engines.json` | iOS version → WebKit revision → build per macOS. |
| `windows/` | The Windows app (C#, .NET 10, Avalonia + Playwright's WebKit). |
| `shared/runtime/` | JS injected into every page: `pwasim-runtime.js` (standalone, safe areas, orientation, touch) and `pwasim-apis.js` (iOS API surface, scroll indicators). Used by both apps. |
| `testpage/` | The test page, its manifest and service worker. |
| `scripts/` | `build-macos.sh` (build the app), `selftest.py` (check every posture against `devices.json`; `--app` for the Windows build), `touch-selftest.swift` (finger scrolling in WKWebView). |
| `.github/workflows/` | `macos.yml` and `windows.yml`: build, self-test, upload the app; release on `v*` tags. |
| `docs/` | [devices](docs/devices.md), [engines](docs/engines.md), [Windows](docs/windows.md), [WebKit APIs](docs/webkit-apis.md), [verification](docs/verification.md), [libs](docs/libs/README.md), [iOS/WebKit landmarks research](docs/research-ios-webkit-landmarks.md). |

## Windows

`windows/` is a port to C# and [Avalonia](https://avaloniaui.net), rendering with Playwright's WebKit build for Windows (real WebKit, not WebView2). It uses the same device data, runtime and test page. It is checked in CI only so far. Build and run it with the .NET 10 SDK:

```bash
dotnet run --project windows
```

Every push builds `PWASim-windows-x64.zip` in GitHub Actions (`.github/workflows/windows.yml`) and runs the self-test against it. Develop › Dev Tools (F12) has a console with a script prompt, a network log and a storage view, since the WebKit inspector can't be used there. Details and limits (one engine, no element inspector): [docs/windows.md](docs/windows.md).

## Command-line options

Launch arguments are read as defaults, for example `open build/PWASim.app --args -device iphone-se-2 -rotation 90`.

| Option | Effect |
|---|---|
| `-device <id>` | `iphone-duo`, `iphone-18-pro`, `iphone-17e`, `iphone-se-2`, `ipad-air-11-m4` |
| `-folded YES/NO`, `-rotation 0/90/180/270` | Posture (physical rotation, counter-clockwise) |
| `-zoomMode physical/point/pixel/fit` | Zoom preset |
| `-url <url>` | Page to open |
| `-selfTest YES [-quitAfterSelfTest YES] [-selfTestShots <dir>] [-selfTestPause <s>]` | Walk every posture (as Develop › Run Posture Self-Test does), optionally saving a screenshot of each |
| `-screenshotTo <dir>` | Save one screenshot 3 s after launch |
