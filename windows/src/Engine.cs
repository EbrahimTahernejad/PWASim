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
    readonly string _runtime, _apis;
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
    public Func<JsonElement, Task<JsonNode?>>? Ask;       // permission, subscribe, getSubscription, unsubscribe
    public PageFacts CurrentFacts { get; private set; } = new(null, null, null, false, "");
    public string Url => _page?.Url ?? "";
    public string EngineVersion { get; private set; } = "";

    public Engine(string profileDir)
    {
        _profileDir = profileDir;
        _runtime = File.ReadAllText(Res.Path("pwasim-runtime.js") ?? throw new FileNotFoundException("pwasim-runtime.js"));
        _apis = File.ReadAllText(Res.Path("pwasim-apis.js") ?? throw new FileNotFoundException("pwasim-apis.js"));
    }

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

    async Task InstallScriptsAsync()
    {
        if (_ctx == null) return;
        if (_initScript != null) { try { await _initScript.DisposeAsync(); } catch { } }
        var script = $"window.__pwasimInitial = {_state.Json()};\n{HostShim}\n{_runtime}\n{_apis}";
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
        try { await _page.GotoAsync(url, new PageGotoOptions { WaitUntil = WaitUntilState.Commit, Timeout = 30000 }); }
        catch (PlaywrightException e) { await ShowErrorAsync(url, e.Message); }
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
