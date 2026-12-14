# Windows build: decision and plan

Status: **decided, not built.** The macOS app is the reference implementation.

## Decision

Use **Playwright's WebKit build for Windows** (`webkit-win64.zip`, revision r2405, 66 MB, Windows 11 x64; listed in Playwright's `browsers.json` and checked on the CDN on 2026-12-14). It's real WebKit, which keeps the "WebKit, not Chromium" rule; WebView2 (Chromium) was rejected for that reason.

Run it **headless with screencast and input forwarding**, through the Playwright protocol the build already speaks (the `Playwright.app`/`pw_run` launcher on macOS, `Playwright.exe` on Windows):

- The page renders off-screen at the device's exact CSS size and device scale factor. Playwright's `deviceScaleFactor`, `isMobile` and `hasTouch` give real DPR and touch.
- Frames are streamed into the PWASim window at device pixels and composited with the same device chrome.
- Mouse, wheel and key input go back to the page as touch, wheel and keyboard events.
- The page gets the same `shared/runtime/*.js`, injected with `addInitScript`, so standalone mode, safe areas (`env()` rewriting), orientation and the iOS API surface behave as on macOS.
- The device data (`shared/devices.json`) and engine list (`shared/engines.json`, which gets `win64` builds) are shared too.

**Alternative kept in reserve:** embed WebKit directly in an HWND through WebKit's Windows port (`WKViewCreate` from WebKit2's C API). It gives lower latency, but it means building against WebKit's Windows SDK, which Playwright doesn't ship.

## Limits on Windows

- Only one engine version exists for Windows (Playwright publishes `win64` for current revisions only), so older iOS versions can't be emulated by engine there. The runtime's iOS-version gating still applies.
- No native `display-mode: standalone` or `navigator.standalone` hooks: both come from the runtime (`matchMedia` override and `navigator.standalone`), which is how the macOS app also reports them in older engines.
- `env(safe-area-inset-*)` is always 0 in non-iOS WebKit (it's only populated on the iOS family), so the runtime rewrites `env()` to its own variables, exactly as on macOS.

## Plan

1. GUI shell: a small native window (WinUI 3 or Win32 + Direct2D) that draws the device chrome from `devices.json`. That's a port of `DeviceView.swift`: continuous corners, status bar art, cut-outs, Home button.
2. Engine host: start `Playwright.exe` (WebKit) per engine; protocol over pipes; screencast into a Direct2D bitmap at device pixels.
3. Input: pointer to touch, wheel to scroll, keyboard, IME.
4. Runtime: inject `pwasim-runtime.js` and `pwasim-apis.js`; the host messages (`pwasim`, `pwasimAsk`) go over Playwright bindings instead of `WKScriptMessageHandler`.
5. Push server, permissions, banners, badge (taskbar overlay icon), location: port `Services.swift` (Windows CNG for P-256 / HKDF / AES-GCM).
6. Verify with the same test page and self-test against `docs/verification.md`.
