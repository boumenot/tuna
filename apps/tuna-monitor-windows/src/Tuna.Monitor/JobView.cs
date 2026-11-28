using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace Tuna.Monitor;

/// <summary>One job's row, updated in place as the job changes.</summary>
internal sealed class JobView
{
    private readonly MonitorSession session;
    private readonly Border forced;
    private readonly TextBlock command = new()
    {
        FontFamily = MainWindow.Mono,
        TextTrimming = TextTrimming.CharacterEllipsis,
        TextWrapping = TextWrapping.Wrap,
        MaxHeight = 36,
    };
    private readonly TextBlock summary = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock links = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
    private readonly StackPanel notes = new();
    private readonly StackPanel actions = new() { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(8, 0, 0, 0) };
    private JobRow? shownRow;
    private IReadOnlyList<ControlAction> shownActions = [];

    public JobView(MonitorSession session)
    {
        this.session = session;
        this.forced = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(64, 255, 149, 0)),
            CornerRadius = new CornerRadius(3),
            Padding = new Thickness(4, 0, 4, 0),
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Top,
            ToolTip = "Force-started: admitted out of order, bypassing resource checks",
            Child = new TextBlock { Text = "FORCED", FontSize = 11, FontWeight = FontWeights.Bold },
        };
        var commandLine = new DockPanel();
        DockPanel.SetDock(this.forced, Dock.Left);
        commandLine.Children.Add(this.forced);
        commandLine.Children.Add(this.command);

        var text = new StackPanel();
        text.Children.Add(commandLine);
        text.Children.Add(this.summary);
        text.Children.Add(this.links);
        text.Children.Add(this.notes);

        var layout = new DockPanel();
        DockPanel.SetDock(this.actions, Dock.Right);
        layout.Children.Add(this.actions);
        layout.Children.Add(text);
        this.Root = new Border
        {
            Padding = new Thickness(8, 6, 8, 6),
            Margin = new Thickness(0, 0, 0, 4),
            BorderBrush = Brushes.Gainsboro,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(4),
            Child = layout,
        };
    }

    public Border Root { get; }

    public void Update(JobRow row, IReadOnlyList<ControlAction> available, bool live, IReadOnlySet<ControlAction> inFlight)
    {
        if (!this.SameRow(row))
        {
            this.forced.Visibility = row.Forced ? Visibility.Visible : Visibility.Collapsed;
            this.command.Text = row.Command;
            this.command.ToolTip = row.Command;
            this.summary.Text = row.Summary;
            this.ShowLinks(row);
            this.ShowNotes(row);
            this.shownRow = row;
        }
        if (!available.SequenceEqual(this.shownActions))
        {
            this.actions.Children.Clear();
            foreach (var action in available)
            {
                var button = new Button
                {
                    Content = action.Glyph,
                    FontFamily = MainWindow.Glyphs,
                    FontSize = 14,
                    Width = 28,
                    Height = 28,
                    Margin = new Thickness(3, 0, 0, 0),
                    ToolTip = action.Title,
                    Tag = action,
                };
                System.Windows.Automation.AutomationProperties.SetName(button, action.Title);
                button.Click += (_, _) => this.session.Request(action);
                this.actions.Children.Add(button);
            }
            this.shownActions = available;
        }
        foreach (Button button in this.actions.Children)
        {
            button.IsEnabled = live && !inFlight.Contains((ControlAction)button.Tag);
        }
    }

    private bool SameRow(JobRow row) =>
        this.shownRow is { } shown
        && shown with { Details = row.Details, Warnings = row.Warnings } == row
        && shown.Details.SequenceEqual(row.Details)
        && shown.Warnings.SequenceEqual(row.Warnings);

    private void ShowLinks(JobRow row)
    {
        this.links.Inlines.Clear();
        void Separate()
        {
            if (this.links.Inlines.Count > 0)
            {
                this.links.Inlines.Add(new Run("  ·  ") { Foreground = MainWindow.Secondary });
            }
        }
        if (row.Worklog is { } worklog)
        {
            Separate();
            this.links.Inlines.Add(worklog.Url is { Scheme: "https" } url
                ? MainWindow.Link(worklog.QualifiedLabel, url, url.AbsoluteUri)
                : new Run(worklog.QualifiedLabel));
        }
        if (row.Session is { } agent)
        {
            Separate();
            this.links.Inlines.Add(agent.Url is { } url
                ? MainWindow.Link($"Copilot session {agent.Id[..Math.Min(8, agent.Id.Length)]}", url, $"Open session {agent.Id} in the GitHub Copilot app")
                : new Run($"Agent session {agent.Id}") { Foreground = MainWindow.Secondary });
        }
        if (row.Cwd is { } cwd && Uri.TryCreate(cwd, UriKind.Absolute, out var directory) && directory.IsFile)
        {
            Separate();
            this.links.Inlines.Add(MainWindow.Link(row.CwdDisplay ?? cwd, directory, "Open the working directory in File Explorer"));
        }
        this.links.Visibility = this.links.Inlines.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ShowNotes(JobRow row)
    {
        this.notes.Children.Clear();
        foreach (var detail in row.Details)
        {
            this.notes.Children.Add(new TextBlock { Text = detail, FontSize = 12, Foreground = MainWindow.Secondary, TextWrapping = TextWrapping.Wrap });
        }
        foreach (var warning in row.Warnings)
        {
            var line = new TextBlock { FontSize = 12, Foreground = MainWindow.Orange, TextWrapping = TextWrapping.Wrap };
            line.Inlines.Add(new Run("\uE7BA ") { FontFamily = MainWindow.Glyphs });
            line.Inlines.Add(new Run(warning));
            this.notes.Children.Add(line);
        }
    }
}
