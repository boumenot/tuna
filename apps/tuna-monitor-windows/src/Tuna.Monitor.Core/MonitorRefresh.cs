namespace Tuna.Monitor;

/// <summary>The parts of the window whose text changes with the clock.</summary>
[Flags]
public enum ClockParts
{
    None = 0,

    /// <summary>The header's "last known state from X ago".</summary>
    Header = 1,

    /// <summary>The visible page's elapsed and waiting times.</summary>
    Page = 2,
}

/// <summary>
/// What the window redraws. The views implement it; <see cref="MonitorRefresh"/>
/// decides when each is called.
/// </summary>
public interface IMonitorSurface
{
    /// <summary>Redraws the header, the indicator and every page from the current state.</summary>
    void RefreshAll();

    /// <summary>Redraws only the header.</summary>
    void RefreshHeader();

    /// <summary>Redraws only the given page.</summary>
    void RefreshPage(MonitorPage page);

    /// <summary>
    /// Updates what must stay current while the window is hidden: the tray
    /// and taskbar indicator and pending confirmations.
    /// </summary>
    void RefreshIndicator();

    /// <summary>Starts or stops the one-second clock.</summary>
    void SetClockRunning(bool running);
}

/// <summary>
/// Schedules window redraws (docs/design/monitor/README.md, C21): state
/// changes redraw the window, and the one-second clock runs only while the
/// window is shown and something visible depends on it, redrawing only that.
/// While hidden to the tray or minimized only the indicator is kept current;
/// showing the window again redraws it once.
/// </summary>
public sealed class MonitorRefresh
{
    private readonly IMonitorSurface surface;
    private readonly Func<MonitorState> state;
    private readonly bool clockEnabled;

    /// <param name="clockEnabled">False for fixture renders, which never tick.</param>
    public MonitorRefresh(IMonitorSurface surface, Func<MonitorState> state, MonitorPage page, bool clockEnabled = true)
    {
        ArgumentNullException.ThrowIfNull(surface);
        ArgumentNullException.ThrowIfNull(state);
        this.surface = surface;
        this.state = state;
        this.Page = page;
        this.clockEnabled = clockEnabled;
    }

    public MonitorPage Page { get; private set; }

    /// <summary>Whether the window is on screen: not hidden to the tray and not minimized.</summary>
    public bool Shown { get; private set; } = true;

    public bool ClockRunning { get; private set; }

    /// <summary>The broker state changed.</summary>
    public void Changed()
    {
        if (this.Shown)
        {
            this.surface.RefreshAll();
        }
        else
        {
            this.surface.RefreshIndicator();
        }
        this.UpdateClock();
    }

    /// <summary>The clock ticked.</summary>
    public void Tick()
    {
        if (!this.ClockRunning)
        {
            return;
        }
        var parts = Presentation.NeedsClock(this.state(), this.Page);
        if (parts.HasFlag(ClockParts.Header))
        {
            this.surface.RefreshHeader();
        }
        if (parts.HasFlag(ClockParts.Page))
        {
            this.surface.RefreshPage(this.Page);
        }
        this.UpdateClock();
    }

    /// <summary>The user switched pages; the new page is brought up to date.</summary>
    public void ShowPage(MonitorPage page)
    {
        if (page == this.Page)
        {
            return;
        }
        this.Page = page;
        if (this.Shown)
        {
            this.surface.RefreshPage(page);
        }
        this.UpdateClock();
    }

    /// <summary>The window was hidden or minimized, or shown or restored.</summary>
    public void SetShown(bool shown)
    {
        if (shown == this.Shown)
        {
            return;
        }
        this.Shown = shown;
        if (shown)
        {
            this.surface.RefreshAll();
        }
        this.UpdateClock();
    }

    private void UpdateClock()
    {
        var running = this.clockEnabled && this.Shown && Presentation.NeedsClock(this.state(), this.Page) != ClockParts.None;
        if (running != this.ClockRunning)
        {
            this.ClockRunning = running;
            this.surface.SetClockRunning(running);
        }
    }
}
