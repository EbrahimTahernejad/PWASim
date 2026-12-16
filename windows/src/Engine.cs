using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.Playwright;

namespace PWASim;

/// The state the page must believe in, pushed to the injected runtime (same JSON as the macOS host).
public sealed record PageState
{
    public Insets Insets { get; init; }
    public string Type { get; init; } = "portrait-primary";
    public int Angle { get; init; }
    public int WindowOrientation { get; init; }
    public double[] Screen { get; init; } = { 390, 844 };
    public string Platform { get; init; } = "iPhone";
    public int MaxTouchPoints { get; init; } = 5;
    public bool Touch { get; init; } = true;
    public string Ios { get; init; } = "27.0";
    public JsonObject? Location { get; init; }
    public Dictionary<string, string> Permissions { get; init; } = new();
    public double Svi { get; init; }

    public string Json()
    {
        var o = new JsonObject
        {
            ["insets"] = new JsonObject { ["top"] = Insets.Top, ["right"] = Insets.Right, ["bottom"] = Insets.Bottom, ["left"] = Insets.Left },
            ["type"] = Type, ["angle"] = Angle, ["wo"] = WindowOrientation,
            ["screen"] = new JsonArray(Screen.Select(v => (JsonNode)v).ToArray()),
            ["platform"] = Platform, ["maxTouchPoints"] = MaxTouchPoints, ["touch"] = Touch,
            ["ios"] = Ios, ["location"] = Location?.DeepClone(), ["svi"] = Svi,
            ["permissions"] = new JsonObject(Permissions.Select(kv => KeyValuePair.Create(kv.Key, (JsonNode?)kv.Value))),
            // This WebKit has no iOS standalone hooks: the runtime supplies display-mode and svh.
            ["shims"] = new JsonObject { ["displayMode"] = true, ["svh"] = true },
        };
        return o.ToJsonString();
    }
}

/// A console message or uncaught error from the page (Level: log, info, warning, error, debug, …).
public sealed record ConsoleLine(DateTime Time, string Level, string Text, string Source);
/// One finished or failed request. Status is 0 when it failed (Note holds the reason).
public sealed record NetLine(DateTime Time, string Method, string Url, string Type, int Status, string Note, double Ms);

/// What agents read (AgentTools.cs, docs/mcp.md).
public sealed record LogEntry(DateTime Time, string Level, string Text, string Source);
public sealed class NetEntry
{
    public DateTime Time { get; init; }
    public string Method { get; init; } = "";
    public string Url { get; init; } = "";
    public string Type { get; init; } = "";
    public int Status { get; set; }
    public string? Error { get; set; }
    public DateTime? End { get; set; }
    public bool Failed => Error != null || Status >= 400;
}

public sealed record PageFacts(string? StatusBarStyle, string? ThemeColor, string? Background, bool ViewportFitCover, string Title);

/// Hosts one page in Playwright's WebKit build, headless, and streams it as JPEG frames.
/// Input goes back through Playwright's mouse, wheel and keyboard. The shared runtime
/// (shared/runtime/*.js) is injected as an init script, as the macOS host does with WKUserScript.
public sealed class Engine : IAsyncDisposable
{
    IPlaywright? _pw;
    IBrowserContext? _ctx;
    IPage? _page;
    IAsyncDisposable? _initScript;
    readonly string _runtime, _apis, _agent;
    readonly string _profileDir;
    PageState _state = new();
    string _userAgent = "";
    double _scale = 3;
    (int W, int H) _viewport = (390, 844);
    Task _queue = Task.CompletedTask;
    readonly object _queueLock = new();
    int _pendingMoves;
    static readonly HttpClient Http = new();

    public event Action<byte[]>? Frame;                   // JPEG at device pixels
    public event Action<PageFacts>? Facts;
    public event Action<JsonElement>? Message;            // notify, badge
    public event Action<string, string>? Navigated;      // url, title
    public event Action<string>? Log;
    public event Action<ConsoleLine>? ConsoleOutput;    // dev tools: console + uncaught errors
    public event Action<NetLine>? Network;              // dev tools: requests
    public Func<JsonElement, Task<JsonNode?>>? Ask;       // permission, subscribe, getSubscription, unsubscribe
    public PageFacts CurrentFacts { get; private set; } = new(null, null, null, false, "");
    public string Url => _page?.Url ?? "";
    public string EngineVersion { get; private set; } = "";

    public Engine(string profileDir)
    {
        _profileDir = profileDir;
        _runtime = File.ReadAllText(Res.Path("pwasim-runtime.js") ?? throw new FileNotFoundException("pwasim-runtime.js"));
        _apis = File.ReadAllText(Res.Path("pwasim-apis.js") ?? throw new FileNotFoundException("pwasim-apis.js"));
        _agent = File.ReadAllText(Res.Path("pwasim-agent.js") ?? throw new FileNotFoundException("pwasim-agent.js"));
    }

    // ------------------------------------------------------------------ agents

    readonly object _logLock = new();
    readonly List<LogEntry> _logs = new(), _rawLogs = new();   // page script's capture; WebKit's own feed
    readonly List<NetEntry> _requests = new();
    DateTime _navigationStart = DateTime.MinValue;
    public DateTime PageStart { get; private set; } = DateTime.MinValue;   // when the current page's navigation began
    public int Settled { get; private set; }                               // navigations that finished or failed
    public bool Loading { get; private set; }
    public string? LoadError { get; private set; }
    public bool AgentActive { get; private set; }
    public bool Dark { get; private set; }
    public IPage? Page => _page;
    /// alert(), confirm(), prompt() and "Leave this page?" from the page.
    public Func<IDialog, Task>? PageDialog;

    public (LogEntry[] Page, LogEntry[] Raw) Logs() { lock (_logLock) return (_logs.ToArray(), _rawLogs.ToArray()); }
    public NetEntry[] Requests() { lock (_logLock) return _requests.ToArray(); }
    public void ClearLogs() { lock (_logLock) { _logs.Clear(); _rawLogs.Clear(); } }

    static void Keep<T>(List<T> l, T x) { l.Add(x); if (l.Count > 1000) l.RemoveRange(0, 200); }

    string AgentBoot => $"if (!window.__pwasimAgent) {{\n{_agent}\nwindow.__pwasimAgent.capture(); }}";

    /// The first tool call: put the agent script in this page and every later one.
    public async Task ActivateAgentAsync()
    {
        if (AgentActive) return;
        AgentActive = true;
        await InstallScriptsAsync();
        if (_page != null) try { await _page.EvaluateAsync($"() => {{ {AgentBoot} }}"); } catch (PlaywrightException e) { Log?.Invoke(e.Message); }
    }

    public async Task SetDarkAsync(bool dark)
    {
        Dark = dark;
        if (_page != null) try { await _page.EmulateMediaAsync(new PageEmulateMediaOptions { ColorScheme = dark ? ColorScheme.Dark : ColorScheme.Light }); } catch (PlaywrightException e) { Log?.Invoke(e.Message); }
    }

    void WireAgent(IPage page)
    {
        var entries = new System.Collections.Concurrent.ConcurrentDictionary<IRequest, NetEntry>();
        page.Console += (_, m) => { lock (_logLock) Keep(_rawLogs, new(DateTime.Now, m.Type, m.Text, m.Location)); };
        page.PageError += (_, err) => { lock (_logLock) Keep(_rawLogs, new(DateTime.Now, "error", err, "")); };
        page.Request += (_, r) =>
        {
            var e = new NetEntry { Time = DateTime.Now, Method = r.Method, Url = r.Url, Type = r.ResourceType };
            entries[r] = e;
            lock (_logLock) Keep(_requests, e);
            if (IsMain(page, r)) { _navigationStart = e.Time; Loading = true; LoadError = null; }
        };
        page.RequestFinished += (_, r) =>
        {
            if (!entries.TryRemove(r, out var e)) return;
            e.Status = r.ExistingResponse?.Status ?? 0;
            e.End = DateTime.Now;
        };
        page.RequestFailed += (_, r) =>
        {
            if (!entries.TryRemove(r, out var e)) return;
            e.Error = r.Failure ?? "failed";
            e.End = DateTime.Now;
            // An older navigation that a newer one replaced also fails: not worth reporting.
            if (IsMain(page, r) && e.Time == _navigationStart) { LoadError = e.Error; Loading = false; Settled++; }
        };
        page.FrameNavigated += (_, f) => { if (f == page.MainFrame) PageStart = _navigationStart; };
        page.Load += (_, _) => { Loading = false; Settled++; };
        page.Dialog += (_, d) => _ = AnswerAsync(d);
    }

    static bool IsMain(IPage page, IRequest r)
    {
        try { return r.IsNavigationRequest && r.Frame == page.MainFrame; } catch (PlaywrightException) { return false; }   // a service worker's own request
    }

    async Task AnswerAsync(IDialog d)
    {
        try { if (PageDialog != null) await PageDialog(d); else await d.DismissAsync(); }
        catch (Exception e) { Log?.Invoke(e.Message); }
    }

    /// One input step, in order after everything queued before it.
    public Task InputAsync(Func<IPage, Task> f)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (_page == null) done.SetException(new InvalidOperationException("No page."));
        else Enqueue(async p => { try { await f(p); done.TrySetResult(); } catch (Exception e) { done.TrySetException(e); } });
        return done.Task;
    }

    public async Task<IReadOnlyList<BrowserContextCookiesResult>> CookiesAsync() =>
        _ctx != null && _page != null ? await _ctx.CookiesAsync(_page.Url) : Array.Empty<BrowserContextCookiesResult>();

    /// Downloads Playwright's WebKit the first time (about 66 MB on Windows). Returns the exit code.
    public static int EnsureBrowser() => Microsoft.Playwright.Program.Main(new[] { "install", "webkit" });

    /// Starts (or restarts) the browser context for a device. Scale and UA are fixed per context.
    public async Task StartAsync(Device device, Avalonia.Size viewport, PageState state, string? url)
    {
        await StopAsync();
        _state = state;
        _scale = device.Scale;
        _userAgent = UserAgent(device.UserAgent, state.Ios);
        _viewport = ((int)Math.Round(viewport.Width), (int)Math.Round(viewport.Height));
        _pw ??= await Playwright.CreateAsync();
        Directory.CreateDirectory(_profileDir);
        _ctx = await _pw.Webkit.LaunchPersistentContextAsync(_profileDir, new BrowserTypeLaunchPersistentContextOptions
        {
            Headless = true,
            ViewportSize = new ViewportSize { Width = _viewport.W, Height = _viewport.H },
            DeviceScaleFactor = (float)device.Scale,
            UserAgent = _userAgent,
            HasTouch = false,          // the runtime turns the mouse into touch events, as on macOS
            IsMobile = false,
            IgnoreHTTPSErrors = true,
            ServiceWorkers = ServiceWorkerPolicy.Allow,
            Locale = "en-US",
        });
        EngineVersion = _ctx.Browser?.Version ?? "";
        await _ctx.ExposeBindingAsync<string>("__pwasimHost", OnHost);
        await InstallScriptsAsync();
        _page = _ctx.Pages.Count > 0 ? _ctx.Pages[0] : await _ctx.NewPageAsync();
        _page.FrameNavigated += (_, f) =>
        {
            if (f != _page.MainFrame) return;
            CurrentFacts = new(null, null, null, false, "");
            Navigated?.Invoke(f.Url, "");
        };
        WireDevTools(_page);
        WireAgent(_page);
        if (Dark) await SetDarkAsync(true);
        _page.Load += async (_, p) =>
        {
            try { Navigated?.Invoke(p.Url, await p.TitleAsync()); } catch { }
        };
        var max = (int)Math.Ceiling(Math.Max(_viewport.W, _viewport.H) * _scale);
        await _page.Screencast.StartAsync(new ScreencastStartOptions
        {
            OnFrame = f => { Frame?.Invoke(f.Data); return Task.CompletedTask; },
            Size = new ScreencastSize { Width = max, Height = max },
            Quality = 92,
        });
        if (!string.IsNullOrEmpty(url)) await LoadAsync(url);
    }

    // ------------------------------------------------------------------ dev tools
    // Playwright's WebKit can show its Web Inspector only in a headed browser, and opening it pauses
    // the script that drives the page. So PWASim has its own small panel fed by page events.

    void WireDevTools(IPage page)
    {
        page.Console += (_, m) => ConsoleOutput?.Invoke(new(DateTime.Now, m.Type, m.Text, m.Location));
        page.PageError += (_, err) => ConsoleOutput?.Invoke(new(DateTime.Now, "error", err, "uncaught"));
        var started = new System.Collections.Concurrent.ConcurrentDictionary<IRequest, DateTime>();
        page.Request += (_, r) => started[r] = DateTime.Now;
        void Done(IRequest r, int status, string note)
        {
            var t0 = started.TryRemove(r, out var t) ? t : DateTime.Now;
            Network?.Invoke(new(DateTime.Now, r.Method, r.Url, r.ResourceType, status, note, (DateTime.Now - t0).TotalMilliseconds));
        }
        page.RequestFinished += (_, r) =>
        {
            var resp = r.ExistingResponse;
            Done(r, resp?.Status ?? 0, resp == null ? "" : (resp.FromServiceWorker ? "service worker" : resp.StatusText));
        };
        page.RequestFailed += (_, r) => Done(r, 0, r.Failure ?? "failed");
    }

    /// Runs `source` in the page as the console would (an expression or statements; a promise is
    /// awaited) and returns its value as text.
    public async Task<(bool Ok, string Text)> EvalAsync(string source)
    {
        if (_page == null) return (false, "No page.");
        try
        {
            var r = await _page.EvaluateAsync<JsonElement>(EvalJs, source);
            return (r.GetProperty("ok").GetBoolean(), r.GetProperty("text").GetString() ?? "");
        }
        catch (Exception e) { return (false, e.Message); }
    }

    const string EvalJs = """
        async (src) => {
          const seen = new WeakSet();
          const show = (v, d) => {
            if (v === undefined) return 'undefined';
            if (v === null || typeof v === 'number' || typeof v === 'boolean' || typeof v === 'bigint') return String(v);
            if (typeof v === 'string') return d ? JSON.stringify(v) : v;
            if (typeof v === 'symbol') return v.toString();
            if (typeof v === 'function') return 'ƒ ' + (v.name || '') + '()';
            if (v instanceof Error) return v.stack || String(v);
            if (typeof Node !== 'undefined' && v instanceof Node) return v.outerHTML ? v.outerHTML.slice(0, 400) : v.nodeName;
            if (seen.has(v)) return '[Circular]';
            if (d > 2) return Array.isArray(v) ? '[…]' : '{…}';
            seen.add(v);
            if (Array.isArray(v)) return '[' + v.slice(0, 100).map((x) => show(x, d + 1)).join(', ') + (v.length > 100 ? ', …' : '') + ']';
            const keys = Object.keys(v).slice(0, 100);
            const name = v.constructor && v.constructor.name !== 'Object' ? v.constructor.name + ' ' : '';
            return name + '{' + keys.map((k) => k + ': ' + show(v[k], d + 1)).join(', ') + '}';
          };
          try {
            let v;
            try { v = (0, eval)('(' + src + '\n)'); } catch (e) { if (!(e instanceof SyntaxError)) throw e; v = (0, eval)(src); }
            if (v && typeof v.then === 'function') v = await v;
            return { ok: true, text: show(v, 0) };
          } catch (e) {
            return { ok: false, text: (e && e.stack) ? String(e) + '\n' + e.stack : String(e) };
          }
        }
        """;

    /// Local and session storage, cookies (HttpOnly ones too), caches and service workers of the page.
    public async Task<string> StorageReportAsync()
    {
        if (_page == null || _ctx == null) return "No page.";
        var sb = new StringBuilder();
        try
        {
            var js = await _page.EvaluateAsync<JsonElement>("""
                async () => {
                  const dump = (s) => { const o = {}; try { for (let i = 0; i < s.length; i++) { const k = s.key(i); o[k] = s.getItem(k); } } catch (_) {} return o; };
                  let caches_ = []; try { caches_ = await caches.keys(); } catch (_) {}
                  let sw = []; try { sw = (await navigator.serviceWorker.getRegistrations()).map((r) => r.scope + (r.active ? ' (active)' : r.waiting ? ' (waiting)' : r.installing ? ' (installing)' : '')); } catch (_) {}
                  let idb = []; try { idb = (await indexedDB.databases()).map((d) => d.name + ' v' + d.version); } catch (_) {}
                  return { origin: location.origin, local: dump(localStorage), session: dump(sessionStorage), caches: caches_, sw, idb };
                }
                """);
            sb.AppendLine("Origin  " + js.GetProperty("origin").GetString());
            void Map(string title, JsonElement o)
            {
                sb.AppendLine().AppendLine(title);
                var any = false;
                foreach (var p in o.EnumerateObject()) { any = true; sb.AppendLine($"  {p.Name} = {p.Value.GetString()}"); }
                if (!any) sb.AppendLine("  (empty)");
            }
            void List(string title, JsonElement a)
            {
                sb.AppendLine().AppendLine(title);
                var any = false;
                foreach (var x in a.EnumerateArray()) { any = true; sb.AppendLine("  " + x.GetString()); }
                if (!any) sb.AppendLine("  (none)");
            }
            Map("Local Storage", js.GetProperty("local"));
            Map("Session Storage", js.GetProperty("session"));
            List("Service Workers", js.GetProperty("sw"));
            List("Cache Storage", js.GetProperty("caches"));
            List("IndexedDB", js.GetProperty("idb"));
        }
        catch (Exception e) { sb.AppendLine("Page storage unavailable: " + e.Message); }
        sb.AppendLine().AppendLine("Cookies");
        try
        {
            var cookies = Uri.TryCreate(_page.Url, UriKind.Absolute, out var u) && u.Scheme.StartsWith("http")
                ? await _ctx.CookiesAsync(_page.Url) : Array.Empty<BrowserContextCookiesResult>();
            if (cookies.Count == 0) sb.AppendLine("  (none)");
            foreach (var c in cookies)
                sb.AppendLine($"  {c.Name} = {c.Value}   ({c.Domain}{c.Path}{(c.HttpOnly ? ", HttpOnly" : "")}{(c.Secure ? ", Secure" : "")})");
        }
        catch (Exception e) { sb.AppendLine("  unavailable: " + e.Message); }
        return sb.ToString();
    }

    /// Clears the current origin's storage, caches, service workers, IndexedDB and cookies, then reloads.
    public async Task ClearSiteDataAsync()
    {
        if (_page == null || _ctx == null) return;
        try
        {
            await _page.EvaluateAsync("""
                async () => {
                  try { localStorage.clear(); sessionStorage.clear(); } catch (_) {}
                  try { for (const k of await caches.keys()) await caches.delete(k); } catch (_) {}
                  try { for (const r of await navigator.serviceWorker.getRegistrations()) await r.unregister(); } catch (_) {}
                  try { for (const d of await indexedDB.databases()) indexedDB.deleteDatabase(d.name); } catch (_) {}
                }
                """);
            if (Uri.TryCreate(_page.Url, UriKind.Absolute, out var u) && u.Scheme.StartsWith("http"))
                foreach (var c in await _ctx.CookiesAsync(_page.Url))
                    await _ctx.ClearCookiesAsync(new BrowserContextClearCookiesOptions { Name = c.Name, Domain = c.Domain, Path = c.Path });
        }
        catch (Exception e) { Log?.Invoke("clear site data: " + e.Message); }
        await ReloadAsync();
    }

    async Task InstallScriptsAsync()
    {
        if (_ctx == null) return;
        if (_initScript != null) { try { await _initScript.DisposeAsync(); } catch { } }
        var script = $"window.__pwasimInitial = {_state.Json()};\n{HostShim}\n{_runtime}\n{_apis}{(AgentActive ? "\n" + AgentBoot : "")}";
        _initScript = await _ctx.AddInitScriptAsync(script);
    }

    /// `window.webkit.messageHandlers` as WKWebView offers it, over one Playwright binding.
    const string HostShim = """
        (() => {
          if (window.__pwasimResolve) return;
          let seq = 0; const pending = new Map();
          window.__pwasimResolve = (id, ok, value) => {
            const p = pending.get(id); if (!p) return; pending.delete(id);
            ok ? p.resolve(value) : p.reject(new DOMException(String(value || 'Not allowed'), 'NotAllowedError'));
          };
          const send = (kind, body) => { try { window.__pwasimHost(JSON.stringify({ kind, body })); } catch (_) {} };
          const call = (kind, body) => new Promise((resolve, reject) => {
            const id = ++seq; pending.set(id, { resolve, reject });
            try { window.__pwasimHost(JSON.stringify({ kind, id, body })); } catch (e) { pending.delete(id); reject(e); }
          });
          const mh = {
            pwasim: { postMessage: (m) => send('tell', m) },
            pwasimAsk: { postMessage: (m) => call('ask', m) },
            pwasimFetch: { postMessage: (u) => call('fetch', u) },
          };
          if (!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pwasim)) {
            try { Object.defineProperty(window, 'webkit', { value: { messageHandlers: mh }, configurable: true }); } catch (_) {}
          }
        })();
        """;

    void OnHost(BindingSource src, string json)
    {
        JsonElement msg;
        try { msg = JsonDocument.Parse(json).RootElement.Clone(); } catch { return; }
        var kind = msg.TryGetProperty("kind", out var k) ? k.GetString() : null;
        var body = msg.TryGetProperty("body", out var b) ? b : default;
        var id = msg.TryGetProperty("id", out var i) ? i.GetInt32() : 0;
        switch (kind)
        {
            case "tell":
                if (body.ValueKind == JsonValueKind.Object && body.TryGetProperty("type", out var t) && t.GetString() == "page")
                {
                    if (src.Frame != _page?.MainFrame) return;
                    string? S(string n) => body.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
                    var f = new PageFacts(S("statusBarStyle"), S("themeColor"), S("background"),
                        body.TryGetProperty("viewportFitCover", out var vf) && vf.ValueKind == JsonValueKind.True, S("title") ?? "");
                    if (f != CurrentFacts) { CurrentFacts = f; Facts?.Invoke(f); }
                }
                else if (body.ValueKind == JsonValueKind.Object && body.TryGetProperty("type", out var lt) && lt.GetString() == "agentLog")
                {
                    string L(string n) => body.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
                    lock (_logLock) Keep(_logs, new(DateTime.Now, L("level"), L("text"), L("source")));
                }
                else Message?.Invoke(body);
                break;
            case "ask":
                _ = Task.Run(async () =>
                {
                    JsonNode? answer = null; bool ok = true; string? error = null;
                    try { answer = Ask != null ? await Ask(body) : throw new InvalidOperationException("unavailable"); }
                    catch (Exception e) { ok = false; error = e.Message; }
                    await ResolveAsync(src.Frame, id, ok, ok ? answer : JsonValue.Create(error));
                });
                break;
            case "fetch":
                // Cross-origin stylesheets the runtime cannot read: fetched here, outside CORS, to rewrite env().
                _ = Task.Run(async () =>
                {
                    string? text = null;
                    try
                    {
                        var u = body.GetString();
                        if (u != null && (u.StartsWith("http://") || u.StartsWith("https://")))
                        {
                            using var req = new HttpRequestMessage(HttpMethod.Get, u);
                            req.Headers.TryAddWithoutValidation("User-Agent", _userAgent);
                            text = await (await Http.SendAsync(req)).Content.ReadAsStringAsync();
                        }
                    }
                    catch { }
                    await ResolveAsync(src.Frame, id, true, text == null ? null : JsonValue.Create(text));
                });
                break;
        }
    }

    static async Task ResolveAsync(IFrame frame, int id, bool ok, JsonNode? value)
    {
        try
        {
            var v = value?.ToJsonString() ?? "null";
            await frame.EvaluateAsync($"window.__pwasimResolve && window.__pwasimResolve({id}, {(ok ? "true" : "false")}, {v})");
        }
        catch { /* the frame went away */ }
    }

    public async Task LoadAsync(string url)
    {
        if (_page == null) return;
        LoadError = null;
        Loading = true;
        try { await _page.GotoAsync(url, new PageGotoOptions { WaitUntil = WaitUntilState.Commit, Timeout = 30000 }); }
        catch (PlaywrightException e)
        {
            if (e.Message.Contains("interrupted by another navigation")) return;   // the user or the page went on
            await ShowErrorAsync(url, e.Message);
            LoadError = e.Message.Split('\n')[0];
            Loading = false;
            Settled++;
        }
        catch (TimeoutException e) { await ShowErrorAsync(url, e.Message); LoadError = e.Message.Split('\n')[0]; Loading = false; Settled++; }
    }

    public async Task ReloadAsync()
    {
        if (_page == null) return;
        try { await _page.ReloadAsync(new PageReloadOptions { WaitUntil = WaitUntilState.Commit }); } catch (PlaywrightException e) { Log?.Invoke(e.Message); }
    }

    async Task ShowErrorAsync(string url, string error)
    {
        if (_page == null) return;
        var first = error.Split('\n')[0];
        var html = $$"""
            <!doctype html><meta name=viewport content="width=device-width,viewport-fit=cover">
            <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
            <body style="margin:0;height:100vh;display:grid;place-items:center;background:#1c1c1e;color:#f2f2f7;
            font:15px system-ui,'Segoe UI',sans-serif;text-align:center;padding:env(safe-area-inset-top) 24px 0">
            <div><div style="font-size:17px;font-weight:600;margin-bottom:6px">Can't open the page</div>
            <div style="opacity:.6;word-break:break-all">{{System.Net.WebUtility.HtmlEncode(url)}}</div>
            <div style="opacity:.45;margin-top:10px;font-size:13px">{{System.Net.WebUtility.HtmlEncode(first)}}</div></div>
            """;
        try { await _page.SetContentAsync(html); } catch { }
    }

    /// New posture: viewport size and runtime state. Reloads also start from this state.
    public async Task UpdateAsync(Avalonia.Size viewport, PageState state)
    {
        var vp = ((int)Math.Round(viewport.Width), (int)Math.Round(viewport.Height));
        var changed = state != _state || !state.Permissions.SequenceEqual(_state.Permissions);
        _state = state;
        if (_page == null) return;
        if (vp != _viewport)
        {
            _viewport = vp;
            await _page.SetViewportSizeAsync(vp.Item1, vp.Item2);
        }
        if (!changed) return;
        await InstallScriptsAsync();
        var js = state.Json();
        try
        {
            await _page.EvaluateAsync($"window.__pwasim && window.__pwasim.update({js}); window.__pwasimApis && window.__pwasimApis.update({js})");
        }
        catch (PlaywrightException e) { Log?.Invoke(e.Message); }
    }

    /// A classic (service-worker) push: handed to the page and its controlling worker.
    public async Task DeliverPushAsync(string text)
    {
        if (_page == null) return;
        try { await _page.EvaluateAsync("t => window.__pwasimApis && window.__pwasimApis.push(t)", text); } catch { }
    }

    // ------------------------------------------------------------------ input (serialized)

    void Enqueue(Func<IPage, Task> f, bool isMove = false)
    {
        var page = _page;
        if (page == null) return;
        lock (_queueLock)
        {
            if (isMove)
            {
                if (_pendingMoves > 2) return;       // drop moves while the browser catches up
                _pendingMoves++;
            }
            _queue = _queue.ContinueWith(async _ =>
            {
                try { await f(page); } catch (Exception e) { Log?.Invoke(e.Message); }
                finally { if (isMove) Interlocked.Decrement(ref _pendingMoves); }
            }, TaskScheduler.Default).Unwrap();
        }
    }

    public void MouseMove(double x, double y) => Enqueue(p => p.Mouse.MoveAsync((float)x, (float)y), isMove: true);
    public void MouseDown(double x, double y) => Enqueue(async p => { await p.Mouse.MoveAsync((float)x, (float)y); await p.Mouse.DownAsync(); });
    public void MouseUp(double x, double y) => Enqueue(async p => { await p.Mouse.MoveAsync((float)x, (float)y); await p.Mouse.UpAsync(); });
    public void Wheel(double x, double y, double dx, double dy) => Enqueue(async p => { await p.Mouse.MoveAsync((float)x, (float)y); await p.Mouse.WheelAsync((float)dx, (float)dy); });
    public void InsertText(string text) => Enqueue(p => p.Keyboard.InsertTextAsync(text));
    public void Press(string key) => Enqueue(p => p.Keyboard.PressAsync(key));

    public async Task<byte[]?> ScreenshotAsync()
    {
        if (_page == null) return null;
        try { return await _page.ScreenshotAsync(new PageScreenshotOptions { Type = ScreenshotType.Png }); } catch { return null; }
    }

    /// The device's measured UA with the chosen iOS version. Safari froze the OS token at 18_x
    /// from iOS 26 on (measured: iOS 27 reports "iPhone OS 18_7"); older versions report their own.
    public static string UserAgent(string measured, string ios)
    {
        var parts = ios.Split('.');
        var major = int.TryParse(parts[0], out var m) ? m : 27;
        var minor = parts.Length > 1 ? parts[1] : "0";
        var ua = Regex.Replace(measured, @"Version/[0-9.]+", $"Version/{major}.{minor}");
        if (major < 26) ua = Regex.Replace(ua, @"iPhone OS [0-9_]+", $"iPhone OS {major}_{minor}");
        return ua;
    }

    public async Task StopAsync()
    {
        if (_ctx != null)
        {
            try { await _ctx.CloseAsync(); } catch { }
            _ctx = null; _page = null; _initScript = null;
        }
    }

    public async ValueTask DisposeAsync()
    {
        await StopAsync();
        _pw?.Dispose();
        _pw = null;
    }
}
