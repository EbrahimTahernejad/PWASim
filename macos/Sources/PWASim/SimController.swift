import AppKit
import QuartzCore
import UniformTypeIdentifiers
import WebKit

enum ZoomMode: String, CaseIterable {
    case physical, point, pixel, fit, custom
    var title: String {
        switch self {
        case .physical: return "Physical Size"
        case .point: return "Point Accurate"
        case .pixel: return "Pixel Accurate"
        case .fit: return "Fit Screen"
        case .custom: return "Custom"
        }
    }
}

/// The stage: transparent, y-up, lets the window be dragged by its background.
final class StageView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
}

/// Unscaled wrapper the rotate/fold animations transform, so AppKit's own scaling
/// of the device view is never touched.
final class RotorView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
}

final class SimController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSComboBoxDelegate {
    let catalog: Catalog
    private(set) var device: Device
    private(set) var folded = true
    private(set) var rotation = 0                     // physical, counter-clockwise quarter turns × 90
    private(set) var zoomMode: ZoomMode = .point
    private var customZoom: CGFloat = 1
    private(set) var zoom: CGFloat = 1
    var darkAppearance = false { didSet { applyAppearance(); save() } }
    var showSafeAreas = false { didSet { refreshChrome(); save() } }
    var cleanStatusBar = false { didSet { refreshChrome(); save() } }
    var touchEmulation = true { didSet { pushState(); save() } }

    let engine = WebEngine()
    let engines = EngineManager()
    let push = PushService()
    var location: SimLocation? { didSet { pushState(); saveLocation() } }
    var banner: BannerView?
    var downloadSheet: EngineDownloadSheet?
    let window: NSWindow
    private let stage = StageView()
    private let rotor = RotorView()
    let deviceView = DeviceView()
    private let urlField = NSComboBox()
    private var history: [String] = []
    private var currentURL: URL?
    private var programmaticResize = false
    private(set) var animating = false
    let agents = AgentController()
    private let pad: CGFloat = 28
    private let defaults = UserDefaults.standard

    var layout: Layout { Layout(device: device, screenKey: device.screenKey(folded: folded), angle: device.webAngle(physical: rotation, folded: folded)) }

    init(catalog: Catalog) {
        self.catalog = catalog
        let d = defaults_get("device") ?? catalog.devices[0].id
        device = catalog.devices.first { $0.id == d } ?? catalog.devices[0]
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 900),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        restore()

        window.delegate = self
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false             // the device draws its own
        window.isMovableByWindowBackground = true
        window.titleVisibility = .visible
        window.toolbarStyle = .unified
        window.collectionBehavior = [.fullScreenNone]
        window.tabbingMode = .disallowed
        window.contentView = stage
        stage.addSubview(rotor)
        rotor.addSubview(deviceView)
        deviceView.attach(engine.webView)

        let tb = NSToolbar(identifier: "PWASimToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        window.toolbar = tb

        engine.onFacts = { [weak self] _ in self?.refreshChrome() }
        engine.onMessage = { [weak self] m in self?.handle(message: m) }
        engine.onAsk = { [weak self] m, reply in self?.handle(ask: m, reply: reply) }
        push.onPush = { [weak self] sub, data in self?.handlePush(origin: sub.origin, data: data) }
        push.onLog = { NSLog("PWASim: %@", $0) }
        push.start()
        location = (defaults.data(forKey: "location")).flatMap { try? JSONDecoder().decode(SimLocation.self, from: $0) }
        MainActor.assumeIsolated { agents.attach(to: self) }
        engine.onNavigation = { [weak self] url, _ in self?.didNavigate(url) }

        applyAppearance()
        applyDevice(animated: false)
        if let tl = defaults.string(forKey: "windowTopLeft").map(NSPointFromString), NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -20, dy: -20).contains(tl) }) {
            window.setFrameTopLeftPoint(tl)
        } else {
            window.center()
        }
        let start = defaults.string(forKey: "url").flatMap(URL.init(string:)) ?? push.testPageURL
        open(start)
    }

    // MARK: persistence

    private func restore() {
        // bool(forKey:) also reads the launch argument `-folded NO` (a string in the argument domain).
        folded = defaults.object(forKey: "folded") == nil ? true : defaults.bool(forKey: "folded")
        rotation = defaults.integer(forKey: "rotation")
        zoomMode = ZoomMode(rawValue: defaults.string(forKey: "zoomMode") ?? "") ?? .point
        customZoom = CGFloat(defaults.double(forKey: "customZoom")).clamped(0.15, 4, default: 1)
        history = defaults.stringArray(forKey: "history") ?? []
        darkAppearance = defaults.bool(forKey: "dark")
        showSafeAreas = defaults.bool(forKey: "safeAreas")
        cleanStatusBar = defaults.bool(forKey: "cleanStatusBar")
        touchEmulation = defaults.object(forKey: "touch") as? Bool ?? true
    }

    private func save() {
        defaults.set(device.id, forKey: "device")
        defaults.set(folded, forKey: "folded")
        defaults.set(rotation, forKey: "rotation")
        defaults.set(zoomMode.rawValue, forKey: "zoomMode")
        defaults.set(Double(customZoom), forKey: "customZoom")
        defaults.set(history, forKey: "history")
        defaults.set(darkAppearance, forKey: "dark")
        defaults.set(showSafeAreas, forKey: "safeAreas")
        defaults.set(cleanStatusBar, forKey: "cleanStatusBar")
        defaults.set(touchEmulation, forKey: "touch")
        if let u = currentURL, !u.isFileURL || u.lastPathComponent != "" { defaults.set(u.absoluteString, forKey: "url") }
    }

    func windowWillCloseSave() { save(); saveWindowPosition() }

    private func saveWindowPosition() {
        let f = window.frame
        defaults.set(NSStringFromPoint(NSPoint(x: f.minX, y: f.maxY)), forKey: "windowTopLeft")
    }

    // MARK: device state

    func select(deviceID: String) {
        guard let d = catalog.devices.first(where: { $0.id == deviceID }), d.id != device.id else { return }
        device = d
        folded = true
        rotation = 0
        applyDevice(animated: false)
        engine.reload(hard: false)
    }

    func rotate(left: Bool) {
        guard !animating else { return }
        let step = left ? 90 : 270
        var r = rotation, steps = 0
        for _ in 0..<4 {
            r = (r + step) % 360; steps += 1
            let a = device.webAngle(physical: r, folded: folded)
            if device.allowedPhysical.contains(r),
               device.screens[device.screenKey(folded: folded)]!.orientations["\(a)"] != nil { break }
        }
        guard r != rotation else { return }
        // Skipping a position the device can't take (upside-down) turns through it: a half turn.
        let turns = left ? steps : -steps
        rotation = r
        transition(.rotate(turns: turns))
    }

    /// Physical rotations the screen that is showing can take.
    var allowedRotations: [Int] {
        let o = device.screens[device.screenKey(folded: folded)]!.orientations
        return [0, 90, 180, 270].filter { device.allowedPhysical.contains($0) && o["\(device.webAngle(physical: $0, folded: folded))"] != nil }
    }

    /// Turn straight to a physical rotation from `allowedRotations`, the short way round.
    func turn(to r: Int) {
        guard r != rotation, !animating, allowedRotations.contains(r) else { return }
        let steps = (r - rotation + 360) % 360 / 90
        rotation = r
        transition(.rotate(turns: steps == 3 ? -1 : steps))
    }

    func toggleFold() {
        guard device.isFoldable, !animating else { return }
        let a = layout.angle
        folded.toggle()
        // Keep the device physically where it is; if the new screen can't show that
        // orientation, fall back to its first supported one.
        let screen = device.screens[device.screenKey(folded: folded)]!
        let want = device.webAngle(physical: rotation, folded: folded)
        if screen.orientations["\(want)"] == nil || !device.allowedPhysical.contains(rotation) {
            rotation = screen.supportedAngles.map { device.physical(webAngle: $0, folded: folded) }
                .first { device.allowedPhysical.contains($0) } ?? 0
        }
        _ = a
        transition(.fold)
    }

    func setZoom(_ mode: ZoomMode) {
        zoomMode = mode
        applyDevice(animated: false)
    }

    private enum Change { case rotate(turns: Int), fold }

    private func transition(_ change: Change) {
        let oldFrame = rotor.frame
        animating = true
        // Grow the window to hold both shapes while the device turns, so nothing clips.
        let newLayout = layout
        let z = zoomFor(mode: zoomMode, layout: newLayout)
        let newSize = CGSize(width: newLayout.bodySize.width * z, height: newLayout.bodySize.height * z)
        let side = max(oldFrame.width, oldFrame.height, newSize.width, newSize.height)
        setWindowContent(CGSize(width: side + 2 * pad, height: side + 2 * pad), centeredAt: contentCenter)
        zoom = z
        applyDevice(animated: true)

        let w = rotor.bounds.width, h = rotor.bounds.height
        rotor.layer?.anchorPoint = .zero
        var from = CATransform3DMakeTranslation(w / 2, h / 2, 0)
        let anim = CABasicAnimation(keyPath: "transform")
        switch change {
        case .rotate(let turns):
            from = CATransform3DRotate(from, -CGFloat(turns) * .pi / 2, 0, 0, 1)
            anim.duration = 0.42
        case .fold:
            let sx = oldFrame.width / max(newSize.width, 1), sy = oldFrame.height / max(newSize.height, 1)
            from = CATransform3DScale(from, sx, sy, 1)
            anim.duration = 0.36
            let fade = CATransition(); fade.type = .fade; fade.duration = 0.22
            rotor.layer?.add(fade, forKey: "fade")
        }
        from = CATransform3DTranslate(from, -w / 2, -h / 2, 0)
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.0, 0.2, 1.0)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self else { return }
            self.animating = false
            self.fitWindowToDevice(keepCenter: true, animate: true)
        }
        rotor.layer?.add(anim, forKey: "turn")
        CATransaction.commit()
    }

    /// Resolve layout, push it to the page, size the window.
    private func applyDevice(animated: Bool) {
        let l = layout
        engine.configure(device: device, smallViewportInset: l.smallViewportInset, ios: iosVersion)
        deviceView.apply(l, style: chromeStyle(for: l))
        pushState()
        window.title = device.name
        updateSubtitle()
        toolbarValidate()
        if !animated { fitWindowToDevice(keepCenter: window.isVisible, animate: false) } else { placeDevice() }
        save()
    }

    func pushState() {
        let l = layout
        var s = PageState()
        s.insets = effectiveInsets(l)
        s.type = l.orientationType
        s.angle = l.reportedAngle
        s.windowOrientation = l.angle == 270 ? -90 : l.angle
        s.screen = device.screenReport
        s.platform = device.platform
        s.maxTouchPoints = touchEmulation ? device.maxTouchPoints : 0
        s.touch = touchEmulation
        s.ios = iosVersion
        s.location = location
        s.permissions = PermissionStore.all
        s.svi = l.smallViewportInset
        engine.push(s)
    }

    /// Under an opaque status bar the web view starts below it, so that edge's inset is 0.
    private func effectiveInsets(_ l: Layout) -> EdgeInsets {
        var i = l.insets
        if deviceView.style.bar != .translucent, let sb = l.statusBar {
            switch sb.edge { case "top": i.top = 0; case "right": i.right = 0; case "left": i.left = 0; default: break }
        }
        return i
    }

    private func chromeStyle(for l: Layout) -> ChromeStyle {
        var st = ChromeStyle()
        let f = engine.facts
        switch f.statusBarStyle?.lowercased() {
        case "black-translucent": st.bar = .translucent
        case "black": st.bar = .opaqueDark
        case .none where currentURL == nil: st.bar = .translucent
        default: st.bar = .opaqueLight
        }
        let bg = NSColor(css: f.background) ?? .white
        switch st.bar {
        case .translucent: st.lightContent = true
        case .opaqueDark: st.lightContent = true; st.barBackground = .black
        case .opaqueLight: st.lightContent = false; st.barBackground = .white
        }
        st.homeLight = bg.luminance < 0.5
        st.showSafeAreas = showSafeAreas
        st.cleanStatusBar = cleanStatusBar
        st.appName = appName
        return st
    }

    private func refreshChrome() {
        let before = deviceView.style.bar
        deviceView.update(style: chromeStyle(for: layout))
        if deviceView.style.bar != before { pushState() }
    }

    private func applyAppearance() {
        engine.webView.appearance = NSAppearance(named: darkAppearance ? .darkAqua : .aqua)
    }

    // MARK: zoom + window sizing

    private func zoomFor(mode: ZoomMode, layout l: Layout) -> CGFloat {
        let backing = window.screen?.backingScaleFactor ?? window.backingScaleFactor
        switch mode {
        case .point: return 1
        case .pixel: return CGFloat(device.scale) / backing
        case .custom: return customZoom
        case .physical:
            guard let scr = window.screen ?? NSScreen.main,
                  let id = scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return 1 }
            let mm = CGDisplayScreenSize(id)
            guard mm.width > 0 else { return 1 }
            let macPointsPerInch = scr.frame.width / (mm.width / 25.4)
            let devicePointsPerInch = CGFloat(device.ppi / device.scale)
            return macPointsPerInch / devicePointsPerInch
        case .fit:
            guard let vis = (window.screen ?? NSScreen.main)?.visibleFrame else { return 1 }
            let chrome = window.frame.height - window.contentLayoutRect.height
            let aw = vis.width - 2 * pad, ah = vis.height - chrome - 2 * pad
            return max(0.15, min(aw / l.bodySize.width, ah / l.bodySize.height))
        }
    }

    private var contentCenter: CGPoint {
        let c = window.contentRect(forFrameRect: window.frame)
        return CGPoint(x: c.midX, y: c.midY)
    }

    private func setWindowContent(_ size: CGSize, centeredAt c: CGPoint? = nil, topLeft: CGPoint? = nil, animate: Bool = false) {
        programmaticResize = true
        defer { programmaticResize = false }
        var f: NSRect
        if let c {
            f = window.frameRect(forContentRect: NSRect(x: (c.x - size.width / 2).rounded(), y: (c.y - size.height / 2).rounded(),
                                                         width: size.width, height: size.height))
        } else {
            f = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            let tl = topLeft ?? CGPoint(x: window.frame.minX, y: window.frame.maxY)
            f.origin = CGPoint(x: tl.x, y: tl.y - f.height)
        }
        window.setFrame(f, display: true, animate: animate)
        placeDevice()
    }

    private func fitWindowToDevice(keepCenter: Bool, animate: Bool) {
        let l = layout
        zoom = zoomFor(mode: zoomMode, layout: l)
        let size = CGSize(width: (l.bodySize.width * zoom).rounded(.up) + 2 * pad, height: (l.bodySize.height * zoom).rounded(.up) + 2 * pad)
        if keepCenter { setWindowContent(size, centeredAt: contentCenter, animate: animate) }
        else { setWindowContent(size, animate: animate) }
        updateSubtitle()
    }

    /// Centre the device in the stage at the current zoom.
    private func placeDevice() {
        let l = layout
        let s = CGSize(width: l.bodySize.width * zoom, height: l.bodySize.height * zoom)
        let b = stage.bounds
        let origin = CGPoint(x: ((b.width - s.width) / 2).rounded(), y: ((b.height - s.height) / 2).rounded())
        rotor.frame = CGRect(origin: origin, size: s)
        deviceView.setZoom(zoom, origin: .zero)
    }

    // MARK: NSWindowDelegate

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !programmaticResize, !animating else { return frameSize }
        let l = layout
        let content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let z = max(0.15, min(4, min((content.width - 2 * pad) / l.bodySize.width, (content.height - 2 * pad) / l.bodySize.height)))
        customZoom = z
        zoomMode = .custom
        zoom = z
        let c = CGSize(width: (l.bodySize.width * z).rounded() + 2 * pad, height: (l.bodySize.height * z).rounded() + 2 * pad)
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: c)).size
    }

    func windowDidResize(_ notification: Notification) {
        placeDevice()
        updateSubtitle()
    }

    func windowDidEndLiveResize(_ notification: Notification) { save(); saveWindowPosition() }
    func windowDidMove(_ notification: Notification) { saveWindowPosition() }
    func windowDidChangeBackingProperties(_ notification: Notification) {
        if zoomMode == .pixel || zoomMode == .physical { fitWindowToDevice(keepCenter: true, animate: false) }
    }
    func windowDidChangeScreen(_ notification: Notification) {
        if zoomMode == .pixel || zoomMode == .physical { fitWindowToDevice(keepCenter: true, animate: false) }
    }
    func windowWillClose(_ notification: Notification) { MainActor.assumeIsolated { agents.stop() }; save(); saveWindowPosition(); NSApp.terminate(nil) }

    func updateSubtitle() {
        let l = layout
        var parts: [String] = []
        if device.isFoldable { parts.append(l.screen.label) }
        parts.append(l.orientationType.hasPrefix("portrait") ? "Portrait" : "Landscape")
        parts.append("\(Int(l.screenSize.width))×\(Int(l.screenSize.height))")
        parts.append(zoomMode == .custom ? "\(Int((zoom * 100).rounded()))%" : zoomMode.title)
        parts.append(engines.active.isSystem ? "System WebKit" : engines.active.label)
        if let a = MainActor.assumeIsolated({ agents.activeClient }) { parts.append("Agent: \(a)") }
        window.subtitle = parts.joined(separator: " · ")
    }

    // MARK: URL + history

    func open(_ url: URL) {
        currentURL = url
        urlField.stringValue = url.isFileURL ? url.path : url.absoluteString
        engine.load(url)
        remember(url)
    }

    func openTyped(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if s.hasPrefix("/") || s.hasPrefix("~") {
            open(URL(fileURLWithPath: (s as NSString).expandingTildeInPath)); return
        }
        if !s.contains("://") {
            let local = s.hasPrefix("localhost") || s.hasPrefix("127.") || s.range(of: #"^\d+\.\d+\.\d+\.\d+"#, options: .regularExpression) != nil
            s = (local ? "http://" : "https://") + s
        }
        if let u = URL(string: s) { open(u) }
    }

    private func remember(_ url: URL) {
        let s = url.isFileURL ? url.path : url.absoluteString
        history.removeAll { $0 == s }
        history.insert(s, at: 0)
        if history.count > 20 { history.removeLast(history.count - 20) }
        urlField.reloadData()
        save()
    }

    private func didNavigate(_ url: URL?) {
        deviceView.screenHost.setOverscroll(.zero, background: .black)   // a new page starts unstretched
        guard let url, url.scheme != "about" else { return }
        currentURL = url
        if urlField.currentEditor() == nil { urlField.stringValue = url.isFileURL ? url.path : url.absoluteString }
        save()
    }

    func focusURL() { window.makeFirstResponder(urlField) }

    func clearHistory() { history.removeAll(); urlField.reloadData(); save() }

    // MARK: toolbar

    private enum Item {
        static let url = NSToolbarItem.Identifier("url")
        static let reload = NSToolbarItem.Identifier("reload")
        static let rotate = NSToolbarItem.Identifier("rotate")
        static let fold = NSToolbarItem.Identifier("fold")
        static let shot = NSToolbarItem.Identifier("shot")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Item.url, Item.reload, Item.fold, Item.rotate, Item.shot]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        func button(_ symbol: String, _ label: String, _ action: Selector) {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.label = label; item.toolTip = label
            item.target = self; item.action = action
            item.isBordered = true
        }
        switch id {
        case Item.url:
            urlField.usesDataSource = true
            urlField.dataSource = self
            urlField.delegate = self
            urlField.completes = true
            urlField.numberOfVisibleItems = 12
            urlField.placeholderString = "PWA URL (e.g. localhost:5173)"
            urlField.target = self
            urlField.action = #selector(urlEntered(_:))
            urlField.font = .systemFont(ofSize: 12)
            urlField.translatesAutoresizingMaskIntoConstraints = false
            urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
            let w = urlField.widthAnchor.constraint(equalToConstant: 260); w.priority = .defaultLow; w.isActive = true
            item.view = urlField
            item.label = "URL"
            item.visibilityPriority = .high
        case Item.reload: button("arrow.clockwise", "Reload", #selector(reloadPressed))
        case Item.rotate: button("rotate.left", "Rotate Left", #selector(rotateLeftPressed))
        case Item.fold: button("rectangle.split.2x1", "Fold / Unfold", #selector(foldPressed))
        case Item.shot: button("camera", "Screenshot", #selector(screenshotPressed))
        default: return nil
        }
        return item
    }

    private func toolbarValidate() {
        window.toolbar?.items.first { $0.itemIdentifier == Item.fold }?.isEnabled = device.isFoldable
        if let fold = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.fold }) {
            fold.image = NSImage(systemSymbolName: folded ? "rectangle.split.2x1" : "rectangle.portrait", accessibilityDescription: folded ? "Unfold" : "Fold")
            fold.toolTip = device.isFoldable ? (folded ? "Unfold (⇧⌘F)" : "Fold (⇧⌘F)") : "Only foldable devices fold"
        }
    }

    @objc private func urlEntered(_ sender: NSComboBox) {
        let s = sender.stringValue
        if let i = history.firstIndex(of: s) ?? (sender.indexOfSelectedItem >= 0 ? sender.indexOfSelectedItem : nil), i < history.count, history[i] == s || sender.indexOfSelectedItem == i {
            openTyped(history[i])
        } else {
            openTyped(s)
        }
        window.makeFirstResponder(engine.webView)
    }
    @objc func reloadPressed() { engine.reload(hard: false) }
    @objc func hardReload() { engine.reload(hard: true) }
    @objc func rotateLeftPressed() { rotate(left: true) }
    @objc func foldPressed() { toggleFold() }
    @objc func screenshotPressed() { saveScreenshot() }

    // MARK: screenshot

    func saveScreenshot(to folder: URL? = nil, named: String? = nil) {
        guard let l = deviceView.layout else { return }
        captureScreen { [weak self] png, _ in
            guard let self, let png else { return }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let name = named ?? "PWASim \(self.device.name) \(l.screen.label) \(f.string(from: Date())).png"
            let dir = folder ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
            try? png.write(to: dir.appendingPathComponent(name))
            if folder == nil { NSSound(named: "Grab")?.play(); self.flash() }
        }
    }

    /// The device screen as PNG, with its pixel size. `outScale`: pixels per point (the device's own
    /// when nil). `pageOnly` leaves out the status bar, cut-out and rounded corners.
    func captureScreen(outScale: CGFloat? = nil, pageOnly: Bool = false, _ done: @escaping (Data?, CGSize) -> Void) {
        guard let l = deviceView.layout else { return done(nil, .zero) }
        let cfg = WKSnapshotConfiguration()
        let backing = window.backingScaleFactor
        let scale = CGFloat(device.scale)
        let webRect = deviceView.webViewRect
        cfg.snapshotWidth = NSNumber(value: Double(webRect.width * scale / backing))
        engine.webView.takeSnapshot(with: cfg) { [weak self] image, _ in
            guard let self, let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return done(nil, .zero) }
            let out = outScale ?? scale
            let area = pageOnly ? webRect : CGRect(origin: .zero, size: l.screenSize)
            let W = Int((area.width * out).rounded()), H = Int((area.height * out).rounded())
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return done(nil, .zero) }
            ctx.interpolationQuality = .high
            ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: out, y: -out)   // y-down, points
            ctx.translateBy(x: -area.minX, y: -area.minY)
            ctx.saveGState()
            if !pageOnly { ctx.addPath(ContinuousCorner.path(CGRect(origin: .zero, size: l.screenSize), l.screenCorners)); ctx.clip() }
            ctx.setFillColor(NSColor.black.cgColor); ctx.fill(CGRect(origin: .zero, size: l.screenSize))
            ctx.saveGState()
            ctx.translateBy(x: webRect.minX, y: webRect.maxY); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: CGRect(origin: .zero, size: webRect.size))
            ctx.restoreGState()
            // The overlay's screen layer (status bar, cut-out, home indicator), drawn in screen space.
            // A fresh overlay for exactly this layout: the live one sits in the animated rotor's tree.
            let fresh = OverlayView(frame: CGRect(origin: .zero, size: l.bodySize))
            fresh.render(l, style: self.deviceView.style, webViewRect: webRect)
            if !pageOnly, let screenLayer = fresh.root.sublayers?.first(where: { $0.frame == l.screenRect }) {
                ctx.saveGState()
                screenLayer.render(in: ctx)
                ctx.restoreGState()
            }
            ctx.restoreGState()
            guard let made = ctx.makeImage() else { return done(nil, .zero) }
            done(NSBitmapImageRep(cgImage: made).representation(using: .png, properties: [:]), CGSize(width: W, height: H))
        }
    }

    private func flash() {
        let v = NSView(frame: rotor.bounds)
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.cgColor
        v.alphaValue = 0.8
        rotor.addSubview(v)
        NSAnimationContext.runAnimationGroup({ c in c.duration = 0.35; v.animator().alphaValue = 0 }, completionHandler: { v.removeFromSuperview() })
    }
}

extension SimController: NSComboBoxDataSource {
    func numberOfItems(in comboBox: NSComboBox) -> Int { history.count }
    func comboBox(_ comboBox: NSComboBox, objectValueForItemAt index: Int) -> Any? { history[index] }
    func comboBox(_ comboBox: NSComboBox, completedString string: String) -> String? {
        history.first { $0.hasPrefix(string) } ?? history.first { $0.contains("://" + string) }.map { _ in string }
    }
    func comboBox(_ comboBox: NSComboBox, indexOfItemWithStringValue string: String) -> Int { history.firstIndex(of: string) ?? NSNotFound }
}

private func defaults_get(_ k: String) -> String? { UserDefaults.standard.string(forKey: k) }

extension CGFloat {
    func clamped(_ lo: CGFloat, _ hi: CGFloat, default d: CGFloat) -> CGFloat {
        (self.isNaN || self <= 0) ? d : Swift.min(hi, Swift.max(lo, self))
    }
}
