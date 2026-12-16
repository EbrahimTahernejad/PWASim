import AppKit
import WebKit

// What each MCP tool does (names, schemas and descriptions: shared/mcp-tools.json; overview:
// docs/mcp.md). The Windows app has the same tools in windows/src/AgentTools.cs.

extension NSAlert {
    /// The alert on screen, so an agent can read and answer it like the user can.
    private(set) static weak var open: NSAlert?
    func show(on w: NSWindow, _ done: ((NSApplication.ModalResponse) -> Void)? = nil) {
        NSAlert.open = self
        beginSheetModal(for: w) { r in
            if NSAlert.open === self { NSAlert.open = nil }
            done?(r)
        }
    }
    var summary: String {
        let field = (accessoryView as? NSTextField)?.isEditable == true ? " It has a text field." : ""
        return "“\(messageText)” \(informativeText.isEmpty ? "" : informativeText + " ")Buttons: \(buttons.map(\.title).joined(separator: " | ")).\(field)"
    }
}

/// `callAsyncJavaScript` by its Objective-C name. The Swift version is a symbol inside WebKit.framework
/// that older engine builds lack, and dyld then refuses to start the app on them.
@objc private protocol AsyncScript {
    @objc(callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:)
    func call(_ body: String, arguments: [String: Any], frame: WKFrameInfo?, world: WKContentWorld, done: @escaping (Any?, Error?) -> Void)
}

/// WebKit's own "the page has handled the mouse events so far" (private, in `WKWebView (WKTesting)`).
@objc private protocol MouseQueue {
    @objc(_doAfterProcessingAllPendingMouseEvents:)
    func after(_ done: @escaping () -> Void)
}

/// WebKit fills in a mouse event's `buttons` from the real mouse. Someone clicking elsewhere while an
/// agent taps would turn its release into a move: no pointerup, and no pointerdown on the next tap.
/// During an agent's gesture, WebKit is told about the agent's button instead.
extension NSEvent {
    @MainActor fileprivate static var agentButtons: Int?
    @MainActor fileprivate static let answerForAgents: Void = {
        if let a = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons)),
           let b = class_getClassMethod(NSEvent.self, #selector(pwasimPressedMouseButtons)) { method_exchangeImplementations(a, b) }
    }()
    @objc fileprivate class func pwasimPressedMouseButtons() -> Int {
        let real = pwasimPressedMouseButtons()   // the original, once exchanged
        guard Thread.isMainThread else { return real }
        return MainActor.assumeIsolated { agentButtons } ?? real
    }
}

struct AgentError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

@MainActor
final class AgentController {
    private weak var sim: SimController!
    private let server = AgentServer()
    private var tail: Task<Void, Never>?
    private var lastCall = Date.distantPast
    private var client = ""
    private var evalCount = 0

    nonisolated init() {}

    var running: Bool { server.running }
    var problem: String? { server.problem }
    /// Shown in the window's subtitle while an agent is at work.
    var activeClient: String? { Date().timeIntervalSince(lastCall) < 60 ? client : nil }

    private struct Output { var text = ""; var image: Data?; var restarting = false }

    func attach(to sim: SimController) {
        self.sim = sim
        server.onCall = { [weak self] tool, args, client, reply in MainActor.assumeIsolated { self?.enqueue(tool, args, client, reply) } }
        start()
    }
    func start() { if AgentSocket.enabled { server.start() } }
    func stop() { server.stop() }

    /// One call at a time, in order, whoever sent it.
    private func enqueue(_ tool: String, _ args: [String: Any], _ who: String, _ reply: @escaping ([String: Any]) -> Void) {
        let before = tail
        tail = Task { @MainActor in
            await before?.value
            client = who; lastCall = Date()
            sim.updateSubtitle()
            DispatchQueue.main.asyncAfter(deadline: .now() + 61) { [weak self] in self?.sim?.updateSubtitle() }
            sim.engine.activateAgent()
            var r: [String: Any]
            do {
                let o = try await run(tool, args)
                var content: [[String: Any]] = []
                if let i = o.image { content.append(["type": "image", "data": i.base64EncodedString(), "mimeType": "image/png"]) }
                content.append(["type": "text", "text": o.text])
                r = ["content": content, "isError": false]
                if o.restarting { r["restarting"] = true }
            } catch { r = ["content": [["type": "text", "text": error.localizedDescription]], "isError": true] }
            lastCall = Date()
            reply(r)
        }
    }

    private func run(_ tool: String, _ a: [String: Any]) async throws -> Output {
        // A dialog stops the page, so most tools would only time out behind it.
        if let d = NSAlert.open, !["status", "answer_dialog", "screenshot", "console_logs", "network_requests"].contains(tool) {
            throw AgentError("A dialog is open: \(d.summary) Use answer_dialog first.")
        }
        switch tool {
        case "status": return Output(text: status())
        case "configure": return Output(text: try await configure(a))
        case "navigate": return Output(text: try await navigate(a))
        case "snapshot": return Output(text: try await snapshot(a))
        case "screenshot": return try await screenshot(a)
        case "tap": return Output(text: try await tap(a))
        case "swipe": return Output(text: try await swipe(a))
        case "type": return Output(text: try await type(a))
        case "press_key": return Output(text: try await pressKey(a))
        case "evaluate": return Output(text: try await evaluate(str(a, "script") ?? "", timeout: ms(a, "timeout_ms", 15000)))
        case "wait_for": return Output(text: try await waitFor(a))
        case "console_logs": return Output(text: consoleLogs(a))
        case "network_requests": return Output(text: networkRequests(a))
        case "check_pwa": return Output(text: try await checkPWA())
        case "storage": return Output(text: try await storage(a))
        case "send_push": return Output(text: try await sendPush(a))
        case "answer_dialog": return Output(text: try await answerDialog(a))
        case "set_engine": return try await setEngine(a)
        default: throw AgentError("Unknown tool: \(tool)")
        }
    }

    // MARK: arguments and waiting

    private func str(_ a: [String: Any], _ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    private func num(_ a: [String: Any], _ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
    private func flag(_ a: [String: Any], _ k: String) -> Bool? { (a[k] as? NSNumber)?.boolValue }
    private func ms(_ a: [String: Any], _ k: String, _ d: Double) -> Double { max(0, min(num(a, k) ?? d, 600_000)) / 1000 }
    private func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(max(0, s) * 1e9)) }
    private func wait(_ seconds: Double, until done: () -> Bool) async -> Bool {
        let end = Date() + seconds
        while !done() { if Date() > end { return false }; await pause(0.04) }
        return true
    }

    /// Runs an async function body in the page. Gives up early when a dialog stops the page.
    private func page(_ body: String, _ args: [String: Any] = [:], timeout: Double = 15) async throws -> Any? {
        var result: Result<Any?, Error>?
        unsafeBitCast(sim.engine.webView!, to: AsyncScript.self).call(body, arguments: args, frame: nil, world: .page) { v, e in
            result = e.map { .failure($0) } ?? .success(v is NSNull ? nil : v)
        }
        let end = Date() + timeout
        while result == nil {
            if let d = NSAlert.open { throw AgentError("The page is waiting on a dialog: \(d.summary) Use answer_dialog.") }
            if Date() > end { throw AgentError("The page didn't answer within \(Int(timeout)) s. Its script may be stuck or still loading.") }
            await pause(0.01)
        }
        return try result!.get()
    }

    /// Calls one of the page script's functions (shared/runtime/pwasim-agent.js).
    private func agent(_ fn: String, _ arg: [String: Any] = [:], timeout: Double = 15) async throws -> [String: Any] {
        let r: Any?
        do { r = try await page("return await window.__pwasimAgent[fn](arg)", ["fn": fn, "arg": arg], timeout: timeout) }
        catch let e as AgentError { throw e }
        catch { throw AgentError("The page can't be read: \(Self.reason(error))") }
        guard let s = r as? String, let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { throw AgentError("The page gave no answer.") }
        if let e = o["error"] as? String { throw AgentError(e) }
        return o
    }

    private static func reason(_ e: Error) -> String {
        let i = (e as NSError).userInfo
        return (i["WKJavaScriptExceptionMessage"] as? String) ?? e.localizedDescription
    }

    private var origin: CGPoint { sim.deviceView.webViewRect.origin }
    private var viewport: CGSize { sim.deviceView.webViewRect.size }
    private func fmt(_ v: Double) -> String { v == v.rounded() ? "\(Int(v))" : String(format: "%.1f", v) }

    // MARK: what happened as a result

    private struct Mark { let time = Date(); let url: String? }
    private func mark() -> Mark { Mark(url: sim.engine.webView.url?.absoluteString) }

    /// Waits for what an action set off, then says what the agent would otherwise have to ask for.
    private func aftermath(_ m: Mark, settle: Double = 0.35) async -> String {
        await pause(settle)
        if NSAlert.open == nil { _ = await wait(10) { !self.sim.engine.webView.isLoading || NSAlert.open != nil } }
        var out: [String] = []
        let now = sim.engine.webView.url?.absoluteString
        if now != m.url { out.append("The page is now \(now ?? "blank").") }
        if let e = sim.engine.loadError, now != m.url { out.append("It failed to load: \(e)") }
        if let d = NSAlert.open { out.append("A dialog opened: \(d.summary) Use answer_dialog.") }
        if let b = banner { out.append("Notification showing: \(b)") }
        let errors = entries(since: m.time).filter { $0.level == "error" }
        if !errors.isEmpty { out.append("Errors logged:\n" + errors.suffix(5).map { "  " + String($0.text.prefix(400)) }.joined(separator: "\n")) }
        return out.isEmpty ? "" : "\n" + out.joined(separator: "\n")
    }

    private var banner: String? {
        guard let b = sim.banner, b.superview != nil else { return nil }
        let r = b.frame.offsetBy(dx: -sim.layout.screenRect.minX, dy: -sim.layout.screenRect.minY)
        return "“\(b.title)” \(b.body) @\(fmt(r.minX)),\(fmt(r.minY)) \(fmt(r.width))×\(fmt(r.height)) (tap it at these points to open it)"
    }

    // MARK: status

    private func status() -> String {
        let l = sim.layout, e = sim.engine, f = e.facts
        var s: [String] = []
        s.append("PWASim \(MCPBridge.version) on macOS")
        let fold = sim.device.isFoldable ? ", \(sim.folded ? "folded (outer screen)" : "unfolded (inner screen)")" : ""
        s.append("Device: \(sim.device.name) [\(sim.device.id)]\(fold), \(l.orientationType), rotation \(sim.rotation) (allowed here: \(sim.allowedRotations.map(String.init).joined(separator: ", ")))")
        s.append("Screen: \(fmt(l.screenSize.width))×\(fmt(l.screenSize.height)) pt at \(fmt(sim.device.scale))x. Safe area: top \(fmt(l.insets.top)), right \(fmt(l.insets.right)), bottom \(fmt(l.insets.bottom)), left \(fmt(l.insets.left))")
        let w = sim.deviceView.webViewRect
        s.append("Web view: \(fmt(w.width))×\(fmt(w.height)) pt at \(fmt(w.minX)),\(fmt(w.minY)). Status bar style: \(f.statusBarStyle ?? "default")")
        s.append("Engine: \(sim.engines.subtitle), behaving as iOS \(sim.iosVersion)")
        s.append("Page: \(e.webView.url?.absoluteString ?? "none")\(f.title.isEmpty ? "" : " “\(f.title)”")\(e.webView.isLoading ? " (loading)" : "")")
        if let err = e.loadError { s.append("It failed to load: \(err)") }
        let p = PermissionStore.all, o = sim.currentOrigin ?? ""
        s.append("Dark mode \(sim.darkAppearance ? "on" : "off"), touch \(sim.touchEmulation ? "on" : "off"). Location: \(sim.location.map { "\($0.name) (\($0.lat), \($0.lon))" } ?? "none"). Permissions: notifications \(p["\(o)|notifications"] ?? "ask"), geolocation \(p["\(o)|geolocation"] ?? "ask")")
        if let d = NSAlert.open { s.append("Dialog open: \(d.summary)") }
        if sim.downloadSheet != nil { s.append("Downloading an engine; PWASim restarts on it when done.") }
        if let b = banner { s.append("Notification showing: \(b)") }
        let errors = entries(since: e.pageStart).filter { $0.level == "error" }.count
        if errors > 0 { s.append("\(errors) console error(s) on this page") }
        s.append("\nDevices: " + sim.catalog.devices.map { "\($0.id) (\($0.name)\($0.isFoldable ? ", foldable" : ""))" }.joined(separator: ", "))
        s.append("Engines: " + sim.engines.catalog.engines.compactMap { x -> String? in
            if x.isSystem { return x.id + " (this Mac's WebKit)" }
            if EngineBoot.isInstalled(revision: x.revision!) { return x.id + " (installed)" }
            return sim.engines.bestBuild(x) == nil ? nil : x.id + " (needs a download)"
        }.joined(separator: ", "))
        return s.joined(separator: "\n")
    }

    // MARK: configure

    private func still() async { _ = await wait(3) { !self.sim.animating } }

    private func configure(_ a: [String: Any]) async throws -> String {
        let m = mark()
        await still()
        var loads = false
        let before = sim.engine.settled
        if let id = str(a, "device") {
            guard sim.catalog.devices.contains(where: { $0.id == id }) else { throw AgentError("No device “\(id)”. Devices: \(sim.catalog.devices.map(\.id).joined(separator: ", "))") }
            if id != sim.device.id { sim.select(deviceID: id); loads = true }
        }
        if let f = flag(a, "folded") {
            guard sim.device.isFoldable else { throw AgentError("\(sim.device.name) doesn't fold.") }
            if f != sim.folded { sim.toggleFold(); await still() }
        }
        if let r = num(a, "rotation").map({ Int($0) }) {
            guard sim.allowedRotations.contains(r) else { throw AgentError("\(sim.device.name) can't take rotation \(r) here. Allowed: \(sim.allowedRotations.map(String.init).joined(separator: ", "))") }
            sim.turn(to: r); await still()
        } else if let o = str(a, "orientation"), !sim.layout.orientationType.hasPrefix(o) {
            let fits = sim.allowedRotations.first { Layout(device: sim.device, screenKey: sim.device.screenKey(folded: sim.folded), angle: sim.device.webAngle(physical: $0, folded: sim.folded)).orientationType.hasPrefix(o) }
            guard let r = fits else { throw AgentError("This screen has no \(o) position.") }
            sim.turn(to: r); await still()
        }
        if let v = flag(a, "dark_mode") { sim.darkAppearance = v }
        if let v = flag(a, "clean_status_bar") { sim.cleanStatusBar = v }
        if let v = flag(a, "show_safe_areas") { sim.showSafeAreas = v }
        if let v = flag(a, "touch"), v != sim.touchEmulation { sim.touchEmulation = v; sim.reloadPressed(); loads = true }
        if let l = a["location"] as? [String: Any] {
            if flag(l, "none") == true { sim.location = nil }
            else if let la = num(l, "latitude"), let lo = num(l, "longitude"), abs(la) <= 90, abs(lo) <= 180 { sim.location = SimLocation(name: "Custom", lat: la, lon: lo) }
            else { throw AgentError("location needs latitude (-90 to 90) and longitude (-180 to 180), or none.") }
        }
        if let p = a["permissions"] as? [String: Any] {
            guard let o = sim.currentOrigin else { throw AgentError("Permissions belong to a site: open an http or https page first.") }
            for k in ["notifications", "geolocation"] { if let v = str(p, k) { PermissionStore.set(o, k, v == "ask" ? nil : v) } }
            sim.pushState()
        }
        if loads { _ = await wait(15) { self.sim.engine.settled > before } }
        let after = await aftermath(m, settle: 0.5)
        return status().components(separatedBy: "\n\n")[0] + after
    }

    // MARK: pages

    private func navigate(_ a: [String: Any]) async throws -> String {
        let e = sim.engine, wv = e.webView!
        let before = e.settled, start = Date()
        if let u = str(a, "url") { sim.openTyped(u) } else {
            switch str(a, "action") {
            case "reload": e.reload(hard: false)
            case "hard_reload": e.reload(hard: true)
            case "back": guard wv.canGoBack else { throw AgentError("There is no page to go back to.") }; wv.goBack()
            case "forward": guard wv.canGoForward else { throw AgentError("There is no page to go forward to.") }; wv.goForward()
            default: throw AgentError("Give a url, or an action: reload, hard_reload, back or forward.")
            }
        }
        let timeout = ms(a, "timeout_ms", 30000)
        let ok = await wait(timeout) {
            // Moves within a page (a #hash, pushState history) never report a finished load.
            e.settled > before || NSAlert.open != nil || (!wv.isLoading && Date().timeIntervalSince(start) > 0.8)
        }
        let took = Int(Date().timeIntervalSince(start) * 1000)
        await pause(0.3)
        if let err = e.loadError { throw AgentError("Couldn't open \(str(a, "url") ?? "the page"): \(err)") }
        // macOS 26's WebKit does this for ports browsers block (9, 25, 6000…), without reporting an error.
        if let u = str(a, "url"), !u.hasPrefix("about:"), ok, !wv.isLoading, wv.url?.absoluteString ?? "about:blank" == "about:blank" {
            throw AgentError("Couldn't open \(u): WebKit showed an empty page instead and gave no reason. It does that for ports browsers block, such as 6000.")
        }
        let doc = e.requests.last { $0.url.components(separatedBy: "#")[0] == wv.url?.absoluteString.components(separatedBy: "#")[0] && $0.time >= start.addingTimeInterval(-0.01) }
        var s = ok ? "Opened \(wv.url?.absoluteString ?? "the page")" : "Still loading \(wv.url?.absoluteString ?? "the page") after \(Int(timeout)) s"
        // From the page itself: its report to the app (facts) can come later.
        if let t = wv.title, !t.isEmpty { s += " “\(t)”" }
        if let d = doc, d.status > 0 { s += ", HTTP \(d.status)" }
        s += ", \(took) ms."
        if let d = NSAlert.open { s += "\nA dialog opened: \(d.summary) Use answer_dialog." }
        let bad = entries(since: start).filter { $0.level == "error" }
        if !bad.isEmpty { s += "\n\(bad.count) error(s) logged:\n" + bad.suffix(5).map { "  " + String($0.text.prefix(400)) }.joined(separator: "\n") }
        let failed = e.requests.filter { $0.time >= start && isBad($0) }
        if !failed.isEmpty { s += "\n\(failed.count) request(s) failed:\n" + failed.suffix(5).map { "  " + line($0) }.joined(separator: "\n") }
        return s
    }

    private func snapshot(_ a: [String: Any]) async throws -> String {
        var q: [String: Any] = ["dx": origin.x, "dy": origin.y]
        if let s = str(a, "selector") { q["selector"] = s }
        if let v = flag(a, "interactive_only") { q["interactive"] = v }
        if let v = flag(a, "visible_only") { q["visible"] = v }
        if let v = num(a, "max_chars") { q["maxChars"] = v }
        let r = try await agent("snapshot", q)
        let at = r["scroll"] as? [NSNumber] ?? [0, 0], max = r["scrollable"] as? [NSNumber] ?? [0, 0]
        var s = "\(r["url"] ?? "") “\(r["title"] ?? "")”, scrolled \(at[1]) of \(max[1]) pt"
        if max[0].doubleValue > 0 { s += " (sideways \(at[0]) of \(max[0]))" }
        s += "\n\(r["text"] ?? "")"
        if let c = r["cut"] as? Int, c > 0 { s += "\n…\(c) more line(s) left out. Raise max_chars, or use selector, interactive_only or visible_only." }
        if let b = banner { s += "\nNotification showing: \(b)" }
        return s
    }

    private func screenshot(_ a: [String: Any]) async throws -> Output {
        await still()
        let full = flag(a, "full_resolution") ?? false, only = flag(a, "page_only") ?? false
        var got: (Data?, CGSize)?
        sim.captureScreen(outScale: full ? nil : 1, pageOnly: only) { got = ($0, $1) }
        _ = await wait(15) { got != nil }
        guard let (png, size) = got, let png else { throw AgentError("The screen couldn't be captured.") }
        var s = "\(sim.device.name), \(sim.layout.orientationType), \(Int(size.width))×\(Int(size.height)) px"
        s += full ? ". Divide positions by \(fmt(sim.device.scale)) for points." : ", 1 px = 1 pt."
        if only, origin != .zero { s += " Add \(fmt(origin.x)),\(fmt(origin.y)) to positions: the web view starts there." }
        if let b = banner { s += "\nA notification is showing but not in the picture: \(b)" }
        if let d = NSAlert.open { s += "\nA dialog is open but not in the picture: \(d.summary)" }
        return Output(text: s, image: png)
    }

    // MARK: touch

    private func mouse(_ t: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1) {
        let wv = sim.engine.webView!
        guard let w = wv.window, let e = NSEvent.mouseEvent(with: t, location: wv.convert(NSPoint(x: p.x, y: p.y), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: t == .leftMouseUp ? 0 : 1) else { return }
        switch t {
        case .leftMouseDown: wv.mouseDown(with: e)
        case .leftMouseUp: wv.mouseUp(with: e)
        default: wv.mouseDragged(with: e)
        }
    }

    /// Sends a mouse event and waits for the page to handle it. Without the wait, a page that is busy for
    /// a moment gets the whole gesture at once: a long press of 0 ms, a swipe that scrolls nothing.
    private func press(_ t: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1) async {
        _ = NSEvent.answerForAgents
        NSEvent.agentButtons = t == .leftMouseUp ? 0 : 1
        defer { if t == .leftMouseUp { NSEvent.agentButtons = nil } }
        mouse(t, p, clicks: clicks)
        let wv = sim.engine.webView!
        guard wv.responds(to: NSSelectorFromString("_doAfterProcessingAllPendingMouseEvents:")) else { return }
        var done = false
        unsafeBitCast(wv, to: MouseQueue.self).after { done = true }
        let end = Date() + 5
        // A dialog the event opened holds the page until it is answered.
        while !done, NSAlert.open == nil, Date() < end { await pause(0.002) }
    }

    /// A press point in page coordinates, from a ref, a selector, or screen x and y.
    private func target(_ a: [String: Any]) async throws -> (CGPoint, String) {
        if str(a, "ref") != nil || str(a, "selector") != nil {
            var q: [String: Any] = [:]
            if let r = str(a, "ref") { q["ref"] = r } else { q["selector"] = str(a, "selector")! }
            let r = try await agent("locate", q)
            guard let x = num(r, "x"), let y = num(r, "y") else { throw AgentError("The element has no position.") }
            if flag(r, "disabled") == true { throw AgentError("\(r["what"] ?? "It") is disabled.") }
            return (CGPoint(x: x, y: y), r["what"] as? String ?? "element")
        }
        guard let x = num(a, "x"), let y = num(a, "y") else { throw AgentError("Give a ref, a selector, or x and y.") }
        let p = CGPoint(x: x - origin.x, y: y - origin.y)
        guard CGRect(origin: .zero, size: viewport).contains(p) else {
            throw AgentError("\(fmt(x)),\(fmt(y)) is outside the page. The web view covers \(fmt(origin.x)),\(fmt(origin.y)) to \(fmt(origin.x + viewport.width)),\(fmt(origin.y + viewport.height)).")
        }
        let r = try await agent("at", timeout: 5, p)
        return (p, r["what"] as? String ?? "")
    }
    private func agent(_ fn: String, timeout: Double, _ p: CGPoint) async throws -> [String: Any] {
        let s = try await page("return window.__pwasimAgent[fn](x, y)", ["fn": fn, "x": p.x, "y": p.y], timeout: timeout) as? String ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]) ?? [:]
    }

    private func tap(_ a: [String: Any]) async throws -> String {
        let m = mark()
        if let x = num(a, "x"), let y = num(a, "y"), let b = sim.banner, b.superview != nil {
            let s = sim.layout.screenRect.origin
            if b.frame.contains(CGPoint(x: x + s.x, y: y + s.y)) { let t = b.title; b.tap(); return "Tapped the notification “\(t)”." + (await aftermath(m, settle: 0.6)) }
        }
        let (p, what) = try await target(a)
        let kind = str(a, "kind") ?? "tap"
        await press(.leftMouseDown, p)
        await pause(kind == "long_press" ? 0.6 : 0.05)
        await press(.leftMouseUp, p)
        if kind == "double_tap" { await pause(0.06); await press(.leftMouseDown, p, clicks: 2); await pause(0.05); await press(.leftMouseUp, p, clicks: 2) }
        let verb = ["double_tap": "Double-tapped", "long_press": "Long-pressed"][kind] ?? "Tapped"
        return "\(verb) \(what) at \(fmt((p.x + origin.x).rounded())),\(fmt((p.y + origin.y).rounded()))." + (await aftermath(m))
    }

    private func swipe(_ a: [String: Any]) async throws -> String {
        let m = mark()
        var from: CGPoint, to: CGPoint, what = ""
        let box = CGRect(origin: .zero, size: viewport).insetBy(dx: 4, dy: 4)
        func inside(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, box.minX), box.maxX), y: min(max(p.y, box.minY), box.maxY)) }
        func point(_ k: String) -> CGPoint? {
            guard let o = a[k] as? [String: Any], let x = num(o, "x"), let y = num(o, "y") else { return nil }
            return CGPoint(x: x - origin.x, y: y - origin.y)
        }
        if let f = point("from"), let t = point("to") { from = f; to = t } else {
            let dirs: [String: CGVector] = ["down": .init(dx: 0, dy: -1), "up": .init(dx: 0, dy: 1), "right": .init(dx: -1, dy: 0), "left": .init(dx: 1, dy: 0)]
            guard let d = str(a, "direction").flatMap({ dirs[$0] }) else { throw AgentError("Give a direction (up, down, left, right), or from and to.") }
            let side: CGFloat = d.dx == 0 ? viewport.height : viewport.width
            let distance: CGFloat = num(a, "distance").map { CGFloat($0) } ?? side * 0.6
            if str(a, "ref") != nil || str(a, "selector") != nil { (from, what) = try await target(a) }
            else { from = CGPoint(x: box.midX - d.dx * distance / 2, y: box.midY - d.dy * distance / 2) }
            from = inside(from)
            to = inside(CGPoint(x: from.x + d.dx * distance, y: from.y + d.dy * distance))
        }
        guard box.insetBy(dx: -4, dy: -4).contains(from) else { throw AgentError("The swipe starts outside the page.") }
        let was = try await agent("scrollers")
        let time = max(0.03, ms(a, "duration_ms", 250)), steps = max(3, Int(time / 0.016)), step = time / Double(steps)
        await press(.leftMouseDown, from)
        var next = Date() + step
        for i in 1...steps {
            await pause(next.timeIntervalSinceNow)
            next = max(next, Date() - step) + step   // after a stall, carry on at the same speed
            let k = Double(i) / Double(steps)
            await press(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * k, y: from.y + (to.y - from.y) * k))
        }
        await pause(ms(a, "hold_ms", 0))
        await press(.leftMouseUp, to)
        // Rest: two looks 150 ms apart that agree.
        var now = try await agent("scrollers")
        for _ in 0..<40 { await pause(0.15); let n = try await agent("scrollers"); let same = NSDictionary(dictionary: n).isEqual(to: now) && flag(n, "moving") != true; now = n; if same { break } }
        var moved: [String] = []
        for k in Set(was.keys).union(now.keys).sorted() {
            let o = was[k] as? [Any], n = now[k] as? [Any]
            func v(_ x: [Any]?, _ i: Int) -> Double { x.flatMap { $0.count > i ? ($0[i] as? NSNumber)?.doubleValue : nil } ?? 0 }
            guard v(o, 0) != v(n, 0) || v(o, 1) != v(n, 1) else { continue }
            let name = k == "page" ? "The page" : "\((n ?? o)?.last ?? k) [ref=\(k)]"
            if v(o, 1) != v(n, 1) { moved.append("\(name) scrolled from \(fmt(v(o, 1))) to \(fmt(v(n, 1))) pt.") }
            if v(o, 0) != v(n, 0) { moved.append("\(name) scrolled sideways from \(fmt(v(o, 0))) to \(fmt(v(n, 0))) pt.") }
        }
        let path = "\(fmt((from.x + origin.x).rounded())),\(fmt((from.y + origin.y).rounded())) to \(fmt((to.x + origin.x).rounded())),\(fmt((to.y + origin.y).rounded()))"
        return "Swiped \(what.isEmpty ? "" : "on \(what) ")from \(path). " + (moved.isEmpty ? "Nothing scrolled." : moved.joined(separator: " ")) + (await aftermath(m, settle: 0.1))
    }

    // MARK: keyboard

    private static let keys: [String: (String, UInt16)] = [
        "enter": ("\r", 36), "return": ("\r", 36), "tab": ("\t", 48), "escape": ("\u{1b}", 53), "backspace": ("\u{7f}", 51), "space": (" ", 49),
        "delete": ("\u{F728}", 117), "arrowleft": ("\u{F702}", 123), "arrowright": ("\u{F703}", 124), "arrowdown": ("\u{F701}", 125), "arrowup": ("\u{F700}", 126),
        "home": ("\u{F729}", 115), "end": ("\u{F72B}", 119), "pageup": ("\u{F72C}", 116), "pagedown": ("\u{F72D}", 121),
    ]
    // ANSI key codes, so shortcuts and `event.code` are right for letters and digits.
    private static let codes: [Character: UInt16] = Dictionary(uniqueKeysWithValues: zip("asdfhgzxcvbqweryt123465=97-80]ou[ip'lj;\\,/nm.`".map { $0 },
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 39, 37, 38, 41, 42, 43, 44, 45, 46, 47, 50] as [UInt16]))

    private func press(_ name: String) async throws {
        let wv = sim.engine.webView!
        wv.window?.makeFirstResponder(wv)
        var parts = name == "+" ? ["+"] : name.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        guard let last = parts.popLast() else { throw AgentError("Name a key, e.g. Enter.") }
        var mods: NSEvent.ModifierFlags = []
        for p in parts {
            switch p.lowercased() {
            case "shift": mods.insert(.shift)
            case "alt", "option": mods.insert(.option)
            case "control", "ctrl": mods.insert(.control)
            case "meta", "cmd", "command", "controlormeta": mods.insert(.command)
            default: throw AgentError("Unknown modifier “\(p)”. Use Shift, Alt, Control or Meta.")
            }
        }
        let chars: String, code: UInt16
        if let k = Self.keys[last.lowercased()] { (chars, code) = k } else if last.count == 1 {
            chars = mods.contains(.shift) ? last.uppercased() : last
            code = Self.codes[Character(last.lowercased())] ?? 0
        } else { throw AgentError("Unknown key “\(last)”. Use a single character or one of: Enter, Tab, Escape, Backspace, Delete, Space, Home, End, PageUp, PageDown, ArrowUp, ArrowDown, ArrowLeft, ArrowRight.") }
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: wv.window?.windowNumber ?? 0,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { continue }
            if t == .keyDown { if !(mods.contains(.command) && wv.performKeyEquivalent(with: e)) { wv.keyDown(with: e) } } else { wv.keyUp(with: e) }
            await pause(0.03)
        }
    }

    private func pressKey(_ a: [String: Any]) async throws -> String {
        let m = mark(), key = str(a, "key") ?? "", n = max(1, min(Int(num(a, "times") ?? 1), 100))
        for _ in 0..<n { try await press(key) }
        return "Pressed \(key)\(n > 1 ? " \(n) times" : "")." + (await aftermath(m, settle: 0.25))
    }

    private func type(_ a: [String: Any]) async throws -> String {
        let m = mark()
        guard let text = a["text"] as? String else { throw AgentError("Give the text to type.") }
        let append = flag(a, "append") ?? false
        var q: [String: Any] = ["text": text, "clear": !append]
        if let r = str(a, "ref") { q["ref"] = r } else if let s = str(a, "selector") { q["selector"] = s }
        // Scroll the field into view first, as iOS does when the keyboard comes up.
        if q["ref"] != nil || q["selector"] != nil { _ = try? await agent("locate", q) }
        let r = try await agent("focusField", q)
        let what = r["what"] as? String ?? "the field"
        var s: String
        if let done = r["done"] as? String { s = "\(what): \(done)." } else {
            let wv = sim.engine.webView!
            wv.window?.makeFirstResponder(wv)
            if text.isEmpty { if !append { try await press("Backspace") } }
            else if let c = wv as NSView as? NSTextInputClient { c.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            await pause(0.1)
            let v = try await agent("fieldValue")
            s = "Typed into \(what)." + ((v["value"] as? String).map { " It now has “\($0)”." } ?? "")
        }
        if flag(a, "submit") == true { try await press("Enter"); s += " Pressed Return." }
        return s + (await aftermath(m, settle: 0.25))
    }

    // MARK: script

    private func evaluate(_ script: String, timeout: Double) async throws -> String {
        var src = script.trimmingCharacters(in: .whitespacesAndNewlines)
        while src.hasSuffix(";") { src = String(src.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !src.isEmpty else { throw AgentError("Give a script.") }
        evalCount += 1
        let token = evalCount
        // Run-time errors come back as data. So a rejected call that never set `ran` didn't parse,
        // and it is safe to try it again as statements.
        func wrap(_ inner: String) -> String {
            "const __A = window.__pwasimAgent; __A.ran = \(token); try { const __v = await (\(inner)\n); return JSON.stringify({ ok: true, none: __v === undefined, text: __A.show(__v) }); } catch (__e) { return JSON.stringify({ ok: false, text: __e instanceof Error ? __A.errorText(__e) : __A.show(__e) }); }"
        }
        var raw: Any?, statements = false
        do { raw = try await page(wrap(src), timeout: timeout) } catch let e as AgentError { throw e } catch {
            let ran = (try? await page("return window.__pwasimAgent ? window.__pwasimAgent.ran : -1", timeout: 5) as? NSNumber)?.intValue
            if Self.reason(error).contains("no longer reachable") { throw AgentError("The script's promise never settles: nothing is left that could resolve it.") }
            if ran == token { throw AgentError("The page went away while the script ran: \(Self.reason(error))") }
            statements = true
            do { raw = try await page(wrap("(async () => {\n\(src)\n})()"), timeout: timeout) } catch let e as AgentError { throw e } catch { throw AgentError(Self.reason(error)) }
        }
        guard let s = raw as? String, let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { throw AgentError("The script gave no answer.") }
        let text = o["text"] as? String ?? ""
        if flag(o, "ok") != true { throw AgentError(text) }
        if statements, flag(o, "none") == true { return "Done, no value (use return to get one)." }
        return text.count > 50000 ? String(text.prefix(50000)) + "\n…\(text.count - 50000) more characters" : text
    }

    private func waitFor(_ a: [String: Any]) async throws -> String {
        let start = Date()
        func took() -> String { "\(Int(Date().timeIntervalSince(start) * 1000)) ms" }
        if a["time_ms"] != nil { await pause(min(ms(a, "time_ms", 0), 60)); return "Waited \(took())." + (await aftermath(Mark(url: sim.engine.webView.url?.absoluteString), settle: 0)) }
        let timeout = ms(a, "timeout_ms", 10000)
        let what: String, test: () async throws -> Bool
        if let e = str(a, "expression") {
            what = "the expression"
            test = { let r = try await self.evaluate("!!(\(e)\n)", timeout: timeout); return r == "true" }
        } else {
            var q: [String: Any] = [:]
            if let t = str(a, "text") { q["text"] = t; what = "“\(t)”" } else if let t = str(a, "text_gone") { q["gone"] = t; what = "“\(t)” to go" } else if let t = str(a, "selector") { q["selector"] = t; what = t }
            else { throw AgentError("Give text, text_gone, selector, expression or time_ms.") }
            test = { (try await self.agent("check", q)["ok"] as? Bool) ?? false }
        }
        var last: Error?
        repeat {
            do { if try await test() { return "Got \(what) after \(took())." }; last = nil } catch { last = error }   // the page may be between two loads
            await pause(0.1)
        } while Date().timeIntervalSince(start) < timeout
        throw AgentError("Waited \(took()) for \(what), which didn't happen." + (last.map { " Last error: \($0.localizedDescription)" } ?? ""))
    }

    // MARK: logs

    /// Console entries since a moment. WebKit's own feed adds what page script can't see (blocked
    /// loads, CORS and CSP messages, anything before the agent came); repeats are dropped.
    private func entries(since t: Date) -> [WebEngine.LogEntry] {
        let mine = sim.engine.logs.filter { $0.time >= t }
        let raw = sim.engine.rawLogs.filter { r in
            r.time >= t && !sim.engine.logs.contains { abs($0.time.timeIntervalSince(r.time)) < 3 && $0.text.range(of: r.text, options: .caseInsensitive) != nil }
        }
        return (mine + raw).sorted { $0.time < $1.time }
    }

    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()

    private func consoleLogs(_ a: [String: Any]) -> String {
        let rank = ["error": 0, "warning": 1, "browser": 1, "info": 2, "log": 2, "debug": 3]
        let max = rank[str(a, "level") ?? "debug"] ?? 3
        var l = entries(since: flag(a, "all_pages") == true ? .distantPast : sim.engine.pageStart).filter { (rank[$0.level] ?? 2) <= max }
        if let c = str(a, "contains") { l = l.filter { $0.text.localizedCaseInsensitiveContains(c) } }
        let total = l.count
        l = Array(l.suffix(Int(Swift.max(1, num(a, "limit") ?? 100))))
        if flag(a, "clear") == true { sim.engine.clearLogs() }
        if l.isEmpty { return "No messages." }
        return (total > l.count ? "Newest \(l.count) of \(total):\n" : "") + l.map { "\(Self.clock.string(from: $0.time)) [\($0.level)] \($0.text)\($0.source.isEmpty ? "" : " (\($0.source))")" }.joined(separator: "\n")
    }

    private func isBad(_ r: WebEngine.NetEntry) -> Bool { r.error != nil || r.status >= 400 }
    private static let types = ["manifest", "beacon", "csp-report", "document", "fetch", "font", "image", "media", "object", "other", "ping", "script", "stylesheet", "xhr", "xslt"]
    private func line(_ r: WebEngine.NetEntry) -> String {
        let t = Self.types.indices.contains(r.type) ? Self.types[r.type] : "other"
        let state = r.error.map { "failed: \($0)" } ?? (r.end == nil ? "pending" : "\(r.status)")
        let time = r.end.map { " \(Int($0.timeIntervalSince(r.time) * 1000)) ms" } ?? ""
        return "\(r.method) \(r.url) [\(t)] \(state)\(time)"
    }

    private func networkRequests(_ a: [String: Any]) -> String {
        var l = sim.engine.requests.filter { flag(a, "all_pages") == true || $0.time >= sim.engine.pageStart }
        if flag(a, "failed_only") == true { l = l.filter(isBad) }
        if let c = str(a, "contains") { l = l.filter { $0.url.localizedCaseInsensitiveContains(c) } }
        let total = l.count
        l = Array(l.suffix(Int(max(1, num(a, "limit") ?? 100))))
        if l.isEmpty { return "No requests." }
        return (total > l.count ? "Newest \(l.count) of \(total):\n" : "") + l.map { "\(Self.clock.string(from: $0.time)) \(line($0))" }.joined(separator: "\n")
    }

    // MARK: PWA check, storage, push, dialogs, engines

    private func checkPWA() async throws -> String {
        let l = sim.deviceView.layout ?? sim.layout, i = l.insets
        // The insets the page sees: 0 under an opaque status bar, because the web view starts below it.
        let opaque = origin != .zero || viewport != l.screenSize
        let ins: [String: Any] = ["top": opaque && l.statusBar?.edge == "top" ? 0 : i.top, "right": opaque && l.statusBar?.edge == "right" ? 0 : i.right,
                                  "bottom": i.bottom, "left": opaque && l.statusBar?.edge == "left" ? 0 : i.left]
        let r = try await agent("audit", ["insets": ins, "dx": origin.x, "dy": origin.y], timeout: 30)
        var items = r["items"] as? [[String: Any]] ?? []
        let errors = entries(since: sim.engine.pageStart).filter { $0.level == "error" }, bad = sim.engine.requests.filter { $0.time >= sim.engine.pageStart && isBad($0) }
        if !errors.isEmpty { items.append(["level": "warn", "what": "\(errors.count) console error(s)", "detail": errors.suffix(3).map { String($0.text.prefix(200)) }.joined(separator: "\n")]) }
        if !bad.isEmpty { items.append(["level": "warn", "what": "\(bad.count) failed request(s)", "detail": bad.suffix(5).map(line).joined(separator: "\n")]) }
        let order = ["fail", "warn", "info", "pass"]
        let count = { (k: String) in items.filter { $0["level"] as? String == k }.count }
        let body = order.flatMap { k in items.filter { $0["level"] as? String == k } }.map { it -> String in
            let d = (it["detail"] as? String ?? "").replacingOccurrences(of: "\n", with: "\n      ")
            return "\((it["level"] as? String ?? "").uppercased().padding(toLength: 5, withPad: " ", startingAt: 0)) \(it["what"] ?? "")" + (d.isEmpty ? "" : (d.contains("\n") ? "\n      " : ": ") + d)
        }
        return "\(sim.engine.webView.url?.absoluteString ?? "") on \(sim.device.name), \(l.orientationType): \(count("fail")) failed, \(count("warn")) warnings, \(count("pass")) passed\n" + body.joined(separator: "\n")
    }

    private func cookies() async -> [HTTPCookie] {
        guard let host = sim.engine.webView.url?.host else { return [] }
        var all: [HTTPCookie]?
        sim.engine.webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { all = $0 }
        _ = await wait(5) { all != nil }
        return (all ?? []).filter { c in let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain; return host == d || (c.domain.hasPrefix(".") && host.hasSuffix("." + d)) }
    }

    private func storage(_ a: [String: Any]) async throws -> String {
        guard sim.currentOrigin != nil else { throw AgentError("Open an http or https page first.") }
        if str(a, "action") == "clear" {
            let r = try await agent("clearStorage")
            let store = sim.engine.webView.configuration.websiteDataStore.httpCookieStore
            let c = await cookies()
            for k in c { await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in store.delete(k) { done.resume() } } }
            let before = sim.engine.settled
            sim.engine.reload(hard: true)
            _ = await wait(20) { self.sim.engine.settled > before }
            return "Cleared \(((r["done"] as? [String] ?? []) + ["\(c.count) cookie(s)"]).joined(separator: ", ")) for \(sim.currentOrigin ?? "the site"), and reloaded."
        }
        let r = try await agent("storage")
        var s = ["Origin \(r["origin"] ?? "")"]
        for (k, t) in [("local", "Local storage"), ("session", "Session storage")] {
            let d = r[k] as? [String: String] ?? [:]
            s.append("\(t):" + (d.isEmpty ? " empty" : "\n" + d.sorted { $0.key < $1.key }.map { "  \($0.key) = \($0.value)" }.joined(separator: "\n")))
        }
        let c = await cookies()
        // Page script can't read HttpOnly cookies, so their values stay hidden here too.
        s.append("Cookies:" + (c.isEmpty ? " none" : "\n" + c.map { "  \($0.name) = \($0.isHTTPOnly ? "(HttpOnly, hidden)" : String($0.value.prefix(300)))" }.joined(separator: "\n")))
        for (k, t) in [("workers", "Service workers"), ("caches", "Caches"), ("databases", "IndexedDB")] {
            let l = r[k] as? [String] ?? []
            s.append("\(t):" + (l.isEmpty ? " none" : "\n" + l.map { "  " + $0 }.joined(separator: "\n")))
        }
        return s.joined(separator: "\n")
    }

    private func sendPush(_ a: [String: Any]) async throws -> String {
        guard let o = sim.currentOrigin else { throw AgentError("Open an http or https page first.") }
        guard sim.iosAtLeast("16.4") else { throw AgentError("iOS \(sim.iosVersion) has no Web Push (16.4 and later).") }
        guard PermissionStore.all["\(o)|notifications"] == "granted" else { throw AgentError("Notifications aren't allowed for \(o). Let the page ask, or use configure with permissions.notifications = granted.") }
        let m = mark(), payload: Data
        if let d = str(a, "data") { payload = Data(d.utf8) } else {
            guard let t = str(a, "title") else { throw AgentError("Give a title, or data.") }
            guard sim.iosAtLeast("18.4") else { throw AgentError("iOS \(sim.iosVersion) has no declarative push (18.4 and later). Use data, which goes to the page and its service worker.") }
            var n: [String: Any] = ["title": t, "navigate": str(a, "navigate") ?? sim.engine.webView.url?.absoluteString ?? o + "/"]
            if let b = str(a, "body") { n["body"] = b }
            var p: [String: Any] = ["web_push": 8030, "notification": n]
            if let b = num(a, "badge") { p["app_badge"] = "\(Int(b))" }
            payload = try JSONSerialization.data(withJSONObject: p)
        }
        sim.handlePush(origin: o, data: payload)
        return "Delivered \(payload.count) bytes to \(o)." + (await aftermath(m, settle: 0.5))
    }

    private func answerDialog(_ a: [String: Any]) async throws -> String {
        guard let d = NSAlert.open else { throw AgentError("No dialog is open.") }
        let m = mark()
        let b: NSButton?
        if let t = str(a, "button") {
            let plain = { (s: String) in s.replacingOccurrences(of: "’", with: "'").lowercased() }
            b = d.buttons.first { plain($0.title) == plain(t) }
            if b == nil { throw AgentError("No button “\(t)”. Buttons: \(d.buttons.map(\.title).joined(separator: " | "))") }
        } else if let y = flag(a, "accept") { b = y ? d.buttons.first : d.buttons.last } else { throw AgentError("Give accept or button.") }
        if let t = a["text"] as? String {
            guard let f = d.accessoryView as? NSTextField else { throw AgentError("This dialog has no text field.") }
            f.stringValue = t
        }
        let title = b!.title
        b!.performClick(nil)
        _ = await wait(3) { NSAlert.open !== d }
        return "Pressed “\(title)”." + (await aftermath(m))
    }

    private func setEngine(_ a: [String: Any]) async throws -> Output {
        let id = str(a, "engine") ?? "", all = sim.engines.catalog.engines
        guard let e = all.first(where: { $0.id == id || $0.ios == id }) else { throw AgentError("No engine “\(id)”. Engines: \(all.map(\.id).joined(separator: ", "))") }
        if e.id == sim.engines.requestedID { return Output(text: "Already on \(e.label).") }
        if e.isSystem || EngineBoot.isInstalled(revision: e.revision!) {
            server.stop()   // the next call must reach the new process; this one keeps its connection
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.sim.relaunch(on: e) }
            return Output(text: "Restarting on \(e.label). The next call waits for it. Refs from before are gone.", restarting: true)
        }
        guard sim.engines.bestBuild(e) != nil else { throw AgentError("\(e.label) has no build for this Mac.") }
        sim.switchEngine(to: e)
        _ = await wait(10) { NSAlert.open != nil }
        return Output(text: "\(e.label) isn't installed. PWASim is asking: \(NSAlert.open?.summary ?? "") Check with the user, then use answer_dialog. After the download PWASim restarts on it; status shows the progress.", restarting: true)
    }
}
