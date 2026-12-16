import AppKit
import WebKit

/// Facts the page reports about itself (meta tags, background), used for the chrome.
struct PageFacts: Equatable {
    var statusBarStyle: String?
    var themeColor: String?
    var background: String?
    var viewportFitCover = false
    var title = ""
}

/// The state the page must believe in, pushed to the injected runtime.
struct PageState: Equatable {
    var insets = EdgeInsets()
    var type = "portrait-primary"
    var angle = 0
    var windowOrientation = 0
    var screen: [Double] = [390, 844]
    var platform = "iPhone"
    var maxTouchPoints = 5
    var touch = true
    var ios = "27.2"
    var location: SimLocation?
    var permissions: [String: String] = [:]
    var svi = 0.0

    var json: String {
        let obj: [String: Any] = [
            "insets": ["top": insets.top, "right": insets.right, "bottom": insets.bottom, "left": insets.left],
            "type": type, "angle": angle, "wo": windowOrientation, "screen": screen,
            "platform": platform, "maxTouchPoints": maxTouchPoints, "touch": touch,
            "ios": ios, "location": location?.json ?? NSNull(), "permissions": permissions, "svi": svi,
        ]
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }
}

/// WebKit SPI used through the Objective-C runtime. Each one is checked with
/// `responds(to:)` first, so a WebKit that drops one degrades instead of crashing.
/// See docs/webkit-apis.md for what each does and how it was verified.
enum WebKitSPI {
    private typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
    private typealias SetDouble = @convention(c) (AnyObject, Selector, Double) -> Void
    private typealias MakeManifest = @convention(c) (AnyObject, Selector, NSData, NSURL?, NSURL?) -> AnyObject?

    @discardableResult
    static func setBool(_ obj: AnyObject, _ name: String, _ v: Bool) -> Bool {
        let sel = Selector((name))
        guard obj.responds(to: sel) else { return false }
        unsafeBitCast(obj.method(for: sel), to: SetBool.self)(obj, sel, v)
        return true
    }

    @discardableResult
    static func setDouble(_ obj: AnyObject, _ name: String, _ v: Double) -> Bool {
        let sel = Selector((name))
        guard obj.responds(to: sel) else { return false }
        unsafeBitCast(obj.method(for: sel), to: SetDouble.self)(obj, sel, v)
        return true
    }

    /// `_WKApplicationManifest` with `display: standalone`, so `(display-mode: standalone)` matches.
    static func standaloneManifest(startURL: URL) -> AnyObject? {
        guard let cls = NSClassFromString("_WKApplicationManifest") as? NSObject.Type else { return nil }
        let sel = Selector(("initWithJSONData:manifestURL:documentURL:"))
        guard let alloc = cls.perform(Selector(("alloc")))?.takeUnretainedValue(), alloc.responds(to: sel) else { return nil }
        let json: [String: Any] = ["name": "PWASim", "display": "standalone", "start_url": startURL.absoluteString]
        let data = try! JSONSerialization.data(withJSONObject: json) as NSData
        let manifestURL = URL(string: "manifest.webmanifest", relativeTo: startURL)?.absoluteURL
        return unsafeBitCast(alloc.method(for: sel), to: MakeManifest.self)(alloc, sel, data, manifestURL as NSURL?, startURL as NSURL)
    }
}

final class WebEngine: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate {
    private(set) var webView: WKWebView!
    private let runtimeSource: String
    private let apisSource: String
    private var state = PageState()
    private var deviceScale = 3.0
    private var userAgent = ""
    private var smallViewportInset = 0.0

    var onFacts: ((PageFacts) -> Void)?
    var onNavigation: ((URL?, String) -> Void)?
    var onLoadingChanged: ((Bool) -> Void)?
    /// `notify` and `badge` messages from the API runtime.
    var onMessage: (([String: Any]) -> Void)?
    /// Requests that need an answer: permission prompts, push subscriptions.
    var onAsk: (([String: Any], @escaping (Any?, String?) -> Void) -> Void)?
    private(set) var facts = PageFacts()
    private(set) var spiStatus: [String: Bool] = [:]
    private var lastURL: URL?

    // What agents read (AgentTools.swift, docs/mcp.md).
    struct LogEntry { let time: Date, level: String, text: String, source: String }
    struct NetEntry { let id: UInt64, time: Date, method: String, url: String, type: Int; var status = 0, error: String?, end: Date? }
    private(set) var logs: [LogEntry] = []       // from the agent script's console capture
    private(set) var rawLogs: [LogEntry] = []    // from WebKit itself: first argument only, no level
    private(set) var requests: [NetEntry] = []
    private(set) var pageStart = Date.distantPast   // when the current page's navigation began
    private var navigationStart = Date.distantPast
    private(set) var settled = 0                 // navigations that finished or failed
    private(set) var loadError: String?
    private var errorPage: WKNavigation?         // our page about loadError: loading it doesn't clear the error
    private(set) var agentActive = false
    private lazy var agentSource = Resources.url("pwasim-agent", "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    override init() {
        let url = Resources.url("pwasim-runtime", "js")
        runtimeSource = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        apisSource = Resources.url("pwasim-apis", "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        super.init()
        makeWebView(startURL: URL(string: "about:blank")!)
    }

    /// The manifest SPI lives on the configuration, so it is fixed when the view is created.
    private func makeWebView(startURL: URL) {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        spiStatus["WKPreferences._setStandalone:"] = WebKitSPI.setBool(cfg.preferences, "_setStandalone:", true)
        if let manifest = WebKitSPI.standaloneManifest(startURL: startURL) {
            let sel = Selector(("_setApplicationManifest:"))
            if cfg.responds(to: sel) { cfg.perform(sel, with: manifest); spiStatus["WKWebViewConfiguration._setApplicationManifest:"] = true }
        } else { spiStatus["WKWebViewConfiguration._setApplicationManifest:"] = false }
        cfg.preferences.isElementFullscreenEnabled = false
        spiStatus["WKWebViewConfiguration._setShouldSendConsoleLogsToUIProcessForTesting:"] = WebKitSPI.setBool(cfg, "_setShouldSendConsoleLogsToUIProcessForTesting:", true)
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        let ucc = cfg.userContentController
        ucc.add(self, name: "pwasim")
        ucc.addScriptMessageHandler(self, contentWorld: .page, name: "pwasimFetch")
        ucc.addScriptMessageHandler(self, contentWorld: .page, name: "pwasimAsk")
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isInspectable = true
        wv.allowsBackForwardNavigationGestures = false   // installed web apps have no back swipe
        wv.allowsMagnification = false
        wv.underPageBackgroundColor = .black
        webView = wv
        let loads = Selector(("_setResourceLoadDelegate:"))
        spiStatus["WKWebView._setResourceLoadDelegate:"] = wv.responds(to: loads)
        if wv.responds(to: loads) { wv.perform(loads, with: self) }
        installScripts()
    }

    private func installScripts() {
        let ucc = webView.configuration.userContentController
        ucc.removeAllUserScripts()
        let initial = "window.__pwasimInitial = \(state.json);"
        ucc.addUserScript(WKUserScript(source: initial + "\n" + runtimeSource + "\n" + apisSource + (agentActive ? "\n" + agentBoot : ""), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    // MARK: agents

    private var agentBoot: String { "if (!window.__pwasimAgent) {\n\(agentSource)\nwindow.__pwasimAgent.capture(); }" }

    /// The first tool call: put the agent script in this page and every later one, and keep the page
    /// running at full speed while its window is covered.
    func activateAgent() {
        guard !agentActive else { return }
        agentActive = true
        installScripts()
        webView.evaluateJavaScript(agentBoot + "; 1", completionHandler: nil)
        WebKitSPI.setBool(webView, "_setWindowOcclusionDetectionEnabled:", false)
    }

    func clearLogs() { logs = []; rawLogs = [] }

    @objc(_webView:didReceiveConsoleLogForTesting:)
    func consoleLog(_ webView: WKWebView, text: NSString) {
        rawLogs.append(LogEntry(time: Date(), level: "browser", text: text as String, source: ""))
        if rawLogs.count > 1000 { rawLogs.removeFirst(200) }
    }

    // _WKResourceLoadDelegate (SPI): every request the page makes.
    @objc(webView:resourceLoad:didSendRequest:)
    func resourceSent(_ webView: WKWebView, load: NSObject, request: NSURLRequest) {
        guard let id = (load.value(forKey: "resourceLoadID") as? NSNumber)?.uint64Value else { return }
        if let i = requests.lastIndex(where: { $0.id == id && $0.end == nil }) { requests[i].end = Date() }   // a redirect's next leg
        let type = (load.value(forKey: "resourceType") as? NSNumber)?.intValue ?? -1
        requests.append(NetEntry(id: id, time: Date(), method: request.httpMethod ?? "GET", url: request.url?.absoluteString ?? "", type: type))
        if requests.count > 1000 { requests.removeFirst(200) }
    }
    @objc(webView:resourceLoad:didReceiveResponse:)
    func resourceResponse(_ webView: WKWebView, load: NSObject, response: URLResponse) {
        guard let id = (load.value(forKey: "resourceLoadID") as? NSNumber)?.uint64Value, let i = requests.lastIndex(where: { $0.id == id }) else { return }
        requests[i].status = (response as? HTTPURLResponse)?.statusCode ?? 200
    }
    @objc(webView:resourceLoad:didCompleteWithError:response:)
    func resourceDone(_ webView: WKWebView, load: NSObject, error: NSError?, response: URLResponse?) {
        guard let id = (load.value(forKey: "resourceLoadID") as? NSNumber)?.uint64Value, let i = requests.lastIndex(where: { $0.id == id }) else { return }
        requests[i].end = Date()
        requests[i].error = error?.localizedDescription
        if requests[i].status == 0, let h = response as? HTTPURLResponse { requests[i].status = h.statusCode }
    }

    // MARK: device + state

    func configure(device: Device, smallViewportInset: Double, ios: String) {
        deviceScale = device.scale
        userAgent = Self.userAgent(device.userAgent, ios: ios)
        self.smallViewportInset = smallViewportInset
        webView.customUserAgent = userAgent
        spiStatus["WKWebView._setOverrideDeviceScaleFactor:"] = WebKitSPI.setDouble(webView, "_setOverrideDeviceScaleFactor:", device.scale)
        applyViewportInsets()
    }

    /// iOS standalone web apps report a small viewport (svh, documentElement.clientHeight)
    /// `smallViewportInset` points shorter than the large one (measured: 21 on the Duo).
    private func applyViewportInsets() {
        webView.setMinimumViewportInset(NSEdgeInsetsZero,
                                        maximumViewportInset: NSEdgeInsets(top: 0, left: 0, bottom: smallViewportInset, right: 0))
    }

    func push(_ next: PageState) {
        guard next != state else { return }
        state = next
        installScripts()   // a reload starts from the right state
        let js = next.json
        webView.evaluateJavaScript("window.__pwasim && window.__pwasim.update(\(js)); window.__pwasimApis && window.__pwasimApis.update(\(js))", completionHandler: nil)
    }

    /// A classic (service-worker) push PWASim received: handed to the page and its controlling worker.
    func deliverPush(text: String) {
        let s = String(data: try! JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed]), encoding: .utf8)!
        webView.evaluateJavaScript("window.__pwasimApis && window.__pwasimApis.push(\(s)[0])", completionHandler: nil)
    }

    /// The device's measured UA with the chosen iOS version. Safari froze the OS token at 18_x
    /// from iOS 26 on (measured: iOS 27 reports "iPhone OS 18_7"); older versions report their own.
    static func userAgent(_ measured: String, ios: String) -> String {
        let parts = ios.split(separator: ".").map(String.init)
        let major = Int(parts.first ?? "") ?? 27
        let minor = parts.count > 1 ? parts[1] : "0"
        var ua = measured.replacingOccurrences(of: #"Version/[0-9.]+"#, with: "Version/\(major).\(minor)", options: .regularExpression)
        if major < 26 {
            ua = ua.replacingOccurrences(of: #"iPhone OS [0-9_]+"#, with: "iPhone OS \(major)_\(minor)", options: .regularExpression)
        }
        return ua
    }

    // MARK: loading

    func load(_ url: URL) {
        lastURL = url
        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func reload(hard: Bool) {
        if hard { webView.reloadFromOrigin() } else if webView.url != nil { webView.reload() } else if let u = lastURL { load(u) }
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if body["type"] as? String == "agentLog" {
            logs.append(LogEntry(time: Date(), level: body["level"] as? String ?? "log", text: body["text"] as? String ?? "", source: body["source"] as? String ?? ""))
            if logs.count > 1000 { logs.removeFirst(200) }
            return
        }
        if body["type"] as? String != "page" { onMessage?(body); return }
        guard message.frameInfo.isMainFrame else { return }
        var f = PageFacts()
        f.statusBarStyle = body["statusBarStyle"] as? String
        f.themeColor = body["themeColor"] as? String
        f.background = body["background"] as? String
        f.viewportFitCover = body["viewportFitCover"] as? Bool ?? false
        f.title = body["title"] as? String ?? ""
        if f != facts { facts = f; onFacts?(f) }
    }

    /// Cross-origin stylesheets the runtime cannot read: fetched here, outside CORS, to rewrite env().
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        if message.name == "pwasimAsk" {
            guard let body = message.body as? [String: Any], let onAsk else { replyHandler(nil, "unavailable"); return }
            onAsk(body, replyHandler)
            return
        }
        guard let s = message.body as? String, let url = URL(string: s), ["http", "https"].contains(url.scheme ?? "") else {
            replyHandler(nil, "bad url"); return
        }
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let text = data.flatMap { String(data: $0, encoding: .utf8) }
            DispatchQueue.main.async { replyHandler(text, nil) }
        }.resume()
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        facts = PageFacts()
        navigationStart = Date()
        if errorPage == nil || navigation !== errorPage { loadError = nil }
        onLoadingChanged?(true)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageStart = navigationStart
        onNavigation?(webView.url, webView.title ?? "")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        settled += 1
        onLoadingChanged?(false)
        onNavigation?(webView.url, webView.title ?? "")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        settled += 1
        onLoadingChanged?(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onLoadingChanged?(false)
        let e = error as NSError
        if e.code == NSURLErrorCancelled { return }
        loadError = e.localizedDescription
        settled += 1
        let html = """
        <!doctype html><meta name=viewport content="width=device-width,viewport-fit=cover">
        <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
        <body style="margin:0;height:100vh;display:grid;place-items:center;background:#1c1c1e;color:#f2f2f7;
        font:15px -apple-system,system-ui;text-align:center;padding:env(safe-area-inset-top) 24px 0">
        <div><div style="font-size:17px;font-weight:600;margin-bottom:6px">Can't open the page</div>
        <div style="opacity:.7">\(e.localizedDescription.replacingOccurrences(of: "<", with: "&lt;"))</div></div>
        """
        errorPage = webView.loadHTMLString(html, baseURL: e.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    // MARK: WKUIDelegate

    /// A standalone app has one window: target=_blank and window.open go to the default browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert(); a.messageText = frame.request.url?.host ?? "Alert"; a.informativeText = message
        a.addButton(withTitle: "OK")
        present(a) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert(); a.messageText = frame.request.url?.host ?? "Confirm"; a.informativeText = message
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        present(a) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = NSAlert(); a.messageText = frame.request.url?.host ?? "Prompt"; a.informativeText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); field.stringValue = defaultText ?? ""
        a.accessoryView = field
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        present(a) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    private func present(_ alert: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void) {
        if let w = webView.window { alert.show(on: w, done) } else { done(alert.runModal()) }
    }

    func showInspector() {
        guard let inspector = webView.perform(Selector(("_inspector")))?.takeUnretainedValue() as? NSObject else { return }
        inspector.perform(Selector(("show")))
    }
}
