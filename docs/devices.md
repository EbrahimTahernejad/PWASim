# Devices

Every number in [`shared/devices.json`](../shared/devices.json) comes from one of these sources. Nothing is from memory.

| Code | Source |
|---|---|
| **P** | The Simulator device type's `profile.plist` and `capabilities.plist` (`/Library/Developer/CoreSimulator/Profiles/DeviceTypes/<name>.simdevicetype`): model id, pixel size, scale, ppi, corner radius, Home-button type, chrome id. Xcode 27.1. |
| **C** | The DeviceKit chrome named by the profile (`/Library/Developer/DeviceKit/Chrome/<chrome>.devicechrome/Contents/Resources/chrome.json` and its PDFs): bezel sizes, outer corner radius, button positions and lengths. |
| **M** | Measured in the iOS Simulator (iOS 27.0 / 27.1) with a page **added to the Home Screen with "Open as Web App"** and opened from its icon. The page reported every value to a local server on each `resize`/`orientationchange`: `env(safe-area-inset-*)` read from real CSS lengths, `innerWidth/innerHeight`, `clientHeight`, `100svh/lvh/dvh/vh`, `devicePixelRatio`, `screen`, `screen.orientation`, `window.orientation`, `display-mode`, `navigator.standalone`, the UA. Values were read once the posture had settled. |
| **S** | Measured on Simulator screenshots (device pixels ÷ scale): status bar item positions, home indicator, cut-out. |
| **K** | The Simulator's screen mask PDF (the cut-out outline). |

The simulators were PWASim's own throwaway devices. The shared "iPhone Duo" simulator was only read from, never changed.

## iPhone Duo (`iphone-duo`): iPhone19,4, iOS 27.1, @3x, 460 ppi (P)

Chrome: `phone15` (C). The hinge is on the left edge of the folded screen. The device never turns upside down (M: rotating through 180° skips it), so the allowed physical positions are 0, 90 and 270.

| Screen | Size (pt) | Corners UL/UR/LR/LL | Cut-out | Home indicator |
|---|---|---|---|---|
| Folded (outer) | 466 × 678 (P, M) | 8 / 59 / 59 / 8 (P, C) | camera circle 36.5 pt at (400.1, 29.4) (S) | 174 × 5, 8 from bottom (S) |
| Unfolded (inner) | 669 × 951 (M) | 55 (C) | none; horizontal crease | 239 × 5 portrait, 245 landscape (S) |

Standalone postures (M). Insets are top, right, bottom, left.

| Screen | Web angle | `screen.orientation` | Insets | innerW × innerH | clientHeight = svh | Status bar |
|---|---|---|---|---|---|---|
| Folded | 0 | portrait-primary | 0, 84, 34, 0 | 466 × 678 | 657 | vertical strip on the right, 84 wide |
| Folded | 90 | landscape-primary | 0, 0, 34, 84 | 678 × 466 | 445 | hidden |
| Folded | 270 | landscape-secondary | 0, 84, 34, 0 | 678 × 466 | 445 | hidden |
| Unfolded | 0 | portrait-primary | 82, 0, 34, 0 | 669 × 951 | 930 | top strip, items trailing |
| Unfolded | 180 | portrait-secondary | 82, 0, 34, 0 | 669 × 951 | 930 | top strip, items trailing |
| Unfolded | 270 | landscape-secondary | 0, 84, 34, 0 | 951 × 669 | 648 | vertical strip |

`screen.width × height` stays 466 × 678 in every posture, folded or not (M). Unfolded, the web angle is the physical angle + 270° (M: the inner panel's natural portrait is the outer panel's landscape). The small viewport is 21 pt shorter than the large one in every posture (M).

## iPhone 18 Pro (`iphone-18-pro`): iPhone19,2, iOS 27.0, @3x, 460 ppi (P)

Chrome: `phone11`; composite 436 × 908, so the bezel is 17 (C). Buttons (C): action at y 160 (34 long), volume up at 221 (64), volume down at 300 (64) on the left; side button at 262 (101) on the right.

- Screen 402 × 874, corner radius 62 (P, M).
- Dynamic Island 94.2 × 36.8 pt at (153.9, 13.9) (S, from the 721-px-wide panel capture).
- Home indicator 143.3 × 5, gap 7.8 (S); about 225 wide in landscape.
- Status bar: time x 63–100.4 pt, centre y 32.3; right icons x 305.5–362.4 (S).
- No upside-down (M): physical positions 0, 90, 270.

| Web angle | Orientation | Insets | innerW × innerH | clientHeight = svh | lvh |
|---|---|---|---|---|---|
| 0 | portrait-primary | 62, 0, 34, 0 | 402 × 874 | 812 | 874 |
| 90 | landscape-primary | 0, 62, 20, 62 | 874 × 402 | 402 | 402 |
| 270 | landscape-secondary | 0, 62, 20, 62 | 874 × 402 | 402 | 402 |

## iPhone 17e (`iphone-17e`): iPhone18,5, iOS 27.0, @3x (P)

Chrome: `phone13`; bezel 19, from the corner piece (C). Buttons (C): 32, 72, 72 on the left; 117 on the right; same offsets as `phone11`.

- Screen 390 × 844, corner radius 47.33 (P).
- Notch from the mask (K): x 318.36–851.64 px and 101.02 px deep on a 1170 × 2532 px panel, i.e. 106.12–283.88 pt wide and 33.67 pt deep. Bottom corner radius 21; shoulder flare 8 (S).
- Home indicator about 139 wide, gap about 8.6 (S).
- Status bar: time x 45.7–81.8 pt, centre y about 26 (S).
- No upside-down (M).

| Web angle | Orientation | Insets | innerW × innerH | clientHeight = svh | lvh |
|---|---|---|---|---|---|
| 0 | portrait-primary | 47, 0, 34, 0 | 390 × 844 | 797 | 843.98 |
| 90 | landscape-primary | 0, 47, 20, 47 | 844 × 390 | 390 | 390 |
| 270 | landscape-secondary | 0, 47, 20, 47 | 844 × 390 | 390 | 390 |

## iPhone SE (2nd generation) (`iphone-se-2`): iPhone12,8, iOS 27.0, @2x, 326 ppi (P)

From the profile: `DeviceCornerRadius` 0 (a square screen), `HomeButtonType` 1, panel 750 × 1334 px, chrome `phone` (P).

From the chrome (C):
- sides 28 wide including 9 of button padding, so the side bezel is 19;
- top and bottom pieces 111 tall;
- outer corner radius 61, so the body is 413 × 889 pt;
- Home button 67 pt across, anchored 90 pt above the bottom edge (centre 56.5 pt up);
- mute switch at y 114 (36 long), volume at 188 and 269 (68 each) on the left; power at 188 (68) on the right.

Status bar (S): 20 pt tall, centre y 10. Carrier/signal and Wi-Fi start 7 pt from the left, the time is centred and reads "4:56 PM" (with AM/PM, unlike the Face ID models), and the battery ends 6 pt from the right. It's hidden in landscape.

**It does turn upside down** (M): all four positions.

| Web angle | Orientation | Insets | innerW × innerH | clientHeight = svh | lvh |
|---|---|---|---|---|---|
| 0 | portrait-primary | 20, 0, 0, 0 | 375 × 667 | 647 | 667 |
| 90 | landscape-primary | 0, 0, 0, 0 | 667 × 375 | 375 | 375 |
| 180 | portrait-secondary | 20, 0, 0, 0 | 375 × 667 | 647 | 667 |
| 270 | landscape-secondary | 0, 0, 0, 0 | 667 × 375 | 375 | 375 |

## Shared values (M)

- User agent on iOS 27 (every device): `Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1`. The OS token is frozen at 18_7; only `Version/` follows the release (27.1 on the Duo).
- `navigator.platform` `iPhone`, `maxTouchPoints` 5, `hover: none`, `pointer: coarse`.
- `window.orientation` is −90 for landscape-secondary.

## Not yet included

- **iPad Air 11-inch (M4)** (iPad16,9; 1640 × 2360 px @2x, 264 ppi, corner 18; chrome `tablet4`, with volume at right y 120/182 (52 long) and power on top at x −84 (89 long), from P and C). The postures aren't measured because Simulator access for that device wasn't granted, so it isn't in the catalogue.
