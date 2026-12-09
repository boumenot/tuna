using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace Tuna.Monitor;

/// <summary>
/// The selected finished job's Job context and Output blocks and the
/// full-output viewer (C20 in docs/design/monitor/README.md).
/// </summary>
internal static class OutputViews
{
    private static readonly string[] MonospacedLabels = ["Cwd", "Branch", "Agent session", "Commit"];

    public static FrameworkElement? Context(IReadOnlyList<ContextItem> items)
    {
        if (items.Count == 0)
        {
            return null;
        }
        var panel = new StackPanel { Margin = new Thickness(0, 6, 0, 4) };
        panel.Children.Add(new TextBlock { Text = "Job context", FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 3) });
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (int index = 0; index < items.Count; index++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var label = new TextBlock { Text = items[index].Label, Foreground = MainWindow.Secondary, Margin = new Thickness(0, 1, 8, 1) };
            var value = new TextBox
            {
                Text = items[index].Value,
                IsReadOnly = true,
                BorderThickness = new Thickness(0),
                Background = Brushes.Transparent,
                Padding = new Thickness(0),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 1, 0, 1),
            };
            if (MonospacedLabels.Contains(items[index].Label))
            {
                value.FontFamily = MainWindow.Mono;
            }
            AutomationProperties.SetName(value, items[index].Label);
            Grid.SetRow(label, index);
            Grid.SetRow(value, index);
            Grid.SetColumn(value, 1);
            grid.Children.Add(label);
            grid.Children.Add(value);
        }
        panel.Children.Add(grid);
        return panel;
    }

    public static FrameworkElement Panel(OutputPanel panel, OutputPreferences preferences, Action show)
    {
        var block = new StackPanel { Margin = new Thickness(0, 6, 0, 4) };
        var title = new DockPanel { Margin = new Thickness(0, 0, 0, 3) };
        if (panel.Subtitle is { } subtitle)
        {
            var caption = new TextBlock { Text = subtitle, Foreground = MainWindow.Secondary, FontSize = 11, VerticalAlignment = VerticalAlignment.Bottom };
            DockPanel.SetDock(caption, Dock.Right);
            title.Children.Add(caption);
        }
        title.Children.Add(new TextBlock { Text = panel.Button == "Show retained output" ? "Output · incomplete" : "Output", FontWeight = FontWeights.SemiBold });
        block.Children.Add(title);
        if (panel.Lines.Count > 0)
        {
            block.Children.Add(Controls(preferences, compact: true));
            var text = new OutputTextView(preferences, tail: true, actionTitle: panel.Button, activate: panel.Enabled ? show : null);
            void Refresh()
            {
                text.ShowRows(panel.Lines.Select(line => new OutputRow(line, null)).ToArray());
            }
            Refresh();
            block.Loaded += (_, _) => { preferences.Changed += Refresh; Refresh(); };
            block.Unloaded += (_, _) => preferences.Changed -= Refresh;
            block.Children.Add(Box(new AdornerDecorator { Child = text }));
        }
        for (int index = 0; index < panel.Status.Count; index++)
        {
            block.Children.Add(new TextBlock
            {
                Text = panel.Status[index],
                FontWeight = index == 0 ? FontWeights.SemiBold : FontWeights.Normal,
                Foreground = index == 0 ? SystemColors.ControlTextBrush : MainWindow.Secondary,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, index == 0 ? 4 : 0, 0, 1),
            });
        }
        if (panel.Note is { } note)
        {
            block.Children.Add(new TextBlock { Text = note, Foreground = MainWindow.Secondary, FontSize = 11, TextWrapping = TextWrapping.Wrap });
        }
        return block;
    }

    public static FrameworkElement Controls(OutputPreferences preferences, bool compact = false)
    {
        var controls = new StackPanel { Orientation = compact ? Orientation.Vertical : Orientation.Horizontal, Margin = new Thickness(0, 2, 0, 4) };
        var time = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, compact ? 4 : 0) };
        time.Children.Add(new TextBlock { Text = "Time", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 4, 0) });
        var mode = new ComboBox { MinWidth = 72, ItemsSource = Enum.GetValues<OutputTimestampMode>().Select(value => JobOutput.Title(value)).ToArray() };
        var wrap = new CheckBox { Content = "Wrap lines", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(compact ? 0 : 10, 0, 0, 0) };
        var colors = new CheckBox
        {
            Content = "Colors",
            ToolTip = "Render ANSI colors and text styles. Copying is always plain text.",
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(10, 0, 0, 0),
        };
        AutomationProperties.SetName(mode, "Time");
        bool refreshing = false;
        void Refresh()
        {
            refreshing = true;
            mode.SelectedIndex = (int)preferences.TimestampMode;
            wrap.IsChecked = preferences.WrapLines;
            colors.IsChecked = preferences.Colors;
            refreshing = false;
        }
        Refresh();
        mode.SelectionChanged += (_, _) => { if (!refreshing && mode.SelectedIndex >= 0) { preferences.TimestampMode = (OutputTimestampMode)mode.SelectedIndex; } };
        wrap.Checked += (_, _) => { if (!refreshing) { preferences.WrapLines = true; } };
        wrap.Unchecked += (_, _) => { if (!refreshing) { preferences.WrapLines = false; } };
        colors.Checked += (_, _) => { if (!refreshing) { preferences.Colors = true; } };
        colors.Unchecked += (_, _) => { if (!refreshing) { preferences.Colors = false; } };
        controls.Loaded += (_, _) => { preferences.Changed += Refresh; Refresh(); };
        controls.Unloaded += (_, _) => preferences.Changed -= Refresh;
        time.Children.Add(mode);
        controls.Children.Add(time);
        var options = new StackPanel { Orientation = Orientation.Horizontal };
        options.Children.Add(wrap);
        options.Children.Add(colors);
        controls.Children.Add(options);
        return controls;
    }

    internal static Border Box(UIElement content) => new()
    {
        Background = MainWindow.Tint(MainWindow.Secondary, 0.06),
        BorderBrush = MainWindow.Rule,
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(4),
        Child = content,
    };
}

/// <summary>
/// The full-output viewer: header, stream filter, time and wrap controls, the
/// retained lines with the skipped marker, and the status and receive note.
/// </summary>
internal sealed class OutputViewer
{
    private readonly Job job;
    private readonly OutputTextView rows;
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap };
    private readonly Dictionary<OutputFilter, ComboBoxItem> filters = [];
    private readonly ComboBox streams = new() { MinWidth = 72, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
    private FullOutput? full;
    private OutputFilter filter;

    public OutputViewer(Job job, string command, string? reason, OutputFilter filter, OutputPreferences preferences, Action close)
    {
        this.job = job;
        this.filter = filter;
        this.rows = new OutputTextView(preferences);

        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };
        var back = new Button { Content = "Back to selected job", Padding = new Thickness(8, 2, 8, 2), VerticalAlignment = VerticalAlignment.Top, IsCancel = true };
        back.Click += (_, _) => close();
        DockPanel.SetDock(back, Dock.Right);
        header.Children.Add(back);
        var titles = new StackPanel();
        titles.Children.Add(new TextBlock
        {
            Text = string.Join(" · ", new[] { command, reason }.OfType<string>()),
            FontFamily = MainWindow.Mono,
            FontWeight = FontWeights.SemiBold,
            FontSize = 14,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        titles.Children.Add(new TextBlock
        {
            Text = string.Join(" · ", new[] { job.JobId, WorklogReference.From(job)?.QualifiedLabel }.OfType<string>()),
            FontFamily = MainWindow.Mono,
            Foreground = MainWindow.Secondary,
        });
        header.Children.Add(titles);

        var controls = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 8) };
        controls.Children.Add(new TextBlock { Text = "Streams", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 4, 0) });
        foreach (var option in new[] { OutputFilter.All, OutputFilter.Stdout, OutputFilter.Stderr })
        {
            var item = new ComboBoxItem { Content = JobOutput.Title(option), Tag = option };
            this.filters[option] = item;
            this.streams.Items.Add(item);
        }
        this.streams.SelectionChanged += (_, _) =>
        {
            if (this.streams.SelectedItem is ComboBoxItem { Tag: OutputFilter selected } && selected != this.filter)
            {
                this.filter = selected;
                this.ShowRows();
            }
        };
        AutomationProperties.SetName(this.streams, "Streams");
        controls.Children.Add(this.streams);
        controls.Children.Add(OutputViews.Controls(preferences));

        var footer = new StackPanel { Margin = new Thickness(0, 8, 0, 0) };
        footer.Children.Add(this.status);
        footer.Children.Add(new TextBlock { Text = JobOutput.ViewerNote, Foreground = MainWindow.Secondary, FontSize = 11, TextWrapping = TextWrapping.Wrap });

        var root = new DockPanel { Margin = new Thickness(12) };
        DockPanel.SetDock(header, Dock.Top);
        DockPanel.SetDock(controls, Dock.Top);
        DockPanel.SetDock(footer, Dock.Bottom);
        root.Children.Add(header);
        root.Children.Add(controls);
        root.Children.Add(footer);
        root.Children.Add(OutputViews.Box(new AdornerDecorator { Child = this.rows }));
        root.Loaded += (_, _) => preferences.Changed += this.ShowRows;
        root.Unloaded += (_, _) => preferences.Changed -= this.ShowRows;
        this.Root = root;
        this.rows.ShowRows([new OutputRow(null, "Loading output…")]);
        this.ShowFilters();
    }

    public DockPanel Root { get; }

    public void Show(FullOutput full)
    {
        this.full = full;
        this.filter = JobOutput.AvailableFilter(full.Summary, this.filter);
        this.status.Text = full.Summary is { } summary
            ? string.Join(" · ", JobOutput.Status(summary, this.job.State == JobState.Finished))
            : string.Empty;
        this.ShowRows();
    }

    public void ShowError(string message)
    {
        this.rows.ShowRows([new OutputRow(null, $"Output unavailable: {message}")]);
    }

    private void ShowFilters()
    {
        foreach (var (option, item) in this.filters)
        {
            item.IsEnabled = this.full is null ? option == OutputFilter.All : JobOutput.StreamAvailable(this.full.Summary, option);
        }
        this.streams.SelectedItem = this.filters[this.filter];
    }

    private void ShowRows()
    {
        this.ShowFilters();
        if (this.full is not { } full)
        {
            return;
        }
        this.rows.ShowRows(JobOutput.Rows(full, this.filter));
    }
}

/// <summary>The full-output viewer as an owned window centred on the monitor.</summary>
internal sealed class OutputWindow : Window
{
    private readonly CancellationTokenSource cancel = new();

    public OutputWindow(Window owner, MonitorSession session, Job job, string command, string? reason, OutputPreferences preferences)
    {
        this.Owner = owner;
        this.WindowStartupLocation = WindowStartupLocation.CenterOwner;
        this.Width = 900;
        this.Height = 640;
        this.MinWidth = 600;
        this.MinHeight = 400;
        this.Title = $"Output · {command}";
        var viewer = new OutputViewer(job, command, reason, OutputFilter.All, preferences, this.Close);
        this.Content = viewer.Root;
        this.Closed += (_, _) =>
        {
            this.cancel.Cancel();
            this.cancel.Dispose();
        };
        this.Loaded += async (_, _) =>
        {
            try
            {
                var full = await session.FullOutputAsync(job.JobId, this.cancel.Token).ConfigureAwait(true);
                viewer.Show(full);
            }
            catch (OperationCanceledException)
            {
            }
            catch (Exception error)
            {
                viewer.ShowError(BrokerFailure.From(error).ToString());
            }
        };
    }
}
