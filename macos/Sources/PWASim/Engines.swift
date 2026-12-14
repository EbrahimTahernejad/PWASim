import AppKit
import WebKit

// PWASim renders with WKWebView, but WKWebView is only the API: the engine behind it is whichever
// WebKit.framework the process loads. Launching with DYLD_FRAMEWORK_PATH pointing at a downloaded
// WebKit build (the way Playwright runs its own macOS WebKit) swaps the whole engine: WebCore,
// JavaScriptCore and the WebContent/Networking/GPU processes. One process holds one WebKit, so
// switching engines relaunches PWASim. See docs/engines.md.

struct EngineSpec: Decodable, Equatable {
    let id: String
    let label: String
    let ios: String?
    let revision: Int?
    let builds: [String]?
    let landmark: String?

    var isSystem: Bool { revision == nil }
}

struct EngineCatalog: Decodable {
    let schema: Int
    let mirror: String
    let engines: [EngineSpec]

    static func load() -> EngineCatalog {
        guard let url = Resources.url("engines", "json"), let data = try? Data(contentsOf: url),
              let c = try? JSONDecoder().decode(EngineCatalog.self, from: data) else {
            return EngineCatalog(schema: 1, mirror: "", engines: [EngineSpec(id: "system", label: "System WebKit", ios: nil, revision: nil, builds: nil, landmark: nil)])
        }
        return c
    }
}

enum EngineBoot {
    static let envKey = "PWASIM_ENGINE"
    static let defaultsKey = "engine"

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PWASim/engines", isDirectory: true)
    }

    static func directory(revision: Int) -> URL { root.appendingPathComponent("r\(revision)", isDirectory: true) }

    static func isInstalled(revision: Int) -> Bool {
        FileManager.default.fileExists(atPath: directory(revision: revision).appendingPathComponent("WebKit.framework").path)
    }

    /// Called first thing in main: if the saved engine isn't the one this process was started with,
    /// re-exec ourselves with the right DYLD paths. Never loops: the child carries PWASIM_ENGINE.
    static func reexecIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env[envKey] == nil else { return }
        let id = UserDefaults.standard.string(forKey: defaultsKey) ?? "system"
        guard id != "system", let spec = EngineCatalog.load().engines.first(where: { $0.id == id }),
              let rev = spec.revision, isInstalled(revision: rev) else { return }
        // Keep the launch arguments (-device, -url, -selfTest …): they are read as defaults after the exec.
        exec(engineID: id, revision: rev, arguments: Array(CommandLine.arguments.dropFirst()))
    }

    /// Replace this process with a fresh PWASim running on `revision` (nil = system WebKit).
    /// A switch from the Engine menu passes no arguments, so launch options don't undo what the user changed since.
    static func exec(engineID: String, revision: Int?, arguments: [String] = []) -> Never {
        if let revision {
            let dir = directory(revision: revision).path
            for k in ["DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "__XPC_DYLD_FRAMEWORK_PATH", "__XPC_DYLD_LIBRARY_PATH"] { setenv(k, dir, 1) }
        } else {
            for k in ["DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "__XPC_DYLD_FRAMEWORK_PATH", "__XPC_DYLD_LIBRARY_PATH"] { unsetenv(k) }
        }
        setenv(envKey, engineID, 1)
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        execv(path, &argv)
        fatalError("execv failed: \(String(cString: strerror(errno)))")
    }
}

final class EngineManager: NSObject, URLSessionDownloadDelegate {
    let catalog = EngineCatalog.load()

    /// What this process asked for and what actually loaded.
    let requestedID: String
    let loadedFrameworkPath: String
    let loadedWebKitVersion: String

    var active: EngineSpec { catalog.engines.first { $0.id == requestedID } ?? catalog.engines[0] }
    /// The requested engine is really the one in memory (DYLD can be ignored, e.g. under SIP or a hardened runtime).
    var loadedAsRequested: Bool {
        guard let rev = active.revision else { return loadedFrameworkPath.hasPrefix("/System/") }
        return loadedFrameworkPath.hasPrefix(EngineBoot.directory(revision: rev).path)
    }
    /// The iOS version the page should believe it runs on: the engine's label, or the device's OS for system WebKit.
    func iosVersion(deviceOS: String) -> String {
        active.ios ?? deviceOS.replacingOccurrences(of: "iOS ", with: "")
    }

    override init() {
        requestedID = ProcessInfo.processInfo.environment[EngineBoot.envKey] ?? "system"
        let b = Bundle(for: WKWebView.self)
        loadedFrameworkPath = b.bundlePath
        loadedWebKitVersion = (b.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        super.init()
    }

    var subtitle: String {
        let a = active
        if a.isSystem { return "System WebKit \(loadedWebKitVersion)" }
        return loadedAsRequested ? "\(a.label) engine · WebKit r\(a.revision!)" : "\(a.label) engine failed to load"
    }

    // MARK: picking a build for this Mac

    static var macMajor: Int { ProcessInfo.processInfo.operatingSystemVersion.majorVersion }
    static var isARM: Bool {
        var sysinfo = utsname(); uname(&sysinfo)
        return withUnsafeBytes(of: &sysinfo.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.hasPrefix("arm64")
    }

    /// Highest macOS build that isn't newer than this Mac ("mac-15-arm64" on macOS 27 when no mac-26 exists).
    func bestBuild(_ spec: EngineSpec) -> String? {
        let tags = (spec.builds ?? []).compactMap { tag -> (Int, String)? in
            let parts = tag.split(separator: "-")
            guard parts.count >= 2, let v = Int(parts[1]), v <= Self.macMajor else { return nil }
            return (v, Self.isARM ? tag : tag.replacingOccurrences(of: "-arm64", with: ""))
        }
        return tags.max { $0.0 < $1.0 }?.1
    }

    func downloadURL(_ spec: EngineSpec) -> URL? {
        guard let rev = spec.revision, let build = bestBuild(spec) else { return nil }
        return URL(string: "\(catalog.mirror)/\(rev)/webkit-\(build).zip")
    }

    // MARK: download + unpack

    private var session: URLSession?
    private var pending: (spec: EngineSpec, progress: (Double) -> Void, done: (Result<Void, Error>) -> Void)?

    func fetchSize(_ spec: EngineSpec, _ done: @escaping (Int64?) -> Void) {
        guard let url = downloadURL(spec) else { return done(nil) }
        var req = URLRequest(url: url); req.httpMethod = "HEAD"
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let r = resp as? HTTPURLResponse
            DispatchQueue.main.async { done(r?.statusCode == 200 ? r?.expectedContentLength : nil) }
        }.resume()
    }

    func download(_ spec: EngineSpec, progress: @escaping (Double) -> Void, done: @escaping (Result<Void, Error>) -> Void) {
        guard let url = downloadURL(spec) else {
            return done(.failure(NSError(domain: "PWASim", code: 1, userInfo: [NSLocalizedDescriptionKey: "No \(spec.label) build exists for macOS \(Self.macMajor)."])))
        }
        pending = (spec, progress, done)
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        session = s
        s.downloadTask(with: url).resume()
    }

    func cancelDownload() { session?.invalidateAndCancel(); session = nil; pending = nil }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        pending?.progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let p = pending, let rev = p.spec.revision else { return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(NSError(domain: "PWASim", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "The mirror answered HTTP \(http.statusCode)."])))
            return
        }
        let fm = FileManager.default
        let zip = EngineBoot.root.appendingPathComponent("r\(rev).zip")
        let staging = EngineBoot.root.appendingPathComponent("r\(rev).partial", isDirectory: true)
        do {
            try fm.createDirectory(at: EngineBoot.root, withIntermediateDirectories: true)
            try? fm.removeItem(at: zip); try? fm.removeItem(at: staging)
            try fm.moveItem(at: location, to: zip)
        } catch { finish(.failure(error)); return }
        p.progress(1)
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            task.arguments = ["-x", "-k", zip.path, staging.path]
            var result: Result<Void, Error> = .success(())
            do {
                try task.run(); task.waitUntilExit()
                guard task.terminationStatus == 0,
                      fm.fileExists(atPath: staging.appendingPathComponent("WebKit.framework").path) else {
                    throw NSError(domain: "PWASim", code: 2, userInfo: [NSLocalizedDescriptionKey: "The download didn't contain WebKit.framework."])
                }
                let dest = EngineBoot.directory(revision: rev)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: staging, to: dest)
                try? fm.removeItem(at: zip)
            } catch { result = .failure(error) }
            DispatchQueue.main.async { self.finish(result) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled { finish(.failure(error)) }
    }

    private func finish(_ r: Result<Void, Error>) {
        let p = pending
        pending = nil
        session?.finishTasksAndInvalidate(); session = nil
        p?.done(r)
    }

    func remove(_ spec: EngineSpec) {
        guard let rev = spec.revision else { return }
        try? FileManager.default.removeItem(at: EngineBoot.directory(revision: rev))
    }
}

/// A small sheet with a progress bar for engine downloads.
final class EngineDownloadSheet: NSWindowController {
    private let bar = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    var onCancel: (() -> Void)?

    init(title: String) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        super.init(window: w)
        let v = NSView(frame: w.contentLayoutRect)
        label.stringValue = title
        label.frame = NSRect(x: 20, y: 66, width: 340, height: 20)
        bar.frame = NSRect(x: 20, y: 44, width: 340, height: 16)
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.frame = NSRect(x: 280, y: 8, width: 84, height: 30)
        cancel.keyEquivalent = "\u{1b}"
        [label, bar, cancel].forEach(v.addSubview)
        w.contentView = v
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(progress: Double, text: String? = nil) {
        bar.doubleValue = progress
        if let text { label.stringValue = text }
    }
    @objc private func cancel() { onCancel?() }
}
