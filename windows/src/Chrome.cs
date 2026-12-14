using System.Globalization;
using Avalonia;
using Avalonia.Media;

namespace PWASim;

// Port of macos/Sources/PWASim/DeviceView.swift (body, overlay, status bar art) and Paths.swift.
// Everything is drawn in device points, y down, in body coordinates.

public enum Bar { Translucent, OpaqueLight, OpaqueDark }

public sealed record ChromeStyle
{
    public Bar Bar { get; init; } = Bar.Translucent;
    public Color BarBackground { get; init; } = Colors.Transparent;
    public bool LightContent { get; init; } = true;     // white status bar text
    public bool HomeLight { get; init; } = true;        // white home indicator
    public bool ShowSafeAreas { get; init; }
    public bool CleanStatusBar { get; init; }           // 9:41, full bars, full battery
    public string AppName { get; init; } = "";          // shown in the iPad status bar
    public Color PageBackground { get; init; } = Colors.White;  // shows where the page is pulled past its edge
}

public static class ContinuousCorner
{
    const double Reach = 1.28194;
    // (along incoming edge, along outgoing edge) per unit radius, from the corner point.
    static readonly (double, double)[][] Segments =
    {
        new[] { (0.83635, 0.0), (0.67470, 0.04641), (0.51174, 0.13356) },
        new[] { (0.34878, 0.22072), (0.22089, 0.34861), (0.13373, 0.51158) },
        new[] { (0.04641, 0.67470), (0.0, 0.83635), (0.0, 1.28194) },
    };

    /// Apple-style continuous ("squircle") corners, clockwise from the top-left.
    public static StreamGeometry Path(Rect r, Corners c)
    {
        var g = new StreamGeometry();
        using var ctx = g.Open();
        var limit = Math.Min(r.Width, r.Height) / 2 / Reach;
        double Clamp(double v) => Math.Max(0, Math.Min(v, limit));
        double ul = Clamp(c.UL), ur = Clamp(c.UR), lr = Clamp(c.LR), ll = Clamp(c.LL);

        void Corner(Point C, Vector e1, Vector e2, double rad)
        {
            Point Pt(double a, double b) => new(C.X + rad * (a * e1.X + b * e2.X), C.Y + rad * (a * e1.Y + b * e2.Y));
            ctx.LineTo(Pt(Reach, 0));
            if (rad <= 0) return;
            foreach (var s in Segments) ctx.CubicBezierTo(Pt(s[0].Item1, s[0].Item2), Pt(s[1].Item1, s[1].Item2), Pt(s[2].Item1, s[2].Item2));
        }
        ctx.BeginFigure(new Point(r.X + Reach * ul, r.Y), true);
        Corner(new Point(r.Right, r.Y), new Vector(-1, 0), new Vector(0, 1), ur);
        Corner(new Point(r.Right, r.Bottom), new Vector(0, -1), new Vector(-1, 0), lr);
        Corner(new Point(r.X, r.Bottom), new Vector(1, 0), new Vector(0, -1), ll);
        Corner(new Point(r.X, r.Y), new Vector(0, 1), new Vector(1, 0), ul);
        ctx.EndFigure(true);
        return g;
    }
}

public static class DeviceRenderer
{
    static readonly FontFamily UiFont = new("Segoe UI Variable Text, Segoe UI, SF Pro Text, Helvetica Neue, Arial");

    public static Color ParseCss(string? css, Color fallback)
    {
        if (string.IsNullOrWhiteSpace(css)) return fallback;
        var s = css.Trim().ToLowerInvariant();
        if (s.StartsWith('#'))
        {
            s = s[1..];
            if (s.Length == 3) s = string.Concat(s.Select(ch => $"{ch}{ch}"));
            if ((s.Length == 6 || s.Length == 8) && uint.TryParse(s, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var v))
            {
                return s.Length == 6 ? Color.FromRgb((byte)(v >> 16), (byte)(v >> 8), (byte)v)
                                     : Color.FromArgb((byte)v, (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8));
            }
            return fallback;
        }
        if (s.StartsWith("rgb"))
        {
            var nums = System.Text.RegularExpressions.Regex.Matches(s, @"[0-9.]+").Select(m => double.Parse(m.Value, CultureInfo.InvariantCulture)).ToArray();
            if (nums.Length < 3) return fallback;
            var a = nums.Length > 3 ? nums[3] : 1;
            return Color.FromArgb((byte)Math.Round(a * 255), (byte)nums[0], (byte)nums[1], (byte)nums[2]);
        }
        return s switch { "white" => Colors.White, "black" => Colors.Black, _ => fallback };
    }

    public static double Luminance(Color c) => (0.2126 * c.R + 0.7152 * c.G + 0.0722 * c.B) / 255.0;

    static Color Blend(Color a, Color b, double t) =>
        Color.FromArgb(255, (byte)(a.R + (b.R - a.R) * t), (byte)(a.G + (b.G - a.G) * t), (byte)(a.B + (b.B - a.B) * t));

    static Color WithAlpha(Color c, double a) => Color.FromArgb((byte)Math.Round(a * 255), c.R, c.G, c.B);

    /// Draws the whole device: body, screen content (`frame`, already at the screen's size), and overlay.
    /// `overscroll`: how far the page is pulled past its edge (rubber band), in points; the whole page
    /// moves, fixed elements included, as on iOS, and the gap shows the page background.
    public static void Draw(DrawingContext dc, DeviceLayout l, ChromeStyle st, IImage? frame, DateTime now, Banner? banner = null, Vector overscroll = default)
    {
        var body = new Rect(l.BodySize);
        var frameColor = ParseCss(l.Device.FrameColor, Colors.DimGray);

        // Side buttons sit just outside the body.
        foreach (var b in l.Buttons)
        {
            const double t = 3.0, inset = 1.0;
            var r = b.Edge switch
            {
                "top" => new Rect(l.ScreenRect.X + b.From, -t + inset, b.Length, t),
                "bottom" => new Rect(l.ScreenRect.X + b.From, body.Bottom - inset, b.Length, t),
                "left" => new Rect(-t + inset, l.ScreenRect.Y + b.From, t, b.Length),
                _ => new Rect(body.Right - inset, l.ScreenRect.Y + b.From, t, b.Length),
            };
            dc.DrawRectangle(new SolidColorBrush(Blend(frameColor, Colors.Black, 0.15)), new Pen(new SolidColorBrush(WithAlpha(Colors.White, 0.12)), 0.5), r, 1.2, 1.2);
        }

        var outline = ContinuousCorner.Path(body, l.BodyCorners);
        // Soft shadow under the device, like a phone lying on the desk.
        var avg = (l.BodyCorners.UL + l.BodyCorners.UR + l.BodyCorners.LR + l.BodyCorners.LL) / 4;
        dc.DrawRectangle(Brushes.Transparent, null, new RoundedRect(body, avg),
            new BoxShadows(new BoxShadow { OffsetX = 0, OffsetY = 8, Blur = 36, Spread = -6, Color = WithAlpha(Colors.Black, 0.45) }));

        // Metal band: a vertical gradient.
        var band = new LinearGradientBrush
        {
            StartPoint = new RelativePoint(0, 0, RelativeUnit.Relative),
            EndPoint = new RelativePoint(0, 1, RelativeUnit.Relative),
            GradientStops =
            {
                new GradientStop(Blend(frameColor, Colors.White, 0.25), 0),
                new GradientStop(frameColor, 0.45),
                new GradientStop(Blend(frameColor, Colors.Black, 0.3), 1),
            },
        };
        dc.DrawGeometry(band, null, outline);
        // Highlight line along the outer edge.
        dc.DrawGeometry(null, new Pen(new SolidColorBrush(WithAlpha(Colors.White, 0.22)), 1.0), ContinuousCorner.Path(body.Deflate(0.75), l.BodyCorners.Shrunk(0.75)));

        // Hinge on a folded book-style phone.
        if (l.HingeEdge is { } h)
        {
            const double w = 5.0;
            var bc = l.BodyCorners;
            var r = h switch
            {
                "left" => new Rect(0, bc.UL * 0.6, w, body.Height - (bc.UL + bc.LL) * 0.6),
                "right" => new Rect(body.Right - w, bc.UR * 0.6, w, body.Height - (bc.UR + bc.LR) * 0.6),
                "top" => new Rect(bc.UL * 0.6, 0, body.Width - (bc.UL + bc.UR) * 0.6, w),
                _ => new Rect(bc.LL * 0.6, body.Bottom - w, body.Width - (bc.LL + bc.LR) * 0.6, w),
            };
            bool vertical = h is "left" or "right";
            var g = new LinearGradientBrush
            {
                StartPoint = vertical ? new RelativePoint(0, 0.5, RelativeUnit.Relative) : new RelativePoint(0.5, 0, RelativeUnit.Relative),
                EndPoint = vertical ? new RelativePoint(1, 0.5, RelativeUnit.Relative) : new RelativePoint(0.5, 1, RelativeUnit.Relative),
                GradientStops =
                {
                    new GradientStop(WithAlpha(Colors.Black, 0.35), 0),
                    new GradientStop(WithAlpha(Colors.White, 0.18), 0.5),
                    new GradientStop(WithAlpha(Colors.Black, 0.35), 1),
                },
            };
            dc.DrawRectangle(g, null, r, 2, 2);
        }

        // Black glass between the band and the pixels.
        dc.DrawGeometry(Brushes.Black, null, ContinuousCorner.Path(body.Deflate(2.5), l.BodyCorners.Shrunk(2.5)));

        var s = l.ScreenRect;
        var screenLocal = new Rect(s.Size);
        using (dc.PushTransform(Matrix.CreateTranslation(s.X, s.Y)))
        using (dc.PushGeometryClip(ContinuousCorner.Path(screenLocal, l.ScreenCorners)))
        {
            dc.FillRectangle(Brushes.Black, screenLocal);
            if (frame != null)
            {
                var cr = ContentRect(l, st);
                if (overscroll == default) dc.DrawImage(frame, new Rect(frame.Size), cr);
                else
                {
                    using (dc.PushClip(cr))
                    {
                        dc.FillRectangle(new SolidColorBrush(st.PageBackground), cr);
                        dc.DrawImage(frame, new Rect(frame.Size), cr.Translate(overscroll));
                    }
                }
            }
            DrawOverlay(dc, l, st, now, banner);
        }

        // Home button (Touch ID): a dark disc in a metal ring, on the glass.
        if (l.HomeButtonRect is { } hb)
        {
            var c = hb.Center;
            dc.DrawEllipse(new SolidColorBrush(Color.FromRgb(13, 13, 15)), new Pen(new SolidColorBrush(Blend(frameColor, Colors.White, 0.2)), 2.2), c, hb.Width / 2, hb.Height / 2);
            var disc = new RadialGradientBrush
            {
                GradientStops = { new GradientStop(Color.FromRgb(33, 33, 33), 0), new GradientStop(Color.FromRgb(10, 10, 10), 1) },
            };
            dc.DrawEllipse(disc, null, c, hb.Width / 2 - 2.5, hb.Height / 2 - 2.5);
        }
    }

    /// Status bar, cut-out, home indicator, grabber, crease, banner: in screen coordinates.
    static void DrawOverlay(DrawingContext dc, DeviceLayout l, ChromeStyle st, DateTime now, Banner? banner)
    {
        var size = l.ScreenSize;
        if (st.Bar != Bar.Translucent && l.StatusBar is { } bgsb)
            dc.FillRectangle(new SolidColorBrush(st.BarBackground), StripRect(bgsb, size));

        if (st.ShowSafeAreas)
        {
            var i = l.Insets;
            var inner = new Rect(i.Left, i.Top, size.Width - i.Left - i.Right, size.Height - i.Top - i.Bottom);
            var pink = Color.FromRgb(255, 45, 85);
            var shade = new GeometryGroup { FillRule = FillRule.EvenOdd };
            shade.Children.Add(new RectangleGeometry(new Rect(size)));
            shade.Children.Add(new RectangleGeometry(inner));
            dc.DrawGeometry(new SolidColorBrush(WithAlpha(pink, 0.22)), null, shade);
            dc.DrawRectangle(null, new Pen(new SolidColorBrush(pink), 1, new DashStyle(new double[] { 4, 3 }, 0)), inner.Deflate(0.5));
        }

        if (l.StatusBar is { } sb)
        {
            var fg = st.LightContent ? Colors.White : Colors.Black;
            StatusBarArt.Draw(dc, sb, size, l.Cutout?.Rect, TimeString(sb, st, now), fg, st.CleanStatusBar, DateString(st, now), st.AppName);
        }

        if (l.Cutout is { } cut)
        {
            var r = cut.Rect;
            if (cut.Shape == "notch" && l.Screen.Cutout is { } spec)
                dc.DrawGeometry(Brushes.Black, null, NotchPath(spec, l.PortraitToScreen));
            else if (cut.Shape == "circle")
            {
                dc.DrawEllipse(Brushes.Black, null, r.Center, r.Width / 2, r.Height / 2);
                dc.DrawEllipse(new SolidColorBrush(Color.FromRgb(18, 20, 33)), null, r.Center, r.Width * 0.2, r.Height * 0.2);
            }
            else
            {
                var rad = Math.Min(r.Width, r.Height) / 2;
                dc.DrawRectangle(Brushes.Black, null, r, rad, rad);
            }
        }

        if (l.HomeRect is { } hr)
            dc.DrawRectangle(new SolidColorBrush(st.HomeLight ? WithAlpha(Colors.White, 0.75) : WithAlpha(Colors.Black, 0.7)), null, hr, hr.Height / 2, hr.Height / 2);

        // iPadOS window-resize grabber: a quarter arc inside the bottom-right screen corner (measured).
        if (l.Screen.CornerGrabber == true)
        {
            var rad = l.ScreenCorners.LR;
            var c = new Point(size.Width - rad, size.Height - rad);
            var g = new StreamGeometry();
            using (var ctx = g.Open())
            {
                var rr = rad - 4.5;
                ctx.BeginFigure(new Point(c.X + rr, c.Y), false);
                for (int k = 1; k <= 12; k++)
                {
                    var a = Math.PI / 2 * k / 12;
                    ctx.LineTo(new Point(c.X + rr * Math.Cos(a), c.Y + rr * Math.Sin(a)));
                }
                ctx.EndFigure(false);
            }
            dc.DrawGeometry(null, new Pen(new SolidColorBrush(Color.FromRgb(128, 128, 128)), 3, lineCap: PenLineCap.Round), g);
        }

        if (l.Crease is { } cr)
        {
            var r = cr == "horizontal" ? new Rect(0, size.Height / 2 - 0.5, size.Width, 1) : new Rect(size.Width / 2 - 0.5, 0, 1, size.Height);
            dc.FillRectangle(new SolidColorBrush(WithAlpha(Colors.White, 0.035)), r);
        }

        banner?.Draw(dc, l);
    }

    /// The page covers the whole screen, except under an opaque status bar ("default" or "black"
    /// status bar style), where content starts below it. Screen coordinates.
    public static Rect ContentRect(DeviceLayout l, ChromeStyle st)
    {
        var r = new Rect(l.ScreenSize);
        if (st.Bar == Bar.Translucent || l.StatusBar is not { } sb) return r;
        return sb.Edge switch
        {
            "top" => new Rect(0, sb.Size, r.Width, r.Height - sb.Size),
            "right" => new Rect(0, 0, r.Width - sb.Size, r.Height),
            "left" => new Rect(sb.Size, 0, r.Width - sb.Size, r.Height),
            _ => r,
        };
    }

    public static Rect StripRect(StatusBarSpec sb, Size size) => sb.Edge switch
    {
        "top" => new Rect(0, 0, size.Width, sb.Size),
        "left" => new Rect(0, 0, sb.Size, size.Height),
        _ => new Rect(size.Width - sb.Size, 0, sb.Size, size.Height),
    };

    /// Home-button iPhones and the iPad show the period ("4:56 PM"); Face ID iPhones don't ("4:56").
    public static string TimeString(StatusBarSpec sb, ChromeStyle st, DateTime now)
    {
        bool withPeriod = sb.Layout is "classic" or "ipad";
        if (st.CleanStatusBar) return withPeriod ? "9:41 AM" : "9:41";
        return now.ToString(withPeriod ? "h:mm tt" : "h:mm", CultureInfo.InvariantCulture);
    }

    /// iPad status bar date, e.g. "Mon Dec 14" (measured); Apple's clean date otherwise.
    public static string DateString(ChromeStyle st, DateTime now) =>
        st.CleanStatusBar ? "Tue Jan 9" : now.ToString("ddd MMM d", CultureInfo.InvariantCulture);

    /// A notch hanging from the top edge (portrait space): flared shoulders, rounded lower corners.
    static StreamGeometry NotchPath(CutoutSpec c, Matrix t)
    {
        double x = c.Rect[0], w = c.Rect[2], h = c.Rect[1] + c.Rect[3];
        double r = Math.Min(Math.Min(c.Radius ?? 20, h / 2), w / 4), f = c.Flare ?? 0;
        Point T(double px, double py) => t.Transform(new Point(px, py));
        var g = new StreamGeometry();
        using var ctx = g.Open();
        ctx.BeginFigure(T(x - f, 0), true);
        ctx.QuadraticBezierTo(T(x, 0), T(x, f));
        ctx.LineTo(T(x, h - r));
        ctx.QuadraticBezierTo(T(x, h), T(x + r, h));
        ctx.LineTo(T(x + w - r, h));
        ctx.QuadraticBezierTo(T(x + w, h), T(x + w, h - r));
        ctx.LineTo(T(x + w, f));
        ctx.QuadraticBezierTo(T(x + w, 0), T(x + w + f, 0));
        ctx.EndFigure(true);
        return g;
    }

    public static FormattedText Text(string s, Color c, double size, FontWeight weight) =>
        new(s, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, new Typeface(UiFont, FontStyle.Normal, weight), size, new SolidColorBrush(c));
}

/// Status bar glyphs, drawn in code.
public static class StatusBarArt
{
    /// A glyph of a given size, drawn with its top-left at the origin.
    sealed record Glyph(double Width, double Height, Action<DrawingContext> Paint);

    public static void Draw(DrawingContext dc, StatusBarSpec sb, Size size, Rect? cutout, string time, Color color,
                            bool clean, string date, string appName)
    {
        var timeT = DeviceRenderer.Text(time, color, 17, FontWeight.SemiBold);
        var timeG = TextGlyph(timeT);
        var wifi = Wifi(color);
        var batt = Battery(color, clean ? 1 : 0.8);
        var signal = Signal(color);

        void Place(Glyph g, double cx, double cy, double scale = 1)
        {
            var m = Matrix.CreateScale(scale, scale) * Matrix.CreateTranslation(cx - g.Width * scale / 2, cy - g.Height * scale / 2);
            using (dc.PushTransform(m)) g.Paint(dc);
        }

        switch (sb.Layout)
        {
            case "ipad":
            {
                // iPadOS: time, date and the app's name leading; Wi-Fi and battery trailing (measured, 14 pt).
                var cy = sb.Center;
                var x = sb.Start;
                foreach (var (s, w) in new[] { (time, FontWeight.Medium), (date, FontWeight.Medium), (appName, FontWeight.Bold) })
                {
                    if (string.IsNullOrEmpty(s)) continue;
                    var g = TextGlyph(DeviceRenderer.Text(s, color, 14, w));
                    Place(g, x + g.Width / 2, cy); x += g.Width + 11.5;
                }
                var r = size.Width - 15.5;
                r -= batt.Width / 2; Place(batt, r, cy); r -= batt.Width / 2 + 6.5;
                Place(wifi, r - wifi.Width / 2, cy);
                break;
            }
            case "vertical":
            {
                // A strip along the right (or left) edge: items stacked under the camera.
                var cx = sb.Edge == "left" ? sb.Center : size.Width - sb.Center;
                var y = sb.Start;
                Place(timeG, cx, y + timeG.Height / 2); y += timeG.Height + 12;
                Place(wifi, cx, y + wifi.Height / 2); y += wifi.Height + 10;
                Place(batt, cx, y + batt.Height / 2);
                break;
            }
            case "trailing":
            {
                var cy = sb.Center;
                var x = size.Width - sb.Start;
                x -= batt.Width / 2; Place(batt, x, cy); x -= batt.Width / 2 + 7;
                x -= wifi.Width / 2; Place(wifi, x, cy); x -= wifi.Width / 2 + 10;
                x -= timeG.Width / 2; Place(timeG, x, cy);
                break;
            }
            case "classic":
            {
                // Home-button iPhones: signal and Wi-Fi leading, time centred, battery trailing; smaller glyphs.
                var cy = sb.Center;
                const double k = 0.78;
                var timeS = TextGlyph(DeviceRenderer.Text(time, color, 12, FontWeight.SemiBold));
                var x = sb.Start;
                Place(signal, x + signal.Width * k / 2, cy, k); x += signal.Width * k + 5;
                Place(wifi, x + wifi.Width * k / 2, cy, k);
                Place(timeS, size.Width / 2, cy);
                Place(batt, size.Width - sb.Start - batt.Width * k / 2, cy, k);
                break;
            }
            default:
            {
                // "ears": time in the left ear, icons in the right ear, either side of the cut-out.
                var cy = sb.Center;
                double gapL = cutout?.X ?? size.Width / 2, gapR = cutout?.Right ?? size.Width / 2;
                Place(timeG, (sb.Start + gapL) / 2, cy);
                var icons = signal.Width + 6 + wifi.Width + 6 + batt.Width;
                var x = (gapR + size.Width - sb.Start) / 2 - icons / 2;
                Place(signal, x + signal.Width / 2, cy); x += signal.Width + 6;
                Place(wifi, x + wifi.Width / 2, cy); x += wifi.Width + 6;
                Place(batt, x + batt.Width / 2, cy);
                break;
            }
        }
    }

    static Glyph TextGlyph(FormattedText t) => new(Math.Ceiling(t.WidthIncludingTrailingWhitespace) + 1, Math.Ceiling(t.Height), dc => dc.DrawText(t, new Point(0.5, 0)));

    static Glyph Wifi(Color c)
    {
        const double w = 17.0, h = 12.5;
        var g = new StreamGeometry();
        using (var ctx = g.Open())
        {
            var center = new Point(w / 2, h - 0.5);
            Point At(double r, double a) => new(center.X + r * Math.Cos(a), center.Y + r * Math.Sin(a));
            double a0 = -Math.PI * 0.75, a1 = -Math.PI * 0.25;
            const int n = 10;
            var radii = new[] { 11.5, 7.6, 3.6 };
            for (int i = 0; i < radii.Length; i++)
            {
                var r = radii[i];
                if (i == 2)
                {
                    ctx.BeginFigure(center, true);
                    for (int k = 0; k <= n; k++) ctx.LineTo(At(r, a0 + (a1 - a0) * k / n));
                    ctx.EndFigure(true);
                }
                else
                {
                    ctx.BeginFigure(At(r, a0), true);
                    for (int k = 1; k <= n; k++) ctx.LineTo(At(r, a0 + (a1 - a0) * k / n));
                    for (int k = n; k >= 0; k--) ctx.LineTo(At(r - 2.6, a0 + (a1 - a0) * k / n));
                    ctx.EndFigure(true);
                }
            }
        }
        var brush = new SolidColorBrush(c);
        return new Glyph(w, h, dc => dc.DrawGeometry(brush, null, g));
    }

    static Glyph Signal(Color c)
    {
        var brush = new SolidColorBrush(c);
        return new Glyph(18, 12, dc =>
        {
            for (int i = 0; i < 4; i++)
            {
                var h = 3.5 + i * 2.8;
                dc.DrawRectangle(brush, null, new Rect(i * 4.8, 12 - h, 3.2, h), 1, 1);
            }
        });
    }

    static Glyph Battery(Color c, double level)
    {
        return new Glyph(27.5, 13, dc =>
        {
            dc.DrawRectangle(null, new Pen(new SolidColorBrush(Color.FromArgb(102, c.R, c.G, c.B)), 1), new Rect(0.5, 0.5, 24, 12), 4, 4);
            dc.DrawRectangle(new SolidColorBrush(c), null, new Rect(2.5, 2.5, 20 * level, 8), 2.5, 2.5);
            dc.DrawRectangle(new SolidColorBrush(Color.FromArgb(115, c.R, c.G, c.B)), null, new Rect(25.5, 4.5, 2, 4), 1, 1);
        });
    }
}

/// An iOS-style notification banner drawn inside the device, below the status bar.
public sealed class Banner
{
    public string Title { get; init; } = "";
    public string Body { get; init; } = "";
    public string AppName { get; init; } = "";
    public string? Navigate { get; init; }
    public DateTime Until { get; init; }
    public Rect LastRect { get; private set; }

    public void Draw(DrawingContext dc, DeviceLayout l)
    {
        var size = l.ScreenSize;
        var w = Math.Min(size.Width - 16, 420);
        var top = Math.Max(l.Insets.Top, 8) + 4;
        var titleT = DeviceRenderer.Text(Title, Colors.White, 15, FontWeight.SemiBold);
        titleT.MaxTextWidth = w - 70;
        var bodyT = DeviceRenderer.Text(Body, Color.FromRgb(235, 235, 245), 15, FontWeight.Normal);
        bodyT.MaxTextWidth = w - 70;
        bodyT.MaxLineCount = 4;
        var h = Math.Max(64, 14 + titleT.Height + bodyT.Height + 14);
        var r = new Rect((size.Width - w) / 2, top, w, h);
        LastRect = r;
        dc.DrawRectangle(new SolidColorBrush(Color.FromArgb(235, 44, 44, 46)), null, r, 22, 22);
        var icon = new Rect(r.X + 14, r.Y + 14, 38, 38);
        dc.DrawRectangle(new SolidColorBrush(Color.FromRgb(0, 122, 255)), null, icon, 9, 9);
        var letter = DeviceRenderer.Text(string.IsNullOrEmpty(AppName) ? "•" : AppName[..1].ToUpperInvariant(), Colors.White, 20, FontWeight.Bold);
        dc.DrawText(letter, new Point(icon.Center.X - letter.Width / 2, icon.Center.Y - letter.Height / 2));
        dc.DrawText(titleT, new Point(r.X + 62, r.Y + 13));
        dc.DrawText(bodyT, new Point(r.X + 62, r.Y + 13 + titleT.Height));
        var nowT = DeviceRenderer.Text("now", Color.FromRgb(160, 160, 170), 13, FontWeight.Normal);
        dc.DrawText(nowT, new Point(r.Right - 14 - nowT.Width, r.Y + 14));
    }
}
