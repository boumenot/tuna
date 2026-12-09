using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Documents;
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
            if (fixture.View.WrapLines && fixture.Name is ("output-wrapped" or "output-ansi-wrapped") && (text.PaintedContinuations == 0 || maximum > 1))
            {
                throw new InvalidDataException($"fixture {fixture.Name}: output did not wrap with visible continuation markers");
            }
            if (fixture.Name.StartsWith("output-ansi", StringComparison.Ordinal)) { VerifyAnsi(text, fixture); }
        }
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
        {
            VerifyOutput(VisualTreeHelper.GetChild(root, index), fixture);
        }
    }

    private static IEnumerable<OutputTextView> Tails(DependencyObject root)
    {
        if (root is OutputTextView { Activatable: true } text) { yield return text; }
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
        {
            foreach (var tail in Tails(VisualTreeHelper.GetChild(root, index))) { yield return tail; }
        }
    }

    /// <summary>
    /// Shows the inspector tail's keyboard focus and requires it to leave the
    /// text pixels inside the focus border unchanged.
    /// </summary>
    private static void FocusTail(FrameworkElement page, MonitorFixture fixture)
    {
        var tail = Tails(page).FirstOrDefault() ?? throw new InvalidDataException($"fixture {fixture.Name}: no output tail to focus");
        byte[] Pixels()
        {
            tail.UpdateLayout();
            int width = (int)Math.Ceiling(tail.ActualWidth * Scale), height = (int)Math.Ceiling(tail.ActualHeight * Scale);
            var image = new RenderTargetBitmap(width, height, 96 * Scale, 96 * Scale, PixelFormats.Pbgra32);
            image.Render(tail);
            int inset = (int)(2 * Scale);
            var interior = new Int32Rect(inset, inset, Math.Max(1, width - 2 * inset), Math.Max(1, height - 2 * inset));
            var pixels = new byte[interior.Width * interior.Height * 4];
            image.CopyPixels(interior, pixels, interior.Width * 4, 0);
            return pixels;
        }
        var unfocused = Pixels();
        tail.ShowFocus(true);
        if (!Pixels().AsSpan().SequenceEqual(unfocused))
        {
            throw new InvalidDataException($"fixture {fixture.Name}: keyboard focus changed the output tail's text pixels");
        }
    }

    private static void VerifyAnsi(OutputTextView text, MonitorFixture fixture)
    {
        string plain = new TextRange(text.Document.ContentStart, text.Document.ContentEnd).Text;
        if (plain.Contains('\u001b', StringComparison.Ordinal) || plain.Contains("https://example.invalid", StringComparison.Ordinal)
            || plain.Contains('↪', StringComparison.Ordinal))
        {
            throw new InvalidDataException($"fixture {fixture.Name}: output contains controls, a hidden URL or a copied wrap marker");
        }
        var records = fixture.View.OutputViewer ? fixture.FullOutput?.Lines ?? [] : fixture.State.Output?.Lines.AsEnumerable() ?? [];
        var lines = JobOutput.Lines(records);
        var paragraphs = text.Document.Blocks.OfType<Paragraph>().Where(paragraph => paragraph.Inlines.Count >= 2).ToArray();
        if (paragraphs.Length != lines.Count) { throw new InvalidDataException($"fixture {fixture.Name}: native output row count differs"); }
        var foregrounds = new HashSet<Color>();
        void Check(Run run, AnsiStyle style)
        {
            bool colors = fixture.View.Colors;
            if ((run.FontWeight == FontWeights.Bold) != (colors && style.Bold)
                || (run.FontStyle == FontStyles.Italic) != (colors && style.Italic)
                || (run.TextDecorations?.Any(decoration => decoration.Location == TextDecorationLocation.Underline) == true) != (colors && style.Underline)
                || (run.Background is not null) != (colors && (style.Background is not null || style.Inverse)))
            {
                throw new InvalidDataException($"fixture {fixture.Name}: native SGR attributes or unstyled prefixes are incorrect");
            }
        }
        for (int index = 0; index < lines.Count; index++)
        {
            var runs = paragraphs[index].Inlines.OfType<Run>().ToArray();
            Check(runs[0], default);
            Check(runs[1], default);
            var body = runs.Skip(2).ToArray();
            foreach (var run in body) { foregrounds.Add(((SolidColorBrush)run.Foreground).Color); }
            if (string.Concat(body.Select(run => run.Text)) != lines[index].Text)
            {
                throw new InvalidDataException($"fixture {fixture.Name}: native output text differs");
            }
            if (fixture.View.Colors)
            {
                if (body.Length != lines[index].Spans.Count) { throw new InvalidDataException($"fixture {fixture.Name}: native span count differs"); }
                for (int span = 0; span < body.Length; span++) { Check(body[span], lines[index].Spans[span].Style); }
            }
            else { foreach (var run in body) { Check(run, default); } }
        }
        if (fixture.View.Colors ? foregrounds.Count < 3 : foregrounds.Count != 1)
        {
            throw new InvalidDataException($"fixture {fixture.Name}: native foreground colors do not match the Colors option");
        }
        if (fixture.View.OutputViewer)
        {
            var start = text.Selection.Start;
            var end = text.Selection.End;
            text.SelectAll();
            var copied = text.CopySelection();
            text.Selection.Select(start, end);
            if (!copied.GetFormats(false).SequenceEqual(new[] { DataFormats.UnicodeText })
                || copied.GetData(DataFormats.UnicodeText, false) as string != plain)
            {
                throw new InvalidDataException($"fixture {fixture.Name}: native copy did not produce only plain text");
            }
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

        if (fixture.View.OutputFocused) { FocusTail(page, fixture); }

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
