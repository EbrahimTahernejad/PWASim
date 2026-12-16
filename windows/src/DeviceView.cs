using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

namespace PWASim;

/// The device on screen: chrome drawn in code, the page's frames inside the screen, input sent back.
/// It keeps the device's aspect ratio at any window size and draws at the window's real pixel density.
public sealed class DeviceView : Control
{
    public DeviceLayout? Layout { get; private set; }
    public ChromeStyle Chrome { get; private set; } = new();
    public Bitmap? Frame { get; private set; }
    Vector _overscroll;
    /// The page's rubber-band offset in points, from the runtime's `overscroll` message.
    public Vector Overscroll { get => _overscroll; set { if (value == _overscroll) return; _overscroll = value; InvalidateVisual(); } }
    public Banner? Banner { get; set; }
    /// Device points per window DIP; null fits the device into the view.
    public double? Zoom { get; set; }
    public const double Pad = 24;

    public event Action<string, double, double>? PageMouse;        // move | down | up, CSS px
    public event Action<double, double, double, double>? PageWheel; // x, y, dx, dy
    public event Action<string>? PageText;
    public event Action<string>? PageKey;
    public event Action<Banner>? BannerClicked;

    double _animAngle;          // degrees left to turn (rotation animation)
    double _animFrom;
    DateTime _animStart;
    readonly DispatcherTimer _clock;
    readonly DispatcherTimer _anim;
    bool _down;

    public DeviceView()
    {
        Focusable = true;
        ClipToBounds = true;
        _clock = new DispatcherTimer { Interval = TimeSpan.FromSeconds(5) };
        _clock.Tick += (_, _) => InvalidateVisual();
        _clock.Start();
        _anim = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
        _anim.Tick += (_, _) => StepAnimation();
    }

    public void SetLayout(DeviceLayout l, ChromeStyle style, double turnFrom = 0)
    {
        Layout = l;
        Chrome = style;
        if (turnFrom != 0)
        {
            _animFrom = turnFrom; _animAngle = turnFrom; _animStart = DateTime.UtcNow;
            _anim.Start();
        }
        InvalidateVisual();
    }

    public void SetStyle(ChromeStyle style) { if (style != Chrome) { Chrome = style; InvalidateVisual(); } }

    void StepAnimation()
    {
        const double ms = 320;
        var t = Math.Min(1, (DateTime.UtcNow - _animStart).TotalMilliseconds / ms);
        var e = 1 - Math.Pow(1 - t, 3);   // ease out
        _animAngle = _animFrom * (1 - e);
        if (t >= 1) { _animAngle = 0; _anim.Stop(); }
        InvalidateVisual();
    }

    /// Frames from the engine (JPEG at device pixels), decoded off the UI thread.
    public void PushFrame(byte[] jpeg)
    {
        Bitmap bmp;
        try { bmp = new Bitmap(new MemoryStream(jpeg)); } catch { return; }
        Dispatcher.UIThread.Post(() =>
        {
            var old = Frame;
            Frame = bmp;
            InvalidateVisual();
            old?.Dispose();
        });
    }

    /// Scale from device points to view DIPs.
    public double Scale
    {
        get
        {
            if (Layout == null) return 1;
            if (Zoom is { } z) return z;
            var b = Layout.BodySize;
            var aw = Math.Max(1, Bounds.Width - 2 * Pad);
            var ah = Math.Max(1, Bounds.Height - 2 * Pad);
            return Math.Max(0.1, Math.Min(aw / b.Width, ah / b.Height));
        }
    }

    Matrix BodyToView()
    {
        var l = Layout!;
        var s = Scale;
        var b = l.BodySize;
        var ox = (Bounds.Width - b.Width * s) / 2;
        var oy = (Bounds.Height - b.Height * s) / 2;
        var m = Matrix.CreateScale(s, s) * Matrix.CreateTranslation(ox, oy);
        if (_animAngle != 0)
        {
            var c = new Point(ox + b.Width * s / 2, oy + b.Height * s / 2);
            m = m * Matrix.CreateTranslation(-c.X, -c.Y) * Matrix.CreateRotation(_animAngle * Math.PI / 180) * Matrix.CreateTranslation(c.X, c.Y);
        }
        return m;
    }

    public override void Render(DrawingContext dc)
    {
        if (Layout == null) return;
        using (dc.PushTransform(BodyToView()))
        {
            DeviceRenderer.Draw(dc, Layout, Chrome, MatchingFrame(), DateTime.Now, Banner, Overscroll);
        }
        if (Banner != null && DateTime.Now > Banner.Until) { Banner = null; InvalidateVisual(); }
    }

    /// The last frame, if its shape matches the screen (a rotation briefly has none).
    IImage? MatchingFrame()
    {
        if (Frame == null || Layout == null) return null;
        var fs = Frame.PixelSize;
        var ss = DeviceRenderer.ContentRect(Layout, Chrome).Size;
        var ratioF = (double)fs.Width / fs.Height;
        var ratioS = ss.Width / ss.Height;
        return Math.Abs(ratioF - ratioS) < 0.02 ? Frame : null;
    }

    /// Renders the device screen (chrome overlay included) like the macOS Save Screenshot: at device
    /// pixels, or at `scale` pixels per point and only `area` (screen points) for agents.
    public static RenderTargetBitmap RenderScreen(DeviceLayout l, ChromeStyle st, IImage? frame, double? scale = null, Rect? area = null)
    {
        var s = scale ?? l.Device.Scale;
        var r = area ?? new Rect(l.ScreenSize);
        // 96 DPI keeps one drawing unit = one pixel; the device scale is applied once, here.
        var rtb = new RenderTargetBitmap(new PixelSize((int)Math.Round(r.Width * s), (int)Math.Round(r.Height * s)), new Vector(96, 96));
        using (var dc = rtb.CreateDrawingContext())
        using (dc.PushTransform(Matrix.CreateTranslation(-l.ScreenRect.X - r.X, -l.ScreenRect.Y - r.Y) * Matrix.CreateScale(s, s)))
        {
            DeviceRenderer.Draw(dc, l, st, frame, DateTime.Now);
        }
        return rtb;
    }

    public IImage? CurrentFrame => MatchingFrame();

    // ------------------------------------------------------------------ input

    /// View position -> page CSS px, or null outside the screen.
    Point? ToPage(Point p, bool clamp = false)
    {
        if (Layout == null) return null;
        var inv = BodyToView().Invert();
        var b = inv.Transform(p);
        var c = DeviceRenderer.ContentRect(Layout, Chrome);
        var s = new Rect(Layout.ScreenRect.X + c.X, Layout.ScreenRect.Y + c.Y, c.Width, c.Height);
        var x = b.X - s.X; var y = b.Y - s.Y;
        if (clamp) { x = Math.Clamp(x, 0, s.Width - 0.01); y = Math.Clamp(y, 0, s.Height - 0.01); }
        else if (x < 0 || y < 0 || x >= s.Width || y >= s.Height) return null;
        return new Point(x, y);
    }

    protected override void OnPointerPressed(PointerPressedEventArgs e)
    {
        base.OnPointerPressed(e);
        Focus();
        if (!e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) return;
        if (Banner != null && Layout != null)
        {
            var q = ToPage(e.GetPosition(this));
            var cr = DeviceRenderer.ContentRect(Layout, Chrome);
            if (q is { } bp && Banner.LastRect.Contains(bp + cr.Position)) { var bn = Banner; Banner = null; InvalidateVisual(); BannerClicked?.Invoke(bn); return; }
        }
        if (ToPage(e.GetPosition(this)) is { } p)
        {
            _down = true;
            e.Pointer.Capture(this);
            PageMouse?.Invoke("down", p.X, p.Y);
            e.Handled = true;
        }
    }

    protected override void OnPointerMoved(PointerEventArgs e)
    {
        base.OnPointerMoved(e);
        var p = ToPage(e.GetPosition(this), clamp: _down);
        if (p is { } q) PageMouse?.Invoke("move", q.X, q.Y);
    }

    protected override void OnPointerReleased(PointerReleasedEventArgs e)
    {
        base.OnPointerReleased(e);
        if (!_down) return;
        _down = false;
        e.Pointer.Capture(null);
        var p = ToPage(e.GetPosition(this), clamp: true)!.Value;
        PageMouse?.Invoke("up", p.X, p.Y);
        e.Handled = true;
    }

    protected override void OnPointerWheelChanged(PointerWheelEventArgs e)
    {
        base.OnPointerWheelChanged(e);
        if (ToPage(e.GetPosition(this)) is not { } p) return;
        // Avalonia reports lines (positive = up/left); WebKit wants pixels (positive = down/right).
        const double lineHeight = 40;
        PageWheel?.Invoke(p.X, p.Y, -e.Delta.X * lineHeight, -e.Delta.Y * lineHeight);
        e.Handled = true;
    }

    protected override void OnTextInput(TextInputEventArgs e)
    {
        base.OnTextInput(e);
        if (!string.IsNullOrEmpty(e.Text)) { PageText?.Invoke(e.Text); e.Handled = true; }
    }

    static readonly Dictionary<Key, string> Keys = new()
    {
        [Key.Back] = "Backspace", [Key.Enter] = "Enter", [Key.Tab] = "Tab", [Key.Escape] = "Escape", [Key.Delete] = "Delete",
        [Key.Left] = "ArrowLeft", [Key.Right] = "ArrowRight", [Key.Up] = "ArrowUp", [Key.Down] = "ArrowDown",
        [Key.Home] = "Home", [Key.End] = "End", [Key.PageUp] = "PageUp", [Key.PageDown] = "PageDown",
    };

    protected override void OnKeyDown(KeyEventArgs e)
    {
        base.OnKeyDown(e);
        if (e.Handled) return;
        var mods = e.KeyModifiers;
        if (Keys.TryGetValue(e.Key, out var name) && (mods & (KeyModifiers.Control | KeyModifiers.Meta | KeyModifiers.Alt)) == 0)
        {
            PageKey?.Invoke((mods.HasFlag(KeyModifiers.Shift) ? "Shift+" : "") + name);
            e.Handled = true;
        }
        else if ((mods == KeyModifiers.Control || mods == KeyModifiers.Meta) && e.Key is Key.A or Key.C or Key.V or Key.X or Key.Z)
        {
            // Editing shortcuts inside the page: Playwright maps ControlOrMeta to the browser host's key.
            PageKey?.Invoke("ControlOrMeta+" + e.Key.ToString().ToLowerInvariant());
            e.Handled = true;
        }
    }
}
