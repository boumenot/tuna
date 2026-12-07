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
