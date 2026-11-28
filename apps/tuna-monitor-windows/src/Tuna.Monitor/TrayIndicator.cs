using System.Windows;
using System.Windows.Threading;
using Forms = System.Windows.Forms;

namespace Tuna.Monitor;

/// <summary>
/// The notification-area icon: the indicator tile, a tooltip with the
/// broker's state and a menu to show the window, pause or resume the queue
/// and exit.
/// </summary>
internal sealed class TrayIndicator : IDisposable
{
    private const int TooltipLimit = 127;

    private readonly MonitorSession session;
    private readonly MainWindow window;
    private readonly Application application;
    private readonly Forms.NotifyIcon icon;
    private readonly Forms.ToolStripMenuItem queueItem;
    private System.Drawing.Icon? current;
    private Indicator? shown;

    public TrayIndicator(MonitorSession session, MainWindow window, Application application)
    {
        this.session = session;
        this.window = window;
        this.application = application;
        this.queueItem = new Forms.ToolStripMenuItem(ControlAction.Pause.Title, null, (_, _) => this.ToggleQueue());
        var menu = new Forms.ContextMenuStrip();
        _ = menu.Items.Add(new Forms.ToolStripMenuItem("Show monitor", null, (_, _) => this.window.Reveal()));
        _ = menu.Items.Add(this.queueItem);
        _ = menu.Items.Add(new Forms.ToolStripSeparator());
        _ = menu.Items.Add(new Forms.ToolStripMenuItem("Exit", null, (_, _) => this.Exit()));
        this.icon = new Forms.NotifyIcon { ContextMenuStrip = menu, Text = "Tuna monitor", Visible = true };
        this.icon.MouseClick += (_, args) =>
        {
            if (args.Button == Forms.MouseButtons.Left)
            {
                this.window.Reveal();
            }
        };
        this.session.Changed += this.OnChanged;
        this.Refresh();
    }

    public void Dispose()
    {
        this.session.Changed -= this.OnChanged;
        this.icon.Visible = false;
        this.icon.Dispose();
        this.current?.Dispose();
    }

    private void OnChanged(object? sender, EventArgs args) =>
        this.application.Dispatcher.BeginInvoke(DispatcherPriority.Normal, this.Refresh);

    private void Refresh()
    {
        var state = this.session.State;
        var indicator = Presentation.Indicator(state);
        if (indicator != this.shown)
        {
            using var bitmap = TileRenderer.Tile(indicator, 32);
            var next = TileRenderer.ToIcon(bitmap);
            this.icon.Icon = next;
            this.current?.Dispose();
            this.current = next;
            this.shown = indicator;
        }
        var banner = Presentation.Banner(state, this.window.Port, DateTimeOffset.Now);
        var text = $"Tuna monitor · {banner.Title}";
        if (state.IsLive)
        {
            text += $"\n{state.RunningCount} running · {state.QueuedCount} queued · queue {Presentation.QueueStateName(state.CurrentQueueState)}";
        }
        this.icon.Text = text.Length <= TooltipLimit ? text : string.Concat(text.AsSpan(0, TooltipLimit - 1), "…");
        var action = this.QueueAction(state);
        this.queueItem.Text = action?.Title ?? ControlAction.Pause.Title;
        this.queueItem.Enabled = action is not null && state.IsLive && !this.session.InFlight.Contains(action);
    }

    private ControlAction? QueueAction(MonitorState state) => state.Status is null
        ? null
        : state.Status.QueueMode == QueueMode.Paused ? ControlAction.Resume : ControlAction.Pause;

    private void ToggleQueue()
    {
        if (this.QueueAction(this.session.State) is { } action)
        {
            this.session.Request(action);
        }
    }

    private void Exit()
    {
        this.window.AllowClose();
        this.window.Close();
        this.application.Shutdown();
    }
}
