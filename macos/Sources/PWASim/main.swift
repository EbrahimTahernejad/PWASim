import AppKit

// `PWASim mcp`: the stdio MCP server agents start. No window; it never returns.
if CommandLine.arguments.dropFirst().first == "mcp" { MCPBridge.run() }

// Re-exec on the saved WebKit engine before anything loads WebKit.
EngineBoot.reexecIfNeeded()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
