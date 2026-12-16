using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Media.Imaging;
using Avalonia.Threading;
using Microsoft.Playwright;

namespace PWASim;

/// What each MCP tool does (names, schemas and descriptions: shared/mcp-tools.json; overview:
/// docs/mcp.md). Port of macos/Sources/PWASim/AgentTools.swift. Everything here runs on the UI thread.
public sealed partial class MainWindow
{
    sealed class AgentException : Exception { public AgentException(string s) : base(s) { } }
    readonly record struct Output(string Text, byte[]? Image = null);

    AgentServer? _agents;
    AgentGuideWindow? _guide;
    string? _startError;
    string _agentName = "";
    DateTime _lastCall = DateTime.MinValue;
    readonly SemaphoreSlim _oneCall = new(1, 1);
    int _evalCount;

    /// Shown in the title while an agent is at work.
    string? ActiveAgent => DateTime.UtcNow - _lastCall < TimeSpan.FromSeconds(60) ? _agentName : null;

    void StartAgents()
    {
        _agents = new AgentServer(AgentPipe.Name(_args), (tool, args, client) => Dispatcher.UIThread.InvokeAsync(() => ServeAsync(tool, args, client)));
        if (_settings.AllowAgents ?? true) _agents.Start();
    }

    void AllowAgents(bool on)
    {
        _settings.AllowAgents = on;
        SaveSettings();
        if (on) _agents?.Start(); else _agents?.Stop();
    }

    void ToggleAgents() => AllowAgents(!(_settings.AllowAgents ?? true));

    string AgentStatus() =>
        !(_settings.AllowAgents ?? true) ? "Agents can’t connect."
        : _agents is { Running: false, Problem: { } p } ? $"Agents can’t connect here: {p}."
        : ActiveAgent is { } who ? $"{who} is using PWASim." : "Agents can connect. None is using PWASim right now.";

    void ShowGuide()
    {
        if (_guide != null) { _guide.Activate(); return; }
        _guide = new AgentGuideWindow(_settings.GuideClient, _settings.AllowAgents ?? true, AllowAgents, AgentStatus, n => _settings.GuideClient = n);
        _guide.Closed += (_, _) => _guide = null;
        _guide.Show();
    }

    async Task GuidePicturesAsync(string dir)
    {
        ShowGuide();
        await Task.Delay(1000);
        try { await _guide!.SavePicturesAsync(dir); } catch (Exception e) { Console.Error.WriteLine(e); }
        Close();
    }

    async Task SetDarkAsync(bool on) { _settings.DarkMode = on; SaveSettings(); await _engine.SetDarkAsync(on); }

    async Task SetTouchAsync(bool on)
    {
        _settings.Touch = on;
        SaveSettings();
        var l = Layout;
        await (_applied = _engine.UpdateAsync(ContentSize(l), State(l)));
        await _engine.ReloadAsync();
    }

    /// alert(), confirm(), prompt() and "Leave this page?" from the page.
    async Task PageDialogAsync(IDialog d)
    {
        if (d.Type == "beforeunload") { await d.AcceptAsync(); return; }
        var host = Uri.TryCreate(_engine.Url, UriKind.Absolute, out var u) && u.Host.Length > 0 ? u.Host : "This page";
        if (d.Type == "alert") { await Dialog.Ask(this, host, d.Message, "OK"); await d.AcceptAsync(); return; }
        var field = d.Type == "prompt" ? new TextBox { Text = d.DefaultValue } : null;
        var ok = await Dialog.Ask(this, host, d.Message, field, new[] { "OK", "Cancel" }) == 0;
        if (ok) await d.AcceptAsync(field?.Text ?? ""); else await d.DismissAsync();
    }

    /// One call at a time, in order, whoever sent it.
    async Task<JsonObject> ServeAsync(string tool, JsonObject args, string client)
    {
        await _oneCall.WaitAsync();
        try
        {
            _agentName = client; _lastCall = DateTime.UtcNow;
            UpdateTitle();
            DispatcherTimer.RunOnce(UpdateTitle, TimeSpan.FromSeconds(61));
            Dialog.Activate = false;
            var content = new JsonArray();
            var error = false;
            try
            {
                if (!await Wait(45, () => _started || _startError != null))
                    throw new AgentException("PWASim is still preparing WebKit: the first run downloads it. Try again in a moment.");
                if (_startError != null) throw new AgentException(_startError);
                await _engine.ActivateAgentAsync();
                var o = await RunAsync(tool, args);
                if (o.Image != null) content.Add(new JsonObject { ["type"] = "image", ["data"] = Convert.ToBase64String(o.Image), ["mimeType"] = "image/png" });
                content.Add(new JsonObject { ["type"] = "text", ["text"] = o.Text });
            }
            catch (Exception e)
            {
                error = true;
                content.Add(new JsonObject { ["type"] = "text", ["text"] = e is AgentException ? e.Message : Reason(e) });
                if (e is not (AgentException or PlaywrightException)) Console.Error.WriteLine(e);
            }
            _lastCall = DateTime.UtcNow;
            return new JsonObject { ["content"] = content, ["isError"] = error };
        }
        finally { Dialog.Activate = true; _oneCall.Release(); }
    }

    static readonly HashSet<string> WorkBehindDialog = new() { "status", "answer_dialog", "screenshot", "console_logs", "network_requests" };

    async Task<Output> RunAsync(string tool, JsonObject a)
    {
        // A dialog stops the page, so most tools would only time out behind it.
        if (Dialog.Current is { } d && !WorkBehindDialog.Contains(tool))
            throw new AgentException($"A dialog is open: {d.Summary} Use answer_dialog first.");
        return tool switch
        {
            "status" => new(StatusText()),
            "configure" => new(await ConfigureAsync(a)),
            "navigate" => new(await NavigateAsync(a)),
            "snapshot" => new(await SnapshotAsync(a)),
            "screenshot" => await ScreenshotToolAsync(a),
            "tap" => new(await TapAsync(a)),
            "swipe" => new(await SwipeAsync(a)),
            "type" => new(await TypeAsync(a)),
            "press_key" => new(await PressKeyAsync(a)),
            "evaluate" => new(await EvaluateAsync(Str(a, "script") ?? "", Ms(a, "timeout_ms", 15000))),
            "wait_for" => new(await WaitForAsync(a)),
            "console_logs" => new(ConsoleLogs(a)),
            "network_requests" => new(NetworkRequests(a)),
            "check_pwa" => new(await CheckPwaAsync()),
            "storage" => new(await StorageAsync(a)),
            "send_push" => new(await SendPushAsync(a)),
            "answer_dialog" => new(await AnswerDialogAsync(a)),
            _ => throw new AgentException($"Unknown tool: {tool}"),
        };
    }

    // ------------------------------------------------------------------ arguments and waiting

    static string? Str(JsonObject a, string k) => a[k] is JsonValue v && v.TryGetValue<string>(out var s) && s.Length > 0 ? s : null;
    static double? Num(JsonObject a, string k) => a[k] is JsonValue v && v.GetValueKind() == JsonValueKind.Number ? v.GetValue<JsonElement>().GetDouble() : null;
    static bool? Flag(JsonObject a, string k) => a[k] is JsonValue v ? v.GetValueKind() switch { JsonValueKind.True => true, JsonValueKind.False => false, _ => null } : null;
    /// Milliseconds in, seconds out.
    static double Ms(JsonObject a, string k, double d) => Math.Clamp(Num(a, k) ?? d, 0, 600_000) / 1000;
    static Task Pause(double s) => Task.Delay(TimeSpan.FromSeconds(Math.Max(0, s)));
    static string Fmt(double v) => v == Math.Round(v) ? ((long)v).ToString(CultureInfo.InvariantCulture) : v.ToString("0.0", CultureInfo.InvariantCulture);
    static string Cut(string s, int n) => s.Length > n ? s[..n] : s;

    static async Task<bool> Wait(double seconds, Func<bool> done)
    {
        var end = DateTime.UtcNow.AddSeconds(seconds);
        while (!done()) { if (DateTime.UtcNow > end) return false; await Task.Delay(40); }
        return true;
    }

    static string Reason(Exception e)
    {
        var s = e.Message.Split("\nCall log:")[0].Trim();
        return s.Split('\n')[0];
    }

    /// Waits for work in the page. Gives up early when a dialog stops the page.
    static async Task<T> InPage<T>(Task<T> work, double timeout)
    {
        var end = DateTime.UtcNow.AddSeconds(timeout);
        while (!work.IsCompleted)
        {
            if (Dialog.Current is { } d) throw new AgentException($"The page is waiting on a dialog: {d.Summary} Use answer_dialog.");
            if (DateTime.UtcNow > end) throw new AgentException($"The page didn't answer within {(int)timeout} s. Its script may be stuck or still loading.");
            await Task.WhenAny(work, Task.Delay(20));
        }
        return await work;
    }

    IPage ThePage => _engine.Page ?? throw new AgentException("No page is open.");

    /// Calls one of the page script's functions (shared/runtime/pwasim-agent.js).
    async Task<JsonObject> Agent(string fn, double timeout, params JsonNode?[] args)
    {
        string? s;
        try
        {
            var call = new JsonArray(fn, new JsonArray(args)).ToJsonString();
            s = await InPage(ThePage.EvaluateAsync<string?>("async (a) => { const [fn, args] = JSON.parse(a); return await window.__pwasimAgent[fn](...args); }", call), timeout);
        }
        catch (PlaywrightException e) { throw new AgentException("The page can't be read: " + Reason(e)); }
        if (s == null || JsonNode.Parse(s) is not JsonObject o) throw new AgentException("The page gave no answer.");
        if (Str(o, "error") is { } err) throw new AgentException(err);
        return o;
    }
    Task<JsonObject> Agent(string fn, JsonObject? arg = null) => Agent(fn, 15, arg ?? new JsonObject());

    /// One input step. A dialog it opens holds the page, so don't wait for the step behind it.
    async Task Input(Func<IPage, Task> f)
    {
        var t = _engine.InputAsync(f);
        var end = DateTime.UtcNow.AddSeconds(10);
        while (!t.IsCompleted && Dialog.Current == null && DateTime.UtcNow < end) await Task.WhenAny(t, Task.Delay(20));
        if (t.IsCompleted) await t;
    }

    /// Posture and state changes have reached the page.
    async Task Still()
    {
        for (int i = 0; i < 5; i++)
        {
            var t = _applied;
            try { await t; } catch (Exception e) { Console.Error.WriteLine("PWASim: " + e.Message); }
            if (t == _applied) return;
        }
    }

    Rect WebRect => DeviceRenderer.ContentRect(Layout, _view.Chrome);

    // ------------------------------------------------------------------ what happened as a result

    readonly record struct Mark(DateTime Time, string Url);
    Mark Now() => new(DateTime.Now, _engine.Url);

    /// Waits for what an action set off, then says what the agent would otherwise have to ask for.
    async Task<string> Aftermath(Mark m, double settle = 0.35)
    {
        await Pause(settle);
        if (Dialog.Current == null) await Wait(10, () => !_engine.Loading || Dialog.Current != null);
        var o = new List<string>();
        if (_engine.Url != m.Url)
        {
            o.Add($"The page is now {_engine.Url}.");
            if (_engine.LoadError is { } e) o.Add("It failed to load: " + e);
        }
        if (Dialog.Current is { } d) o.Add($"A dialog opened: {d.Summary} Use answer_dialog.");
        if (await BannerText() is { } b) o.Add("Notification showing: " + b);
        var errors = Entries(m.Time).Where(x => x.Level == "error").ToList();
        if (errors.Count > 0) o.Add("Errors logged:\n" + string.Join("\n", errors.TakeLast(5).Select(x => "  " + Cut(x.Text, 400))));
        return o.Count == 0 ? "" : "\n" + string.Join("\n", o);
    }

    Banner? LiveBanner => _view.Banner is { } b && b.Until > DateTime.Now ? b : null;

    async Task<string?> BannerText()
    {
        if (LiveBanner is not { } b) return null;
        await Wait(1, () => b.LastRect.Width > 0);    // placed when it is first drawn
        var r = b.LastRect;
        return $"“{b.Title}” {b.Body} @{Fmt(r.X)},{Fmt(r.Y)} {Fmt(Math.Round(r.Width))}×{Fmt(Math.Round(r.Height))} (tap it at these points to open it)";
    }

    // ------------------------------------------------------------------ status

    int[] AllowedRotations => new[] { 0, 90, 180, 270 }.Where(r => _device.AllowedPhysical.Contains(r)
        && _device.Screens[_device.ScreenKey(_folded)].Orientations.ContainsKey(_device.WebAngle(r, _folded).ToString())).ToArray();

    string StatusText()
    {
        var l = Layout; var w = WebRect; var f = _engine.CurrentFacts;
        var s = new List<string> { $"PWASim {McpBridge.Version} on Windows" };
        var fold = _device.IsFoldable ? $", {(_folded ? "folded (outer screen)" : "unfolded (inner screen)")}" : "";
        s.Add($"Device: {_device.Name} [{_device.Id}]{fold}, {l.OrientationType}, rotation {_rotation} (allowed here: {string.Join(", ", AllowedRotations)})");
        s.Add($"Screen: {Fmt(l.ScreenSize.Width)}×{Fmt(l.ScreenSize.Height)} pt at {Fmt(_device.Scale)}x. Safe area: top {Fmt(l.Insets.Top)}, right {Fmt(l.Insets.Right)}, bottom {Fmt(l.Insets.Bottom)}, left {Fmt(l.Insets.Left)}");
        s.Add($"Web view: {Fmt(w.Width)}×{Fmt(w.Height)} pt at {Fmt(w.X)},{Fmt(w.Y)}. Status bar style: {f.StatusBarStyle ?? "default"}");
        s.Add($"Engine: Playwright WebKit {_engine.EngineVersion}, behaving as iOS {Ios}");
        s.Add($"Page: {_engine.Url}{(f.Title.Length > 0 ? $" “{f.Title}”" : "")}{(_engine.Loading ? " (loading)" : "")}");
        if (_engine.LoadError is { } err) s.Add("It failed to load: " + err);
        var o = CurrentOrigin ?? "";
        var loc = _settings.Location is { } p ? $"{p.Name} ({p.Lat.ToString(CultureInfo.InvariantCulture)}, {p.Lon.ToString(CultureInfo.InvariantCulture)})" : "none";
        s.Add($"Dark mode {(_settings.DarkMode ? "on" : "off")}, touch {(_settings.Touch ?? true ? "on" : "off")}. Location: {loc}. Permissions: notifications {_settings.Permissions.GetValueOrDefault(o + "|notifications", "ask")}, geolocation {_settings.Permissions.GetValueOrDefault(o + "|geolocation", "ask")}");
        if (Dialog.Current is { } d) s.Add("Dialog open: " + d.Summary);
        if (LiveBanner is { } b) s.Add($"Notification showing: “{b.Title}” {b.Body}");
        var errors = Entries(_engine.PageStart).Count(x => x.Level == "error");
        if (errors > 0) s.Add($"{errors} console error(s) on this page");
        s.Add("\nDevices: " + string.Join(", ", _catalog.Devices.Select(x => $"{x.Id} ({x.Name}{(x.IsFoldable ? ", foldable" : "")})")));
        return string.Join("\n", s);
    }

    // ------------------------------------------------------------------ configure

    async Task TurnTo(int r)
    {
        var diff = (r - _rotation + 360) % 360;
        if (diff == 0) return;
        _rotation = r;
        ApplyDevice(diff == 270 ? -90 : diff);
        await Pause(0.35);     // the turn itself, as on macOS
        await Still();
    }

    async Task<string> ConfigureAsync(JsonObject a)
    {
        var m = Now();
        await Still();
        var loads = false;
        var before = _engine.Settled;
        if (Str(a, "device") is { } id)
        {
            if (_catalog.Devices.All(x => x.Id != id)) throw new AgentException($"No device “{id}”. Devices: {string.Join(", ", _catalog.Devices.Select(x => x.Id))}");
            if (id != _device.Id) { SelectDevice(id); loads = true; await Still(); }
        }
        if (Flag(a, "folded") is { } fold)
        {
            if (!_device.IsFoldable) throw new AgentException($"{_device.Name} doesn't fold.");
            if (fold != _folded) { ToggleFold(); await Still(); }
        }
        var allowed = AllowedRotations;
        if (Num(a, "rotation") is { } rot)
        {
            if (!allowed.Contains((int)rot)) throw new AgentException($"{_device.Name} can't take rotation {(int)rot} here. Allowed: {string.Join(", ", allowed)}");
            await TurnTo((int)rot);
        }
        else if (Str(a, "orientation") is { } o && !Layout.OrientationType.StartsWith(o))
        {
            var fits = allowed.Where(r => new DeviceLayout(_device, _device.ScreenKey(_folded), _device.WebAngle(r, _folded)).OrientationType.StartsWith(o)).ToArray();
            if (fits.Length == 0) throw new AgentException($"This screen has no {o} position.");
            await TurnTo(fits[0]);
        }
        if (Flag(a, "dark_mode") is { } dark) await SetDarkAsync(dark);
        if (Flag(a, "clean_status_bar") is { } clean) { _settings.CleanStatusBar = clean; RefreshChrome(); }
        if (Flag(a, "show_safe_areas") is { } safe) { _settings.ShowSafeAreas = safe; RefreshChrome(); }
        if (Flag(a, "touch") is { } touch && touch != (_settings.Touch ?? true)) { await SetTouchAsync(touch); loads = true; }
        if (a["location"] is JsonObject loc)
        {
            if (Flag(loc, "none") == true) SetLocation(null);
            else if (Num(loc, "latitude") is { } la && Num(loc, "longitude") is { } lo && Math.Abs(la) <= 90 && Math.Abs(lo) <= 180) SetLocation(new SimLocation("Custom", la, lo));
            else throw new AgentException("location needs latitude (-90 to 90) and longitude (-180 to 180), or none.");
        }
        if (a["permissions"] is JsonObject ps)
        {
            if (CurrentOrigin is not { } origin) throw new AgentException("Permissions belong to a site: open an http or https page first.");
            foreach (var k in new[] { "notifications", "geolocation" })
                if (Str(ps, k) is { } v) { if (v == "ask") _settings.Permissions.Remove($"{origin}|{k}"); else _settings.Permissions[$"{origin}|{k}"] = v; }
            SaveSettings();
            var l = Layout;
            _applied = _engine.UpdateAsync(ContentSize(l), State(l));
        }
        if (loads) await Wait(15, () => _engine.Settled > before);
        await Still();
        var after = await Aftermath(m, 0.5);
        return StatusText().Split("\n\n")[0] + after;
    }

    // ------------------------------------------------------------------ pages

    async Task<string> NavigateAsync(JsonObject a)
    {
        var page = ThePage;
        var before = _engine.Settled; var start = DateTime.Now;
        Task going;
        if (Str(a, "url") is { } u) going = OpenAsync(u);
        else switch (Str(a, "action"))
        {
            case "reload": going = _engine.ReloadAsync(); break;
            case "hard_reload":
                // Playwright can't reload past the HTTP cache, so refresh the page's own files in it first.
                try
                {
                    await InPage(page.EvaluateAsync<int>("""
                        async () => {
                          const own = performance.getEntriesByType('resource').filter((e) => ['link', 'script', 'css', 'img'].includes(e.initiatorType)).map((e) => e.name);
                          await Promise.all([location.href, ...own].slice(0, 300).map((u) => fetch(u, { cache: 'reload', mode: 'no-cors' }).catch(() => {})));
                          return 1;
                        }
                        """), 20);
                }
                catch (PlaywrightException) { }
                start = DateTime.Now;
                going = _engine.ReloadAsync();
                break;
            case "back" or "forward":
            {
                var back = Str(a, "action") == "back";
                var was = page.Url;
                var t = back ? page.GoBackAsync(new PageGoBackOptions { WaitUntil = WaitUntilState.Commit }) : page.GoForwardAsync(new PageGoForwardOptions { WaitUntil = WaitUntilState.Commit });
                if (await InPage(t, 15) == null && page.Url == was) throw new AgentException($"There is no page to go {(back ? "back" : "forward")} to.");
                going = Task.CompletedTask;
                break;
            }
            default: throw new AgentException("Give a url, or an action: reload, hard_reload, back or forward.");
        }
        var timeout = Ms(a, "timeout_ms", 30000);
        // Moves within a page (a #hash, pushState history) never report a finished load.
        var ok = await Wait(timeout, () => _engine.Settled > before || Dialog.Current != null || (going.IsCompleted && !_engine.Loading && (DateTime.Now - start).TotalSeconds > 0.8));
        var took = (int)(DateTime.Now - start).TotalMilliseconds;
        await Pause(0.3);
        await Still();
        if (_engine.LoadError is { } err) throw new AgentException($"Couldn't open {Str(a, "url") ?? "the page"}: {err}");
        var requests = _engine.Requests();
        var doc = requests.LastOrDefault(r => r.Url.Split('#')[0] == page.Url.Split('#')[0] && r.Time >= start);
        var s = ok ? $"Opened {page.Url}" : $"Still loading {page.Url} after {(int)timeout} s";
        // From the page itself: its report to the app (CurrentFacts) can come later.
        var title = _engine.CurrentFacts.Title;
        if (Dialog.Current == null && ok) try { title = await InPage(page.TitleAsync(), 5); } catch (Exception e) when (e is PlaywrightException or AgentException) { }
        if (title.Length > 0) s += $" “{title}”";
        if (doc is { Status: > 0 }) s += $", HTTP {doc.Status}";
        s += $", {took} ms.";
        if (Dialog.Current is { } d) s += $"\nA dialog opened: {d.Summary} Use answer_dialog.";
        var bad = Entries(start).Where(x => x.Level == "error").ToList();
        if (bad.Count > 0) s += $"\n{bad.Count} error(s) logged:\n" + string.Join("\n", bad.TakeLast(5).Select(x => "  " + Cut(x.Text, 400)));
        var failed = requests.Where(r => r.Time >= start && r.Failed).ToList();
        if (failed.Count > 0) s += $"\n{failed.Count} request(s) failed:\n" + string.Join("\n", failed.TakeLast(5).Select(r => "  " + Line(r)));
        return s;
    }

    async Task<string> SnapshotAsync(JsonObject a)
    {
        await Still();
        var w = WebRect;
        var q = new JsonObject { ["dx"] = w.X, ["dy"] = w.Y };
        if (Str(a, "selector") is { } sel) q["selector"] = sel;
        if (Flag(a, "interactive_only") is { } i) q["interactive"] = i;
        if (Flag(a, "visible_only") is { } v) q["visible"] = v;
        if (Num(a, "max_chars") is { } n) q["maxChars"] = n;
        var r = await Agent("snapshot", q);
        double At(string k, int x) => (r[k] as JsonArray)?[x]?.GetValue<JsonElement>().GetDouble() ?? 0;
        var s = $"{Str(r, "url")} “{Str(r, "title")}”, scrolled {Fmt(At("scroll", 1))} of {Fmt(At("scrollable", 1))} pt";
        if (At("scrollable", 0) > 0) s += $" (sideways {Fmt(At("scroll", 0))} of {Fmt(At("scrollable", 0))})";
        s += "\n" + Str(r, "text");
        if (Num(r, "cut") is { } c && c > 0) s += $"\n…{Fmt(c)} more line(s) left out. Raise max_chars, or use selector, interactive_only or visible_only.";
        if (await BannerText() is { } b) s += "\nNotification showing: " + b;
        return s;
    }

    async Task<Output> ScreenshotToolAsync(JsonObject a)
    {
        await Still();
        bool full = Flag(a, "full_resolution") ?? false, only = Flag(a, "page_only") ?? false;
        Bitmap? shot = null;
        if (Dialog.Current == null)      // an open dialog stops the page, so the last frame has to do
        {
            var t = _engine.ScreenshotAsync();
            await Wait(15, () => t.IsCompleted || Dialog.Current != null);
            if (t.IsCompleted && await t is { } png) shot = new Bitmap(new MemoryStream(png));
        }
        var l = Layout;
        var area = only ? WebRect : new Rect(l.ScreenSize);
        var bytes = new MemoryStream();
        PixelSize size;
        using (shot)
        using (var rtb = DeviceView.RenderScreen(l, _view.Chrome, shot ?? _view.CurrentFrame, full ? l.Device.Scale : 1, area))
        {
            rtb.Save(bytes);
            size = rtb.PixelSize;
        }
        var s = $"{_device.Name}, {l.OrientationType}, {size.Width}×{size.Height} px";
        s += full ? $". Divide positions by {Fmt(_device.Scale)} for points." : ", 1 px = 1 pt.";
        if (only && area.Position != default) s += $" Add {Fmt(area.X)},{Fmt(area.Y)} to positions: the web view starts there.";
        if (await BannerText() is { } b) s += "\nA notification is showing but not in the picture: " + b;
        if (Dialog.Current is { } d) s += "\nA dialog is open but not in the picture: " + d.Summary;
        return new(s, bytes.ToArray());
    }

    // ------------------------------------------------------------------ touch

    static Task Move(IPage p, Point q) => p.Mouse.MoveAsync((float)q.X, (float)q.Y);

    async Task Press(Point q, double hold, int clicks = 1)
    {
        await Input(async p => { await Move(p, q); await p.Mouse.DownAsync(new MouseDownOptions { ClickCount = clicks }); });
        await Pause(hold);
        await Input(p => p.Mouse.UpAsync(new MouseUpOptions { ClickCount = clicks }));
    }

    /// A press point in page coordinates, from a ref, a selector, or screen x and y.
    async Task<(Point, string)> Target(JsonObject a)
    {
        if (Str(a, "ref") != null || Str(a, "selector") != null)
        {
            var q = Str(a, "ref") is { } rf ? new JsonObject { ["ref"] = rf } : new JsonObject { ["selector"] = Str(a, "selector") };
            var r = await Agent("locate", q);
            if (Num(r, "x") is not { } x || Num(r, "y") is not { } y) throw new AgentException("The element has no position.");
            if (Flag(r, "disabled") == true) throw new AgentException($"{Str(r, "what") ?? "It"} is disabled.");
            return (new Point(x, y), Str(r, "what") ?? "element");
        }
        if (Num(a, "x") is not { } sx || Num(a, "y") is not { } sy) throw new AgentException("Give a ref, a selector, or x and y.");
        var w = WebRect;
        if (sx < w.X || sy < w.Y || sx >= w.Right || sy >= w.Bottom)
            throw new AgentException($"{Fmt(sx)},{Fmt(sy)} is outside the page. The web view covers {Fmt(w.X)},{Fmt(w.Y)} to {Fmt(w.Right)},{Fmt(w.Bottom)}.");
        var p = new Point(sx - w.X, sy - w.Y);
        var at = await Agent("at", 5, p.X, p.Y);
        return (p, Str(at, "what") ?? "");
    }

    string Where(Point p) { var w = WebRect; return $"{Fmt(Math.Round(p.X + w.X))},{Fmt(Math.Round(p.Y + w.Y))}"; }

    async Task<string> TapAsync(JsonObject a)
    {
        var m = Now();
        if (Num(a, "x") is { } bx && Num(a, "y") is { } by && LiveBanner is { } b && b.LastRect.Contains(new Point(bx, by)))
        {
            _view.Banner = null;
            _view.InvalidateVisual();
            if (b.Navigate != null) _ = OpenAsync(b.Navigate);
            return $"Tapped the notification “{b.Title}”." + await Aftermath(m, 0.6);
        }
        var (p, what) = await Target(a);
        var kind = Str(a, "kind") ?? "tap";
        await Press(p, kind == "long_press" ? 0.6 : 0.05);
        if (kind == "double_tap") { await Pause(0.06); await Press(p, 0.05, 2); }
        var verb = kind switch { "double_tap" => "Double-tapped", "long_press" => "Long-pressed", _ => "Tapped" };
        return $"{verb} {what} at {Where(p)}." + await Aftermath(m);
    }

    async Task<string> SwipeAsync(JsonObject a)
    {
        var m = Now();
        var w = WebRect;
        var box = new Rect(w.Size).Deflate(4);
        Point Inside(Point p) => new(Math.Clamp(p.X, box.X, box.Right), Math.Clamp(p.Y, box.Y, box.Bottom));
        Point? At(string k) => a[k] is JsonObject o && Num(o, "x") is { } x && Num(o, "y") is { } y ? new Point(x - w.X, y - w.Y) : null;
        Point from, to;
        var what = "";
        if (At("from") is { } f && At("to") is { } t) { from = f; to = t; }
        else
        {
            Vector d = Str(a, "direction") switch
            {
                "down" => new(0, -1), "up" => new(0, 1), "right" => new(-1, 0), "left" => new(1, 0),
                _ => throw new AgentException("Give a direction (up, down, left, right), or from and to."),
            };
            var distance = Num(a, "distance") ?? (d.X == 0 ? w.Height : w.Width) * 0.6;
            if (Str(a, "ref") != null || Str(a, "selector") != null) (from, what) = await Target(a);
            else from = box.Center - d * (distance / 2);
            from = Inside(from);
            to = Inside(from + d * distance);
        }
        if (!new Rect(w.Size).Contains(from)) throw new AgentException("The swipe starts outside the page.");
        var was = await Agent("scrollers");
        var time = Math.Max(0.03, Ms(a, "duration_ms", 250));
        var steps = Math.Max(3, (int)(time / 0.016));
        await Input(async p => { await Move(p, from); await p.Mouse.DownAsync(); });
        var start = DateTime.UtcNow;
        for (int i = 1; i <= steps; i++)
        {
            await Pause(time * i / steps - (DateTime.UtcNow - start).TotalSeconds);
            var k = (double)i / steps;
            await Input(p => Move(p, from + (to - from) * k));
        }
        await Pause(Ms(a, "hold_ms", 0));
        await Input(p => p.Mouse.UpAsync());
        // Rest: two looks 150 ms apart that agree.
        var now = await Agent("scrollers");
        for (int i = 0; i < 40; i++)
        {
            await Pause(0.15);
            var n = await Agent("scrollers");
            var same = n.ToJsonString() == now.ToJsonString() && Flag(n, "moving") != true;
            now = n;
            if (same) break;
        }
        var moved = new List<string>();
        foreach (var k in was.Select(x => x.Key).Union(now.Select(x => x.Key)).OrderBy(x => x, StringComparer.Ordinal))
        {
            JsonArray? o = was[k] as JsonArray, n = now[k] as JsonArray;
            double V(JsonArray? x, int i) => x != null && x.Count > i && x[i]?.GetValueKind() == JsonValueKind.Number ? x[i]!.GetValue<JsonElement>().GetDouble() : 0;
            var name = k == "page" ? "The page" : $"{(n ?? o)?.Last()} [ref={k}]";
            if (V(o, 1) != V(n, 1)) moved.Add($"{name} scrolled from {Fmt(V(o, 1))} to {Fmt(V(n, 1))} pt.");
            if (V(o, 0) != V(n, 0)) moved.Add($"{name} scrolled sideways from {Fmt(V(o, 0))} to {Fmt(V(n, 0))} pt.");
        }
        return $"Swiped {(what.Length > 0 ? $"on {what} " : "")}from {Where(from)} to {Where(to)}. " + (moved.Count == 0 ? "Nothing scrolled." : string.Join(" ", moved)) + await Aftermath(m, 0.1);
    }

    // ------------------------------------------------------------------ keyboard

    static readonly Dictionary<string, string> KeyNames = new(StringComparer.OrdinalIgnoreCase)
    {
        ["Enter"] = "Enter", ["Return"] = "Enter", ["Tab"] = "Tab", ["Escape"] = "Escape", ["Backspace"] = "Backspace", ["Space"] = "Space", ["Delete"] = "Delete",
        ["ArrowLeft"] = "ArrowLeft", ["ArrowRight"] = "ArrowRight", ["ArrowUp"] = "ArrowUp", ["ArrowDown"] = "ArrowDown",
        ["Home"] = "Home", ["End"] = "End", ["PageUp"] = "PageUp", ["PageDown"] = "PageDown",
    };

    async Task PressOne(string name)
    {
        var parts = name == "+" ? new List<string> { "+" } : name.Split('+', StringSplitOptions.RemoveEmptyEntries).ToList();
        if (parts.Count == 0) throw new AgentException("Name a key, e.g. Enter.");
        var last = parts[^1];
        var mods = parts.Take(parts.Count - 1).Select(p => p.ToLowerInvariant() switch
        {
            "shift" => "Shift", "alt" or "option" => "Alt", "control" or "ctrl" => "Control",
            "meta" or "cmd" or "command" or "controlormeta" => "ControlOrMeta",    // editing shortcuts use the host's key
            _ => throw new AgentException($"Unknown modifier “{p}”. Use Shift, Alt, Control or Meta."),
        }).ToList();
        if (KeyNames.TryGetValue(last, out var k)) last = k;
        else if (last.Length != 1) throw new AgentException($"Unknown key “{last}”. Use a single character or one of: Enter, Tab, Escape, Backspace, Delete, Space, Home, End, PageUp, PageDown, ArrowUp, ArrowDown, ArrowLeft, ArrowRight.");
        await Input(p => p.Keyboard.PressAsync(string.Join("+", mods.Append(last))));
        await Pause(0.03);
    }

    async Task<string> PressKeyAsync(JsonObject a)
    {
        var m = Now();
        var key = Str(a, "key") ?? "";
        var n = (int)Math.Clamp(Num(a, "times") ?? 1, 1, 100);
        for (int i = 0; i < n; i++) await PressOne(key);
        return $"Pressed {key}{(n > 1 ? $" {n} times" : "")}." + await Aftermath(m, 0.25);
    }

    async Task<string> TypeAsync(JsonObject a)
    {
        var m = Now();
        if (a["text"] is not JsonValue tv || !tv.TryGetValue<string>(out var text)) throw new AgentException("Give the text to type.");
        var append = Flag(a, "append") ?? false;
        var q = new JsonObject { ["text"] = text, ["clear"] = !append };
        if (Str(a, "ref") is { } rf) q["ref"] = rf; else if (Str(a, "selector") is { } sel) q["selector"] = sel;
        // Scroll the field into view first, as iOS does when the keyboard comes up.
        if (q["ref"] != null || q["selector"] != null) try { await Agent("locate", (JsonObject)q.DeepClone()); } catch (AgentException) { }
        var r = await Agent("focusField", q);
        var what = Str(r, "what") ?? "the field";
        string s;
        if (Str(r, "done") is { } done) s = $"{what}: {done}.";
        else
        {
            if (text.Length == 0) { if (!append) await PressOne("Backspace"); }
            else await Input(p => p.Keyboard.InsertTextAsync(text));
            await Pause(0.1);
            var v = await Agent("fieldValue");
            s = $"Typed into {what}." + (v["value"] is JsonValue x && x.TryGetValue<string>(out var val) ? $" It now has “{val}”." : "");
        }
        if (Flag(a, "submit") == true) { await PressOne("Enter"); s += " Pressed Return."; }
        return s + await Aftermath(m, 0.25);
    }

    // ------------------------------------------------------------------ script

    async Task<string> EvaluateAsync(string script, double timeout)
    {
        var src = script.Trim().TrimEnd(';', ' ', '\n', '\r', '\t');
        if (src.Length == 0) throw new AgentException("Give a script.");
        var token = ++_evalCount;
        // Run-time errors come back as data. So a rejected call that never set `ran` didn't parse,
        // and it is safe to try it again as statements.
        string Wrap(string inner) =>
            $"async () => {{ const __A = window.__pwasimAgent; __A.ran = {token}; try {{ const __v = await ({inner}\n); return JSON.stringify({{ ok: true, none: __v === undefined, text: __A.show(__v) }}); }} catch (__e) {{ return JSON.stringify({{ ok: false, text: __e instanceof Error ? __A.errorText(__e) : __A.show(__e) }}); }} }}";
        string? raw;
        var statements = false;
        try { raw = await InPage(ThePage.EvaluateAsync<string?>(Wrap(src)), timeout); }
        catch (PlaywrightException e)
        {
            var ran = -1;
            try { ran = await InPage(ThePage.EvaluateAsync<int>("() => window.__pwasimAgent ? window.__pwasimAgent.ran : -1"), 5); } catch (PlaywrightException) { }
            if (ran == token || e.Message.Contains("context was destroyed") || e.Message.Contains("has been closed"))
                throw new AgentException("The page went away while the script ran: " + Reason(e));
            statements = true;
            try { raw = await InPage(ThePage.EvaluateAsync<string?>(Wrap("(async () => {\n" + src + "\n})()")), timeout); }
            catch (PlaywrightException e2) { throw new AgentException(Reason(e2)); }
        }
        if (raw == null || JsonNode.Parse(raw) is not JsonObject o) throw new AgentException("The script gave no answer.");
        var text = o["text"]?.GetValue<string>() ?? "";
        if (Flag(o, "ok") != true) throw new AgentException(text);
        if (statements && Flag(o, "none") == true) return "Done, no value (use return to get one).";
        return text.Length > 50000 ? $"{text[..50000]}\n…{text.Length - 50000} more characters" : text;
    }

    async Task<string> WaitForAsync(JsonObject a)
    {
        var start = DateTime.UtcNow;
        string Took() => $"{(int)(DateTime.UtcNow - start).TotalMilliseconds} ms";
        if (a["time_ms"] != null)
        {
            var m = Now();
            await Pause(Math.Min(Ms(a, "time_ms", 0), 60));
            return $"Waited {Took()}." + await Aftermath(m, 0);
        }
        var timeout = Ms(a, "timeout_ms", 10000);
        string what;
        Func<Task<bool>> test;
        if (Str(a, "expression") is { } ex)
        {
            what = "the expression";
            test = async () => await EvaluateAsync($"!!({ex}\n)", timeout) == "true";
        }
        else
        {
            JsonObject q;
            if (Str(a, "text") is { } t) { q = new() { ["text"] = t }; what = $"“{t}”"; }
            else if (Str(a, "text_gone") is { } g) { q = new() { ["gone"] = g }; what = $"“{g}” to go"; }
            else if (Str(a, "selector") is { } s) { q = new() { ["selector"] = s }; what = s; }
            else throw new AgentException("Give text, text_gone, selector, expression or time_ms.");
            test = async () => Flag(await Agent("check", (JsonObject)q.DeepClone()), "ok") ?? false;
        }
        string? last;
        do
        {
            try { if (await test()) return $"Got {what} after {Took()}."; last = null; }
            catch (AgentException e) { last = e.Message; }     // the page may be between two loads
            await Pause(0.1);
        } while ((DateTime.UtcNow - start).TotalSeconds < timeout);
        throw new AgentException($"Waited {Took()} for {what}, which didn't happen." + (last != null ? $" Last error: {last}" : ""));
    }

    // ------------------------------------------------------------------ logs

    /// The part of WebKit's own text that page script's fuller version also has: objects differ.
    static string Head(string raw)
    {
        var s = raw.Split('\n')[0];
        var i = s.IndexOfAny(new[] { '{', '[' });
        foreach (var w in new[] { "Array(", "JSHandle@", "Object", "Proxy(" }) { var j = s.IndexOf(w, StringComparison.Ordinal); if (j >= 0 && (i < 0 || j < i)) i = j; }
        return (i < 0 ? s : s[..i]).Trim();
    }

    /// Console entries since a moment. WebKit's own feed adds what page script can't see (blocked
    /// loads, CORS and CSP messages, anything before the agent came); repeats are dropped.
    List<LogEntry> Entries(DateTime t)
    {
        var (page, raw) = _engine.Logs();
        var extra = raw.Where(r => r.Time >= t && !page.Any(p => p.Level == r.Level && Math.Abs((p.Time - r.Time).TotalSeconds) < 3
            && p.Text.Contains(Head(r.Text), StringComparison.OrdinalIgnoreCase)));
        return page.Where(p => p.Time >= t).Concat(extra).OrderBy(e => e.Time).ToList();
    }

    static int Rank(string level) => level switch { "error" or "assert" => 0, "warning" => 1, "debug" => 3, _ => 2 };

    string ConsoleLogs(JsonObject a)
    {
        var max = Str(a, "level") is { } lv ? Rank(lv) : 3;
        var l = Entries(Flag(a, "all_pages") == true ? DateTime.MinValue : _engine.PageStart).Where(e => Rank(e.Level) <= max);
        if (Str(a, "contains") is { } c) l = l.Where(e => e.Text.Contains(c, StringComparison.CurrentCultureIgnoreCase));
        var all = l.ToList();
        var some = all.TakeLast((int)Math.Max(1, Num(a, "limit") ?? 100)).ToList();
        if (Flag(a, "clear") == true) _engine.ClearLogs();
        if (some.Count == 0) return "No messages.";
        return (all.Count > some.Count ? $"Newest {some.Count} of {all.Count}:\n" : "")
            + string.Join("\n", some.Select(e => $"{e.Time.ToString("HH:mm:ss.fff", CultureInfo.InvariantCulture)} [{e.Level}] {e.Text}{(e.Source.Length > 0 ? $" ({e.Source})" : "")}"));
    }

    static string Line(NetEntry r)
    {
        var state = r.Error != null ? "failed: " + r.Error : r.End == null ? "pending" : r.Status.ToString();
        var time = r.End is { } end ? $" {(int)(end - r.Time).TotalMilliseconds} ms" : "";
        return $"{r.Method} {r.Url} [{r.Type}] {state}{time}";
    }

    string NetworkRequests(JsonObject a)
    {
        var l = _engine.Requests().Where(r => Flag(a, "all_pages") == true || r.Time >= _engine.PageStart);
        if (Flag(a, "failed_only") == true) l = l.Where(r => r.Failed);
        if (Str(a, "contains") is { } c) l = l.Where(r => r.Url.Contains(c, StringComparison.OrdinalIgnoreCase));
        var all = l.ToList();
        var some = all.TakeLast((int)Math.Max(1, Num(a, "limit") ?? 100)).ToList();
        if (some.Count == 0) return "No requests.";
        return (all.Count > some.Count ? $"Newest {some.Count} of {all.Count}:\n" : "")
            + string.Join("\n", some.Select(r => $"{r.Time.ToString("HH:mm:ss.fff", CultureInfo.InvariantCulture)} {Line(r)}"));
    }

    // ------------------------------------------------------------------ PWA check, storage, push, dialogs

    async Task<string> CheckPwaAsync()
    {
        await Still();
        var l = Layout; var w = WebRect; var i = State(l).Insets;    // 0 under an opaque status bar: the web view starts below it
        var r = await Agent("audit", 30, new JsonObject
        {
            ["insets"] = new JsonObject { ["top"] = i.Top, ["right"] = i.Right, ["bottom"] = i.Bottom, ["left"] = i.Left }, ["dx"] = w.X, ["dy"] = w.Y,
        });
        var items = (r["items"] as JsonArray ?? new JsonArray()).OfType<JsonObject>().Select(x => (Level: Str(x, "level") ?? "info", What: Str(x, "what") ?? "", Detail: Str(x, "detail") ?? "")).ToList();
        var errors = Entries(_engine.PageStart).Where(e => e.Level == "error").ToList();
        var bad = _engine.Requests().Where(x => x.Time >= _engine.PageStart && x.Failed).ToList();
        if (errors.Count > 0) items.Add(("warn", $"{errors.Count} console error(s)", string.Join("\n", errors.TakeLast(3).Select(e => Cut(e.Text, 200)))));
        if (bad.Count > 0) items.Add(("warn", $"{bad.Count} failed request(s)", string.Join("\n", bad.TakeLast(5).Select(Line))));
        int Count(string k) => items.Count(x => x.Level == k);
        var body = new[] { "fail", "warn", "info", "pass" }.SelectMany(k => items.Where(x => x.Level == k)).Select(x =>
        {
            var d = x.Detail.Replace("\n", "\n      ");
            return $"{x.Level.ToUpperInvariant(),-5} {x.What}" + (d.Length == 0 ? "" : (d.Contains('\n') ? "\n      " : ": ") + d);
        });
        return $"{_engine.Url} on {_device.Name}, {l.OrientationType}: {Count("fail")} failed, {Count("warn")} warnings, {Count("pass")} passed\n" + string.Join("\n", body);
    }

    async Task<string> StorageAsync(JsonObject a)
    {
        if (CurrentOrigin == null) throw new AgentException("Open an http or https page first.");
        if (Str(a, "action") == "clear")
        {
            var before = _engine.Settled;
            await _engine.ClearSiteDataAsync();
            await Wait(20, () => _engine.Settled > before);
            return $"Cleared storage, caches, service workers, databases and cookies for {CurrentOrigin}, and reloaded.";
        }
        var r = await Agent("storage");
        var s = new StringBuilder("Origin " + Str(r, "origin"));
        foreach (var (k, t) in new[] { ("local", "Local storage"), ("session", "Session storage") })
        {
            var d = r[k] as JsonObject ?? new JsonObject();
            s.Append($"\n{t}:" + (d.Count == 0 ? " empty" : ""));
            foreach (var p in d.OrderBy(p => p.Key, StringComparer.Ordinal)) s.Append($"\n  {p.Key} = {p.Value}");
        }
        var cookies = await _engine.CookiesAsync();
        // Page script can't read HttpOnly cookies, so their values stay hidden here too.
        s.Append("\nCookies:" + (cookies.Count == 0 ? " none" : ""));
        foreach (var c in cookies) s.Append($"\n  {c.Name} = {(c.HttpOnly ? "(HttpOnly, hidden)" : Cut(c.Value, 300))}");
        foreach (var (k, t) in new[] { ("workers", "Service workers"), ("caches", "Caches"), ("databases", "IndexedDB") })
        {
            var l = r[k] as JsonArray ?? new JsonArray();
            s.Append($"\n{t}:" + (l.Count == 0 ? " none" : ""));
            foreach (var x in l) s.Append("\n  " + x);
        }
        return s.ToString();
    }

    async Task<string> SendPushAsync(JsonObject a)
    {
        if (CurrentOrigin is not { } o) throw new AgentException("Open an http or https page first.");
        if (!IosAtLeast("16.4")) throw new AgentException($"iOS {Ios} has no Web Push (16.4 and later).");
        if (_settings.Permissions.GetValueOrDefault($"{o}|notifications") != "granted")
            throw new AgentException($"Notifications aren't allowed for {o}. Let the page ask, or use configure with permissions.notifications = granted.");
        var m = Now();
        byte[] payload;
        if (Str(a, "data") is { } data) payload = Encoding.UTF8.GetBytes(data);
        else
        {
            if (Str(a, "title") is not { } title) throw new AgentException("Give a title, or data.");
            if (!IosAtLeast("18.4")) throw new AgentException($"iOS {Ios} has no declarative push (18.4 and later). Use data, which goes to the page and its service worker.");
            var n = new JsonObject { ["title"] = title, ["navigate"] = Str(a, "navigate") ?? _engine.Url };
            if (Str(a, "body") is { } b) n["body"] = b;
            var p = new JsonObject { ["web_push"] = 8030, ["notification"] = n };
            if (Num(a, "badge") is { } badge) p["app_badge"] = ((int)badge).ToString();
            payload = Encoding.UTF8.GetBytes(p.ToJsonString());
        }
        await HandlePushAsync(o, payload);
        return $"Delivered {payload.Length} bytes to {o}." + await Aftermath(m, 0.5);
    }

    async Task<string> AnswerDialogAsync(JsonObject a)
    {
        if (Dialog.Current is not { } d) throw new AgentException("No dialog is open.");
        var m = Now();
        int k;
        if (Str(a, "button") is { } name)
        {
            static string Plain(string s) => s.Replace('’', '\'').ToLowerInvariant();
            k = Array.FindIndex(d.Buttons, b => Plain(b) == Plain(name));
            if (k < 0) throw new AgentException($"No button “{name}”. Buttons: {string.Join(" | ", d.Buttons)}");
        }
        else if (Flag(a, "accept") is { } yes) k = yes ? 0 : d.Buttons.Length - 1;
        else throw new AgentException("Give accept or button.");
        if (a["text"] is JsonValue tv && tv.TryGetValue<string>(out var text))
        {
            if (d.Field == null) throw new AgentException("This dialog has no text field.");
            d.Field.Text = text;
        }
        d.Press(k);
        await Wait(3, () => Dialog.Current != d);
        return $"Pressed “{d.Buttons[k]}”." + await Aftermath(m);
    }
}
