// Touch self-test: drives shared/runtime/pwasim-runtime.js in a real WKWebView with real mouse
// events (NSEvent, so the page sees isTrusted events) and checks finger scrolling.
//
//   xcrun swiftc -O scripts/touch-selftest.swift -o build/touch-selftest
//   build/touch-selftest shared/runtime/pwasim-runtime.js
//
// The window sits off-screen and never shows. WebKit doesn't run animation frames for a window it
// thinks is hidden, so window-occlusion detection is turned off for this web view (a WKWebView
// testing switch; PWASim itself doesn't use it). Exit code 0 = every case passed.
import AppKit
import WebKit

let runtimePath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "shared/runtime/pwasim-runtime.js"
guard let runtime = try? String(contentsOfFile: runtimePath, encoding: .utf8) else {
    FileHandle.standardError.write("cannot read \(runtimePath)\n".data(using: .utf8)!); exit(2)
}

let W: CGFloat = 400, H: CGFloat = 800
let rows = (0..<120).map { "<p class=r>Row \($0) — some selectable text here</p>" }.joined()
let innerRows = (0..<60).map { "<div class=i>Inner \($0)</div>" }.joined()
let page = """
<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width">
<style>body{margin:0;font:16px -apple-system,system-ui}.r{margin:0;padding:12px;border-bottom:1px solid #ddd}
.i{padding:8px;border-bottom:1px solid #eee}#inner{height:240px;overflow:auto;margin:12px;border:2px solid #888}
#nopan{touch-action:none;background:#fde;padding:20px;margin:12px}</style>
<button id=btn style="margin:12px;font-size:18px">Tap me</button>
<div id=inner>\(innerRows)</div><div id=nopan>touch-action:none</div>\(rows)
<script>const st={clicks:0,pc:0};btn.onclick=()=>st.clicks++;addEventListener('pointercancel',()=>st.pc++);</script>
"""

/// Records the runtime's `overscroll` messages, as PWASim's host receives them.
final class HostRecorder: NSObject, WKScriptMessageHandler {
    var last = CGPoint.zero, maxY: CGFloat = 0, minY: CGFloat = 0, count = 0
    func reset() { last = .zero; maxY = 0; minY = 0; count = 0 }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let b = message.body as? [String: Any], b["type"] as? String == "overscroll" else { return }
        let x = (b["x"] as? NSNumber)?.doubleValue ?? 0, y = (b["y"] as? NSNumber)?.doubleValue ?? 0
        last = CGPoint(x: x, y: y); maxY = max(maxY, y); minY = min(minY, y); count += 1
    }
}
let recorder = HostRecorder()

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let win = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: W, height: H), styleMask: [.borderless], backing: .buffered, defer: false)
win.ignoresMouseEvents = true
let cfg = WKWebViewConfiguration()
cfg.userContentController.addUserScript(WKUserScript(source: "window.__pwasimInitial={touch:true};\n" + runtime, injectionTime: .atDocumentStart, forMainFrameOnly: false))
cfg.userContentController.add(recorder, name: "pwasim")
let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: W, height: H), configuration: cfg)
win.contentView = wv
let occlusion = Selector(("_setWindowOcclusionDetectionEnabled:"))
if wv.responds(to: occlusion) {
    typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(wv.method(for: occlusion), to: SetBool.self)(wv, occlusion, false)
}
win.orderFrontRegardless()

func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func js(_ s: String) -> Any? {
    var out: Any?; var done = false
    wv.evaluateJavaScript(s) { r, _ in out = r; done = true }
    let end = Date().addingTimeInterval(10)
    while !done && Date() < end { wait(0.01) }
    return out
}
func num(_ s: String) -> Double { (js(s) as? NSNumber)?.doubleValue ?? .nan }
var eventNumber = 0
func ev(_ t: NSEvent.EventType, _ x: CGFloat, _ yTop: CGFloat) {
    eventNumber += 1
    let e = NSEvent.mouseEvent(with: t, location: NSPoint(x: x, y: H - yTop), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                               context: nil, eventNumber: eventNumber, clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1)!
    win.sendEvent(e)
}
/// Press at (x1,y1), wait `hold`, move to (x2,y2) in `steps` steps `ms` apart, wait `pause`, release.
func drag(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, steps: Int = 10, ms: Double = 16, hold: Double = 0, pause: Double = 0) {
    ev(.leftMouseDown, x1, y1); wait(0.016 + hold)
    for i in 1...max(1, steps) {
        let f = CGFloat(i) / CGFloat(max(1, steps))
        ev(.leftMouseDragged, x1 + (x2 - x1) * f, y1 + (y2 - y1) * f); wait(ms / 1000)
    }
    wait(pause); ev(.leftMouseUp, x2, y2)
}
func reset() {
    wait(3)   // let any glide end
    _ = js("scrollTo(0,0);inner.scrollTop=0;getSelection().removeAllRanges();st.clicks=0;st.pc=0;document.documentElement.style.overscrollBehavior='';1")
    wait(0.3)
    recorder.reset()
}
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String) {
    print("\(ok ? "PASS" : "FAIL")  \(name)  (\(detail))")
    if !ok { failures += 1 }
}

wv.loadHTMLString(page, baseURL: URL(string: "http://localhost/"))
let loadEnd = Date().addingTimeInterval(15)
while (wv.isLoading || js("document.readyState") as? String != "complete") && Date() < loadEnd { wait(0.05) }
wait(0.5)
_ = js("window.__f=0;(function t(){__f++;requestAnimationFrame(t)})();1"); wait(0.5)
let fps = num("__f") * 2
print("animation frames: \(Int(fps))/s")

let rowsY = CGFloat(num("document.querySelector('.r').getBoundingClientRect().top+40"))
let innerY = CGFloat(num("inner.getBoundingClientRect().top+100"))
let zoneY = CGFloat(num("nopan.getBoundingClientRect().top+20"))
let btnY = CGFloat(num("btn.getBoundingClientRect().top+10"))

// 1. A flick scrolls with the finger, then keeps gliding and slows down.
drag(150, rowsY + 300, 150, rowsY); wait(0.03)
let y1a = num("scrollY"); wait(0.2); let y1b = num("scrollY"); wait(2); let y1c = num("scrollY")
check("flick scrolls and glides", y1a >= 250 && y1b > y1a + 20 && y1c > y1b, "at release \(Int(y1a)), +200 ms \(Int(y1b)), settled \(Int(y1c))")
check("a pan sends pointercancel", num("st.pc") >= 1, "pointercancel \(Int(num("st.pc")))")
reset()

// 2. Held still before release: scrolls, no glide.
drag(150, rowsY + 300, 150, rowsY + 100, pause: 0.3); wait(0.03)
let y2a = num("scrollY"); wait(1); let y2b = num("scrollY")
check("drag, hold, release: no glide", abs(y2a - 180) <= 2 && y2b == y2a, "at release \(Int(y2a)), 1 s later \(Int(y2b))")
reset()

// 3. Inside a scrollable box the box scrolls, the page doesn't.
drag(150, innerY + 100, 150, innerY - 50, ms: 30, pause: 0.2); wait(0.1)
check("inner scroller takes the pan", num("inner.scrollTop") >= 120 && num("scrollY") == 0, "inner \(Int(num("inner.scrollTop"))), page \(Int(num("scrollY")))")
reset()

// 4. touch-action: none blocks the pan.
drag(150, zoneY, 150, zoneY - 150, ms: 30); wait(0.3)
check("touch-action: none doesn't pan", num("scrollY") == 0, "page \(Int(num("scrollY")))")
reset()

// 5. A tap is a click.
drag(40, btnY, 40, btnY, steps: 1, ms: 30); wait(0.3)
check("tap clicks once", num("st.clicks") == 1, "clicks \(Int(num("st.clicks")))")
reset()

// 6. Long press, then drag: selects text instead of panning.
drag(60, rowsY, 250, rowsY + 60, ms: 30, hold: 0.6); wait(0.3)
let sel = (js("getSelection().toString()") as? String) ?? ""
check("long press + drag selects", sel.contains("Row") && num("scrollY") == 0, "selection \(sel.count) chars, page \(Int(num("scrollY")))")
reset()

// 7. A press during a glide stops it and doesn't click.
drag(150, rowsY + 300, 150, rowsY); wait(0.2)
ev(.leftMouseDown, 40, btnY); wait(0.05); ev(.leftMouseUp, 40, btnY)
let y7a = num("scrollY"); wait(0.5); let y7b = num("scrollY")
check("press during a glide stops it, no click", y7b == y7a && num("st.clicks") == 0, "\(Int(y7a)) → \(Int(y7b)), clicks \(Int(num("st.clicks")))")

reset()

// Rubber band. The stretch follows UIKit's curve, measured on iPadOS 27:
// f(x) = (1 - 1/(x * 0.55 / d + 1)) * d, x = finger distance past the edge, d = scroller size.
func rubber(_ x: Double, _ d: Double) -> Double { (1 - 1 / (x * 0.55 / d + 1)) * d }

// 8. Pulling the page down at its top: the host is told to move the page; it springs back.
//    Ten 30 pt steps; the first one starts the pan and isn't applied, so the finger is 270 pt past.
drag(150, rowsY, 150, rowsY + 300, steps: 10, ms: 30, pause: 0.4)
let held = recorder.maxY, want8 = rubber(270, Double(H))
wait(1.5)
check("page stretches by UIKit's curve", abs(held - want8) < 1.5, "held \(String(format: "%.1f", held)) pt, curve \(String(format: "%.1f", want8)) pt")
check("page springs back", recorder.last == .zero && num("scrollY") == 0, "last \(recorder.last.y), page \(Int(num("scrollY")))")
reset()

// 9. Pulling down on an inner scroller when it and the page are both at their tops: nothing can
//    move, so the outermost that may stretch takes it, the page. With the page's overflow hidden,
//    the inner scroller stretches itself (its children move) and springs back.
_ = js("scrollTo(0, 0); 1")
drag(150, innerY - 60, 150, innerY + 90, steps: 5, ms: 30, pause: 0.3)
let innerShift = num("parseFloat((inner.firstElementChild.style.translate || '0 0').split(' ')[1]) || 0")
wait(1.5)
check("pull at the very top goes to the page (outermost)", recorder.maxY > 10 && innerShift == 0, "page \(Int(recorder.maxY)) pt, inner \(innerShift)")
reset()
_ = js("document.documentElement.style.overflow='hidden';1"); wait(0.2)
drag(150, innerY - 60, 150, innerY + 90, steps: 5, ms: 30, pause: 0.3)
let innerHeld = num("parseFloat((inner.firstElementChild.style.translate || '0 0').split(' ')[1]) || 0")
let want9 = rubber(120, num("inner.clientHeight"))
wait(1.5)
let innerAfter = js("inner.firstElementChild.style.translate") as? String ?? "?"
check("page can't scroll: the inner scroller stretches", abs(innerHeld - want9) < 1.5 && recorder.maxY == 0, "held \(String(format: "%.1f", innerHeld)), curve \(String(format: "%.1f", want9)), page \(recorder.maxY)")
check("inner springs back", innerAfter.isEmpty, "translate '\(innerAfter)'")
_ = js("document.documentElement.style.overflow='';1")
reset()

// 10. A flick toward the top that reaches it still moving overshoots, then comes back.
_ = js("scrollTo(0, 400); 1"); wait(0.3)
drag(150, 200, 150, 500, steps: 6, ms: 16); wait(2.5)
check("glide into the edge overshoots and returns", recorder.maxY > 5 && recorder.last == .zero && num("scrollY") == 0, "peak \(String(format: "%.1f", recorder.maxY)) pt, page \(Int(num("scrollY")))")
reset()

// 11. overscroll-behavior: none on the page: no stretch.
_ = js("document.documentElement.style.overscrollBehavior='none';1")
drag(150, rowsY, 150, rowsY + 200, steps: 8, ms: 30, pause: 0.2); wait(0.5)
check("overscroll-behavior: none stops the stretch", recorder.count == 0, "\(recorder.count) messages")

print(failures == 0 ? "all touch cases pass" : "\(failures) touch case(s) failed")
exit(failures == 0 ? 0 : 1)
