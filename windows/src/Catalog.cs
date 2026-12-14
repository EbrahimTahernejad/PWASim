using System.Text.Json;
using Avalonia;

namespace PWASim;

// Port of macos/Sources/PWASim/DeviceCatalog.swift. The JSON is shared/devices.json.

public sealed class Catalog
{
    public int Schema { get; set; }
    public List<Device> Devices { get; set; } = new();

    public static Catalog Load()
    {
        var path = Res.Path("devices.json") ?? throw new FileNotFoundException("devices.json not found next to PWASim");
        var opts = new JsonSerializerOptions { PropertyNameCaseInsensitive = true };
        return JsonSerializer.Deserialize<Catalog>(File.ReadAllText(path), opts) ?? throw new InvalidDataException("devices.json is empty");
    }
}

public sealed class Device
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Model { get; set; } = "";
    public string Os { get; set; } = "";
    public double Scale { get; set; }
    public double Ppi { get; set; }
    public string UserAgent { get; set; } = "";
    public string Platform { get; set; } = "";
    public int MaxTouchPoints { get; set; }
    public double[] ScreenReport { get; set; } = Array.Empty<double>();
    public string FrameColor { get; set; } = "#333333";
    public FoldSpec? Fold { get; set; }
    public int[]? PhysicalAngles { get; set; }
    public Dictionary<string, ScreenSpec> Screens { get; set; } = new();

    /// Physical positions the device can be held in (Face ID iPhones and the Duo never go upside down).
    public int[] AllowedPhysical => PhysicalAngles ?? new[] { 0, 90, 180, 270 };
    public bool IsFoldable => Fold != null;
    public string DefaultScreenKey => Fold?.Folded ?? Screens.Keys.OrderBy(k => k, StringComparer.Ordinal).First();
    public string ScreenKey(bool folded) => Fold == null ? DefaultScreenKey : (folded ? Fold.Folded : Fold.Unfolded);

    /// Web-facing angle for a physical rotation (0/90/180/270, counter-clockwise turns).
    public int WebAngle(int physical, bool folded) => Fold == null || folded ? physical : (physical + Fold.UnfoldedAngleOffset) % 360;
    public int Physical(int webAngle, bool folded) => Fold == null || folded ? webAngle : ((webAngle - Fold.UnfoldedAngleOffset) % 360 + 360) % 360;

    /// iOS version this device runs, e.g. "27.0".
    public string IosVersion => Os.Replace("iOS ", "").Replace("iPadOS ", "").Trim();
}

public sealed class FoldSpec
{
    public string Folded { get; set; } = "";
    public string Unfolded { get; set; } = "";
    public int UnfoldedAngleOffset { get; set; }
}

public sealed class ScreenSpec
{
    public string Label { get; set; } = "";
    public double[] Size { get; set; } = Array.Empty<double>();
    public double[] Corners { get; set; } = Array.Empty<double>();   // UL, UR, LR, LL (portrait-primary)
    public double[] Bezel { get; set; } = Array.Empty<double>();     // top, right, bottom, left
    public string? Hinge { get; set; }
    public string? Crease { get; set; }
    public CutoutSpec? Cutout { get; set; }
    public HomeSpec? HomeIndicator { get; set; }
    public HomeButtonSpec? HomeButton { get; set; }
    public double[]? BodyCorners { get; set; }
    public double? SmallViewportInset { get; set; }
    public List<ButtonSpec>? Buttons { get; set; }
    public bool? CornerGrabber { get; set; }
    public Dictionary<string, OrientationSpec> Orientations { get; set; } = new();

    public int[] SupportedAngles => Orientations.Keys.Select(int.Parse).OrderBy(a => a).ToArray();
}

public sealed class CutoutSpec { public string Shape { get; set; } = ""; public double[] Rect { get; set; } = Array.Empty<double>(); public double? Radius { get; set; } public double? Flare { get; set; } }
public sealed class HomeSpec { public double Width { get; set; } public double Height { get; set; } public double Bottom { get; set; } }
public sealed class HomeButtonSpec { public double Diameter { get; set; } public double Center { get; set; } }
public sealed class ButtonSpec { public string Edge { get; set; } = ""; public double From { get; set; } public double Length { get; set; } }

public sealed class OrientationSpec
{
    public string Type { get; set; } = "";
    public int? Angle { get; set; }
    public double[] Insets { get; set; } = Array.Empty<double>();
    public StatusBarSpec? StatusBar { get; set; }
    public double? HomeWidth { get; set; }
    public double? SmallViewportInset { get; set; }
}

public sealed class StatusBarSpec
{
    public string Edge { get; set; } = "top";     // top | right | left
    public double Size { get; set; }
    public string Layout { get; set; } = "ears";  // ears | trailing | vertical | classic | ipad
    public double Center { get; set; }
    public double Start { get; set; }
}

public readonly record struct Insets(double Top, double Right, double Bottom, double Left)
{
    public static Insets From(double[] a) => new(a[0], a[1], a[2], a[3]);
}

public readonly record struct Corners(double UL, double UR, double LR, double LL)
{
    public Corners Shrunk(double d) => new(Math.Max(0, UL - d), Math.Max(0, UR - d), Math.Max(0, LR - d), Math.Max(0, LL - d));
}

public readonly record struct SideButton(string Edge, double From, double Length);

/// Resolved geometry for one device state, in presented (window-upright) device points.
public sealed class DeviceLayout
{
    public Device Device { get; }
    public string ScreenKey { get; }
    public ScreenSpec Screen { get; }
    public int Angle { get; }                 // web-facing angle (geometry and window.orientation)
    public int ReportedAngle { get; }         // screen.orientation.angle
    public string OrientationType { get; }
    public Size BodySize { get; }
    public Rect ScreenRect { get; }           // in body coordinates
    public Corners ScreenCorners { get; }
    public Corners BodyCorners { get; }
    public (string Shape, Rect Rect)? Cutout { get; }   // screen coordinates
    public Matrix PortraitToScreen { get; }
    public double SmallViewportInset { get; }
    public Insets Insets { get; }
    public StatusBarSpec? StatusBar { get; }
    public Rect? HomeRect { get; }            // screen coordinates
    public Rect? HomeButtonRect { get; }      // body coordinates
    public IReadOnlyList<SideButton> Buttons { get; }
    public string? HingeEdge { get; }
    public string? Crease { get; }            // "horizontal" | "vertical" in presented coordinates
    public Size ScreenSize => ScreenRect.Size;

    static readonly string[] Sides = { "top", "right", "bottom", "left" };

    public DeviceLayout(Device device, string screenKey, int requestedAngle)
    {
        Device = device;
        ScreenKey = screenKey;
        var screen = device.Screens[screenKey];
        Screen = screen;
        var angle = screen.Orientations.ContainsKey(requestedAngle.ToString()) ? requestedAngle : (screen.SupportedAngles.FirstOrDefault());
        Angle = angle;
        var o = screen.Orientations[angle.ToString()];
        OrientationType = o.Type;
        ReportedAngle = o.Angle ?? angle;
        Insets = Insets.From(o.Insets);
        StatusBar = o.StatusBar;
        SmallViewportInset = o.SmallViewportInset ?? screen.SmallViewportInset ?? 0;

        double W = screen.Size[0], H = screen.Size[1];
        int quarter = angle / 90;
        bool swap = quarter % 2 == 1;
        double sw = swap ? H : W, sh = swap ? W : H;

        Point P(double x, double y) => angle switch
        {
            90 => new Point(y, W - x),
            180 => new Point(W - x, H - y),
            270 => new Point(H - y, x),
            _ => new Point(x, y),
        };
        Rect Rot(Rect r)
        {
            var a = P(r.X, r.Y); var b = P(r.Right, r.Bottom);
            return new Rect(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Abs(a.X - b.X), Math.Abs(a.Y - b.Y));
        }
        double[] RotFour(double[] c) => Enumerable.Range(0, 4).Select(i => c[(i + quarter) % 4]).ToArray();
        string RotEdge(string e) { var i = Array.IndexOf(Sides, e); return i < 0 ? e : Sides[(i - quarter + 16) % 4]; }

        PortraitToScreen = angle switch
        {
            90 => new Matrix(0, -1, 1, 0, 0, W),
            180 => new Matrix(-1, 0, 0, -1, W, H),
            270 => new Matrix(0, 1, -1, 0, H, 0),
            _ => Matrix.Identity,
        };

        var bz = RotFour(screen.Bezel);
        BodySize = new Size(sw + bz[1] + bz[3], sh + bz[0] + bz[2]);
        ScreenRect = new Rect(bz[3], bz[0], sw, sh);
        var sc = RotFour(screen.Corners);
        ScreenCorners = new Corners(sc[0], sc[1], sc[2], sc[3]);
        if (screen.BodyCorners != null)
        {
            var r = RotFour(screen.BodyCorners);
            BodyCorners = new Corners(r[0], r[1], r[2], r[3]);
        }
        else
        {
            // Concentric outer corners: radius grows by the thicker adjacent bezel.
            BodyCorners = new Corners(sc[0] + Math.Max(bz[0], bz[3]), sc[1] + Math.Max(bz[0], bz[1]),
                                      sc[2] + Math.Max(bz[2], bz[1]), sc[3] + Math.Max(bz[2], bz[3]));
        }

        if (screen.HomeButton is { } hb)
        {
            double BW = W + screen.Bezel[1] + screen.Bezel[3], BH = H + screen.Bezel[0] + screen.Bezel[2];
            var c = new Point(screen.Bezel[3] + W / 2, BH - hb.Center);
            var p = angle switch
            {
                90 => new Point(c.Y, BW - c.X),
                180 => new Point(BW - c.X, BH - c.Y),
                270 => new Point(BH - c.Y, c.X),
                _ => c,
            };
            HomeButtonRect = new Rect(p.X - hb.Diameter / 2, p.Y - hb.Diameter / 2, hb.Diameter, hb.Diameter);
        }

        if (screen.Cutout is { } cut)
            Cutout = (cut.Shape, Rot(new Rect(cut.Rect[0], cut.Rect[1], cut.Rect[2], cut.Rect[3])));

        if (screen.HomeIndicator is { } hi)
        {
            var hw = o.HomeWidth ?? hi.Width;
            HomeRect = new Rect((sw - hw) / 2, sh - hi.Bottom - hi.Height, hw, hi.Height);
        }

        var buttons = new List<SideButton>();
        foreach (var b in screen.Buttons ?? new List<ButtonSpec>())
        {
            // `from` runs along the edge in portrait (left→right on top/bottom, top→bottom on sides).
            var e = RotEdge(b.Edge);
            var len = b.Edge is "top" or "bottom" ? W : H;
            int i = Array.IndexOf(Sides, b.Edge);
            bool dirCW = i == 0 || i == 1;
            int ni = (i - quarter + 4) % 4;
            bool newDirCW = ni == 0 || ni == 1;
            var from = dirCW != newDirCW ? len - b.From - b.Length : b.From;
            buttons.Add(new SideButton(e, from, b.Length));
        }
        Buttons = buttons;
        HingeEdge = screen.Hinge == null ? null : RotEdge(screen.Hinge);
        if (screen.Crease != null) Crease = (screen.Crease == "horizontal") == !swap ? "horizontal" : "vertical";
    }
}

/// Files shipped next to the executable (Resources/…), or the source tree when run with `dotnet run`.
public static class Res
{
    public static string? Path(string name, string? subdir = null)
    {
        var candidates = new List<string>
        {
            System.IO.Path.Combine(AppContext.BaseDirectory, "Resources", subdir ?? "", name),
            System.IO.Path.Combine(AppContext.BaseDirectory, "Resources", "testpage", name),
        };
        // Source tree: pwasim/windows/bin/<cfg>/<tfm>/ -> pwasim/
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        for (int i = 0; i < 6 && dir != null; i++, dir = dir.Parent)
        {
            foreach (var sub in new[] { "shared", "shared/runtime", "testpage" })
                candidates.Add(System.IO.Path.Combine(dir.FullName, sub, subdir ?? "", name));
        }
        return candidates.FirstOrDefault(File.Exists);
    }

    public static string Dir(string subdir)
    {
        var p = System.IO.Path.Combine(AppContext.BaseDirectory, "Resources", subdir);
        if (Directory.Exists(p)) return p;
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        for (int i = 0; i < 6 && dir != null; i++, dir = dir.Parent)
        {
            var c = System.IO.Path.Combine(dir.FullName, subdir);
            if (Directory.Exists(c) && File.Exists(System.IO.Path.Combine(c, "index.html"))) return c;
        }
        return p;
    }
}
