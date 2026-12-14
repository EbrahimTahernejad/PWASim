using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;

namespace PWASim;

/// Develop ▸ Dev Tools (F12): console with a script prompt, network log, storage.
/// Playwright's WebKit can't show its Web Inspector while PWASim drives the page, so this is fed by
/// Playwright page events instead (see Engine.WireDevTools). macOS uses Safari's Web Inspector.
public sealed class DevToolsWindow : Window
{
    const int MaxLines = 2000;
    static readonly FontFamily Mono = new("Cascadia Mono, Consolas, Menlo, monospace");
    readonly Engine _engine;
    readonly StackPanel _console = new() { Spacing = 1 };
    readonly ScrollViewer _consoleScroll;
    readonly StackPanel _network = new() { Spacing = 1 };
    readonly ScrollViewer _networkScroll;
    readonly SelectableTextBlock _storage = new() { FontFamily = Mono, FontSize = 12, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(8) };
    readonly TextBox _prompt = new()
    {
        FontFamily = Mono, FontSize = 12, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
        PlaceholderText = "Run JavaScript in the page (Enter runs, Shift+Enter adds a line, ↑/↓ history)",
        MaxHeight = 160,
    };
    readonly List<string> _history = new();
    int _historyAt;

    public DevToolsWindow(Engine engine)
    {
        _engine = engine;
        Title = "PWASim Dev Tools";
        Width = 760; Height = 520; MinWidth = 420; MinHeight = 260;
        RequestedThemeVariant = Avalonia.Styling.ThemeVariant.Dark;
        Background = new SolidColorBrush(Color.FromRgb(30, 30, 32));

        _consoleScroll = new ScrollViewer { Content = _console };
        _networkScroll = new ScrollViewer { Content = _network };

        Button Small(string text, Action a)
        {
            var b = new Button { Content = text, Padding = new Thickness(10, 3), Margin = new Thickness(0, 0, 6, 0) };
            b.Click += (_, _) => a();
            return b;
        }
        DockPanel Pane(Control bar, Control body, Control? bottom = null)
        {
            var p = new DockPanel();
            DockPanel.SetDock(bar, Dock.Top);
            p.Children.Add(bar);
            if (bottom != null) { DockPanel.SetDock(bottom, Dock.Bottom); p.Children.Add(bottom); }
            p.Children.Add(body);
            return p;
        }
        StackPanel Bar(params Control[] c)
        {
            var s = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(6) };
            foreach (var x in c) s.Children.Add(x);
            return s;
        }

        _prompt.AddHandler(KeyDownEvent, OnPromptKey, RoutingStrategies.Tunnel);
        var promptRow = new DockPanel { Margin = new Thickness(6) };
        var caret = new TextBlock { Text = "›", FontFamily = Mono, FontSize = 14, Margin = new Thickness(2, 4, 6, 0), Opacity = 0.7 };
        DockPanel.SetDock(caret, Dock.Left);
        promptRow.Children.Add(caret);
        promptRow.Children.Add(_prompt);

        var tabs = new TabControl();
        tabs.Items.Add(new TabItem { Header = "Console", Content = Pane(Bar(Small("Clear", () => _console.Children.Clear())), _consoleScroll, promptRow) });
        tabs.Items.Add(new TabItem { Header = "Network", Content = Pane(Bar(Small("Clear", () => _network.Children.Clear())), _networkScroll) });
        tabs.Items.Add(new TabItem
        {
            Header = "Storage",
            Content = Pane(Bar(Small("Refresh", () => _ = RefreshStorageAsync()),
                               Small("Clear Site Data and Reload", () => _ = ClearAsync())),
                           new ScrollViewer { Content = _storage }),
        });
        tabs.SelectionChanged += (_, _) => { if (tabs.SelectedIndex == 2) _ = RefreshStorageAsync(); };
        Content = tabs;

        _engine.ConsoleOutput += OnConsole;
        _engine.Network += OnNetwork;
        Closed += (_, _) => { _engine.ConsoleOutput -= OnConsole; _engine.Network -= OnNetwork; };
        Opened += (_, _) => _prompt.Focus();
    }

    // ------------------------------------------------------------------ console

    static IBrush LevelBrush(string level) => level switch
    {
        "error" or "assert" => new SolidColorBrush(Color.FromRgb(255, 120, 110)),
        "warning" => new SolidColorBrush(Color.FromRgb(240, 200, 90)),
        "debug" => new SolidColorBrush(Color.FromRgb(150, 150, 160)),
        "result" => new SolidColorBrush(Color.FromRgb(150, 200, 255)),
        "input" => new SolidColorBrush(Color.FromRgb(200, 200, 205)),
        _ => new SolidColorBrush(Color.FromRgb(230, 230, 235)),
    };

    void Append(StackPanel list, ScrollViewer scroll, string text, IBrush brush, string? tip = null)
    {
        var atEnd = scroll.Offset.Y >= scroll.Extent.Height - scroll.Viewport.Height - 4;
        var line = new SelectableTextBlock
        {
            Text = text, Foreground = brush, FontFamily = Mono, FontSize = 12,
            TextWrapping = TextWrapping.Wrap, Margin = new Thickness(8, 1),
        };
        if (tip != null) ToolTip.SetTip(line, tip);
        list.Children.Add(line);
        while (list.Children.Count > MaxLines) list.Children.RemoveAt(0);
        if (atEnd) Dispatcher.UIThread.Post(scroll.ScrollToEnd, DispatcherPriority.Background);
    }

    void OnConsole(ConsoleLine l) => Dispatcher.UIThread.Post(() =>
    {
        if (l.Level == "clear") { _console.Children.Clear(); return; }
        var prefix = l.Level switch { "error" => "✖ ", "warning" => "⚠ ", _ => "" };
        Append(_console, _consoleScroll, $"{l.Time:HH:mm:ss}  {prefix}{l.Text}", LevelBrush(l.Level), l.Source);
    });

    void OnPromptKey(object? sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && !e.KeyModifiers.HasFlag(KeyModifiers.Shift))
        {
            e.Handled = true;
            var src = _prompt.Text ?? "";
            if (string.IsNullOrWhiteSpace(src)) return;
            _prompt.Text = "";
            if (_history.Count == 0 || _history[^1] != src) _history.Add(src);
            _historyAt = _history.Count;
            _ = RunAsync(src);
        }
        else if ((e.Key == Key.Up || e.Key == Key.Down) && _history.Count > 0 && !(_prompt.Text ?? "").Contains('\n'))
        {
            e.Handled = true;
            _historyAt = Math.Clamp(_historyAt + (e.Key == Key.Up ? -1 : 1), 0, _history.Count);
            _prompt.Text = _historyAt < _history.Count ? _history[_historyAt] : "";
            _prompt.CaretIndex = _prompt.Text.Length;
        }
    }

    async Task RunAsync(string src)
    {
        Append(_console, _consoleScroll, "› " + src, LevelBrush("input"));
        var (ok, text) = await _engine.EvalAsync(src);
        Append(_console, _consoleScroll, (ok ? "← " : "✖ ") + text, LevelBrush(ok ? "result" : "error"));
    }

    // ------------------------------------------------------------------ network

    void OnNetwork(NetLine n) => Dispatcher.UIThread.Post(() =>
    {
        var status = n.Status == 0 ? "ERR" : n.Status.ToString();
        var brush = n.Status == 0 || n.Status >= 400 ? LevelBrush("error") : n.Status >= 300 ? LevelBrush("debug") : LevelBrush("log");
        var note = string.IsNullOrEmpty(n.Note) || n.Note == "OK" ? "" : "  " + n.Note;
        Append(_network, _networkScroll, $"{n.Time:HH:mm:ss}  {status,-3}  {n.Method,-6} {n.Ms,6:0} ms  {n.Type,-10} {n.Url}{note}", brush, n.Url);
    });

    // ------------------------------------------------------------------ storage

    async Task RefreshStorageAsync()
    {
        _storage.Text = "Reading…";
        _storage.Text = await _engine.StorageReportAsync();
    }

    async Task ClearAsync()
    {
        _storage.Text = "Clearing…";
        await _engine.ClearSiteDataAsync();
        await Task.Delay(800);
        await RefreshStorageAsync();
    }
}
