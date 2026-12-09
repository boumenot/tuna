using System.Text.Json.Nodes;
using Google.Protobuf;
using Google.Protobuf.WellKnownTypes;

namespace Tuna.Monitor.Tests;

/// <summary>
/// Checks <c>docs/design/monitor/output-status.json</c>, which the macOS Core
/// and the CLI also check, and the viewer rows.
/// </summary>
[TestClass]
public sealed class JobOutputTests
{
    private static readonly JsonParser Parser = new(JsonParser.Settings.Default);

    public static IEnumerable<object[]> Cases =>
        Load()["cases"]!.AsArray().Select(entry => new object[] { (string)entry!["name"]! });

    [TestMethod]
    public void CasesExist() => Assert.IsGreaterThanOrEqualTo(8, Cases.Count());

    [TestMethod]
    [DynamicData(nameof(Cases))]
    public void MatchesSharedCase(string name)
    {
        var shared = Load()["cases"]!.AsArray().Single(entry => (string)entry!["name"]! == name)!;
        var summary = Parser.Parse<OutputSummary>(shared["summary"]!.ToJsonString());
        var finished = (bool?)shared["finished"] ?? true;
        CollectionAssert.AreEqual(
            shared["status"]!.AsArray().Select(part => (string)part!).ToArray(),
            JobOutput.Status(summary, finished).ToArray());
        var button = JobOutput.Button(summary, finished);
        Assert.AreEqual((string)shared["button"]!, button.Title);
        Assert.AreEqual((bool)shared["enabled"]!, button.Enabled);
        Assert.AreEqual((string?)shared["note"], JobOutput.Note(summary));
        if (shared["marker"] is { } marker)
        {
            Assert.AreEqual((string)marker!, JobOutput.SkippedMarker(summary));
        }
    }

    [TestMethod]
    public void MatchesSharedFormatting()
    {
        var file = Load();
        foreach (var entry in file["elapsed"]!.AsArray())
        {
            var duration = Parser.Parse<Duration>(entry!["elapsed"]!.ToJsonString());
            Assert.AreEqual((string)entry["text"]!, JobOutput.Elapsed(duration));
        }

        foreach (var entry in file["bytes"]!.AsArray())
        {
            Assert.AreEqual((string)entry!["text"]!, JobOutput.Bytes(long.Parse((string)entry["bytes"]!, System.Globalization.CultureInfo.InvariantCulture)));
        }
    }

    [TestMethod]
    public void AnsiControlBytesAreNotDisplayOrCopyText()
    {
        var line = JobOutput.Lines([
            Line(0, OutputStream.Stdout, "\u001b[31mred\u001b[0m \u001b]8;;https://example.invalid\u0007link\u001b]8;;\u0007"),
        ]).Single();
        Assert.AreEqual("red link", line.Text);
    }

    [TestMethod]
    public void WallTimesUseCaptureStartAndTruncateAcrossMidnight()
    {
        var start = new Timestamp { Seconds = 1_796_428_799, Nanos = 999_999_000 };
        var first = Line(0, OutputStream.Stderr, "first", newline: false);
        first.Elapsed = new Duration { Nanos = 2_999 };
        var next = Line(1, OutputStream.Stderr, " second");
        var line = JobOutput.Lines([first, next], start).Single();
        var utc = JobOutput.Timestamp(line, OutputTimestampMode.Utc, TimeZoneInfo.Utc);
        Assert.AreEqual("2026-12-05 00:00:00.000001Z", utc.Text);
        StringAssert.Contains(utc.Tooltip!, "UTC: 2026-12-05 00:00:00.000001Z");
        var zone = TimeZoneInfo.CreateCustomTimeZone("fixture-local", TimeSpan.FromHours(-8), "fixture-local", "fixture-local");
        var local = JobOutput.Timestamp(line, OutputTimestampMode.Local, zone);
        Assert.AreEqual("16:00:00.000001", local.Text);
        StringAssert.Contains(local.Tooltip!, "Local: 2026-12-04 16:00:00.000001 -08:00");
        Assert.AreEqual("first second", line.Text);
        Assert.IsNull(JobOutput.Timestamp(line, OutputTimestampMode.Off).Text);
        Assert.AreEqual("+0:00.000002", JobOutput.Timestamp(line, OutputTimestampMode.Elapsed).Text);
        Assert.AreEqual("not recorded", JobOutput.Timestamp(JobOutput.Lines([first]).Single(), OutputTimestampMode.Utc).Text);
        first.Elapsed = null;
        Assert.AreEqual("not recorded", JobOutput.Timestamp(JobOutput.Lines([first], start).Single(), OutputTimestampMode.Utc).Text);
    }

    [TestMethod]
    public void RowsJoinPartialRecordsAndKeepTheMarkerWhenFiltering()
    {
        var summary = new OutputSummary
        {
            Capture = new OutputCapture { Stdout = OutputCaptureMode.Captured, Stderr = OutputCaptureMode.Captured },
            SkippedFromIndex = 3,
            SkippedRecords = 5,
            SkippedBytes = 2048,
            SkippedLines = 1234,
        };
        var full = new FullOutput(summary, [
            Line(0, OutputStream.Stdout, "a", newline: false), Line(1, OutputStream.Stdout, "b"), Line(2, OutputStream.Stderr, "e"),
            Line(8, OutputStream.Stdout, "c"), Line(9, OutputStream.Stderr, "f"),
        ]);
        CollectionAssert.AreEqual(
            new[] { "0 out ab", "2 err e", "··· 2 KiB, 1,234 lines skipped ···", "8 out c", "9 err f" },
            JobOutput.Rows(full, OutputFilter.All).Select(Describe).ToArray());
        CollectionAssert.AreEqual(
            new[] { "2 err e", "··· 2 KiB, 1,234 lines skipped ···", "9 err f" },
            JobOutput.Rows(full, OutputFilter.Stderr).Select(Describe).ToArray());
    }

    [TestMethod]
    public void LocalMidnightUsesTheDisplayedZoneAndPreviousLine()
    {
        var zone = TimeZoneInfo.CreateCustomTimeZone("fixture-local", TimeSpan.FromHours(-8), "fixture-local", "fixture-local");
        var start = new Timestamp { Seconds = 1_796_457_599, Nanos = 999_999_000 };
        var first = Line(0, OutputStream.Stdout, "before");
        first.Elapsed = new Duration();
        var next = Line(1, OutputStream.Stdout, "after");
        next.Elapsed = new Duration { Nanos = 2_000 };
        var last = Line(2, OutputStream.Stdout, "same day");
        last.Elapsed = new Duration { Seconds = 1 };
        var lines = JobOutput.Lines([first, next, last], start);
        Assert.AreEqual("2026-12-05 00:00:00.000001", JobOutput.Timestamp(lines[1], OutputTimestampMode.Local, zone, lines[0]).Text);
        Assert.AreEqual("00:00:00.999999", JobOutput.Timestamp(lines[2], OutputTimestampMode.Local, zone, lines[1]).Text);
        Assert.AreEqual("08:00:00.000001Z", JobOutput.Timestamp(lines[1], OutputTimestampMode.Utc, zone, lines[0]).Text);
    }

    [TestMethod]
    public void EmptyCapturedOutputCannotOpenAViewer()
    {
        var job = new Job { JobId = "empty", State = JobState.Finished };
        var response = new GetJobOutputResponse
        {
            Summary = new OutputSummary { Capture = new OutputCapture { Stdout = OutputCaptureMode.Captured }, Complete = true },
        };
        var state = new MonitorState { OutputJobId = job.JobId, OutputLoad = OutputLoad.Available, Output = response };
        Assert.IsFalse(JobOutput.Panel(state, job)!.Enabled);
        response.Lines.Add(Line(0, OutputStream.Stdout, "recorded"));
        Assert.IsTrue(JobOutput.Panel(state, job)!.Enabled);
        response.Summary.ExpiredAt = new Timestamp { Seconds = 1 };
        Assert.IsFalse(JobOutput.Panel(state, job)!.Enabled);
    }

    private static string Describe(OutputRow row) =>
        row.Line is { } line ? $"{line.Id} {(line.Stderr ? "err" : "out")} {line.Text}" : row.Skipped!;

    private static OutputLine Line(ulong index, OutputStream stream, string text, bool newline = true) =>
        new() { Index = index, Stream = stream, Text = text, Newline = newline, Elapsed = new Duration { Seconds = (long)index } };

    private static JsonNode Load()
    {
        var path = Path.Combine(MonitorFixtureTests.FixtureDirectory(), "..", "output-status.json");
        return JsonNode.Parse(File.ReadAllText(path))!;
    }
}
