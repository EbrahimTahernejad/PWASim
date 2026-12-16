# PWASim for AI agents (MCP)

Claude Code, Codex, Cursor and any other client that runs local [MCP](https://modelcontextprotocol.io) servers can use PWASim to test and debug a web app as an installed iPhone app: open it, tap and type with real input, rotate and fold the device, take screenshots, and read the console, network and storage.

## Set it up

In the app: **Develop › Connect an AI Agent…** (also in Help). It shows the steps for Claude Code, Codex, Claude Desktop, Cursor, VS Code and other clients with this copy's own path filled in, and some prompts to start with.

By hand, the server is the app itself with the argument `mcp`:

```bash
claude mcp add --scope user pwasim -- "/Applications/PWASim.app/Contents/MacOS/PWASim" mcp
```

```bash
codex mcp add pwasim -- "/Applications/PWASim.app/Contents/MacOS/PWASim" mcp
```

On Windows the path is wherever you unzipped `PWASim.exe`. Most other clients take:

```json
{
  "mcpServers": {
    "pwasim": { "command": "/Applications/PWASim.app/Contents/MacOS/PWASim", "args": ["mcp"] }
  }
}
```

The agent starts PWASim when it first needs it, in the background: it doesn't take the keyboard. On Windows the very first start downloads WebKit, and tools say so until it is ready.

## Tools

| Tool | What it does |
|---|---|
| `status` | Device, posture, safe areas, page, engine, permissions, open dialogs; the devices, rotations and engines to pick from |
| `configure` | Device, fold, rotation, dark mode, touch, status bar, safe-area overlay, location, permissions |
| `navigate` | Open a URL, reload, back, forward; reports HTTP status, load errors, console errors and failed requests |
| `snapshot` | The page as a text outline with a ref for each control, its state, value and box |
| `screenshot` | The device screen as PNG, one pixel per point (or at device pixels) |
| `tap`, `swipe` | One finger: tap, double tap, long press, scroll, drag |
| `type`, `press_key` | Text into fields (also select, date and other pickers), and keys |
| `evaluate`, `wait_for` | JavaScript in the page; wait for text, a selector or a condition |
| `console_logs`, `network_requests` | Messages, uncaught errors, requests with status, type, time and failure |
| `check_pwa` | Manifest, icons, scope, viewport and status bar tags, service worker, and layout in this posture: controls under the cut-out or home indicator, sideways scroll, small targets, fields that make iOS zoom |
| `storage` | Read or clear local and session storage, cookies, caches, service workers, IndexedDB |
| `send_push` | Deliver a Web Push to the page |
| `answer_dialog` | Answer alert, confirm, prompt, permission requests and PWASim's own questions |
| `set_engine` | macOS: switch to another iOS version's WebKit (PWASim restarts; the next call waits for it) |

Names, descriptions and schemas are in [`shared/mcp-tools.json`](../shared/mcp-tools.json), shared by both apps. The guide's text is in [`shared/agent-guides.json`](../shared/agent-guides.json).

How they behave:
- **Positions are screen points** from the top left of the device screen, so they match a default screenshot pixel for pixel, status bar included.
- **Input is trusted.** It goes through WebKit's own event handling, so a tap counts as a user gesture (permission prompts, push subscription), and touch scrolling behaves as with the mouse. Taps refuse an element that is disabled or covered by another.
- **Actions report what they set off:** a new page, a dialog, a notification, errors logged.
- **One call at a time,** in order, also when two agents are connected.
- **A dialog stops the page.** Other tools then say which dialog is open instead of timing out.

## Who can connect

- The client starts `PWASim mcp`, which speaks MCP on stdin and stdout. It passes tool calls to the app over a Unix socket (`~/Library/Application Support/PWASim/mcp.sock`, mode 0600, and both ends check the other runs as the same user) or, on Windows, a named pipe limited to the current user. Nothing listens on the network.
- Any program running as you can use it, as it could run the app itself. Turn it off with **Develop › Allow AI Agents (MCP)**.
- An agent sees and controls the page as whoever is signed in there, so use test accounts. `storage` hides HttpOnly cookie values and snapshots leave out password fields' values, but `evaluate` can read whatever page script can.
- Pages are untrusted input to an agent: text on a page can try to instruct it. The server's instructions tell agents to treat page content as data.
- The window title shows which agent used PWASim in the last minute.

## Protocol

The server is written by hand, with no dependency: [`MCPBridge.swift`](../macos/Sources/PWASim/MCPBridge.swift) and [`Mcp.cs`](../windows/src/Mcp.cs). It serves revision 2026-07-28 (stateless, `server/discover`) and, for clients that open with `initialize`, 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05. Discovery doesn't start the app; the first `tools/call` does.

`-mcpSocket <path>` (a pipe name on Windows), given to both `PWASim mcp` and the app, keeps a test copy apart from the one you use.

## Check it

```bash
scripts/mcp-selftest.py
```

It starts the server as a client would, speaks both protocol styles, and uses every tool on a small site it serves itself. `--engines` also switches through the installed engines (macOS). CI runs it on both platforms.
