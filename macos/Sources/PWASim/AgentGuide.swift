import AppKit

// Develop › Connect an AI Agent…: how to add PWASim to Claude Code, Codex and others. The text is in
// shared/agent-guides.json, the same on Windows (windows/src/AgentGuide.cs).

struct AgentGuides: Decodable {
    struct Step: Decodable { let text: String, code: String? }
    struct Client: Decodable { let name: String, steps: [Step] }
    let title: String, intro: String, clients: [Client], tryTitle: String, prompts: [String], notes: [String]

    static func load() -> AgentGuides? {
        Resources.url("agent-guides", "json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(AgentGuides.self, from: $0) }
    }

    /// Fills in this copy's own path.
    static func fill(_ s: String) -> String {
        let exe = Bundle.main.executablePath ?? "PWASim"
        let quoted = (try? JSONEncoder.plain.encode(exe)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        func json(_ first: String = "", _ last: String = "") -> String {
            "{\n  \"mcpServers\": {\n    \"pwasim\": {\n\(first)      \"command\": \(quoted),\n      \"args\": [\"mcp\"]\(last)\n    }\n  }\n}"
        }
        let values = [
            "{exeQuoted}": "\"\(exe)\"", "{exe}": exe, "{home}": "~",
            "{claudeDesktopConfig}": "~/Library/Application Support/Claude/claude_desktop_config.json",
            "{json}": json(),
            "{jsonCopilot}": json("      \"type\": \"stdio\",\n", ",\n      \"tools\": [\"*\"]"),
        ]
        return values.reduce(s) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    }
}

private extension JSONEncoder {
    static let plain: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = .withoutEscapingSlashes; return e }()
}

/// A line of code or a prompt with a Copy button.
private final class CopyBox: NSBox {
    private let text: String
    private let button = NSButton(title: "Copy", target: nil, action: nil)

    init(_ text: String, code: Bool) {
        self.text = text
        super.init(frame: .zero)
        boxType = .custom; titlePosition = .noTitle; borderWidth = 0; cornerRadius = 7
        fillColor = .quaternarySystemFill
        contentViewMargins = .zero
        let l = NSTextField(wrappingLabelWithString: text)
        l.isSelectable = true
        l.font = code ? .monospacedSystemFont(ofSize: 11.5, weight: .regular) : .systemFont(ofSize: 12.5)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.bezelStyle = .accessoryBarAction; button.controlSize = .small
        button.target = self; button.action = #selector(copyText)
        button.setAccessibilityLabel("Copy: \(text.prefix(60))")
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        let v = contentView!
        for s in [l, button] { s.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(s) }
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 10), l.topAnchor.constraint(equalTo: v.topAnchor, constant: 8),
            l.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -8), l.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -8),
            button.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -8), button.topAnchor.constraint(equalTo: v.topAnchor, constant: 6),
            button.widthAnchor.constraint(equalToConstant: 58),
            v.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        button.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.button.title = "Copy" }
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

@MainActor
final class AgentGuideWindow: NSObject, NSWindowDelegate {
    private let guides: AgentGuides
    private weak var agents: AgentController?
    private let window: NSWindow
    private let steps = NSStackView()
    private let picker: NSSegmentedControl
    private let state = NSTextField(labelWithString: "")
    private let toggle = NSSwitch()
    private var timer: Timer?
    private static let width: CGFloat = 600, margin: CGFloat = 24
    private static let pickKey = "agentGuideClient"

    init?(agents: AgentController) {
        guard let g = AgentGuides.load() else { return nil }
        guides = g
        self.agents = agents
        picker = NSSegmentedControl(labels: g.clients.map(\.name), trackingMode: .selectOne, target: nil, action: nil)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: Self.width, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init()
        window.title = g.title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = CGSize(width: Self.width, height: 360)
        window.contentMaxSize = CGSize(width: Self.width, height: 2000)
        build()
        window.center()
    }

    func show() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }

    private func label(_ s: String, _ font: NSFont = .systemFont(ofSize: 13), _ color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = font; l.textColor = color; l.isSelectable = false
        return l
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView()
        fill(s, views, spacing)
        return s
    }
    private func fill(_ s: NSStackView, _ views: [NSView], _ spacing: CGFloat) {
        s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing
        s.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for v in views { s.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true }
    }

    private func build() {
        picker.target = self; picker.action = #selector(pick)
        picker.segmentDistribution = .fillProportionally
        let saved = UserDefaults.standard.string(forKey: Self.pickKey)
        picker.selectedSegment = guides.clients.firstIndex { $0.name == saved } ?? 0
        toggle.target = self; toggle.action = #selector(flip)
        toggle.controlSize = .small
        toggle.setAccessibilityLabel("Allow AI agents")
        state.font = .systemFont(ofSize: 12.5); state.lineBreakMode = .byTruncatingTail
        let row = NSStackView(views: [toggle, state])
        row.spacing = 8
        // macOS runs a freshly downloaded app from a temporary place, so this path would stop working.
        let moved = !Bundle.main.bundlePath.contains("/AppTranslocation/")
        let intro = label(moved ? guides.intro : "Move PWASim to your Applications folder and open it from there first. The commands below only work until you quit it now.")
        if !moved { intro.textColor = .systemRed }
        let head = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let notes = column(guides.notes.map { label($0, .systemFont(ofSize: 11.5), .secondaryLabelColor) }, spacing: 6)
        let all = column([row, intro, picker, steps, label(guides.tryTitle, head), column(guides.prompts.map { CopyBox($0, code: false) }, spacing: 6), notes], spacing: 16)
        all.setCustomSpacing(8, after: all.arrangedSubviews[4])
        all.setCustomSpacing(24, after: steps)
        all.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(all)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.documentView = doc
        window.contentView = scroll
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            all.topAnchor.constraint(equalTo: doc.topAnchor, constant: 20), all.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -20),
            all.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: Self.margin), all.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -Self.margin),
        ])
        pick()
    }

    @objc private func pick() {
        let c = guides.clients[max(0, picker.selectedSegment)]
        UserDefaults.standard.set(c.name, forKey: Self.pickKey)
        fill(steps, c.steps.enumerated().map { i, s in
            let views: [NSView] = [label("\(i + 1). \(s.text)")] + (s.code.map { [CopyBox(AgentGuides.fill($0), code: true)] } ?? [])
            return column(views, spacing: 6)
        }, 14)
    }

    @objc private func flip() {
        AgentSocket.enabled = toggle.state == .on
        AgentSocket.enabled ? agents?.start() : agents?.stop()
        refresh()
    }

    private func refresh() {
        toggle.state = AgentSocket.enabled ? .on : .off
        if !AgentSocket.enabled { state.stringValue = "Agents can’t connect." } else if let p = agents?.problem, agents?.running != true { state.stringValue = "Agents can’t connect here: \(p)." } else if let c = agents?.activeClient { state.stringValue = "\(c) is using PWASim." } else { state.stringValue = "Agents can connect. None is using PWASim right now." }
    }

    /// For `-agentGuideShot <folder>`: each page of the guide as a picture.
    func savePictures(to dir: URL) {
        for (i, c) in guides.clients.enumerated() {
            window.appearance = NSAppearance(named: i % 2 == 0 ? .aqua : .darkAqua)
            picker.selectedSegment = i; pick(); refresh()
            window.layoutIfNeeded()
            let v = (window.contentView as! NSScrollView).documentView!
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds), let g = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = g
            window.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill(); v.bounds.fill() }
            NSGraphicsContext.restoreGraphicsState()
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("guide-\(c.name).png"))
        }
    }
}
