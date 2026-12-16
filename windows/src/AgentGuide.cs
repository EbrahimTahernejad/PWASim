using System.Text.Json;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input.Platform;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

namespace PWASim;

/// Develop ▸ Connect an AI Agent…: how to add PWASim to Claude Code, Codex and others. The text is in
/// shared/agent-guides.json, the same on macOS (macos/Sources/PWASim/AgentGuide.swift).
public sealed class AgentGuideWindow : Window
{
    sealed record Step(string Text, string? Code);
    sealed record Client(string Name, Step[] Steps);
    sealed record Guides(string Title, string Intro, Client[] Clients, string TryTitle, string[] Prompts, string[] Notes);

    static readonly FontFamily Mono = new("Cascadia Mono, Consolas, Menlo, monospace");
    static readonly IBrush Box = new SolidColorBrush(Color.FromRgb(44, 44, 47));
    readonly Guides _guides;
    readonly TabControl _tabs = new() { Padding = new Thickness(0) };
    readonly TextBlock _state = new() { FontSize = 13, VerticalAlignment = VerticalAlignment.Center };
    readonly Func<string> _status;
    readonly StackPanel _all = new() { Spacing = 16, Margin = new Thickness(24, 20), Width = 572 };

    public AgentGuideWindow(string? client, bool on, Action<bool> allow, Func<string> status, Action<string> picked)
    {
        _guides = JsonSerializer.Deserialize<Guides>(File.ReadAllText(Res.Path("agent-guides.json") ?? throw new FileNotFoundException("agent-guides.json")),
            new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        _status = status;
        Title = _guides.Title;
        Width = 640; Height = 760; MinWidth = 640; MaxWidth = 640; MinHeight = 360;
        RequestedThemeVariant = Avalonia.Styling.ThemeVariant.Dark;
        Background = new SolidColorBrush(Color.FromRgb(30, 30, 32));

        var toggle = new ToggleSwitch { IsChecked = on, OnContent = "", OffContent = "", MinWidth = 0 };
        Avalonia.Automation.AutomationProperties.SetName(toggle, "Allow AI agents");
        toggle.IsCheckedChanged += (_, _) => { allow(toggle.IsChecked == true); _state.Text = _status(); };
        _all.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, Children = { toggle, _state } });
        _all.Children.Add(Text(_guides.Intro, 13));

        foreach (var c in _guides.Clients)
        {
            var steps = new StackPanel { Spacing = 14, Margin = new Thickness(0, 14, 0, 8) };
            for (int i = 0; i < c.Steps.Length; i++)
            {
                var one = new StackPanel { Spacing = 6, Children = { Text($"{i + 1}. {c.Steps[i].Text}", 13) } };
                if (c.Steps[i].Code is { } code) one.Children.Add(CopyBox(Fill(code), true));
                steps.Children.Add(one);
            }
            _tabs.Items.Add(new TabItem { Header = c.Name, Content = steps, FontSize = 14, MinHeight = 32, Padding = new Thickness(10, 4) });
        }
        _tabs.SelectedIndex = Math.Max(0, Array.FindIndex(_guides.Clients, c => c.Name == client));
        _tabs.SelectionChanged += (_, _) => { if (_tabs.SelectedIndex >= 0) picked(_guides.Clients[_tabs.SelectedIndex].Name); };
        _all.Children.Add(_tabs);

        var prompts = new StackPanel { Spacing = 6, Children = { Text(_guides.TryTitle, 13, FontWeight.SemiBold) } };
        foreach (var p in _guides.Prompts) prompts.Children.Add(CopyBox(p, false));
        _all.Children.Add(prompts);
        var notes = new StackPanel { Spacing = 6, Opacity = 0.7 };
        foreach (var n in _guides.Notes) notes.Children.Add(Text(n, 12));
        _all.Children.Add(notes);
        Content = new ScrollViewer { Content = _all };

        _state.Text = _status();
        var timer = new DispatcherTimer(TimeSpan.FromSeconds(1), DispatcherPriority.Background, (_, _) => _state.Text = _status());
        timer.Start();
        Closed += (_, _) => timer.Stop();
    }

    static TextBlock Text(string s, double size, FontWeight weight = FontWeight.Normal) => new() { Text = s, FontSize = size, FontWeight = weight, TextWrapping = TextWrapping.Wrap };

    /// A line of code or a prompt with a Copy button.
    static Control CopyBox(string text, bool code)
    {
        var copy = new Button { Content = "Copy", FontSize = 12, Padding = new Thickness(10, 3), MinWidth = 64, HorizontalContentAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(8, 0, 0, 0) };
        Avalonia.Automation.AutomationProperties.SetName(copy, "Copy: " + (text.Length > 60 ? text[..60] : text));
        copy.Click += async (_, _) =>
        {
            if (TopLevel.GetTopLevel(copy)?.Clipboard is not { } c) return;
            await c.SetTextAsync(text);
            copy.Content = "Copied";
            DispatcherTimer.RunOnce(() => copy.Content = "Copy", TimeSpan.FromSeconds(1.5));
        };
        var label = new SelectableTextBlock { Text = text, FontSize = code ? 12 : 13, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
        if (code) label.FontFamily = Mono;
        var row = new DockPanel();
        DockPanel.SetDock(copy, Dock.Right);
        row.Children.Add(copy);
        row.Children.Add(label);
        return new Border { Background = Box, CornerRadius = new CornerRadius(7), Padding = new Thickness(10, 7, 8, 7), Child = row };
    }

    /// Fills in this copy's own path.
    static string Fill(string s)
    {
        var exe = Environment.ProcessPath ?? "PWASim.exe";
        string Json(string first = "", string last = "") =>
            "{\n  \"mcpServers\": {\n    \"pwasim\": {\n" + first + "      \"command\": " + JsonSerializer.Serialize(exe) + ",\n      \"args\": [\"mcp\"]" + last + "\n    }\n  }\n}";
        if (s.StartsWith("{home}")) return s.Replace("{home}", "%USERPROFILE%").Replace('/', '\\');
        return s.Replace("{exeQuoted}", $"\"{exe}\"").Replace("{exe}", exe)
            .Replace("{claudeDesktopConfig}", @"%APPDATA%\Claude\claude_desktop_config.json")
            .Replace("{json}", Json())
            .Replace("{jsonCopilot}", Json("      \"type\": \"stdio\",\n", ",\n      \"tools\": [\"*\"]"));
    }

    /// For `-agentGuideShot <folder>`: each page of the guide as a picture.
    public async Task SavePicturesAsync(string dir)
    {
        Directory.CreateDirectory(dir);
        _all.Background = Background;
        for (int i = 0; i < _guides.Clients.Length; i++)
        {
            _tabs.SelectedIndex = i;
            await Task.Delay(400);
            var size = _all.Bounds.Size;
            using var rtb = new RenderTargetBitmap(new PixelSize((int)Math.Ceiling(size.Width + 48), (int)Math.Ceiling(size.Height + 40)), new Vector(96, 96));
            rtb.Render(_all);
            rtb.Save(Path.Combine(dir, $"guide-{_guides.Clients[i].Name}.png"));
        }
    }
}
