/*
 * PWASim iOS API surface for an installed home-screen web app. Injected after pwasim-runtime.js.
 *
 * The engine (system WebKit or a downloaded WebKit build) supplies the web platform itself; this
 * file only adds what an iPhone home-screen app has and a macOS WebKit doesn't, or removes what
 * an iPhone lacks:
 *   - APIs gated by the chosen iOS version (Web Push and Badging from 16.4, Declarative Web Push
 *     from 18.4, Wake Lock usable in web apps from 18.4);
 *   - iPhone-only gaps (no Fullscreen API, no orientation lock, no Vibration, no Background Sync);
 *   - notifications, push and badges delivered by PWASim (banners in the device, Dock badge);
 *   - geolocation from PWASim's Location menu.
 * Sources for each rule: docs/research-ios-webkit-landmarks.md.
 */
(() => {
  'use strict';
  if (window.__pwasimApis) return;
  try {

  const S = Object.assign({ ios: '27.2', location: null, permissions: {} }, window.__pwasimInitial || {});
  const origin = location.origin;
  const tell = (m) => { try { window.webkit.messageHandlers.pwasim.postMessage(m); } catch (_) {} };
  const ask = (m) => {
    try { return window.webkit.messageHandlers.pwasimAsk.postMessage(m); }
    catch (e) { return Promise.reject(e); }
  };
  const num = (v) => String(v).split('.').map(Number);
  const atLeast = (v) => { const a = num(S.ios), b = num(v); return a[0] > b[0] || (a[0] === b[0] && (a[1] || 0) >= (b[1] || 0)); };
  const gesture = () => (navigator.userActivation ? navigator.userActivation.isActive : true);
  const hide = (obj, key) => {
    if (!obj) return;
    try { delete obj[key]; } catch (_) {}
    try { if (key in obj) Object.defineProperty(obj, key, { value: undefined, configurable: true, writable: true }); } catch (_) {}
  };
  const define = (obj, key, desc) => { try { Object.defineProperty(obj, key, Object.assign({ configurable: true }, desc)); } catch (_) {} };
  const warn = (m) => console.warn('[PWASim] ' + m);
  const SWR = window.ServiceWorkerRegistration && ServiceWorkerRegistration.prototype;

  // ------------------------------------------------------------ small viewport
  // iOS home-screen apps report documentElement.clientHeight as the *small* viewport (= 100svh),
  // e.g. 657 of 678 on the folded Duo, 812 of 874 on the iPhone 18 Pro (measured). WebKit on macOS
  // reports the full height, so the root element's getter is corrected here.
  const clientHeight = Object.getOwnPropertyDescriptor(Element.prototype, 'clientHeight');
  define(Element.prototype, 'clientHeight', {
    get() {
      const v = clientHeight.get.call(this);
      return this === document.documentElement && S.svi > 0 ? Math.max(0, Math.round(window.innerHeight - S.svi)) : v;
    },
  });

  // ------------------------------------------------------------ iPhone gaps (every version)
  hide(Navigator.prototype, 'vibrate');
  hide(window, 'SyncManager');
  hide(window, 'PeriodicSyncManager');
  if (SWR) { hide(SWR, 'sync'); hide(SWR, 'periodicSync'); }
  for (const k of ['requestFullscreen', 'webkitRequestFullscreen', 'webkitRequestFullScreen']) hide(Element.prototype, k);
  define(Document.prototype, 'fullscreenEnabled', { get: () => false });
  define(Document.prototype, 'webkitFullscreenEnabled', { get: () => false });
  if (window.ScreenOrientation) {
    ScreenOrientation.prototype.lock = function () {
      return Promise.reject(new DOMException('Screen orientation locking is not supported on iPhone.', 'NotSupportedError'));
    };
  }
  hide(window, 'BeforeInstallPromptEvent');

  // ------------------------------------------------------------ version gates
  const pushEra = atLeast('16.4');
  if (!pushEra) {
    for (const k of ['Notification', 'PushManager', 'PushSubscription', 'PushSubscriptionOptions']) hide(window, k);
    if (SWR) { hide(SWR, 'pushManager'); hide(SWR, 'showNotification'); hide(SWR, 'getNotifications'); }
    hide(Navigator.prototype, 'setAppBadge');
    hide(Navigator.prototype, 'clearAppBadge');
    hide(Navigator.prototype, 'wakeLock');
  }
  // Screen Wake Lock: in WebKit since 16.4 (macOS builds may lack it), usable in web apps from 18.4.
  if (pushEra && !('wakeLock' in navigator)) {
    class WakeLockSentinel extends EventTarget {
      constructor() { super(); this.released = false; this.type = 'screen'; this.onrelease = null; }
      release() {
        if (!this.released) { this.released = true; const e = new Event('release'); this.dispatchEvent(e); if (this.onrelease) this.onrelease(e); }
        return Promise.resolve();
      }
    }
    const wakeLock = { request(type = 'screen') {
      if (type !== 'screen') return Promise.reject(new TypeError('Unknown wake lock type'));
      if (document.visibilityState !== 'visible') return Promise.reject(new DOMException('The document is hidden.', 'NotAllowedError'));
      return Promise.resolve(new WakeLockSentinel());
    } };
    window.WakeLockSentinel = WakeLockSentinel;
    define(Navigator.prototype, 'wakeLock', { get: () => wakeLock });
  }
  if (navigator.wakeLock && !atLeast('18.4')) {
    const wl = Object.getPrototypeOf(navigator.wakeLock);
    wl.request = function () {
      return Promise.reject(new DOMException('Screen Wake Lock does not work in home-screen web apps before iOS 18.4.', 'NotAllowedError'));
    };
  }

  // ------------------------------------------------------------ permissions
  const permKey = (kind) => origin + '|' + kind;
  const perm = (kind) => S.permissions[permKey(kind)] || 'default';
  async function requestPerm(kind) {
    const p = perm(kind);
    if (p !== 'default') return p;
    const answer = await ask({ type: 'permission', kind, origin, title: document.title || location.host });
    S.permissions[permKey(kind)] = answer;
    return answer;
  }
  if (navigator.permissions && navigator.permissions.query) {
    const query = navigator.permissions.query.bind(navigator.permissions);
    navigator.permissions.query = function (desc) {
      const name = desc && desc.name;
      if (name === 'geolocation' || name === 'notifications' || name === 'push') {
        const p = perm(name === 'push' ? 'notifications' : name);
        const state = p === 'default' ? 'prompt' : p;
        const status = new EventTarget();
        define(status, 'state', { get: () => state });
        define(status, 'name', { get: () => name });
        status.onchange = null;
        return Promise.resolve(status);
      }
      return query(desc);
    };
  }

  // ------------------------------------------------------------ notifications (16.4+)
  const b64u = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  const unb64u = (s) => {
    const b = atob(String(s).replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((String(s).length + 3) % 4));
    const u = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i); return u.buffer;
  };
  const absolute = (u) => { try { return u ? new URL(u, location.href).href : ''; } catch (_) { return ''; } };
  const notify = (title, o) => tell({
    type: 'notify', origin, title: String(title), body: String((o && o.body) || ''), tag: String((o && o.tag) || ''),
    icon: absolute(o && o.icon), navigate: absolute(o && (o.navigate || (o.data && o.data.url))),
  });

  if (pushEra) {
    class PWASimNotification extends EventTarget {
      constructor(title, options = {}) {
        super();
        if (perm('notifications') !== 'granted') throw new TypeError('Notification permission has not been granted.');
        this.title = String(title);
        Object.assign(this, { body: '', tag: '', icon: '', data: null, silent: false }, options);
        this.onclick = this.onclose = this.onerror = this.onshow = null;
        notify(title, options);
        setTimeout(() => this.dispatchEvent(new Event('show')), 0);
      }
      close() { this.dispatchEvent(new Event('close')); }
      static get permission() { return perm('notifications'); }
      static get maxActions() { return 0; }
      static requestPermission(cb) {
        let pr;
        if (perm('notifications') === 'default' && !gesture()) {
          warn('Notification.requestPermission() was ignored: iOS only prompts from a direct user tap.');
          pr = Promise.resolve('default');
        } else pr = requestPerm('notifications');
        return pr.then((p) => { if (typeof cb === 'function') cb(p); return p; });
      }
    }
    window.Notification = PWASimNotification;

    if (SWR) {
      SWR.showNotification = function (title, options = {}) {
        if (perm('notifications') !== 'granted') return Promise.reject(new TypeError('No notification permission has been granted for this origin.'));
        notify(title, options);
        return Promise.resolve();
      };
      SWR.getNotifications = function () { return Promise.resolve([]); };
    }

    // ---------------------------------------------------------- push
    class PWASimPushSubscription {
      constructor(j, scope) {
        this.endpoint = j.endpoint;
        this.expirationTime = null;
        this.options = Object.freeze({ userVisibleOnly: true, applicationServerKey: j.applicationServerKey ? unb64u(j.applicationServerKey) : null });
        this._keys = j.keys; this._scope = scope;
      }
      getKey(name) { return this._keys[name] ? unb64u(this._keys[name]) : null; }
      toJSON() { return { endpoint: this.endpoint, expirationTime: null, keys: Object.assign({}, this._keys) }; }
      unsubscribe() { return ask({ type: 'unsubscribe', origin, scope: this._scope }).then(() => true); }
    }
    window.PushSubscription = PWASimPushSubscription;

    const managers = new Map();
    let constructing = false;
    function PushManager() { if (!constructing) throw new TypeError('Illegal constructor'); }
    define(PushManager, 'supportedContentEncodings', { get: () => Object.freeze(['aes128gcm']) });
    window.PushManager = PushManager;
    const pushManager = (scope) => {
      if (managers.has(scope)) return managers.get(scope);
      constructing = true; const m = new PushManager(); constructing = false;
      Object.assign(m, {
        async subscribe(opts = {}) {
          if (opts.userVisibleOnly === false) throw new DOMException('Push subscriptions must be user-visible on iOS.', 'NotAllowedError');
          let key = opts.applicationServerKey;
          if (!key) throw new DOMException('applicationServerKey is required.', 'NotSupportedError');
          key = typeof key === 'string' ? key : b64u(key.buffer || key);
          if (unb64u(key).byteLength !== 65) throw new DOMException('applicationServerKey must contain a valid P-256 public key', 'InvalidAccessError');
          if (perm('notifications') === 'default') {
            if (!gesture()) throw new DOMException('Push notification prompting can only be done from a user gesture.', 'NotAllowedError');
            await requestPerm('notifications');
          }
          if (perm('notifications') !== 'granted') throw new DOMException('Push permission was denied.', 'NotAllowedError');
          const j = await ask({ type: 'subscribe', origin, scope, key });
          return new PWASimPushSubscription(j, scope);
        },
        async getSubscription() {
          const j = await ask({ type: 'getSubscription', origin, scope });
          return j ? new PWASimPushSubscription(j, scope) : null;
        },
        permissionState() {
          const p = perm('notifications');
          return Promise.resolve(p === 'default' ? 'prompt' : p);
        },
      });
      managers.set(scope, m);
      return m;
    };
    if (SWR) define(SWR, 'pushManager', { get() { return pushManager(this.scope); } });
    if (atLeast('18.4')) define(window, 'pushManager', { get: () => pushManager(origin + '/') });
    else hide(window, 'pushManager');

    // ---------------------------------------------------------- badging
    Navigator.prototype.setAppBadge = function (n) {
      const count = n === undefined ? -1 : Math.max(0, Math.floor(Number(n)) || 0);
      tell({ type: 'badge', origin, count });
      return Promise.resolve();
    };
    Navigator.prototype.clearAppBadge = function () { tell({ type: 'badge', origin, count: 0 }); return Promise.resolve(); };
  }

  // ------------------------------------------------------------ geolocation
  const watches = new Map();
  let nextWatch = 1;
  const geoError = (code, message) => ({ code, message, PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3 });
  const position = () => {
    const L = S.location;
    if (!L) return null;
    const coords = {
      latitude: L.lat, longitude: L.lon, accuracy: L.accuracy ?? 5, altitude: L.altitude ?? null,
      altitudeAccuracy: L.altitude == null ? null : 10, heading: L.heading ?? null, speed: L.speed ?? null,
    };
    coords.toJSON = () => Object.assign({}, coords);
    const p = { coords, timestamp: Date.now() };
    p.toJSON = () => ({ coords: coords.toJSON(), timestamp: p.timestamp });
    return p;
  };
  const deliver = (w) => {
    const p = position();
    if (p) w.ok(p);
    else if (w.fail) w.fail(geoError(2, 'Location unavailable (PWASim: Device > Location is None).'));
  };
  const geolocation = {
    getCurrentPosition(ok, fail) {
      requestPerm('geolocation').then((p) => {
        if (p !== 'granted') { if (fail) fail(geoError(1, 'User denied Geolocation')); return; }
        setTimeout(() => deliver({ ok, fail }), 30);
      }, () => fail && fail(geoError(2, 'Location unavailable')));
    },
    watchPosition(ok, fail) {
      const id = nextWatch++;
      requestPerm('geolocation').then((p) => {
        if (p !== 'granted') { if (fail) fail(geoError(1, 'User denied Geolocation')); return; }
        watches.set(id, { ok, fail });
        setTimeout(() => deliver({ ok, fail }), 30);
      });
      return id;
    },
    clearWatch(id) { watches.delete(id); },
  };
  define(Navigator.prototype, 'geolocation', { get: () => geolocation });

  // ------------------------------------------------------------ iOS scroll indicators
  // iOS scrollbars never take layout width: a thin indicator floats over the content while it
  // scrolls (and here also while the pointer hovers near the scroller's edge), then fades.
  // WebKit on macOS may draw legacy scrollbars that steal ~15px, so those get zero size and the
  // indicators are drawn here instead.
  const scrollCSS = document.createElement('style');
  scrollCSS.id = '__pwasim-scrollbars';
  scrollCSS.textContent = '*::-webkit-scrollbar{width:0!important;height:0!important;background:transparent!important}';
  const addScrollCSS = () => { (document.head || document.documentElement).appendChild(scrollCSS); };
  if (document.documentElement) addScrollCSS(); else document.addEventListener('readystatechange', addScrollCSS, { once: true });

  const indicators = new Map();
  let layer = null;
  const ensureLayer = () => {
    if (layer && layer.isConnected) return layer;
    layer = document.createElement('div');
    layer.id = '__pwasim-scroll-indicators';
    layer.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';
    (document.body || document.documentElement).appendChild(layer);
    return layer;
  };
  const insets = () => (S.insets || { top: 0, right: 0, bottom: 0, left: 0 });
  const darkContent = (el) => {
    // iOS picks a light indicator on dark content and a dark one on light content.
    let n = el === document.scrollingElement ? document.body : el;
    for (; n && n.nodeType === 1; n = n.parentElement) {
      const m = getComputedStyle(n).backgroundColor.match(/[\d.]+/g);
      if (m && (m.length < 4 || Number(m[3]) > 0.5)) return (0.2126 * m[0] + 0.7152 * m[1] + 0.0722 * m[2]) / 255 < 0.5;
    }
    return matchMedia('(prefers-color-scheme: dark)').matches;
  };
  const isRoot = (el) => el === document.scrollingElement || el === document.documentElement || el === document.body;
  const THIN = 3, GRABBED = 7, GAP = 3, HIT = 18, MIN = 36;

  // One indicator = a transparent grab area (HIT wide) holding the visible pill.
  function makeBar(sc, axis) {
    const hit = document.createElement('div');
    const pill = document.createElement('div');
    hit.style.cssText = 'position:absolute;pointer-events:none;opacity:0;transition:opacity .35s;touch-action:none;';
    pill.style.cssText = 'position:absolute;border-radius:4px;transition:width .15s,height .15s;';
    hit.appendChild(pill);
    const bar = { hit, pill, axis, on: false, len: 0, track: 0 };
    hit.addEventListener('pointerdown', (e) => {
      if (!bar.on) return;
      e.preventDefault(); e.stopPropagation();
      try { hit.setPointerCapture(e.pointerId); } catch (_) {}
      const st = indicators.get(sc);
      st.drag = { axis, start: axis === 'v' ? e.clientY : e.clientX, from: axis === 'v' ? sc.scrollTop : sc.scrollLeft };
      show(sc);
    });
    hit.addEventListener('pointermove', (e) => {
      const st = indicators.get(sc);
      if (!st || !st.drag || st.drag.axis !== axis) return;
      e.preventDefault();
      const d = (axis === 'v' ? e.clientY : e.clientX) - st.drag.start;
      const range = axis === 'v' ? sc.scrollHeight - sc.clientHeight : sc.scrollWidth - sc.clientWidth;
      const free = Math.max(1, bar.track - bar.len);
      const to = st.drag.from + d * range / free;
      if (axis === 'v') sc.scrollTop = to; else sc.scrollLeft = to;
      show(sc);
    });
    const end = () => { const st = indicators.get(sc); if (st && st.drag) { st.drag = null; show(sc); } };
    hit.addEventListener('pointerup', end);
    hit.addEventListener('pointercancel', end);
    hit.addEventListener('pointerenter', () => { bar.hover = true; if (bar.on) show(sc); });
    hit.addEventListener('pointerleave', () => { bar.hover = false; if (bar.on) show(sc); });
    return bar;
  }

  function show(el) {
    const root = isRoot(el);
    const sc = root ? document.scrollingElement || document.documentElement : el;
    if (!sc) return;
    const box = root ? { left: 0, top: 0, right: innerWidth, bottom: innerHeight } : sc.getBoundingClientRect();
    const ins = root ? insets() : { top: 0, right: 0, bottom: 0, left: 0 };
    let st = indicators.get(sc);
    if (!st) { st = { v: makeBar(sc, 'v'), h: makeBar(sc, 'h'), t: 0, drag: null }; indicators.set(sc, st); }
    const L = ensureLayer();
    if (!st.v.hit.isConnected) { L.appendChild(st.v.hit); L.appendChild(st.h.hit); }
    const color = darkContent(sc) ? 'rgba(255,255,255,.55)' : 'rgba(0,0,0,.38)';
    const vh = sc.clientHeight, sh = sc.scrollHeight, vw = sc.clientWidth, sw = sc.scrollWidth;
    const hasV = sh > vh + 1, hasH = sw > vw + 1;
    const place = (bar, on) => {
      bar.on = on;
      const big = on && (bar.hover || (st.drag && st.drag.axis === bar.axis));
      const thick = big ? GRABBED : THIN;
      bar.hit.style.opacity = on ? 1 : 0;
      bar.hit.style.pointerEvents = on ? 'auto' : 'none';
      bar.hit.style.cursor = on ? 'default' : '';
      bar.pill.style.background = color;
      if (!on) return;
      const scroll = bar.axis === 'v' ? sc.scrollTop / Math.max(1, sh - vh) : sc.scrollLeft / Math.max(1, sw - vw);
      const pos = (bar.track - bar.len) * Math.min(1, Math.max(0, scroll));
      if (bar.axis === 'v') {
        const x = box.right - ins.right - GAP - HIT, y = box.top + ins.top + GAP + pos;
        Object.assign(bar.hit.style, { left: x + 'px', top: y + 'px', width: HIT + 'px', height: bar.len + 'px' });
        Object.assign(bar.pill.style, { right: '0px', top: '0px', width: thick + 'px', height: bar.len + 'px', left: '', bottom: '' });
      } else {
        const x = box.left + ins.left + GAP + pos, y = box.bottom - ins.bottom - GAP - HIT;
        Object.assign(bar.hit.style, { left: x + 'px', top: y + 'px', width: bar.len + 'px', height: HIT + 'px' });
        Object.assign(bar.pill.style, { left: '0px', bottom: '0px', height: thick + 'px', width: bar.len + 'px', right: '', top: '' });
      }
    };
    if (hasV) {
      st.v.track = (box.bottom - box.top) - ins.top - ins.bottom - GAP * 2 - (hasH ? THIN + GAP : 0);
      st.v.len = Math.max(MIN, st.v.track * vh / sh);
    }
    if (hasH) {
      st.h.track = (box.right - box.left) - ins.left - ins.right - GAP * 2 - (hasV ? THIN + GAP : 0);
      st.h.len = Math.max(MIN, st.h.track * vw / sw);
    }
    place(st.v, hasV); place(st.h, hasH);
    clearTimeout(st.t);
    // Stay while grabbed or hovered; otherwise fade like iOS does after scrolling stops.
    if (st.drag || st.v.hover || st.h.hover) return;
    st.t = setTimeout(() => { place(st.v, false); place(st.h, false); }, 900);
  }
  // A new size moves the edges: hide rather than leave an indicator (say, one under the pointer) where the edge was.
  window.addEventListener('resize', () => {
    for (const st of indicators.values()) {
      if (st.drag) continue;
      clearTimeout(st.t);
      for (const bar of [st.v, st.h]) { bar.on = bar.hover = false; bar.hit.style.opacity = 0; bar.hit.style.pointerEvents = 'none'; }
    }
  });
  document.addEventListener('scroll', (e) => show(e.target === document ? document.scrollingElement : e.target), { capture: true, passive: true });
  document.addEventListener('mousemove', (e) => {
    if (layer && layer.contains(e.target)) return;
    // Hover near a scroller's trailing or bottom edge reveals its indicator.
    for (let n = document.elementFromPoint(e.clientX, e.clientY); n; n = n.parentElement) {
      const rootish = n === document.body || n === document.documentElement;
      const sc = rootish ? document.scrollingElement : n;
      if (!sc || (sc.scrollHeight <= sc.clientHeight + 1 && sc.scrollWidth <= sc.clientWidth + 1)) { if (n === document.documentElement) break; continue; }
      if (!rootish) { const cs = getComputedStyle(sc); if (!/(auto|scroll)/.test(cs.overflowY + cs.overflowX)) continue; }
      const r = rootish ? { right: innerWidth - insets().right, bottom: innerHeight - insets().bottom } : sc.getBoundingClientRect();
      if (r.right - e.clientX < 28 || r.bottom - e.clientY < 28) show(sc);
      break;
    }
  }, { passive: true });

  // ------------------------------------------------------------ host API
  window.__pwasimApis = Object.freeze({
    update(next) {
      const moved = next.location !== undefined && JSON.stringify(next.location) !== JSON.stringify(S.location);
      Object.assign(S, next);
      if (moved && perm('geolocation') === 'granted') for (const w of watches.values()) deliver(w);
    },
    /** A push PWASim received for this origin (classic, non-declarative). */
    push(data) {
      window.dispatchEvent(new CustomEvent('pwasim-push', { detail: data }));
      const c = navigator.serviceWorker && navigator.serviceWorker.controller;
      if (c) c.postMessage({ type: 'pwasim-push', data });
    },
  });
  } catch (e) {
    window.__pwasimApisError = String(e && e.stack || e);
    console.error('[PWASim] API runtime failed:', e);
  }
})();
