# Verification

**Date:** 2026-12-14.
**Setup:** PWASim 0.1.0 on macOS 27.0.1 (Apple silicon), System WebKit 22625.1.29.11.28. Reference: Xcode 27.1 iOS Simulator (iOS 27.0 / 27.1; iPadOS 27.0 for the iPad).

## Method

1. **Reference.** On a Simulator of each device, a measuring page was added to the Home Screen ("Open as Web App") and opened from its icon. In each posture it posted its values to a local server once the posture had settled. Numbers and sources: [devices.md](devices.md).
2. **PWASim.** Each device was launched with the test page:

   ```bash
   open build/PWASim.app --args -device <id> -selfTest YES -quitAfterSelfTest YES -selfTestShots docs/screenshots
   ```

   The test page was opened with `?report=` pointing at the same server. The self-test drives the real Rotate and Fold paths, the same code as ⌘←, ⌘→ and ⇧⌘F, through every posture the device allows, and saves a screenshot of each.
3. The two sets of reports were compared field by field.

The PWASim half is now automated: `scripts/selftest.py` runs the self-test on every device and checks each reported posture against `shared/devices.json` (orientation type and angle, insets, inner size, clientHeight, devicePixelRatio, standalone, scrollbar width). It exits non-zero on any mismatch, and CI runs it on every push (`.github/workflows/macos.yml`). Locally on 2026-12-14 it passed all 20 postures on the five devices.

## Result: every posture matches

✓ means PWASim reported the same value as the Simulator.

| Device | Screen | Posture | Insets (T, R, B, L) | inner W × H | clientHeight / svh | lvh | `window.orientation` | standalone | Shot |
|---|---|---|---|---|---|---|---|---|---|
| iPhone Duo | folded | portrait-primary/0 | 0, 84, 34, 0 ✓ | 466 × 678 ✓ | 657 ✓ | 678 ✓ | 0 ✓ | ✓ | [png](screenshots/iphone-duo-folded-portrait-primary-0.png) |
| iPhone Duo | folded | landscape-primary/90 | 0, 0, 34, 84 ✓ | 678 × 466 ✓ | 445 ✓ | 466 ✓ | 90 ✓ | ✓ | [png](screenshots/iphone-duo-folded-landscape-primary-90.png) |
| iPhone Duo | folded | landscape-secondary/270 | 0, 84, 34, 0 ✓ | 678 × 466 ✓ | 445 ✓ | 466 ✓ | −90 ✓ | ✓ | [png](screenshots/iphone-duo-folded-landscape-secondary-270.png) |
| iPhone Duo | unfolded | portrait-primary/0 | 82, 0, 34, 0 ✓ | 669 × 951 ✓ | 930 ✓ | 951 ✓ | 0 ✓ | ✓ | [png](screenshots/iphone-duo-unfolded-portrait-primary-0.png) |
| iPhone Duo | unfolded | portrait-secondary/180 | 82, 0, 34, 0 ✓ | 669 × 951 ✓ | 930 ✓ | 951 ✓ | 180 ✓ | ✓ | [png](screenshots/iphone-duo-unfolded-portrait-secondary-180.png) |
| iPhone Duo | unfolded | landscape-secondary/270 | 0, 84, 34, 0 ✓ | 951 × 669 ✓ | 648 ✓ | 669 ✓ | −90 ✓ | ✓ | [png](screenshots/iphone-duo-unfolded-landscape-secondary-270.png) |
| iPhone 18 Pro | | portrait-primary/0 | 62, 0, 34, 0 ✓ | 402 × 874 ✓ | 812 ✓ | 874 ✓ | 0 ✓ | ✓ | [png](screenshots/iphone-18-pro-portrait-primary-0.png) |
| iPhone 18 Pro | | landscape-primary/90 | 0, 62, 20, 62 ✓ | 874 × 402 ✓ | 402 ✓ | 402 ✓ | 90 ✓ | ✓ | [png](screenshots/iphone-18-pro-landscape-primary-90.png) |
| iPhone 18 Pro | | landscape-secondary/270 | 0, 62, 20, 62 ✓ | 874 × 402 ✓ | 402 ✓ | 402 ✓ | −90 ✓ | ✓ | [png](screenshots/iphone-18-pro-landscape-secondary-270.png) |
| iPhone 17e | | portrait-primary/0 | 47, 0, 34, 0 ✓ | 390 × 844 ✓ | 797 ✓ | 843.98 ✓ | 0 ✓ | ✓ | [png](screenshots/iphone-17e-portrait-primary-0.png) |
| iPhone 17e | | landscape-primary/90 | 0, 47, 20, 47 ✓ | 844 × 390 ✓ | 390 ✓ | 390 ✓ | 90 ✓ | ✓ | [png](screenshots/iphone-17e-landscape-primary-90.png) |
| iPhone 17e | | landscape-secondary/270 | 0, 47, 20, 47 ✓ | 844 × 390 ✓ | 390 ✓ | 390 ✓ | −90 ✓ | ✓ | [png](screenshots/iphone-17e-landscape-secondary-270.png) |
| iPhone SE (2nd gen) | | portrait-primary/0 | 20, 0, 0, 0 ✓ | 375 × 667 ✓ | 647 ✓ | 667 ✓ | 0 ✓ | ✓ | [png](screenshots/iphone-se-2-portrait-primary-0.png) |
| iPhone SE (2nd gen) | | landscape-primary/90 | 0, 0, 0, 0 ✓ | 667 × 375 ✓ | 375 ✓ | 375 ✓ | 90 ✓ | ✓ | [png](screenshots/iphone-se-2-landscape-primary-90.png) |
| iPhone SE (2nd gen) | | portrait-secondary/180 | 20, 0, 0, 0 ✓ | 375 × 667 ✓ | 647 ✓ | 667 ✓ | 180 ✓ | ✓ | [png](screenshots/iphone-se-2-portrait-secondary-180.png) |
| iPhone SE (2nd gen) | | landscape-secondary/270 | 0, 0, 0, 0 ✓ | 667 × 375 ✓ | 375 ✓ | 375 ✓ | −90 ✓ | ✓ | [png](screenshots/iphone-se-2-landscape-secondary-270.png) |
| iPad Air 11-inch (M4) | | portrait-primary/90 | 32, 0, 20, 0 ✓ | 820 × 1180 ✓ | 1148 ✓ | 1180 ✓ | 0 ✓ | ✓ | [png](screenshots/ipad-air-11-m4-portrait-primary-0.png) |
| iPad Air 11-inch (M4) | | landscape-primary/0 | 32, 0, 20, 0 ✓ | 1180 × 820 ✓ | 788 ✓ | 820 ✓ | 90 ✓ | ✓ | [png](screenshots/ipad-air-11-m4-landscape-primary-90.png) |
| iPad Air 11-inch (M4) | | portrait-secondary/270 | 32, 0, 20, 0 ✓ | 820 × 1180 ✓ | 1148 ✓ | 1180 ✓ | 180 ✓ | ✓ | [png](screenshots/ipad-air-11-m4-portrait-secondary-180.png) |
| iPad Air 11-inch (M4) | | landscape-secondary/180 | 32, 0, 20, 0 ✓ | 1180 × 820 ✓ | 788 ✓ | 820 ✓ | −90 ✓ | ✓ | [png](screenshots/ipad-air-11-m4-landscape-secondary-270.png) |

Also true in every posture:
- `display-mode: standalone` matches and `navigator.standalone === true`;
- `devicePixelRatio` is the device scale (3, or 2 on the SE and the iPad);
- on the iPad, the UA, `navigator.platform` (`MacIntel`) and `maxTouchPoints` (5) match the Simulator's;
- `screen` reports the device's portrait size;
- scrollbar width is 0;
- each rotation or fold fired `resize`, `orientationchange` and `screen.orientation` `change`.

The Duo unfolded has no landscape-primary, because its web angle is the physical angle + 270 and the device never turns upside down. The Face ID iPhones and the Duo never reach portrait-secondary; the SE does. All of this is as the Simulator behaves.

## Other checks

| Check | Result |
|---|---|
| Rounded screen clips the page | ✓ The web view is masked to the continuous-corner screen outline; checked in window captures (corners were poking out before the mask). |
| Rounded corners with an opaque status bar | ✓ An opaque bar (`default`/`black`, or a page with no status-bar meta) draws a strip along one edge of the screen; it was not clipped, so the two corners on that edge showed square. It is now masked to the screen outline. Checked in window captures of the Duo folded at 0°, 90° and 270° and unfolded. The Duo's outer screen has different corners top and bottom in landscape (59 and 8 pt), and the web view's clip had them upside down; fixed too. |
| Scroll indicator side | ✓ On the right for both LTR and `dir="rtl"` pages, as on iPadOS 27 in the Simulator (frame captures of a Safari tab while scrolling; the indicator's pixels were on the right edge both times). |
| Finger scrolling | ✓ `scripts/touch-selftest.swift`, in WKWebView with real `NSEvent` drags on 2026-12-14: a 300 pt flick glided on to 805; a drag held still before release didn't glide; an inner scroller took its own pan; `touch-action: none` blocked it; a tap clicked once; long press + drag selected text; a press during a glide stopped it without a click. |
| Rubber band | ✓ Measured on the PWASim-iPadAir11 Simulator (iPadOS 27, Safari) on 2026-12-15, frames tracked in screen recordings: stretch `(1 − 1/(x·0.55/d + 1))·d` with d = 800 (the box) fit 19 held positions within 1 pt; release from a hold `x₀·e^(−9.3t)` (35 frames); glide into the end `v·t·e^(−11t)`, ζ = 1.00 (48 frames). A fixed element moved with the page; the gap showed the body background; a pull on an inner box at its top scrolled the page. Safari's tab adds pull-to-refresh to the page itself, so the curve came from an `overflow: auto` box. `scripts/touch-selftest.swift` on 2026-12-15: page pull held 125.2 pt against the curve's 125.3 and came back to 0; with the page's overflow hidden, the inner box held 51.8 against 51.8 and came back; a flick into the top peaked at 60.8 pt and settled at 0; `overscroll-behavior: none` sent no stretch. The macOS host shift direction was checked off-screen (+40 pt: page down, background in the gap). |
| Scroll indicator drag | ✓ `?dragtest=1`: a 100 pt drag on the indicator scrolled the page from 1 to 181 of 580, which is the indicator-to-content ratio. |
| Web Push, real encryption | ✓ An RFC 8291 aes128gcm push encrypted with CryptoKit by a separate sender (the sender and PWASim's decryptor were both written here from the RFC, not checked against the RFC's test vector) was accepted (201) and shown as a banner inside the device. A tampered tag got 400 (`authenticationFailure`); an unknown subscription got 404. |
| AI agent tools (MCP) | ✓ `scripts/mcp-selftest.py` on 2026-12-16: every tool, both protocol styles, over stdio against the real app. macOS: also on the r2405 and r1860 engines (`--engines`). Windows: in CI. Codex CLI 0.163.0, given only the tools, found a planted bug (a misspelled function behind a button) and named it. Claude Code 2.1.273 connected and listed all 18 tools; no task was run in it, because its command line wasn't signed in on the test Mac. |
| Agent setup guide | ✓ Pictures of every page in light and dark on macOS, and on Windows in CI (`-agentGuideShot`). The Claude Code, Codex, Claude Desktop and VS Code steps come from their docs or `--help`, Cursor's from its installed app (3.25.6). Only Codex and Claude Code were tried. |
| Declarative Web Push badge on the Dock | Set through `NSApp.dockTile.badgeLabel`; not visually checked. |
| API gating by iOS version | ✓ Checked on the system engine (iOS 27): Notification, PushManager, setAppBadge, `window.pushManager`, wakeLock present; vibrate and Fullscreen absent. Older engines aren't checked (see below). |
| Downloaded engines through `DYLD_FRAMEWORK_PATH` | ✓ r2405 (WebKit 627.1.10+) and r1860 (616.1.17+) loaded instead of the system WebKit and rendered a page. r1860 lacks View Transitions and anchor positioning, as iOS 16.4 does. Details in [engines.md](engines.md). The posture table above was run on the system WebKit only. |
| iPad status bar and grabber | ✓ Compared with the Simulator screenshot: time, date and app name at the same positions and size; Wi-Fi and battery trailing; resize arc in the bottom-right corner. |
