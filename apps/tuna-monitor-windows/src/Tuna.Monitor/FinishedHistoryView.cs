using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace Tuna.Monitor;

/// <summary>
/// The Recently finished page (docs/design/monitor/README.md): window size,
/// outcome ribbon, outcome tabs, the worklog outcome matrix, the finished
/// table, the window summary and the selected job.
/// </summary>
internal sealed class FinishedHistoryView
{
    private const double TimeWidth = 64;
    private const double MarkerWidth = 28;
    private const double OutcomeWidth = 84;
    private const double BarWidth = 60;
    private const double ElapsedWidth = 86;
    private static readonly FinishedOutcome[] Outcomes = [FinishedOutcome.Succeeded, FinishedOutcome.Failed, FinishedOutcome.Cancelled, FinishedOutcome.Unknown];
    private static readonly SolidColorBrush Selection = MainWindow.Tint(MainWindow.Blue, 0.15);

    private readonly MonitorSession session;
    private readonly string home;
    private readonly bool live;
    private readonly ComboBox limit = new() { Width = 65, Margin = new Thickness(6, 0, 6, 0) };
    private readonly TextBlock retained = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock historyStatus = new() { Foreground = MainWindow.Orange, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(12, 0, 12, 6) };
    private readonly StackPanel ribbon = new() { Orientation = Orientation.Horizontal };
    private readonly TextBlock ribbonEmpty = new() { Text = "No retained outcomes", Foreground = MainWindow.Secondary };
    private readonly StackPanel tabs = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 7, 12, 7) };
    private readonly Expander matrix = new() { Margin = new Thickness(12, 6, 12, 6) };
    private readonly DockPanel worklogBar = new() { Margin = new Thickness(12, 5, 12, 5) };
    private readonly TextBlock worklogLabel = new() { TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border worklogRule;
    private readonly TextBlock commandHeader = Caption(string.Empty);
    private readonly StackPanel rows = new();
    private readonly StackPanel summary = new() { Margin = new Thickness(12) };
    private readonly StackPanel selected = new();
    private readonly TextBlock selectedEmpty = new() { Foreground = MainWindow.Secondary, TextWrapping = TextWrapping.Wrap };
    private readonly Dictionary<string, Button> buttons = new(StringComparer.Ordinal);
    private MonitorState? state;
    private FinishedHistory history = FinishedHistory.Create([]);
    private FinishedHistoryFilter filter;
    private bool filterByWorklog;
    private FinishedWorklogKey? worklog;
    private string? selectedJobId;
    private string? ribbonKey;
    private string? tabsKey;
    private string? matrixKey;
    private string? rowsKey;
    private string? summaryKey;
    private string? selectedKey;
    private string? outputRequested;
    private readonly ScrollViewer inspectorScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private FrameworkElement? outputPanel;
    private bool revealOutput;
    private readonly OutputPreferences outputPreferences;

    public FinishedHistoryView(MonitorSession session, string home, bool live, OutputPreferences outputPreferences)
    {
        this.session = session;
        this.home = home;
        this.live = live;
        this.outputPreferences = outputPreferences;
        this.limit.ItemsSource = FinishedHistory.AvailableLimits;
        this.limit.SelectedItem = FinishedHistory.DefaultLimit;
        this.limit.SelectionChanged += (_, _) => this.Refresh();
        AutomationProperties.SetName(this.limit, "Finished job window");

        var top = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 8, 12, 8) };
        top.Children.Add(new TextBlock { Text = "Last", VerticalAlignment = VerticalAlignment.Center });
        top.Children.Add(this.limit);
        top.Children.Add(this.retained);

        var ribbonHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 4) };
        var order = Caption("Newest → oldest");
        DockPanel.SetDock(order, Dock.Right);
        ribbonHeader.Children.Add(order);
        ribbonHeader.Children.Add(Caption("Outcome ribbon · full window"));
        var ribbonPanel = new StackPanel { Margin = new Thickness(12, 7, 12, 7) };
        ribbonPanel.Children.Add(ribbonHeader);
        ribbonPanel.Children.Add(new ScrollViewer
        {
            Content = this.ribbon,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        });
        ribbonPanel.Children.Add(this.ribbonEmpty);

        var allWorklogs = new Button { Content = "All worklogs", Padding = new Thickness(8, 1, 8, 1) };
        allWorklogs.Click += (_, _) => this.SetWorklog(false, null);
        DockPanel.SetDock(allWorklogs, Dock.Right);
        this.worklogBar.Children.Add(allWorklogs);
        this.worklogBar.Children.Add(this.worklogLabel);
        this.worklogRule = Ruled(this.worklogBar);

        var header = Columns(
            Caption("Finished"),
            new FrameworkElement(),
            this.commandHeader,
            Caption("Outcome"),
            new FrameworkElement(),
            Caption("Elapsed"));
        ((TextBlock)header.Children[5]).TextAlignment = TextAlignment.Right;

        var main = new DockPanel();
        foreach (var section in new FrameworkElement[]
        {
            Ruled(ribbonPanel),
            Ruled(this.tabs),
            Ruled(this.matrix),
            this.worklogRule,
            Ruled(new Border { Background = MainWindow.Panel, Padding = new Thickness(12, 4, 12, 4), Child = header }),
        })
        {
            DockPanel.SetDock(section, Dock.Top);
            main.Children.Add(section);
        }
        var list = new ScrollViewer { Content = this.rows, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        list.PreviewKeyDown += this.OnKey;
        main.Children.Add(list);

        var selectedPanel = new StackPanel { Margin = new Thickness(12) };
        selectedPanel.Children.Add(new TextBlock { Text = "Selected job", FontWeight = FontWeights.SemiBold, FontSize = 14, Margin = new Thickness(0, 0, 0, 6) });
        selectedPanel.Children.Add(this.selectedEmpty);
        selectedPanel.Children.Add(this.selected);
        var inspector = new DockPanel();
        var summaryBorder = Ruled(this.summary);
        DockPanel.SetDock(summaryBorder, Dock.Top);
        inspector.Children.Add(summaryBorder);
        this.inspectorScroll.Content = selectedPanel;
        this.inspectorScroll.LayoutUpdated += (_, _) => this.RevealOutput();
        inspector.Children.Add(this.inspectorScroll);
        var inspectorBorder = new Border
        {
            Width = 290,
            Background = MainWindow.Panel,
            BorderBrush = MainWindow.Rule,
            BorderThickness = new Thickness(1, 0, 0, 0),
            Child = inspector,
        };

        var body = new DockPanel();
        DockPanel.SetDock(inspectorBorder, Dock.Right);
        body.Children.Add(inspectorBorder);
        body.Children.Add(main);

        var footer = new Border
        {
            BorderBrush = MainWindow.Rule,
            BorderThickness = new Thickness(0, 1, 0, 0),
            Child = new TextBlock
            {
                Text = "Elapsed is root-command wall-clock time, not CPU · — means not recorded.",
                Foreground = MainWindow.Secondary,
                Margin = new Thickness(12, 6, 12, 6),
            },
        };

        var layout = new DockPanel();
        var topBorder = new StackPanel();
        topBorder.Children.Add(top);
        topBorder.Children.Add(this.historyStatus);
        var topRuled = Ruled(topBorder);
        DockPanel.SetDock(topRuled, Dock.Top);
        DockPanel.SetDock(footer, Dock.Bottom);
        layout.Children.Add(topRuled);
        layout.Children.Add(footer);
        layout.Children.Add(body);
        this.Root = layout;
    }

    public DockPanel Root { get; }

    /// <summary>Shows a fixture's outcome filter, window, selection and matrix.</summary>
    public void ShowFixture(MonitorFixtureView view)
    {
        this.filter = view.Outcome switch
        {
            null => FinishedHistoryFilter.All,
            FinishedOutcome.Succeeded => FinishedHistoryFilter.Succeeded,
            FinishedOutcome.Failed => FinishedHistoryFilter.Failed,
            FinishedOutcome.Cancelled => FinishedHistoryFilter.Cancelled,
            _ => FinishedHistoryFilter.Unknown,
        };
        this.limit.SelectedItem = view.FinishedLimit;
        this.selectedJobId = view.SelectedJobId;
        this.matrix.IsExpanded = view.WorklogExpanded;
        this.revealOutput = view.RevealOutput;
    }

    public void Update(MonitorState state)
    {
        this.state = state;
        this.Refresh();
    }

    private void Refresh()
    {
        if (this.state is not { } state)
        {
            return;
        }
        var limit = this.limit.SelectedItem is int chosen ? chosen : FinishedHistory.DefaultLimit;
        this.history = FinishedHistory.Create(state.Recent, limit);
        if (this.filterByWorklog && !this.history.Groups.Any(group => Equals(group.Key, this.worklog)))
        {
            this.filterByWorklog = false;
            this.worklog = null;
        }
        var visible = this.history.Filter(this.filter, this.filterByWorklog, this.worklog);
        var selected = visible.FirstOrDefault(entry => entry.Job.JobId == this.selectedJobId) ?? visible.FirstOrDefault();
        this.selectedJobId = selected?.Job.JobId;

        this.retained.Text = $"jobs · {this.history.Summary.Total} retained";
        MainWindow.SetText(this.historyStatus, HistoryStatus(state) is { } status ? $"⚠ {status}" : null);
        this.ShowRibbon(visible, selected);
        this.ShowTabs();
        this.ShowMatrix();
        this.worklogRule.Visibility = this.filterByWorklog ? Visibility.Visible : Visibility.Collapsed;
        this.worklogLabel.Text = this.filterByWorklog ? FinishedWorklogKey.DisplayLabel(this.worklog, this.home) : "";
        this.commandHeader.Text = $"Command · {visible.Count}/{this.history.Summary.Total}";
        this.ShowRows(visible, selected);
        this.ShowSummary();
        this.ShowSelected(state, selected);
    }

    private static string? HistoryStatus(MonitorState state) => state.RecentLoad switch
    {
        RecentHistoryLoad.Loading => "Loading finished history; shown results are not current.",
        RecentHistoryLoad.Unavailable => $"Finished history unavailable: {state.RecentLoadError ?? "request failed"}. Shown results are not current; retrying.",
        _ => state.IsRecentCurrent ? null : "Finished history is catching up or not live; shown results are not current.",
    };

    private void Select(string id)
    {
        this.selectedJobId = id;
        this.Refresh();
        if (this.buttons.TryGetValue(id, out var button))
        {
            button.Focus();
            button.BringIntoView();
        }
    }

    private void SetWorklog(bool enabled, FinishedWorklogKey? worklog)
    {
        this.filterByWorklog = enabled;
        this.worklog = worklog;
        this.Refresh();
    }

    private void OnKey(object sender, KeyEventArgs args)
    {
        if (args.Key is not (Key.Up or Key.Down) || this.state is null)
        {
            return;
        }
        var visible = this.history.Filter(this.filter, this.filterByWorklog, this.worklog);
        if (visible.Count == 0)
        {
            return;
        }
        var current = Math.Max(0, visible.ToList().FindIndex(entry => entry.Job.JobId == this.selectedJobId));
        var next = Math.Clamp(current + (args.Key == Key.Down ? 1 : -1), 0, visible.Count - 1);
        this.Select(visible[next].Job.JobId);
        args.Handled = true;
    }

    // Ribbon, tabs and matrix

    private void ShowRibbon(IReadOnlyList<FinishedHistoryEntry> visible, FinishedHistoryEntry? selected)
    {
        var shown = visible.Select(entry => entry.Job.JobId).ToHashSet(StringComparer.Ordinal);
        var key = $"{selected?.Job.JobId}|{string.Join(",", this.history.Entries.Select(entry => $"{entry.Job.JobId}:{entry.Outcome}:{shown.Contains(entry.Job.JobId)}"))}";
        if (key == this.ribbonKey)
        {
            return;
        }
        this.ribbonKey = key;
        this.ribbon.Children.Clear();
        this.ribbonEmpty.Visibility = this.history.Entries.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var entry in this.history.Entries)
        {
            var color = OutcomeBrush(entry.Outcome);
            var cell = MainWindow.FlatButton(new TextBlock
            {
                Text = Glyph(entry.Outcome),
                FontWeight = FontWeights.Bold,
                Foreground = color,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            cell.Width = 22;
            cell.Height = 22;
            cell.Margin = new Thickness(0, 0, 3, 0);
            cell.Background = MainWindow.Tint(color, 0.12);
            cell.BorderBrush = selected?.Job.JobId == entry.Job.JobId ? MainWindow.Blue : Brushes.Transparent;
            cell.BorderThickness = new Thickness(2);
            cell.Opacity = shown.Contains(entry.Job.JobId) ? 1 : 0.5;
            cell.ToolTip = $"{FinishedHistory.Title(entry.Outcome)}{(entry.Reason is { } reason ? $" · {reason.Reason}" : "")}: {entry.Job.Command}";
            AutomationProperties.SetName(cell, $"{FinishedHistory.Title(entry.Outcome)}, {entry.Job.Command}");
            var id = entry.Job.JobId;
            var hidden = !shown.Contains(id);
            cell.Click += (_, _) =>
            {
                if (hidden)
                {
                    this.filter = FinishedHistoryFilter.All;
                    this.filterByWorklog = false;
                    this.worklog = null;
                }
                this.Select(id);
            };
            this.ribbon.Children.Add(cell);
        }
    }

    private void ShowTabs()
    {
        var summary = this.history.Summary;
        var key = $"{this.filter}|{summary}";
        if (key == this.tabsKey)
        {
            return;
        }
        this.tabsKey = key;
        this.tabs.Children.Clear();
        foreach (var filter in Enum.GetValues<FinishedHistoryFilter>())
        {
            var count = filter switch
            {
                FinishedHistoryFilter.All => summary.Total,
                FinishedHistoryFilter.Failed => summary.Failed,
                FinishedHistoryFilter.Cancelled => summary.Cancelled,
                FinishedHistoryFilter.Unknown => summary.Unknown,
                _ => summary.Succeeded,
            };
            var chosen = filter == this.filter;
            var button = MainWindow.FlatButton(new TextBlock { Text = $"{FinishedHistory.Title(filter)} {count}" });
            button.Background = chosen ? MainWindow.Tint(MainWindow.Blue, 0.16) : MainWindow.Tint(MainWindow.Secondary, 0.06);
            button.BorderBrush = chosen ? MainWindow.Tint(MainWindow.Blue, 0.7) : MainWindow.Tint(MainWindow.Secondary, 0.25);
            button.BorderThickness = new Thickness(1);
            button.Padding = new Thickness(6, 4, 6, 4);
            button.Margin = new Thickness(0, 0, 4, 0);
            button.ToolTip = filter == FinishedHistoryFilter.Cancelled
                ? "Includes signals after a cancellation request; the request does not prove what caused the signal."
                : null;
            AutomationProperties.SetName(button, FinishedHistory.Title(filter));
            AutomationProperties.SetItemStatus(button, chosen ? "Selected" : "");
            var target = filter;
            button.Click += (_, _) =>
            {
                this.filter = target;
                this.Refresh();
            };
            this.tabs.Children.Add(button);
        }
    }

    private void ShowMatrix()
    {
        var key = string.Join(";", this.history.Groups.Select(group => $"{FinishedWorklogKey.DisplayLabel(group.Key, this.home)}|{group.Summary}"));
        if (key == this.matrixKey)
        {
            return;
        }
        this.matrixKey = key;
        var header = new TextBlock();
        header.Inlines.Add(new Run("Worklog outcome matrix"));
        header.Inlines.Add(new Run($" {this.history.Groups.Count} groups · full window") { Foreground = MainWindow.Secondary });
        this.matrix.Header = header;

        var grid = new Grid { Margin = new Thickness(0, 4, 0, 0) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        foreach (var _ in Outcomes)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(44) });
        }
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(50) });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Add(grid, Caption("Worklog"), 0, 0);
        for (var index = 0; index < Outcomes.Length; index++)
        {
            Add(grid, new TextBlock
            {
                Text = Glyph(Outcomes[index]),
                Foreground = OutcomeBrush(Outcomes[index]),
                HorizontalAlignment = HorizontalAlignment.Center,
                ToolTip = FinishedHistory.Title(Outcomes[index]),
            }, 0, index + 1);
        }
        var jobs = Caption("Jobs");
        jobs.HorizontalAlignment = HorizontalAlignment.Center;
        Add(grid, jobs, 0, Outcomes.Length + 1);
        foreach (var group in this.history.Groups)
        {
            var row = grid.RowDefinitions.Count;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var label = FinishedWorklogKey.DisplayLabel(group.Key, this.home);
            Add(grid, new TextBlock { Text = label, TextTrimming = TextTrimming.CharacterEllipsis, ToolTip = label, VerticalAlignment = VerticalAlignment.Center }, row, 0);
            int[] counts = [group.Summary.Succeeded, group.Summary.Failed, group.Summary.Cancelled, group.Summary.Unknown];
            for (var index = 0; index < counts.Length; index++)
            {
                Add(grid, new TextBlock
                {
                    Text = counts[index].ToString(CultureInfo.InvariantCulture),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                }, row, index + 1);
            }
            var button = MainWindow.FlatButton(group.Count.ToString(CultureInfo.InvariantCulture));
            button.Background = MainWindow.Track;
            button.HorizontalContentAlignment = HorizontalAlignment.Center;
            button.MinWidth = 34;
            button.Padding = new Thickness(6, 1, 6, 1);
            button.Margin = new Thickness(0, 1, 0, 1);
            button.HorizontalAlignment = HorizontalAlignment.Center;
            button.ToolTip = $"Show jobs for {label}";
            AutomationProperties.SetName(button, $"Show {group.Count} jobs for {label}");
            var worklog = group.Key;
            button.Click += (_, _) => this.SetWorklog(true, worklog);
            Add(grid, button, row, Outcomes.Length + 1);
        }
        this.matrix.Content = new ScrollViewer { Content = grid, MaxHeight = 150, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };

        static void Add(Grid grid, FrameworkElement element, int row, int column)
        {
            Grid.SetRow(element, row);
            Grid.SetColumn(element, column);
            grid.Children.Add(element);
        }
    }

    // Rows

    private void ShowRows(IReadOnlyList<FinishedHistoryEntry> visible, FinishedHistoryEntry? selected)
    {
        var longest = this.history.Summary.LongestSeconds;
        var key = $"{selected?.Job.JobId}|{longest}|{string.Join(",", visible.Select(entry => $"{entry.Job.JobId}:{entry.Outcome}:{entry.ElapsedSeconds}"))}";
        if (key == this.rowsKey)
        {
            return;
        }
        this.rowsKey = key;
        var focused = this.rows.IsKeyboardFocusWithin;
        this.rows.Children.Clear();
        var ids = visible.Select(entry => entry.Job.JobId).ToHashSet(StringComparer.Ordinal);
        foreach (var stale in this.buttons.Keys.Where(id => !ids.Contains(id)).ToArray())
        {
            this.buttons.Remove(stale);
        }
        if (visible.Count == 0)
        {
            var empty = new StackPanel { Margin = new Thickness(12) };
            var none = this.history.Entries.Count == 0;
            empty.Children.Add(new TextBlock { Text = none ? "No retained finished jobs" : "No matching jobs", FontWeight = FontWeights.SemiBold, FontSize = 14 });
            empty.Children.Add(new TextBlock
            {
                Text = none ? "Finished jobs will appear here." : "Choose another outcome or clear the worklog filter.",
                Foreground = MainWindow.Secondary,
            });
            this.rows.Children.Add(empty);
            return;
        }
        foreach (var entry in visible)
        {
            if (!this.buttons.TryGetValue(entry.Job.JobId, out var button))
            {
                button = MainWindow.FlatButton(null!);
                button.Padding = new Thickness(0);
                var id = entry.Job.JobId;
                button.Click += (_, _) => this.Select(id);
                this.buttons.Add(id, button);
            }
            var chosen = entry.Job.JobId == selected?.Job.JobId;
            button.Content = Row(entry, longest, chosen);
            button.ToolTip = $"{FinishedHistory.Title(entry.Outcome)} · select for details";
            AutomationProperties.SetName(button, $"{FinishedHistory.Title(entry.Outcome)}, {(entry.Reason is { } reason ? $"{reason.Text}, " : "")}{entry.Job.Command}, elapsed {FinishedHistory.FormatElapsed(entry.ElapsedSeconds)}");
            AutomationProperties.SetItemStatus(button, chosen ? "Selected" : "");
            this.rows.Children.Add(button);
            this.rows.Children.Add(new Rectangle { Height = 1, Fill = MainWindow.Rule });
        }
        if (focused && selected is not null && this.buttons.TryGetValue(selected.Job.JobId, out var current))
        {
            current.Focus();
        }
    }

    private static Border Row(FinishedHistoryEntry entry, double? longest, bool selected)
    {
        var color = OutcomeBrush(entry.Outcome);
        var marker = new Grid();
        marker.Children.Add(new Rectangle { Width = 1, Fill = MainWindow.Tint(MainWindow.Secondary, 0.25) });
        marker.Children.Add(new Ellipse { Width = 20, Height = 20, Fill = Brushes.White, Stroke = MainWindow.Tint(MainWindow.Secondary, 0.3) });
        marker.Children.Add(new TextBlock
        {
            Text = Glyph(entry.Outcome),
            FontWeight = FontWeights.Bold,
            Foreground = color,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var grid = Columns(
            new TextBlock
            {
                Text = entry.Job.FinishedAt is { } finished ? Presentation.ShortTime(finished.ToDateTimeOffset()) : "—",
                Foreground = MainWindow.Secondary,
                VerticalAlignment = VerticalAlignment.Center,
            },
            marker,
            CommandCell(entry, color),
            new TextBlock
            {
                Text = FinishedHistory.Title(entry.Outcome),
                Foreground = color,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            },
            Bar(entry.ElapsedSeconds, longest, color),
            new TextBlock
            {
                Text = FinishedHistory.FormatElapsed(entry.ElapsedSeconds),
                TextAlignment = TextAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
            });
        return new Border
        {
            Height = entry.Reason is null ? 30 : 44,
            Background = selected ? Selection : Brushes.Transparent,
            BorderBrush = MainWindow.Blue,
            BorderThickness = new Thickness(selected ? 3 : 0, 0, 0, 0),
            Padding = new Thickness(selected ? 9 : 12, 0, 12, 0),
            Child = grid,
        };
    }

    // The command, and for a job that did not succeed its reason (C19) on a
    // second line; later per-row facts (such as captured output, #145)
    // belong on that line too.
    private static FrameworkElement CommandCell(FinishedHistoryEntry entry, SolidColorBrush color)
    {
        var cell = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        cell.Children.Add(new TextBlock
        {
            Text = entry.Job.Command,
            FontFamily = MainWindow.Mono,
            FontSize = 13.5,
            TextTrimming = TextTrimming.CharacterEllipsis,
            ToolTip = entry.Job.Command,
        });
        if (entry.Reason is { } reason)
        {
            var line = new TextBlock
            {
                TextTrimming = TextTrimming.CharacterEllipsis,
                ToolTip = reason.Text,
                Margin = new Thickness(0, 1, 0, 0),
            };
            line.Inlines.Add(new Run(reason.Reason) { FontWeight = FontWeights.SemiBold, Foreground = color });
            if (reason.Detail is { } detail)
            {
                line.Inlines.Add(new Run($" · {detail}") { Foreground = MainWindow.Secondary });
            }
            cell.Children.Add(line);
        }
        return cell;
    }

    private static FrameworkElement Bar(double? elapsed, double? longest, SolidColorBrush color)
    {
        if (elapsed is not { } value || longest is not { } max)
        {
            return new TextBlock
            {
                Text = "—",
                Foreground = MainWindow.Secondary,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                ToolTip = "Elapsed not recorded",
            };
        }
        var bar = new Grid { Height = 5, ToolTip = "Elapsed relative to the longest measured job in the full window" };
        bar.Children.Add(new Border { Background = MainWindow.Tint(MainWindow.Secondary, 0.15), CornerRadius = new CornerRadius(2.5) });
        bar.Children.Add(new Border
        {
            Background = MainWindow.Tint(color, 0.7),
            CornerRadius = new CornerRadius(2.5),
            HorizontalAlignment = HorizontalAlignment.Left,
            Width = max > 0 ? BarWidth * Math.Min(value / max, 1) : 0,
        });
        return bar;
    }

    private static Grid Columns(params FrameworkElement[] cells)
    {
        var grid = new Grid();
        double[] widths = [TimeWidth, MarkerWidth, double.NaN, OutcomeWidth, BarWidth, ElapsedWidth];
        for (var column = 0; column < widths.Length; column++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition
            {
                Width = double.IsNaN(widths[column]) ? new GridLength(1, GridUnitType.Star) : new GridLength(widths[column]),
            });
            var cell = cells[column];
            cell.Margin = new Thickness(0, 0, column is 1 or 2 or 3 ? 4 : 0, 0);
            Grid.SetColumn(cell, column);
            grid.Children.Add(cell);
        }
        return grid;
    }

    // Inspector

    private void ShowSummary()
    {
        var summary = this.history.Summary;
        var key = summary.ToString();
        if (key == this.summaryKey)
        {
            return;
        }
        this.summaryKey = key;
        this.summary.Children.Clear();
        this.summary.Children.Add(new TextBlock { Text = $"Last {summary.Total} finished jobs", FontWeight = FontWeights.SemiBold, FontSize = 14, Margin = new Thickness(0, 0, 0, 6) });
        int[] counts = [summary.Succeeded, summary.Failed, summary.Cancelled, summary.Unknown];
        for (var index = 0; index < Outcomes.Length; index++)
        {
            var line = new DockPanel { Margin = new Thickness(0, 0, 0, 4) };
            var count = new TextBlock { Text = counts[index].ToString(CultureInfo.InvariantCulture) };
            DockPanel.SetDock(count, Dock.Right);
            line.Children.Add(count);
            line.Children.Add(new TextBlock
            {
                Text = $"{Glyph(Outcomes[index])}  {FinishedHistory.Title(Outcomes[index])}",
                Foreground = OutcomeBrush(Outcomes[index]),
            });
            this.summary.Children.Add(line);
        }
        foreach (var text in new[]
        {
            $"Mean {FinishedHistory.FormatElapsed(summary.MeanSeconds)} · median {FinishedHistory.FormatElapsed(summary.MedianSeconds)}",
            $"Longest {FinishedHistory.FormatElapsed(summary.LongestSeconds)} · measured {summary.MeasuredCount}/{summary.Total}",
            "Root wall-clock elapsed · not CPU",
        })
        {
            this.summary.Children.Add(new TextBlock { Text = text, Margin = new Thickness(0, 2, 0, 2) });
        }
    }

    private void ShowSelected(MonitorState state, FinishedHistoryEntry? entry)
    {
        this.selectedEmpty.Visibility = entry is null ? Visibility.Visible : Visibility.Collapsed;
        this.selected.Visibility = entry is null ? Visibility.Collapsed : Visibility.Visible;
        if (entry is null)
        {
            this.selectedEmpty.Text = this.history.Entries.Count == 0
                ? "Finished job details will appear here."
                : "Choose another outcome or clear the worklog filter.";
            this.selected.Children.Clear();
            this.selectedKey = null;
            return;
        }
        var row = Presentation.Row(entry.Job, state.Status?.Capacity, MainWindow.Clock(), this.home);
        if (this.live && this.outputRequested != entry.Job.JobId)
        {
            this.outputRequested = entry.Job.JobId;
            _ = this.session.LoadOutputAsync(entry.Job.JobId, CancellationToken.None);
        }
        var panel = JobOutput.Panel(state, entry.Job);
        var output = panel is null ? "" : $"{panel.Subtitle}|{string.Join(",", panel.Status)}|{panel.Button}|{panel.Lines.Count}|{panel.Lines.LastOrDefault()?.Id}";
        var key = $"{entry.Job}|{entry.Outcome}|{string.Join(",", row.Details)}|{string.Join(",", row.Warnings)}|{output}";
        if (key == this.selectedKey || this.selected.IsKeyboardFocusWithin)
        {
            return;
        }
        this.selectedKey = key;
        this.ShowDetails(entry, row, panel);
    }

    private void ShowDetails(FinishedHistoryEntry entry, JobRow row, OutputPanel? panel)
    {
        var job = entry.Job;
        var details = this.selected.Children;
        details.Clear();
        this.outputPanel = null;
        details.Add(new TextBlock { Text = job.JobId, FontFamily = MainWindow.Mono, Foreground = MainWindow.Secondary, Margin = new Thickness(0, 0, 0, 4) });
        details.Add(new TextBlock
        {
            Text = $"{Glyph(entry.Outcome)}  {FinishedHistory.Title(entry.Outcome)}",
            FontWeight = FontWeights.SemiBold,
            FontSize = 14,
            Foreground = OutcomeBrush(entry.Outcome),
            Margin = new Thickness(0, 0, 0, 6),
        });
        details.Add(new TextBox
        {
            Text = row.Command,
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap,
            FontFamily = MainWindow.Mono,
            Background = MainWindow.Tint(MainWindow.Secondary, 0.08),
            BorderBrush = MainWindow.Rule,
            Padding = new Thickness(5),
            Margin = new Thickness(0, 0, 0, 6),
        });
        if (entry.Reason is { } reason)
        {
            var color = OutcomeBrush(entry.Outcome);
            var box = new StackPanel();
            box.Children.Add(new TextBlock { Text = reason.Reason, FontWeight = FontWeights.SemiBold, Foreground = color, TextWrapping = TextWrapping.Wrap });
            if (reason.Detail is { } detail)
            {
                box.Children.Add(new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 0) });
            }
            AutomationProperties.SetName(box, reason.Text);
            details.Add(new Border
            {
                Background = MainWindow.Tint(color, 0.08),
                BorderBrush = MainWindow.Tint(color, 0.3),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(4),
                Padding = new Thickness(7),
                Margin = new Thickness(0, 0, 0, 6),
                Child = box,
            });
        }
        if (row.Forced)
        {
            var forced = Line("FORCED");
            forced.FontWeight = FontWeights.Bold;
            forced.Foreground = MainWindow.Orange;
            forced.ToolTip = "Force-started: admitted out of order, bypassing resource checks";
            details.Add(forced);
        }
        details.Add(Line(row.Summary));
        if (entry.Reason is null && job.Outcome is { HasDetail: true } detailed)
        {
            details.Add(Line(detailed.Detail));
        }
        if (job.CancelRequestedAt is { } requested)
        {
            details.Add(Line($"Cancellation requested {Presentation.EventTimeText(requested.ToDateTimeOffset())}"));
            if (job.HasCancelReason)
            {
                details.Add(Line($"Reason: {job.CancelReason}"));
            }
            if (job.CancelAcknowledgedAt is { } acknowledged)
            {
                details.Add(Line($"Cancellation acknowledged {Presentation.EventTimeText(acknowledged.ToDateTimeOffset())}"));
            }
            if (job.Outcome?.Kind == OutcomeKind.Signaled)
            {
                details.Add(Secondary("A request does not establish what caused the signal."));
            }
        }
        if (OutputViews.Context(JobOutput.Context(job)) is { } context)
        {
            details.Add(context);
        }
        if (panel is not null)
        {
            this.outputPanel = OutputViews.Panel(panel, this.outputPreferences, () => this.ShowOutput(entry, row));
            details.Add(this.outputPanel);
        }
        if (row.Worklog is { } worklog)
        {
            var line = Line(null);
            line.Inlines.Add(worklog.Url is { Scheme: "https" } url
                ? MainWindow.Link(worklog.QualifiedLabel, url, url.AbsoluteUri)
                : new Run(worklog.QualifiedLabel));
            details.Add(line);
        }
        if (row.Session is { } agent)
        {
            var line = Line(null);
            line.Inlines.Add(agent.Url is { } url
                ? MainWindow.Link($"Copilot session {agent.Id[..Math.Min(8, agent.Id.Length)]}", url, $"Open session {agent.Id} in the GitHub Copilot app")
                : new Run($"Agent session {agent.Id}"));
            details.Add(line);
        }
        if (row.Cwd is { } cwd)
        {
            var line = Line(null);
            line.Inlines.Add(Uri.TryCreate(cwd, UriKind.Absolute, out var directory) && directory.IsFile
                ? MainWindow.Link(row.CwdDisplay ?? cwd, directory, "Open the working directory in File Explorer")
                : new Run(row.CwdDisplay ?? cwd));
            details.Add(line);
        }
        foreach (var detail in row.Details)
        {
            details.Add(Secondary(detail));
        }
        if (job.Attribution is { } attribution)
        {
            if (attribution.HasBuildTarget)
            {
                details.Add(Line($"Target: {attribution.BuildTarget}"));
            }
            if (attribution.HasBuildConfiguration)
            {
                details.Add(Line($"Configuration: {attribution.BuildConfiguration}"));
            }
        }
        this.AddResources(job);
        foreach (var warning in row.Warnings)
        {
            var line = Line($"⚠ {warning}");
            line.Foreground = MainWindow.Orange;
            details.Add(line);
        }
    }

    // Fixtures can scroll the inspector so the output panel's end is visible.
    private void RevealOutput()
    {
        if (!this.revealOutput || this.outputPanel is not { Visibility: Visibility.Visible, ActualHeight: > 0 } panel
            || this.inspectorScroll.Content is not Visual content || !panel.IsDescendantOf(content))
        {
            return;
        }
        var bottom = panel.TransformToAncestor(content).Transform(new Point(0, panel.ActualHeight)).Y;
        var offset = Math.Max(0, bottom - this.inspectorScroll.ViewportHeight);
        if (Math.Abs(this.inspectorScroll.VerticalOffset - offset) > 0.5)
        {
            this.inspectorScroll.ScrollToVerticalOffset(offset);
        }
    }

    private void ShowOutput(FinishedHistoryEntry entry, JobRow row)
    {
        if (Window.GetWindow(this.Root) is { } owner)
        {
            new OutputWindow(owner, this.session, entry.Job, row.Command, entry.Reason?.Reason, this.outputPreferences).Show();
        }
    }

    private void AddResources(Job job)
    {
        var details = this.selected.Children;
        if (job.Resources is not { } resources)
        {
            details.Add(Secondary("Resource measurements not recorded"));
            return;
        }
        if (resources.CpuTime is { } cpu)
        {
            details.Add(Line($"Observed CPU {FinishedHistory.FormatElapsed(cpu.ToTimeSpan().TotalSeconds)}"));
        }
        else
        {
            details.Add(Secondary("Observed CPU not recorded"));
        }
        if (resources.HasPeakCpuPercent)
        {
            details.Add(Line(string.Create(CultureInfo.CurrentCulture, $"Peak CPU {resources.PeakCpuPercent:0.0}%")));
        }
        if (resources.HasPeakCombinedRssBytes)
        {
            details.Add(Line($"Peak observed RSS {Presentation.Bytes(resources.PeakCombinedRssBytes)}"));
        }
        var completeness = resources.Completeness switch
        {
            MeasurementCompleteness.Complete => "complete",
            MeasurementCompleteness.Partial => "partial",
            MeasurementCompleteness.Unavailable => "unavailable",
            _ => "unspecified",
        };
        details.Add(Secondary($"Process-tree measurements: {completeness} · {resources.SampleCount} samples"));
        if (resources.HasIncompletenessReason)
        {
            details.Add(Secondary(resources.IncompletenessReason));
        }
    }

    private static TextBlock Line(string? text) => new()
    {
        Text = text ?? string.Empty,
        TextWrapping = TextWrapping.Wrap,
        Margin = new Thickness(0, 1, 0, 3),
    };

    private static TextBlock Secondary(string text)
    {
        var line = Line(text);
        line.Foreground = MainWindow.Secondary;
        return line;
    }

    private static TextBlock Caption(string text) => new() { Text = text, Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Center };

    private static Border Ruled(FrameworkElement content) => new()
    {
        BorderBrush = MainWindow.Rule,
        BorderThickness = new Thickness(0, 0, 0, 1),
        Child = content,
    };

    private static string Glyph(FinishedOutcome outcome) => outcome switch
    {
        FinishedOutcome.Succeeded => "✓",
        FinishedOutcome.Failed => "✕",
        FinishedOutcome.Cancelled => "–",
        _ => "?",
    };

    private static SolidColorBrush OutcomeBrush(FinishedOutcome outcome) => outcome switch
    {
        FinishedOutcome.Succeeded => MainWindow.Green,
        FinishedOutcome.Failed => MainWindow.Red,
        FinishedOutcome.Cancelled => MainWindow.Orange,
        _ => MainWindow.Secondary,
    };
}
