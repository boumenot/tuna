using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Tuna.Monitor;

/// <summary>
/// <c>--render-fixture &lt;fixture.json&gt; --output &lt;image.png&gt;</c> draws the
/// monitor window's content for a shared fixture into a PNG and exits, without
/// contacting a broker or showing a window. The size, clock, time zone,
/// culture and home directory are fixed, so renders of a fixture are
/// repeatable and pair with the macOS monitor's.
/// </summary>
internal static class FixtureRenderer
{
    /// <summary>A fixed 2× scale keeps the PNG size independent of the display.</summary>
    private const double Scale = 2;

    /// <summary>The paths requested, or null without <c>--render-fixture</c>.</summary>
    public static (string Fixture, string Output)? Request(string[] arguments)
    {
        int index = Array.IndexOf(arguments, "--render-fixture");
        if (index < 0)
        {
            return null;
        }
        int output = Array.IndexOf(arguments, "--output");
        if (index + 1 >= arguments.Length || output < 0 || output + 1 >= arguments.Length)
        {
            throw new ArgumentException("usage: Tuna.Monitor --render-fixture <fixture.json> --output <image.png>");
        }
        return (arguments[index + 1], arguments[output + 1]);
    }

    private static void VerifyOutput(DependencyObject root, MonitorFixture fixture)
    {
        if (root is OutputTextView text)
        {
            double maximum = Math.Max(0, text.ExtentWidth - text.ViewportWidth);
            if (fixture.View.OutputScrollX > 0
                && (maximum <= 0 || Math.Abs(text.HorizontalOffset - Math.Min(fixture.View.OutputScrollX, maximum)) >= 1))
            {
                throw new InvalidDataException($"fixture {fixture.Name}: long output did not scroll to the requested position");
            }
            if (fixture.View.WrapLines && fixture.Name == "output-wrapped" && (text.PaintedContinuations == 0 || maximum > 1))
            {
                throw new InvalidDataException($"fixture {fixture.Name}: output did not wrap with visible continuation markers");
            }
        }
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
        {
            VerifyOutput(VisualTreeHelper.GetChild(root, index), fixture);
        }
    }

    public static int Run(string fixturePath, string outputPath)
    {
        MonitorFixture fixture;
        try
        {
            fixture = MonitorFixture.Load(fixturePath);
        }
        catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or System.Text.Json.JsonException or Google.Protobuf.InvalidJsonException or FormatException)
        {
            Console.Error.WriteLine($"Tuna.Monitor: cannot load {fixturePath}: {error.Message}");
            return 2;
        }
        var culture = CultureInfo.GetCultureInfo("en-US");
        CultureInfo.DefaultThreadCurrentCulture = culture;
        CultureInfo.DefaultThreadCurrentUICulture = culture;
        CultureInfo.CurrentCulture = culture;
        CultureInfo.CurrentUICulture = culture;
        Presentation.DisplayCulture = culture;
        Presentation.DisplayTimeZone = TimeZoneInfo.Utc;
        MainWindow.Clock = () => fixture.Now;

        _ = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        using var session = MonitorSession.Showing(fixture.State);
        var window = new MainWindow(session, fixture.Port, fixture);
        var content = (FrameworkElement)window.Content;
        window.Content = null;
        window.AllowClose();
        window.Close();
        if (fixture.View.OutputViewer && fixture.State.Recent.FirstOrDefault(job => job.JobId == fixture.View.SelectedJobId) is { } job)
        {
            var row = Presentation.Row(job, fixture.State.Status?.Capacity, fixture.Now, fixture.Home);
            var viewer = new OutputViewer(job, row.Command, FailureReason.Of(job)?.Reason, fixture.View.OutputFilter, new OutputPreferences(fixture.View), () => { });
            viewer.Show(fixture.FullOutput ?? new FullOutput(null, []));
            content = viewer.Root;
        }

        var page = new System.Windows.Controls.Border
        {
            Background = SystemColors.WindowBrush,
            Child = content,
            Width = fixture.Width,
            Height = fixture.Height,
        };
        TextOptions.SetTextFormattingMode(page, TextFormattingMode.Ideal);
        var size = new Size(fixture.Width, fixture.Height);
        for (int pass = 0; pass < 3; pass++)
        {
            page.Measure(size);
            page.Arrange(new Rect(size));
            page.UpdateLayout();
            DrainLayout(fixture);
        }

        var bitmap = new RenderTargetBitmap(
            (int)(fixture.Width * Scale), (int)(fixture.Height * Scale), 96 * Scale, 96 * Scale, PixelFormats.Pbgra32);
        bitmap.Render(page);
        VerifyOutput(page, fixture);

        // Text rendering leaves partial alpha even over the opaque page;
        // composite onto the window colour and drop alpha so the PNG reads
        // on any viewer background.
        var flattened = new DrawingVisual();
        using (var drawing = flattened.RenderOpen())
        {
            drawing.DrawRectangle(SystemColors.WindowBrush, null, new Rect(size));
            drawing.DrawImage(bitmap, new Rect(size));
        }
        var opaque = new RenderTargetBitmap(
            (int)(fixture.Width * Scale), (int)(fixture.Height * Scale), 96 * Scale, 96 * Scale, PixelFormats.Pbgra32);
        opaque.Render(flattened);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(new FormatConvertedBitmap(opaque, PixelFormats.Bgr24, null, 0)));
        try
        {
            using var stream = File.Create(outputPath);
            encoder.Save(stream);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Console.Error.WriteLine($"Tuna.Monitor: cannot write {outputPath}: {error.Message}");
            return 2;
        }
        return 0;
    }

    private static void DrainLayout(MonitorFixture fixture)
    {
        var frame = new DispatcherFrame();
        bool settled = false;
        var timeout = new DispatcherTimer(DispatcherPriority.Send) { Interval = TimeSpan.FromSeconds(5) };
        timeout.Tick += (_, _) => frame.Continue = false;
        Dispatcher.CurrentDispatcher.BeginInvoke(DispatcherPriority.ApplicationIdle, new Action(() =>
        {
            settled = true;
            frame.Continue = false;
        }));
        timeout.Start();
        try { Dispatcher.PushFrame(frame); }
        finally { timeout.Stop(); }
        if (!settled)
        {
            throw new InvalidDataException($"fixture {fixture.Name}: layout did not settle within five seconds");
        }
    }
}
