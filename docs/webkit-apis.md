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

The web view's frame is always the device's exact size in points. Zoom scales its container, so `innerWidth`/`innerHeight` stay exact at any zoom.

## Injected runtime (`shared/runtime/`)

`pwasim-runtime.js`:
- **`env(safe-area-inset-*)`.** WebKit only fills these on the iOS family; on macOS they're always 0. The runtime rewrites `env()` in every stylesheet (inline, `<style>`, same-origin and cross-origin `<link>`, the last fetched natively outside CORS) to `var(--pwasim-sai-*)`, and sets those per posture.
- Screen and orientation: `screen`, `screen.orientation`, `window.orientation`, `orientationchange`.
- `navigator.platform`/`maxTouchPoints`, `hover`/`pointer` media queries, touch events from the mouse.
- **Finger scrolling.** A mouse drag is a finger, so it scrolls instead of selecting text:
  - The pan starts after 10 pt of movement.
  - The nearest element that can scroll that way takes it; `touch-action` and a cancelled `touchstart`/`touchmove` stop it.
  - Once it starts, the page gets `pointercancel` and no more pointer or mouse events, and no click.
  - On release the scroll glides on, losing speed at `UIScrollView.DecelerationRate.normal` (0.998 per ms, which WKWebView's scroll view uses). Velocity is measured over the last 100 ms up to the release, so a finger that stopped first doesn't glide.
  - A press during a glide only stops it.
  - Held still for 0.5 s before moving, a press selects text or drags instead (`UILongPressGestureRecognizer` defaults: 0.5 s, 10 pt).
  - The constants were read from UIKit in a Mac Catalyst build; UIScrollView's own pan threshold isn't public, so the long-press 10 pt is used.
  - There is no rubber band at the ends.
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
