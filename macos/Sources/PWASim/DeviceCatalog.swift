import AppKit

// MARK: - JSON model (pwasim/shared/devices.json)

struct Catalog: Decodable {
    let schema: Int
    let devices: [Device]
}

struct Device: Decodable {
    let id: String
    let name: String
    let model: String
    let os: String
    let scale: Double
    let ppi: Double
    let userAgent: String
    let platform: String
    let maxTouchPoints: Int
    let screenReport: [Double]
    let frameColor: String
    let fold: Fold?
    let physicalAngles: [Int]?
    let screens: [String: Screen]

    /// Physical positions the device can be held in (Face ID iPhones and the Duo never go upside down).
    var allowedPhysical: [Int] { physicalAngles ?? [0, 90, 180, 270] }

    struct Fold: Decodable {
        let folded: String
        let unfolded: String
        let unfoldedAngleOffset: Int
    }

    var isFoldable: Bool { fold != nil }
    var defaultScreenKey: String { fold?.folded ?? screens.keys.sorted().first! }

    func screenKey(folded: Bool) -> String {
        guard let fold else { return defaultScreenKey }
        return folded ? fold.folded : fold.unfolded
    }

    /// Web-facing angle for a physical rotation `r` (0/90/180/270, counter-clockwise turns).
    func webAngle(physical r: Int, folded: Bool) -> Int {
        guard let fold, !folded else { return r }
        return (r + fold.unfoldedAngleOffset) % 360
    }

    func physical(webAngle a: Int, folded: Bool) -> Int {
        guard let fold, !folded else { return a }
        return ((a - fold.unfoldedAngleOffset) % 360 + 360) % 360
    }
}

struct Screen: Decodable {
    let label: String
    let size: [Double]
    let corners: [Double]          // UL, UR, LR, LL (portrait-primary)
    let bezel: [Double]            // top, right, bottom, left
    let hinge: String?
    let crease: String?
    let cutout: Cutout?
    let homeIndicator: Home?       // nil on Home-button iPhones
    let homeButton: HomeButton?
    let bodyCorners: [Double]?     // UL, UR, LR, LL; default: concentric with the screen
    let smallViewportInset: Double?
    let buttons: [Button]?
    let cornerGrabber: Bool?       // iPadOS 26+: the window-resize arc in the bottom-right corner
    let orientations: [String: Orientation]

    struct Cutout: Decodable { let shape: String; let rect: [Double]; let radius: Double?; let flare: Double? }
    struct Home: Decodable { let width: Double; let height: Double; let bottom: Double }
    /// A round Home button on the bottom bezel: `center` is its centre's distance from the body's bottom edge.
    struct HomeButton: Decodable { let diameter: Double; let center: Double }
    struct Button: Decodable { let edge: String; let from: Double; let length: Double }
    struct Orientation: Decodable {
        let type: String
        /// `screen.orientation.angle` when it isn't the physical turn (iPad: portrait-primary reports 90).
        let angle: Int?
        let insets: [Double]
        let statusBar: StatusBar?
        let homeWidth: Double?
        let smallViewportInset: Double?
    }
    struct StatusBar: Decodable {
        let edge: String           // top | right | left
        let size: Double
        let layout: String         // ears | trailing | vertical | classic | ipad
        let center: Double         // distance from the screen edge to the items' centre line
        let start: Double          // where the items start along the strip
    }

    var supportedAngles: [Int] { orientations.keys.compactMap(Int.init).sorted() }
}

enum CatalogLoader {
    static func load() -> Catalog {
        guard let url = Resources.url("devices", "json"),
              let data = try? Data(contentsOf: url) else {
            fatalError("devices.json not found (looked in the app bundle and pwasim/shared)")
        }
        do { return try JSONDecoder().decode(Catalog.self, from: data) }
        catch { fatalError("devices.json is invalid: \(error)") }
    }
}

// MARK: - Resolved geometry for one device state, in presented (window-upright) points

struct EdgeInsets: Equatable {
    var top = 0.0, right = 0.0, bottom = 0.0, left = 0.0
    init(_ a: [Double]) { top = a[0]; right = a[1]; bottom = a[2]; left = a[3] }
    init() {}
}

struct Corners: Equatable { var ul, ur, lr, ll: Double }

struct Layout {
    let device: Device
    let screenKey: String
    let screen: Screen
    let angle: Int                 // web-facing angle (geometry and window.orientation)
    let reportedAngle: Int         // screen.orientation.angle
    let orientationType: String
    let bodySize: CGSize
    let screenRect: CGRect         // in body coordinates
    let screenCorners: Corners
    let bodyCorners: Corners
    let cutout: (shape: String, rect: CGRect)?   // screen coordinates
    let cutoutSpec: Screen.Cutout?
    let portraitToScreen: CGAffineTransform      // portrait-primary screen space -> presented screen space
    let smallViewportInset: Double
    let insets: EdgeInsets
    let statusBar: Screen.StatusBar?
    let homeRect: CGRect?          // screen coordinates
    let homeButtonRect: CGRect?    // body coordinates
    let buttons: [(edge: String, from: Double, length: Double)]  // presented edges, body coordinates along edge
    let hingeEdge: String?
    let crease: String?            // "horizontal" | "vertical" in presented coordinates

    var screenSize: CGSize { screenRect.size }

    init(device: Device, screenKey: String, angle requested: Int) {
        self.device = device
        self.screenKey = screenKey
        let screen = device.screens[screenKey]!
        self.screen = screen
        let angle = screen.orientations["\(requested)"] != nil ? requested : (screen.supportedAngles.first ?? 0)
        self.angle = angle
        let o = screen.orientations["\(angle)"]!
        orientationType = o.type
        reportedAngle = o.angle ?? angle
        insets = EdgeInsets(o.insets)
        statusBar = o.statusBar
        smallViewportInset = o.smallViewportInset ?? screen.smallViewportInset ?? 0
        cutoutSpec = screen.cutout

        let W = screen.size[0], H = screen.size[1]
        let quarter = angle / 90
        let swap = quarter % 2 == 1
        let sw = swap ? H : W, sh = swap ? W : H

        // Rotate a portrait-space rect by `angle` (counter-clockwise turns of the device).
        func rot(_ r: CGRect) -> CGRect {
            func p(_ x: Double, _ y: Double) -> CGPoint {
                switch angle {
                case 90: return CGPoint(x: y, y: W - x)
                case 180: return CGPoint(x: W - x, y: H - y)
                case 270: return CGPoint(x: H - y, y: x)
                default: return CGPoint(x: x, y: y)
                }
            }
            let a = p(r.minX, r.minY), b = p(r.maxX, r.maxY)
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        }
        // [UL, UR, LR, LL] and [top, right, bottom, left] both rotate by one step per quarter turn.
        func rotCorners(_ c: [Double]) -> [Double] { (0..<4).map { c[($0 + quarter) % 4] } }
        func rotSides(_ s: [Double]) -> [Double] { (0..<4).map { s[($0 + quarter) % 4] } }
        let sides = ["top", "right", "bottom", "left"]
        func rotEdge(_ e: String) -> String {
            guard let i = sides.firstIndex(of: e) else { return e }
            return sides[(i - quarter + 4 * 4) % 4]
        }

        switch angle {
        case 90: portraitToScreen = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: W)
        case 180: portraitToScreen = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: W, ty: H)
        case 270: portraitToScreen = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: H, ty: 0)
        default: portraitToScreen = .identity
        }

        let bz = rotSides(screen.bezel)
        bodySize = CGSize(width: sw + bz[1] + bz[3], height: sh + bz[0] + bz[2])
        screenRect = CGRect(x: bz[3], y: bz[0], width: sw, height: sh)
        let sc = rotCorners(screen.corners)
        screenCorners = Corners(ul: sc[0], ur: sc[1], lr: sc[2], ll: sc[3])
        // Concentric outer corners: radius grows by the thicker adjacent bezel.
        if let bc = screen.bodyCorners {
            let r = rotCorners(bc)
            bodyCorners = Corners(ul: r[0], ur: r[1], lr: r[2], ll: r[3])
        } else {
            bodyCorners = Corners(ul: sc[0] + max(bz[0], bz[3]), ur: sc[1] + max(bz[0], bz[1]),
                                  lr: sc[2] + max(bz[2], bz[1]), ll: sc[3] + max(bz[2], bz[3]))
        }
        if let hb = screen.homeButton {
            // Portrait body space, then turned with the device like everything else.
            let BW = W + screen.bezel[1] + screen.bezel[3], BH = H + screen.bezel[0] + screen.bezel[2]
            let c = CGPoint(x: screen.bezel[3] + W / 2, y: BH - hb.center)
            let p: CGPoint
            switch angle {
            case 90: p = CGPoint(x: c.y, y: BW - c.x)
            case 180: p = CGPoint(x: BW - c.x, y: BH - c.y)
            case 270: p = CGPoint(x: BH - c.y, y: c.x)
            default: p = c
            }
            homeButtonRect = CGRect(x: p.x - hb.diameter / 2, y: p.y - hb.diameter / 2, width: hb.diameter, height: hb.diameter)
        } else { homeButtonRect = nil }

        if let c = screen.cutout {
            cutout = (c.shape, rot(CGRect(x: c.rect[0], y: c.rect[1], width: c.rect[2], height: c.rect[3])))
        } else { cutout = nil }

        if let hi = screen.homeIndicator {
            let hw = o.homeWidth ?? hi.width
            homeRect = CGRect(x: (sw - hw) / 2, y: sh - hi.bottom - hi.height, width: hw, height: hi.height)
        } else { homeRect = nil }

        buttons = (screen.buttons ?? []).map { b in
            // `from` runs along the edge in portrait (left→right on top/bottom, top→bottom on sides).
            let e = rotEdge(b.edge)
            let len = (b.edge == "top" || b.edge == "bottom") ? W : H
            let reversed: Bool = {
                // Direction of travel flips for some edge/turn pairs.
                let i = sides.firstIndex(of: b.edge)!
                let steps = quarter
                // Walking clockwise around the screen keeps direction for top/right, reverses for bottom/left.
                let dirCW = (i == 0 || i == 1)
                let newI = (i - steps + 4) % 4
                let newDirCW = (newI == 0 || newI == 1)
                return dirCW != newDirCW
            }()
            let from = reversed ? len - b.from - b.length : b.from
            return (e, from, b.length)
        }
        hingeEdge = screen.hinge.map(rotEdge)
        if let c = screen.crease { crease = (c == "horizontal") == !swap ? "horizontal" : "vertical" } else { crease = nil }
    }
}

// MARK: - Resources (app bundle first, then the source tree for `swift run`)

enum Resources {
    static func url(_ name: String, _ ext: String, subdir: String? = nil) -> URL? {
        if let u = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: subdir) { return u }
        if subdir == nil, let u = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "testpage") { return u }
        // Source tree: pwasim/macos/Sources/PWASim/<this file> -> pwasim/
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for dir in ["shared", "shared/runtime", "testpage"] {
            var u = root.appendingPathComponent(dir)
            if let subdir { u.appendPathComponent(subdir) }
            u.appendPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }
}

extension NSColor {
    convenience init?(css: String?) {
        guard var s = css?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty else { return nil }
        if s.hasPrefix("#") {
            s.removeFirst()
            if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
            guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
            let has = s.count == 8
            let r = Double((v >> (has ? 24 : 16)) & 0xff) / 255, g = Double((v >> (has ? 16 : 8)) & 0xff) / 255
            let b = Double((v >> (has ? 8 : 0)) & 0xff) / 255, a = has ? Double(v & 0xff) / 255 : 1
            self.init(srgbRed: r, green: g, blue: b, alpha: a)
            return
        }
        if s.hasPrefix("rgb") {
            let nums = s.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted)
                .compactMap(Double.init)
            guard nums.count >= 3 else { return nil }
            self.init(srgbRed: nums[0] / 255, green: nums[1] / 255, blue: nums[2] / 255, alpha: nums.count > 3 ? nums[3] : 1)
            return
        }
        let named: [String: (Double, Double, Double)] = ["white": (1, 1, 1), "black": (0, 0, 0)]
        if let n = named[s] { self.init(srgbRed: n.0, green: n.1, blue: n.2, alpha: 1); return }
        return nil
    }

    var luminance: Double {
        guard let c = usingColorSpace(.sRGB) else { return 1 }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }
}
