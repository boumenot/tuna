using static Tuna.Monitor.Tests.Fixtures;

namespace Tuna.Monitor.Tests;

[TestClass]
public sealed class MonitorRefreshTests
{
    private const int Ticks = 120;

    [TestMethod]
    public void OnlyTheUnavailableHeaderAndLiveActivePageNeedTheClock()
    {
        var idle = State(Connection.Live);
        var busy = State(Connection.Live, active: [Job("r", JobState.Running)]);
        var queued = State(Connection.Live, queue: [Job("q", JobState.Queued)]);
        var lost = State(Connection.Unavailable("refused"), active: [Job("r", JobState.Running)], lastUpdate: Now);
        var neverSeen = State(Connection.Unavailable("refused"));
        foreach (var page in Enum.GetValues<MonitorPage>())
        {
            Assert.AreEqual(ClockParts.None, Presentation.NeedsClock(idle, page), page.ToString());
            Assert.AreEqual(ClockParts.Header, Presentation.NeedsClock(lost, page), page.ToString());
            Assert.AreEqual(ClockParts.None, Presentation.NeedsClock(neverSeen, page), page.ToString());
            Assert.AreEqual(ClockParts.None, Presentation.NeedsClock(State(Connection.Connecting, active: [Job("r", JobState.Running)]), page));
            Assert.AreEqual(ClockParts.None, Presentation.NeedsClock(State(Connection.BrokerError("disk"), active: [Job("r", JobState.Running)], lastUpdate: Now), page));
        }
        Assert.AreEqual(ClockParts.Page, Presentation.NeedsClock(busy, MonitorPage.Active));
        Assert.AreEqual(ClockParts.Page, Presentation.NeedsClock(queued, MonitorPage.Active));
        Assert.AreEqual(ClockParts.None, Presentation.NeedsClock(busy, MonitorPage.Finished));
        Assert.AreEqual(ClockParts.None, Presentation.NeedsClock(busy, MonitorPage.Workload));
    }

    [TestMethod]
    public void IdleTicksRebuildNoPage()
    {
        var recent = Enumerable.Range(0, MonitorState.RecentFetchLimit).Select(index => Job($"f{index}", JobState.Finished)).ToList();
        foreach (var page in Enum.GetValues<MonitorPage>())
        {
            var state = State(Connection.Live, recent: recent);
            var surface = new CountingSurface(state);
            var refresh = new MonitorRefresh(surface, () => state, page);
            refresh.Changed();
            for (var tick = 0; tick < Ticks; tick++)
            {
                refresh.Tick();
            }
            Assert.IsFalse(refresh.ClockRunning, page.ToString());
            Assert.AreEqual(1, surface.All, page.ToString());
            Assert.AreEqual(1, surface.HistoryBuilds, page.ToString());
            Assert.AreEqual(0, surface.Headers, page.ToString());
            Assert.IsEmpty(surface.Pages, page.ToString());
        }
    }

    [TestMethod]
    public void RunningJobsTickOnlyTheVisibleActivePage()
    {
        var state = State(Connection.Live, active: [Job("r", JobState.Running)]);
        var surface = new CountingSurface(state);
        var refresh = new MonitorRefresh(surface, () => state, MonitorPage.Finished);
        refresh.Changed();
        for (var tick = 0; tick < Ticks; tick++)
        {
            refresh.Tick();
        }
        Assert.IsFalse(refresh.ClockRunning);
        Assert.IsEmpty(surface.Pages);

        refresh.ShowPage(MonitorPage.Active);
        Assert.IsTrue(refresh.ClockRunning);
        for (var tick = 0; tick < Ticks; tick++)
        {
            refresh.Tick();
        }
        Assert.AreEqual(1, surface.All);
        Assert.AreEqual(0, surface.Headers);
        Assert.AreEqual(1, surface.HistoryBuilds);
        Assert.AreEqual(Ticks + 1, surface.Pages.Count);
        Assert.IsTrue(surface.Pages.All(page => page == MonitorPage.Active));

        state.Active.Clear();
        refresh.Changed();
        Assert.IsFalse(refresh.ClockRunning);
        CollectionAssert.AreEqual(new[] { true, false }, surface.Clock);
    }

    [TestMethod]
    public void UnavailableBrokerTicksOnlyTheHeader()
    {
        var state = State(Connection.Unavailable("refused"), active: [Job("r", JobState.Running)], lastUpdate: Now);
        var surface = new CountingSurface(state);
        var refresh = new MonitorRefresh(surface, () => state, MonitorPage.Active);
        refresh.Changed();
        for (var tick = 0; tick < Ticks; tick++)
        {
            refresh.Tick();
        }
        Assert.IsTrue(refresh.ClockRunning);
        Assert.AreEqual(Ticks, surface.Headers);
        Assert.AreEqual(1, surface.All);
        Assert.IsEmpty(surface.Pages);
    }

    [TestMethod]
    public void HiddenWindowStopsTheClockAndDefersRedraws()
    {
        var state = State(Connection.Live, active: [Job("r", JobState.Running)]);
        var surface = new CountingSurface(state);
        var refresh = new MonitorRefresh(surface, () => state, MonitorPage.Active);
        refresh.Changed();
        Assert.IsTrue(refresh.ClockRunning);

        refresh.SetShown(false);
        Assert.IsFalse(refresh.ClockRunning);
        state.Queue.Add(Job("q", JobState.Queued));
        refresh.Changed();
        refresh.ShowPage(MonitorPage.Finished);
        refresh.ShowPage(MonitorPage.Active);
        for (var tick = 0; tick < Ticks; tick++)
        {
            refresh.Tick();
        }
        Assert.IsFalse(refresh.ClockRunning);
        Assert.AreEqual(1, surface.All);
        Assert.AreEqual(1, surface.Indicators);
        Assert.IsEmpty(surface.Pages);
        Assert.AreEqual(0, surface.Headers);

        refresh.SetShown(true);
        Assert.IsTrue(refresh.ClockRunning);
        Assert.AreEqual(2, surface.All);
        CollectionAssert.AreEqual(new[] { true, false, true }, surface.Clock);
    }

    [TestMethod]
    public void FixtureRendersNeverStartTheClock()
    {
        var state = State(Connection.Live, active: [Job("r", JobState.Running)]);
        var surface = new CountingSurface(state);
        var refresh = new MonitorRefresh(surface, () => state, MonitorPage.Active, clockEnabled: false);
        refresh.Changed();
        Assert.IsFalse(refresh.ClockRunning);
        Assert.IsEmpty(surface.Clock);
    }

    private static MonitorState State(Connection connection, List<Job>? active = null, List<Job>? queue = null, List<Job>? recent = null, DateTimeOffset? lastUpdate = null) => new()
    {
        Connection = connection,
        Active = active ?? [],
        Queue = queue ?? [],
        Recent = recent ?? [],
        LastUpdate = lastUpdate ?? (connection.Kind == ConnectionKind.Live ? Now : null),
    };

    /// <summary>Counts redraws; a full or Finished redraw builds the history as the window does.</summary>
    private sealed class CountingSurface(MonitorState state) : IMonitorSurface
    {
        public int All { get; private set; }

        public int Headers { get; private set; }

        public int Indicators { get; private set; }

        public int HistoryBuilds { get; private set; }

        public List<MonitorPage> Pages { get; } = [];

        public List<bool> Clock { get; } = [];

        public void RefreshAll()
        {
            this.All++;
            this.BuildHistory();
        }

        public void RefreshHeader() => this.Headers++;

        public void RefreshPage(MonitorPage page)
        {
            this.Pages.Add(page);
            if (page == MonitorPage.Finished)
            {
                this.BuildHistory();
            }
        }

        public void RefreshIndicator() => this.Indicators++;

        public void SetClockRunning(bool running) => this.Clock.Add(running);

        private void BuildHistory()
        {
            _ = FinishedHistory.Create(state.Recent, FinishedHistory.DefaultLimit);
            this.HistoryBuilds++;
        }
    }
}
