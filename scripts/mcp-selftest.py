#!/usr/bin/env python3
"""Drive PWASim through its MCP server, as Claude Code or Codex does, and check every tool.

Starts `<app> mcp`, speaks JSON-RPC on its stdin and stdout (the 2026-07-28 revision and the older
`initialize` handshake), lets it launch the app, and uses the tools on a small site served here.
The app gets its own socket (-mcpSocket), so a PWASim that is already open is left alone.

Usage: scripts/mcp-selftest.py [--app PATH] [--shots DIR] [--keep]
Exit status is 1 if a check fails. Standard library only.
"""
import argparse, base64, http.server, json, os, queue, re, struct, subprocess, sys, tempfile, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build", "PWASim.app", "Contents", "MacOS", "PWASim")
PORT = 8767
BASE = f"http://localhost:{PORT}"
WINDOWS = os.name == "nt"

HEAD = """<!doctype html><html lang=en><meta charset=utf-8><meta name=viewport content="width=device-width,viewport-fit=cover">
<link rel=manifest href=/app.webmanifest><link rel=apple-touch-icon href=/icon.png>"""
INDEX = HEAD + """<meta name=apple-mobile-web-app-status-bar-style content=black-translucent><title>MCP Test</title>
<style>body{margin:0;font:16px sans-serif;padding:70px 16px 40px;background:#fff}button,input,select,textarea{font:16px sans-serif;min-height:44px;margin:4px}
#list{height:150px;overflow:auto;border:1px solid #888}#list div{height:40px}#cover{position:relative;width:200px;height:50px}#cover div{position:absolute;inset:0;background:#ccc}
#tiny{min-height:0;font-size:10px;width:20px;height:20px;padding:0}#bad{position:fixed;top:2px;left:4px}#far{margin-top:1500px}</style>
<h1>Hello agent</h1><button id=bad>Under the bar</button>
<button id=count>Count 0</button><button id=boom>Throw</button><button id=miss>Fetch missing</button><button id=off disabled>Off</button><button id=tiny>x</button>
<form id=form><label>Name <input id=name value=old></label><label>Secret <input type=password id=pw></label><label>Metal <select id=metal><option value=au>Gold<option value=ag>Silver</select></label>
<label>Day <input type=date id=day></label><label><input type=checkbox id=ok> Agree</label><button>Send</button></form><textarea id=notes aria-label=Notes></textarea>
<p id=out></p><div id=cover><button id=covered>Covered</button><div></div></div>
<button id=confirm>Ask me</button><button id=prompt>Prompt me</button><button id=notify>Notify me</button><button id=late>Later</button><button id=hold>Hold</button>
<a href=/two.html>Second page</a><button id=far>Far down</button><div id=list role=list aria-label=Items></div>
<script>
console.log('start', {a: 1, b: [1, 2]}); console.warn('careful');
const $ = (i) => document.getElementById(i), say = (t) => { $('out').textContent = t; };
let n = 0, t0 = 0; $('count').onclick = (e) => { $('count').textContent = 'Count ' + (++n); window.trusted = e.isTrusted; };
$('boom').onclick = () => { throw new TypeError('went boom'); };
$('miss').onclick = () => fetch('/missing.json');
$('form').onsubmit = (e) => { e.preventDefault(); say('Sent ' + $('name').value); };
$('confirm').onclick = () => say('Confirm ' + confirm('Really?'));
$('prompt').onclick = () => say('Prompt ' + prompt('Your name?', 'nobody'));
$('notify').onclick = async () => say('Notify ' + await Notification.requestPermission());
$('late').onclick = () => setTimeout(() => say('Arrived late'), 700);
$('hold').onpointerdown = () => { t0 = performance.now(); }; $('hold').onpointerup = () => say('Held ' + Math.round(performance.now() - t0));
window.touched = []; for (const t of ['touchstart', 'touchend']) addEventListener(t, (e) => touched.push(t + e.touches.length + e.changedTouches[0].identifier));
window.keys = []; addEventListener('keydown', (e) => keys.push(e.key));
for (let i = 1; i <= 20; i++) { const d = document.createElement('div'); d.role = 'listitem'; d.textContent = 'Item ' + i; $('list').append(d); }
localStorage.setItem('token', 'abc'); document.cookie = 'seen=1';
</script>"""
TWO = HEAD + """<meta name=apple-mobile-web-app-status-bar-style content=default><title>Page Two</title><style>body{margin:0;font:16px sans-serif}button{font:inherit;height:44px}</style>
<button id=top onclick="this.textContent='Pressed'">Top button</button><h2>Second</h2>"""
MANIFEST = {"name": "MCP Test", "short_name": "MCP", "start_url": "/", "scope": "/", "display": "standalone", "icons": [{"src": "/icon.png", "sizes": "192x192", "type": "image/png"}]}
# A 1x1 PNG: check_pwa should notice it isn't the 192x192 the manifest says.
ICON = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        page = {"/": (INDEX, "text/html"), "/two.html": (TWO, "text/html"), "/app.webmanifest": (json.dumps(MANIFEST), "application/manifest+json"), "/icon.png": (ICON, "image/png")}.get(path)
        body, kind = page or ("no", "text/plain")
        body = body if isinstance(body, bytes) else body.encode()
        self.send_response(200 if page else 404)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        if path == "/":
            self.send_header("Set-Cookie", "session=topsecret; HttpOnly")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


class Client:
    def __init__(self, app, extra):
        self.p = subprocess.Popen([app, "mcp"] + extra, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.q, self.n, self.other = queue.Queue(), 0, []
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.p.stdout:
            self.q.put(line)
        self.q.put(None)

    def raw(self, text):
        self.p.stdin.write(text.encode() + b"\n")
        self.p.stdin.flush()

    def get(self, timeout=60):
        line = self.q.get(timeout=timeout)
        return None if line is None else json.loads(line)

    def ask(self, method, params=None, timeout=60):
        self.n += 1
        self.raw(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}))
        r = self.get(timeout)
        assert r and r.get("id") == self.n, f"reply to another request: {r}"
        return r

    def tool(self, name, timeout=90, **args):
        r = self.ask("tools/call", {"name": name, "arguments": args}, timeout)["result"]
        text = "\n".join(c["text"] for c in r["content"] if c["type"] == "text")
        image = next((base64.b64decode(c["data"]) for c in r["content"] if c["type"] == "image"), None)
        return text, r.get("isError", False), image


fails = 0


def check(name, ok, detail=""):
    global fails
    fails += not ok
    d = str(detail).replace("\n", " / ")
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({d[:260 if ok else 1200]})" if d else ""), flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", default=APP)
    ap.add_argument("--shots", help="save the screenshots taken here")
    ap.add_argument("--engines", action="store_true", help="macOS: also switch to the installed engines and back")
    ap.add_argument("--keep", action="store_true", help="leave the app open")
    a = ap.parse_args()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Site)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    sock = f"pwasim-selftest-{os.getpid()}" if WINDOWS else os.path.join(tempfile.mkdtemp(prefix="pwasim"), "mcp.sock")
    c = Client(a.app, ["-mcpSocket", sock])

    def ev(js):
        return c.tool("evaluate", script=js)[0]

    def ref(pattern):
        m = re.search(pattern + r'.*?\[ref=(e\d+)\]', c.tool("snapshot")[0])
        return m.group(1) if m else "e0"

    def shot(name, png):
        if a.shots and png:
            os.makedirs(a.shots, exist_ok=True)
            open(os.path.join(a.shots, f"mcp-{name}.png"), "wb").write(png)

    # ---- protocol
    meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {}, "io.modelcontextprotocol/clientInfo": {"name": "selftest", "version": "1"}}
    r = c.ask("server/discover", {"_meta": meta})["result"]
    check("2026-07-28: server/discover", r["supportedVersions"] == ["2026-07-28"] and r["resultType"] == "complete" and "tools" in r["capabilities"] and len(r["instructions"]) > 100, r["supportedVersions"])
    r = c.ask("tools/list", {"_meta": meta})["result"]
    check("2026-07-28: tools/list", r["resultType"] == "complete" and "ttlMs" in r and len(r["tools"]) >= 17, f'{len(r["tools"])} tools')
    e = c.ask("tools/list", {"_meta": dict(meta, **{"io.modelcontextprotocol/protocolVersion": "1900-01-01"})})["error"]
    check("unknown version is refused", e["code"] == -32022 and "2026-07-28" in e["data"]["supported"], e)
    for v, want in (("2024-11-05", "2024-11-05"), ("2025-11-25", "2025-11-25"), ("1999-01-01", "2025-11-25")):
        r = c.ask("initialize", {"protocolVersion": v, "capabilities": {}, "clientInfo": {"name": "selftest", "version": "1"}})["result"]
        check(f"initialize {v}", r["protocolVersion"] == want and r["serverInfo"]["name"] == "pwasim" and "resultType" not in r, r["protocolVersion"])
    c.raw('{"jsonrpc":"2.0","method":"notifications/initialized"}')
    check("ping", c.ask("ping").get("result") == {})
    tools = c.ask("tools/list")["result"]["tools"]
    check("tool list is well formed", all(re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", t["name"]) and t["inputSchema"]["type"] == "object" and t["description"] and "platforms" not in t for t in tools))
    check("unknown method", c.ask("nope")["error"]["code"] == -32601)
    check("unknown tool", c.ask("tools/call", {"name": "nope"})["error"]["code"] == -32602)
    c.raw("{not json")
    check("bad JSON", c.get()["error"]["code"] == -32700)

    # ---- the app starts at the first call
    t0 = time.time()
    text, err, _ = c.tool("status", timeout=240)
    check("first call starts the app", not err and "Device:" in text, f"{time.time() - t0:.1f} s; {text[:120]}")
    if err:
        sys.exit(1)
    try:
        c.tool("configure", device="iphone-17e", orientation="portrait", dark_mode=False, permissions={}) if "Page: http" in text else c.tool("configure", device="iphone-17e", orientation="portrait", dark_mode=False)
        text, err, _ = c.tool("navigate", url=f"localhost:{PORT}/")
        check("navigate", not err and "MCP Test" in text and "HTTP 200" in text, text)
        c.tool("configure", permissions={"notifications": "ask", "geolocation": "ask"})

        # ---- reading
        snap, err, _ = c.tool("snapshot")
        wants = ['heading "Hello agent"', 'button "Count 0"', 'textbox "Name"', 'value="old"', '[disabled]', 'options="Gold | Silver"', 'link "Second page"', '(off screen)', 'checkbox "Agree"']
        check("snapshot", not err and all(w in snap for w in wants), [w for w in wants if w not in snap] or snap)
        only, _, _ = c.tool("snapshot", interactive_only=True, visible_only=True)
        check("snapshot: controls on screen only", "Count 0" in only and "Far down" not in only and "Item 1" not in only, len(only))
        text, err, png = c.tool("screenshot")
        size = struct.unpack(">II", png[16:24]) if png else None
        shot("page", png)
        check("screenshot: 1 px per point", size == (390, 844), f"{size} {text}")
        _, _, png = c.tool("screenshot", full_resolution=True)
        check("screenshot: device pixels", png and struct.unpack(">II", png[16:24]) == (1170, 2532))

        # ---- console, errors, network
        text, _, _ = c.tool("navigate", action="reload")
        logs, _, _ = c.tool("console_logs")
        check("console_logs", "[log] start {a: 1, b: [1, 2]}" in logs and "[warning] careful" in logs and logs.count("careful") == 1, logs)
        text, _, _ = c.tool("tap", selector="#boom")
        check("tap reports an uncaught error", "went boom" in text, text)
        logs, _, _ = c.tool("console_logs", level="error")
        check("console_logs: errors only", "went boom" in logs and "careful" not in logs and logs.count("went boom") == 1, logs)
        c.tool("tap", selector="#miss")
        net, _, _ = c.tool("network_requests")
        bad, _, _ = c.tool("network_requests", failed_only=True)
        check("network_requests", f"GET {BASE}/ [document] 200" in net and "/missing.json" in bad and "404" in bad and "[document]" not in bad, net)

        # ---- touch
        text, err, _ = c.tool("tap", ref=ref('button "Count'))
        check("tap by ref", not err and "Count 1" in ev("count.textContent") and ev("window.trusted") == "true", text)
        check("a tap sends touch events and logs no error", ev("touched.slice(-2).join()") == "touchstart11,touchend01" and "Errors" not in text, ev("touched.join()") + " " + text)
        box = re.search(r'button "Count 1".*? @(\d+),(\d+) (\d+)×(\d+)', c.tool("snapshot")[0])
        x, y, w, h = map(int, box.groups())
        c.tool("tap", x=x + w / 2, y=y + h / 2)
        check("tap by position", ev("count.textContent") == "Count 2")
        c.tool("tap", selector="#count", kind="double_tap")
        check("double tap", ev("count.textContent") == "Count 4", ev("count.textContent"))
        text, err, _ = c.tool("tap", selector="#covered")
        check("tap refuses a covered element", err and "covered by" in text, text)
        text, err, _ = c.tool("tap", selector="#off")
        check("tap refuses a disabled element", err and "disabled" in text, text)
        text, err, _ = c.tool("tap", ref="e9999")
        check("tap with a stale ref", err and "snapshot" in text, text)
        c.tool("tap", selector="#hold", kind="long_press")
        held = int(re.sub(r"\D", "", ev("out.textContent")) or 0)
        check("long press", held >= 500, f"{held} ms")
        # A page busy for a moment must not squash a gesture into nothing. Several moments, to hit the press itself.
        busy = "setTimeout(() => { const e = performance.now() + 900; while (performance.now() < e); }, %d)"
        bad = []
        for d in (10, 20, 30, 120, 160, 220):
            ev("hold.scrollIntoView({block: 'center'})"); ev(busy % d)
            c.tool("tap", selector="#hold", kind="long_press")
            if int(re.sub(r"\D", "", ev("out.textContent")) or 0) < 500: bad.append(f"hold at {d} ms")
            ev("scrollTo(0, 0)"); ev(busy % d)
            if "The page scrolled" not in c.tool("swipe", direction="down")[0]: bad.append(f"swipe at {d} ms")
        check("long press and swipe on a busy page", not bad, ", ".join(bad))
        ev("scrollTo(0, 0)")
        text, err, _ = c.tool("swipe", direction="down")
        check("swipe scrolls the page and glides", not err and "The page scrolled from 0 to" in text and float(ev("scrollY")) > 300, text)
        c.tool("swipe", direction="up", distance=700)
        c.tool("swipe", direction="up", distance=700)
        check("swipe back to the top", ev("scrollY") == "0", ev("scrollY"))
        text, _, _ = c.tool("swipe", direction="down", selector="#list", distance=80, hold_ms=200)
        check("swipe inside a list", float(ev("list.scrollTop")) > 40 and "Items" in text, text)
        ev("scrollTo(0, 0)")
        text, err, _ = c.tool("tap", selector="#far")
        check("tap scrolls to the element first", not err and float(ev("scrollY")) > 500, text)

        # ---- keyboard
        text, err, _ = c.tool("type", selector="#name", text="Zahra زهرا", submit=True)
        check("type replaces and submits", not err and ev("out.textContent") == "Sent Zahra زهرا", text)
        c.tool("type", selector="#name", text="!", append=True)
        check("type appends", ev("document.getElementById('name').value") == "Zahra زهرا!", ev("document.getElementById('name').value"))
        c.tool("type", selector="#name", text="")
        check("type empty clears", ev("document.getElementById('name').value.length") == "0")
        c.tool("type", selector="#pw", text="hunter2")
        check("password stays out of the snapshot", "hunter2" not in c.tool("snapshot")[0] and ev("pw.value.length") == "7")
        c.tool("type", selector="#metal", text="Silver")
        c.tool("type", selector="#day", text="2026-03-21")
        check("type sets a select and a date", ev("metal.value + day.value") == "ag2026-03-21", ev("metal.value + day.value"))
        text, err, _ = c.tool("type", selector="#metal", text="Lead")
        check("type lists the options when one is wrong", err and "Gold | Silver" in text, text)
        c.tool("type", selector="#notes", text="ab")
        ev("window.keys.length = 0")
        for k in ("c", "Backspace", "Enter", "ArrowLeft", "Shift+Tab"):
            c.tool("press_key", key=k)
        check("press_key", ev("keys.join()") in ("c,Backspace,Enter,ArrowLeft,Tab", "c,Backspace,Enter,ArrowLeft,Shift,Tab") and ev("notes.value") == '"ab\\n"'.replace('"', "").replace("\\n", "\n"), ev("keys.join()") + " " + ev("JSON.stringify(notes.value)"))

        # ---- script and waiting
        check("evaluate: expression", ev("1 + 1;") == "2")
        check("evaluate: await", ev("await new Promise((r) => setTimeout(() => r({ok: true}), 50))") == "{ok: true}")
        check("evaluate: statements", ev("const a = 2; return a * 21;") == "42")
        text, err, _ = c.tool("evaluate", script="nothing.here")
        check("evaluate: run-time error", err and "ReferenceError" in text, text)
        text, err, _ = c.tool("evaluate", script="let = = 3")
        check("evaluate: syntax error", err and "SyntaxError" in text, text)
        text, err, _ = c.tool("evaluate", script="new Promise((r) => setTimeout(r, 5000))", timeout_ms=700)
        check("evaluate: timeout", err and "within" in text, text)
        c.tool("tap", selector="#late")
        text, err, _ = c.tool("wait_for", text="Arrived late")
        check("wait_for text", not err, text)
        text, err, _ = c.tool("wait_for", expression="window.never", timeout_ms=600)
        check("wait_for gives up", err and "didn't happen" in text, text)

        # ---- dialogs
        text, _, _ = c.tool("tap", selector="#confirm")
        check("confirm opens a dialog", "A dialog opened" in text and "Really?" in text, text)
        text, err, _ = c.tool("evaluate", script="1")
        check("other tools point to the dialog", err and "answer_dialog" in text, text)
        c.tool("answer_dialog", accept=False)
        check("answer_dialog: cancel", ev("out.textContent") == "Confirm false", ev("out.textContent"))
        c.tool("tap", selector="#prompt")
        c.tool("answer_dialog", accept=True, text="Sara")
        check("answer_dialog: prompt text", ev("out.textContent") == "Prompt Sara", ev("out.textContent"))
        text, _, _ = c.tool("tap", selector="#notify")
        check("permission request opens a dialog", "Notifications" in text, text)
        c.tool("answer_dialog", button="Allow")
        c.tool("wait_for", text="Notify granted", timeout_ms=3000)
        check("permission granted from a tap", ev("out.textContent") == "Notify granted", ev("out.textContent"))

        # ---- push
        text, err, _ = c.tool("send_push", title="Gold is up", body="Open to see", navigate=f"{BASE}/two.html")
        check("send_push shows a notification", not err and "Gold is up" in text, text)
        bx = re.search(r"@([\d.]+),([\d.]+) ([\d.]+)×([\d.]+)", text)
        if bx:
            x, y, w, h = map(float, bx.groups())
            text, _, _ = c.tool("tap", x=x + w / 2, y=y + h / 2)
            c.tool("wait_for", text="Second")
            check("tapping the notification opens its page", "two.html" in c.tool("status")[0], text)

        # ---- a page with an opaque status bar: positions still match the screen
        c.tool("navigate", url=f"{BASE}/two.html")
        box = re.search(r'button "Top button".*? @(\d+),(\d+) (\d+)×(\d+)', c.tool("snapshot")[0])
        x, y, w, h = map(int, box.groups())
        c.tool("tap", x=x + 10, y=y + 10)
        _, _, png = c.tool("screenshot")
        shot("opaque-bar", png)
        check("positions include the status bar", y >= 40 and ev("document.getElementById('top').textContent") == "Pressed", f"button at {x},{y}")
        text, err, _ = c.tool("tap", x=100, y=5)
        check("tap outside the page is refused", err and "outside the page" in text, text)
        text, err, _ = c.tool("navigate", action="back")
        check("navigate back", not err and "MCP Test" in text, text)
        text, err, _ = c.tool("navigate", url=f"http://localhost:{PORT + 1}/")
        check("navigate reports a server that is down", err and "Couldn't open" in text, text)
        text, err, _ = c.tool("navigate", url="http://localhost:9/")
        check("navigate reports a blocked port", err and "Couldn't open" in text, text + " | " + c.tool("status")[0])
        c.tool("navigate", url=BASE)

        # ---- device
        text, err, _ = c.tool("configure", orientation="landscape")
        check("rotate", not err and "landscape" in text and ev("innerWidth > innerHeight") == "true" and ev("screen.orientation.type").startswith("landscape"), text)
        text, err, _ = c.tool("configure", rotation=180)
        check("a rotation the device can't take", err and "Allowed" in text, text)
        text, err, _ = c.tool("configure", device="iphone-duo", folded=False, show_safe_areas=False)
        wide = ev("innerWidth + 'x' + innerHeight")
        _, _, png = c.tool("screenshot")
        shot("duo-inner", png)
        c.tool("configure", folded=True)
        check("fold", not err and "unfolded" in text and wide != ev("innerWidth + 'x' + innerHeight"), f"{wide} → {ev('innerWidth + String.fromCharCode(120) + innerHeight')}")
        c.tool("configure", device="iphone-17e", orientation="portrait", dark_mode=True)
        dark = ev("matchMedia('(prefers-color-scheme: dark)').matches")
        c.tool("configure", dark_mode=False)
        check("dark mode", dark == "true" and ev("matchMedia('(prefers-color-scheme: dark)').matches") == "false", dark)
        c.tool("configure", location={"latitude": 35.7, "longitude": 51.4}, permissions={"geolocation": "granted"})
        check("location", ev("await new Promise((ok, no) => navigator.geolocation.getCurrentPosition((p) => ok(p.coords.latitude), (e) => ok(e.message)))") == "35.7")

        # ---- PWA check and storage
        text, err, _ = c.tool("check_pwa")
        check("check_pwa", not err and "control(s) reach into the unsafe area" in text and "Under the bar" in text and "smaller than 44×44" in text and "Icon size differs" in text and "PASS  viewport-fit=cover" in text, text)
        text, _, _ = c.tool("storage")
        check("storage", "token = abc" in text and "seen = 1" in text and "topsecret" not in text and "session = (HttpOnly" in text, text)
        ev("localStorage.setItem('extra', 'x')")
        text, err, _ = c.tool("storage", action="clear")
        check("storage: clear", not err and "extra" not in c.tool("storage")[0], text)

        if a.engines:
            for eng in re.findall(r"(ios-[\d.]+) \(installed\)", c.tool("status")[0]) + ["system"]:
                text, err, _ = c.tool("set_engine", engine=eng)
                text, err, _ = c.tool("status", timeout=120)
                want = "System WebKit" if eng == "system" else f"iOS {eng[4:]} engine"
                c.tool("wait_for", text="Hello agent")
                ok = not err and want in text
                c.tool("navigate", action="reload")
                c.tool("tap", ref=ref('button "Count'))
                c.tool("tap", selector="#boom")
                logs = c.tool("console_logs")[0]
                check(f"set_engine {eng}: page, tap, console, network", ok and ev("count.textContent") == "Count 1" and "start {a: 1" in logs and "went boom" in logs and "[document] 200" in c.tool("network_requests")[0], text.split("\n")[4])
    except Exception as e:
        check("no exception", False, repr(e))

    # ---- shutdown
    if not a.keep:
        c.tool("evaluate", script="1")
    c.p.stdin.close()
    try:
        code = c.p.wait(15)
    except subprocess.TimeoutExpired:
        code = "still running"
    check("exits when stdin closes", code == 0, code)
    print("all MCP checks pass" if not fails else f"{fails} MCP check(s) failed", flush=True)
    if not a.keep:
        # Only the copy this test started: it is the one with our socket on its command line.
        if WINDOWS:
            subprocess.run(["powershell", "-NoProfile", "-Command", f"Get-CimInstance Win32_Process | ? {{ $_.Name -eq 'PWASim.exe' -and $_.CommandLine -like '*{sock}*' }} | % {{ Stop-Process -Id $_.ProcessId }}"], check=False)
        else:
            subprocess.run(["pkill", "-f", "--", f"-mcpSocket {sock}"], check=False)
    server.shutdown()
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
