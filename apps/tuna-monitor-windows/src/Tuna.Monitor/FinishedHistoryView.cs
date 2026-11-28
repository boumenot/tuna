using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace Tuna.Monitor;

internal sealed class FinishedHistoryView
{
    private readonly string home;
    private readonly ComboBox limit = new() { Width = 88, Margin = new Thickness(0, 0, 10, 0) };
    private readonly WrapPanel summary = new() { Orientation = Orientation.Horizontal };
    private readonly WrapPanel ribbon = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 5, 0, 0) };
    private readonly WrapPanel filters = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 8, 0, 8) };
    private readonly ComboBox worklogFilter = new() { MinWidth = 160, MaxWidth = 300, Margin = new Thickness(0, 0, 0, 8) };
    private readonly StackPanel groups = new() { Margin = new Thickness(8, 4, 8, 8) };
    private readonly TextBlock historyStatus = new() { Foreground = MainWindow.Secondary, Margin = new Thickness(0, 4, 0, 6), TextWrapping = TextWrapping.Wrap };
    private readonly ListBox jobs = new() { BorderThickness = new Thickness(0), Background = Brushes.Transparent };
    private readonly TextBlock inspectorTitle = new() { FontSize = 16, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
    private readonly TextBox inspectorCommand = new()
    {
        IsReadOnly = true,
        TextWrapping = TextWrapping.Wrap,
        AcceptsReturn = true,
        MinHeight = 62,
        FontFamily = MainWindow.Mono,
        BorderThickness = new Thickness(0),
        Background = Brushes.Transparent,
        Padding = new Thickness(0),
    };
    private readonly StackPanel inspectorDetails = new() { Margin = new Thickness(0, 8, 0, 0) };
    private readonly TextBlock inspectorEmpty = new()
    {
        Text = "Select a finished job to inspect its outcome, attribution and measurements.",
        Foreground = MainWindow.Secondary,
        TextWrapping = TextWrapping.Wrap,
        Margin = new Thickness(8),
    };
    private readonly Dictionary<FinishedHistoryFilter, Button> filterButtons = [];
    private MonitorState? state;
    private FinishedHistory history = FinishedHistory.Create([]);
    private FinishedHistoryFilter selectedFilter;
    private string? selectedJobId;
    private bool updatingWorklogs;
    private bool updatingItems;
    private IReadOnlyList<WorklogChoice> worklogChoices = [];

    private sealed record WorklogChoice(bool All, FinishedWorklogKey? Key, string Label)
    {
        public override string ToString() => this.Label;
    }

    public FinishedHistoryView(string home)
    {
        this.home = home;
        this.limit.ItemsSource = FinishedHistory.AvailableLimits;
        this.limit.SelectedItem = FinishedHistory.DefaultLimit;
        this.limit.SelectionChanged += (_, _) => this.Refresh();
        this.worklogFilter.SelectionChanged += (_, _) =>
        {
            if (!this.updatingWorklogs)
            {
                this.Refresh();
            }
        };
        foreach (var filter in Enum.GetValues<FinishedHistoryFilter>())
        {
            var button = new Button
            {
                Padding = new Thickness(10, 4, 10, 4),
                Margin = new Thickness(0, 0, 5, 0),
                Tag = filter,
            };
            button.Click += (_, _) =>
            {
                this.selectedFilter = filter;
                this.Refresh();
            };
            this.filterButtons.Add(filter, button);
            this.filters.Children.Add(button);
        }
        this.jobs.SelectionChanged += (_, _) =>
        {
            if (this.updatingItems)
            {
                return;
            }
            this.selectedJobId = this.SelectedEntry()?.Job.JobId;
            this.ShowInspector();
        };
        this.jobs.ItemContainerStyle = new Style(typeof(ListBoxItem));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(0)));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.MarginProperty, new Thickness(0)));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(0)));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.FocusVisualStyleProperty, null));

        var top = new StackPanel();
        var title = new DockPanel();
        var limitLabel = new TextBlock { Text = "Window", VerticalAlignment = VerticalAlignment.Center, Foreground = MainWindow.Secondary };
        DockPanel.SetDock(this.limit, Dock.Right);
        DockPanel.SetDock(limitLabel, Dock.Right);
        title.Children.Add(this.limit);
        title.Children.Add(limitLabel);
        title.Children.Add(new TextBlock { Text = "Recently finished", FontSize = 17, FontWeight = FontWeights.SemiBold });
        top.Children.Add(title);
        top.Children.Add(this.historyStatus);
        top.Children.Add(this.summary);
        top.Children.Add(this.ribbon);
        top.Children.Add(this.filters);
        top.Children.Add(this.worklogFilter);
        top.Children.Add(new Expander
        {
            Header = "Worklog outcomes and elapsed-time matrix",
            Content = new ScrollViewer
            {
                Content = this.groups,
                MaxHeight = 120,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            },
            IsExpanded = false,
            Margin = new Thickness(0, 0, 0, 8),
        });

        var inspector = new StackPanel { Margin = new Thickness(12) };
        inspector.Children.Add(this.inspectorEmpty);
        inspector.Children.Add(this.inspectorTitle);
        inspector.Children.Add(this.inspectorCommand);
        inspector.Children.Add(this.inspectorDetails);
        var content = new Grid();
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(2.2, GridUnitType.Star) });
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 240 });
        var listPanel = new DockPanel();
        DockPanel.SetDock(this.jobs, Dock.Bottom);
        listPanel.Children.Add(this.jobs);
        var inspectorBorder = new Border
        {
            BorderBrush = Brushes.Gainsboro,
            BorderThickness = new Thickness(1, 0, 0, 0),
            Child = new ScrollViewer
            {
                Content = inspector,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            },
        };
        Grid.SetColumn(inspectorBorder, 1);
        content.Children.Add(listPanel);
        content.Children.Add(inspectorBorder);

        var layout = new DockPanel { Margin = new Thickness(12, 8, 12, 10) };
        DockPanel.SetDock(top, Dock.Top);
        layout.Children.Add(top);
        layout.Children.Add(content);
        this.Root = layout;
    }

    public DockPanel Root { get; }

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
        var limit = this.limit.SelectedItem is int selected ? selected : FinishedHistory.DefaultLimit;
        this.history = FinishedHistory.Create(state.Recent, limit);
        this.historyStatus.Text = this.HistoryStatus(state);
        this.ShowSummary();
        this.ShowRibbon();
        this.ShowFilters();
        this.ShowWorklogFilter();
        this.ShowGroups();
        this.ShowJobs();
        this.ShowInspector();
    }

    private void ShowWorklogFilter()
    {
        var choices = new List<WorklogChoice> { new(true, null, "All worklogs") };
        choices.AddRange(this.history.Groups.Select(group =>
        {
            var label = group.Key?.Label ?? "No worklog";
            if (group.Key?.Cwd is { Length: > 0 } cwd)
            {
                label += $" · {Presentation.HomeRelative(cwd, this.home)}";
            }
            return new WorklogChoice(false, group.Key, label);
        }));
        if (choices.SequenceEqual(this.worklogChoices))
        {
            return;
        }
        var previous = this.worklogFilter.SelectedItem as WorklogChoice;
        this.updatingWorklogs = true;
        try
        {
            this.worklogChoices = choices;
            this.worklogFilter.ItemsSource = choices;
            this.worklogFilter.SelectedItem = choices.FirstOrDefault(choice => choice == previous) ?? choices[0];
        }
        finally
        {
            this.updatingWorklogs = false;
        }
    }

    private string HistoryStatus(MonitorState state)
    {
        if (!state.HasSnapshot && state.RecentLoad == RecentHistoryLoad.Loading)
        {
            return "Waiting for a fresh broker snapshot before loading finished history.";
        }
        if (state.RecentLoad == RecentHistoryLoad.Loading)
        {
            return "Loading the broker's finished-history page…";
        }
        if (state.RecentLoad == RecentHistoryLoad.Unavailable)
        {
            return $"Finished history unavailable: {state.RecentLoadError ?? "request failed"}. The last page is not current.";
        }
        if (!state.IsLive)
        {
            return $"Showing the last page through event {state.RecentSnapshotSeq}; the broker is not live.";
        }
        if (!state.IsRecentCurrent)
        {
            return $"Stream at event {state.LastEventSeq}; catching up to history fence {state.RecentSnapshotSeq}.";
        }
        return $"{this.history.Summary.Total} jobs in this window · current through broker event {state.LastEventSeq}.";
    }

    private void ShowSummary()
    {
        this.summary.Children.Clear();
        var value = this.history.Summary;
        var measured = value.MeasuredCount == 0
            ? "no elapsed measurements"
            : $"{value.MeasuredCount}/{value.Total} measured · mean {Seconds(value.MeanSeconds)} · median {Seconds(value.MedianSeconds)} · longest {Seconds(value.LongestSeconds)}";
        var line = new TextBlock
        {
            Text = $"Root wall-clock elapsed · {measured}",
            Foreground = MainWindow.Secondary,
            Margin = new Thickness(0, 5, 0, 0),
        };
        this.summary.Children.Add(new TextBlock { Text = $"{value.Total} jobs", FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 5, 12, 0) });
        this.summary.Children.Add(line);
    }

    private void ShowRibbon()
    {
        this.ribbon.Children.Clear();
        if (this.history.Entries.Count == 0)
        {
            return;
        }
        this.ribbon.Children.Add(new TextBlock { Text = "Newest to oldest: ", Foreground = MainWindow.Secondary });
        foreach (var entry in this.history.Entries)
        {
            this.ribbon.Children.Add(new Border
            {
                Width = 9,
                Height = 12,
                Margin = new Thickness(0, 1, 2, 1),
                Background = OutcomeBrush(entry.Outcome),
                CornerRadius = new CornerRadius(2),
                ToolTip = $"{OutcomeName(entry.Outcome)} · {entry.Job.Command}",
            });
        }
    }

    private void ShowFilters()
    {
        var counts = new Dictionary<FinishedHistoryFilter, int>
        {
            [FinishedHistoryFilter.All] = this.history.Summary.Total,
            [FinishedHistoryFilter.Succeeded] = this.history.Summary.Succeeded,
            [FinishedHistoryFilter.Failed] = this.history.Summary.Failed,
            [FinishedHistoryFilter.Cancelled] = this.history.Summary.Cancelled,
            [FinishedHistoryFilter.Unknown] = this.history.Summary.Unknown,
        };
        foreach (var (filter, button) in this.filterButtons)
        {
            button.Content = $"{FilterName(filter)}  {counts[filter]}";
            button.ToolTip = filter == FinishedHistoryFilter.Cancelled
                ? "Includes signals after a cancellation request; the request does not prove what caused the signal."
                : null;
            button.Background = filter == this.selectedFilter ? SystemColors.ControlLightBrush : SystemColors.ControlBrush;
            button.FontWeight = filter == this.selectedFilter ? FontWeights.SemiBold : FontWeights.Normal;
        }
    }

    private void ShowGroups()
    {
        this.groups.Children.Clear();
        foreach (var group in this.history.Groups)
        {
            var summary = group.Summary;
            var title = group.Key?.Label ?? "No worklog";
            if (group.Key?.Cwd is { Length: > 0 } cwd)
            {
                title += $" · {Presentation.HomeRelative(cwd, this.home)}";
            }
            this.groups.Children.Add(new TextBlock
            {
                Text = $"{title}  ·  {summary.Succeeded} succeeded / {summary.Failed} failed / {summary.Cancelled} cancelled / {summary.Unknown} unknown  ·  {summary.MeasuredCount}/{summary.Total} measured  ·  mean {Seconds(summary.MeanSeconds)} / median {Seconds(summary.MedianSeconds)} / longest {Seconds(summary.LongestSeconds)}",
                TextTrimming = TextTrimming.CharacterEllipsis,
                ToolTip = title,
                Margin = new Thickness(0, 2, 0, 2),
            });
        }
    }

    private void ShowJobs()
    {
        var oldId = this.selectedJobId;
        var choice = this.worklogFilter.SelectedItem as WorklogChoice;
        var entries = this.history.Filter(this.selectedFilter, choice is { All: false }, choice?.Key);
        this.updatingItems = true;
        var existing = this.jobs.Items.OfType<ListBoxItem>()
            .Where(item => item.Tag is FinishedHistoryEntry)
            .ToDictionary(item => ((FinishedHistoryEntry)item.Tag).Job.JobId, StringComparer.Ordinal);
        var index = 0;
        foreach (var entry in entries)
        {
            if (!existing.Remove(entry.Job.JobId, out var item))
            {
                item = new ListBoxItem();
            }
            item.Tag = entry;
            item.Content = this.JobRow(entry);
            var oldIndex = this.jobs.Items.IndexOf(item);
            if (oldIndex != index)
            {
                if (oldIndex >= 0)
                {
                    this.jobs.Items.RemoveAt(oldIndex);
                }
                this.jobs.Items.Insert(index, item);
            }
            index++;
        }
        foreach (var item in existing.Values)
        {
            this.jobs.Items.Remove(item);
        }
        if (oldId is not null)
        {
            this.jobs.SelectedItem = this.jobs.Items
                .OfType<ListBoxItem>()
                .FirstOrDefault(item => (item.Tag as FinishedHistoryEntry)?.Job.JobId == oldId);
        }
        if (this.jobs.SelectedItem is null && entries.Count > 0)
        {
            this.jobs.SelectedIndex = 0;
        }
        this.updatingItems = false;
        this.selectedJobId = this.SelectedEntry()?.Job.JobId;
        if (entries.Count == 0)
        {
            this.inspectorEmpty.Text = this.state is { HasSnapshot: false }
                ? "Waiting for the broker snapshot…"
                : this.state?.RecentLoad == RecentHistoryLoad.Loading
                    ? "Loading finished jobs…"
                    : this.state?.RecentLoad == RecentHistoryLoad.Unavailable
                        ? "No finished jobs are available because the history request failed."
                        : this.history.Entries.Count == 0
                            ? "No finished jobs in this window."
                            : "No finished jobs match these filters.";
            this.inspectorEmpty.Visibility = Visibility.Visible;
        }
    }

    private Border JobRow(FinishedHistoryEntry entry)
    {
        var row = new Grid { Margin = new Thickness(0, 0, 0, 2), MinHeight = 32 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(118) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(78) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(128) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(82) });
        var finished = entry.Job.FinishedAt?.ToDateTimeOffset().ToLocalTime().ToString("g", CultureInfo.CurrentCulture) ?? "time unknown";
        AddCell(row, finished, 0, MainWindow.Secondary);
        AddCell(row, OutcomeName(entry.Outcome), 1, OutcomeBrush(entry.Outcome), FontWeights.SemiBold);
        AddCell(row, entry.Job.Command, 2, Brushes.Black, trimming: true);
        AddCell(row, entry.Worklog?.Label ?? "—", 3, MainWindow.Secondary, trimming: true);
        var elapsed = this.ElapsedCell(entry.ElapsedSeconds);
        Grid.SetColumn(elapsed, 4);
        row.Children.Add(elapsed);
        return new Border
        {
            BorderBrush = Brushes.Gainsboro,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(5, 3, 5, 3),
            Child = row,
            ToolTip = entry.Job.Command,
        };
    }

    private void ShowInspector()
    {
        var entry = this.SelectedEntry();
        this.inspectorEmpty.Visibility = entry is null ? Visibility.Visible : Visibility.Collapsed;
        this.inspectorTitle.Visibility = entry is null ? Visibility.Collapsed : Visibility.Visible;
        this.inspectorCommand.Visibility = entry is null ? Visibility.Collapsed : Visibility.Visible;
        if (entry is null)
        {
            this.inspectorDetails.Children.Clear();
            this.inspectorDetails.Tag = null;
            return;
        }

        var job = entry.Job;
        this.inspectorTitle.Text = $"{OutcomeName(entry.Outcome)} · {job.JobId}";
        this.inspectorTitle.Foreground = OutcomeBrush(entry.Outcome);
        if (this.inspectorCommand.Text != job.Command)
        {
            this.inspectorCommand.Text = job.Command;
        }
        if (this.inspectorDetails.IsKeyboardFocusWithin && Equals(this.inspectorDetails.Tag, job.JobId))
        {
            return;
        }
        this.inspectorDetails.Children.Clear();
        this.inspectorDetails.Tag = job.JobId;
        this.inspectorDetails.Children.Add(new TextBlock
        {
            Text = job.Outcome is { } outcome ? Presentation.OutcomeText(outcome) : "Outcome unavailable",
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 3, 0, 4),
        });
        this.AddInspectorValue("Finished", job.FinishedAt?.ToDateTimeOffset().ToLocalTime().ToString("f", CultureInfo.CurrentCulture) ?? "time unknown");
        this.AddInspectorValue("Root wall-clock elapsed", Seconds(entry.ElapsedSeconds));
        if (job.Outcome is { HasExitCode: true } exited)
        {
            this.AddInspectorValue("Exit code", exited.ExitCode.ToString(CultureInfo.InvariantCulture));
        }
        if (job.Outcome is { HasSignalName: true } signaled)
        {
            this.AddInspectorValue("Signal", signaled.SignalName);
        }
        if (job.CancelRequestedAt is { } requested)
        {
            this.AddInspectorValue("Cancellation requested", requested.ToDateTimeOffset().ToLocalTime().ToString("f", CultureInfo.CurrentCulture));
            if (job.Outcome?.Kind == OutcomeKind.Signaled)
            {
                this.AddInspectorValue("Cancellation evidence", "The recorded request does not establish what caused the signal.");
            }
        }
        if (job.CancelAcknowledgedAt is { } acknowledged)
        {
            this.AddInspectorValue("Cancellation acknowledged", acknowledged.ToDateTimeOffset().ToLocalTime().ToString("f", CultureInfo.CurrentCulture));
        }
        if (job.CancelReason.Length > 0)
        {
            this.AddInspectorValue("Cancel reason", job.CancelReason);
        }
        if (job.Outcome is { HasDetail: true } detailed)
        {
            this.AddInspectorValue("Outcome detail", detailed.Detail);
        }
        var row = Presentation.Row(job, null, DateTimeOffset.Now, this.home);
        if (row.Worklog is { } worklog)
        {
            var link = new TextBlock { Margin = new Thickness(0, 3, 0, 3) };
            link.Inlines.Add(new Run("Worklog: "));
            link.Inlines.Add(worklog.Url is { Scheme: "https" } url
                ? MainWindow.Link(worklog.QualifiedLabel, url, url.AbsoluteUri)
                : new Run(worklog.QualifiedLabel));
            this.inspectorDetails.Children.Add(link);
        }
        if (row.Session is { } agent)
        {
            var link = new TextBlock { Margin = new Thickness(0, 3, 0, 3) };
            link.Inlines.Add(agent.Url is { } url
                ? MainWindow.Link($"Copilot session {agent.Id}", url)
                : new Run($"Agent session {agent.Id}"));
            this.inspectorDetails.Children.Add(link);
        }
        if (row.Cwd is { } cwd)
        {
            var link = new TextBlock { Margin = new Thickness(0, 3, 0, 3) };
            link.Inlines.Add(new Run("Checkout: "));
            if (Uri.TryCreate(cwd, UriKind.Absolute, out var directory) && directory.IsFile)
            {
                link.Inlines.Add(MainWindow.Link(row.CwdDisplay ?? cwd, directory, "Open the working directory in File Explorer"));
            }
            else
            {
                link.Inlines.Add(new Run(row.CwdDisplay ?? cwd));
            }
            this.inspectorDetails.Children.Add(link);
        }
        foreach (var detail in row.Details)
        {
            this.inspectorDetails.Children.Add(new TextBlock { Text = detail, Foreground = MainWindow.Secondary, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 2) });
        }
        foreach (var warning in row.Warnings)
        {
            this.inspectorDetails.Children.Add(new TextBlock { Text = warning, Foreground = MainWindow.Orange, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 2) });
        }
    }

    private void AddInspectorValue(string label, string value) =>
        this.inspectorDetails.Children.Add(new TextBlock
        {
            Text = $"{label}: {value}",
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 2, 0, 2),
        });

    private FinishedHistoryEntry? SelectedEntry() => (this.jobs.SelectedItem as ListBoxItem)?.Tag as FinishedHistoryEntry;

    private Border ElapsedCell(double? seconds)
    {
        var panel = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        panel.Children.Add(new TextBlock
        {
            Text = Seconds(seconds),
            Foreground = MainWindow.Secondary,
            FontSize = 11,
            HorizontalAlignment = HorizontalAlignment.Right,
        });
        var longest = this.history.Summary.LongestSeconds ?? 0;
        panel.Children.Add(new ProgressBar
        {
            Height = 4,
            Width = 70,
            Maximum = 100,
            Value = seconds is { } elapsed && longest > 0 ? Math.Clamp(elapsed / longest * 100, 0, 100) : 0,
            Foreground = MainWindow.Green,
            Background = Brushes.Gainsboro,
            ToolTip = "Relative root wall-clock elapsed within this history window",
        });
        return new Border { Child = panel, Margin = new Thickness(3, 0, 6, 0) };
    }

    private static void AddCell(Grid row, string text, int column, Brush foreground, FontWeight? weight = null, bool trimming = false)
    {
        var block = new TextBlock
        {
            Text = text,
            Foreground = foreground,
            FontWeight = weight ?? FontWeights.Normal,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = trimming ? TextTrimming.CharacterEllipsis : TextTrimming.None,
            ToolTip = trimming ? text : null,
            Margin = new Thickness(3, 0, 6, 0),
        };
        Grid.SetColumn(block, column);
        row.Children.Add(block);
    }

    private static string FilterName(FinishedHistoryFilter filter) => filter switch
    {
        FinishedHistoryFilter.All => "All",
        FinishedHistoryFilter.Succeeded => "Succeeded",
        FinishedHistoryFilter.Failed => "Failed",
        FinishedHistoryFilter.Cancelled => "Cancelled",
        _ => "Unknown",
    };

    private static string OutcomeName(FinishedOutcome outcome) => outcome switch
    {
        FinishedOutcome.Succeeded => "✓ Success",
        FinishedOutcome.Failed => "Failed",
        FinishedOutcome.Cancelled => "Cancelled",
        _ => "Unknown",
    };

    private static Brush OutcomeBrush(FinishedOutcome outcome) => outcome switch
    {
        FinishedOutcome.Succeeded => MainWindow.Green,
        FinishedOutcome.Failed => MainWindow.Red,
        FinishedOutcome.Cancelled => MainWindow.Orange,
        _ => MainWindow.Secondary,
    };

    private static string Seconds(double? seconds) =>
        seconds is { } value ? Presentation.Duration((long)Math.Round(value, MidpointRounding.AwayFromZero)) : "—";
}
