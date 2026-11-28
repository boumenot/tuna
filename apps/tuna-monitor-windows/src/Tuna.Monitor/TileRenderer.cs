using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;

namespace Tuna.Monitor;

/// <summary>
/// Draws the indicator tile, the Windows equivalent of the macOS Dock tile:
/// the worklog of the longest-running job inside a ring coloured by state,
/// <c>+N</c> for other running jobs and a stop light for the queue. The
/// queued count is drawn as a separate badge (the taskbar overlay).
/// </summary>
internal static class TileRenderer
{
    private static readonly Color Red = Color.FromArgb(255, 59, 48);
    private static readonly Color Yellow = Color.FromArgb(255, 204, 0);
    private static readonly Color Green = Color.FromArgb(52, 199, 89);
    private static readonly Color Gray = Color.FromArgb(142, 142, 147);

    public static Bitmap Tile(Indicator indicator, int size)
    {
        var bitmap = new Bitmap(size, size);
        using var graphics = Graphics.FromImage(bitmap);
        graphics.SmoothingMode = SmoothingMode.AntiAlias;
        graphics.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        graphics.Clear(Color.Transparent);

        float inset = size >= 48 ? size * 0.03f : 0.5f;
        var bounds = new RectangleF(inset, inset, size - 2 * inset - 1, size - 2 * inset - 1);
        using (var background = Rounded(bounds, bounds.Width * 0.22f))
        using (var fill = new SolidBrush(Color.FromArgb(33, 33, 33)))
        using (var border = new Pen(Color.FromArgb(217, 217, 217), Math.Max(1f, bounds.Width * 0.025f)))
        {
            graphics.FillPath(fill, background);
            graphics.DrawPath(border, background);
        }

        float ringInset = Math.Max(1.5f, bounds.Width * 0.07f);
        var ringBounds = RectangleF.Inflate(bounds, -ringInset, -ringInset);
        using (var ring = Rounded(ringBounds, ringBounds.Width * 0.18f))
        using (var pen = new Pen(
            indicator.Style switch
            {
                TileStyle.Running => Green,
                TileStyle.Idle => Gray,
                _ => Red,
            },
            Math.Max(1.5f, bounds.Width * 0.05f)))
        {
            if (indicator.Style == TileStyle.NotLive)
            {
                pen.DashPattern = [3f, 2f];
            }
            graphics.DrawPath(pen, ring);
        }

        DrawStopLight(graphics, bounds, indicator.Light);

        var label = indicator.Label;
        float fontSize = Math.Min(bounds.Width * 0.3f, bounds.Width * 1.2f / Math.Max(label.Length, 1));
        float textCenter = bounds.Left + bounds.Width * 0.59f;
        using (var font = new Font("Segoe UI", fontSize, System.Drawing.FontStyle.Bold, GraphicsUnit.Pixel))
        {
            DrawCentered(graphics, label, font, textCenter, bounds.Top + bounds.Height / 2);
        }
        if (indicator.OtherRunning > 0)
        {
            using var font = new Font("Segoe UI", bounds.Width * 0.16f, System.Drawing.FontStyle.Bold, GraphicsUnit.Pixel);
            DrawCentered(graphics, $"+{indicator.OtherRunning}", font, textCenter, bounds.Bottom - bounds.Height * 0.24f);
        }
        return bitmap;
    }

    public static Bitmap Badge(string text, int size)
    {
        var bitmap = new Bitmap(size, size);
        using var graphics = Graphics.FromImage(bitmap);
        graphics.SmoothingMode = SmoothingMode.AntiAlias;
        graphics.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        graphics.Clear(Color.Transparent);
        using (var fill = new SolidBrush(Red))
        {
            graphics.FillEllipse(fill, 0, 0, size - 1, size - 1);
        }
        float fontSize = size * (text.Length <= 1 ? 0.7f : text.Length == 2 ? 0.55f : 0.4f);
        using var font = new Font("Segoe UI", fontSize, System.Drawing.FontStyle.Bold, GraphicsUnit.Pixel);
        DrawCentered(graphics, text, font, size / 2f, size / 2f);
        return bitmap;
    }

    public static Icon ToIcon(Bitmap bitmap)
    {
        var handle = bitmap.GetHicon();
        try
        {
            using var icon = Icon.FromHandle(handle);
            return (Icon)icon.Clone();
        }
        finally
        {
            _ = DestroyIcon(handle);
        }
    }

    public static BitmapSource ToImageSource(Bitmap bitmap)
    {
        var handle = bitmap.GetHbitmap(Color.Transparent);
        try
        {
            var source = Imaging.CreateBitmapSourceFromHBitmap(
                handle, IntPtr.Zero, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
            source.Freeze();
            return source;
        }
        finally
        {
            _ = DeleteObject(handle);
        }
    }

    /// <summary>
    /// A vertical stop light at the left: red when paused, amber when blocked,
    /// recovering or in error, green when idle or running, all dark when the
    /// state is unknown.
    /// </summary>
    private static void DrawStopLight(Graphics graphics, RectangleF bounds, QueueLight light)
    {
        float width = bounds.Width * 0.19f;
        float height = bounds.Height * 0.54f;
        var housing = new RectangleF(
            bounds.Left + bounds.Width * 0.13f, bounds.Top + (bounds.Height - height) / 2, width, height);
        using (var path = Rounded(housing, width / 2))
        using (var black = new SolidBrush(Color.Black))
        {
            graphics.FillPath(black, path);
        }
        (Color Color, QueueLight Light)[] lamps = [(Red, QueueLight.Stopped), (Yellow, QueueLight.Stalled), (Green, QueueLight.Go)];
        float diameter = width * 0.72f;
        float step = height / 3;
        for (int index = 0; index < lamps.Length; index++)
        {
            var (color, lamp) = lamps[index];
            float centerY = housing.Top + step * (index + 0.5f);
            using var brush = new SolidBrush(light == lamp ? color : Color.FromArgb(46, color));
            graphics.FillEllipse(
                brush, housing.Left + (width - diameter) / 2, centerY - diameter / 2, diameter, diameter);
        }
    }

    private static void DrawCentered(Graphics graphics, string text, Font font, float centerX, float centerY)
    {
        var measured = graphics.MeasureString(text, font, PointF.Empty, StringFormat.GenericTypographic);
        using var brush = new SolidBrush(Color.White);
        graphics.DrawString(
            text, font, brush, centerX - measured.Width / 2, centerY - measured.Height / 2, StringFormat.GenericTypographic);
    }

    private static GraphicsPath Rounded(RectangleF bounds, float radius)
    {
        float diameter = Math.Max(0.1f, Math.Min(radius * 2, Math.Min(bounds.Width, bounds.Height)));
        var path = new GraphicsPath();
        path.AddArc(bounds.Left, bounds.Top, diameter, diameter, 180, 90);
        path.AddArc(bounds.Right - diameter, bounds.Top, diameter, diameter, 270, 90);
        path.AddArc(bounds.Right - diameter, bounds.Bottom - diameter, diameter, diameter, 0, 90);
        path.AddArc(bounds.Left, bounds.Bottom - diameter, diameter, diameter, 90, 90);
        path.CloseFigure();
        return path;
    }

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(IntPtr handle);

    [DllImport("gdi32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeleteObject(IntPtr handle);
}
