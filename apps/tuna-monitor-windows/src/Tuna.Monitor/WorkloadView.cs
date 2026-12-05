using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;

namespace Tuna.Monitor;

/// <summary>
/// The Workload page (docs/design/monitor/README.md): job, concurrency and
/// host charts per time bucket and completed-job statistics for the window,
/// from GetJobAnalytics.
/// </summary>
internal sealed class WorkloadView
{
    internal static readonly SolidColorBrush Cyan = MainWindow.Frozen(Color.FromRgb(50, 173, 230));
    internal static readonly SolidColorBrush Purple = MainWindow.Frozen(Color.FromRgb(175, 82, 222));

    private readonly MonitorSession session;
    private readonly bool live;
    private readonly ComboBox windows = new() { Margin = new Thickness(6, 0, 6, 0), MinWidth = 90 };
    private readonly TextBlock bucketTitle = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock range = new() { VerticalAlignment = VerticalAlignment.Center, Foreground = MainWindow.Secondary };
    private readonly TextBlock messageGlyph = new() { FontFamily = MainWindow.Glyphs, FontSize = 28, Foreground = MainWindow.Secondary, HorizontalAlignment = HorizontalAlignment.Center };
    private readonly TextBlock message = new()
    {
        Foreground = MainWindow.Secondary,
        TextWrapping = TextWrapping.Wrap,
        TextAlignment = TextAlignment.Center,
        MaxWidth = 460,
        Margin = new Thickness(24, 8, 24, 24),
    };
    private readonly FrameworkElement messagePanel;
    private readonly FrameworkElement body;
    private readonly TextBlock jobsTitle = Title("Jobs started and finished");
    private readonly TextBlock concurrencyTitle = Title("Concurrency");
    private readonly TextBlock hostTitle = Title("Host CPU and memory · whole machine");
    private readonly Chart jobs = new();
    private readonly Chart concurrency = new();
    private readonly Chart host = new() { FixedMax = 100, Percent = true };
    private readonly StackPanel notes = new() { Margin = new Thickness(12, 6, 12, 8) };
    private readonly StackPanel inspector = new() { Margin = new Thickness(12) };
    private readonly DispatcherTimer refresh;
    private MonitorState? state;
    private bool visible;
    private bool wasLive;
    private object? shownKey;

    public WorkloadView(MonitorSession session, bool live)
    {
        this.session = session;
        this.live = live;
        foreach (var window in Workload.Windows)
        {
            this.windows.Items.Add(new ComboBoxItem { Content = Workload.ChoiceTitle(window), Tag = window });
        }
        this.windows.SelectedIndex = 0;
        this.windows.SelectionChanged += (_, _) =>
        {
            this.Show();
            this.Load();
        };
        AutomationProperties.SetName(this.windows, "Workload window");

        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 8, 12, 8) };
        toolbar.Children.Add(new TextBlock { Text = "Last", VerticalAlignment = VerticalAlignment.Center });
        toolbar.Children.Add(this.windows);
        toolbar.Children.Add(this.bucketTitle);
        toolbar.Children.Add(this.range);

        var messageStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
        messageStack.Children.Add(this.messageGlyph);
        messageStack.Children.Add(this.message);
        this.messagePanel = messageStack;

        var charts = new Grid { Margin = new Thickness(12, 8, 12, 8) };
        var row = 0;
        foreach (var (title, chart) in new (TextBlock, Chart)[] { (this.jobsTitle, this.jobs), (this.concurrencyTitle, this.concurrency), (this.hostTitle, this.host) })
        {
            charts.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            charts.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            Grid.SetRow(title, row++);
            Grid.SetRow(chart, row++);
            chart.Margin = new Thickness(0, 2, 0, 10);
            charts.Children.Add(title);
            charts.Children.Add(chart);
        }
        var notesBorder = new Border
        {
            BorderBrush = MainWindow.Rule,
            BorderThickness = new Thickness(0, 1, 0, 0),
            Child = this.notes,
        };
        var main = new DockPanel();
        DockPanel.SetDock(notesBorder, Dock.Bottom);
        main.Children.Add(notesBorder);
        main.Children.Add(charts);
        var inspectorBorder = new Border
        {
            Width = 290,
            Background = MainWindow.Panel,
            BorderBrush = MainWindow.Rule,
            BorderThickness = new Thickness(1, 0, 0, 0),
            Child = new ScrollViewer { Content = this.inspector, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
        };
        var bodyPanel = new DockPanel();
        DockPanel.SetDock(inspectorBorder, Dock.Right);
        bodyPanel.Children.Add(inspectorBorder);
        bodyPanel.Children.Add(main);
        this.body = bodyPanel;

        var content = new Grid();
        content.Children.Add(this.messagePanel);
        content.Children.Add(this.body);
        var toolbarBorder = new Border
        {
            BorderBrush = MainWindow.Rule,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = toolbar,
        };
        var root = new DockPanel();
        DockPanel.SetDock(toolbarBorder, Dock.Top);
        root.Children.Add(toolbarBorder);
        root.Children.Add(content);
        this.Root = root;

        this.refresh = new DispatcherTimer(TimeSpan.FromSeconds(60), DispatcherPriority.Background, (_, _) => this.Load(), Dispatcher.CurrentDispatcher);
        this.refresh.Stop();
    }

    public FrameworkElement Root { get; }

    private WorkloadWindow Window => this.windows.SelectedItem is ComboBoxItem { Tag: WorkloadWindow window } ? window : Workload.DefaultWindow;

    public void ShowFixture(MonitorFixtureView view) =>
        this.windows.SelectedIndex = Workload.Windows.ToList().IndexOf(view.WorkloadWindow);

    /// <summary>Whether the page is on screen; it queries the broker only then.</summary>
    public void SetVisible(bool visible)
    {
        if (visible == this.visible)
        {
            return;
        }
        this.visible = visible;
        if (visible)
        {
            this.Load();
        }
        else
        {
            this.refresh.Stop();
        }
    }

    public void Update(MonitorState state)
    {
        this.state = state;
        if (state.IsLive && !this.wasLive)
        {
            this.Load();
        }
        this.wasLive = state.IsLive;
        this.Show();
    }

    private async void Load()
    {
        if (!this.live || !this.visible || this.state is not { IsLive: true })
        {
            return;
        }
        this.refresh.Stop();
        this.refresh.Start();
        try
        {
            await this.session.LoadAnalyticsAsync(this.Window, CancellationToken.None);
        }
        catch (OperationCanceledException)
        {
        }
    }

    private void Show()
    {
        if (this.state is not { } state)
        {
            return;
        }
        var window = this.Window;
        var key = (state.Analytics, state.AnalyticsWindow, state.AnalyticsLoad, state.AnalyticsError, state.Status?.Capacity, window);
        if (Equals(key, this.shownKey))
        {
            return;
        }
        this.shownKey = key;
        var page = Workload.Build(state, window);
        this.bucketTitle.Text = $"· {Workload.BucketTitle(window)}";
        MainWindow.SetText(this.range, page.Range is { } range ? $" · {range}" : null);
        this.messagePanel.Visibility = page.Message is null ? Visibility.Collapsed : Visibility.Visible;
        this.body.Visibility = page.Message is null ? Visibility.Visible : Visibility.Collapsed;
        if (page.Message is { } text)
        {
            this.message.Text = text;
            this.messageGlyph.Text = state.AnalyticsLoad == AnalyticsLoad.Unsupported ? "\uE7BA" : "\uE9D2";
            return;
        }
        this.ShowCharts(page);
        this.notes.Children.Clear();
        foreach (var note in page.Notes)
        {
            this.notes.Children.Add(new TextBlock { Text = note, Foreground = MainWindow.Secondary, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 1, 0, 1) });
        }
        this.ShowInspector(page);
    }

    private void ShowCharts(Workload.Page page)
    {
        var labels = page.Buckets.Select(bucket => bucket.Label).ToArray();
        this.jobs.Set(
            labels,
            [
                new Chart.Bars("Started", MainWindow.Blue, [.. page.Buckets.Select(bucket => (double)bucket.Started)]),
                new Chart.Bars("Finished", MainWindow.Green, [.. page.Buckets.Select(bucket => (double)bucket.Finished)]),
            ],
            [],
            null);
        this.concurrencyTitle.Text = page.Capacity is { } capacity ? $"Concurrency · capacity {capacity}" : "Concurrency";
        this.concurrency.Set(
            labels,
            [new Chart.Bars("Peak running jobs", MainWindow.Tint(MainWindow.Blue, 0.55), [.. page.Buckets.Select(bucket => (double)bucket.ActivePeak)])],
            [new Chart.Line("Average occupied units", MainWindow.Orange, [.. page.Buckets.Select(bucket => (double?)bucket.Occupied)])],
            page.Capacity is { } rule ? new Chart.Rule("Capacity", MainWindow.Red, rule) : null);
        this.host.Set(
            labels,
            [],
            [
                new Chart.Line("CPU average", MainWindow.Blue, [.. page.Buckets.Select(bucket => bucket.CpuAverage)]),
                new Chart.Line("CPU peak", Cyan, [.. page.Buckets.Select(bucket => bucket.CpuPeak)]),
                new Chart.Line("Memory in use", Purple, [.. page.Buckets.Select(bucket => bucket.MemoryPercent)]),
            ],
            null);
    }

    private void ShowInspector(Workload.Page page)
    {
        this.inspector.Children.Clear();
        this.inspector.Children.Add(Heading("Highlights"));
        foreach (var line in page.Highlights)
        {
            this.inspector.Children.Add(new TextBlock { Text = line, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 2) });
        }
        this.inspector.Children.Add(Separator());
        this.inspector.Children.Add(Heading("Finished jobs"));
        foreach (var item in page.Summary)
        {
            var header = new DockPanel { Margin = new Thickness(0, 3, 0, 0) };
            if (item.Coverage is { } coverage)
            {
                var caption = new TextBlock { Text = coverage, FontSize = 11, Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Bottom };
                DockPanel.SetDock(caption, Dock.Right);
                header.Children.Add(caption);
            }
            header.Children.Add(new TextBlock { Text = item.Label, Foreground = MainWindow.Secondary });
            this.inspector.Children.Add(header);
            this.inspector.Children.Add(new TextBlock
            {
                Text = item.Value,
                TextWrapping = TextWrapping.Wrap,
                Foreground = item.Value == "not recorded" ? MainWindow.Secondary : SystemColors.ControlTextBrush,
            });
        }
        if (page.Outcomes.Count == 0)
        {
            return;
        }
        this.inspector.Children.Add(Separator());
        this.inspector.Children.Add(Heading("By outcome"));
        foreach (var row in page.Outcomes)
        {
            var header = new DockPanel { Margin = new Thickness(0, 3, 0, 0) };
            var count = new TextBlock { Text = row.Count.ToString(CultureInfo.InvariantCulture) };
            DockPanel.SetDock(count, Dock.Right);
            header.Children.Add(count);
            header.Children.Add(new TextBlock { Text = row.Title });
            this.inspector.Children.Add(header);
            this.inspector.Children.Add(new TextBlock
            {
                Text = $"{row.Elapsed} · {row.Cpu}",
                FontSize = 11,
                Foreground = MainWindow.Secondary,
                TextWrapping = TextWrapping.Wrap,
            });
        }
    }

    private static TextBlock Title(string text) => new() { Text = text, FontWeight = FontWeights.SemiBold, FontSize = 14 };

    private static TextBlock Heading(string text) => new() { Text = text, FontWeight = FontWeights.SemiBold, FontSize = 14, Margin = new Thickness(0, 0, 0, 4) };

    private static Border Separator() => new() { Height = 1, Background = MainWindow.Rule, Margin = new Thickness(0, 10, 0, 8) };

    /// <summary>
    /// A bucketed chart: grouped bars and lines over the same category axis,
    /// with an optional dashed rule (named by the chart title) and a legend. Lines break at buckets
    /// without a value, so a gap is not drawn as a line between neighbours.
    /// </summary>
    private sealed class Chart : FrameworkElement
    {
        private const double Left = 40;
        private const double Top = 18;
        private const double Bottom = 18;
        private const double Right = 6;
        private static readonly Typeface Face = new("Segoe UI");
        private static readonly Pen Grid = new(MainWindow.Rule, 1);

        private string[] labels = [];
        private Bars[] bars = [];
        private Line[] lines = [];
        private Rule? rule;

        public double? FixedMax { get; init; }

        public bool Percent { get; init; }

        public void Set(string[] labels, Bars[] bars, Line[] lines, Rule? rule)
        {
            this.labels = labels;
            this.bars = bars;
            this.lines = lines;
            this.rule = rule;
            this.InvalidateVisual();
        }

        protected override Size MeasureOverride(Size availableSize) => new(0, 90);

        protected override void OnRender(DrawingContext context)
        {
            var width = this.ActualWidth;
            var height = this.ActualHeight;
            var plot = new Rect(Left, Top, Math.Max(0, width - Left - Right), Math.Max(0, height - Top - Bottom));
            var dip = VisualTreeHelper.GetDpi(this).PixelsPerDip;
            var max = this.FixedMax ?? Nice(Math.Max(
                this.rule?.Value ?? 0,
                this.bars.SelectMany(series => series.Values).Concat(this.lines.SelectMany(series => series.Values.OfType<double>())).DefaultIfEmpty(0).Max()));
            double Y(double value) => plot.Bottom - (Math.Clamp(value, 0, max) / max * plot.Height);

            foreach (var tick in new[] { 0, max / 2, max })
            {
                var y = Math.Round(Y(tick)) + 0.5;
                context.DrawLine(Grid, new Point(plot.Left, y), new Point(plot.Right, y));
                var text = this.Text(this.Percent ? $"{tick:0}%" : tick.ToString("0.#", CultureInfo.InvariantCulture), dip);
                context.DrawText(text, new Point(plot.Left - text.Width - 5, y - (text.Height / 2)));
            }

            var count = this.labels.Length;
            if (count > 0)
            {
                var slot = plot.Width / count;
                var group = slot * 0.75;
                var barWidth = this.bars.Length == 0 ? 0 : group / this.bars.Length;
                for (var series = 0; series < this.bars.Length; series++)
                {
                    for (var index = 0; index < count; index++)
                    {
                        var value = this.bars[series].Values[index];
                        if (value <= 0)
                        {
                            continue;
                        }
                        var x = plot.Left + (index * slot) + ((slot - group) / 2) + (series * barWidth);
                        var y = Y(value);
                        context.DrawRectangle(this.bars[series].Brush, null, new Rect(x, y, Math.Max(1, barWidth - 1), plot.Bottom - y));
                    }
                }
                foreach (var line in this.lines)
                {
                    var pen = new Pen(line.Brush, 1.6) { LineJoin = PenLineJoin.Round };
                    Point? previous = null;
                    for (var index = 0; index < count; index++)
                    {
                        if (line.Values[index] is not { } value)
                        {
                            previous = null;
                            continue;
                        }
                        var point = new Point(plot.Left + ((index + 0.5) * slot), Y(value));
                        if (previous is { } from)
                        {
                            context.DrawLine(pen, from, point);
                        }
                        context.DrawEllipse(line.Brush, null, point, 1.8, 1.8);
                        previous = point;
                    }
                }
                var step = Math.Max(1, (int)Math.Ceiling(count / 8.0));
                for (var index = 0; index < count; index += step)
                {
                    var text = this.Text(this.labels[index], dip);
                    var x = plot.Left + ((index + 0.5) * slot);
                    context.DrawLine(Grid, new Point(x, plot.Bottom), new Point(x, plot.Bottom + 3));
                    context.DrawText(text, new Point(Math.Min(x, Math.Max(0, width - text.Width)), plot.Bottom + 3));
                }
            }
            if (this.rule is { } capacity)
            {
                var y = Math.Round(Y(capacity.Value)) + 0.5;
                var pen = new Pen(capacity.Brush, 1) { DashStyle = new DashStyle([4, 3], 0) };
                context.DrawLine(pen, new Point(plot.Left, y), new Point(plot.Right, y));
            }

            var legend = new List<(string Name, SolidColorBrush Brush, bool Bar)>();
            legend.AddRange(this.bars.Select(series => (series.Name, series.Brush, true)));
            legend.AddRange(this.lines.Select(series => (series.Name, series.Brush, false)));
            legend.Reverse();
            var right = width - Right;
            foreach (var (name, brush, bar) in legend)
            {
                var text = this.Text(name, dip);
                right -= text.Width;
                context.DrawText(text, new Point(right, 0));
                right -= 12;
                if (bar)
                {
                    context.DrawRectangle(brush, null, new Rect(right, (text.Height / 2) - 4, 8, 8));
                }
                else
                {
                    context.DrawLine(new Pen(brush, 2), new Point(right - 2, text.Height / 2), new Point(right + 9, text.Height / 2));
                }
                right -= 14;
            }
        }

        /// <summary>A round axis maximum at or above <paramref name="value"/>.</summary>
        private static double Nice(double value)
        {
            if (value <= 0)
            {
                return 1;
            }
            var magnitude = Math.Pow(10, Math.Floor(Math.Log10(value)));
            foreach (var factor in new[] { 1, 2, 2.5, 5, 10 })
            {
                if (value <= factor * magnitude)
                {
                    return factor * magnitude;
                }
            }
            return 10 * magnitude;
        }

        private FormattedText Text(string text, double dip) =>
            new(text, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight, Face, 11, MainWindow.Secondary, dip);

        internal sealed record Bars(string Name, SolidColorBrush Brush, double[] Values);

        internal sealed record Line(string Name, SolidColorBrush Brush, double?[] Values);

        internal sealed record Rule(string Name, SolidColorBrush Brush, double Value);
    }
}
