import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    var sim: SimController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let catalog = CatalogLoader.load()
        sim = SimController(catalog: catalog)
        NSApp.mainMenu = buildMenu(catalog)
        // Started by an agent (`PWASim mcp`): show the window without taking the keyboard from the user.
        if UserDefaults.standard.bool(forKey: "agentLaunch") { sim.window.orderFront(nil) } else {
            sim.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        DispatchQueue.main.async { self.sim.checkEngineLoaded() }
        // `-screenshotTo <folder>`: save one screenshot 3 s after launch (for docs and checks).
        if let dir = UserDefaults.standard.string(forKey: "screenshotTo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.sim.saveScreenshot(to: URL(fileURLWithPath: dir, isDirectory: true), named: "shot.png") }
        }
        if let dir = UserDefaults.standard.string(forKey: "agentGuideShot") {
            MainActor.assumeIsolated { guide?.savePictures(to: URL(fileURLWithPath: dir)) }
            NSApp.terminate(nil)
        }
        // `PWASim -selfTest YES [-quitAfterSelfTest YES]` (launch arguments are read as defaults).
        if UserDefaults.standard.bool(forKey: "selfTest") {
            let pause = UserDefaults.standard.double(forKey: "selfTestPause")
            sim.runSelfTest(pause: pause > 0 ? pause : 2.5) { if UserDefaults.standard.bool(forKey: "quitAfterSelfTest") { NSApp.terminate(nil) } }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { sim?.agents.stop() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: menu

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command], tag: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.tag = tag
        return i
    }

    private func buildMenu(_ catalog: Catalog) -> NSMenu {
        let main = NSMenu()
        func top(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
            return m
        }

        _ = top("PWASim", [
            item("About PWASim", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Hide PWASim", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), ""),
            .separator(),
            item("Quit PWASim", #selector(NSApplication.terminate(_:)), "q"),
        ])

        _ = top("File", [
            item("Open Location…", #selector(openLocation(_:)), "l"),
            item("Open Test Page", #selector(openTestPage(_:)), "t", [.command, .shift]),
            .separator(),
            item("Reload", #selector(reload(_:)), "r"),
            item("Reload From Origin", #selector(hardReload(_:)), "r", [.command, .shift]),
            .separator(),
            item("Save Screenshot", #selector(screenshot(_:)), "s"),
            item("Clear URL History", #selector(clearHistory(_:))),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])

        _ = top("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])

        var deviceItems: [NSMenuItem] = []
        for (i, d) in catalog.devices.enumerated() {
            let it = item(d.name, #selector(selectDevice(_:)), i < 9 ? "\(i + 1)" : "", [.command, .option], tag: i)
            it.representedObject = d.id
            deviceItems.append(it)
        }
        deviceItems += [
            .separator(),
            item("Rotate Left", #selector(rotateLeft(_:)), String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))),
            item("Rotate Right", #selector(rotateRight(_:)), String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))),
            item("Unfold", #selector(toggleFold(_:)), "f", [.command, .shift]),
            .separator(),
            item("Dark Appearance", #selector(toggleAppearance(_:)), "a", [.command, .shift]),
            item("Touch Emulation", #selector(toggleTouch(_:))),
            item("Clean Status Bar (9:41)", #selector(toggleClean(_:))),
            item("Show Safe Areas", #selector(toggleSafeAreas(_:)), "s", [.command, .shift]),
            .separator(),
            locationItem(),
            item("Send Test Push…", #selector(sendPush(_:)), "p", [.command, .shift]),
            item("Clear Badge", #selector(clearBadge(_:))),
            item("Reset Permissions and Push Subscriptions", #selector(resetPermissions(_:))),
        ]
        _ = top("Device", deviceItems)

        var engineItems: [NSMenuItem] = []
        for (i, e) in sim.engines.catalog.engines.enumerated() {
            let it = item(engineTitle(e), #selector(selectEngine(_:)), tag: i)
            it.representedObject = e.id
            it.toolTip = e.landmark
            engineItems.append(it)
            if e.isSystem { engineItems.append(.separator()) }
        }
        engineItems += [
            .separator(),
            item("Show Engines in Finder", #selector(showEngines(_:))),
            item("Remove Downloaded Engines…", #selector(removeEngines(_:))),
        ]
        _ = top("Engine", engineItems)

        _ = top("Develop", [
            item("Show Web Inspector", #selector(inspector(_:)), "i", [.command, .option]),
            item("Run Posture Self-Test", #selector(selfTest(_:))),
            .separator(),
            item("Allow AI Agents (MCP)", #selector(toggleAgents(_:))),
            item("Connect an AI Agent…", #selector(agentGuide(_:))),
        ])

        _ = top("Window", [
            item("Physical Size", #selector(zoomMode(_:)), "1", tag: 0),
            item("Point Accurate", #selector(zoomMode(_:)), "2", tag: 1),
            item("Pixel Accurate", #selector(zoomMode(_:)), "3", tag: 2),
            item("Fit Screen", #selector(zoomMode(_:)), "4", tag: 3),
            .separator(),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ])

        NSApp.helpMenu = top("Help", [
            item("Connect an AI Agent…", #selector(agentGuide(_:))),
            item("PWASim on GitHub", #selector(readme(_:))),
        ])
        return main
    }

    private func engineTitle(_ e: EngineSpec) -> String {
        if e.isSystem { return "System WebKit (\(Bundle(path: "/System/Library/Frameworks/WebKit.framework")?.infoDictionary?["CFBundleVersion"] as? String ?? "macOS"))" }
        let rev = e.revision!
        let state = EngineBoot.isInstalled(revision: rev) ? "" : (sim.engines.bestBuild(e) == nil ? " — no build for this Mac" : " — download")
        return "\(e.label)  ·  WebKit r\(rev)\(state)"
    }

    private func locationItem() -> NSMenuItem {
        let m = NSMenu(title: "Location")
        m.addItem(item("None", #selector(setLocation(_:)), tag: -1))
        m.addItem(.separator())
        for (i, p) in SimLocation.presets.enumerated() { m.addItem(item(p.name, #selector(setLocation(_:)), tag: i)) }
        m.addItem(.separator())
        m.addItem(item("Custom Location…", #selector(customLocation(_:))))
        let host = NSMenuItem(title: "Location", action: nil, keyEquivalent: "")
        host.submenu = m
        return host
    }

    // MARK: actions

    @objc func selectEngine(_ s: NSMenuItem) {
        guard let id = s.representedObject as? String, let e = sim.engines.catalog.engines.first(where: { $0.id == id }) else { return }
        sim.switchEngine(to: e)
    }
    @objc func showEngines(_ s: Any?) {
        try? FileManager.default.createDirectory(at: EngineBoot.root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(EngineBoot.root)
    }
    @objc func removeEngines(_ s: Any?) {
        let a = NSAlert()
        a.messageText = "Remove all downloaded WebKit engines?"
        a.informativeText = "They are moved to the Trash from \(EngineBoot.root.path). PWASim switches back to the system WebKit."
        a.addButton(withTitle: "Move to Trash"); a.addButton(withTitle: "Cancel")
        a.show(on: sim.window) { r in
            guard r == .alertFirstButtonReturn else { return }
            for e in self.sim.engines.catalog.engines where !e.isSystem {
                if let rev = e.revision, EngineBoot.isInstalled(revision: rev) {
                    try? FileManager.default.trashItem(at: EngineBoot.directory(revision: rev), resultingItemURL: nil)
                }
            }
            UserDefaults.standard.set("system", forKey: EngineBoot.defaultsKey)
            if !self.sim.engines.active.isSystem { self.sim.switchEngine(to: self.sim.engines.catalog.engines[0]) }
        }
    }
    @objc func setLocation(_ s: NSMenuItem) { sim.location = s.tag >= 0 ? SimLocation.presets[s.tag] : nil }
    @objc func customLocation(_ s: Any?) {
        let a = NSAlert()
        a.messageText = "Custom Location"
        a.informativeText = "Latitude and longitude in decimal degrees."
        let lat = NSTextField(frame: NSRect(x: 0, y: 30, width: 220, height: 24)), lon = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        lat.placeholderString = "Latitude (35.6997)"; lon.placeholderString = "Longitude (51.3380)"
        if let l = sim.location { lat.stringValue = "\(l.lat)"; lon.stringValue = "\(l.lon)" }
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 54)); v.addSubview(lat); v.addSubview(lon)
        a.accessoryView = v
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.show(on: sim.window) { r in
            guard r == .alertFirstButtonReturn, let la = Double(lat.stringValue), let lo = Double(lon.stringValue),
                  abs(la) <= 90, abs(lo) <= 180 else { return }
            self.sim.location = SimLocation(name: "Custom", lat: la, lon: lo)
        }
    }
    @objc func sendPush(_ s: Any?) { sim.sendTestPush() }
    @objc func selfTest(_ s: Any?) { sim.runSelfTest() }
    @objc func toggleAgents(_ s: Any?) {
        AgentSocket.enabled.toggle()
        MainActor.assumeIsolated { AgentSocket.enabled ? sim.agents.start() : sim.agents.stop() }
    }
    @MainActor private lazy var guide = AgentGuideWindow(agents: sim.agents)
    @MainActor @objc func agentGuide(_ s: Any?) { guide?.show() }
    @objc func readme(_ s: Any?) { NSWorkspace.shared.open(URL(string: "https://github.com/EbrahimTahernejad/PWASim#readme")!) }
    @objc func clearBadge(_ s: Any?) { sim.setBadge(0) }
    @objc func resetPermissions(_ s: Any?) { sim.resetPermissions() }

    @objc func openLocation(_ s: Any?) { sim.focusURL() }
    @objc func openTestPage(_ s: Any?) { sim.open(sim.push.testPageURL) }
    @objc func reload(_ s: Any?) { sim.reloadPressed() }
    @objc func hardReload(_ s: Any?) { sim.hardReload() }
    @objc func screenshot(_ s: Any?) { sim.saveScreenshot() }
    @objc func clearHistory(_ s: Any?) { sim.clearHistory() }
    @objc func selectDevice(_ s: NSMenuItem) { if let id = s.representedObject as? String { sim.select(deviceID: id) } }
    @objc func rotateLeft(_ s: Any?) { sim.rotate(left: true) }
    @objc func rotateRight(_ s: Any?) { sim.rotate(left: false) }
    @objc func toggleFold(_ s: Any?) { sim.toggleFold() }
    @objc func toggleAppearance(_ s: Any?) { sim.darkAppearance.toggle() }
    @objc func toggleTouch(_ s: Any?) { sim.touchEmulation.toggle(); sim.reloadPressed() }
    @objc func toggleClean(_ s: Any?) { sim.cleanStatusBar.toggle() }
    @objc func toggleSafeAreas(_ s: Any?) { sim.showSafeAreas.toggle() }
    @objc func inspector(_ s: Any?) { sim.engine.showInspector() }
    @objc func zoomMode(_ s: NSMenuItem) { sim.setZoom([.physical, .point, .pixel, .fit][s.tag]) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let sim else { return true }
        switch item.action {
        case #selector(toggleFold(_:)):
            item.title = sim.folded ? "Unfold" : "Fold"
            return sim.device.isFoldable
        case #selector(selectDevice(_:)): item.state = (item.representedObject as? String) == sim.device.id ? .on : .off
        case #selector(toggleAgents(_:)):
            item.state = AgentSocket.enabled ? (sim.agents.running ? .on : .mixed) : .off
            item.toolTip = sim.agents.problem.map { "Not available: \($0)." }
        case #selector(toggleAppearance(_:)): item.state = sim.darkAppearance ? .on : .off
        case #selector(toggleTouch(_:)): item.state = sim.touchEmulation ? .on : .off
        case #selector(toggleClean(_:)): item.state = sim.cleanStatusBar ? .on : .off
        case #selector(toggleSafeAreas(_:)): item.state = sim.showSafeAreas ? .on : .off
        case #selector(selectEngine(_:)):
            item.state = (item.representedObject as? String) == sim.engines.requestedID ? .on : .off
            if let e = sim.engines.catalog.engines.first(where: { $0.id == item.representedObject as? String }) {
                item.title = engineTitle(e)
                return e.isSystem || EngineBoot.isInstalled(revision: e.revision!) || sim.engines.bestBuild(e) != nil
            }
        case #selector(setLocation(_:)):
            item.state = item.tag < 0 ? (sim.location == nil ? .on : .off) : (sim.location == SimLocation.presets[item.tag] ? .on : .off)
        case #selector(customLocation(_:)): item.state = sim.location?.name == "Custom" ? .on : .off
        case #selector(sendPush(_:)): return sim.currentOrigin != nil
        case #selector(zoomMode(_:)): item.state = [ZoomMode.physical, .point, .pixel, .fit][item.tag] == sim.zoomMode ? .on : .off
        default: break
        }
        return true
    }
}
