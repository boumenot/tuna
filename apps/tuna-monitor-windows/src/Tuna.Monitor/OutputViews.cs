using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;

namespace Tuna.Monitor;

/// <summary>
/// The selected finished job's Job context and Output blocks and the
/// full-output viewer (C20 in docs/design/monitor/README.md).
/// </summary>
internal static class OutputViews
{
    private const double ElapsedWidth = 96;
    private const double BadgeWidth = 22;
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

    public static FrameworkElement Panel(OutputPanel panel, Action show)
    {
        var block = new StackPanel { Margin = new Thickness(0, 6, 0, 4) };
        var title = new DockPanel { Margin = new Thickness(0, 0, 0, 3) };
        if (panel.Subtitle is { } subtitle)
        {
            var caption = new TextBlock { Text = subtitle, Foreground = MainWindow.Secondary, FontSize = 11, VerticalAlignment = VerticalAlignment.Bottom };
            DockPanel.SetDock(caption, Dock.Right);
            title.Children.Add(caption);
        }
        title.Children.Add(new TextBlock { Text = "Output", FontWeight = FontWeights.SemiBold });
        block.Children.Add(title);
        if (panel.Lines.Count > 0)
        {
            var lines = new StackPanel { Margin = new Thickness(4) };
            foreach (var line in panel.Lines)
            {
                lines.Children.Add(Line(line, timestamps: false));
            }
            var scroller = new ScrollViewer
            {
                Content = lines,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            };
            AutomationProperties.SetName(scroller, panel.Subtitle ?? "Output");
            block.Children.Add(Box(scroller));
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
        if (panel.Button is { } button)
        {
            var action = new Button
            {
                Content = button,
                IsEnabled = panel.Enabled,
                HorizontalAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(8, 2, 8, 2),
                Margin = new Thickness(0, 4, 0, 4),
            };
            action.Click += (_, _) => show();
            block.Children.Add(action);
        }
        if (panel.Note is { } note)
        {
            block.Children.Add(new TextBlock { Text = note, Foreground = MainWindow.Secondary, FontSize = 11, TextWrapping = TextWrapping.Wrap });
        }
        return block;
    }

    /// <summary>
    /// One output line: an optional elapsed column, the <c>err</c> badge and
    /// the unwrapped text. Escape sequences are shown as received.
    /// </summary>
    public static FrameworkElement Line(OutputText line, bool timestamps)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Background = line.Stderr ? MainWindow.Tint(MainWindow.Red, 0.08) : Brushes.Transparent };
        TextElement(row);
        if (timestamps)
        {
            row.Children.Add(new TextBlock { Text = line.Elapsed, Foreground = MainWindow.Secondary, Width = ElapsedWidth, TextAlignment = TextAlignment.Right, Margin = new Thickness(0, 0, 6, 0) });
        }
        row.Children.Add(new TextBlock
        {
            Text = line.Stderr ? "err" : string.Empty,
            Foreground = MainWindow.Red,
            FontSize = 9,
            FontWeight = FontWeights.SemiBold,
            Width = BadgeWidth,
            VerticalAlignment = VerticalAlignment.Center,
        });
        row.Children.Add(new TextBlock { Text = line.Text, TextWrapping = TextWrapping.NoWrap });
        return row;
    }

    private static void TextElement(Panel row)
    {
        TextBlock.SetFontFamily(row, MainWindow.Mono);
        TextBlock.SetFontSize(row, 11);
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
/// The full-output viewer: header, stream filter, timestamps toggle, the
/// retained lines with the skipped marker, and the status and receive note.
/// </summary>
internal sealed class OutputViewer
{
    private readonly Job job;
    private readonly StackPanel rows = new() { Margin = new Thickness(4) };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap };
    private readonly Dictionary<OutputFilter, ToggleButton> filters = [];
    private readonly CheckBox timestamps = new() { Content = "Timestamps", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(12, 0, 0, 0) };
    private FullOutput? full;
    private OutputFilter filter;

    public OutputViewer(Job job, string command, string? reason, OutputFilter filter, bool timestamps, Action close)
    {
        this.job = job;
        this.filter = filter;
        this.timestamps.IsChecked = timestamps;
        this.timestamps.Checked += (_, _) => this.ShowRows();
        this.timestamps.Unchecked += (_, _) => this.ShowRows();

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
        foreach (var option in new[] { OutputFilter.All, OutputFilter.Stdout, OutputFilter.Stderr })
        {
            var toggle = new ToggleButton { Content = JobOutput.Title(option), Padding = new Thickness(10, 2, 10, 2), MinWidth = 64 };
            toggle.Click += (_, _) =>
            {
                this.filter = option;
                this.ShowRows();
            };
            this.filters[option] = toggle;
            controls.Children.Add(toggle);
        }
        AutomationProperties.SetName(controls, "Streams");
        controls.Children.Add(this.timestamps);

        var scroller = new ScrollViewer
        {
            Content = this.rows,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        };
        AutomationProperties.SetName(scroller, "Retained output");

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
        root.Children.Add(OutputViews.Box(scroller));
        this.Root = root;
        this.rows.Children.Add(new TextBlock { Text = "Loading output…", Foreground = MainWindow.Secondary });
        this.ShowFilters();
    }

    public DockPanel Root { get; }

    public void Show(FullOutput full)
    {
        this.full = full;
        if (!JobOutput.StreamAvailable(full.Summary, this.filter))
        {
            this.filter = OutputFilter.All;
        }
        this.status.Text = full.Summary is { } summary
            ? string.Join(" · ", JobOutput.Status(summary, this.job.State == JobState.Finished))
            : string.Empty;
        this.ShowRows();
    }

    public void ShowError(string message)
    {
        this.rows.Children.Clear();
        this.rows.Children.Add(new TextBlock { Text = $"Output unavailable: {message}", Foreground = MainWindow.Red, TextWrapping = TextWrapping.Wrap });
    }

    private void ShowFilters()
    {
        foreach (var (option, toggle) in this.filters)
        {
            toggle.IsChecked = option == this.filter;
            toggle.IsEnabled = this.full is null ? option == OutputFilter.All : JobOutput.StreamAvailable(this.full.Summary, option);
        }
    }

    private void ShowRows()
    {
        this.ShowFilters();
        if (this.full is not { } full)
        {
            return;
        }
        this.rows.Children.Clear();
        bool timestamps = this.timestamps.IsChecked == true;
        foreach (var row in JobOutput.Rows(full, this.filter))
        {
            if (row.Line is { } line)
            {
                this.rows.Children.Add(OutputViews.Line(line, timestamps));
            }
            else
            {
                this.rows.Children.Add(new Border
                {
                    Background = MainWindow.Tint(MainWindow.Secondary, 0.12),
                    Padding = new Thickness(0, 4, 0, 4),
                    Child = new TextBlock
                    {
                        Text = row.Skipped,
                        FontFamily = MainWindow.Mono,
                        FontSize = 11,
                        Foreground = MainWindow.Secondary,
                        HorizontalAlignment = HorizontalAlignment.Center,
                    },
                });
            }
        }
    }
}

/// <summary>The full-output viewer as an owned window centred on the monitor.</summary>
internal sealed class OutputWindow : Window
{
    private readonly CancellationTokenSource cancel = new();

    public OutputWindow(Window owner, MonitorSession session, Job job, string command, string? reason)
    {
        this.Owner = owner;
        this.WindowStartupLocation = WindowStartupLocation.CenterOwner;
        this.Width = 900;
        this.Height = 640;
        this.MinWidth = 600;
        this.MinHeight = 400;
        this.Title = $"Output · {command}";
        var viewer = new OutputViewer(job, command, reason, OutputFilter.All, timestamps: false, this.Close);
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
