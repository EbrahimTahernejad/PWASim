# PWASim for Windows

Status: **written, built and checked in CI only.** The source is in `windows/`. It has not been run on a Windows machine yet: the GitHub Actions `windows` workflow builds it and runs `scripts/selftest.py` against every device. The macOS app is still the reference implementation; where the two differ, the macOS one is right.

## Stack

| Piece | Choice | Why |
|---|---|---|
| Language, runtime | C# on .NET 10 (LTS) | One self-contained `.exe`; P-256 ECDH, HKDF and AES-GCM are built in, so Web Push decryption ports without a crypto library. |
| Window and drawing | [Avalonia](https://avaloniaui.net) 12.2.1 (Skia) | Native window on Windows, and it also runs on macOS and Linux, so the Windows build can be developed and checked away from Windows. The device chrome is drawn in code (`StreamGeometry`, `DrawingContext`), with no XAML. |
| Engine | Playwright's WebKit build for Windows (r2405, reported as Safari 27.2), driven by [Microsoft.Playwright](https://playwright.dev/dotnet/) 1.66.0 | Real WebKit, which keeps the "WebKit, not Chromium" rule. WebView2 (Chromium) was rejected for that reason. |

Versions and sources: [libs/windows.md](libs/windows.md).

## How it works

- **Rendering:** the page runs headless in a persistent Playwright context.
  - The viewport is the device screen in CSS points, and `deviceScaleFactor` is the device scale, so `devicePixelRatio` and layout match the device.
  - `page.Screencast` streams JPEG frames at device pixels.
  - `DeviceView` draws them inside the device chrome, clipped to the screen's continuous corners, at the window's real pixel density.
- **Device data:** `shared/devices.json` is shared with the macOS app.
  - `windows/src/Catalog.cs` ports `DeviceCatalog.swift`.
  - `windows/src/Chrome.cs` ports the chrome renderer from `DeviceView.swift`: body, band, buttons, status bar layouts, cut-outs, home indicator, Home button, iPad grabber, crease and notification banner.
- **Runtime:** the same `shared/runtime/*.js`, added with `AddInitScriptAsync` before any page script.
  - `window.webkit.messageHandlers.pwasim`, `pwasimAsk` and `pwasimFetch` are recreated over one Playwright binding (`__pwasimHost`).
  - The JavaScript therefore runs unchanged.
- **Standalone shims:** this WebKit has no iOS standalone hooks, so the host turns on two opt-in runtime shims (`shims: {displayMode, svh}`).
  - `(display-mode: standalone)` is rewritten to true in `@media` rules and `matchMedia()`, and other display modes to false.
  - `svh`/`svb` lengths are rewritten to `calc(n * (1vh - var(--pwasim-svi) / 100))`.
  - The macOS host needs neither, because WebKit SPI provides both.
- **Rotation and fold:** `SetViewportSizeAsync`, then `__pwasim.update(state)` fires `resize`, `orientationchange` and `screen.orientation` `change`.
  - Changing device restarts the browser context, because the scale and the user agent are fixed per context.
- **Input:**
  - Mouse goes to the page through `page.Mouse`. The runtime turns it into touch events, as on macOS.
  - The wheel scrolls through `Mouse.WheelAsync`.
  - Text goes in through `Keyboard.InsertTextAsync`; Backspace, Enter, the arrow keys and editing shortcuts are pressed as keys.
  - This WebKit has a `Touch` interface that can't be constructed, so the runtime supplies its own.
- **AI agents:** `windows/src/Mcp.cs` (MCP server and named pipe), `AgentTools.cs` (the tools) and `AgentGuide.cs` (the setup guide); see [mcp.md](mcp.md).
  - Input, dialogs, console and network go through Playwright's page API. A reload past the HTTP cache isn't available there, so `hard_reload` refetches the page's own files first.
  - The app is started through `cmd /c start`, so it outlives the agent: clients end a server's whole process tree.
- **Page dialogs:** `alert()`, `confirm()` and `prompt()` show as PWASim dialogs. "Leave this page?" is accepted.
- **Services:** `windows/src/PushService.cs` ports `PushService`.
  - It listens on `127.0.0.1:47811`: the test page at `/test/`, and a Web Push endpoint per subscription that decrypts RFC 8291 `aes128gcm` payloads.
  - Permission prompts use the iOS wording.
  - Notifications show as an in-device banner, and Declarative Web Push works on iOS 18.4+.
  - The badge goes in the window title.
  - Geolocation comes from Device › Location.

## Run and build

Needs the .NET 10 SDK. From this folder:

```bash
dotnet run --project windows
```

The first launch downloads Playwright's WebKit (about 66 MB on Windows) into the Playwright cache. `PWASim.exe install-webkit` does it ahead of time.

A self-contained Windows build, and the posture self-test against it:

```bash
dotnet publish windows/PWASim.Windows.csproj -c Release -r win-x64 --self-contained -o windows/publish
python scripts/selftest.py --app windows/publish/PWASim.exe
```

Command-line options are the macOS ones, except `-zoomMode physical` (see below).

## Limits compared with macOS

- **One engine.** Playwright publishes `win64` builds for current revisions only, so older iOS versions can't be emulated with an older engine. There is no Engine menu.
- **No Web Inspector; Dev Tools instead.** The page runs headless, and Playwright's docs say that opening the WebKit inspector pauses the script that drives the page. **Develop › Dev Tools** (F12 or Ctrl+Shift+I) is PWASim's own panel, fed by Playwright page events:
  - **Console:** `console.*` messages and uncaught errors, plus a prompt that runs JavaScript in the page (Enter runs, Shift+Enter adds a line, ↑/↓ for history; promises are awaited).
  - **Network:** each request with its status, method, time, type and URL; failures show the reason.
  - **Storage:** local and session storage, cookies (HttpOnly too), service workers, Cache Storage and IndexedDB of the current origin, and **Clear Site Data and Reload**.

  It has no element inspector, debugger or profiler. `PWASim.exe -devToolsTest report.txt` checks it, and CI runs that.
- **Small viewport by shim only.** `svh` comes from the CSS rewrite, and `documentElement.clientHeight` from the runtime's getter. The engine's real small viewport is still the large one, which matters only to code that reads the layout viewport some other way.
- **No Physical Size zoom.** Windows doesn't report the panel's physical size in a form Avalonia exposes. The zoom presets are Point Accurate (Ctrl+2), Pixel Accurate (Ctrl+3) and Fit Window (Ctrl+4).
- **Latency.** Every frame goes through the screencast, so scrolling feels a little behind the macOS app's in-process WKWebView.

## Alternative kept in reserve

Embed WebKit directly in an HWND through WebKit's Windows port (`WKViewCreate` from WebKit2's C API). It gives lower latency and an inspector, but it means building against WebKit's Windows SDK, which Playwright doesn't ship.
