using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Shell;
using System.Windows.Threading;

namespace Tuna.Monitor;

/// <summary>
/// The monitor window: connection and queue controls above compact workspaces
/// for active work, finished history and workload analytics.
/// </summary>
internal sealed class MainWindow : Window, IMonitorSurface
{
    internal static readonly System.Windows.Media.FontFamily Glyphs = new("Segoe Fluent Icons, Segoe MDL2 Assets");
    internal static readonly System.Windows.Media.FontFamily Mono = new("Cascadia Mono, Consolas");
    internal static readonly SolidColorBrush Secondary = Frozen(Color.FromRgb(110, 110, 115));
    internal static readonly SolidColorBrush Orange = Frozen(Color.FromRgb(201, 105, 0));
    internal static readonly SolidColorBrush Red = Frozen(Color.FromRgb(215, 0, 21));
    internal static readonly SolidColorBrush Green = Frozen(Color.FromRgb(36, 138, 61));
    internal static readonly SolidColorBrush Blue = Frozen(Color.FromRgb(0, 122, 255));
    internal static readonly SolidColorBrush Rule = Frozen(Color.FromRgb(225, 225, 228));
    internal static readonly SolidColorBrush Panel = Frozen(Color.FromRgb(246, 246, 247));
    internal static readonly SolidColorBrush Track = Frozen(Color.FromRgb(232, 232, 235));

    /// <summary>A borderless button template: a border around the content, without system chrome.</summary>
    internal static readonly ControlTemplate FlatTemplate = CreateFlatTemplate();

    private readonly MonitorSession session;
    private readonly string home;
    private readonly Ellipse bannerLight = new() { Width = 12, Height = 12, Margin = new Thickness(0, 0, 8, 0) };
    private readonly TextBlock bannerTitle = new() { FontWeight = FontWeights.Bold, FontSize = 17 };
    private readonly TextBlock bannerDetail = new() { Foreground = Secondary, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock statusLine = new() { TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock queueLine = new() { Foreground = Orange, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock notice = new() { Foreground = Orange, TextWrapping = TextWrapping.Wrap };
    private readonly Button queueButton = new() { Padding = new Thickness(10, 2, 10, 2), MinWidth = 110 };
    private readonly ActiveWorkView active;
    private readonly FinishedHistoryView finished;
    private readonly WorkloadView workload;
    private readonly TabControl workspaces = new();
    private readonly TextBlock controlError = new() { Foreground = Red, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(10, 6, 10, 8) };
    private readonly Border controlErrorBar;
    private readonly DispatcherTimer clock;
    private readonly MonitorRefresh refresh;
    private ControlAction? queueAction;
    private Indicator? shownIndicator;
    private ConfirmationDialog? dialog;
    private bool allowClose;

    /// <param name="fixture">For fixture renders: the home directory and view to show.</param>
    public MainWindow(MonitorSession session, int port, MonitorFixture? fixture = null)
    {
        this.session = session;
        this.Port = port;
        this.home = fixture?.Home ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        this.active = new ActiveWorkView(session, this.home);
        this.finished = new FinishedHistoryView(session, this.home, live: fixture is null, new OutputPreferences(fixture?.View));
        this.workload = new WorkloadView(session, live: fixture is null);
        var version = typeof(MainWindow).Assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion
            ?? throw new InvalidOperationException("Tuna Monitor has no informational version.");
        this.Title = $"Tuna Monitor {version}";
        this.Width = 1080;
        this.Height = 760;
        this.MinWidth = 760;
        this.MinHeight = 480;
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
        header.Children.Add(this.queueLine);
        header.Children.Add(this.notice);

        this.workspaces.Margin = new Thickness(8, 2, 8, 8);
        this.workspaces.Items.Add(new TabItem { Header = "Running & queued", Content = this.active.Root });
        this.workspaces.Items.Add(new TabItem { Header = "Recently finished", Content = this.finished.Root });
        this.workspaces.Items.Add(new TabItem { Header = "Workload", Content = this.workload.Root });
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
        root.Children.Add(this.workspaces);
        this.Content = root;

        if (fixture is not null)
        {
            this.active.ShowFixture(fixture.View);
            this.finished.ShowFixture(fixture.View);
            this.workload.ShowFixture(fixture.View);
            this.workspaces.SelectedIndex = fixture.View.Page switch
            {
                MonitorPage.Finished => 1,
                MonitorPage.Workload => 2,
                _ => 0,
            };
        }
        this.refresh = new MonitorRefresh(this, () => this.session.State, this.SelectedPage, clockEnabled: fixture is null);
        this.clock = new DispatcherTimer(TimeSpan.FromSeconds(1), DispatcherPriority.Background, (_, _) => this.refresh.Tick(), this.Dispatcher);
        this.clock.Stop();
        this.ShowWorkload();
        this.workspaces.SelectionChanged += (_, args) =>
        {
            if (args.OriginalSource == this.workspaces)
            {
                this.ShowWorkload();
                this.refresh.ShowPage(this.SelectedPage);
            }
        };
        this.IsVisibleChanged += (_, _) => this.OnShownChanged();
        this.StateChanged += (_, _) => this.OnShownChanged();
        this.session.Changed += this.OnChanged;
        this.refresh.Changed();
    }

    /// <summary>The time the monitor shows; fixture renders fix it.</summary>
    internal static Func<DateTimeOffset> Clock { get; set; } = () => DateTimeOffset.Now;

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

    internal static SolidColorBrush Frozen(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }

    /// <summary>The brush's colour at the given opacity.</summary>
    internal static SolidColorBrush Tint(SolidColorBrush brush, double opacity) =>
        Frozen(Color.FromArgb((byte)Math.Round(255 * opacity), brush.Color.R, brush.Color.G, brush.Color.B));

    internal static Button FlatButton(object content) => new()
    {
        Content = content,
        Template = FlatTemplate,
        Background = Brushes.Transparent,
        BorderBrush = Brushes.Transparent,
        BorderThickness = new Thickness(0),
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Center,
        Cursor = System.Windows.Input.Cursors.Hand,
    };

    private static ControlTemplate CreateFlatTemplate()
    {
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        border.SetValue(Border.BorderBrushProperty, new TemplateBindingExtension(Control.BorderBrushProperty));
        border.SetValue(Border.BorderThicknessProperty, new TemplateBindingExtension(Control.BorderThicknessProperty));
        border.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(4));
        border.SetValue(UIElement.SnapsToDevicePixelsProperty, true);
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(FrameworkElement.HorizontalAlignmentProperty, new TemplateBindingExtension(Control.HorizontalContentAlignmentProperty));
        presenter.SetValue(FrameworkElement.VerticalAlignmentProperty, new TemplateBindingExtension(Control.VerticalContentAlignmentProperty));
        border.AppendChild(presenter);
        var template = new ControlTemplate(typeof(Button)) { VisualTree = border };
        template.Seal();
        return template;
    }

    private MonitorPage SelectedPage => this.workspaces.SelectedIndex switch
    {
        1 => MonitorPage.Finished,
        2 => MonitorPage.Workload,
        _ => MonitorPage.Active,
    };

    void IMonitorSurface.RefreshAll()
    {
        var state = this.session.State;
        var inFlight = this.session.InFlight;
        var banner = this.ShowBanner(state);
        var status = Presentation.StatusLine(state)?.Split('\n', 2);
        SetText(this.statusLine, status?[0]);
        SetText(this.queueLine, status is { Length: 2 } ? status[1] : null);
        SetText(this.notice, state.Notice);

        this.queueAction = Presentation.QueueAction(state.Status);
        this.queueButton.Visibility = this.queueAction is null ? Visibility.Collapsed : Visibility.Visible;
        if (this.queueAction is not null)
        {
            this.queueButton.Content = this.queueAction.Title;
            this.queueButton.IsEnabled = state.IsLive && !inFlight.Contains(this.queueAction);
        }

        this.active.Update(state, inFlight);
        this.finished.Update(state);
        this.workload.Update(state);
        this.workspaces.Opacity = state.IsLive ? 1 : 0.6;

        SetText(this.controlError, state.ControlError);
        this.controlErrorBar.Visibility = this.controlError.Visibility;

        this.ShowIndicator(Presentation.Indicator(state), banner, state);
        this.ShowConfirmation();
    }

    void IMonitorSurface.RefreshHeader() => this.ShowBanner(this.session.State);

    void IMonitorSurface.RefreshPage(MonitorPage page)
    {
        var state = this.session.State;
        switch (page)
        {
            case MonitorPage.Finished:
                this.finished.Update(state);
                break;
            case MonitorPage.Workload:
                this.workload.Update(state);
                break;
            default:
                this.active.Update(state, this.session.InFlight);
                break;
        }
    }

    void IMonitorSurface.RefreshIndicator()
    {
        var state = this.session.State;
        this.ShowIndicator(Presentation.Indicator(state), Presentation.Banner(state, this.Port, Clock()), state);
        this.ShowConfirmation();
    }

    void IMonitorSurface.SetClockRunning(bool running) => this.clock.IsEnabled = running;

    private void OnChanged(object? sender, EventArgs args) =>
        this.Dispatcher.BeginInvoke(DispatcherPriority.Normal, this.refresh.Changed);

    /// <summary>Hidden to the tray or minimized: the clock and workload queries stop until it is shown.</summary>
    private void OnShownChanged()
    {
        this.refresh.SetShown(this.IsVisible && this.WindowState != WindowState.Minimized);
        this.ShowWorkload();
    }

    private void ShowWorkload() => this.workload.SetVisible(this.workspaces.SelectedIndex == 2 && this.refresh.Shown);

    private Banner ShowBanner(MonitorState state)
    {
        var banner = Presentation.Banner(state, this.Port, Clock());
        this.bannerTitle.Text = banner.Title;
        this.bannerLight.Fill = banner.Tone switch
        {
            Tone.Error => Red,
            Tone.Warning => Orange,
            _ => state.IsLive ? Green : Secondary,
        };
        SetText(this.bannerDetail, banner.Detail);
        return banner;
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

}
