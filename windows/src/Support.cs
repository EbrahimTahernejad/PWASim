using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;

namespace PWASim;

/// Command-line options, the same names as the macOS app's (`-device iphone-se-2020 -url … -selfTest YES`).
public sealed class Args
{
    readonly Dictionary<string, string> _v = new(StringComparer.OrdinalIgnoreCase);

    public Args(string[] argv)
    {
        for (int i = 0; i < argv.Length; i++)
        {
            var a = argv[i];
            if (!a.StartsWith('-')) continue;
            var key = a.TrimStart('-');
            var eq = key.IndexOf('=');
            if (eq > 0) { _v[key[..eq]] = key[(eq + 1)..]; continue; }
            _v[key] = i + 1 < argv.Length && !argv[i + 1].StartsWith('-') ? argv[++i] : "YES";
        }
    }

    public string? Get(string k) => _v.TryGetValue(k, out var v) ? v : null;
    public bool? Bool(string k) => Get(k)?.ToUpperInvariant() switch { null => null, "YES" or "TRUE" or "1" => true, _ => false };
    public int? Int(string k) => int.TryParse(Get(k), NumberStyles.Integer, CultureInfo.InvariantCulture, out var n) ? n : null;
    public double? Double(string k) => double.TryParse(Get(k), NumberStyles.Float, CultureInfo.InvariantCulture, out var n) ? n : null;
}

/// Simulated location, offered to `navigator.geolocation` once the page is allowed to use it.
public sealed record SimLocation(string Name, double Lat, double Lon, double Accuracy = 5)
{
    public JsonObject Json() => new() { ["lat"] = Lat, ["lon"] = Lon, ["accuracy"] = Accuracy };

    // The same presets as the macOS app (macos/Sources/PWASim/Services.swift).
    public static readonly SimLocation[] Presets =
    {
        new("Azadi Tower, Tehran", 35.69970, 51.33800),
        new("Apple Park, Cupertino", 37.33490, -122.00902),
        new("Trafalgar Square, London", 51.50800, -0.12800),
        new("Shibuya Crossing, Tokyo", 35.65950, 139.70050),
        new("Burj Khalifa, Dubai", 25.19720, 55.27440),
    };
}

/// Preferences, in %APPDATA%\PWASim\settings.json (~/.config/PWASim elsewhere).
public sealed class Settings
{
    public string? Device { get; set; }
    public bool? Folded { get; set; }
    public int? Rotation { get; set; }
    public string? Zoom { get; set; }
    public string? Url { get; set; }
    public List<string> History { get; set; } = new();
    public bool ShowSafeAreas { get; set; }
    public bool CleanStatusBar { get; set; }
    public SimLocation? Location { get; set; }
    public bool DarkMode { get; set; }
    public bool? Touch { get; set; }
    public bool? AllowAgents { get; set; }      // null = yes
    public string? GuideClient { get; set; }
    public Dictionary<string, string> Permissions { get; set; } = new();   // "origin|kind" -> granted | denied
    public double? WindowWidth { get; set; }
    public double? WindowHeight { get; set; }

    public static string Dir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "PWASim");
    static string File => Path.Combine(Dir, "settings.json");

    public static Settings Load()
    {
        try { return JsonSerializer.Deserialize<Settings>(System.IO.File.ReadAllText(File)) ?? new(); }
        catch { return new(); }
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Dir);
            System.IO.File.WriteAllText(File, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch { }
    }

    public void Remember(string url)
    {
        History.Remove(url);
        History.Insert(0, url);
        if (History.Count > 20) History.RemoveRange(20, History.Count - 20);
    }
}

/// A dialog on screen, so an agent can read and answer it like the user can.
public sealed record OpenDialog(string Title, string Message, string[] Buttons, Action<int> Press, TextBox? Field)
{
    public string Summary => $"“{Title}” {(Message.Length > 0 ? Message + " " : "")}Buttons: {string.Join(" | ", Buttons)}.{(Field != null ? " It has a text field." : "")}";
}

/// Small modal dialogs, iOS alert wording.
public static class Dialog
{
    public static OpenDialog? Current { get; private set; }
    /// False while an agent is at work, so dialogs don't take the user's keyboard.
    public static bool Activate { get; set; } = true;

    static async Task Show(Window w, Window owner, OpenDialog d)
    {
        w.ShowActivated = Activate;
        Current = d;
        try { await w.ShowDialog(owner); }
        finally { if (Current == d) Current = null; }
    }

    /// Returns the index of the button pressed (the last one if the window is closed).
    public static Task<int> Ask(Window owner, string title, string message, params string[] buttons) => Ask(owner, title, message, null, buttons);

    public static async Task<int> Ask(Window owner, string title, string message, TextBox? field, string[] buttons)
    {
        var result = buttons.Length - 1;
        var w = Base(owner, title);
        var stack = new StackPanel { Spacing = 12, Margin = new Thickness(20) };
        stack.Children.Add(new TextBlock { Text = title, FontWeight = FontWeight.SemiBold, FontSize = 15, TextWrapping = TextWrapping.Wrap });
        stack.Children.Add(new TextBlock { Text = message, Opacity = 0.75, TextWrapping = TextWrapping.Wrap });
        if (field != null) stack.Children.Add(field);
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        for (int i = 0; i < buttons.Length; i++)
        {
            var k = i;
            var b = new Button { Content = buttons[i], IsDefault = i == 0, IsCancel = i == buttons.Length - 1 };
            b.Click += (_, _) => { result = k; w.Close(); };
            row.Children.Add(b);
        }
        stack.Children.Add(row);
        w.Content = stack;
        await Show(w, owner, new OpenDialog(title, message, buttons, k => { result = k; w.Close(); }, field));
        return result;
    }

    /// A text editor dialog; null when cancelled.
    public static async Task<string?> Edit(Window owner, string title, string message, string text, string ok)
    {
        string? result = null;
        var w = Base(owner, title);
        w.Width = 480;
        var box = new TextBox { Text = text, AcceptsReturn = true, Height = 180, FontFamily = new FontFamily("Cascadia Mono, Consolas, Menlo, monospace"), FontSize = 12 };
        var stack = new StackPanel { Spacing = 12, Margin = new Thickness(20) };
        stack.Children.Add(new TextBlock { Text = title, FontWeight = FontWeight.SemiBold, FontSize = 15 });
        stack.Children.Add(new TextBlock { Text = message, Opacity = 0.75, TextWrapping = TextWrapping.Wrap });
        stack.Children.Add(box);
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        var send = new Button { Content = ok, IsDefault = true };
        send.Click += (_, _) => { result = box.Text; w.Close(); };
        var cancel = new Button { Content = "Cancel", IsCancel = true };
        cancel.Click += (_, _) => w.Close();
        row.Children.Add(cancel); row.Children.Add(send);
        stack.Children.Add(row);
        w.Content = stack;
        await Show(w, owner, new OpenDialog(title, message, new[] { ok, "Cancel" }, k => { if (k == 0) result = box.Text; w.Close(); }, box));
        return result;
    }

    static Window Base(Window owner, string title) => new()
    {
        Title = title, Width = 380, SizeToContent = SizeToContent.Height, CanResize = false,
        WindowStartupLocation = WindowStartupLocation.CenterOwner, ShowInTaskbar = false,
    };
}
