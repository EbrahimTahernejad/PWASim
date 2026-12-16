import AppKit
import CryptoKit
import Network

// MARK: - Permissions (per origin, like an installed web app's Settings entry)

enum PermissionStore {
    private static let key = "permissions"
    static var all: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    static func set(_ origin: String, _ kind: String, _ value: String?) {
        var a = all; a["\(origin)|\(kind)"] = value; all = a
    }
    static func reset() { all = [:] }
}

// MARK: - Simulated location

struct SimLocation: Codable, Equatable {
    var name: String
    var lat: Double
    var lon: Double
    var accuracy: Double = 5

    var json: [String: Any] { ["lat": lat, "lon": lon, "accuracy": accuracy] }

    /// Presets: well-known public places (coordinates from each place's public listing).
    static let presets: [SimLocation] = [
        SimLocation(name: "Azadi Tower, Tehran", lat: 35.69970, lon: 51.33800),
        SimLocation(name: "Apple Park, Cupertino", lat: 37.33490, lon: -122.00902),
        SimLocation(name: "Trafalgar Square, London", lat: 51.50800, lon: -0.12800),
        SimLocation(name: "Shibuya Crossing, Tokyo", lat: 35.65950, lon: 139.70050),
        SimLocation(name: "Burj Khalifa, Dubai", lat: 25.19720, lon: 55.27440),
    ]
}

// MARK: - Web Push endpoint (RFC 8030 delivery, RFC 8291 aes128gcm decryption)

/// PWASim is the push service for subscriptions made inside it. Each subscription gets an endpoint
/// on localhost; a backend can send a real encrypted Web Push to it (VAPID auth is accepted but not
/// checked), and PWASim decrypts it with the subscription's keys and delivers it to the device.
final class PushService {
    struct Subscription: Codable {
        var id: String
        var origin: String
        var scope: String
        var applicationServerKey: String
        var privateKey: String      // raw P-256 private key, base64
        var auth: String            // 16-byte auth secret, base64url
    }

    static let preferredPort: UInt16 = 47811
    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    var onPush: ((Subscription, Data) -> Void)?
    var onLog: ((String) -> Void)?

    private let key = "pushSubscriptions"
    private var subs: [String: Subscription] {
        get { (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Subscription].self, from: $0) } ?? [:] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    func start() {
        for p in [Self.preferredPort, 0] {
            do {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!)
                let l = try NWListener(using: params)
                l.newConnectionHandler = { [weak self] c in self?.serve(c) }
                l.stateUpdateHandler = { [weak self, weak l] s in
                    if case .ready = s, let port = l?.port?.rawValue { self?.port = port }
                }
                l.start(queue: .main)
                listener = l
                port = p
                return
            } catch { continue }
        }
    }

    func endpoint(_ s: Subscription) -> String { "http://localhost:\(port)/push/\(s.id)" }

    func json(_ s: Subscription) -> [String: Any] {
        let priv = try? P256.KeyAgreement.PrivateKey(rawRepresentation: Data(base64Encoded: s.privateKey) ?? Data())
        return ["endpoint": endpoint(s), "applicationServerKey": s.applicationServerKey,
                "keys": ["p256dh": (priv?.publicKey.x963Representation ?? Data()).base64url, "auth": s.auth]]
    }

    func subscribe(origin: String, scope: String, applicationServerKey: String) -> Subscription {
        if let s = find(origin: origin, scope: scope), s.applicationServerKey == applicationServerKey { return s }
        var all = subs
        all = all.filter { !($0.value.origin == origin && $0.value.scope == scope) }
        var authBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &authBytes)
        let s = Subscription(id: UUID().uuidString.lowercased(), origin: origin, scope: scope, applicationServerKey: applicationServerKey,
                             privateKey: P256.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString(), auth: Data(authBytes).base64url)
        all[s.id] = s
        subs = all
        return s
    }

    func find(origin: String, scope: String) -> Subscription? { subs.values.first { $0.origin == origin && $0.scope == scope } }
    func subscriptions(origin: String) -> [Subscription] { subs.values.filter { $0.origin == origin } }
    func unsubscribe(origin: String, scope: String) { subs = subs.filter { !($0.value.origin == origin && $0.value.scope == scope) } }
    func removeAll() { subs = [:] }

    // MARK: HTTP

    private func serve(_ c: NWConnection) {
        c.start(queue: .main)
        var buffer = Data()
        func readMore() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
                guard let self else { return }
                if let data { buffer.append(data) }
                if let req = HTTPRequest(buffer) { self.handle(req, c); return }
                if done || err != nil || buffer.count > 4 << 20 { c.cancel(); return }
                readMore()
            }
        }
        readMore()
    }

    private func handle(_ r: HTTPRequest, _ c: NWConnection) {
        func reply(_ code: Int, _ text: String) {
            let body = Data(text.utf8)
            let head = "HTTP/1.1 \(code) \(code < 300 ? "Created" : "Error")\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
        }
        if r.method == "GET", r.path == "/test" || r.path.hasPrefix("/test/") { serveTestPage(r.path, c); return }
        let parts = r.path.split(separator: "/")
        guard r.method == "POST", parts.count == 2, parts[0] == "push", let sub = subs[String(parts[1])] else {
            reply(404, "unknown subscription\n"); return
        }
        do {
            let payload: Data
            switch r.headers["content-encoding"]?.lowercased() {
            case "aes128gcm": payload = try Self.decrypt(r.body, sub)
            case nil where r.body.isEmpty: payload = Data()
            case nil: payload = r.body          // unencrypted test pushes (curl --data …)
            default: throw PushError.unsupported("Content-Encoding \(r.headers["content-encoding"]!) (only aes128gcm)")
            }
            onLog?("push \(payload.count) bytes for \(sub.origin)")
            onPush?(sub, payload)
            reply(201, "")
        } catch {
            onLog?("push rejected: \(error)")
            reply(400, "\(error)\n")
        }
    }

    /// The bundled test page, served from a real http origin so service workers and push work.
    var testPageURL: URL { URL(string: "http://localhost:\(port)/test/")! }

    private func serveTestPage(_ path: String, _ c: NWConnection) {
        var name = String(path.dropFirst("/test".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if name.isEmpty { name = "index.html" }
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript", "webmanifest": "application/manifest+json", "png": "image/png"]
        let dir = Resources.url("index", "html")?.deletingLastPathComponent()
        let ext = (name as NSString).pathExtension
        guard !name.contains(".."), !name.contains("/"), let dir, let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else {
            if path == "/test" {
                let head = "HTTP/1.1 301 Moved\r\nLocation: /test/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                c.send(content: Data(head.utf8), completion: .contentProcessed { _ in c.cancel() }); return
            }
            let head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8), completion: .contentProcessed { _ in c.cancel() }); return
        }
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(types[ext] ?? "application/octet-stream")\r\nContent-Length: \(data.count)\r\nCache-Control: no-cache\r\nService-Worker-Allowed: /test/\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in c.cancel() })
    }

    enum PushError: Error, CustomStringConvertible {
        case bad(String), unsupported(String)
        var description: String { switch self { case .bad(let s), .unsupported(let s): return s } }
    }

    /// RFC 8291 (Message Encryption for Web Push) over RFC 8188 aes128gcm, single record.
    static func decrypt(_ body: Data, _ s: Subscription) throws -> Data {
        let b = [UInt8](body)
        guard b.count > 21 else { throw PushError.bad("body too short") }
        let salt = Data(b[0..<16])
        let idlen = Int(b[20])
        guard b.count > 21 + idlen, idlen == 65 else { throw PushError.bad("keyid must be the sender's 65-byte public key") }
        let senderPublic = Data(b[21..<(21 + idlen)])
        let record = Data(b[(21 + idlen)...])
        guard let privData = Data(base64Encoded: s.privateKey), let auth = Data(base64url: s.auth) else { throw PushError.bad("subscription keys missing") }
        let priv = try P256.KeyAgreement.PrivateKey(rawRepresentation: privData)
        let pub = try P256.KeyAgreement.PublicKey(x963Representation: senderPublic)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)
        let ecdh = shared.withUnsafeBytes { Data($0) }
        let keyInfo = Data("WebPush: info\0".utf8) + priv.publicKey.x963Representation + senderPublic
        let prkKey = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: ecdh), salt: auth)
        let ikm = HKDF<SHA256>.expand(pseudoRandomKey: prkKey, info: keyInfo, outputByteCount: 32)
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: ikm, salt: salt)
        let cek = HKDF<SHA256>.expand(pseudoRandomKey: prk, info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonce = HKDF<SHA256>.expand(pseudoRandomKey: prk, info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        guard record.count > 16 else { throw PushError.bad("record too short") }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }),
                                        ciphertext: record.dropLast(16), tag: record.suffix(16))
        var plain = [UInt8](try AES.GCM.open(box, using: cek))
        while let last = plain.last, last == 0 { plain.removeLast() }       // padding
        guard plain.last == 2 else { throw PushError.bad("missing last-record delimiter") }
        plain.removeLast()
        return Data(plain)
    }
}

/// Just enough HTTP/1.1 for push deliveries.
struct HTTPRequest {
    let method: String, path: String, headers: [String: String], body: Data
    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var h: [String: String] = [:]
        for line in head.dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            h[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(h["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return nil }
        method = String(first[0]); path = String(first[1].split(separator: "?")[0]); headers = h
        body = data[bodyStart..<(bodyStart + length)]
    }
}

extension Data {
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64url s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
}

// MARK: - Notification banner drawn inside the device

final class BannerView: NSView {
    var onClick: (() -> Void)?
    let title: String, body: String
    private var hideTimer: Timer?
    override var isFlipped: Bool { true }

    init(app: String, title: String, body: String, tint: NSColor, dark: Bool) {
        self.title = title; self.body = body
        super.init(frame: .zero)
        wantsLayer = true
        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        fx.blendingMode = .withinWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 24
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true
        fx.autoresizingMask = [.width, .height]
        addSubview(fx)
        let icon = NSTextField(labelWithString: String(app.prefix(1)).uppercased())
        icon.alignment = .center
        icon.font = .systemFont(ofSize: 18, weight: .semibold)
        icon.textColor = .white
        icon.wantsLayer = true
        icon.drawsBackground = true
        icon.backgroundColor = tint
        icon.layer?.cornerRadius = 9
        icon.layer?.cornerCurve = .continuous
        icon.tag = 1
        let t = NSTextField(labelWithString: title.isEmpty ? app : title)
        t.font = .systemFont(ofSize: 15, weight: .semibold); t.tag = 2; t.lineBreakMode = .byTruncatingTail
        let b = NSTextField(wrappingLabelWithString: body)
        b.font = .systemFont(ofSize: 15); b.tag = 3; b.maximumNumberOfLines = 4
        let now = NSTextField(labelWithString: "now")
        now.font = .systemFont(ofSize: 13); now.textColor = .secondaryLabelColor; now.tag = 4
        [icon, t, b, now].forEach { $0.appearance = fx.appearance; addSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Lay out for a banner `width` points wide; returns the height used.
    func layout(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 14, iconSide: CGFloat = 38
        let textX = pad + iconSide + 10, textW = width - textX - pad
        let icon = viewWithTag(1)!, title = viewWithTag(2) as! NSTextField, body = viewWithTag(3) as! NSTextField, now = viewWithTag(4) as! NSTextField
        now.sizeToFit()
        title.frame = NSRect(x: textX, y: pad - 1, width: textW - now.frame.width - 6, height: 20)
        now.frame.origin = NSPoint(x: width - pad - now.frame.width, y: pad)
        body.preferredMaxLayoutWidth = textW
        let bh = body.stringValue.isEmpty ? 0 : min(ceil(body.sizeThatFits(NSSize(width: textW, height: 200)).height), 80)
        body.frame = NSRect(x: textX, y: pad + 19, width: textW, height: bh)
        let h = max(pad * 2 + iconSide, pad * 2 + 19 + bh)
        icon.frame = NSRect(x: pad, y: (h - iconSide) / 2, width: iconSide, height: iconSide)
        return h
    }

    func show(for seconds: TimeInterval) {
        alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; animator().alphaValue = 1 }
        hideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.dismiss() }
    }

    func dismiss() {
        hideTimer?.invalidate()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; animator().alphaValue = 0 }, completionHandler: { self.removeFromSuperview() })
    }

    override func mouseDown(with event: NSEvent) { tap() }
    func tap() { onClick?(); dismiss() }
}
