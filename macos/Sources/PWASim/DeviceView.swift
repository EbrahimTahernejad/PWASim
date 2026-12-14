import AppKit
import QuartzCore
import WebKit

/// How the status bar and home indicator look, resolved from the page and user overrides.
struct ChromeStyle: Equatable {
    enum Bar: String { case translucent, opaqueLight, opaqueDark }
    var bar: Bar = .translucent
    var barBackground: NSColor = .clear
    var lightContent = true            // white status bar text
    var homeLight = true               // white home indicator
    var showSafeAreas = false
    var cleanStatusBar = false         // 9:41, full bars, full battery
    var appName = ""                   // shown in the iPad status bar
}

/// One device, laid out in device points. Its bounds are always the device size
/// in points; its frame is that size times the zoom, so AppKit scales everything
/// inside (including the web view) without the page ever re-laying out.
final class DeviceView: NSView {
    let body = BodyView()
    let screenHost = ScreenHostView()
    let overlay = OverlayView()
    private(set) var layout: Layout?
    private(set) var webViewRect: CGRect = .zero
    private(set) var style = ChromeStyle()
    private(set) var zoom: CGFloat = 1

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        addSubview(body)
        addSubview(screenHost)
        addSubview(overlay)
    }
    required init?(coder: NSCoder) { fatalError() }

    func attach(_ webView: WKWebView) {
        webView.removeFromSuperview()
        screenHost.addSubview(webView)
        if let layout { place(webView, layout) }
    }

    func apply(_ layout: Layout, style: ChromeStyle) {
        self.layout = layout
        self.style = style
        let size = layout.bodySize
        bounds = CGRect(origin: .zero, size: size)
        body.frame = bounds
        overlay.frame = bounds
        screenHost.frame = layout.screenRect
        screenHost.bounds = CGRect(origin: .zero, size: layout.screenRect.size)
        screenHost.setOutline(size: layout.screenRect.size, corners: layout.screenCorners)
        if let wv = screenHost.subviews.first as? WKWebView { place(wv, layout) }
        body.render(layout)
        overlay.render(layout, style: style, webViewRect: webViewRect)
        updateScales()
    }

    func update(style: ChromeStyle) {
        guard let layout, style != self.style else { return }
        self.style = style
        if let wv = screenHost.subviews.first as? WKWebView { place(wv, layout) }
        overlay.render(layout, style: style, webViewRect: webViewRect)
        updateScales()
    }

    /// The web view covers the whole screen, except under an opaque status bar
    /// ("default" or "black" status bar style), where content starts below it.
    private func place(_ wv: WKWebView, _ layout: Layout) {
        var r = CGRect(origin: .zero, size: layout.screenSize)
        if style.bar != .translucent, let sb = layout.statusBar {
            switch sb.edge {
            case "top": r.origin.y += sb.size; r.size.height -= sb.size
            case "right": r.size.width -= sb.size
            case "left": r.origin.x += sb.size; r.size.width -= sb.size
            default: break
            }
        }
        webViewRect = r
        if wv.frame != r { wv.frame = r }
    }

    /// Size in window points for a zoom; sets the frame so AppKit scales the content.
    func setZoom(_ z: CGFloat, origin: CGPoint) {
        zoom = z
        guard let layout else { return }
        let s = layout.bodySize
        frame = CGRect(x: origin.x, y: origin.y, width: s.width * z, height: s.height * z)
        bounds = CGRect(origin: .zero, size: s)
        updateScales()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScales()
    }

    /// Vector layers rasterise at contentsScale; match the on-screen pixel density so
    /// they stay sharp at every zoom.
    private func updateScales() {
        let s = (window?.backingScaleFactor ?? 2) * max(zoom, 0.1)
        body.setContentsScale(s)
        overlay.setContentsScale(s)
    }
}

/// Hosts the web view at screen size; no drawing of its own.
/// Hosts the web view and clips it to the panel's real outline (continuous rounded corners),
/// as the display itself does: nothing of the page draws outside the screen shape.
final class ScreenHostView: NSView {
    private let clip = CAShapeLayer()
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        clip.fillColor = NSColor.black.cgColor
        layer?.mask = clip
    }
    required init?(coder: NSCoder) { fatalError() }

    private var outline: (size: CGSize, corners: Corners)?

    func setOutline(size: CGSize, corners: Corners) {
        outline = (size, corners)
        updateClip()
    }

    /// The path is built in view space (y down) and mapped into the layer's space with AppKit's own
    /// view→layer conversion. Whether that space is flipped can come from this layer or from an
    /// ancestor, and AppKit may change it after the view joins a window, so it is asked every time.
    /// (Guessing from this layer's isGeometryFlipped alone turned the Duo's outer screen, whose
    /// corners differ top to bottom in landscape, upside down.)
    private func updateClip() {
        guard let (size, corners) = outline else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        clip.frame = CGRect(origin: .zero, size: size)
        let top = convertToLayer(CGPoint(x: 0, y: 0)), bottom = convertToLayer(CGPoint(x: 0, y: size.height))
        var map = bottom.y >= top.y ? CGAffineTransform.identity
                                    : CGAffineTransform(translationX: 0, y: size.height).scaledBy(x: 1, y: -1)
        clip.path = ContinuousCorner.path(CGRect(origin: .zero, size: size), corners).copy(using: &map)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        if let m = layer?.mask { m.frame = layer?.bounds ?? .zero }
        updateClip()
    }

    /// Rubber band: the whole page (fixed elements included, as on iOS) moves by `offset` points,
    /// view space, y down; the gap shows `background`, the page's background colour.
    /// A sublayer transform leaves the web view's frame alone, so mouse positions stay put.
    func setOverscroll(_ offset: CGPoint, background: NSColor) {
        guard let layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let flip: CGFloat = convertToLayer(CGPoint(x: 0, y: 1)).y >= convertToLayer(.zero).y ? 1 : -1
        layer.sublayerTransform = offset == .zero ? CATransform3DIdentity
            : CATransform3DMakeTranslation(offset.x, offset.y * flip, 0)
        layer.backgroundColor = offset == .zero ? NSColor.black.cgColor : background.cgColor
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateClip()
    }
}

/// Layer-hosting base: owns its layer tree, never takes the mouse.
class HostedLayerView: NSView {
    let root = CALayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        root.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "sublayers": NSNull()]
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { true }

    func setContentsScale(_ s: CGFloat) {
        func walk(_ l: CALayer) { l.contentsScale = s; l.rasterizationScale = s; l.sublayers?.forEach(walk); l.mask.map(walk) }
        walk(root)
        root.setNeedsDisplay()
    }

    static func noAnim<T: CALayer>(_ l: T) -> T {
        l.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "contents": NSNull(),
                     "opacity": NSNull(), "hidden": NSNull(), "fillColor": NSNull(), "backgroundColor": NSNull(),
                     "string": NSNull(), "foregroundColor": NSNull(), "transform": NSNull()]
        return l
    }
}

// MARK: - Body (the frame around the glass)

final class BodyView: HostedLayerView {
    func render(_ layout: Layout) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.sublayers = nil
        let rect = CGRect(origin: .zero, size: layout.bodySize)
        let frameColor = NSColor(css: layout.device.frameColor) ?? .darkGray

        // Side buttons sit just outside the body.
        for b in layout.buttons {
            let t = 3.0, inset = 1.0
            let r: CGRect
            switch b.edge {
            case "top": r = CGRect(x: layout.screenRect.minX + b.from, y: -t + inset, width: b.length, height: t)
            case "bottom": r = CGRect(x: layout.screenRect.minX + b.from, y: rect.maxY - inset, width: b.length, height: t)
            case "left": r = CGRect(x: -t + inset, y: layout.screenRect.minY + b.from, width: t, height: b.length)
            default: r = CGRect(x: rect.maxX - inset, y: layout.screenRect.minY + b.from, width: t, height: b.length)
            }
            let l = Self.noAnim(CALayer())
            l.frame = r
            l.cornerRadius = 1.2
            l.backgroundColor = frameColor.blended(withFraction: 0.15, of: .black)?.cgColor
            l.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            l.borderWidth = 0.5
            root.addSublayer(l)
        }

        let outline = ContinuousCorner.path(rect, layout.bodyCorners)
        // Soft shadow under the device, like a phone lying on the desk.
        let shadow = Self.noAnim(CAShapeLayer())
        shadow.path = outline
        shadow.fillColor = NSColor.black.cgColor
        shadow.shadowColor = NSColor.black.cgColor
        shadow.shadowOpacity = 0.45
        shadow.shadowRadius = 18
        shadow.shadowOffset = CGSize(width: 0, height: 8)
        shadow.shadowPath = outline
        root.addSublayer(shadow)

        // Metal band: a vertical gradient clipped to the outline.
        let band = Self.noAnim(CAGradientLayer())
        band.frame = rect
        band.colors = [frameColor.blended(withFraction: 0.25, of: .white)!.cgColor, frameColor.cgColor,
                       frameColor.blended(withFraction: 0.3, of: .black)!.cgColor]
        band.locations = [0, 0.45, 1]
        let bandMask = Self.noAnim(CAShapeLayer()); bandMask.path = outline
        band.mask = bandMask
        root.addSublayer(band)

        // Highlight line along the outer edge.
        let rim = Self.noAnim(CAShapeLayer())
        rim.path = ContinuousCorner.path(rect.insetBy(dx: 0.75, dy: 0.75), layout.bodyCorners.shrunk(0.75))
        rim.fillColor = nil
        rim.strokeColor = NSColor.white.withAlphaComponent(0.22).cgColor
        rim.lineWidth = 1.0
        root.addSublayer(rim)

        // Hinge: a brushed cylinder along one edge of a folded book-style phone.
        if let h = layout.hingeEdge {
            let w = 5.0
            let r: CGRect
            switch h {
            case "left": r = CGRect(x: 0, y: layout.bodyCorners.ul * 0.6, width: w, height: rect.height - (layout.bodyCorners.ul + layout.bodyCorners.ll) * 0.6)
            case "right": r = CGRect(x: rect.maxX - w, y: layout.bodyCorners.ur * 0.6, width: w, height: rect.height - (layout.bodyCorners.ur + layout.bodyCorners.lr) * 0.6)
            case "top": r = CGRect(x: layout.bodyCorners.ul * 0.6, y: 0, width: rect.width - (layout.bodyCorners.ul + layout.bodyCorners.ur) * 0.6, height: w)
            default: r = CGRect(x: layout.bodyCorners.ll * 0.6, y: rect.maxY - w, width: rect.width - (layout.bodyCorners.ll + layout.bodyCorners.lr) * 0.6, height: w)
            }
            let g = Self.noAnim(CAGradientLayer())
            g.frame = r
            g.colors = [NSColor.black.withAlphaComponent(0.35).cgColor, NSColor.white.withAlphaComponent(0.18).cgColor,
                        NSColor.black.withAlphaComponent(0.35).cgColor]
            g.startPoint = (h == "left" || h == "right") ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 0.5, y: 0)
            g.endPoint = (h == "left" || h == "right") ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0.5, y: 1)
            g.cornerRadius = 2
            root.addSublayer(g)
        }
        CATransaction.commit()
    }
}

extension Corners {
    func shrunk(_ d: Double) -> Corners { Corners(ul: max(0, ul - d), ur: max(0, ur - d), lr: max(0, lr - d), ll: max(0, ll - d)) }
}

// MARK: - Overlay (glass border, cut-out, status bar, home indicator)

final class OverlayView: HostedLayerView {
    private var clock: Timer?
    private var lastLayout: Layout?
    private var lastStyle = ChromeStyle()
    private var lastWebRect = CGRect.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        clock = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var shownTime = ""
    private func tick() {
        guard let l = lastLayout, timeString(lastStyle) != shownTime else { return }
        render(l, style: lastStyle, webViewRect: lastWebRect)
        setContentsScale(root.contentsScale)
    }

    private func timeString(_ style: ChromeStyle) -> String {
        // Home-button iPhones show the period too (measured: "4:56 PM" on the SE, "4:56" on Face ID models).
        let classic = ["classic", "ipad"].contains(lastLayout?.statusBar?.layout ?? "")
        if style.cleanStatusBar { return classic ? "9:41 AM" : "9:41" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = classic ? "h:mm a" : "h:mm"
        return f.string(from: Date())
    }

    /// iPad status bar date, e.g. "Mon Dec 14" (measured); Apple's clean date otherwise.
    private func dateString(_ style: ChromeStyle) -> String {
        if style.cleanStatusBar { return "Tue Jan 9" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE MMM d"
        return f.string(from: Date())
    }

    func render(_ layout: Layout, style: ChromeStyle, webViewRect: CGRect) {
        lastLayout = layout; lastStyle = style; lastWebRect = webViewRect
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.sublayers = nil
        let bodyRect = CGRect(origin: .zero, size: layout.bodySize)
        let s = layout.screenRect

        // Black glass between the band and the pixels, with a screen-shaped hole.
        // This is also what clips the web view to the rounded screen corners.
        let glass = Self.noAnim(CAShapeLayer())
        let outer = CGMutablePath()
        outer.addPath(ContinuousCorner.path(bodyRect.insetBy(dx: 2.5, dy: 2.5), layout.bodyCorners.shrunk(2.5)))
        outer.addPath(ContinuousCorner.path(s, layout.screenCorners))
        glass.path = outer
        glass.fillRule = .evenOdd
        glass.fillColor = NSColor.black.cgColor
        root.addSublayer(glass)

        let screen = Self.noAnim(CALayer())
        screen.frame = s
        screen.isGeometryFlipped = false
        // Everything drawn on the screen (the opaque status bar strip above all) stays inside
        // the panel's rounded outline, as the web view does; a strip along an edge would
        // otherwise fill that edge's corners square.
        let screenMask = Self.noAnim(CAShapeLayer())
        screenMask.frame = CGRect(origin: .zero, size: s.size)
        screenMask.path = ContinuousCorner.path(CGRect(origin: .zero, size: s.size), layout.screenCorners)
        screenMask.fillColor = NSColor.black.cgColor
        screen.mask = screenMask
        root.addSublayer(screen)

        // Opaque status bar background ("default" / "black" styles).
        if style.bar != .translucent, let sb = layout.statusBar {
            let bg = Self.noAnim(CALayer())
            bg.frame = Self.stripRect(sb, in: s.size)
            bg.backgroundColor = style.barBackground.cgColor
            screen.addSublayer(bg)
        }

        if style.showSafeAreas { addSafeAreaGuides(layout, to: screen) }

        if let sb = layout.statusBar {
            let fg = style.lightContent ? NSColor.white : NSColor.black
            shownTime = timeString(style)
            StatusBarArt.draw(sb, screen: s.size, cutout: layout.cutout?.rect, time: shownTime, color: fg,
                              clean: style.cleanStatusBar, date: dateString(style), appName: style.appName, into: screen)
        }

        // iPadOS window-resize grabber: a quarter arc inside the bottom-right screen corner (measured).
        if layout.screen.cornerGrabber == true {
            let g = Self.noAnim(CAShapeLayer())
            let r = layout.screenCorners.lr, c = CGPoint(x: s.width - r, y: s.height - r)
            let p = CGMutablePath()
            p.addArc(center: c, radius: r - 4.5, startAngle: 0, endAngle: .pi / 2, clockwise: false)
            g.path = p
            g.fillColor = nil
            g.strokeColor = NSColor(white: 0.5, alpha: 1).cgColor
            g.lineWidth = 3; g.lineCap = .round
            screen.addSublayer(g)
        }

        if let c = layout.cutout {
            let l = Self.noAnim(CAShapeLayer())
            let r = c.rect
            if c.shape == "notch", let spec = layout.cutoutSpec {
                l.path = Self.notchPath(spec, transform: layout.portraitToScreen)
            } else {
                l.path = c.shape == "circle" ? CGPath(ellipseIn: r, transform: nil)
                    : CGPath(roundedRect: r, cornerWidth: min(r.width, r.height) / 2, cornerHeight: min(r.width, r.height) / 2, transform: nil)
            }
            l.fillColor = NSColor.black.cgColor
            screen.addSublayer(l)
            // A faint lens inside a camera hole.
            if c.shape == "circle" {
                let lens = Self.noAnim(CAShapeLayer())
                let lr = r.insetBy(dx: r.width * 0.3, dy: r.height * 0.3)
                lens.path = CGPath(ellipseIn: lr, transform: nil)
                lens.fillColor = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.13, alpha: 1).cgColor
                screen.addSublayer(lens)
            }
        }

        if let hr = layout.homeRect {
            let home = Self.noAnim(CALayer())
            home.frame = hr
            home.cornerRadius = hr.height / 2
            home.backgroundColor = (style.homeLight ? NSColor.white.withAlphaComponent(0.75) : NSColor.black.withAlphaComponent(0.7)).cgColor
            screen.addSublayer(home)
        }

        // Home button (Touch ID): a sapphire disc in a metal ring, on the glass.
        if let hb = layout.homeButtonRect {
            let ring = Self.noAnim(CAShapeLayer())
            ring.path = CGPath(ellipseIn: hb, transform: nil)
            ring.fillColor = NSColor(srgbRed: 0.05, green: 0.05, blue: 0.06, alpha: 1).cgColor
            ring.strokeColor = (NSColor(css: layout.device.frameColor) ?? .gray).blended(withFraction: 0.2, of: .white)?.cgColor
            ring.lineWidth = 2.2
            root.addSublayer(ring)
            let disc = Self.noAnim(CAGradientLayer())
            disc.frame = hb.insetBy(dx: 2.5, dy: 2.5)
            disc.cornerRadius = disc.frame.width / 2
            disc.type = .radial
            disc.startPoint = CGPoint(x: 0.5, y: 0.5); disc.endPoint = CGPoint(x: 1, y: 1)
            disc.colors = [NSColor(white: 0.13, alpha: 1).cgColor, NSColor(white: 0.04, alpha: 1).cgColor]
            root.addSublayer(disc)
        }

        if let c = layout.crease {
            let l = Self.noAnim(CALayer())
            l.frame = c == "horizontal" ? CGRect(x: 0, y: s.height / 2 - 0.5, width: s.width, height: 1)
                : CGRect(x: s.width / 2 - 0.5, y: 0, width: 1, height: s.height)
            l.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
            screen.addSublayer(l)
        }
        CATransaction.commit()
    }

    /// A notch hanging from the top edge (portrait space): flared shoulders, rounded lower corners.
    static func notchPath(_ c: Screen.Cutout, transform: CGAffineTransform) -> CGPath {
        let x = c.rect[0], w = c.rect[2], h = c.rect[1] + c.rect[3]
        let r = min(c.radius ?? 20, h / 2, w / 4), f = c.flare ?? 0
        let p = CGMutablePath()
        let t = transform
        p.move(to: CGPoint(x: x - f, y: 0), transform: t)
        p.addQuadCurve(to: CGPoint(x: x, y: f), control: CGPoint(x: x, y: 0), transform: t)
        p.addLine(to: CGPoint(x: x, y: h - r), transform: t)
        p.addQuadCurve(to: CGPoint(x: x + r, y: h), control: CGPoint(x: x, y: h), transform: t)
        p.addLine(to: CGPoint(x: x + w - r, y: h), transform: t)
        p.addQuadCurve(to: CGPoint(x: x + w, y: h - r), control: CGPoint(x: x + w, y: h), transform: t)
        p.addLine(to: CGPoint(x: x + w, y: f), transform: t)
        p.addQuadCurve(to: CGPoint(x: x + w + f, y: 0), control: CGPoint(x: x + w, y: 0), transform: t)
        p.closeSubpath()
        return p
    }

    static func stripRect(_ sb: Screen.StatusBar, in size: CGSize) -> CGRect {
        switch sb.edge {
        case "top": return CGRect(x: 0, y: 0, width: size.width, height: sb.size)
        case "left": return CGRect(x: 0, y: 0, width: sb.size, height: size.height)
        default: return CGRect(x: size.width - sb.size, y: 0, width: sb.size, height: size.height)
        }
    }

    private func addSafeAreaGuides(_ layout: Layout, to screen: CALayer) {
        let i = layout.insets
        let r = CGRect(x: i.left, y: i.top, width: screen.bounds.width - i.left - i.right, height: screen.bounds.height - i.top - i.bottom)
        let shade = Self.noAnim(CAShapeLayer())
        let p = CGMutablePath(); p.addRect(screen.bounds); p.addRect(r)
        shade.path = p; shade.fillRule = .evenOdd
        shade.fillColor = NSColor.systemPink.withAlphaComponent(0.22).cgColor
        screen.addSublayer(shade)
        let edge = Self.noAnim(CAShapeLayer())
        edge.path = CGPath(rect: r.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        edge.fillColor = nil; edge.strokeColor = NSColor.systemPink.cgColor; edge.lineWidth = 1
        edge.lineDashPattern = [4, 3]
        screen.addSublayer(edge)
    }
}

// MARK: - Status bar glyphs (drawn in code)

enum StatusBarArt {
    static let font = NSFont.systemFont(ofSize: 17, weight: .semibold)

    static func draw(_ sb: Screen.StatusBar, screen size: CGSize, cutout: CGRect?, time: String,
                     color: NSColor, clean: Bool, date: String = "", appName: String = "", into parent: CALayer) {
        let timeL = text(time, color)
        let wifi = wifiLayer(color)
        let batt = batteryLayer(color, level: clean ? 1 : 0.8)
        let signal = signalLayer(color)
        let t = timeL.bounds.size

        func place(_ l: CALayer, cx: Double, cy: Double) {
            l.position = CGPoint(x: cx, y: cy)
            parent.addSublayer(l)
        }

        switch sb.layout {
        case "ipad":
            // iPadOS: time, date and the app's name leading; Wi-Fi and battery trailing (measured, 14 pt).
            let cy = sb.center
            let regular = NSFont.systemFont(ofSize: 14, weight: .medium)
            var x = sb.start
            for (s, f) in [(time, regular), (date, regular), (appName, NSFont.systemFont(ofSize: 14, weight: .bold))] where !s.isEmpty {
                let l = text(s, color, font: f)
                place(l, cx: x + l.bounds.width / 2, cy: cy); x += l.bounds.width + 11.5
            }
            var r = size.width - 15.5
            r -= batt.bounds.width / 2; place(batt, cx: r, cy: cy); r -= batt.bounds.width / 2 + 6.5
            place(wifi, cx: r - wifi.bounds.width / 2, cy: cy)
        case "vertical":
            // A strip along the right (or left) edge: items stacked under the camera.
            let cx = sb.edge == "left" ? sb.center : size.width - sb.center
            var y = sb.start
            place(timeL, cx: cx, cy: y + t.height / 2); y += t.height + 12
            place(wifi, cx: cx, cy: y + wifi.bounds.height / 2); y += wifi.bounds.height + 10
            place(batt, cx: cx, cy: y + batt.bounds.height / 2)
        case "trailing":
            // Everything at the trailing end of a top strip.
            let cy = sb.center
            var x = size.width - sb.start
            x -= batt.bounds.width / 2; place(batt, cx: x, cy: cy); x -= batt.bounds.width / 2 + 7
            x -= wifi.bounds.width / 2; place(wifi, cx: x, cy: cy); x -= wifi.bounds.width / 2 + 10
            x -= t.width / 2; place(timeL, cx: x, cy: cy)
        case "classic":
            // Home-button iPhones: signal and Wi-Fi leading, time centred, battery trailing; smaller glyphs.
            let cy = sb.center
            let small = CATransform3DMakeScale(0.78, 0.78, 1)
            let timeS = text(time, color, font: NSFont.systemFont(ofSize: 12, weight: .semibold))
            for l in [signal, wifi, batt] { l.transform = small }
            var x = sb.start
            place(signal, cx: x + signal.bounds.width * 0.39, cy: cy); x += signal.bounds.width * 0.78 + 5
            place(wifi, cx: x + wifi.bounds.width * 0.39, cy: cy)
            place(timeS, cx: size.width / 2, cy: cy)
            place(batt, cx: size.width - sb.start - batt.bounds.width * 0.39, cy: cy)
        default: // "ears": time centred left of the cut-out, icons right of it.
            let cy = sb.center
            let gapL = cutout?.minX ?? size.width / 2, gapR = cutout?.maxX ?? size.width / 2
            place(timeL, cx: (sb.start + gapL) / 2, cy: cy)
            let icons = signal.bounds.width + 6 + wifi.bounds.width + 6 + batt.bounds.width
            var x = (gapR + size.width - sb.start) / 2 - icons / 2
            place(signal, cx: x + signal.bounds.width / 2, cy: cy); x += signal.bounds.width + 6
            place(wifi, cx: x + wifi.bounds.width / 2, cy: cy); x += wifi.bounds.width + 6
            place(batt, cx: x + batt.bounds.width / 2, cy: cy)
        }
    }

    private static func text(_ s: String, _ c: NSColor, font: NSFont = StatusBarArt.font) -> CATextLayer {
        let l = HostedLayerView.noAnim(CATextLayer())
        let attr = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: c,
                                                              .kern: -0.2])
        l.string = attr
        let size = attr.size()
        l.bounds = CGRect(x: 0, y: 0, width: ceil(size.width) + 1, height: ceil(size.height))
        l.alignmentMode = .center
        l.isGeometryFlipped = false
        return l
    }

    private static func wifiLayer(_ c: NSColor) -> CALayer {
        let w = 17.0, h = 12.5
        let l = HostedLayerView.noAnim(CAShapeLayer())
        l.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let p = CGMutablePath()
        let center = CGPoint(x: w / 2, y: h - 0.5)
        // Three wedges of rings, drawn as thick arcs.
        for (i, r) in [11.5, 7.6, 3.6].enumerated() {
            if i == 2 {
                p.move(to: center)
                p.addArc(center: center, radius: r, startAngle: -.pi * 0.75, endAngle: -.pi * 0.25, clockwise: false)
                p.closeSubpath()
            } else {
                p.addArc(center: center, radius: r, startAngle: -.pi * 0.75, endAngle: -.pi * 0.25, clockwise: false)
                p.addArc(center: center, radius: r - 2.6, startAngle: -.pi * 0.25, endAngle: -.pi * 0.75, clockwise: true)
                p.closeSubpath()
            }
        }
        l.path = p
        l.fillColor = c.cgColor
        return l
    }

    private static func signalLayer(_ c: NSColor) -> CALayer {
        let l = HostedLayerView.noAnim(CAShapeLayer())
        l.bounds = CGRect(x: 0, y: 0, width: 18, height: 12)
        let p = CGMutablePath()
        for i in 0..<4 {
            let h = 3.5 + Double(i) * 2.8
            p.addRoundedRect(in: CGRect(x: Double(i) * 4.8, y: 12 - h, width: 3.2, height: h), cornerWidth: 1, cornerHeight: 1)
        }
        l.path = p
        l.fillColor = c.cgColor
        return l
    }

    private static func batteryLayer(_ c: NSColor, level: Double) -> CALayer {
        let l = HostedLayerView.noAnim(CALayer())
        l.bounds = CGRect(x: 0, y: 0, width: 27.5, height: 13)
        let shell = HostedLayerView.noAnim(CAShapeLayer())
        shell.path = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: 24, height: 12), cornerWidth: 4, cornerHeight: 4, transform: nil)
        shell.fillColor = nil
        shell.strokeColor = c.withAlphaComponent(0.4).cgColor
        shell.lineWidth = 1
        let fill = HostedLayerView.noAnim(CAShapeLayer())
        fill.path = CGPath(roundedRect: CGRect(x: 2.5, y: 2.5, width: 20 * level, height: 8), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        fill.fillColor = c.cgColor
        let cap = HostedLayerView.noAnim(CAShapeLayer())
        cap.path = CGPath(roundedRect: CGRect(x: 25.5, y: 4.5, width: 2, height: 4), cornerWidth: 1, cornerHeight: 1, transform: nil)
        cap.fillColor = c.withAlphaComponent(0.45).cgColor
        l.addSublayer(shell); l.addSublayer(fill); l.addSublayer(cap)
        return l
    }
}
