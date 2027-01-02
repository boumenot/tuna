using Google.Protobuf.WellKnownTypes;
using static Tuna.Monitor.Tests.Fixtures;

namespace Tuna.Monitor.Tests;

[TestClass]
public sealed class FinishedHistoryTests
{
    [TestMethod]
    public void SummaryCoversSelectedWindowAndIgnoresFilters()
    {
        var jobs = new[]
        {
            Finished("success", OutcomeKind.Exited, exitCode: 0, elapsedSeconds: 2),
            Finished("failure", OutcomeKind.Exited, exitCode: 3, elapsedSeconds: 4),
            Finished("cancelled", OutcomeKind.CancelledBeforeStart),
            Finished("unknown", OutcomeKind.Unknown),
        };

        var history = FinishedHistory.Create(jobs, 50);
        var filtered = history.Filter(FinishedHistoryFilter.Failed);

        Assert.AreEqual(4, history.Summary.Total);
        Assert.AreEqual(1, history.Summary.Succeeded);
        Assert.AreEqual(1, history.Summary.Failed);
        Assert.AreEqual(1, history.Summary.Cancelled);
        Assert.AreEqual(1, history.Summary.Unknown);
        Assert.AreEqual(2, history.Summary.MeasuredCount);
        Assert.AreEqual(3d, history.Summary.MeanSeconds!.Value);
        Assert.AreEqual(3d, history.Summary.MedianSeconds!.Value);
        Assert.AreEqual(4d, history.Summary.LongestSeconds!.Value);
        CollectionAssert.AreEqual(new[] { "failure" }, filtered.Select(entry => entry.Job.JobId).ToArray());
    }

    [TestMethod]
    public void GroupsByExplicitWorklogAndKeepsUnattributedJobsSeparate()
    {
        var first = Attributed("first", JobState.Finished, worklog: "boumenot/tuna#74");
        first.Outcome = new Outcome { Kind = OutcomeKind.Exited, ExitCode = 0 };
        var second = Attributed("second", JobState.Finished, worklog: "74", repository: "boumenot/tuna");
        second.Outcome = new Outcome { Kind = OutcomeKind.Exited, ExitCode = 1 };
        var unlinked = Finished("unlinked", OutcomeKind.Exited, exitCode: 0);

        var history = FinishedHistory.Create([first, second, unlinked], 50);

        Assert.AreEqual(2, history.Groups.Count);
        Assert.AreEqual(2, history.Groups.Single(group => group.Key?.IssueNumber == 74).Count);
        Assert.AreEqual(1, history.Groups.Single(group => group.Key is null).Count);
        var key = history.Groups.Single(group => group.Key?.IssueNumber == 74).Key;
        CollectionAssert.AreEqual(
            new[] { "second" },
            history.Filter(FinishedHistoryFilter.Failed, filterByWorklog: true, worklog: key)
                .Select(entry => entry.Job.JobId).ToArray());
        CollectionAssert.AreEqual(
            new[] { "unlinked" },
            history.Filter(FinishedHistoryFilter.All, filterByWorklog: true)
                .Select(entry => entry.Job.JobId).ToArray());
        Assert.AreEqual(3, history.Summary.Total);
    }

    [TestMethod]
    public void AvailableWindowsAreBoundedAndLimitTheHistory()
    {
        var jobs = Enumerable.Range(0, 501)
            .Select(index => Finished($"job-{index}", OutcomeKind.Exited, exitCode: 0))
            .ToArray();

        var history = FinishedHistory.Create(jobs, 100);

        CollectionAssert.AreEqual(new[] { 50, 100, 500 }, FinishedHistory.AvailableLimits.ToArray());
        Assert.AreEqual(100, history.Limit);
        Assert.AreEqual(100, history.Entries.Count);
    }

    [TestMethod]
    public void SignalAfterCancellationRequestIsGroupedWithoutRequiringAcknowledgment()
    {
        var interrupted = Finished("interrupted", OutcomeKind.Signaled);
        var cancelled = Finished("cancelled", OutcomeKind.Signaled);
        cancelled.CancelRequestedAt = Timestamp.FromDateTimeOffset(Now);
        var acknowledged = Finished("acknowledged", OutcomeKind.Signaled);
        acknowledged.CancelRequestedAt = Timestamp.FromDateTimeOffset(Now);
        acknowledged.CancelAcknowledgedAt = Timestamp.FromDateTimeOffset(Now);
        var windowsExit = Finished("windows", OutcomeKind.Exited, exitCode: 137);
        windowsExit.CancelRequestedAt = Timestamp.FromDateTimeOffset(Now);
        windowsExit.CancelAcknowledgedAt = Timestamp.FromDateTimeOffset(Now);

        var history = FinishedHistory.Create([interrupted, cancelled, acknowledged, windowsExit], 50);

        Assert.AreEqual(2, history.Summary.Failed);
        Assert.AreEqual(2, history.Summary.Cancelled);
        Assert.AreEqual(0, history.Summary.Unknown);
    }

    [TestMethod]
    public void MissingExitCodeIsUnknownAndMalformedElapsedIsNotMeasured()
    {
        var noExitCode = Finished("no-code", OutcomeKind.Exited);
        var malformedDuration = Finished("bad-duration", OutcomeKind.Exited, exitCode: 0);
        malformedDuration.Resources = new ResourceSummary
        {
            Elapsed = new Duration { Seconds = 2, Nanos = 1_000_000_000 },
        };

        var history = FinishedHistory.Create([noExitCode, malformedDuration], 50);

        Assert.AreEqual(1, history.Summary.Unknown);
        Assert.AreEqual(1, history.Summary.Succeeded);
        Assert.AreEqual(0, history.Summary.MeasuredCount);
        Assert.IsNull(history.Summary.MeanSeconds);
        Assert.IsNull(history.Summary.MedianSeconds);
        Assert.IsNull(history.Summary.LongestSeconds);
    }

    [TestMethod]
    public void PageOlderThanAppliedEventsCannotBeCurrent()
    {
        var state = new MonitorState { Connection = Connection.Live };
        state.Apply(Snapshot(3), Now);
        state.Apply(JobEvent(4, Job("q", JobState.Queued)), Now);

        var applied = state.SetRecent(new FinishedHistoryPage(3, [Job("old", JobState.Finished)]));

        Assert.IsFalse(applied);
        Assert.AreEqual(RecentHistoryLoad.Unavailable, state.RecentLoad);
        Assert.IsFalse(state.IsRecentCurrent);
        Assert.Contains("older than the live stream", state.RecentLoadError!);
    }

    private static Job Finished(string id, OutcomeKind kind, int? exitCode = null, long? elapsedSeconds = null)
    {
        var job = Job(id, JobState.Finished);
        job.Outcome = new Outcome { Kind = kind };
        if (exitCode is { } code)
        {
            job.Outcome.ExitCode = code;
        }
        if (elapsedSeconds is { } seconds)
        {
            job.Resources = new ResourceSummary { Elapsed = Duration.FromTimeSpan(TimeSpan.FromSeconds(seconds)) };
        }
        return job;
    }
}
