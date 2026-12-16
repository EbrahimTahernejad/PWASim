# How PWASim makes WebKit on a Mac behave like an iPhone home-screen app

## Native (WKWebView SPI, macOS)

Called through `method(for:)` with `@convention(c)` casts. Key-value coding is avoided: it fails silently on these.

| Effect | Call |
|---|---|
| `navigator.standalone === true` | `WKPreferences _setStandalone:` |
| `display-mode: standalone` matches | `WKWebViewConfiguration _setApplicationManifest:` with `_WKApplicationManifest initWithJSONData:manifestURL:documentURL:` built from the page's manifest (`display: standalone`) |
| `devicePixelRatio` = device scale | `WKWebView _setOverrideDeviceScaleFactor:` |
| `svh` vs `lvh` | `setMinimumViewportInset:maximumViewportInset:` (public on macOS 13.3+): the small viewport is the measured `smallViewportInset` shorter |
| Push, notifications, badge prefs | `_setPushAPIEnabled:`, `_setNotificationsEnabled:`, `_setNotificationEventEnabled:`, `_setAppBadgeEnabled:` exist; see Push below |
| Agent input waits for the page | `WKWebView _doAfterProcessingAllPendingMouseEvents:` after each mouse event, so a busy page can't squash a press and its release together |
| Agent input ignores the real mouse | WebKit fills in `buttons` from `+[NSEvent pressedMouseButtons]`. During an agent's gesture that method answers with the agent's button; otherwise a click anywhere on the Mac turned the agent's release into a move |
| Console for agents | `WKWebViewConfiguration _setShouldSendConsoleLogsToUIProcessForTesting:` and the UI delegate's `_webView:didReceiveConsoleLogForTesting:`: first argument only, no level, and not in r1860 and older. So page script also captures the console, and this adds what it can't see (CORS, CSP) |
| Network log for agents | `WKWebView _setResourceLoadDelegate:` (`webView:resourceLoad:didSendRequest:`, `didReceiveResponse:`, `didCompleteWithError:response:`); works on r1860, r2405 and the system WebKit |
| Page keeps running while covered | `WKWebView _setWindowOcclusionDetectionEnabled:` off, once an agent connects |

Public API with a catch: `callAsyncJavaScript`'s Swift version is a symbol in WebKit's Swift overlay that older engine builds lack, so linking it stops the app from starting on them. PWASim calls the Objective-C method, and `scripts/build-macos.sh` fails if a Swift-only WebKit symbol is linked.

The web view's frame is always the device's exact size in points. Zoom scales its container, so `innerWidth`/`innerHeight` stay exact at any zoom.

## Injected runtime (`shared/runtime/`)

`pwasim-runtime.js`:
- **`env(safe-area-inset-*)`.** WebKit only fills these on the iOS family; on macOS they're always 0. The runtime rewrites `env()` in every stylesheet (inline, `<style>`, same-origin and cross-origin `<link>`, the last fetched natively outside CORS) to `var(--pwasim-sai-*)`, and sets those per posture.
- Screen and orientation: `screen`, `screen.orientation`, `window.orientation`, `orientationchange`.
- `navigator.platform`/`maxTouchPoints`, `hover`/`pointer` media queries, touch events from the mouse.
- **Finger scrolling.** A mouse drag is a finger, so it scrolls instead of selecting text:
  - The pan starts after 10 pt of movement.
  - The nearest element that can scroll that way takes it; a scroller at its end hands the pan to its ancestors. `touch-action` and a cancelled `touchstart`/`touchmove` stop it.
  - The movement that made it a pan (the first 10 pt) doesn't scroll; content follows the finger from there. On iPadOS 27 a first 17.9 pt step moved nothing and later steps moved in full.
  - Once it starts, the page gets `pointercancel` and no more pointer or mouse events, and no click.
  - On release the scroll glides on, losing speed at `UIScrollView.DecelerationRate.normal` (0.998 per ms, which WKWebView's scroll view uses). Velocity is measured over the last 100 ms up to the release, so a finger that stopped first doesn't glide.
  - A press during a glide only stops it.
  - Held still for 0.5 s before moving, a press selects text or drags instead (`UILongPressGestureRecognizer` defaults: 0.5 s, 10 pt).
  - The constants were read from UIKit in a Mac Catalyst build; UIScrollView's own pan threshold isn't public, so the long-press 10 pt is used.
  - **Rubber band.** Past an end the content follows the finger less and less, and springs back on release; a glide that reaches an end overshoots and comes back. The model was measured on the iPadOS 27 Simulator (Safari, frames tracked in `simctl io recordVideo` recordings):
    - Stretch while dragging: `(1 − 1/(x·0.55/d + 1))·d`, where x is the finger's distance past the end and d is the scroller's size on that axis. This is the shape of UIKit's `_rubberBandOffsetForOffset:maxOffset:minOffset:range:outside:`; c = 0.55 and d = the 800 pt box fit 19 held positions within 1 pt each. (A Catalyst build's coefficient, 0.075, is the Mac one, so it isn't used.)
    - Release from a held stretch: `x₀·e^(−9.3·t)` (t in seconds). It starts fast, so a critically damped spring doesn't fit.
    - A glide reaching the end at speed v: `v·t·e^(−11·t)`, a critically damped spring (ζ = 1.00 fit). A 4400 pt/s glide peaked at 144 pt, 84 ms after the end.
    - Released while still moving outward, the two add up.
    - Who stretches: the scroller the pan picked. If nothing can move that way, the outermost scroller that may stretch: the page (vertically always, as WKWebView's `alwaysBounceVertical`; horizontally only when it scrolls) unless `html` or `body` hides its overflow, else the outermost inner scroller with room. On iPadOS 27 a pull down on an inner box at its top, with the page scrolled, scrolled the page; with the page's overflow hidden, the box itself bounced.
    - The page stretches as a whole, fixed elements included: a fixed box stayed exactly 298 pt below the page top during the pull. The host moves the whole web view (macOS: a layer transform on the screen host; Windows: the frame drawn shifted), and the gap shows the page background (body yellow, not the html blue, in the test page), the same colour PWASim already reads for the home indicator.
    - An inner scroller stretches by moving its children (`translate`), inside its own box.
    - `overscroll-behavior` (from the CSS spec, not measured): `none` gives no stretch; `contain` and `none` keep the pan in that scroller at its end.
    - A press during the spring-back stops it, like a glide; the stretch it held springs back on release.
  - `scripts/touch-selftest.swift` checks all of this in a real WKWebView with real mouse events, and CI runs it.

`pwasim-apis.js` (gated by the engine's iOS version):

| API | Behaviour |
|---|---|
| `documentElement.clientHeight` | The small viewport (`100svh`), as measured on iOS |
| Scrollbars | Zero width; iOS-style indicators float over the content, show while scrolling or when the pointer nears the edge, fade after 0.9 s, and can be dragged |
| Notification (16.4+) | `requestPermission()` prompts only during a user gesture (otherwise stays `default`, as iOS does); `new Notification()` and `registration.showNotification()` show a banner inside the device |
| Push (16.4+) | `PushManager`/`PushSubscription` with a real endpoint (below). `subscribe()` needs a valid P-256 `applicationServerKey`, `userVisibleOnly`, and a user gesture for the first prompt, with the same error texts as WebKit |
| `window.pushManager` (18.4+) | Declarative Web Push |
| Badging (16.4+) | `navigator.setAppBadge`/`clearAppBadge` put the badge on PWASim's Dock icon |
| Wake Lock | Present from 16.4; rejects in web apps before 18.4 |
| Geolocation | From Device › Location (presets or custom), behind an iOS-style prompt; `watchPosition` follows changes |
| `permissions.query` | `geolocation`, `notifications` and `push` answer from PWASim's permission store |
| Removed | Fullscreen API (iPhone has none), `screen.orientation.lock()` (rejects), `navigator.vibrate`, Background/Periodic Sync, `BeforeInstallPromptEvent` |
| Before 16.4 | No Notification, PushManager, Badging or Wake Lock |

If the runtime fails to start, it records the error in `window.__pwasimApisError`, which the test page shows.

## Push: what's real and what's emulated

Probe results on the system WebKit (22625.1.29.11.28):
- `pushManager.subscribe` needs a valid P-256 key.
- Even on macOS it enforces "Push notification prompting can only be done from a user gesture."
- `WKWebsiteDataStore _processPushMessage:completionHandler:` exists but returns false for a dictionary payload.
- `_WKWebPushMessage` has no public initializer.

So WebKit's own push path can't be driven from an app, and PWASim acts as the push service instead:

- **Endpoint:** each subscription gets `http://localhost:47811/push/<id>`, with a fresh P-256 key pair and a 16-byte auth secret, stored per origin.
- **Delivery:** a backend can POST a **real encrypted Web Push** to it. PWASim decrypts `Content-Encoding: aes128gcm` (RFC 8291 over RFC 8188) with CryptoKit: P-256 ECDH, HKDF with the auth secret and `"WebPush: info\0" ‖ ua_public ‖ as_public`, CEK and nonce by HKDF, AES-128-GCM, and the padding delimiter stripped. VAPID headers are accepted but not checked. Unencrypted bodies are accepted too, for curl tests.
- **Declarative Web Push** (`{"web_push": 8030, ...}`, iOS 18.4+) is handled fully: banner, `navigate` on click, `app_badge` on the Dock.
- **Classic pushes** can't fire a real service-worker `push` event, which is the limit. PWASim posts `{type: 'pwasim-push', data}` to the controlling service worker and dispatches a `pwasim-push` event on the page.
- **Push is refused** when the origin has no notification permission, or when the engine is older than 16.4.
- Device › Send Test Push… (⇧⌘P) delivers a payload you type.
