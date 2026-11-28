using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Shell;
using System.Windows.Threading;

namespace Tuna.Monitor;

/// <summary>
/// The monitor window: the connection banner and queue control, then the
/// running, queued and recently finished jobs. Job views are kept by id and
/// updated in place so a once-a-second refresh never swaps a button out
/// from under the pointer.
/// </summary>
internal sealed class MainWindow : Window
{
    internal static readonly System.Windows.Media.FontFamily Glyphs = new("Segoe Fluent Icons, Segoe MDL2 Assets");
    internal static readonly System.Windows.Media.FontFamily Mono = new("Cascadia Mono, Consolas");
    internal static readonly SolidColorBrush Secondary = Frozen(Color.FromRgb(110, 110, 115));
    internal static readonly SolidColorBrush Orange = Frozen(Color.FromRgb(201, 105, 0));
    internal static readonly SolidColorBrush Red = Frozen(Color.FromRgb(215, 0, 21));
    internal static readonly SolidColorBrush Green = Frozen(Color.FromRgb(36, 138, 61));

    private readonly MonitorSession session;
    private readonly string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    private readonly Ellipse bannerLight = new() { Width = 12, Height = 12, Margin = new Thickness(0, 0, 8, 0) };
    private readonly TextBlock bannerTitle = new() { FontWeight = FontWeights.SemiBold, FontSize = 15 };
    private readonly TextBlock bannerDetail = new() { Foreground = Secondary, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock statusLine = new() { TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock notice = new() { Foreground = Orange, TextWrapping = TextWrapping.Wrap };
    private readonly Button queueButton = new() { Padding = new Thickness(10, 2, 10, 2), MinWidth = 110 };
    private readonly Section running = new("Running", "No running jobs");
    private readonly Section queued = new("Queued", "Queue is empty");
    private readonly Section finished = new("Recently finished", "No retained finished jobs");
    private readonly StackPanel sections = new() { Margin = new Thickness(10, 4, 10, 10) };
    private readonly TextBlock controlError = new() { Foreground = Red, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(10, 6, 10, 8) };
    private readonly Border controlErrorBar;
    private readonly Dictionary<string, JobView> views = [];
    private readonly DispatcherTimer clock;
    private ControlAction? queueAction;
    private Indicator? shownIndicator;
    private ConfirmationDialog? dialog;
    private bool allowClose;

    public MainWindow(MonitorSession session, int port)
    {
        this.session = session;
        this.Port = port;
        this.Title = "Tuna monitor";
        this.Width = 760;
        this.Height = 720;
        this.MinWidth = 480;
        this.MinHeight = 320;
        this.FontFamily = new System.Windows.Media.FontFamily("Segoe UI");
        this.FontSize = 13;
        this.TaskbarItemInfo = new TaskbarItemInfo();

        this.queueButton.Click += (_, _) =>
        {
            if (this.queueAction is { } action)
            {
                this.session.Request(action);
            }
        };
        var titleRow = new DockPanel { LastChildFill = true };
        DockPanel.SetDock(this.queueButton, Dock.Right);
        titleRow.Children.Add(this.queueButton);
        var titleText = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleText.Children.Add(this.bannerLight);
        titleText.Children.Add(this.bannerTitle);
        titleRow.Children.Add(titleText);
        var header = new StackPanel { Margin = new Thickness(12, 10, 12, 10) };
        header.Children.Add(titleRow);
        header.Children.Add(this.bannerDetail);
        header.Children.Add(this.statusLine);
        header.Children.Add(this.notice);

        this.sections.Children.Add(this.running.Root);
        this.sections.Children.Add(this.queued.Root);
        this.sections.Children.Add(this.finished.Root);
        var scroller = new ScrollViewer
        {
            Content = this.sections,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        };
        this.controlErrorBar = new Border
        {
            BorderBrush = System.Windows.Media.Brushes.LightGray,
            BorderThickness = new Thickness(0, 1, 0, 0),
            Child = this.controlError,
        };

        var root = new DockPanel();
        var headerBar = new Border
        {
            BorderBrush = System.Windows.Media.Brushes.LightGray,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = header,
        };
        DockPanel.SetDock(headerBar, Dock.Top);
        DockPanel.SetDock(this.controlErrorBar, Dock.Bottom);
        root.Children.Add(headerBar);
        root.Children.Add(this.controlErrorBar);
        root.Children.Add(scroller);
        this.Content = root;

        this.session.Changed += this.OnChanged;
        this.clock = new DispatcherTimer(TimeSpan.FromSeconds(1), DispatcherPriority.Background, (_, _) => this.Refresh(), this.Dispatcher);
        this.Refresh();
    }

    public int Port { get; }

    /// <summary>Shows and activates the window, restoring it from the tray.</summary>
    public void Reveal()
    {
        this.Show();
        if (this.WindowState == WindowState.Minimized)
        {
            this.WindowState = WindowState.Normal;
        }
        _ = this.Activate();
    }

    /// <summary>Lets the next close really close instead of hiding to the tray.</summary>
    public void AllowClose() => this.allowClose = true;

    protected override void OnClosing(CancelEventArgs e)
    {
        if (!this.allowClose)
        {
            e.Cancel = true;
            this.Hide();
        }
        else
        {
            this.clock.Stop();
            this.session.Changed -= this.OnChanged;
        }
        base.OnClosing(e);
    }

    private static SolidColorBrush Frozen(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }

    private void OnChanged(object? sender, EventArgs args) =>
        this.Dispatcher.BeginInvoke(DispatcherPriority.Normal, this.Refresh);

    private void Refresh()
    {
        var state = this.session.State;
        var inFlight = this.session.InFlight;
        var now = DateTimeOffset.Now;

        var banner = Presentation.Banner(state, this.Port, now);
        this.bannerTitle.Text = banner.Title;
        this.bannerLight.Fill = banner.Tone switch
        {
            Tone.Error => Red,
            Tone.Warning => Orange,
            _ => state.IsLive ? Green : Secondary,
        };
        SetText(this.bannerDetail, banner.Detail);
        SetText(this.statusLine, Presentation.StatusLine(state));
        SetText(this.notice, state.Notice);

        this.queueAction = state.Status is null
            ? null
            : state.Status.QueueMode == QueueMode.Paused ? ControlAction.Resume : ControlAction.Pause;
        this.queueButton.Visibility = this.queueAction is null ? Visibility.Collapsed : Visibility.Visible;
        if (this.queueAction is not null)
        {
            this.queueButton.Content = this.queueAction.Title;
            this.queueButton.IsEnabled = state.IsLive && !inFlight.Contains(this.queueAction);
        }

        var seen = new HashSet<string>();
        uint? capacity = state.Status?.Capacity;
        this.running.Show(this.Views(state.Active, state, inFlight, capacity, now, seen));
        this.queued.Show(this.Views(state.Queue, state, inFlight, capacity, now, seen));
        this.finished.Show(this.Views(state.Recent, state, inFlight, capacity, now, seen));
        foreach (var gone in this.views.Keys.Where(id => !seen.Contains(id)).ToList())
        {
            _ = this.views.Remove(gone);
        }
        this.sections.Opacity = state.IsLive ? 1 : 0.55;

        SetText(this.controlError, state.ControlError);
        this.controlErrorBar.Visibility = this.controlError.Visibility;

        this.ShowIndicator(Presentation.Indicator(state), banner, state);
        this.ShowConfirmation();
    }

    private List<JobView> Views(
        IReadOnlyList<Job> jobs, MonitorState state, IReadOnlySet<ControlAction> inFlight, uint? capacity,
        DateTimeOffset now, HashSet<string> seen)
    {
        var result = new List<JobView>(jobs.Count);
        foreach (var job in jobs)
        {
            // Job ids are unique across sections; a job moving between them keeps its view.
            if (!seen.Add(job.JobId))
            {
                continue;
            }
            if (!this.views.TryGetValue(job.JobId, out var view))
            {
                view = new JobView(this.session);
                this.views[job.JobId] = view;
            }
            view.Update(
                Presentation.Row(job, capacity, now, this.home),
                ControlAction.JobActions(job, state.Queue),
                state.IsLive,
                inFlight);
            result.Add(view);
        }
        return result;
    }

    private void ShowIndicator(Indicator indicator, Banner banner, MonitorState state)
    {
        this.TaskbarItemInfo.Description = state.IsLive
            ? $"Tuna · {state.RunningCount} running · {state.QueuedCount} queued"
            : $"Tuna · {banner.Title}";
        if (indicator == this.shownIndicator)
        {
            return;
        }
        this.shownIndicator = indicator;
        using (var tile = TileRenderer.Tile(indicator, 64))
        {
            this.Icon = TileRenderer.ToImageSource(tile);
        }
        if (indicator.Badge is { } badge)
        {
            using var overlay = TileRenderer.Badge(badge, 32);
            this.TaskbarItemInfo.Overlay = TileRenderer.ToImageSource(overlay);
        }
        else
        {
            this.TaskbarItemInfo.Overlay = null;
        }
    }

    private void ShowConfirmation()
    {
        var pending = this.session.PendingConfirmation;
        if (pending?.Confirmation is { } confirmation && this.dialog is null)
        {
            this.dialog = new ConfirmationDialog(confirmation) { Owner = this.IsVisible ? this : null };
            var dialog = this.dialog;
            _ = this.Dispatcher.BeginInvoke(() =>
            {
                bool? confirmed = dialog.ShowDialog();
                this.dialog = null;
                if (confirmed == true)
                {
                    this.session.ConfirmPending();
                }
                else
                {
                    this.session.DismissPending();
                }
            });
        }
        else if (pending is null && this.dialog is { IsVisible: true } open)
        {
            open.Close();
        }
    }

    internal static void SetText(TextBlock block, string? text)
    {
        block.Text = text ?? string.Empty;
        block.Visibility = string.IsNullOrEmpty(text) ? Visibility.Collapsed : Visibility.Visible;
    }

    internal static Hyperlink Link(string text, Uri target, string? tip = null)
    {
        var link = new Hyperlink(new Run(text)) { NavigateUri = target, ToolTip = tip };
        link.RequestNavigate += (_, args) =>
        {
            _ = Process.Start(new ProcessStartInfo(args.Uri.IsFile ? args.Uri.LocalPath : args.Uri.AbsoluteUri) { UseShellExecute = true });
            args.Handled = true;
        };
        return link;
    }

    private sealed class Section
    {
        private readonly StackPanel jobs = new();
        private readonly TextBlock empty;

        public Section(string title, string emptyText)
        {
            this.empty = new TextBlock { Text = emptyText, Foreground = Secondary, Margin = new Thickness(0, 2, 0, 6) };
            this.Root.Children.Add(new TextBlock
            {
                Text = title,
                FontWeight = FontWeights.SemiBold,
                Foreground = Secondary,
                Margin = new Thickness(0, 10, 0, 4),
            });
            this.Root.Children.Add(this.empty);
            this.Root.Children.Add(this.jobs);
        }

        public StackPanel Root { get; } = new();

        public void Show(List<JobView> views)
        {
            this.empty.Visibility = views.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            for (int index = 0; index < views.Count; index++)
            {
                var element = views[index].Root;
                if (index < this.jobs.Children.Count && ReferenceEquals(this.jobs.Children[index], element))
                {
                    continue;
                }
                if (element.Parent is Panel parent)
                {
                    parent.Children.Remove(element);
                }
                this.jobs.Children.Insert(Math.Min(index, this.jobs.Children.Count), element);
            }
            while (this.jobs.Children.Count > views.Count)
            {
                this.jobs.Children.RemoveAt(this.jobs.Children.Count - 1);
            }
        }
    }
}
