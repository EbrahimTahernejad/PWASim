using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;

namespace PWASim;

public enum ZoomMode { Fit, Point, Pixel }

/// The PWASim window. Port of macos/Sources/PWASim/SimController.swift (+Services).
public sealed partial class MainWindow : Window
{
    readonly Catalog _catalog;
    readonly Settings _settings;
    readonly Args _args;
    readonly Engine _engine;
    readonly PushService _push;
    readonly DeviceView _view = new();
    readonly TextBox _url = new() { PlaceholderText = "Web app URL", MinWidth = 260 };
    readonly TextBlock _status = new() { Opacity = 0.6, FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
    readonly ComboBox _devicePicker = new() { MinWidth = 190 };
    Device _device;
    bool _folded;
    int _rotation;
    ZoomMode _zoom;
    int _badge;
    bool _started;
    Task _applied = Task.CompletedTask;    // the last posture or state change on its way to the page

    public MainWindow(Args args)
    {
        _args = args;
        _catalog = Catalog.Load();
        _settings = Settings.Load();
        var dir = Settings.Dir;
        _engine = new Engine(Path.Combine(dir, "profile"));
        _push = new PushService(Path.Combine(dir, "push-subscriptions.json"));

        var id = args.Get("device") ?? _settings.Device ?? _catalog.Devices[0].Id;
        _device = _catalog.Devices.FirstOrDefault(d => d.Id == id) ?? _catalog.Devices[0];
        _folded = args.Bool("folded") ?? _settings.Folded ?? true;
        _rotation = args.Int("rotation") ?? _settings.Rotation ?? 0;
        _zoom = Enum.TryParse<ZoomMode>(args.Get("zoomMode") ?? _settings.Zoom, true, out var z) ? z : ZoomMode.Fit;
        if (!_device.AllowedPhysical.Contains(_rotation)) _rotation = 0;

        Title = "PWASim";
        Width = _settings.WindowWidth ?? 560;
        Height = _settings.WindowHeight ?? 960;
        MinWidth = 360; MinHeight = 420;
        Background = new SolidColorBrush(Color.FromRgb(30, 30, 32));
        RequestedThemeVariant = Avalonia.Styling.ThemeVariant.Dark;

        Content = BuildUi();
        WireEngine();
        AddShortcuts();
        ApplyDevice(0, restartEngine: false);
        if (args.Bool("agentLaunch") == true) ShowActivated = false;   // started by an agent: leave the keyboard with the user
        Opened += async (_, _) => await StartAsync();
        Closing += (_, _) => { _agents?.Stop(); SaveSettings(); _devTools?.Close(); _guide?.Close(); };
        StartAgents();
    }

    DeviceLayout Layout => new(_device, _device.ScreenKey(_folded), _device.WebAngle(_rotation, _folded));
    string Ios => _device.IosVersion;
    bool IosAtLeast(string v)
    {
        int[] P(string s) => s.Split('.').Select(x => int.TryParse(x, out var n) ? n : 0).Concat(new[] { 0, 0 }).Take(2).ToArray();
        var a = P(Ios); var b = P(v);
        return a[0] > b[0] || (a[0] == b[0] && a[1] >= b[1]);
    }
    string? CurrentOrigin => Uri.TryCreate(_engine.Url, UriKind.Absolute, out var u) && u.Scheme.StartsWith("http") ? u.GetLeftPart(UriPartial.Authority) : null;
    string AppName => !string.IsNullOrEmpty(_engine.CurrentFacts.Title) ? _engine.CurrentFacts.Title
        : Uri.TryCreate(_engine.Url, UriKind.Absolute, out var u) && !string.IsNullOrEmpty(u.Host) ? u.Host : "Web App";

    // ------------------------------------------------------------------ UI

    Control BuildUi()
    {
        foreach (var d in _catalog.Devices) _devicePicker.Items.Add(new ComboBoxItem { Content = d.Name, Tag = d.Id });
        _devicePicker.SelectedIndex = _catalog.Devices.IndexOf(_device);
        _devicePicker.SelectionChanged += (_, _) =>
        {
            if (_devicePicker.SelectedItem is ComboBoxItem { Tag: string id } && id != _device.Id) SelectDevice(id);
        };
        _url.KeyDown += async (_, e) =>
        {
            if (e.Key != Key.Enter) return;
            e.Handled = true;
            await OpenAsync(_url.Text ?? "");
            _view.Focus();
        };

        Button Tool(string text, string tip, Action a)
        {
            var b = new Button { Content = text, Padding = new Thickness(10, 4), VerticalAlignment = VerticalAlignment.Center };
            ToolTip.SetTip(b, tip);
            b.Click += (_, _) => a();
            return b;
        }
        var toolbar = new DockPanel { Margin = new Thickness(8, 6), LastChildFill = true };
        var left = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        left.Children.Add(_devicePicker);
        left.Children.Add(Tool("⟲", "Rotate Left (Ctrl+Left)", () => Rotate(true)));
        left.Children.Add(Tool("⟳", "Rotate Right (Ctrl+Right)", () => Rotate(false)));
        left.Children.Add(Tool("Fold", "Fold / Unfold (Ctrl+Shift+F)", ToggleFold));
        left.Children.Add(Tool("↻", "Reload (Ctrl+R)", () => _ = _engine.ReloadAsync()));
        DockPanel.SetDock(left, Dock.Left);
        toolbar.Children.Add(left);
        _url.Margin = new Thickness(8, 0, 0, 0);
        toolbar.Children.Add(_url);

        var statusBar = new Border { Padding = new Thickness(10, 4), Child = _status };
        var root = new DockPanel();
        var menu = BuildMenu();
        DockPanel.SetDock(menu, Dock.Top);
        DockPanel.SetDock(toolbar, Dock.Top);
        DockPanel.SetDock(statusBar, Dock.Bottom);
        root.Children.Add(menu);
        root.Children.Add(toolbar);
        root.Children.Add(statusBar);
        root.Children.Add(_view);
        return root;
    }

    Menu BuildMenu()
    {
        MenuItem Item(string header, Action a, string? gesture = null)
        {
            var m = new MenuItem { Header = header };
            if (gesture != null) m.InputGesture = KeyGesture.Parse(gesture);
            m.Click += (_, _) => a();
            return m;
        }
        var file = new MenuItem { Header = "_File" };
        file.Items.Add(Item("Open Test Page", () => _ = OpenAsync(_push.TestPageUrl), "Ctrl+Shift+T"));
        file.Items.Add(Item("Save Screenshot", () => _ = SaveScreenshotAsync(null, null), "Ctrl+S"));
        file.Items.Add(new Separator());
        file.Items.Add(Item("Quit", Close, "Ctrl+Q"));

        var device = new MenuItem { Header = "_Device" };
        foreach (var d in _catalog.Devices) device.Items.Add(Item(d.Name, () => SelectDevice(d.Id)));
        device.Items.Add(new Separator());
        device.Items.Add(Item("Rotate Left", () => Rotate(true), "Ctrl+Left"));
        device.Items.Add(Item("Rotate Right", () => Rotate(false), "Ctrl+Right"));
        device.Items.Add(Item("Fold / Unfold", ToggleFold, "Ctrl+Shift+F"));
        device.Items.Add(new Separator());
        var loc = new MenuItem { Header = "Location" };
        loc.Items.Add(Item("None", () => SetLocation(null)));
        foreach (var p in SimLocation.Presets) loc.Items.Add(Item(p.Name, () => SetLocation(p)));
        device.Items.Add(loc);
        device.Items.Add(Item("Send Test Push…", () => _ = SendTestPushAsync(), "Ctrl+Shift+P"));
        device.Items.Add(Item("Clear Badge", () => SetBadge(0)));
        device.Items.Add(Item("Reset Permissions and Push Subscriptions", ResetPermissions));
        device.Items.Add(new Separator());
        device.Items.Add(Item("Clean Status Bar (9:41)", () => { _settings.CleanStatusBar = !_settings.CleanStatusBar; RefreshChrome(); }));
        device.Items.Add(Item("Show Safe Areas", () => { _settings.ShowSafeAreas = !_settings.ShowSafeAreas; RefreshChrome(); }, "Ctrl+Shift+A"));
        device.Items.Add(Item("Dark Appearance", () => _ = SetDarkAsync(!_settings.DarkMode)));
        device.Items.Add(Item("Touch Emulation", () => _ = SetTouchAsync(!(_settings.Touch ?? true))));

        var view = new MenuItem { Header = "_View" };
        view.Items.Add(Item("Fit Window", () => SetZoom(ZoomMode.Fit), "Ctrl+D4"));
        view.Items.Add(Item("Point Accurate", () => SetZoom(ZoomMode.Point), "Ctrl+D2"));
        view.Items.Add(Item("Pixel Accurate", () => SetZoom(ZoomMode.Pixel), "Ctrl+D3"));

        var dev = new MenuItem { Header = "De_velop" };
        dev.Items.Add(Item("Dev Tools", ShowDevTools, "F12"));
        dev.Items.Add(new Separator());
        dev.Items.Add(Item("Run Posture Self-Test", () => RunSelfTest(2.5, null)));
        dev.Items.Add(new Separator());
        var allow = Item("Allow AI Agents (MCP)", ToggleAgents);
        allow.ToggleType = MenuItemToggleType.CheckBox;
        dev.Items.Add(allow);
        dev.Items.Add(Item("Connect an AI Agent…", ShowGuide));
        dev.SubmenuOpened += (_, _) => allow.IsChecked = _settings.AllowAgents ?? true;

        var help = new MenuItem { Header = "_Help" };
        help.Items.Add(Item("Connect an AI Agent…", ShowGuide));
        help.Items.Add(Item("PWASim on GitHub", () => _ = Launcher.LaunchUriAsync(new Uri("https://github.com/EbrahimTahernejad/PWASim#readme"))));

        var m = new Menu();
        m.Items.Add(file); m.Items.Add(device); m.Items.Add(view); m.Items.Add(dev); m.Items.Add(help);
        return m;
    }

    void AddShortcuts()
    {
        void Bind(string g, Action a) => KeyBindings.Add(new KeyBinding { Gesture = KeyGesture.Parse(g), Command = new Relay(a) });
        Bind("Ctrl+Left", () => Rotate(true));
        Bind("Ctrl+Right", () => Rotate(false));
        Bind("Ctrl+Shift+F", ToggleFold);
        Bind("Ctrl+R", () => _ = _engine.ReloadAsync());
        Bind("Ctrl+L", () => { _url.Focus(); _url.SelectAll(); });
        Bind("Ctrl+S", () => _ = SaveScreenshotAsync(null, null));
        Bind("Ctrl+Shift+T", () => _ = OpenAsync(_push.TestPageUrl));
        Bind("Ctrl+Shift+P", () => _ = SendTestPushAsync());
        Bind("Ctrl+Shift+A", () => { _settings.ShowSafeAreas = !_settings.ShowSafeAreas; RefreshChrome(); });
        Bind("Ctrl+D2", () => SetZoom(ZoomMode.Point));
        Bind("Ctrl+D3", () => SetZoom(ZoomMode.Pixel));
        Bind("Ctrl+D4", () => SetZoom(ZoomMode.Fit));
        Bind("F12", ShowDevTools);
        Bind("Ctrl+Shift+I", ShowDevTools);
    }

    DevToolsWindow? _devTools;
    void ShowDevTools()
    {
        if (_devTools == null)
        {
            _devTools = new DevToolsWindow(_engine);
            _devTools.Closed += (_, _) => _devTools = null;
            _devTools.Show();
        }
        else _devTools.Activate();
    }

    // ------------------------------------------------------------------ engine

    void WireEngine()
    {
        _engine.Frame += _view.PushFrame;
        _engine.Facts += _ => Dispatcher.UIThread.Post(RefreshChrome);
        _engine.Navigated += (url, title) => Dispatcher.UIThread.Post(() =>
        {
            _view.Overscroll = default;
            if (!_url.IsFocused) _url.Text = url;
            if (url.StartsWith("http")) { _settings.Url = url; _settings.Remember(url); }
            UpdateTitle();
        });
        _engine.Message += m => Dispatcher.UIThread.Post(() => HandleMessage(m));
        _engine.Ask = async m =>
        {
            Task<JsonNode?>? answer = null;
            await Dispatcher.UIThread.InvokeAsync(() => { answer = HandleAskAsync(m); });
            return await answer!;
        };
        _engine.Log += s => Console.Error.WriteLine("PWASim: " + s);
        _push.Pushed += (sub, data) => Dispatcher.UIThread.Post(() => _ = HandlePushAsync(sub.Origin, data));
        _push.Log += s => Console.Error.WriteLine("PWASim: " + s);
        _view.PageMouse += (kind, x, y) =>
        {
            if (kind == "down") _engine.MouseDown(x, y);
            else if (kind == "up") _engine.MouseUp(x, y);
            else _engine.MouseMove(x, y);
        };
        _view.PageWheel += _engine.Wheel;
        _view.PageText += _engine.InsertText;
        _view.PageKey += _engine.Press;
        _engine.PageDialog = d => Dispatcher.UIThread.InvokeAsync(() => PageDialogAsync(d));
        _view.BannerClicked += b => { if (b.Navigate != null) _ = OpenAsync(b.Navigate); };
    }

    async Task StartAsync()
    {
        _push.Start();
        var url = _args.Get("url") ?? _settings.Url ?? _push.TestPageUrl;
        _url.Text = url;
        _status.Text = "Preparing WebKit (the first run downloads it)…";
        var code = await Task.Run(Engine.EnsureBrowser);
        if (code != 0) { _status.Text = _startError = $"Couldn't install Playwright's WebKit (exit {code})."; return; }
        try
        {
            var l = Layout;
            await _engine.SetDarkAsync(_settings.DarkMode);
            await _engine.StartAsync(_device, ContentSize(l), State(l), url);
            _started = true;
            UpdateTitle();
        }
        catch (Exception e)
        {
            _status.Text = _startError = "WebKit failed to start: " + e.Message.Split('\n')[0];
            Console.Error.WriteLine(e);
            return;
        }
        if (_args.Bool("selfTest") == true)
            RunSelfTest(_args.Double("selfTestPause") ?? 2.5, () => { if (_args.Bool("quitAfterSelfTest") == true) Close(); });
        else if (_args.Get("screenshotTo") is { } dir)
            DispatcherTimer.RunOnce(() => _ = SaveScreenshotAsync(dir, "shot.png"), TimeSpan.FromSeconds(3));
        else if (_args.Get("agentGuideShot") is { } shots)
            _ = GuidePicturesAsync(shots);
        else if (_args.Get("devToolsTest") is { } report)
            _ = DevToolsTestAsync(report);
    }

    /// `PWASim.exe -devToolsTest <report.txt>`: opens Dev Tools, checks console capture, script
    /// evaluation, the network log and storage on the loaded page, writes PASS/FAIL lines, quits.
    async Task DevToolsTestAsync(string reportPath)
    {
        var lines = new List<string>();
        var fails = 0;
        void Check(string name, bool ok, string detail)
        {
            lines.Add($"{(ok ? "PASS" : "FAIL")}  {name}  ({detail.Replace('\n', ' ')})");
            if (!ok) fails++;
        }
        var console = new List<ConsoleLine>();
        var net = new List<NetLine>();
        _engine.ConsoleOutput += l => { lock (console) console.Add(l); };
        _engine.Network += n => { lock (net) net.Add(n); };
        bool Logged(string level, string text) { lock (console) return console.Any(c => c.Level == level && c.Text.Contains(text)); }
        try
        {
            ShowDevTools();
            Check("dev tools window opens", _devTools != null, _devTools?.Title ?? "none");
            await _engine.ReloadAsync();
            await Task.Delay(3000);
            lock (net) Check("network log has the page", net.Any(n => n.Status == 200 && n.Url.StartsWith(_engine.Url.Split('#')[0])),
                $"{net.Count} requests: " + string.Join(", ", net.Take(4).Select(n => $"{n.Status} {n.Url}")));

            var (ok, text) = await _engine.EvalAsync("1 + 1");
            Check("eval: expression", ok && text == "2", text);
            (ok, text) = await _engine.EvalAsync("let a = 2; a * 21");
            Check("eval: statements", ok && text == "42", text);
            (ok, text) = await _engine.EvalAsync("new Promise((r) => setTimeout(() => r('later'), 50))");
            Check("eval: promise is awaited", ok && text == "later", text);
            (ok, text) = await _engine.EvalAsync("({ a: 1, b: [1, 2], c: 'x' })");
            Check("eval: object", ok && text == "{a: 1, b: [1, 2], c: \"x\"}", text);
            (ok, text) = await _engine.EvalAsync("notDefinedAnywhere.x");
            Check("eval: error", !ok && text.Contains("ReferenceError"), text);

            await _engine.EvalAsync("console.warn('pwasim-devtools-warn'); console.log('pwasim-devtools-log'); 1");
            await _engine.EvalAsync("setTimeout(() => { throw new Error('pwasim-devtools-uncaught'); }, 0); 1");
            await Task.Delay(800);
            Check("console: log", Logged("log", "pwasim-devtools-log"), "");
            Check("console: warning", Logged("warning", "pwasim-devtools-warn"), "");
            Check("console: uncaught error", Logged("error", "pwasim-devtools-uncaught"), "");

            await _engine.EvalAsync("localStorage.setItem('pwasim-devtools-key', 'v1'); 1");
            var report = await _engine.StorageReportAsync();
            Check("storage: local storage listed", report.Contains("pwasim-devtools-key = v1"), report.Split('\n').FirstOrDefault() ?? "");
            await _engine.ClearSiteDataAsync();
            await Task.Delay(2500);
            report = await _engine.StorageReportAsync();
            Check("storage: clear site data", !report.Contains("pwasim-devtools-key"), "");
        }
        catch (Exception e) { Check("no exception", false, e.Message); }
        lines.Add(fails == 0 ? "all dev tools checks pass" : $"{fails} dev tools check(s) failed");
        try { File.WriteAllLines(reportPath, lines); } catch (Exception e) { Console.Error.WriteLine(e); }
        Close();
    }

    async Task OpenAsync(string text)
    {
        text = text.Trim();
        if (text.Length == 0) return;
        if (!text.Contains("://")) text = (text.StartsWith("localhost") || text.StartsWith("127.") ? "http://" : "https://") + text;
        _url.Text = text;
        await _engine.LoadAsync(text);
    }

    /// The page's viewport: the screen, minus an opaque status bar (the web view starts below it).
    Size ContentSize(DeviceLayout l) => DeviceRenderer.ContentRect(l, _view.Chrome).Size;

    PageState State(DeviceLayout l)
    {
        var i = l.Insets;
        if (_view.Chrome.Bar != Bar.Translucent && l.StatusBar is { } sb)
        {
            i = sb.Edge switch { "top" => i with { Top = 0 }, "right" => i with { Right = 0 }, "left" => i with { Left = 0 }, _ => i };
        }
        return new PageState
        {
            Insets = i, Type = l.OrientationType, Angle = l.ReportedAngle, WindowOrientation = l.Angle == 270 ? -90 : l.Angle,
            Screen = _device.ScreenReport, Platform = _device.Platform, MaxTouchPoints = _device.MaxTouchPoints, Touch = _settings.Touch ?? true,
            Ios = Ios, Location = _settings.Location?.Json(), Permissions = new(_settings.Permissions), Svi = l.SmallViewportInset,
        };
    }

    ChromeStyle StyleFor(DeviceLayout l)
    {
        var f = _engine.CurrentFacts;
        var bar = f.StatusBarStyle?.ToLowerInvariant() switch
        {
            "black-translucent" => Bar.Translucent,
            "black" => Bar.OpaqueDark,
            null when !_started => Bar.Translucent,
            _ => Bar.OpaqueLight,
        };
        var bg = DeviceRenderer.ParseCss(f.Background, Colors.White);
        return new ChromeStyle
        {
            Bar = bar,
            LightContent = bar != Bar.OpaqueLight,
            BarBackground = bar == Bar.OpaqueDark ? Colors.Black : bar == Bar.OpaqueLight ? Colors.White : Colors.Transparent,
            HomeLight = DeviceRenderer.Luminance(bg) < 0.5,
            ShowSafeAreas = _settings.ShowSafeAreas,
            CleanStatusBar = _settings.CleanStatusBar,
            AppName = AppName,
            PageBackground = bg,
        };
    }

    void ApplyDevice(double turnFrom, bool restartEngine = false)
    {
        var l = Layout;
        _view.SetLayout(l, StyleFor(l), turnFrom);
        ApplyZoom(l);
        UpdateTitle();
        if (!_started) return;
        if (restartEngine) _applied = RestartEngineAsync();
        else _applied = _engine.UpdateAsync(ContentSize(l), State(l));
    }

    async Task RestartEngineAsync()
    {
        var l = Layout;
        var url = _engine.Url;
        await _engine.StartAsync(_device, ContentSize(l), State(l), string.IsNullOrEmpty(url) || url == "about:blank" ? _push.TestPageUrl : url);
    }

    void RefreshChrome()
    {
        var l = Layout;
        var before = _view.Chrome;
        var st = StyleFor(l);
        _view.SetStyle(st);
        if (_started && (before.Bar == Bar.Translucent) != (st.Bar == Bar.Translucent))
            _applied = _engine.UpdateAsync(ContentSize(l), State(l));
        UpdateTitle();
    }

    void UpdateTitle()
    {
        var l = Layout;
        var badge = _badge > 0 ? $"({_badge}) " : "";
        Title = $"{badge}{_device.Name} — PWASim{(ActiveAgent is { } who ? $" — Agent: {who}" : "")}";
        var orient = l.OrientationType.StartsWith("portrait") ? "Portrait" : "Landscape";
        var screen = _device.IsFoldable ? $"{l.Screen.Label} · " : "";
        var engine = string.IsNullOrEmpty(_engine.EngineVersion) ? "" : $" · WebKit {_engine.EngineVersion}";
        _status.Text = $"{screen}{orient} · {l.ScreenSize.Width:0}×{l.ScreenSize.Height:0} pt @{_device.Scale:0}x · iOS {Ios}{engine}";
    }

    // ------------------------------------------------------------------ posture

    void SelectDevice(string id)
    {
        var d = _catalog.Devices.FirstOrDefault(x => x.Id == id);
        if (d == null || d.Id == _device.Id) return;
        _device = d;
        _folded = true;
        _rotation = 0;
        _devicePicker.SelectedIndex = _catalog.Devices.IndexOf(d);
        ApplyDevice(0, restartEngine: true);    // scale and UA are fixed per browser context
        SaveSettings();
    }

    public void Rotate(bool left)
    {
        var step = left ? 90 : 270;
        int r = _rotation, steps = 0;
        for (int k = 0; k < 4; k++)
        {
            r = (r + step) % 360; steps++;
            var a = _device.WebAngle(r, _folded);
            if (_device.AllowedPhysical.Contains(r) && _device.Screens[_device.ScreenKey(_folded)].Orientations.ContainsKey(a.ToString())) break;
        }
        if (r == _rotation) return;
        _rotation = r;
        // Skipping a position the device can't take (upside-down) turns through it: a half turn.
        ApplyDevice(left ? 90 * steps : -90 * steps);
    }

    public void ToggleFold()
    {
        if (!_device.IsFoldable) return;
        _folded = !_folded;
        // Keep the device physically where it is; if the new screen can't show that
        // orientation, fall back to its first supported one.
        var screen = _device.Screens[_device.ScreenKey(_folded)];
        var want = _device.WebAngle(_rotation, _folded);
        if (!screen.Orientations.ContainsKey(want.ToString()) || !_device.AllowedPhysical.Contains(_rotation))
            _rotation = screen.SupportedAngles.Select(a => _device.Physical(a, _folded)).FirstOrDefault(p => _device.AllowedPhysical.Contains(p));
        ApplyDevice(0);
    }

    void SetZoom(ZoomMode z) { _zoom = z; ApplyZoom(Layout); }

    void ApplyZoom(DeviceLayout l)
    {
        double? zoom = _zoom switch
        {
            ZoomMode.Point => 1,
            ZoomMode.Pixel => _device.Scale / (RenderScaling > 0 ? RenderScaling : 1),
            _ => null,
        };
        _view.Zoom = zoom;
        if (zoom is { } z)
        {
            // Size the window around the device.
            var chromeH = Math.Max(0, Bounds.Height - _view.Bounds.Height);
            var chromeW = Math.Max(0, Bounds.Width - _view.Bounds.Width);
            Width = Math.Max(MinWidth, l.BodySize.Width * z + 2 * DeviceView.Pad + chromeW);
            Height = Math.Max(MinHeight, l.BodySize.Height * z + 2 * DeviceView.Pad + chromeH);
        }
        _view.InvalidateVisual();
    }

    // ------------------------------------------------------------------ web APIs

    void HandleMessage(JsonElement m)
    {
        string? S(string n) => m.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        switch (S("type"))
        {
            case "notify":
                if (IosAtLeast("16.4")) ShowBanner(S("title") ?? "", S("body") ?? "", S("navigate"));
                break;
            case "badge":
                if (IosAtLeast("16.4")) SetBadge(m.TryGetProperty("count", out var c) && c.TryGetInt32(out var n) ? n : 0);
                break;
            case "overscroll":
            {
                double D(string k) => m.TryGetProperty(k, out var e) && e.ValueKind == JsonValueKind.Number ? e.GetDouble() : 0;
                _view.Overscroll = new Vector(D("x"), D("y"));
                break;
            }
        }
    }

    async Task<JsonNode?> HandleAskAsync(JsonElement m)
    {
        string? S(string n) => m.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var origin = S("origin") ?? CurrentOrigin ?? "";
        var scope = S("scope") ?? origin + "/";
        switch (S("type"))
        {
            case "permission":
            {
                var kind = S("kind") ?? "";
                var (answer, persist) = await PromptAsync(kind, origin);
                if (persist) _settings.Permissions[$"{origin}|{kind}"] = answer;
                SaveSettings();
                var l = Layout;
                _applied = _engine.UpdateAsync(ContentSize(l), State(l));
                return JsonValue.Create(answer);
            }
            case "subscribe":
                return _push.Json(_push.Subscribe(origin, scope, S("key") ?? ""));
            case "getSubscription":
                return _push.Find(origin, scope) is { } s ? _push.Json(s) : null;
            case "unsubscribe":
                _push.Unsubscribe(origin, scope);
                return JsonValue.Create(true);
            default:
                throw new InvalidOperationException("unknown request");
        }
    }

    /// iOS-style permission prompt. Returns the answer and whether to remember it.
    async Task<(string, bool)> PromptAsync(string kind, string origin)
    {
        if (kind == "geolocation")
        {
            var r = await Dialog.Ask(this, $"Allow “{AppName}” to use your location?",
                $"{origin} asks for your location. PWASim answers with Device › Location.",
                "Allow While Using App", "Allow Once", "Don’t Allow");
            return r switch { 0 => ("granted", true), 1 => ("granted", false), _ => ("denied", true) };
        }
        var n = await Dialog.Ask(this, $"“{AppName}” Would Like to Send You Notifications",
            "Notifications may include alerts, sounds and icon badges.", "Allow", "Don’t Allow");
        return (n == 0 ? "granted" : "denied", true);
    }

    async Task HandlePushAsync(string origin, byte[] data)
    {
        if (!IosAtLeast("16.4")) { Console.Error.WriteLine($"PWASim: push dropped, iOS {Ios} has no Web Push"); return; }
        if (_settings.Permissions.GetValueOrDefault($"{origin}|notifications") != "granted")
        {
            Console.Error.WriteLine($"PWASim: push dropped, notifications not allowed for {origin}");
            return;
        }
        if (IosAtLeast("18.4"))
        {
            try
            {
                var obj = JsonNode.Parse(data) as JsonObject;
                if (obj?["web_push"]?.GetValueKind() == JsonValueKind.Number && obj["web_push"]!.GetValue<int>() == 8030)
                {
                    // Declarative Web Push: the system shows it, no service worker involved.
                    var n = obj["notification"] as JsonObject;
                    ShowBanner(n?["title"]?.ToString() ?? "", n?["body"]?.ToString() ?? "", n?["navigate"]?.ToString());
                    var b = obj["app_badge"] ?? n?["app_badge"];
                    if (b != null && int.TryParse(b.ToString(), out var count)) SetBadge(count);
                    return;
                }
            }
            catch (JsonException) { }
        }
        if (CurrentOrigin != origin) { Console.Error.WriteLine($"PWASim: push for {origin} dropped: another origin is open"); return; }
        await _engine.DeliverPushAsync(Encoding.UTF8.GetString(data));
    }

    async Task SendTestPushAsync()
    {
        if (CurrentOrigin is not { } origin) return;
        var text = $$"""
            {
              "web_push": 8030,
              "notification": {
                "title": "{{AppName}}",
                "body": "Hello from PWASim",
                "navigate": "{{_engine.Url}}"
              },
              "app_badge": "1"
            }
            """;
        var info = IosAtLeast("18.4")
            ? "Declarative (iOS 18.4+) payloads are shown by PWASim. Anything else goes to the page as a `pwasim-push` event and to its service worker as a `{type: 'pwasim-push'}` message."
            : $"iOS {Ios} only has classic Web Push: the payload goes to the page as a `pwasim-push` event and to its service worker as a `{{type: 'pwasim-push'}}` message.";
        var payload = await Dialog.Edit(this, $"Send a push to {origin}", info, text, "Send");
        if (payload != null) await HandlePushAsync(origin, Encoding.UTF8.GetBytes(payload));
    }

    void ShowBanner(string title, string body, string? navigate)
    {
        _view.Banner = new Banner { Title = title, Body = body, AppName = AppName, Navigate = navigate, Until = DateTime.Now.AddSeconds(5) };
        _view.InvalidateVisual();
        DispatcherTimer.RunOnce(_view.InvalidateVisual, TimeSpan.FromSeconds(5.1));
    }

    void SetBadge(int n) { _badge = Math.Max(0, n); UpdateTitle(); }

    void SetLocation(SimLocation? loc)
    {
        _settings.Location = loc;
        SaveSettings();
        var l = Layout;
        if (_started) _applied = _engine.UpdateAsync(ContentSize(l), State(l));
    }

    void ResetPermissions()
    {
        _settings.Permissions.Clear();
        _push.RemoveAll();
        SaveSettings();
        var l = Layout;
        if (_started) _applied = _engine.UpdateAsync(ContentSize(l), State(l));
    }

    // ------------------------------------------------------------------ screenshots + self-test

    async Task SaveScreenshotAsync(string? folder, string? name)
    {
        var l = Layout;
        using var rtb = DeviceView.RenderScreen(l, _view.Chrome, _view.CurrentFrame);
        folder ??= Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        Directory.CreateDirectory(folder);
        name ??= $"PWASim {_device.Name} {DateTime.Now:yyyy-MM-dd HH.mm.ss}.png";
        rtb.Save(Path.Combine(folder, name));
        await Task.CompletedTask;
    }

    /// Steps through fold and rotate for every allowed physical position, like the macOS self-test.
    /// `-selfTestShots <folder>` saves `<device>[-<screen>]-<orientation type>-<angle>.png` after each step.
    void RunSelfTest(double pause, Action? done)
    {
        var steps = new List<Action>();
        var screens = _device.IsFoldable ? new[] { true, false } : new[] { true };
        for (int i = 0; i < screens.Length; i++)
        {
            if (i > 0 || _folded != screens[i]) steps.Add(ToggleFold);
            foreach (var _ in _device.AllowedPhysical) steps.Add(() => Rotate(true));
        }
        var shots = _args.Get("selfTestShots");
        void Shoot()
        {
            if (shots == null) return;
            var l = Layout;
            var screen = _device.IsFoldable ? "-" + l.Screen.Label.ToLowerInvariant().Replace(' ', '-') : "";
            _ = SaveScreenshotAsync(shots, $"{_device.Id}{screen}-{l.OrientationType}-{l.Angle}.png");
        }
        void Next(int k)
        {
            Shoot();
            if (k >= steps.Count) { DispatcherTimer.RunOnce(() => done?.Invoke(), TimeSpan.FromSeconds(0.5)); return; }
            steps[k]();
            DispatcherTimer.RunOnce(() => Next(k + 1), TimeSpan.FromSeconds(pause));
        }
        DispatcherTimer.RunOnce(() => Next(0), TimeSpan.FromSeconds(pause));
    }

    void SaveSettings()
    {
        _settings.Device = _device.Id;
        _settings.Folded = _folded;
        _settings.Rotation = _rotation;
        _settings.Zoom = _zoom.ToString();
        if (WindowState == WindowState.Normal) { _settings.WindowWidth = Width; _settings.WindowHeight = Height; }
        _settings.Save();
    }

    protected override async void OnClosed(EventArgs e)
    {
        base.OnClosed(e);
        try { await _engine.DisposeAsync(); } catch { }
    }
}

sealed class Relay : System.Windows.Input.ICommand
{
    readonly Action _a;
    public Relay(Action a) { _a = a; }
    public event EventHandler? CanExecuteChanged { add { } remove { } }
    public bool CanExecute(object? p) => true;
    public void Execute(object? p) => _a();
}
