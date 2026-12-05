using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Automation;

namespace Tuna.Monitor;

internal sealed class ActiveWorkView
{
    private const int SlotCellLimit = 32;

    private readonly MonitorSession session;
    private readonly string home;
    private readonly ToggleButton runningTab = new() { Content = "Running", Padding = new Thickness(10, 4, 10, 4) };
    private readonly ToggleButton queueTab = new() { Content = "Queued", Padding = new Thickness(10, 4, 10, 4), Margin = new Thickness(4, 0, 0, 0) };
    private readonly ToggleButton attentionTab = new() { Content = "Attention", Padding = new Thickness(10, 4, 10, 4), Margin = new Thickness(4, 0, 0, 0) };
    private readonly TextBlock status = new() { Foreground = MainWindow.Secondary, Margin = new Thickness(0, 6, 0, 6) };
    private readonly StackPanel capacityStrip = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 2, 0, 8) };
    private readonly List<Button> capacityCells = [];
    private readonly TextBlock capacityLabel = new() { Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
    private readonly StackPanel admissionStrip = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 2, 0, 8) };
    private readonly Dictionary<string, Button> admissionButtons = new(StringComparer.Ordinal);
    private readonly TextBlock admissionTitle = new() { Text = "Queue order: ", Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock admissionMore = new() { Foreground = MainWindow.Secondary, VerticalAlignment = VerticalAlignment.Center };
    private readonly StackPanel worklogMatrix = new() { Margin = new Thickness(8, 4, 8, 8) };
    private readonly Expander worklogExpander;
    private readonly ListBox jobs = new() { BorderThickness = new Thickness(0), Background = Brushes.Transparent };
    private readonly TextBlock inspectorEmpty = new()
    {
        Text = "Select running or queued work to inspect it and access its controls.",
        Foreground = MainWindow.Secondary,
        TextWrapping = TextWrapping.Wrap,
        Margin = new Thickness(8),
    };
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
    private readonly WrapPanel actions = new() { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 8, 0, 0) };
    private IReadOnlyList<ControlAction> shownActions = [];
    private MonitorState? state;
    private IReadOnlySet<ControlAction> inFlight = new HashSet<ControlAction>();
    private bool showQueue;
    private bool showAttention;
    private bool updatingItems;
    private string? selectedJobId;

    public ActiveWorkView(MonitorSession session, string home)
    {
        this.session = session;
        this.home = home;
        this.runningTab.Click += (_, _) =>
        {
            this.showQueue = false;
            this.showAttention = false;
            this.Refresh();
        };
        this.queueTab.Click += (_, _) =>
        {
            this.showQueue = true;
            this.showAttention = false;
            this.Refresh();
        };
        this.attentionTab.Click += (_, _) =>
        {
            this.showQueue = false;
            this.showAttention = true;
            this.Refresh();
        };
        this.jobs.SelectionChanged += (_, _) =>
        {
            if (this.updatingItems)
            {
                return;
            }
            this.selectedJobId = this.SelectedJob()?.JobId;
            this.ShowInspector();
        };
        this.jobs.ItemContainerStyle = new Style(typeof(ListBoxItem));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(0)));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.MarginProperty, new Thickness(0)));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(0)));
        this.jobs.ItemContainerStyle.Setters.Add(new Setter(Control.FocusVisualStyleProperty, null));
        this.worklogExpander = new Expander
        {
            Header = "Worklog activity",
            Content = new ScrollViewer
            {
                Content = this.worklogMatrix,
                MaxHeight = 120,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            },
            IsExpanded = false,
            Margin = new Thickness(0, 0, 0, 8),
        };
        this.worklogExpander.Expanded += (_, _) =>
        {
            if (this.state is { } current)
            {
                this.ShowWorklogMatrix(current);
            }
        };
        this.worklogExpander.Collapsed += (_, _) => this.worklogMatrix.Children.Clear();

        var tabs = new StackPanel { Orientation = Orientation.Horizontal };
        tabs.Children.Add(this.runningTab);
        tabs.Children.Add(this.queueTab);
        tabs.Children.Add(this.attentionTab);
        var top = new StackPanel();
        top.Children.Add(new TextBlock { Text = "Running and queued", FontSize = 17, FontWeight = FontWeights.SemiBold });
        top.Children.Add(tabs);
        top.Children.Add(this.status);
        this.capacityStrip.Children.Add(this.capacityLabel);
        top.Children.Add(this.capacityStrip);
        this.admissionStrip.Children.Add(this.admissionTitle);
        this.admissionStrip.Children.Add(this.admissionMore);
        top.Children.Add(new ScrollViewer
        {
            Content = this.admissionStrip,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        });
        top.Children.Add(this.worklogExpander);

        var inspector = new StackPanel { Margin = new Thickness(12) };
        inspector.Children.Add(this.inspectorEmpty);
        inspector.Children.Add(this.inspectorTitle);
        inspector.Children.Add(this.inspectorCommand);
        inspector.Children.Add(this.inspectorDetails);
        inspector.Children.Add(this.actions);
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

    /// <summary>Shows a fixture's tab, selection and worklog activity.</summary>
    public void ShowFixture(MonitorFixtureView view)
    {
        this.showQueue = view.Tab == ActiveTab.Queued;
        this.showAttention = view.Tab == ActiveTab.Attention;
        this.selectedJobId = view.SelectedJobId;
        this.worklogExpander.IsExpanded = view.WorklogExpanded;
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
        this.runningTab.Content = $"Active  {state.Active.Count}";
        this.queueTab.Content = $"Queued  {state.Queue.Count}";
        var attention = this.AttentionJobs(state);
        this.attentionTab.Content = $"Attention  {attention.Count}";
        this.runningTab.IsChecked = !this.showQueue && !this.showAttention;
        this.queueTab.IsChecked = this.showQueue;
        this.attentionTab.IsChecked = this.showAttention;
        var overCapacity = state.Status is { } status && state.Occupied > status.Capacity ? " · over capacity" : "";
        var capacity = state.Status is { } currentStatus ? $"{state.Occupied}/{currentStatus.Capacity}" : $"{state.Occupied}/?";
        this.status.Text = $"Capacity {capacity}{overCapacity} · {state.RunningCount} running · {state.QueuedCount} queued · queue {Presentation.QueueStateName(state.CurrentQueueState).ToLowerInvariant()}";
        this.ShowCapacity(state);
        this.ShowAdmission(state);
        if (this.worklogExpander.IsExpanded)
        {
            this.ShowWorklogMatrix(state);
        }

        this.ShowJobs(state);
        this.ShowInspector();
    }

    private IReadOnlyList<Job> AttentionJobs(MonitorState state) =>
        state.Active.Concat(state.Queue)
            .Where(job => Presentation.Row(job, state.Status?.Capacity, Presentation.ObservationTime(state, MainWindow.Clock()), this.home).Warnings.Count > 0)
            .ToArray();

    private void ShowAdmission(MonitorState state)
    {
        var jobs = state.Queue.Take(12).ToArray();
        var ids = jobs.Select(job => job.JobId).ToHashSet(StringComparer.Ordinal);
        foreach (var id in this.admissionButtons.Keys.Where(id => !ids.Contains(id)).ToArray())
        {
            this.admissionStrip.Children.Remove(this.admissionButtons[id]);
            this.admissionButtons.Remove(id);
        }
        this.admissionTitle.Visibility = jobs.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        this.admissionMore.Text = state.Queue.Count > jobs.Length ? $" +{state.Queue.Count - jobs.Length}" : "";
        var index = 1;
        foreach (var job in jobs)
        {
            if (!this.admissionButtons.TryGetValue(job.JobId, out var button))
            {
                button = new Button
                {
                    Margin = new Thickness(0, 0, 4, 0),
                    Padding = new Thickness(5, 2, 5, 2),
                    Tag = job.JobId,
                };
                button.Click += (_, _) =>
                {
                    this.showQueue = true;
                    this.showAttention = false;
                    this.selectedJobId = (string)button.Tag;
                    this.Refresh();
                };
                this.admissionButtons.Add(job.JobId, button);
            }
            var oldIndex = this.admissionStrip.Children.IndexOf(button);
            if (oldIndex != index)
            {
                if (oldIndex >= 0)
                {
                    this.admissionStrip.Children.RemoveAt(oldIndex);
                }
                this.admissionStrip.Children.Insert(index, button);
            }
            index++;
            button.Content = job.HasQueuePosition ? $"#{job.QueuePosition + 1}" : "queued";
            button.ToolTip = $"Queue order: {job.Command}";
        }
    }

    private void ShowCapacity(MonitorState state)
    {
        if (state.Status is not { Capacity: > 0 } status)
        {
            foreach (var cell in this.capacityCells)
            {
                this.capacityStrip.Children.Remove(cell);
            }
            this.capacityCells.Clear();
            this.capacityLabel.Text = "Capacity unavailable";
            return;
        }

        var cells = (int)Math.Min(status.Capacity, SlotCellLimit);
        while (this.capacityCells.Count > cells)
        {
            var last = this.capacityCells[^1];
            this.capacityStrip.Children.Remove(last);
            this.capacityCells.RemoveAt(this.capacityCells.Count - 1);
        }
        while (this.capacityCells.Count < cells)
        {
            var cell = new Button
            {
                Width = 12,
                Height = 14,
                Margin = new Thickness(1, 0, 1, 0),
                Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
            };
            cell.Click += (_, _) =>
            {
                if (cell.Tag is string id)
                {
                    this.showQueue = false;
                    this.showAttention = false;
                    this.selectedJobId = id;
                    this.Refresh();
                }
            };
            this.capacityStrip.Children.Insert(this.capacityCells.Count, cell);
            this.capacityCells.Add(cell);
        }
        var occupiedFraction = (double)state.Occupied / status.Capacity;
        for (var index = 0; index < cells; index++)
        {
            var start = index / (double)cells;
            var end = (index + 1d) / cells;
            var filled = occupiedFraction >= end;
            var partial = !filled && occupiedFraction > start;
            var cell = this.capacityCells[index];
            cell.Background = filled ? MainWindow.Green : partial ? MainWindow.Orange : Brushes.Gainsboro;
            var first = (ulong)index * status.Capacity;
            var last = (ulong)(index + 1) * status.Capacity;
            ulong offset = 0;
            Job? owner = null;
            foreach (var job in state.Active)
            {
                var next = offset + job.Weight;
                if (first >= offset * (uint)cells && last <= next * (uint)cells && first < next * (uint)cells)
                {
                    owner = job;
                    break;
                }
                offset = next;
            }
            cell.Tag = owner?.JobId;
            cell.Focusable = owner is not null;
            cell.ToolTip = owner is null
                ? $"{state.Occupied} of {status.Capacity} capacity in use"
                : $"Select {owner.Command}";
            AutomationProperties.SetName(cell, owner is null ? "Capacity" : $"Select {owner.Command}");
        }
        this.capacityLabel.Text = $"{state.Occupied}/{status.Capacity} slots in use";
    }

    private void ShowWorklogMatrix(MonitorState state)
    {
        this.worklogMatrix.Children.Clear();
        var groups = state.Active.Concat(state.Queue)
            .GroupBy(WorklogIdentity)
            .Select(group => new
            {
                group.Key.Label,
                Active = group.Count(job => job.State != JobState.Queued),
                Queued = group.Count(job => job.State == JobState.Queued),
            })
            .OrderByDescending(group => group.Active + group.Queued)
            .ThenBy(group => group.Label, StringComparer.OrdinalIgnoreCase)
            .ToArray();
        foreach (var group in groups.Take(100))
        {
            this.worklogMatrix.Children.Add(new TextBlock
            {
                Text = $"{group.Label}  ·  {group.Active} active / {group.Queued} queued",
                TextTrimming = TextTrimming.CharacterEllipsis,
                ToolTip = group.Label,
                Margin = new Thickness(0, 2, 0, 2),
            });
        }
        if (groups.Length > 100)
        {
            this.worklogMatrix.Children.Add(new TextBlock
            {
                Text = $"…and {groups.Length - 100} more worklog groups",
                Foreground = MainWindow.Secondary,
            });
        }
    }

    private void ShowJobs(MonitorState state)
    {
        var oldId = this.selectedJobId;
        var source = this.showAttention ? this.AttentionJobs(state) : this.showQueue ? state.Queue : state.Active;
        var observedAt = Presentation.ObservationTime(state, MainWindow.Clock());
        var maxAge = source
            .Select(job => Presentation.RuntimeOrWaitSeconds(job, observedAt))
            .Where(age => age is not null)
            .Select(age => age!.Value)
            .DefaultIfEmpty(0)
            .Max();
        var existing = this.jobs.Items.OfType<ListBoxItem>()
            .Where(item => item.Tag is Job)
            .ToDictionary(item => ((Job)item.Tag).JobId, StringComparer.Ordinal);
        uint activeBefore = 0;
        var index = 0;
        this.updatingItems = true;
        foreach (var job in source)
        {
            if (!existing.Remove(job.JobId, out var item))
            {
                item = new ListBoxItem();
            }
            item.Tag = job;
            item.Content = this.JobRow(job, state, activeBefore, maxAge, observedAt);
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
            if (job.State != JobState.Queued)
            {
                activeBefore += job.Weight;
            }
        }
        foreach (var item in existing.Values)
        {
            this.jobs.Items.Remove(item);
        }
        if (oldId is not null)
        {
            this.jobs.SelectedItem = this.jobs.Items
                .OfType<ListBoxItem>()
                .FirstOrDefault(item => (item.Tag as Job)?.JobId == oldId);
        }
        if (this.jobs.SelectedItem is null && this.jobs.Items.Count > 0)
        {
            this.jobs.SelectedIndex = 0;
        }
        this.updatingItems = false;
        this.selectedJobId = this.SelectedJob()?.JobId;
        if (this.jobs.Items.Count == 0)
        {
            this.inspectorEmpty.Text = this.showAttention ? "No jobs need attention." : this.showQueue ? "Queue is empty." : "No running or reserved jobs.";
        }
    }

    private Border JobRow(Job job, MonitorState state, uint activeBefore, double maxAge, DateTimeOffset? observedAt)
    {
        var summary = Presentation.Row(job, state.Status?.Capacity, observedAt, this.home);
        var queued = job.State == JobState.Queued;
        var row = new Grid { Margin = new Thickness(0, 0, 0, 2), MinHeight = 38 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(76) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(136) });
        var marker = queued
            ? job.HasQueuePosition ? $"#{job.QueuePosition + 1}" : "queued"
            : this.showAttention ? "active" : job.Weight > 0 ? $"slot {activeBefore + 1}–{activeBefore + job.Weight}" : "active";
        if (summary.Forced)
        {
            marker = "forced";
        }
        AddCell(row, marker, 0, queued ? MainWindow.Secondary : MainWindow.Green, FontWeights.SemiBold);
        AddCell(row, job.Command, 1, Brushes.Black, trimming: true);
        var side = queued
            ? $"priority {job.Priority} · waiting {QueuedAge(job, observedAt)}"
            : summary.Summary;
        var sidePanel = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        sidePanel.Children.Add(new TextBlock
        {
            Text = side,
            Foreground = MainWindow.Secondary,
            TextTrimming = TextTrimming.CharacterEllipsis,
            ToolTip = side,
        });
        if (Presentation.RuntimeOrWaitSeconds(job, observedAt) is { } age)
        {
            sidePanel.Children.Add(new ProgressBar
            {
                Height = 4,
                Width = 120,
                Maximum = 100,
                Value = maxAge > 0 ? Math.Clamp(age / maxAge * 100, 0, 100) : 0,
                Foreground = queued ? MainWindow.Orange : MainWindow.Green,
                Background = Brushes.Gainsboro,
                ToolTip = "Relative elapsed time among current jobs; not a start-time estimate",
            });
        }
        Grid.SetColumn(sidePanel, 2);
        row.Children.Add(sidePanel);
        var details = new StackPanel();
        details.Children.Add(row);
        if (summary.Warnings.Count > 0)
        {
            details.Children.Add(new TextBlock
            {
                Text = summary.Warnings[0],
                Foreground = MainWindow.Orange,
                FontSize = 11,
                TextTrimming = TextTrimming.CharacterEllipsis,
                ToolTip = string.Join(Environment.NewLine, summary.Warnings),
                Margin = new Thickness(82, 0, 4, 1),
            });
        }
        return new Border
        {
            BorderBrush = Brushes.Gainsboro,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(5, 3, 5, 3),
            Child = details,
            ToolTip = job.Command,
        };
    }

    private void ShowInspector()
    {
        var job = this.SelectedJob();
        this.inspectorEmpty.Visibility = job is null ? Visibility.Visible : Visibility.Collapsed;
        this.inspectorTitle.Visibility = job is null ? Visibility.Collapsed : Visibility.Visible;
        this.inspectorCommand.Visibility = job is null ? Visibility.Collapsed : Visibility.Visible;
        this.actions.Visibility = job is null ? Visibility.Collapsed : Visibility.Visible;
        if (job is null || this.state is not { } state)
        {
            this.inspectorDetails.Children.Clear();
            this.inspectorDetails.Tag = null;
            this.actions.Children.Clear();
            this.shownActions = [];
            return;
        }

        var row = Presentation.Row(job, state.Status?.Capacity, Presentation.ObservationTime(state, MainWindow.Clock()), this.home);
        this.inspectorTitle.Text = $"{Presentation.StateName(job.State)}{(job.Forced ? " · force-started" : "")} · {job.JobId}";
        this.inspectorTitle.Foreground = job.State == JobState.Queued ? MainWindow.Secondary : MainWindow.Green;
        if (this.inspectorCommand.Text != job.Command)
        {
            this.inspectorCommand.Text = job.Command;
        }
        if (!this.inspectorDetails.IsKeyboardFocusWithin || !Equals(this.inspectorDetails.Tag, job.JobId))
        {
            this.UpdateInspectorDetails(job, row);
        }

        var available = ControlAction.JobActions(job, state.Queue);
        if (!available.SequenceEqual(this.shownActions))
        {
            this.actions.Children.Clear();
            foreach (var action in available)
            {
                var button = new Button
                {
                    Content = action.Title,
                    Padding = new Thickness(8, 4, 8, 4),
                    Margin = new Thickness(0, 0, 5, 5),
                    ToolTip = action.Title,
                    Tag = action,
                };
                button.Click += (_, _) => this.session.Request(action);
                this.actions.Children.Add(button);
            }
            this.shownActions = available;
        }
        foreach (Button button in this.actions.Children)
        {
            button.IsEnabled = state.IsLive && !this.inFlight.Contains((ControlAction)button.Tag);
        }
    }

    private void UpdateInspectorDetails(Job job, JobRow row)
    {
        this.inspectorDetails.Children.Clear();
        this.inspectorDetails.Tag = job.JobId;
        this.inspectorDetails.Children.Add(new TextBlock { Text = row.Summary, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 3, 0, 4) });
        foreach (var warning in row.Warnings)
        {
            this.inspectorDetails.Children.Add(new TextBlock { Text = warning, Foreground = MainWindow.Orange, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 2) });
        }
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
        if (job.CancelReason.Length > 0)
        {
            this.inspectorDetails.Children.Add(new TextBlock { Text = $"Cancel reason: {job.CancelReason}", TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 2) });
        }

    }

    private Job? SelectedJob() => (this.jobs.SelectedItem as ListBoxItem)?.Tag as Job;

    private static string QueuedAge(Job job, DateTimeOffset? observedAt) =>
        job.QueuedAt is { } queued && observedAt is { } time
            ? Presentation.Age(queued.ToDateTimeOffset(), time)
            : "time unknown";

    private static (string Label, string Identity) WorklogIdentity(Job job)
    {
        var reference = WorklogReference.From(job);
        if (reference is not null)
        {
            var cwd = reference.Repository is null && job.HasCwd ? job.Cwd : "";
            var cwdLabel = cwd.Length > 0 ? $" · {cwd}" : "";
            var label = reference.Repository is null
                ? $"{reference.Label} · repository unknown{cwdLabel}"
                : reference.QualifiedLabel;
            return (label, $"{reference.Repository}#{reference.Number}|{cwd}");
        }

        var attribution = job.Attribution;
        if (attribution is { HasWorklog: true })
        {
            var repository = attribution.HasRepository ? attribution.Repository : "";
            var cwd = repository.Length == 0 && job.HasCwd ? job.Cwd : "";
            var cwdLabel = cwd.Length > 0 ? $" · {cwd}" : "";
            var label = repository.Length > 0
                ? $"{repository} · {attribution.Worklog}"
                : $"{attribution.Worklog} · repository unknown{cwdLabel}";
            return (label, $"{repository}|{attribution.Worklog}|{cwd}");
        }
        return ("No worklog", "");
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
}
