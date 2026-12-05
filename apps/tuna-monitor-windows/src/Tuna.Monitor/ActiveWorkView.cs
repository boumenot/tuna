using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Shapes;

namespace Tuna.Monitor;

/// <summary>
/// The Running &amp; queued page (docs/design/monitor/README.md): capacity
/// slots, admission order, tabs, the worklog activity matrix, the running and
/// queued tables and the inspector. Rows stay the same elements across
/// refreshes so focus, tooltips and open context menus survive the clock.
/// </summary>
internal sealed class ActiveWorkView
{
    private const double TimeWidth = 64;
    private const double MarkerWidth = 28;
    private const double StatusWidth = 190;
    private const double BarWidth = 60;
    private const double SecondsWidth = 92;
    private const double ActionSize = 24;
    private const double ActionGap = 3;

    // Room for the most controls a job can have: front, back, force start and cancel.
    private const double ActionsWidth = 6 + 4 * ActionSize + 3 * ActionGap;
    private static readonly SolidColorBrush Gray = MainWindow.Frozen(Color.FromRgb(142, 142, 147));
    private static readonly SolidColorBrush Selection = MainWindow.Tint(MainWindow.Blue, 0.14);

    private readonly MonitorSession session;
    private readonly string home;
    private readonly TextBlock slotSummary = Caption(string.Empty);
    private readonly Grid slots = new() { Height = 22 };
    private readonly TextBlock slotsEmpty = Caption("No capacity held");
    private readonly StackPanel chips = new() { Orientation = Orientation.Horizontal, Height = 22 };
    private readonly TextBlock chipsEmpty = Caption("Queue is empty");
    private readonly StackPanel tabs = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 7, 12, 7) };
    private readonly Expander matrix = new() { Margin = new Thickness(12, 6, 12, 6) };
    private readonly StackPanel tables = new();
    private readonly StackPanel overview = new() { Margin = new Thickness(12) };
    private readonly TextBlock selectedEmpty = new()
    {
        Text = "Select a running or queued job to see its details.",
        Foreground = MainWindow.Secondary,
        TextWrapping = TextWrapping.Wrap,
    };
    private readonly StackPanel selectedBody = new();
    private readonly TextBlock selectedId = new() { FontFamily = MainWindow.Mono, Foreground = MainWindow.Secondary, Margin = new Thickness(0, 0, 0, 4) };
    private readonly TextBlock headline = new() { FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 0, 0, 6) };
    private readonly TextBox command = new()
    {
        IsReadOnly = true,
        TextWrapping = TextWrapping.Wrap,
        FontFamily = MainWindow.Mono,
        Background = MainWindow.Tint(MainWindow.Secondary, 0.08),
        BorderBrush = MainWindow.Rule,
        Padding = new Thickness(5),
        Margin = new Thickness(0, 0, 0, 6),
    };
    private readonly StackPanel details = new();
    private readonly Dictionary<string, Button> rows = new(StringComparer.Ordinal);
    private string? slotsKey;
    private string? chipsKey;
    private string? tabsKey;
    private string? matrixKey;
    private string? tablesKey;
    private string? overviewKey;
    private string? detailsKey;
    private MonitorState? state;
    private IReadOnlySet<ControlAction> inFlight = new HashSet<ControlAction>();
    private ActiveTab tab = ActiveTab.Active;
    private string? selectedJobId;

    public ActiveWorkView(MonitorSession session, string home)
    {
        this.session = session;
        this.home = home;

        var slotsHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 5) };
        DockPanel.SetDock(this.slotSummary, Dock.Right);
        slotsHeader.Children.Add(this.slotSummary);
        slotsHeader.Children.Add(Caption("Slots"));
        var slotsColumn = new StackPanel { Width = 300 };
        slotsColumn.Children.Add(slotsHeader);
        slotsColumn.Children.Add(this.slots);
        slotsColumn.Children.Add(this.slotsEmpty);

        var orderHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 5) };
        var orderNote = Caption("head → · priority, then FIFO");
        DockPanel.SetDock(orderNote, Dock.Right);
        orderHeader.Children.Add(orderNote);
        orderHeader.Children.Add(Caption("Admission order"));
        var orderColumn = new StackPanel { Margin = new Thickness(18, 0, 0, 0) };
        orderColumn.Children.Add(orderHeader);
        orderColumn.Children.Add(new ScrollViewer
        {
            Content = this.chips,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        });
        orderColumn.Children.Add(this.chipsEmpty);
        var strip = new DockPanel { Margin = new Thickness(12, 8, 12, 8) };
        DockPanel.SetDock(slotsColumn, Dock.Left);
        strip.Children.Add(slotsColumn);
        strip.Children.Add(orderColumn);

        var main = new DockPanel();
        foreach (var section in new FrameworkElement[] { strip, this.tabs, this.matrix })
        {
            var ruled = Ruled(section);
            DockPanel.SetDock(ruled, Dock.Top);
            main.Children.Add(ruled);
        }
        main.Children.Add(new ScrollViewer { Content = this.tables, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });

        this.selectedBody.Children.Add(this.selectedId);
        this.selectedBody.Children.Add(this.headline);
        this.selectedBody.Children.Add(this.command);
        this.selectedBody.Children.Add(this.details);
        var selected = new StackPanel { Margin = new Thickness(12) };
        selected.Children.Add(new TextBlock { Text = "Selected job", FontWeight = FontWeights.SemiBold, FontSize = 14, Margin = new Thickness(0, 0, 0, 6) });
        selected.Children.Add(this.selectedEmpty);
        selected.Children.Add(this.selectedBody);
        var inspector = new StackPanel();
        inspector.Children.Add(Ruled(this.overview));
        inspector.Children.Add(selected);
        var inspectorBorder = new Border
        {
            Width = 290,
            Background = MainWindow.Panel,
            BorderBrush = MainWindow.Rule,
            BorderThickness = new Thickness(1, 0, 0, 0),
            Child = new ScrollViewer { Content = inspector, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
        };

        var layout = new DockPanel();
        DockPanel.SetDock(inspectorBorder, Dock.Right);
        layout.Children.Add(inspectorBorder);
        layout.Children.Add(main);
        this.Root = layout;
    }

    public DockPanel Root { get; }

    /// <summary>Shows a fixture's tab, selection and worklog activity.</summary>
    public void ShowFixture(MonitorFixtureView view)
    {
        this.tab = view.Tab;
        this.selectedJobId = view.SelectedJobId;
        this.matrix.IsExpanded = view.WorklogExpanded;
    }

    public void Update(MonitorState state, IReadOnlySet<ControlAction> inFlight)
    {
        this.state = state;
        this.inFlight = inFlight;
        this.Refresh();
    }

    private void Refresh()
    {
        if (this.state is not { } state)
        {
            return;
        }
        var now = Presentation.ObservationTime(state, MainWindow.Clock());
        var jobs = ActiveWork.Jobs(state, this.tab, now);
        var selected = jobs.FirstOrDefault(job => job.JobId == this.selectedJobId) ?? jobs.FirstOrDefault();
        this.ShowSlots(state, now);
        this.ShowChips(state, now);
        this.ShowTabs(state, now);
        this.ShowMatrix(state);
        this.ShowTables(state, jobs, selected?.JobId, now);
        this.ShowOverview(state, now);
        this.ShowSelected(state, selected, now);
    }

    private void Select(string id)
    {
        if (this.state is { } state
            && !ActiveWork.Jobs(state, this.tab, Presentation.ObservationTime(state, MainWindow.Clock())).Any(job => job.JobId == id))
        {
            this.tab = ActiveTab.Active;
        }
        this.selectedJobId = id;
        this.Refresh();
    }

    // Slots and admission order

    private void ShowSlots(MonitorState state, DateTimeOffset? now)
    {
        var slots = ActiveWork.Slots(state, now);
        var capacity = state.Status?.Capacity ?? 0;
        var key = $"{capacity}|{string.Join(",", slots)}|{ActiveWork.SlotSummary(state)}";
        if (key == this.slotsKey)
        {
            return;
        }
        this.slotsKey = key;
        MainWindow.SetText(this.slotSummary, ActiveWork.SlotSummary(state));
        this.slots.Children.Clear();
        this.slots.ColumnDefinitions.Clear();
        var empty = slots.Count == 0 && capacity == 0;
        this.slots.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        this.slotsEmpty.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        var held = slots.Aggregate(0u, (sum, slot) => sum + slot.Weight);
        var free = capacity > held ? capacity - held : 0;
        var cells = slots.Select(slot => ((FrameworkElement)SlotCell(slot), slot.Weight)).ToList();
        if (free > 0)
        {
            cells.Add((new Border
            {
                Background = MainWindow.Track,
                CornerRadius = new CornerRadius(3),
                ToolTip = $"{free} free",
            }, free));
        }
        for (var index = 0; index < cells.Count; index++)
        {
            var (cell, weight) = cells[index];
            this.slots.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(weight, GridUnitType.Star) });
            cell.Margin = new Thickness(index == 0 ? 0 : 1.5, 0, index == cells.Count - 1 ? 0 : 1.5, 0);
            Grid.SetColumn(cell, index);
            this.slots.Children.Add(cell);
        }
    }

    private static Border SlotCell(Slot slot)
    {
        var color = slot.Kind == SlotKind.Attention ? MainWindow.Orange : MainWindow.Blue;
        var reserved = slot.Kind == SlotKind.Reserved;
        var cell = new Border
        {
            Background = reserved ? Brushes.Transparent : color,
            BorderBrush = reserved ? color : null,
            BorderThickness = new Thickness(reserved ? 1.5 : 0),
            CornerRadius = new CornerRadius(3),
            ToolTip = reserved ? "Reserved: capacity held before launch" : $"Weight {slot.Weight}",
            Child = new TextBlock
            {
                Text = slot.Text,
                FontWeight = FontWeights.SemiBold,
                Foreground = reserved ? color : Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        if (reserved)
        {
            cell.BorderBrush = new VisualBrush
            {
                Visual = new Rectangle
                {
                    Width = 40,
                    Height = 22,
                    Stroke = color,
                    StrokeThickness = 1.5,
                    StrokeDashArray = [3, 2],
                },
            };
        }
        AutomationProperties.SetName(cell, reserved ? $"Reserved {slot.Text}" : slot.Text);
        return cell;
    }

    private void ShowChips(MonitorState state, DateTimeOffset? now)
    {
        var chips = ActiveWork.QueueChips(state, now);
        var key = string.Join(",", chips);
        if (key == this.chipsKey)
        {
            return;
        }
        this.chipsKey = key;
        this.chips.Children.Clear();
        this.chips.Visibility = chips.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        this.chipsEmpty.Visibility = chips.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var chip in chips)
        {
            var color = chip.Attention ? MainWindow.Orange : chip.Head ? MainWindow.Blue : MainWindow.Secondary;
            var button = MainWindow.FlatButton(new TextBlock
            {
                Text = chip.Text,
                FontWeight = chip.Head ? FontWeights.SemiBold : FontWeights.Normal,
                Foreground = chip.Attention || chip.Head ? color : Brushes.Black,
            });
            button.BorderBrush = MainWindow.Tint(color, chip.Head || chip.Attention ? 0.8 : 0.35);
            button.BorderThickness = new Thickness(1);
            button.Padding = new Thickness(6, 0, 6, 0);
            button.Margin = new Thickness(0, 0, 4, 0);
            button.ToolTip = $"Select queued job {chip.Text}";
            AutomationProperties.SetName(button, $"Select queued job {chip.Text}");
            var id = chip.Id;
            button.Click += (_, _) => this.Select(id);
            this.chips.Children.Add(button);
        }
    }

    // Tabs and matrix

    private void ShowTabs(MonitorState state, DateTimeOffset? now)
    {
        var counts = ActiveWork.Counts(state, now);
        var key = $"{this.tab}|{string.Join(",", counts.OrderBy(pair => pair.Key))}";
        if (key == this.tabsKey)
        {
            return;
        }
        this.tabsKey = key;
        this.tabs.Children.Clear();
        foreach (var tab in Enum.GetValues<ActiveTab>())
        {
            var chosen = tab == this.tab;
            var button = MainWindow.FlatButton(new TextBlock
            {
                Text = $"{ActiveWork.Title(tab)} {counts.GetValueOrDefault(tab)}",
                FontWeight = chosen ? FontWeights.SemiBold : FontWeights.Normal,
                Foreground = chosen ? MainWindow.Blue : Brushes.Black,
            });
            button.Background = chosen ? Selection : Brushes.Transparent;
            button.BorderBrush = chosen ? MainWindow.Tint(MainWindow.Blue, 0.7) : MainWindow.Tint(MainWindow.Secondary, 0.3);
            button.BorderThickness = new Thickness(1);
            button.Padding = new Thickness(9, 4, 9, 4);
            button.Margin = new Thickness(0, 0, 6, 0);
            AutomationProperties.SetName(button, ActiveWork.Title(tab));
            AutomationProperties.SetItemStatus(button, chosen ? "Selected" : "");
            var target = tab;
            button.Click += (_, _) =>
            {
                this.tab = target;
                this.Refresh();
            };
            this.tabs.Children.Add(button);
        }
    }

    private void ShowMatrix(MonitorState state)
    {
        var activity = ActiveWork.Activity(state);
        var key = string.Join(";", activity.Select(row => $"{FinishedWorklogKey.DisplayLabel(row.Worklog, this.home)}|{row.Running}|{row.Queued}|{row.Finished}"));
        if (key == this.matrixKey)
        {
            return;
        }
        this.matrixKey = key;
        var header = new TextBlock();
        header.Inlines.Add(new Run("Worklog activity matrix"));
        header.Inlines.Add(new Run($" · {activity.Count} groups · running, queued and last {FinishedHistory.DefaultLimit} finished") { Foreground = MainWindow.Secondary });
        this.matrix.Header = header;
        var grid = new Grid { Margin = new Thickness(0, 4, 0, 0) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (var column = 0; column < 3; column++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        }
        AddRow(grid, ["Worklog", "Running", "Queued", "Finished"], MainWindow.Secondary);
        foreach (var row in activity)
        {
            AddRow(grid, [FinishedWorklogKey.DisplayLabel(row.Worklog, this.home), $"{row.Running}", $"{row.Queued}", $"{row.Finished}"], null);
        }
        this.matrix.Content = new ScrollViewer { Content = grid, MaxHeight = 130, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };

        static void AddRow(Grid grid, string[] cells, Brush? foreground)
        {
            var index = grid.RowDefinitions.Count;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            for (var column = 0; column < cells.Length; column++)
            {
                var block = new TextBlock
                {
                    Text = cells[column],
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    ToolTip = column == 0 ? cells[column] : null,
                    TextAlignment = column == 0 ? TextAlignment.Left : TextAlignment.Right,
                    Margin = new Thickness(column == 0 ? 0 : 12, 1, 0, 2),
                };
                if (foreground is not null)
                {
                    block.Foreground = foreground;
                }
                Grid.SetRow(block, index);
                Grid.SetColumn(block, column);
                grid.Children.Add(block);
            }
        }
    }

    // Tables

    private void ShowTables(MonitorState state, IReadOnlyList<Job> jobs, string? selected, DateTimeOffset? now)
    {
        var running = jobs.Where(job => job.State != JobState.Queued).ToArray();
        var queued = jobs.Where(job => job.State == JobState.Queued).ToArray();
        var showRunning = this.tab != ActiveTab.Queued && (this.tab != ActiveTab.Attention || running.Length > 0);
        var showQueued = this.tab != ActiveTab.Running && (this.tab != ActiveTab.Attention || queued.Length > 0);
        var key = $"{showRunning}|{showQueued}|{string.Join(",", running.Select(job => job.JobId))}|{string.Join(",", queued.Select(job => job.JobId))}";
        if (key != this.tablesKey)
        {
            this.tablesKey = key;
            this.tables.Children.Clear();
            var ids = jobs.Select(job => job.JobId).ToHashSet(StringComparer.Ordinal);
            foreach (var stale in this.rows.Keys.Where(id => !ids.Contains(id)).ToArray())
            {
                this.rows.Remove(stale);
            }
            if (showRunning)
            {
                this.AddTable("Running", running, ("Start", "State · weight", "Elapsed so far"), "No running jobs");
            }
            if (showQueued)
            {
                this.AddTable("Queued", queued, ("Queued", "Admission status", "Waiting so far"), "Queue is empty");
            }
            if (!showRunning && !showQueued)
            {
                this.tables.Children.Add(new TextBlock { Text = "Nothing needs attention", Foreground = MainWindow.Secondary, Margin = new Thickness(12) });
            }
        }
        foreach (var group in new[] { running, queued })
        {
            var compact = group.Select(job => ActiveWork.Row(job, state, now)).ToArray();
            var longest = compact.Select(row => row.Seconds ?? 0).DefaultIfEmpty(0).Max();
            for (var index = 0; index < group.Length; index++)
            {
                this.UpdateRow(state, group[index], compact[index], longest, group[index].JobId == selected);
            }
        }
    }

    private void AddTable(string title, IReadOnlyList<Job> jobs, (string Time, string Status, string Seconds) columns, string empty)
    {
        this.tables.Children.Add(new TextBlock
        {
            Text = $"{title} · {jobs.Count}",
            FontWeight = FontWeights.SemiBold,
            Foreground = MainWindow.Secondary,
            Margin = new Thickness(12, 8, 12, 4),
        });
        var header = Columns(
            Caption(columns.Time),
            new FrameworkElement(),
            Caption("Command"),
            Caption(columns.Status),
            new FrameworkElement(),
            Caption(columns.Seconds),
            new FrameworkElement());
        ((TextBlock)header.Children[5]).TextAlignment = TextAlignment.Right;
        this.tables.Children.Add(new Border { Background = MainWindow.Panel, Padding = new Thickness(12, 4, 12, 4), Child = header });
        this.tables.Children.Add(HorizontalRule());
        if (jobs.Count == 0)
        {
            this.tables.Children.Add(new TextBlock { Text = empty, Foreground = MainWindow.Secondary, Margin = new Thickness(12, 8, 12, 8) });
            this.tables.Children.Add(HorizontalRule());
        }
        foreach (var job in jobs)
        {
            if (!this.rows.TryGetValue(job.JobId, out var button))
            {
                button = MainWindow.FlatButton(null!);
                button.Padding = new Thickness(0);
                var id = job.JobId;
                button.Click += (_, _) => this.Select(id);
                button.ContextMenu = new ContextMenu();
                this.rows.Add(job.JobId, button);
            }
            this.tables.Children.Add(button);
            this.tables.Children.Add(HorizontalRule());
        }
    }

    private void UpdateRow(MonitorState state, Job job, CompactRow row, double longest, bool selected)
    {
        if (!this.rows.TryGetValue(job.JobId, out var button))
        {
            return;
        }
        var available = ControlAction.JobActions(job, state.Queue);
        var enabled = available.Select(action => state.IsLive && !this.inFlight.Contains(action)).ToArray();
        var key = $"{row}|{longest}|{selected}|{string.Join(",", available)}|{string.Join(",", enabled)}";
        if (!Equals(button.Tag, key))
        {
            button.Tag = key;
            button.Content = this.RowContent(row, longest, selected, available, enabled);
            button.ToolTip = row.Command;
            AutomationProperties.SetName(button, $"{row.Status}, {row.Command}");
            AutomationProperties.SetItemStatus(button, selected ? "Selected" : "");
        }

        var menu = button.ContextMenu;
        if (!menu.IsOpen && !menu.Items.OfType<MenuItem>().Select(item => (ControlAction)item.Tag).SequenceEqual(available))
        {
            menu.Items.Clear();
            foreach (var action in available)
            {
                var item = new MenuItem { Header = action.Title, Tag = action };
                item.Click += (_, _) => this.session.Request(action);
                menu.Items.Add(item);
            }
        }
        foreach (MenuItem item in menu.Items)
        {
            item.IsEnabled = state.IsLive && !this.inFlight.Contains((ControlAction)item.Tag);
        }
        ContextMenuService.SetIsEnabled(button, menu.Items.Count > 0);
    }

    private Border RowContent(CompactRow row, double longest, bool selected, IReadOnlyList<ControlAction> available, bool[] enabled)
    {
        var command = new DockPanel { LastChildFill = true, VerticalAlignment = VerticalAlignment.Center };
        if (row.Forced)
        {
            command.Children.Add(Badge("FORCED", MainWindow.Orange, 0.18, "Force-started: admitted out of order, bypassing resource checks"));
        }
        if (row.Priority is { } priority)
        {
            command.Children.Add(Badge($"p{priority}", MainWindow.Blue, 0.14, $"Admission priority {priority}"));
        }
        command.Children.Add(new TextBlock
        {
            Text = row.Command,
            FontFamily = MainWindow.Mono,
            FontSize = 13.5,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var status = new TextBlock
        {
            Text = (row.Attention ? "⚠ " : "") + $"{row.Status} · w{row.Weight}",
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (row.Attention)
        {
            status.Foreground = MainWindow.Orange;
        }
        else if (row.Status == "Awaiting launch")
        {
            status.Foreground = MainWindow.Secondary;
        }
        var seconds = new TextBlock
        {
            Text = row.SecondsText ?? "—",
            TextAlignment = TextAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var grid = Columns(
            new TextBlock { Text = row.Time is { } time ? Presentation.ShortTime(time) : "—", Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Center },
            Marker(row),
            command,
            status,
            Bar(row.Seconds, longest, row.Position is null ? row.Attention ? MainWindow.Orange : MainWindow.Blue : Gray),
            seconds,
            this.RowActions(available, enabled));
        return new Border
        {
            Height = 30,
            Background = selected ? Selection : Brushes.Transparent,
            BorderBrush = MainWindow.Blue,
            BorderThickness = new Thickness(selected ? 3 : 0, 0, 0, 0),
            Padding = new Thickness(selected ? 9 : 12, 0, 12, 0),
            Child = grid,
        };
    }

    /// <summary>Icon buttons for the row's job controls, right-aligned in a fixed column.</summary>
    private StackPanel RowActions(IReadOnlyList<ControlAction> available, bool[] enabled)
    {
        var panel = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
        for (var index = 0; index < available.Count; index++)
        {
            var action = available[index];
            var button = MainWindow.FlatButton(new TextBlock
            {
                Text = action.Glyph,
                FontFamily = MainWindow.Glyphs,
                FontSize = 12,
                Foreground = action.Kind == ControlKind.Cancel ? MainWindow.Red : Brushes.Black,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            });
            button.Width = ActionSize;
            button.Height = ActionSize;
            button.Margin = new Thickness(index == 0 ? 0 : ActionGap, 0, 0, 0);
            button.BorderBrush = MainWindow.Tint(MainWindow.Secondary, 0.35);
            button.BorderThickness = new Thickness(1);
            button.HorizontalContentAlignment = HorizontalAlignment.Center;
            button.ToolTip = action.Title;
            button.IsEnabled = enabled[index];
            button.Opacity = enabled[index] ? 1 : 0.45;
            AutomationProperties.SetName(button, action.Title);
            button.Click += (_, args) =>
            {
                args.Handled = true;
                this.session.Request(action);
            };
            panel.Children.Add(button);
        }
        return panel;
    }

    private static Grid Marker(CompactRow row)
    {
        var marker = new Grid { Width = 20, Height = 20, HorizontalAlignment = HorizontalAlignment.Left };
        marker.Children.Add(new Ellipse { Stroke = MainWindow.Tint(MainWindow.Secondary, 0.5), StrokeThickness = 1 });
        var stopping = row.Status is "Cancelling" or "Terminating";
        var label = new TextBlock
        {
            Text = row.Position is { } position ? $"{position}" : stopping ? "\uE71A" : "\uE768",
            FontSize = row.Position is null ? 8 : 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = row.Position is null ? row.Attention ? MainWindow.Orange : MainWindow.Blue : Brushes.Black,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (row.Position is null)
        {
            label.FontFamily = MainWindow.Glyphs;
        }

        marker.Children.Add(label);
        return marker;
    }

    private static FrameworkElement Bar(double? seconds, double longest, SolidColorBrush color)
    {
        if (seconds is not { } value)
        {
            return new TextBlock { Text = "—", Foreground = MainWindow.Secondary, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        }
        var bar = new Grid { Height = 5, Margin = new Thickness(0, 0, 6, 0), ToolTip = "Relative to the longest in this table" };
        bar.Children.Add(new Border { Background = MainWindow.Track, CornerRadius = new CornerRadius(2.5) });
        bar.Children.Add(new Border
        {
            Background = MainWindow.Tint(color, 0.8),
            CornerRadius = new CornerRadius(2.5),
            HorizontalAlignment = HorizontalAlignment.Left,
            Width = longest > 0 ? Math.Max(3, (BarWidth - 6) * Math.Min(value / longest, 1)) : 3,
        });
        return bar;
    }

    private static Border Badge(string text, SolidColorBrush color, double opacity, string tip) => new()
    {
        Background = MainWindow.Tint(color, opacity),
        CornerRadius = new CornerRadius(3),
        Padding = new Thickness(3, 0, 3, 0),
        Margin = new Thickness(0, 0, 5, 0),
        VerticalAlignment = VerticalAlignment.Center,
        ToolTip = tip,
        Child = new TextBlock { Text = text, FontFamily = MainWindow.Mono, FontSize = 11, FontWeight = FontWeights.Bold, Foreground = color },
    };

    private static Grid Columns(params FrameworkElement[] cells)
    {
        var grid = new Grid();
        double[] widths = [TimeWidth, MarkerWidth, double.NaN, StatusWidth, BarWidth, SecondsWidth, ActionsWidth];
        for (var column = 0; column < widths.Length; column++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition
            {
                Width = double.IsNaN(widths[column]) ? new GridLength(1, GridUnitType.Star) : new GridLength(widths[column]),
            });
            var cell = cells[column];
            cell.Margin = new Thickness(0, 0, column is 2 or 3 ? 6 : 0, 0);
            Grid.SetColumn(cell, column);
            grid.Children.Add(cell);
        }
        return grid;
    }

    // Inspector

    private void ShowOverview(MonitorState state, DateTimeOffset? now)
    {
        var overview = ActiveWork.Overview(state, now);
        var key = $"{overview.Title}|{overview.Fraction}|{string.Join(",", overview.Items)}";
        if (key == this.overviewKey)
        {
            return;
        }
        this.overviewKey = key;
        this.overview.Children.Clear();
        this.overview.Children.Add(new TextBlock { Text = overview.Title, FontWeight = FontWeights.SemiBold, FontSize = 14, Margin = new Thickness(0, 0, 0, 5) });
        if (overview.Fraction is { } fraction)
        {
            var bar = new Grid { Height = 5, Margin = new Thickness(0, 0, 0, 8) };
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(fraction, GridUnitType.Star) });
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1 - fraction, GridUnitType.Star) });
            var track = new Border { Background = MainWindow.Track, CornerRadius = new CornerRadius(2.5) };
            Grid.SetColumnSpan(track, 2);
            bar.Children.Add(track);
            bar.Children.Add(new Border { Background = MainWindow.Blue, CornerRadius = new CornerRadius(2.5) });
            this.overview.Children.Add(bar);
        }
        foreach (var item in overview.Items)
        {
            var line = new DockPanel { Margin = new Thickness(0, 1, 0, 2) };
            var value = new TextBlock { Text = item.Value, TextTrimming = TextTrimming.CharacterEllipsis };
            if (item.Attention)
            {
                value.Foreground = MainWindow.Orange;
            }
            DockPanel.SetDock(value, Dock.Right);
            line.Children.Add(value);
            line.Children.Add(new TextBlock { Text = item.Label, Foreground = MainWindow.Secondary });
            this.overview.Children.Add(line);
        }
    }

    private void ShowSelected(MonitorState state, Job? job, DateTimeOffset? now)
    {
        this.selectedEmpty.Visibility = job is null ? Visibility.Visible : Visibility.Collapsed;
        this.selectedBody.Visibility = job is null ? Visibility.Collapsed : Visibility.Visible;
        if (job is null)
        {
            this.details.Children.Clear();
            this.detailsKey = null;
            return;
        }
        this.selectedId.Text = job.JobId;
        this.headline.Text = ActiveWork.Headline(job, state, now);
        if (this.command.Text != job.Command)
        {
            this.command.Text = job.Command;
        }

        var row = Presentation.Row(job, state.Status?.Capacity, now, this.home);
        var key = $"{job.JobId}|{row.Summary}|{string.Join(",", row.Warnings)}|{string.Join(",", row.Details)}|{row.Worklog}|{row.Session}|{row.Cwd}";
        if (key != this.detailsKey && !this.details.IsKeyboardFocusWithin)
        {
            this.detailsKey = key;
            this.ShowDetails(row);
        }
    }

    private void ShowDetails(JobRow row)
    {
        this.details.Children.Clear();
        this.details.Children.Add(Line(row.Summary));
        foreach (var warning in row.Warnings)
        {
            var line = Line($"⚠ {warning}");
            line.Foreground = MainWindow.Orange;
            this.details.Children.Add(line);
        }
        foreach (var detail in row.Details)
        {
            var line = Line(detail);
            line.Foreground = MainWindow.Secondary;
            this.details.Children.Add(line);
        }
        if (row.Worklog is { } worklog)
        {
            var line = Line(null);
            line.Inlines.Add(worklog.Url is { Scheme: "https" } url
                ? MainWindow.Link(worklog.QualifiedLabel, url, url.AbsoluteUri)
                : new Run(worklog.QualifiedLabel));
            this.details.Children.Add(line);
        }
        if (row.Session is { } agent)
        {
            var line = Line(null);
            line.Inlines.Add(agent.Url is { } url
                ? MainWindow.Link($"Copilot session {agent.Id[..Math.Min(8, agent.Id.Length)]}", url, $"Open session {agent.Id} in the GitHub Copilot app")
                : new Run($"Agent session {agent.Id}"));
            this.details.Children.Add(line);
        }
        if (row.Cwd is { } cwd)
        {
            var line = Line(null);
            line.Inlines.Add(Uri.TryCreate(cwd, UriKind.Absolute, out var directory) && directory.IsFile
                ? MainWindow.Link(row.CwdDisplay ?? cwd, directory, "Open the working directory in File Explorer")
                : new Run(row.CwdDisplay ?? cwd));
            this.details.Children.Add(line);
        }

        static TextBlock Line(string? text) => new()
        {
            Text = text ?? string.Empty,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 1, 0, 3),
        };
    }

    private static TextBlock Caption(string text) => new() { Text = text, Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Center };

    private static Rectangle HorizontalRule() => new() { Height = 1, Fill = MainWindow.Rule };

    private static Border Ruled(FrameworkElement content) => new()
    {
        BorderBrush = MainWindow.Rule,
        BorderThickness = new Thickness(0, 0, 0, 1),
        Child = content,
    };
}
