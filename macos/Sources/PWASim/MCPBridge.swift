import AppKit

// `PWASim mcp`: a Model Context Protocol server on stdin/stdout, for Claude Code, Codex, Cursor and
// other agents (docs/mcp.md). It answers discovery itself and passes each tool call to the running
// app over a Unix socket only this user can open, starting the app if needed. Nothing listens on
// the network. stdout carries only MCP messages; anything else goes to stderr.

/// Where the app listens, and who may talk to it.
enum AgentSocket {
    static var defaultPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PWASim/mcp.sock").path
    }
    /// `-mcpSocket <path>` on either side keeps a second PWASim (a test build) apart from the first.
    static var path: String { UserDefaults.standard.string(forKey: "mcpSocket") ?? defaultPath }
    static let enabledKey = "mcpEnabled"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) == nil ? true : UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
        return a
    }

    static func withAddress<T>(_ a: sockaddr_un, _ f: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var a = a
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    }

    static func newSocket() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd >= 0 {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)   // an engine switch execs the app: don't leak the socket into it
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        return fd
    }

    /// Both ends check that the other runs as the same user.
    static func sameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func connect(_ path: String) -> Int32? {
        guard let a = address(path) else { return nil }
        let fd = newSocket()
        guard fd >= 0 else { return nil }
        if withAddress(a, { Darwin.connect(fd, $0, $1) }) == 0, sameUser(fd) { return fd }
        close(fd)
        return nil
    }

    /// One message is one line of JSON.
    static func readLine(_ fd: Int32, limit: Int = 64 << 20) -> Data? {
        var out = Data(), buf = [UInt8](repeating: 0, count: 1 << 16)
        while out.count < limit {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            if let i = buf[..<n].firstIndex(of: 10) { out.append(contentsOf: buf[..<i]); return out }
            out.append(contentsOf: buf[..<n])
        }
        return nil
    }

    @discardableResult
    static func write(_ fd: Int32, _ obj: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return false }
        data.append(10)
        return data.withUnsafeBytes { p in
            var sent = 0
            while sent < p.count {
                let n = Darwin.write(fd, p.baseAddress! + sent, p.count - sent)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

struct AgentToolList {
    let instructions: String
    let tools: [[String: Any]]

    static func load() -> AgentToolList {
        guard let url = Resources.url("mcp-tools", "json"), let data = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return AgentToolList(instructions: "", tools: []) }
        let all = o["tools"] as? [[String: Any]] ?? []
        let mine = all.filter { ($0["platforms"] as? [String])?.contains("macos") ?? true }
            .map { $0.filter { $0.key != "platforms" } }
        return AgentToolList(instructions: o["instructions"] as? String ?? "", tools: mine)
    }
}

final class MCPBridge {
    // Revision 2026-07-28 has no handshake: every request names its version. Earlier clients open
    // with `initialize`. Both are served, as the specification's "dual-era server" describes.
    static let modern = "2026-07-28"
    static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }

    private let list = AgentToolList.load()
    private let socketPath: String
    private let outLock = NSLock(), stateLock = NSLock()
    private let calls = DispatchQueue(label: "mcp.calls", attributes: .concurrent)
    private let inFlight = DispatchGroup()
    private var cancelled = Set<String>()
    private var client = "agent"
    private var restartingUntil = Date.distantPast

    init(socketPath: String) { self.socketPath = socketPath }

    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let b = MCPBridge(socketPath: AgentSocket.path)
        while let line = readLineFromStdin() {
            if line.allSatisfy({ $0 == 32 || $0 == 13 || $0 == 9 }) { continue }
            b.receive(line)
        }
        _ = b.inFlight.wait(timeout: .now() + 5)   // stdin closed: let calls that are nearly done answer
        exit(0)
    }

    private static var pending = Data()
    private static func readLineFromStdin() -> Data? {
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            if let i = pending.firstIndex(of: 10) {
                let line = Data(pending[pending.startIndex..<i])
                pending = Data(pending[(i + 1)...])
                return line
            }
            let n = read(0, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { defer { pending = Data() }; return pending.isEmpty ? nil : pending }
            pending.append(contentsOf: buf[..<n])
        }
    }

    // MARK: JSON-RPC

    private func send(_ o: Any) {
        guard var d = try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]) else { return }
        d.append(10)
        outLock.lock(); defer { outLock.unlock() }
        FileHandle.standardOutput.write(d)
    }

    private func receive(_ line: Data) {
        guard let any = try? JSONSerialization.jsonObject(with: line) else {
            send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]); return
        }
        if let batch = any as? [Any] {   // only revision 2025-03-26 has batches
            inFlight.enter()
            calls.async {
                let replies = batch.compactMap { $0 as? [String: Any] }.compactMap(self.answer)
                if !replies.isEmpty { self.send(replies) }
                self.inFlight.leave()
            }
            return
        }
        guard let m = any as? [String: Any] else {
            send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid request"]]); return
        }
        if m["method"] as? String == "tools/call", m["id"] != nil {
            inFlight.enter()
            calls.async {
                let r = self.answer(m)
                self.stateLock.lock(); let dropped = self.cancelled.remove("\(m["id"]!)") != nil; self.stateLock.unlock()
                if let r, !dropped { self.send(r) }
                self.inFlight.leave()
            }
        } else if let r = answer(m) { send(r) }
    }

    private struct RPCError: Error { let code: Int, message: String; var data: [String: Any]? = nil }

    /// The reply to one message, or nil for a notification.
    private func answer(_ m: [String: Any]) -> [String: Any]? {
        let method = m["method"] as? String ?? ""
        let params = m["params"] as? [String: Any] ?? [:]
        guard let id = m["id"], !(id is NSNull) else {
            if method == "notifications/cancelled", let r = params["requestId"] { stateLock.lock(); cancelled.insert("\(r)"); stateLock.unlock() }
            return nil
        }
        do {
            guard !method.isEmpty else { throw RPCError(code: -32600, message: "Invalid request") }
            let meta = params["_meta"] as? [String: Any] ?? [:]
            let asked = meta["io.modelcontextprotocol/protocolVersion"] as? String
            if let asked {
                guard asked == Self.modern else {
                    throw RPCError(code: -32022, message: "Unsupported protocol version", data: ["supported": [Self.modern] + Self.legacy, "requested": asked])
                }
                guard meta["io.modelcontextprotocol/clientCapabilities"] is [String: Any] else {
                    throw RPCError(code: -32602, message: "Missing _meta field io.modelcontextprotocol/clientCapabilities")
                }
                noteClient(meta["io.modelcontextprotocol/clientInfo"])
            }
            var result = try result(method, params)
            if asked != nil {
                result["resultType"] = "complete"
                result["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
                if method == "tools/list" || method == "server/discover" { result["ttlMs"] = 3_600_000; result["cacheScope"] = "public" }
            }
            return ["jsonrpc": "2.0", "id": id, "result": result]
        } catch let e as RPCError {
            var err: [String: Any] = ["code": e.code, "message": e.message]
            if let d = e.data { err["data"] = d }
            return ["jsonrpc": "2.0", "id": id, "error": err]
        } catch { return ["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": "\(error)"]] }
    }

    private var serverInfo: [String: Any] { ["name": "pwasim", "title": "PWASim", "version": Self.version] }

    private func noteClient(_ info: Any?) {
        guard let i = info as? [String: Any], let n = (i["title"] ?? i["name"]) as? String, !n.isEmpty else { return }
        stateLock.lock(); client = String(n.prefix(40)); stateLock.unlock()
    }

    private func result(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        switch method {
        case "initialize":
            let v = params["protocolVersion"] as? String ?? ""
            noteClient(params["clientInfo"])
            return ["protocolVersion": Self.legacy.contains(v) ? v : Self.legacy[0], "capabilities": ["tools": [String: Any]()],
                    "serverInfo": serverInfo, "instructions": list.instructions]
        case "server/discover":
            return ["supportedVersions": [Self.modern], "capabilities": ["tools": [String: Any]()], "instructions": list.instructions]
        case "ping": return [:]
        case "tools/list": return ["tools": list.tools]
        case "tools/call":
            guard let name = params["name"] as? String, list.tools.contains(where: { $0["name"] as? String == name }) else {
                throw RPCError(code: -32602, message: "Unknown tool: \(params["name"] ?? "none")")
            }
            return call(name, params["arguments"] as? [String: Any] ?? [:])
        default: throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: the app

    private func failure(_ text: String) -> [String: Any] { ["content": [["type": "text", "text": text]], "isError": true] }

    private func call(_ tool: String, _ args: [String: Any]) -> [String: Any] {
        guard AgentSocket.enabled else { return failure("PWASim doesn't accept agents: the user turned off Develop › Allow AI Agents (MCP).") }
        guard let fd = AgentSocket.connect(socketPath) ?? reach() else {
            return failure("PWASim didn't start or isn't answering. Ask the user to open PWASim and check Develop › Allow AI Agents (MCP).")
        }
        defer { close(fd) }
        stateLock.lock(); let who = client; stateLock.unlock()
        guard AgentSocket.write(fd, ["tool": tool, "args": args, "client": who]), let line = AgentSocket.readLine(fd),
              var r = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return failure("PWASim closed before it answered. It may have been quit; the next call starts it again.")
        }
        if r.removeValue(forKey: "restarting") != nil { stateLock.lock(); restartingUntil = Date() + 25; stateLock.unlock() }
        return r
    }

    /// Start the app in the background and wait until it listens. A lock keeps two agents from starting two.
    private func reach() -> Int32? {
        let lock = open(socketPath + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        defer { if lock >= 0 { close(lock) } }
        if lock >= 0 { flock(lock, LOCK_EX) }
        if let fd = AgentSocket.connect(socketPath) { return fd }
        stateLock.lock(); let restarting = restartingUntil > Date(); stateLock.unlock()
        if restarting, let fd = poll(20) { return fd }
        let args = ["-agentLaunch", "YES"] + (socketPath == AgentSocket.defaultPath ? [] : ["-mcpSocket", socketPath])
        if Bundle.main.bundlePath.hasSuffix(".app") {
            let c = NSWorkspace.OpenConfiguration()
            c.activates = false                       // don't take the user's keyboard focus
            c.createsNewApplicationInstance = true    // an older PWASim without this socket may be open
            c.arguments = args
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c) { _, e in
                if let e { FileHandle.standardError.write(Data("PWASim: \(e.localizedDescription)\n".utf8)) }
            }
        } else {                                      // `swift run PWASim mcp`
            let p = Process()
            p.executableURL = Bundle.main.executableURL
            p.arguments = args
            p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
            try? p.run()
        }
        return poll(25)
    }

    private func poll(_ seconds: Double) -> Int32? {
        let end = Date() + seconds
        while Date() < end {
            if let fd = AgentSocket.connect(socketPath) { return fd }
            usleep(150_000)
        }
        return nil
    }
}

/// The app's end: one connection carries one call and its answer.
final class AgentServer {
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var bound = ""
    private(set) var problem: String?
    var running: Bool { fd >= 0 }
    /// Called on the main queue. `reply` may be called from any queue, once.
    var onCall: ((_ tool: String, _ args: [String: Any], _ client: String, _ reply: @escaping ([String: Any]) -> Void) -> Void)?

    func start() {
        guard fd < 0 else { return }
        let path = AgentSocket.path
        guard let addr = AgentSocket.address(path) else { problem = "the socket path is too long"; return }
        if let other = AgentSocket.connect(path) { close(other); problem = "another PWASim window already serves agents"; return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        unlink(path)   // left over from a crash: nobody answered on it
        let s = AgentSocket.newSocket()
        guard s >= 0, AgentSocket.withAddress(addr, { bind(s, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(s, 16) == 0 else {
            problem = String(cString: strerror(errno)); if s >= 0 { close(s) }; return
        }
        fd = s; bound = path; problem = nil
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: .global(qos: .userInitiated))
        src.setEventHandler { [weak self] in
            let c = accept(s, nil, nil)
            guard c >= 0 else { return }
            _ = fcntl(c, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard AgentSocket.sameUser(c) else { close(c); return }
            DispatchQueue.global(qos: .userInitiated).async { self?.serve(c) }
        }
        src.setCancelHandler { close(s) }
        src.resume()
        source = src
    }

    func stop() {
        guard fd >= 0 else { return }
        source?.cancel(); source = nil; fd = -1
        unlink(bound)
    }

    private func serve(_ c: Int32) {
        guard let line = AgentSocket.readLine(c), let m = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let tool = m["tool"] as? String else { close(c); return }
        DispatchQueue.main.async {
            guard let onCall = self.onCall else { close(c); return }
            onCall(tool, m["args"] as? [String: Any] ?? [:], m["client"] as? String ?? "agent") { r in
                DispatchQueue.global(qos: .userInitiated).async { AgentSocket.write(c, r); close(c) }
            }
        }
    }
}
