# Windows build dependencies

Every version below was read with a tool on 2026-12-14. The app is `windows/PWASim.Windows.csproj`.

| Dependency | Version | How it was checked | Source |
|---|---|---|---|
| .NET SDK | 10.0.405 (runtime 10.0.x, LTS) | `releases-index.json`, channel 10.0, `latest-sdk` | https://dotnetcli.blob.core.windows.net/dotnet/release-metadata/releases-index.json |
| Avalonia, Avalonia.Desktop, Avalonia.Themes.Fluent | 12.2.1 | NuGet flat container `index.json` for each package; newest non-preview | https://api.nuget.org/v3-flatcontainer/avalonia/index.json |
| Microsoft.Playwright | 1.66.0 | NuGet flat container `index.json` | https://api.nuget.org/v3-flatcontainer/microsoft.playwright/index.json |
| Playwright WebKit build (pinned by Playwright 1.66) | r2405, `browserVersion` 27.2; `webkit-win64.zip` | `gh api` on `packages/playwright-core/browsers.json` at `v1.66.0` | https://github.com/microsoft/playwright/blob/v1.66.0/packages/playwright-core/browsers.json |
| `actions/setup-dotnet` (CI only) | v6.1.0 (2026-11-03), used as `@v6` | `gh api repos/actions/setup-dotnet/releases/latest`; README at v6.1.0 | [github-actions.md](github-actions.md) |

## Avalonia 12 (two majors past what I knew: read before writing code)

Read: the Avalonia 12 breaking-changes page and the 12.x release notes. What the code relies on, and what changed:

- .NET 8 or later only; .NET 10 is the recommended target. `UsePlatformDetect()` now includes HarfBuzz text shaping.
- Skia is the only renderer (Direct2D was removed). `DrawingContext.PushPreTransform` is gone; use `PushTransform` (the matrix is applied before the current one, which is what the chrome renderer expects).
- `Window.SystemDecorations` → `WindowDecorations`; `TextBox.Watermark` → `PlaceholderText`; `ToggleButton.Checked` → `IsCheckedChanged`; `Screen` is abstract; gesture events moved to `InputElement`; `DispatcherTimer` binds to the current dispatcher.
- Compiled bindings are the default. PWASim builds its UI in code and has no XAML, so none of the binding changes apply.
- APIs used: `AppBuilder.Configure(Func<App>)`, `StartWithClassicDesktopLifetime`, `FluentTheme`, `Control.Render(DrawingContext)`, `StreamGeometry` (`BeginFigure`, `LineTo`, `CubicBezierTo`, `QuadraticBezierTo`), `DrawingContext.PushGeometryClip`, `DrawGeometry`, `DrawRectangle` with `BoxShadows`, `FormattedText`, `Bitmap(Stream)`, `RenderTargetBitmap`, `KeyBinding`, `ShowDialog`.

## Microsoft.Playwright 1.66 (current API read from the 1.66 .NET source, not memory)

- `Playwright.CreateAsync()`, `BrowserType.LaunchPersistentContextAsync(userDataDir, options)` with `Headless`, `ViewportSize`, `DeviceScaleFactor`, `UserAgent`, `HasTouch`, `IsMobile`, `IgnoreHTTPSErrors`, `ServiceWorkers`, `Locale`.
- `IBrowserContext.AddInitScriptAsync(script)` returns an `IAsyncDisposable`, so a changed state replaces the script instead of stacking.
- `IBrowserContext.ExposeBindingAsync<T>(name, Action<BindingSource, T>)`; `BindingSource` has `Context`, `Page`, `Frame`. Replies go back with `Frame.EvaluateAsync`.
- `IPage.Screencast.StartAsync(new ScreencastStartOptions { OnFrame, Size, Quality })`; each `ScreencastFrame` has `Data` (JPEG bytes), `Timestamp`, `ViewportWidth`, `ViewportHeight`. This replaces the older CDP-only screencast and works for WebKit.
- `IPage.Mouse` (`MoveAsync`, `DownAsync`, `UpAsync`, `WheelAsync`), `IPage.Keyboard` (`PressAsync`, `InsertTextAsync`), `SetViewportSizeAsync`, `GotoAsync` with `WaitUntilState.Commit`, `SetContentAsync`, `ScreenshotAsync`.
- `Microsoft.Playwright.Program.Main(["install", "webkit"])` installs the pinned WebKit build; `PWASim.exe install-webkit` calls it.

## .NET APIs used instead of a crypto library

`ECDiffieHellman` (P-256, `DeriveRawSecretAgreement`), `HKDF.Extract`/`Expand` (SHA-256), `AesGcm` (16-byte tag), `RandomNumberGenerator`. All are in the base library on Windows (CNG), macOS and Linux.
