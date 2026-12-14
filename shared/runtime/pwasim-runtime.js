/*
 * PWASim page runtime. Injected at document start into every frame, after
 * `window.__pwasimInitial` (the device state) is defined by the host.
 *
 * What WebKit's own APIs already give us (set natively, not here):
 *   - display-mode: standalone   (_WKApplicationManifest on the configuration)
 *   - navigator.standalone       (WKPreferences._setStandalone:)
 *   - the iPhone user agent      (WKWebView.customUserAgent)
 *   - devicePixelRatio           (WKWebView._setOverrideDeviceScaleFactor:)
 *   - the viewport size, resize events, svh/lvh (frame + minimum/maximumViewportInset)
 *
 * What macOS WebKit cannot do, so this file fakes it:
 *   - env(safe-area-inset-*): WebKit wires unobscuredSafeAreaInsets on iOS only
 *     (WebPage.cpp, #if PLATFORM(IOS_FAMILY)). We rewrite env()/constant() into
 *     var(--pwasim-sai-*) in every stylesheet, inline style and constructed sheet.
 *   - screen.orientation / window.orientation / orientationchange
 *   - screen.width/height (iOS reports the main screen in points)
 *   - (hover)/(pointer) media features, in CSS @media rules and matchMedia()
 *   - touch: ontouchstart, maxTouchPoints, platform, and touch events from the mouse
 */
(() => {
  'use strict';
  if (window.__pwasim) return;

  const S = Object.assign({
    insets: { top: 0, right: 0, bottom: 0, left: 0 },
    type: 'portrait-primary', angle: 0,
    screen: [390, 844],
    platform: 'iPhone', maxTouchPoints: 5,
    touch: true,
  }, window.__pwasimInitial || {});

  const host = (msg) => {
    try { window.webkit.messageHandlers.pwasim.postMessage(msg); } catch (_) { /* not in PWASim */ }
  };

  // ---------------------------------------------------------------- safe areas
  // Hosts whose WebKit can't do these natively turn the shims on (the Windows host does;
  // the macOS host gets them from WebKit SPI): `(display-mode: standalone)` in media queries,
  // and `svh` units, which a non-iOS WebKit makes equal to `vh`.
  const SH = S.shims || {};
  const VAR = (side) => `--pwasim-sai-${side}`;
  const ENV_RX = /\b(?:env|constant)\(\s*safe-area-(?:max-)?inset-(top|right|bottom|left)\s*(?=[,)])/g;
  const SV_RX = /(^|[^\w.-])(-?(?:\d+\.?\d*|\.\d+))sv(h|b)\b/g;
  const needs = (t) => !!t && (t.indexOf('safe-area') !== -1 || (SH.svh && /\dsv[hb]\b/.test(t)));
  const rewriteText = (t) => {
    if (!needs(t)) return t;
    if (t.indexOf('safe-area') !== -1) t = t.replace(ENV_RX, (_, side) => `var(${VAR(side)}`);
    if (SH.svh) t = t.replace(SV_RX, (_, pre, n) => `${pre}calc(${n} * (1vh - var(--pwasim-svi) / 100))`);
    return t;
  };

  const STYLE_ID = '__pwasim-safe-area';
  const varsCSS = () => `:root:root{${['top', 'right', 'bottom', 'left'].map((k) => `${VAR(k)}:${S.insets[k]}px`).join(';')};--pwasim-svi:${S.svi || 0}px}`;
  function ensureVarsStyle() {
    let el = document.getElementById(STYLE_ID);
    if (!el) {
      el = document.createElement('style');
      el.id = STYLE_ID;
      el.setAttribute('data-pwasim', '');
      (document.head || document.documentElement).appendChild(el);
    }
    const css = varsCSS();
    if (el.textContent !== css) el.textContent = css;
  }

  // (hover)/(pointer) as an iPhone answers them.
  const MQ_TRUE = '(min-width: 0px)';
  const MQ_FALSE = '(max-width: -1px)';
  const MQ_RX = /\(\s*(any-)?(hover|pointer)\s*(?::\s*(none|hover|coarse|fine)\s*)?\)/g;
  const DM_RX = /\(\s*display-mode\s*:\s*([a-z-]+)\s*\)/g;
  function rewriteMedia(q) {
    if (q && SH.displayMode && q.indexOf('display-mode') !== -1) {
      q = q.replace(DM_RX, (_, v) => (v === 'standalone' ? MQ_TRUE : MQ_FALSE));
    }
    if (!q || !/hover|pointer/.test(q)) return q;
    return q.replace(MQ_RX, (_, any, feat, val) => {
      if (!val) return feat === 'pointer' ? MQ_TRUE : MQ_FALSE; // (pointer) true, (hover) false
      if (feat === 'hover') return val === 'none' ? MQ_TRUE : MQ_FALSE;
      return val === 'coarse' ? MQ_TRUE : MQ_FALSE;
    });
  }

  const done = new WeakSet();
  function fixRules(rules) {
    if (!rules) return;
    for (let i = 0; i < rules.length; i++) {
      const r = rules[i];
      if (r.media && r.type === 4 /* CSSMediaRule */) {
        const t = r.media.mediaText, n = rewriteMedia(t);
        if (n !== t) { try { r.media.mediaText = n; } catch (_) {} }
      }
      if (r.style) {
        const t = r.style.cssText;
        if (needs(t)) {
          const n = rewriteText(t);
          if (n !== t) r.style.cssText = n;
        }
      }
      if (r.cssRules) fixRules(r.cssRules);
    }
  }
  function fixSheet(sheet) {
    if (!sheet || done.has(sheet)) return;
    let rules;
    try { rules = sheet.cssRules; } catch (_) {
      // Cross-origin sheet without CORS: the host fetches it for us.
      const owner = sheet.ownerNode;
      if (owner && owner.href && !owner.__pwasimFetched) {
        owner.__pwasimFetched = true;
        crossOrigin(owner);
      }
      return;
    }
    done.add(sheet);
    fixRules(rules);
  }
  async function crossOrigin(link) {
    try {
      const text = await window.webkit.messageHandlers.pwasimFetch.postMessage(link.href);
      if (!needs(text)) return;
      const base = link.href;
      const abs = text.replace(/url\(\s*(['"]?)([^'")]+)\1\s*\)/g, (m, q, u) => {
        if (/^(data:|[a-z]+:)/i.test(u) || u[0] === '#') return m;
        try { return `url(${q}${new URL(u, base).href}${q})`; } catch (_) { return m; }
      });
      const st = document.createElement('style');
      st.setAttribute('data-pwasim-from', base);
      st.textContent = rewriteText(abs);
      if (link.media) st.media = link.media;
      link.after(st);
      link.sheet && (link.sheet.disabled = true);
    } catch (_) { /* leave it */ }
  }
  function fixInline(el) {
    const s = el.getAttribute && el.getAttribute('style');
    if (needs(s)) {
      const n = rewriteText(s);
      if (n !== s) el.setAttribute('style', n);
    }
  }
  function scanRoot(root) {
    const sheets = root.styleSheets || [];
    for (let i = 0; i < sheets.length; i++) fixSheet(sheets[i]);
    const adopted = root.adoptedStyleSheets || [];
    for (let i = 0; i < adopted.length; i++) fixSheet(adopted[i]);
    if (root.querySelectorAll) root.querySelectorAll(SH.svh ? '[style*="safe-area"],[style*="sv"]' : '[style*="safe-area"]').forEach(fixInline);
  }
  const shadowRoots = new Set();
  let queued = false;
  function scanSoon() {
    if (queued) return;
    queued = true;
    queueMicrotask(() => {
      queued = false;
      scanRoot(document);
      shadowRoots.forEach(scanRoot);
      if (document.documentElement && !document.getElementById(STYLE_ID)) ensureVarsStyle();
    });
  }

  // Patch the APIs that add CSS text without touching the DOM.
  const P = CSSStyleSheet.prototype;
  const origInsert = P.insertRule;
  P.insertRule = function (rule, index) { return origInsert.call(this, rewriteMedia(rewriteText(rule)), index); };
  if (P.replaceSync) { const o = P.replaceSync; P.replaceSync = function (t) { done.delete(this); return o.call(this, rewriteText(t)); }; }
  if (P.replace) { const o = P.replace; P.replace = function (t) { done.delete(this); return o.call(this, rewriteText(t)); }; }
  const D = CSSStyleDeclaration.prototype;
  const origSet = D.setProperty;
  D.setProperty = function (p, v, prio) { return origSet.call(this, p, typeof v === 'string' ? rewriteText(v) : v, prio); };
  const origAttach = Element.prototype.attachShadow;
  Element.prototype.attachShadow = function (init) {
    const root = origAttach.call(this, init);
    shadowRoots.add(root);
    observe(root);
    return root;
  };

  const mo = new MutationObserver((records) => {
    for (const r of records) {
      if (r.type === 'attributes') { fixInline(r.target); continue; }
      scanSoon();
    }
  });
  function observe(root) {
    mo.observe(root, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['style'] });
  }
  observe(document);
  // <link rel=stylesheet> finishes loading after it is inserted.
  document.addEventListener('load', (e) => { if (e.target && e.target.tagName === 'LINK') scanSoon(); }, true);
  document.addEventListener('DOMContentLoaded', scanSoon);
  window.addEventListener('load', scanSoon);

  // ---------------------------------------------------------------- screen + orientation
  const def = (obj, prop, get) => { try { Object.defineProperty(obj, prop, { configurable: true, get }); } catch (_) {} };
  const SP = Screen.prototype;
  def(SP, 'width', () => S.screen[0]);
  def(SP, 'height', () => S.screen[1]);
  def(SP, 'availWidth', () => S.screen[0]);
  def(SP, 'availHeight', () => S.screen[1]);
  if (window.ScreenOrientation) {
    def(ScreenOrientation.prototype, 'type', () => S.type);
    def(ScreenOrientation.prototype, 'angle', () => S.angle);
  }
  // window.orientation follows the physical turn; screen.orientation.angle can differ (iPad).
  const wo = () => (S.wo !== undefined ? S.wo : (S.angle === 270 ? -90 : S.angle));
  def(window, 'orientation', wo);
  let onOrient = null;
  Object.defineProperty(window, 'onorientationchange', {
    configurable: true,
    get: () => onOrient,
    set: (fn) => {
      if (onOrient) window.removeEventListener('orientationchange', onOrient);
      onOrient = typeof fn === 'function' ? fn : null;
      if (onOrient) window.addEventListener('orientationchange', onOrient);
    },
  });

  // ---------------------------------------------------------------- navigator + media
  const NP = Navigator.prototype;
  def(NP, 'platform', () => S.platform);
  def(NP, 'maxTouchPoints', () => S.maxTouchPoints);
  if (navigator.standalone === undefined) def(NP, 'standalone', () => true);
  const origMM = window.matchMedia;
  window.matchMedia = function (q) { return origMM.call(window, rewriteMedia(String(q))); };

  // ---------------------------------------------------------------- touch
  if (S.touch && !('ontouchstart' in window)) {
    for (const t of [window, Document.prototype, HTMLElement.prototype, SVGElement.prototype]) {
      for (const n of ['ontouchstart', 'ontouchmove', 'ontouchend', 'ontouchcancel']) {
        const key = Symbol(n);
        try {
          Object.defineProperty(t, n, {
            configurable: true,
            get() { return this[key] || null; },
            set(fn) {
              if (this[key]) this.removeEventListener(n.slice(2), this[key]);
              this[key] = typeof fn === 'function' ? fn : null;
              if (this[key]) this.addEventListener(n.slice(2), this[key]);
            },
          });
        } catch (_) {}
      }
    }
  }
  if (S.touch && typeof window.Touch === 'undefined') {
    window.Touch = class Touch {
      constructor(i) {
        Object.assign(this, { identifier: 0, target: null, clientX: 0, clientY: 0, pageX: 0, pageY: 0, screenX: 0, screenY: 0, radiusX: 11.5, radiusY: 11.5, rotationAngle: 0, force: 1 }, i || {});
      }
    };
    window.TouchEvent = class TouchEvent extends UIEvent {
      constructor(type, init) {
        super(type, init);
        const list = (a) => { const l = Array.from(a || []); l.item = (i) => l[i] || null; return l; };
        this.touches = list(init && init.touches);
        this.targetTouches = list(init && init.targetTouches);
        this.changedTouches = list(init && init.changedTouches);
        this.altKey = !!(init && init.altKey); this.metaKey = !!(init && init.metaKey);
        this.ctrlKey = !!(init && init.ctrlKey); this.shiftKey = !!(init && init.shiftKey);
      }
    };
  }
  // Mouse -> touch: a left-button press becomes one finger. Mouse events still
  // follow, as on iOS, unless the page cancels the touch.
  let finger = null;
  const touchOf = (e, target) => new window.Touch({ identifier: 1, target, clientX: e.clientX, clientY: e.clientY, pageX: e.pageX, pageY: e.pageY, screenX: e.screenX, screenY: e.screenY });
  function fire(type, e) {
    const t = touchOf(e, finger.target);
    const active = type === 'touchend' ? [] : [t];
    const ev = new window.TouchEvent(type, { bubbles: true, cancelable: true, composed: true, view: window, touches: active, targetTouches: active, changedTouches: [t] });
    finger.target.dispatchEvent(ev);
    if (ev.defaultPrevented) finger.cancelled = true;
  }
  if (S.touch) {
    window.addEventListener('pointerdown', (e) => {
      if (e.pointerType !== 'mouse' || e.button !== 0 || !e.isTrusted) return;
      finger = { target: e.composedPath()[0] || e.target, cancelled: false };
      fire('touchstart', e);
    }, true);
    window.addEventListener('pointermove', (e) => { if (finger && e.isTrusted) fire('touchmove', e); }, true);
    const end = (e) => {
      if (!finger || !e.isTrusted) return;
      fire('touchend', e);
      const cancelled = finger.cancelled;
      finger = null;
      if (cancelled) {
        const stop = (ev) => { ev.preventDefault(); ev.stopImmediatePropagation(); };
        window.addEventListener('click', stop, { capture: true, once: true });
        setTimeout(() => window.removeEventListener('click', stop, true), 400);
      }
    };
    window.addEventListener('pointerup', end, true);
    window.addEventListener('pointercancel', end, true);
    for (const n of ['mousedown', 'mouseup']) {
      window.addEventListener(n, (e) => { if (finger && finger.cancelled) { e.preventDefault(); e.stopImmediatePropagation(); } }, true);
    }
  }

  // ---------------------------------------------------------------- finger scrolling
  // A mouse drag is a finger, so it scrolls the page instead of selecting text, and keeps
  // gliding after release with UIScrollView's deceleration. As on iOS:
  //   - text selection and drag-and-drop need a long press first;
  //   - one scroller is chosen when the pan starts (the nearest that can move that way);
  //   - touch-action and a cancelled touchstart/touchmove stop the pan;
  //   - once the pan starts the page gets pointercancel, no more pointer/mouse events, no click;
  //   - a press during a glide stops it and doesn't click.
  if (S.touch) {
    // UILongPressGestureRecognizer defaults, read from UIKit: 0.5 s held within 10 pt is a long press.
    // A press that moves further than that first is a pan (UIScrollView's own threshold isn't public).
    const SLOP = 10;
    const LONG_PRESS = 500;
    const DECEL = 0.998;      // velocity kept per ms: UIScrollView.DecelerationRate.normal, which WKWebView's scroll view uses (read from UIKit)
    const STOP = 0.01;        // pt/ms below which a glide ends
    let g = null, glide = 0, glideAt = 0;   // glideAt: when the glide last moved
    const rootEl = () => document.scrollingElement || document.documentElement;
    const up = (n) => n.parentElement || (n.parentNode && n.parentNode.host) || null;
    const isEditable = (n) => !!(n && n.closest && n.closest('input,textarea,select,[contenteditable]:not([contenteditable="false"])'));
    function allowedAxes(el) {
      let x = true, y = true;
      for (let n = el; n && n.nodeType === 1; n = up(n)) {
        const ta = getComputedStyle(n).touchAction || 'auto';
        if (ta === 'none') return { x: false, y: false };
        if (ta === 'auto' || ta === 'manipulation') continue;
        if (!/pan-(x|left|right)/.test(ta)) x = false;
        if (!/pan-(y|up|down)/.test(ta)) y = false;
      }
      return { x, y };
    }
    // Scroll range of n on an axis as [lo, hi] in scrollLeft/scrollTop units (RTL x runs negative).
    function range(n, ax) {
      const root = n === rootEl();
      const size = ax === 'y' ? (root ? innerHeight : n.clientHeight) : (root ? innerWidth : n.clientWidth);
      const max = Math.max(0, (ax === 'y' ? n.scrollHeight : n.scrollWidth) - size);
      if (!root) {
        const ov = getComputedStyle(n)[ax === 'y' ? 'overflowY' : 'overflowX'];
        if (!/auto|scroll|overlay/.test(ov)) return null;
      }
      if (max < 1) return null;
      const rtl = ax === 'x' && getComputedStyle(n).direction === 'rtl';
      return rtl ? [-max, 0] : [0, max];
    }
    const pos = (n, ax) => (ax === 'y' ? n.scrollTop : n.scrollLeft);
    function canMove(n, ax, delta) {
      const r = range(n, ax);
      if (!r) return false;
      const p = pos(n, ax);
      return delta > 0 ? p < r[1] - 0.5 : p > r[0] + 0.5;
    }
    // Instant even under `scroll-behavior: smooth`; engines older than the 'instant' keyword
    // reject it, and there plain assignment is instant.
    function moveBy(n, dx, dy) {
      const opts = { behavior: 'instant' };
      if (dx) opts.left = pos(n, 'x') + dx;
      if (dy) opts.top = pos(n, 'y') + dy;
      try { if (n === rootEl()) window.scrollTo(opts); else n.scrollTo(opts); }
      catch (_) { if (dx) n.scrollLeft = opts.left; if (dy) n.scrollTop = opts.top; }
    }
    function pickScroller(target, dx, dy, axes) {
      const ax = Math.abs(dy) >= Math.abs(dx) ? 'y' : 'x';
      const order = ax === 'y' ? [['y', dy], ['x', dx]] : [['x', dx], ['y', dy]];
      for (const [a, d] of order) {
        if (!axes[a] || !d) continue;
        for (let n = target; n && n.nodeType === 1; n = up(n)) if (canMove(n, a, d)) return n;
        if (canMove(rootEl(), a, d)) return rootEl();
      }
      return null;
    }
    // True only for a glide that is really moving: when frames are throttled (hidden window,
    // background tab) a pending frame is not a glide the user can see, and a press must act normally.
    const stopGlide = () => {
      if (!glide) return false;
      cancelAnimationFrame(glide); glide = 0;
      return performance.now() - glideAt < 100;
    };
    function startGlide(n, vx, vy) {
      let last = performance.now();
      glideAt = last;
      const step = (now) => {
        const dt = Math.min(50, now - last); last = now;
        const k = Math.pow(DECEL, dt);
        vx *= k; vy *= k;
        const bx = pos(n, 'x'), by = pos(n, 'y');
        moveBy(n, -vx * dt, -vy * dt);
        const stuck = pos(n, 'x') === bx && pos(n, 'y') === by;
        glideAt = now;
        glide = Math.hypot(vx, vy) < STOP || stuck ? 0 : requestAnimationFrame(step);
      };
      glide = requestAnimationFrame(step);
    }
    // Held still for LONG_PRESS before moving: the press selects or drags instead of panning.
    // Measured from the press rather than set by a timer, which a throttled page can run late.
    const isLong = (st) => !st.pan && performance.now() - st.t0 >= LONG_PRESS;
    // WebKit sends selectstart on the press itself, before a long press can be told apart, and
    // that one is cancelled (a pan must not select). So after a long press the selection is
    // made here: from the press point to the pointer, as dragging a selection handle does.
    const caretAt = (x, y) => document.caretRangeFromPoint ? document.caretRangeFromPoint(x, y)
      : (document.caretPositionFromPoint && ((p) => { if (!p) return null; const r = document.createRange(); r.setStart(p.offsetNode, p.offset); return r; })(document.caretPositionFromPoint(x, y)));
    function selectTo(st, e) {
      if (st.noSelect || isEditable(st.target)) return;
      const us = getComputedStyle(st.target.nodeType === 1 ? st.target : st.target.parentElement);
      if ((us.userSelect || us.webkitUserSelect) === 'none') { st.noSelect = true; return; }
      st.anchor = st.anchor || caretAt(st.x0, st.y0);
      const focus = caretAt(e.clientX, e.clientY);
      if (!st.anchor || !focus) return;
      getSelection().setBaseAndExtent(st.anchor.startContainer, st.anchor.startOffset, focus.startContainer, focus.startOffset);
      e.preventDefault();
    }
    const swallowClick = () => {
      const stop = (ev) => { ev.preventDefault(); ev.stopImmediatePropagation(); };
      window.addEventListener('click', stop, { capture: true, once: true });
      setTimeout(() => window.removeEventListener('click', stop, true), 400);
    };

    window.addEventListener('pointerdown', (e) => {
      if (e.pointerType !== 'mouse' || e.button !== 0 || !e.isTrusted) return;
      const target = e.composedPath()[0] || e.target;
      const stopped = stopGlide();
      if (stopped) {
        // A press during a glide only stops it.
        e.preventDefault(); e.stopImmediatePropagation(); swallowClick();
        g = { stopper: true };
        return;
      }
      if (isEditable(target) && target === document.activeElement) { g = null; return; }
      g = { target, t0: performance.now(), x0: e.clientX, y0: e.clientY, x: e.clientX, y: e.clientY, id: e.pointerId, pan: null, samples: [] };
    }, true);

    window.addEventListener('pointermove', (e) => {
      if (!g || !e.isTrusted) return;
      if (g.stopper) { e.stopImmediatePropagation(); return; }
      if (!g.pan) {
        if (isLong(g)) { selectTo(g, e); return; }
        const dx = g.x0 - e.clientX, dy = g.y0 - e.clientY;
        if (Math.hypot(dx, dy) < SLOP) return;
        if (finger && finger.cancelled) { g = null; return; }
        const axes = allowedAxes(g.target);
        const n = (axes.x || axes.y) && pickScroller(g.target, axes.x ? dx : 0, axes.y ? dy : 0, axes);
        if (!n) { g = null; return; }
        g.pan = { n, axes };
        getSelection && getSelection().removeAllRanges();
        try {
          g.target.dispatchEvent(new PointerEvent('pointercancel', { bubbles: true, composed: true, pointerId: e.pointerId, pointerType: e.pointerType, isPrimary: true }));
        } catch (_) {}
      }
      const { n, axes } = g.pan;
      moveBy(n, axes.x ? g.x - e.clientX : 0, axes.y ? g.y - e.clientY : 0);
      g.x = e.clientX; g.y = e.clientY;
      // Event times, not handler times: WebKit hands moves over once per frame, so handlers run late.
      g.samples.push([e.timeStamp, e.clientX, e.clientY]);
      while (g.samples.length > 2 && e.timeStamp - g.samples[0][0] > 100) g.samples.shift();
      e.stopImmediatePropagation();
    }, true);

    const release = (e) => {
      if (!g || !e.isTrusted) return;
      const ended = g; g = null;
      if (ended.stopper) { e.stopImmediatePropagation(); return; }
      if (!ended.pan) return;
      e.stopImmediatePropagation();
      swallowClick();
      if (e.type !== 'pointerup') return;
      // Velocity over the last 100 ms up to the release itself, so a finger that stopped before
      // letting go has (nearly) none and doesn't glide.
      const s = ended.samples.concat([[e.timeStamp, e.clientX, e.clientY]]);
      while (s.length > 2 && e.timeStamp - s[0][0] > 100) s.shift();
      const [t0, x0, y0] = s[0], [t1, x1, y1] = s[s.length - 1];
      const dt = Math.max(1, t1 - t0);
      const vx = ended.pan.axes.x ? (x1 - x0) / dt : 0, vy = ended.pan.axes.y ? (y1 - y0) / dt : 0;
      if (Math.hypot(vx, vy) > STOP * 10) startGlide(ended.pan.n, vx, vy);
    };
    window.addEventListener('pointerup', release, true);
    window.addEventListener('pointercancel', release, true);
    // While a finger is down, no text selection or native drag without a long press, and no
    // mouse events once it pans (iOS sends none during a scroll).
    for (const n of ['selectstart', 'dragstart']) {
      window.addEventListener(n, (e) => { if (g && !g.stopper && !isLong(g)) e.preventDefault(); }, true);
    }
    for (const n of ['mousemove', 'mouseup']) {
      window.addEventListener(n, (e) => { if (g && (g.pan || g.stopper)) e.stopImmediatePropagation(); }, true);
    }
    window.addEventListener('wheel', stopGlide, { capture: true, passive: true });
  }

  // ---------------------------------------------------------------- page facts for the host
  function themeColor() {
    const metas = document.querySelectorAll('meta[name="theme-color"]');
    for (const m of metas) {
      const media = m.getAttribute('media');
      if (!media || origMM.call(window, media).matches) return m.getAttribute('content');
    }
    return null;
  }
  function bgColor() {
    const pick = (el) => el && getComputedStyle(el).backgroundColor;
    const transparent = (c) => !c || c === 'transparent' || /rgba\([^)]*,\s*0\)$/.test(c);
    let c = pick(document.body);
    if (transparent(c)) c = pick(document.documentElement);
    return transparent(c) ? 'rgb(255, 255, 255)' : c;
  }
  let lastFacts = '';
  function report() {
    if (window.top !== window) return;
    const sb = document.querySelector('meta[name="apple-mobile-web-app-status-bar-style"]');
    const vp = document.querySelector('meta[name="viewport"]');
    const facts = {
      type: 'page',
      statusBarStyle: sb ? sb.getAttribute('content') : null,
      themeColor: themeColor(),
      background: document.body ? bgColor() : null,
      viewportFitCover: !!(vp && /viewport-fit\s*=\s*cover/.test(vp.getAttribute('content') || '')),
      title: document.title,
    };
    const s = JSON.stringify(facts);
    if (s !== lastFacts) { lastFacts = s; host(facts); }
  }
  let reportTimer = 0;
  const reportSoon = () => { clearTimeout(reportTimer); reportTimer = setTimeout(report, 50); };
  new MutationObserver(reportSoon).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ['content', 'class', 'style'] });
  document.addEventListener('DOMContentLoaded', reportSoon);
  window.addEventListener('load', reportSoon);
  window.addEventListener('pageshow', () => { lastFacts = ''; reportSoon(); });
  window.addEventListener('transitionend', reportSoon, true);

  // ---------------------------------------------------------------- host API
  window.__pwasim = Object.freeze({
    version: 1,
    state: () => JSON.parse(JSON.stringify(S)),
    update(next) {
      const angleChanged = (next.angle !== undefined && next.angle !== S.angle) || (next.wo !== undefined && next.wo !== S.wo);
      Object.assign(S, next);
      ensureVarsStyle();
      if (angleChanged) {
        window.dispatchEvent(new Event('orientationchange'));
        if (screen.orientation) screen.orientation.dispatchEvent(new Event('change'));
      }
      reportSoon();
    },
  });

  if (document.documentElement) ensureVarsStyle();
  else document.addEventListener('readystatechange', ensureVarsStyle, { once: true });
  scanSoon();
})();
