// PWASim agent runtime: what the MCP tools run inside the page. Injected only once an agent has
// made a first tool call (docs/mcp.md), so a page nobody automates is left alone.
// Every entry point takes plain values and returns a JSON string.
(() => {
  if (window.__pwasimAgent) return;
  const refs = new Map(), ids = new WeakMap();
  let nextRef = 0;
  const refOf = (el) => {
    let id = ids.get(el);
    if (!id) { id = 'e' + (++nextRef); ids.set(el, id); refs.set(id, new WeakRef(el)); }
    return id;
  };
  const out = (o) => JSON.stringify(o);
  const clip = (s, n) => (s.length > n ? s.slice(0, n - 1) + '…' : s);
  const squash = (s) => String(s == null ? '' : s).replace(/\s+/g, ' ').trim();

  // ---------------------------------------------------------------- values as text
  function show(v, d = 0, seen = new WeakSet()) {
    if (v === undefined) return 'undefined';
    if (v === null || ['number', 'boolean', 'bigint', 'symbol'].includes(typeof v)) return String(v);
    if (typeof v === 'string') return d ? JSON.stringify(v) : v;
    if (typeof v === 'function') return 'ƒ ' + (v.name || '') + '()';
    if (v instanceof Error) return errorText(v);
    if (typeof Node !== 'undefined' && v instanceof Node) return v.outerHTML ? clip(v.outerHTML, 400) : v.nodeName;
    if (seen.has(v)) return '[Circular]';
    if (d > 4) return Array.isArray(v) ? '[…]' : '{…}';
    seen.add(v);
    if (v instanceof Map) return 'Map ' + show([...v], d, seen);
    if (v instanceof Set) return 'Set ' + show([...v], d, seen);
    if (v instanceof Date) return isNaN(v) ? 'Invalid Date' : v.toISOString();
    if (Array.isArray(v)) return '[' + v.slice(0, 200).map((x) => show(x, d + 1, seen)).join(', ') + (v.length > 200 ? ', …' : '') + ']';
    let keys = Object.keys(v);
    // DOM objects (DOMRect, CSSStyleDeclaration…) keep their values on the prototype.
    if (!keys.length && typeof v.toJSON === 'function') { try { return show(v.toJSON(), d, seen); } catch (_) {} }
    const more = keys.length > 200; keys = keys.slice(0, 200);
    const name = v.constructor && v.constructor.name && v.constructor.name !== 'Object' ? v.constructor.name + ' ' : '';
    return name + '{' + keys.map((k) => { let x; try { x = show(v[k], d + 1, seen); } catch (e) { x = '(threw)'; } return k + ': ' + x; }).join(', ') + (more ? ', …' : '') + '}';
  }
  // WebKit's error.stack has only the frames, not the message.
  const errorText = (e) => {
    const head = String(e), stack = squash(e.stack) ? String(e.stack).split('\n').filter(Boolean).slice(0, 8).join('\n  at ') : '';
    return stack && !stack.startsWith(head) ? head + '\n  at ' + stack : stack || head;
  };

  // ---------------------------------------------------------------- elements
  const tagRole = {
    BUTTON: 'button', TEXTAREA: 'textbox', NAV: 'navigation', MAIN: 'main', HEADER: 'banner', FOOTER: 'contentinfo',
    ASIDE: 'complementary', UL: 'list', OL: 'list', LI: 'listitem', DIALOG: 'dialog', TABLE: 'table', TR: 'row', TD: 'cell',
    TH: 'columnheader', SUMMARY: 'button', IFRAME: 'iframe', VIDEO: 'video', AUDIO: 'audio', CANVAS: 'canvas', PROGRESS: 'progressbar',
    METER: 'meter', H1: 'heading', H2: 'heading', H3: 'heading', H4: 'heading', H5: 'heading', H6: 'heading', OUTPUT: 'status',
  };
  const inputRole = {
    button: 'button', submit: 'button', reset: 'button', image: 'button', checkbox: 'checkbox', radio: 'radio', range: 'slider',
    number: 'spinbutton', search: 'searchbox', file: 'file input', color: 'color input', date: 'date input', time: 'time input',
    'datetime-local': 'date-time input', month: 'month input', week: 'week input', password: 'password box',
  };
  const INTERACTIVE = /^(button|link|textbox|searchbox|password box|combobox|listbox|checkbox|radio|switch|slider|spinbutton|tab|menuitem.*|option|clickable|.* input)$/;
  const NAME_FROM_CONTENT = /^(button|link|heading|tab|menuitem.*|option|checkbox|radio|switch|cell|columnheader|clickable)$/;

  function roleOf(el, cs) {
    const explicit = squash(el.getAttribute('role')).split(' ')[0];
    if (explicit && explicit !== 'presentation' && explicit !== 'none') return explicit;
    if (el.tagName === 'INPUT') return el.type === 'hidden' ? '' : inputRole[el.type] || 'textbox';
    if (el.tagName === 'A') return el.hasAttribute('href') ? 'link' : (clickable(el, cs) ? 'clickable' : '');
    if (el.tagName === 'SELECT') return el.multiple ? 'listbox' : 'combobox';
    if (el.tagName === 'IMG' || el.tagName === 'svg') return 'img';
    if (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable)) return 'textbox';
    if (tagRole[el.tagName]) return tagRole[el.tagName];
    if (el.tagName === 'SECTION' && (el.hasAttribute('aria-label') || el.hasAttribute('aria-labelledby'))) return 'region';
    return clickable(el, cs) ? 'clickable' : '';
  }
  // Click handlers added from script can't be seen; the usual signs are these.
  function clickable(el, cs) {
    if (el.hasAttribute('onclick') || (el.hasAttribute('tabindex') && el.tabIndex >= 0)) return true;
    if (cs.cursor !== 'pointer' || el.tagName === 'LABEL') return false;
    const p = el.parentElement;
    return !p || getComputedStyle(p).cursor !== 'pointer';
  }
  function labelText(el) {
    const own = squash(el.getAttribute('aria-label'));
    if (own) return own;
    const by = el.getAttribute('aria-labelledby');
    if (by) {
      const t = squash(by.split(/\s+/).map((id) => { const n = el.getRootNode().getElementById ? el.getRootNode().getElementById(id) : null; return n ? n.textContent : ''; }).join(' '));
      if (t) return t;
    }
    if (el.labels && el.labels.length) { const t = squash([...el.labels].map((l) => l.innerText || l.textContent).join(' ')); if (t) return t; }
    if (el.tagName === 'INPUT' && /^(button|submit|reset)$/.test(el.type)) return squash(el.value) || el.type;
    return squash(el.getAttribute('alt')) || (el.tagName === 'svg' ? squash(el.querySelector('title') && el.querySelector('title').textContent) : '');
  }
  function nameOf(el, role) {
    let n = labelText(el);
    if (!n && NAME_FROM_CONTENT.test(role)) {
      n = squash(el.innerText !== undefined ? el.innerText : el.textContent);
      if (!n) { const img = el.querySelector('img[alt],svg,[aria-label]'); if (img) n = labelText(img); }
    }
    return n || squash(el.getAttribute('title')) || squash(el.getAttribute('placeholder'));
  }
  const describe = (el) => {
    const role = roleOf(el, getComputedStyle(el)) || el.tagName.toLowerCase(), n = nameOf(el, role) || (INTERACTIVE.test(role) ? '' : squash(el.innerText));
    return role + (n ? ' “' + clip(n, 60) + '”' : '') + (el.id ? ' #' + el.id : '');
  };
  const kids = (n) => {
    if (n.shadowRoot) return [...n.shadowRoot.childNodes];
    if (n.tagName === 'SLOT') { const a = n.assignedNodes(); if (a.length) return a; }
    return [...n.childNodes];
  };
  const inView = (r) => r.width > 0 && r.height > 0 && r.right > 0 && r.bottom > 0 && r.left < innerWidth && r.top < innerHeight;
  const queryDeep = (sel, root = document) => {
    const hit = root.querySelector(sel);
    if (hit) return hit;
    for (const n of root.querySelectorAll('*')) if (n.shadowRoot) { const h = queryDeep(sel, n.shadowRoot); if (h) return h; }
    return null;
  };

  // The page as an indented outline: roles, names, states, refs and boxes. Boxes are in screen
  // points (dx/dy: where the page starts on the device screen), the screenshot's coordinates.
  function snapshot({ selector, interactive, visible, maxChars = 24000, dx = 0, dy = 0 } = {}) {
    let root = document.body || document.documentElement;
    if (selector) {
      try { root = queryDeep(selector); } catch (e) { return out({ error: 'Bad selector: ' + e.message }); }
      if (!root) return out({ error: 'Nothing matches ' + selector });
    }
    const lines = [];
    let size = 0, cut = 0;
    const push = (depth, s) => {
      const line = '  '.repeat(Math.min(depth, 20)) + s;
      if (size + line.length > maxChars) { cut++; return; }
      size += line.length + 1; lines.push(line);
    };
    const walk = (n, depth, muted) => {
      if (n.nodeType === 3) {
        const t = squash(n.data);
        if (!t || muted || interactive) return;
        if (visible) { const r = document.createRange(); r.selectNodeContents(n); if (!inView(r.getBoundingClientRect())) return; }
        push(depth, '- text: ' + clip(t, 300));
        return;
      }
      if (n.nodeType !== 1 || /^(SCRIPT|STYLE|TEMPLATE|NOSCRIPT|HEAD|LINK|META|OPTION|OPTGROUP)$/.test(n.tagName)) return;
      const cs = getComputedStyle(n);
      if (cs.display === 'none' || n.getAttribute('aria-hidden') === 'true') return;
      const hidden = cs.visibility !== 'visible';
      const role = hidden ? '' : roleOf(n, cs);
      let d = depth, m = muted;
      if (role && !(role === 'img' && !labelText(n))) {
        const isI = INTERACTIVE.test(role), r = n.getBoundingClientRect(), on = inView(r);
        const name = nameOf(n, role);
        if ((!interactive || isI) && (!visible || on || !isI)) {
          let s = '- ' + role + (name ? ' ' + JSON.stringify(clip(name, 160)) : '');
          if (isI || role === 'heading' || role === 'dialog' || role === 'iframe' || role === 'img') s += ` [ref=${refOf(n)}]`;
          if (role === 'heading') s += ` [level=${n.getAttribute('aria-level') || n.tagName[1] || '?'}]`;
          if (n.checked || n.getAttribute('aria-checked') === 'true') s += ' [checked]';
          if (n.disabled || n.getAttribute('aria-disabled') === 'true') s += ' [disabled]';
          if (n.getAttribute('aria-selected') === 'true') s += ' [selected]';
          if (n.getAttribute('aria-pressed') === 'true') s += ' [pressed]';
          if (n.getAttribute('aria-current') && n.getAttribute('aria-current') !== 'false') s += ' [current]';
          if (n.hasAttribute('aria-expanded')) s += n.getAttribute('aria-expanded') === 'true' ? ' [expanded]' : ' [collapsed]';
          if (n.getAttribute('aria-invalid') === 'true') s += ' [invalid]';
          if (n === document.activeElement) s += ' [focused]';
          if (n.tagName === 'SELECT') s += ' value=' + JSON.stringify([...n.selectedOptions].map((o) => squash(o.label)).join(', ')) + ' options=' + JSON.stringify(clip([...n.options].map((o) => squash(o.label)).join(' | '), 300));
          else if (n.type === 'password') s += n.value ? ' value=(hidden, ' + n.value.length + ' characters)' : '';
          else if (/^(INPUT|TEXTAREA)$/.test(n.tagName) && !/^(button|submit|reset|checkbox|radio|file|image)$/.test(n.type) && n.value) s += ' value=' + JSON.stringify(clip(n.value, 200));
          if (role === 'link') { const h = n.getAttribute('href'); if (h && !/^javascript:/i.test(h)) s += ' → ' + clip(h, 120); }
          if (role === 'iframe') s += ' src=' + clip(n.src || '', 120);
          if (isI || role === 'dialog' || role === 'img' || role === 'iframe') s += ` @${Math.round(r.left + dx)},${Math.round(r.top + dy)} ${Math.round(r.width)}×${Math.round(r.height)}` + (on ? '' : ' (off screen)');
          push(depth, s);
          d = depth + 1;
        }
        if (name && NAME_FROM_CONTENT.test(role)) m = true;   // its text is already the name
        if (n.tagName === 'SELECT' || role === 'img') return;
      }
      for (const c of kids(n)) walk(c, d, m || hidden);
    };
    walk(root, 0, false);
    const se = document.scrollingElement || document.documentElement;
    return out({
      url: location.href, title: document.title, ready: document.readyState,
      scroll: [Math.round(scrollX), Math.round(scrollY)], scrollable: [Math.max(0, se.scrollWidth - innerWidth), Math.max(0, se.scrollHeight - innerHeight)],
      text: lines.join('\n') || '(nothing visible)', cut,
    });
  }

  function find({ ref, selector }) {
    if (ref) {
      const w = refs.get(String(ref).replace(/^\[?(ref=)?/, '').replace(/\]$/, '')), el = w && w.deref();
      if (!el || !el.isConnected) throw new Error(`${ref} isn't on the page any more. Take a new snapshot.`);
      return el;
    }
    let el;
    try { el = queryDeep(selector); } catch (e) { throw new Error('Bad selector: ' + e.message); }
    if (!el) throw new Error('Nothing matches ' + selector);
    return el;
  }
  const parentOf = (n) => n.parentElement || (n.getRootNode() && n.getRootNode().host) || null;
  const within = (n, el) => { for (; n; n = parentOf(n)) if (n === el) return true; return false; };
  const deepHit = (x, y) => { let h = document.elementFromPoint(x, y); while (h && h.shadowRoot) { const i = h.shadowRoot.elementFromPoint(x, y); if (!i || i === h) break; h = i; } return h; };

  // Where to press to hit an element: scrolls it into view, then looks for a point on it that
  // nothing covers, as a person would. `covered` names what is in the way when there is none.
  async function locate(target) {
    try {
      const el = find(target);
      let r = el.getBoundingClientRect();
      if (!r.width && !r.height) return out({ error: describe(el) + ' has no size: it is hidden or empty.' });
      if (r.top < 0 || r.left < 0 || r.bottom > innerHeight || r.right > innerWidth) {
        el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
        await new Promise((ok) => setTimeout(ok, 60));
        r = el.getBoundingClientRect();
      }
      const L = Math.max(0, r.left), T = Math.max(0, r.top), R = Math.min(innerWidth, r.right), B = Math.min(innerHeight, r.bottom);
      if (R <= L || B <= T) return out({ error: describe(el) + ' can\'t be scrolled into view.' });
      let first = null;
      for (const [fx, fy] of [[0.5, 0.5], [0.25, 0.5], [0.75, 0.5], [0.5, 0.25], [0.5, 0.75], [0.1, 0.1], [0.9, 0.9]]) {
        const x = L + (R - L) * fx, y = T + (B - T) * fy, hit = deepHit(x, y);
        // A press on a label activates its control, and one inside the element reaches it too.
        if (hit && (within(hit, el) || (el.labels && [...el.labels].some((l) => within(hit, l))))) {
          return out({ x, y, what: describe(el), disabled: !!el.disabled, tag: el.tagName, type: el.type || '' });
        }
        first = first || hit;
      }
      return out({ error: `${describe(el)} is covered by ${first ? describe(first) : 'something outside the page'}.` });
    } catch (e) { return out({ error: e.message }); }
  }
  const at = (x, y) => { const h = deepHit(x, y); return out({ what: h ? describe(h) : 'nothing' }); };

  // Gets a field ready for typing. Controls that have a native picker on iOS are set directly.
  function focusField({ ref, selector, clear, text }) {
    try {
      const el = ref || selector ? find({ ref, selector }) : document.activeElement;
      if (!el || el === document.body) return out({ error: 'Nothing is focused. Give a ref or selector.' });
      const what = describe(el);
      if (el.disabled || el.readOnly) return out({ error: what + ' is ' + (el.disabled ? 'disabled' : 'read-only') + '.' });
      const set = (v) => {
        const proto = el.tagName === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
        Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, v);   // past a framework's own setter
        el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
      };
      if (el.tagName === 'SELECT') {
        const o = [...el.options].find((o) => o.value === text || squash(o.label) === squash(text)) || [...el.options].find((o) => squash(o.label).toLowerCase().includes(squash(text).toLowerCase()));
        if (!o) return out({ error: `${what} has no option “${text}”. Options: ` + [...el.options].map((o) => squash(o.label)).join(' | ') });
        el.focus(); set(o.value);
        return out({ what, done: `chose “${squash(o.label)}”` });
      }
      if (el.tagName === 'INPUT' && /^(date|time|datetime-local|month|week|color|range)$/.test(el.type)) {
        el.focus(); set(text);
        if (el.value !== text) return out({ error: `${what} didn't accept “${text}”; it now has “${el.value}”. Use the HTML value format, such as 2026-01-31 or 13:45.` });
        return out({ what, done: `set to “${el.value}”` });
      }
      if (el.tagName === 'INPUT' && el.type === 'file') return out({ error: 'Files can\'t be chosen by an agent. Ask the user to pick one.' });
      if (!el.isContentEditable && !/^(INPUT|TEXTAREA)$/.test(el.tagName)) return out({ error: what + ' isn\'t a text field.' });
      el.focus();
      if (clear) { if (el.select) el.select(); else getSelection().selectAllChildren(el); }
      else if (el.isContentEditable) { const s = getSelection(); s.selectAllChildren(el); s.collapseToEnd(); }
      else { try { el.setSelectionRange(el.value.length, el.value.length); } catch (_) { /* email, number: no caret API */ } }
      return out({ what });
    } catch (e) { return out({ error: e.message }); }
  }
  const fieldValue = () => { const a = document.activeElement; return out({ value: !a ? null : a.type === 'password' ? '(hidden)' : a.isContentEditable ? clip(a.innerText, 300) : a.value === undefined ? null : clip(String(a.value), 300) }); };

  function check({ text, gone, selector }) {
    try {
      const body = document.body ? squash(document.body.innerText) : '';
      if (text) return out({ ok: body.includes(squash(text)) });
      if (gone) return out({ ok: !body.includes(squash(gone)) });
      const el = queryDeep(selector), r = el && el.getBoundingClientRect();
      return out({ ok: !!el && (r.width > 0 || r.height > 0) && getComputedStyle(el).visibility === 'visible' });
    } catch (e) { return out({ error: e.message }); }
  }

  // Scroll positions that moved, to tell when a swipe has come to rest and what it did. `moving`: still
  // gliding or springing back, when a press would only stop it, as on iOS.
  const scrollers = () => {
    const o = { page: [Math.round(scrollX), Math.round(scrollY)], moving: !!(window.__pwasim && window.__pwasim.moving && window.__pwasim.moving()) };
    for (const n of document.querySelectorAll('*')) if (n !== document.scrollingElement && (n.scrollTop || n.scrollLeft)) o[refOf(n)] = [Math.round(n.scrollLeft), Math.round(n.scrollTop), describe(n)];
    return out(o);
  };

  // ---------------------------------------------------------------- storage
  async function storage() {
    const dump = (s) => { const o = {}; try { for (let i = 0; i < s.length; i++) { const k = s.key(i); o[k] = clip(String(s.getItem(k)), 300); } } catch (_) {} return o; };
    const safe = async (f, d) => { try { return await f(); } catch (_) { return d; } };
    return out({
      origin: location.origin, local: dump(localStorage), session: dump(sessionStorage),
      caches: await safe(async () => { const r = []; for (const k of await caches.keys()) r.push(`${k} (${(await (await caches.open(k)).keys()).length} entries)`); return r; }, []),
      workers: await safe(async () => (await navigator.serviceWorker.getRegistrations()).map((r) => r.scope + (r.active ? ' (active)' : r.waiting ? ' (waiting)' : ' (installing)')), []),
      databases: await safe(async () => (await indexedDB.databases()).map((d) => `${d.name} v${d.version}`), []),
    });
  }
  async function clearStorage() {
    const done = [];
    try { localStorage.clear(); sessionStorage.clear(); done.push('local and session storage'); } catch (_) {}
    try { for (const k of await caches.keys()) await caches.delete(k); done.push('caches'); } catch (_) {}
    try { for (const r of await navigator.serviceWorker.getRegistrations()) await r.unregister(); done.push('service workers'); } catch (_) {}
    try { for (const d of await indexedDB.databases()) indexedDB.deleteDatabase(d.name); done.push('IndexedDB'); } catch (_) {}
    return out({ done });
  }

  // ---------------------------------------------------------------- PWA check
  // Install metadata plus the layout problems that show up on a real iPhone in this posture.
  async function audit({ insets = {}, dx = 0, dy = 0 } = {}) {
    const items = [];
    const add = (level, what, detail) => items.push({ level, what, detail });
    const meta = (n) => { const m = document.querySelector(`meta[name="${n}"]`); return m ? m.content : null; };
    const load = (url) => new Promise((ok) => { const i = new Image(); i.onload = () => ok([i.naturalWidth, i.naturalHeight]); i.onerror = () => ok(null); i.src = url; });

    if (isSecureContext) add('pass', 'Secure context', location.origin);
    else add('fail', 'Not a secure context', `${location.origin}: service workers and push need https or localhost.`);

    const link = document.querySelector('link[rel~="manifest"]');
    let m = null;
    if (!link) add('warn', 'No web app manifest', 'iOS can still add the page, but name, icon, scope and display come only from meta tags.');
    else {
      try {
        const r = await fetch(link.href, { credentials: link.crossOrigin === 'use-credentials' ? 'include' : 'same-origin' });
        if (!r.ok) throw new Error('HTTP ' + r.status);
        m = await r.json();
        add('pass', 'Manifest loads', link.href);
      } catch (e) { add('fail', 'Manifest can\'t be read', `${link.href}: ${e.message}`); }
    }
    if (m) {
      const name = m.short_name || m.name;
      if (name) add('pass', 'Name', name); else add('fail', 'Manifest has no name or short_name', '');
      if (/^(standalone|fullscreen)$/.test(m.display || '')) add('pass', 'display', m.display);
      else add('warn', 'display isn\'t standalone', `"${m.display || 'browser (default)'}"`);
      try {
        const start = new URL(m.start_url || document.URL, link.href), scope = new URL(m.scope || '.', new URL(m.start_url || document.URL, link.href));
        if (start.origin !== location.origin) add('fail', 'start_url is on another origin', start.href);
        else if (!start.href.startsWith(scope.href)) add('fail', 'start_url is outside scope', `${start.href} vs ${scope.href}`);
        else add('pass', 'start_url and scope', `${start.pathname} in ${scope.pathname}`);
      } catch (e) { add('fail', 'start_url or scope is invalid', e.message); }
      const icons = Array.isArray(m.icons) ? m.icons : [];
      const sizes = [];
      for (const ic of icons.slice(0, 12)) {
        let u; try { u = new URL(ic.src, link.href).href; } catch (_) { add('fail', 'Bad icon URL', String(ic.src)); continue; }
        const got = await load(u);
        if (!got) add('fail', 'Icon doesn\'t load', u);
        else {
          sizes.push(got[0] + '×' + got[1]);
          if (ic.sizes && ic.sizes !== 'any' && got[0] && !ic.sizes.split(/\s+/).includes(got[0] + 'x' + got[1])) add('warn', 'Icon size differs from the manifest', `${u}: says ${ic.sizes}, is ${got[0]}x${got[1]}`);
        }
      }
      if (sizes.length) add('pass', 'Manifest icons', sizes.join(', '));
      else if (!icons.length) add('warn', 'Manifest has no icons', '');
    }
    const touch = document.querySelector('link[rel~="apple-touch-icon"]');
    if (touch) { const s = await load(touch.href); s ? add('pass', 'apple-touch-icon', `${s[0]}×${s[1]}`) : add('fail', 'apple-touch-icon doesn\'t load', touch.href); }
    else if (!(m && m.icons && m.icons.length)) add('fail', 'No Home Screen icon', 'Add an apple-touch-icon link or manifest icons; otherwise iOS uses a screenshot or a letter.');

    const vp = meta('viewport') || '';
    if (!/width\s*=\s*device-width/.test(vp)) add('fail', 'Viewport isn\'t width=device-width', vp || 'no viewport meta tag');
    if (/viewport-fit\s*=\s*cover/.test(vp)) add('pass', 'viewport-fit=cover', '');
    else add('warn', 'No viewport-fit=cover', 'env(safe-area-inset-*) stays 0 on a real iPhone and the page is letterboxed in landscape.');
    if (/user-scalable\s*=\s*(no|0)|maximum-scale\s*=\s*1(\.0+)?\b/.test(vp)) add('warn', 'Zoom is disabled', 'An accessibility problem (WCAG 1.4.4).');
    add('info', 'Status bar style', meta('apple-mobile-web-app-status-bar-style') || 'default (no meta tag)');
    if (meta('theme-color')) add('info', 'theme-color', meta('theme-color'));

    if ('serviceWorker' in navigator) {
      const regs = await navigator.serviceWorker.getRegistrations().catch(() => []);
      if (regs.length) add('pass', 'Service worker', regs[0].scope + (navigator.serviceWorker.controller ? ' (controls this page)' : ' (doesn\'t control this page yet)'));
      else add('info', 'No service worker', 'The app won\'t open offline or get push.');
    }

    const se = document.scrollingElement || document.documentElement;
    const els = [...document.querySelectorAll('body *')].filter((n) => !/^(SCRIPT|STYLE|TEMPLATE)$/.test(n.tagName));
    const tell = (n) => { const r = n.getBoundingClientRect(); return `${describe(n)} [ref=${refOf(n)}] @${Math.round(r.left + dx)},${Math.round(r.top + dy)} ${Math.round(r.width)}×${Math.round(r.height)}`; };
    const list = (a) => a.slice(0, 8).map(tell).join('\n') + (a.length > 8 ? `\n…and ${a.length - 8} more` : '');
    if (se.scrollWidth > innerWidth + 1) {
      const wide = els.filter((n) => { const r = n.getBoundingClientRect(); return r.width && (r.right > innerWidth + 1 || r.left < -1); });
      add('fail', `The page scrolls sideways by ${se.scrollWidth - innerWidth} pt`, list(wide.filter((n) => !wide.includes(n.parentElement))));
    } else add('pass', 'No sideways scroll', '');

    const shownControls = els.filter((n) => {
      const cs = getComputedStyle(n);
      if (cs.visibility !== 'visible' || cs.pointerEvents === 'none' || !INTERACTIVE.test(roleOf(n, cs))) return false;
      const r = n.getBoundingClientRect();
      return inView(r) && n.getClientRects().length;
    });
    const fixed = (n) => { for (; n; n = parentOf(n)) if (/fixed|sticky/.test(getComputedStyle(n).position)) return true; return false; };
    const unsafe = shownControls.filter((n) => {
      const r = n.getBoundingClientRect();
      // Scrolling content may pass under the bars; what's pinned, or sits there at the top of the page, can't move away.
      if (!fixed(n) && scrollY > 0) return false;
      return (insets.top && r.top < insets.top - 1) || (insets.left && r.left < insets.left - 1) || (insets.right && r.right > innerWidth - insets.right + 1)
        || (insets.bottom && fixed(n) && r.bottom > innerHeight - insets.bottom + 1);
    });
    if (unsafe.length) add('fail', `${unsafe.length} control(s) reach into the unsafe area in this posture`, list(unsafe));
    else add('pass', 'Controls stay in the safe area in this posture', '');

    const small = shownControls.filter((n) => {
      const r = n.getBoundingClientRect(), cs = getComputedStyle(n);
      if (cs.display === 'inline' && n.tagName === 'A') return false;   // links in running text
      if (n.labels && [...n.labels].some((l) => l.getBoundingClientRect().height >= 44)) return false;
      return r.width < 43.5 || r.height < 43.5;
    });
    if (small.length) add('warn', `${small.length} control(s) smaller than 44×44 pt`, list(small) + '\n(Apple\'s Human Interface Guidelines ask for at least 44×44 pt.)');
    const zoomers = els.filter((n) => (n.tagName === 'SELECT' || n.tagName === 'TEXTAREA' || (n.tagName === 'INPUT' && !/^(button|submit|reset|checkbox|radio|range|file|hidden|image|color)$/.test(n.type))) && parseFloat(getComputedStyle(n).fontSize) < 16 && n.getClientRects().length);
    if (zoomers.length && !/maximum-scale\s*=\s*1(\.0+)?\b/.test(vp)) add('warn', `${zoomers.length} field(s) with text under 16 px`, 'iOS zooms the page in when one gets focus.\n' + list(zoomers));
    return out({ items });
  }

  // ---------------------------------------------------------------- console capture (macOS host)
  // WKWebView offers no console API, so while an agent is connected the console methods also
  // report to the host. The Windows host gets the console from Playwright instead.
  function capture() {
    const tell = (level, text, source) => { try { window.webkit.messageHandlers.pwasim.postMessage({ type: 'agentLog', level, text: clip(text, 8000), source: source || '' }); } catch (_) {} };
    for (const level of ['log', 'info', 'warn', 'error', 'debug', 'assert', 'trace']) {
      const orig = console[level];
      if (typeof orig !== 'function') continue;
      console[level] = new Proxy(orig, {
        apply(f, self, args) {
          try {
            if (level !== 'assert') tell(level === 'warn' ? 'warning' : level === 'trace' ? 'debug' : level, args.map((a) => show(a)).join(' '));
            else if (!args[0]) tell('error', 'Assertion failed: ' + args.slice(1).map((a) => show(a)).join(' '));
          } catch (_) {}
          return Reflect.apply(f, self, args);
        },
      });
    }
    addEventListener('error', (e) => { if (e.message) tell('error', 'Uncaught ' + (e.error ? errorText(e.error) : e.message), e.filename ? `${e.filename}:${e.lineno}:${e.colno}` : ''); }, true);
    addEventListener('unhandledrejection', (e) => tell('error', 'Unhandled promise rejection: ' + show(e.reason)));
  }

  Object.defineProperty(window, '__pwasimAgent', {
    value: { show, errorText, snapshot, locate, at, focusField, fieldValue, check, scrollers, storage, clearStorage, audit, capture, ran: 0 },
    enumerable: false,
  });
})();
