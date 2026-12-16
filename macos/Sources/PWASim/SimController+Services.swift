import AppKit

/// Engines, permissions, notifications, push, badges and location.
extension SimController {
    var iosVersion: String { engines.iosVersion(deviceOS: device.os) }

    func iosAtLeast(_ v: String) -> Bool {
        let a = iosVersion.split(separator: ".").compactMap { Int($0) }, b = v.split(separator: ".").compactMap { Int($0) }
        return (a.first ?? 0, a.count > 1 ? a[1] : 0) >= (b.first ?? 0, b.count > 1 ? b[1] : 0)
    }

    var currentOrigin: String? {
        guard let u = engine.webView.url, let scheme = u.scheme, let host = u.host else { return nil }
        return "\(scheme)://\(host)" + (u.port.map { ":\($0)" } ?? "")
    }

    var appName: String {
        let t = engine.facts.title
        return t.isEmpty ? (engine.webView.url?.host ?? "Web App") : t
    }

    func saveLocation() {
        UserDefaults.standard.set(location.flatMap { try? JSONEncoder().encode($0) }, forKey: "location")
    }

    // MARK: engines

    func switchEngine(to spec: EngineSpec) {
        guard spec.id != engines.requestedID else { return }
        if spec.isSystem || EngineBoot.isInstalled(revision: spec.revision!) {
            relaunch(on: spec)
            return
        }
        guard let build = engines.bestBuild(spec) else {
            let a = NSAlert()
            a.messageText = "No \(spec.label) engine for this Mac"
            a.informativeText = "WebKit r\(spec.revision!) was only built for older macOS versions than this one can run (\(spec.builds?.joined(separator: ", ") ?? "none"))."
            a.show(on: window)
            return
        }
        engines.fetchSize(spec) { [weak self] size in
            guard let self else { return }
            let a = NSAlert()
            a.messageText = "Download the \(spec.label) engine?"
            let mb = size.map { String(format: "%.1f MB", Double($0) / 1_000_000) } ?? "size unknown"
            a.informativeText = "WebKit r\(spec.revision!), the build for \(build) (\(mb)), from Playwright's WebKit mirror (cdn.playwright.dev). It's stored in ~/Library/Application Support/PWASim/engines and PWASim restarts on it.\n\n\(spec.landmark ?? "")"
            a.addButton(withTitle: "Download")
            a.addButton(withTitle: "Cancel")
            a.show(on: self.window) { r in
                if r == .alertFirstButtonReturn { self.download(spec) }
            }
        }
    }

    private func download(_ spec: EngineSpec) {
        let sheet = EngineDownloadSheet(title: "Downloading the \(spec.label) engine…")
        downloadSheet = sheet
        sheet.onCancel = { [weak self] in
            self?.engines.cancelDownload()
            if let w = sheet.window { self?.window.endSheet(w) }
        }
        window.beginSheet(sheet.window!)
        engines.download(spec, progress: { p in
            sheet.set(progress: p, text: p >= 1 ? "Unpacking WebKit r\(spec.revision!)…" : nil)
        }, done: { [weak self] result in
            guard let self else { return }
            if let w = sheet.window { self.window.endSheet(w) }
            self.downloadSheet = nil
            switch result {
            case .success: self.relaunch(on: spec)
            case .failure(let e):
                let a = NSAlert(error: e)
                a.messageText = "The \(spec.label) engine couldn't be installed"
                a.show(on: self.window)
            }
        })
    }

    func relaunch(on spec: EngineSpec) {
        MainActor.assumeIsolated { agents.stop() }
        UserDefaults.standard.set(spec.id, forKey: EngineBoot.defaultsKey)
        windowWillCloseSave()
        // Keep the agent's way in, and stay in the background if an agent is at work.
        var args: [String] = []
        if let s = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["mcpSocket"] as? String { args += ["-mcpSocket", s] }
        if MainActor.assumeIsolated({ agents.activeClient }) != nil { args += ["-agentLaunch", "YES"] }
        EngineBoot.exec(engineID: spec.id, revision: spec.revision, arguments: args)
    }

    /// After launch: tell the user if DYLD didn't take and the page is on another engine.
    func checkEngineLoaded() {
        guard !engines.loadedAsRequested else { return }
        let a = NSAlert()
        a.messageText = "The \(engines.active.label) engine didn't load"
        a.informativeText = "PWASim asked for WebKit r\(engines.active.revision ?? 0) but macOS loaded \(engines.loadedFrameworkPath) (\(engines.loadedWebKitVersion)). Pages are running on that WebKit instead."
        a.show(on: window)
    }

    // MARK: messages from the page

    func handle(message m: [String: Any]) {
        switch m["type"] as? String {
        case "notify":
            guard iosAtLeast("16.4") else { return }
            let nav = (m["navigate"] as? String).flatMap(URL.init(string:))
            showBanner(title: m["title"] as? String ?? "", body: m["body"] as? String ?? "", navigate: nav)
        case "badge":
            guard iosAtLeast("16.4") else { return }
            setBadge(m["count"] as? Int ?? 0)
        case "overscroll":
            let x = (m["x"] as? NSNumber)?.doubleValue ?? 0, y = (m["y"] as? NSNumber)?.doubleValue ?? 0
            deviceView.screenHost.setOverscroll(CGPoint(x: x, y: y), background: NSColor(css: engine.facts.background) ?? .white)
        default: break
        }
    }

    func handle(ask m: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        let origin = m["origin"] as? String ?? currentOrigin ?? ""
        switch m["type"] as? String {
        case "permission":
            let kind = m["kind"] as? String ?? ""
            prompt(kind: kind, origin: origin) { answer, persist in
                if persist { PermissionStore.set(origin, kind, answer) }
                self.pushState()
                reply(answer, nil)
            }
        case "subscribe":
            let s = push.subscribe(origin: origin, scope: m["scope"] as? String ?? origin + "/", applicationServerKey: m["key"] as? String ?? "")
            reply(push.json(s), nil)
        case "getSubscription":
            reply(push.find(origin: origin, scope: m["scope"] as? String ?? origin + "/").map(push.json) ?? NSNull(), nil)
        case "unsubscribe":
            push.unsubscribe(origin: origin, scope: m["scope"] as? String ?? origin + "/")
            reply(true, nil)
        default:
            reply(nil, "unknown request")
        }
    }

    /// iOS-style permission alert. `done(answer, persist)`.
    private func prompt(kind: String, origin: String, done: @escaping (String, Bool) -> Void) {
        let a = NSAlert()
        a.alertStyle = .informational
        switch kind {
        case "geolocation":
            a.messageText = "Allow “\(appName)” to use your location?"
            a.informativeText = "\(origin) asks for your location. PWASim answers with Device › Location."
            a.addButton(withTitle: "Allow While Using App")
            a.addButton(withTitle: "Allow Once")
            a.addButton(withTitle: "Don’t Allow")
            a.show(on: window) { r in
                switch r {
                case .alertFirstButtonReturn: done("granted", true)
                case .alertSecondButtonReturn: done("granted", false)
                default: done("denied", true)
                }
            }
        default:
            a.messageText = "“\(appName)” Would Like to Send You Notifications"
            a.informativeText = "Notifications may include alerts, sounds and icon badges."
            a.addButton(withTitle: "Allow")
            a.addButton(withTitle: "Don’t Allow")
            a.show(on: window) { r in done(r == .alertFirstButtonReturn ? "granted" : "denied", true) }
        }
    }

    // MARK: push

    func handlePush(origin: String, data: Data) {
        guard iosAtLeast("16.4") else { NSLog("PWASim: push dropped, iOS %@ has no Web Push", iosVersion); return }
        guard PermissionStore.all["\(origin)|notifications"] == "granted" else { NSLog("PWASim: push dropped, notifications not allowed for %@", origin); return }
        if iosAtLeast("18.4"), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (obj["web_push"] as? Int) == 8030 {
            // Declarative Web Push: the system shows it, no service worker involved.
            let n = obj["notification"] as? [String: Any] ?? [:]
            showBanner(title: n["title"] as? String ?? "", body: n["body"] as? String ?? "",
                       navigate: (n["navigate"] as? String).flatMap(URL.init(string:)))
            if let b = obj["app_badge"] ?? n["app_badge"] { setBadge(Int("\(b)") ?? 0) }
            return
        }
        let text = String(data: data, encoding: .utf8) ?? "(\(data.count) bytes)"
        guard currentOrigin == origin else { NSLog("PWASim: push for %@ queued nowhere: another origin is open", origin); return }
        engine.deliverPush(text: text)
    }

    /// Menu: deliver a payload as if it came through the push service, to the page that's open.
    func sendTestPush() {
        guard let origin = currentOrigin else { return }
        let a = NSAlert()
        a.messageText = "Send a push to \(origin)"
        a.informativeText = iosAtLeast("18.4")
            ? "Declarative (iOS 18.4+) payloads are shown by PWASim. Anything else goes to the page as a `pwasim-push` event and to its service worker as a `{type: 'pwasim-push'}` message."
            : "iOS \(iosVersion) only has classic Web Push: the payload goes to the page as a `pwasim-push` event and to its service worker as a `{type: 'pwasim-push'}` message."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 150))
        let tv = NSTextView(frame: scroll.bounds)
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.string = """
        {
          "web_push": 8030,
          "notification": {
            "title": "\(appName)",
            "body": "Hello from PWASim",
            "navigate": "\(engine.webView.url?.absoluteString ?? origin + "/")"
          },
          "app_badge": "1"
        }
        """
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        a.accessoryView = scroll
        a.addButton(withTitle: "Send")
        a.addButton(withTitle: "Cancel")
        a.show(on: window) { r in
            guard r == .alertFirstButtonReturn else { return }
            self.handlePush(origin: origin, data: Data(tv.string.utf8))
        }
    }

    // MARK: banner + badge

    func showBanner(title: String, body: String, navigate: URL?) {
        guard let l = deviceView.layout else { return }
        banner?.removeFromSuperview()
        let tint = NSColor(css: engine.facts.themeColor) ?? .systemBlue
        let b = BannerView(app: appName, title: title, body: body, tint: tint, dark: darkAppearance)
        let w = min(l.screenRect.width - 16, 400)
        let h = b.layout(width: w)
        let top = max(l.insets.top, 8) + (l.statusBar == nil ? 0 : 2)
        b.frame = NSRect(x: l.screenRect.minX + (l.screenRect.width - w) / 2, y: l.screenRect.minY + top, width: w, height: h)
        b.onClick = { [weak self] in if let navigate { self?.open(navigate) } }
        deviceView.addSubview(b)
        banner = b
        b.show(for: 6)
    }

    func setBadge(_ count: Int) {
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : (count < 0 ? "●" : nil)
    }

    func resetPermissions() {
        PermissionStore.reset()
        push.removeAll()
        setBadge(0)
        pushState()
        reloadPressed()
    }
}

extension SimController {
    /// Develop › Run Posture Self-Test: walk every posture of the device through the real
    /// rotate/fold paths, pausing on each so the page (and a `?report=` test page) can measure it.
    func runSelfTest(pause: TimeInterval = 2.5, done: (() -> Void)? = nil) {
        var steps: [() -> Void] = []
        let screens = device.isFoldable ? [true, false] : [true]
        for (i, f) in screens.enumerated() {
            if i > 0 || folded != f { steps.append { [weak self] in self?.toggleFold() } }
            for _ in 0..<device.allowedPhysical.count { steps.append { [weak self] in self?.rotate(left: true) } }
        }
        // `-selfTestShots <folder>`: also save the device screen after each posture settles.
        let shots = UserDefaults.standard.string(forKey: "selfTestShots").map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true) }
        let shoot = { [weak self] in
            guard let self, let shots, let l = self.deviceView.layout else { return }
            let screen = self.device.isFoldable ? "-" + l.screen.label.lowercased().replacingOccurrences(of: " ", with: "-") : ""
            self.saveScreenshot(to: shots, named: "\(self.device.id)\(screen)-\(l.orientationType)-\(l.angle).png")
        }
        func next(_ k: Int) {
            shoot()
            guard k < steps.count else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { done?() }; return }
            steps[k]()
            DispatchQueue.main.asyncAfter(deadline: .now() + pause) { next(k + 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + pause) { next(0) }
    }
}
