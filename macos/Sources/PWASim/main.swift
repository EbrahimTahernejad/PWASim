import AppKit

// Re-exec on the saved WebKit engine before anything loads WebKit.
EngineBoot.reexecIfNeeded()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
