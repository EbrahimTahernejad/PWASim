#!/usr/bin/env python3
"""Run PWASim's posture self-test on every device and check what the page reports.

For each device in shared/devices.json this launches PWASim (build/PWASim.app on
macOS; the Windows build with --app windows/publish/PWASim.exe) with
`-selfTest YES -quitAfterSelfTest YES`, loads the bundled test page with
`?report=` pointing at a local collector, and then checks that every orientation
the catalogue lists was reported with the catalogue's values:

  screen.orientation type and angle, env(safe-area-inset-*), innerWidth x innerHeight,
  clientHeight (= innerHeight - smallViewportInset), devicePixelRatio, standalone.

Usage: scripts/selftest.py [--app PATH] [--shots DIR] [--device ID ...]
Exit status is 1 if any expected posture is missing or wrong. Standard library only.
"""
import argparse, http.server, json, os, subprocess, sys, threading

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build", "PWASim.app", "Contents", "MacOS", "PWASim")
PORT = 8766
reports = []


class Collector(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        try:
            reports.append(json.loads(body))
        except ValueError:
            pass
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()

    def log_message(self, *a):
        pass


def expected(device):
    """Every (screen, orientation) the catalogue lists, as the page should report it."""
    out = []
    for key, screen in device["screens"].items():
        w, h = screen["size"]
        for a, o in screen["orientations"].items():
            a = int(a)
            iw, ih = (h, w) if a in (90, 270) else (w, h)
            svi = o.get("smallViewportInset", screen.get("smallViewportInset", 0))
            out.append({
                "screen": key, "orientation": f'{o["type"]}/{o.get("angle", a)}',
                "insets": [float(x) for x in o["insets"]], "size": [iw, ih], "clientHeight": round(ih - svi),
            })
    return out


def run(app, device, shots, timeout):
    start = len(reports)
    url = f"http://localhost:47811/test/?report=http://localhost:{PORT}/report&label=selftest"
    args = [app, "-device", device["id"], "-url", url, "-selfTest", "YES", "-quitAfterSelfTest", "YES",
            "-selfTestPause", "2.5"]
    if shots:
        args += ["-selfTestShots", shots]
    try:
        subprocess.run(args, timeout=timeout, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        print(f"  timed out after {timeout}s")
    got = [r["r"] for r in reports[start:] if r.get("label") == "selftest" and isinstance(r.get("r"), dict)]
    failures = []
    for e in expected(device):
        match = [r for r in got if r.get("orientation") == e["orientation"]
                 and [float(x) for x in r.get("insets", [])] == e["insets"]
                 and [r.get("innerWidth"), r.get("innerHeight")] == e["size"]]
        if not match:
            seen = sorted({(r.get("orientation"), tuple(r.get("insets", [])), r.get("innerWidth"), r.get("innerHeight")) for r in got})
            failures.append(f'{e["screen"]} {e["orientation"]}: no report with insets {e["insets"]} and {e["size"][0]}x{e["size"][1]} (seen: {seen})')
            continue
        r = match[-1]
        if r.get("clientHeight") != e["clientHeight"]:
            failures.append(f'{e["screen"]} {e["orientation"]}: clientHeight {r.get("clientHeight")}, expected {e["clientHeight"]}')
        if r.get("dpr") != device["scale"]:
            failures.append(f'{e["screen"]} {e["orientation"]}: devicePixelRatio {r.get("dpr")}, expected {device["scale"]}')
        if not (r.get("displayModeStandalone") and r.get("navigatorStandalone")):
            failures.append(f'{e["screen"]} {e["orientation"]}: not standalone')
        if r.get("scrollbarWidth") not in (0, None):
            failures.append(f'{e["screen"]} {e["orientation"]}: scrollbar takes {r.get("scrollbarWidth")}px')
    return len(expected(device)), failures


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--shots", help="save a screenshot per posture into this folder")
    p.add_argument("--device", action="append", help="only these device ids")
    p.add_argument("--timeout", type=int, default=180)
    p.add_argument("--app", default=APP, help="the PWASim executable (default: the macOS build)")
    a = p.parse_args()
    if not os.path.exists(a.app):
        sys.exit(f"{a.app} not found: build it first (scripts/build-macos.sh, or windows/README in docs/windows.md)")
    if a.shots:
        os.makedirs(a.shots, exist_ok=True)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Collector)
    threading.Thread(target=server.serve_forever, daemon=True).start()

    devices = json.load(open(os.path.join(ROOT, "shared", "devices.json")))["devices"]
    if a.device:
        devices = [d for d in devices if d["id"] in a.device]
    bad = 0
    for d in devices:
        print(f'{d["name"]} ({d["id"]})', flush=True)
        n, failures = run(a.app, d, a.shots, a.timeout)
        for f in failures:
            print(f"  FAIL {f}")
        print(f"  {len(failures)} problem(s)" if failures else f"  all {n} postures match", flush=True)
        bad += len(failures)
    server.shutdown()
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
