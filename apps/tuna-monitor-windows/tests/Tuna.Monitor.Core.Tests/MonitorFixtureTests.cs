using System.Text.Json;
using System.Text.Json.Nodes;

namespace Tuna.Monitor.Tests;

/// <summary>
/// Loads every shared fixture in <c>docs/design/monitor/fixtures</c> and
/// checks its <c>expect</c> block against what this Core presents. The macOS
/// Core checks the same blocks, so a difference between the monitors fails
/// one of them.
/// </summary>
[TestClass]
public sealed class MonitorFixtureTests
{
    public static IEnumerable<object[]> Names =>
        Directory.EnumerateFiles(FixtureDirectory(), "*.json")
            .Select(path => new object[] { Path.GetFileNameWithoutExtension(path) })
            .OrderBy(name => (string)name[0], StringComparer.Ordinal);

    [TestMethod]
    public void FixturesExist() => Assert.IsGreaterThanOrEqualTo(8, Names.Count());

    [TestMethod]
    [DynamicData(nameof(Names))]
    public void FixtureMatchesItsExpectations(string name)
    {
        var fixture = MonitorFixture.Load(Path.Combine(FixtureDirectory(), name + ".json"));
        Assert.AreEqual(MonitorFixture.FixedWidth, fixture.Width);
        Assert.AreEqual(MonitorFixture.FixedHeight, fixture.Height);
        var observed = Observed(fixture);
        if (Environment.GetEnvironmentVariable("TUNA_FIXTURE_OBSERVED_DIR") is { Length: > 0 } output)
        {
            File.WriteAllText(
                Path.Combine(output, name + ".json"),
                observed.ToJsonString(new JsonSerializerOptions { WriteIndented = true, Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping }));
        }
        Assert.IsNotEmpty(fixture.Expect, $"{name} has no expect block");
        var mismatches = new List<string>();
        Match(fixture.Expect, observed, "expect", mismatches);
        Assert.IsEmpty(mismatches, $"{name}:\n{string.Join("\n", mismatches)}");
    }

    [TestMethod]
    public void RejectsEventsThatDoNotApply() =>
        Assert.ThrowsExactly<InvalidDataException>(() => MonitorFixture.Parse(
            """{"now": "2026-12-04T14:30:00Z", "events": [{"eventSeq": "3", "jobChanged": {"jobId": "a"}}]}""",
            "gap"));

    [TestMethod]
    public void WithdrawnWindowFallsBackToTheDefault() =>
        Assert.AreEqual(50, MonitorFixture.Parse(
            """{"now": "2026-12-04T14:30:00Z", "view": {"finishedLimit": 20}}""",
            "window").View.FinishedLimit);

    /// <summary>What the Core presents for a fixture, in the shape of its <c>expect</c> block.</summary>
    internal static JsonObject Observed(MonitorFixture fixture)
    {
        var state = fixture.State;
        var now = fixture.ObservedAt;
        var banner = Presentation.Banner(state, fixture.Port, fixture.Now);
        var indicator = Presentation.Indicator(state);
        var counts = ActiveWork.Counts(state, now);
        var history = FinishedHistory.Create(state.Recent, fixture.View.FinishedLimit);
        var filter = fixture.View.Outcome switch
        {
            null => FinishedHistoryFilter.All,
            FinishedOutcome.Succeeded => FinishedHistoryFilter.Succeeded,
            FinishedOutcome.Failed => FinishedHistoryFilter.Failed,
            FinishedOutcome.Cancelled => FinishedHistoryFilter.Cancelled,
            _ => FinishedHistoryFilter.Unknown,
        };
        var result = new JsonObject
        {
            ["banner"] = new JsonObject
            {
                ["title"] = banner.Title,
                ["detail"] = banner.Detail,
                ["tone"] = Name(banner.Tone),
            },
            ["statusLine"] = Presentation.StatusLine(state, fixture.Now, TimeZoneInfo.Utc),
            ["indicator"] = new JsonObject
            {
                ["style"] = Name(indicator.Style),
                ["label"] = indicator.Label,
                ["otherRunning"] = indicator.OtherRunning,
                ["badge"] = indicator.Badge,
                ["light"] = Name(indicator.Light),
            },
            ["tabs"] = new JsonObject(Enum.GetValues<ActiveTab>().Select(tab =>
                KeyValuePair.Create(Name(tab), (JsonNode?)counts[tab]))),
            ["rows"] = new JsonArray([.. ActiveWork.Jobs(state, fixture.View.Tab, now).Select(job =>
            {
                var row = ActiveWork.Row(job, state, now);
                return (JsonNode)new JsonObject
                {
                    ["id"] = row.Id,
                    ["command"] = row.Command,
                    ["position"] = row.Position,
                    ["priority"] = row.Priority,
                    ["forced"] = row.Forced,
                    ["weight"] = row.Weight,
                    ["status"] = row.Status,
                    ["attention"] = row.Attention,
                    ["seconds"] = row.SecondsText,
                };
            })]),
            ["queueChips"] = new JsonArray([.. ActiveWork.QueueChips(state, now).Select(chip => (JsonNode)chip.Text)]),
            ["slots"] = new JsonArray([.. ActiveWork.Slots(state, now).Select(slot => (JsonNode)$"{slot.Text} {Name(slot.Kind)}")]),
            ["slotSummary"] = ActiveWork.SlotSummary(state),
            ["overview"] = Overview(ActiveWork.Overview(state, now)),
            ["activity"] = new JsonArray([.. ActiveWork.Activity(state, fixture.View.FinishedLimit).Select(row =>
                (JsonNode)new JsonObject
                {
                    ["label"] = FinishedWorklogKey.DisplayLabel(row.Worklog, fixture.Home),
                    ["running"] = row.Running,
                    ["queued"] = row.Queued,
                    ["finished"] = row.Finished,
                })]),
            ["finished"] = new JsonObject
            {
                ["total"] = history.Summary.Total,
                ["counts"] = new JsonObject
                {
                    ["success"] = history.Summary.Succeeded,
                    ["failed"] = history.Summary.Failed,
                    ["cancelled"] = history.Summary.Cancelled,
                    ["unknown"] = history.Summary.Unknown,
                },
                ["measured"] = history.Summary.MeasuredCount,
                ["mean"] = FinishedHistory.FormatElapsed(history.Summary.MeanSeconds),
                ["median"] = FinishedHistory.FormatElapsed(history.Summary.MedianSeconds),
                ["longest"] = FinishedHistory.FormatElapsed(history.Summary.LongestSeconds),
                ["groups"] = new JsonArray([.. history.Groups.Select(group => (JsonNode)new JsonObject
                {
                    ["label"] = FinishedWorklogKey.DisplayLabel(group.Key, fixture.Home),
                    ["total"] = group.Count,
                })]),
                ["visible"] = new JsonArray([.. history.Filter(filter).Select(entry => (JsonNode)new JsonObject
                {
                    ["id"] = entry.Job.JobId,
                    ["outcome"] = OutcomeName(entry.Outcome),
                    ["elapsed"] = FinishedHistory.FormatElapsed(entry.ElapsedSeconds),
                    ["reason"] = entry.Reason?.Reason,
                    ["detail"] = entry.Reason?.Detail,
                })]),
            },
        };
        var workload = Workload.Build(
            state,
            fixture.View.WorkloadWindow,
            new Workload.Clock(TimeZoneInfo.Utc, System.Globalization.CultureInfo.GetCultureInfo("en-US")));
        result["workload"] = new JsonObject
        {
            ["title"] = workload.Title,
            ["range"] = workload.Range,
            ["message"] = workload.Message,
            ["buckets"] = new JsonArray([.. workload.Buckets.Select(bucket => (JsonNode)new JsonObject
            {
                ["label"] = bucket.Label,
                ["started"] = bucket.Started,
                ["finished"] = bucket.Finished,
                ["activePeak"] = bucket.ActivePeak,
                ["occupied"] = bucket.OccupiedText,
                ["cpu"] = bucket.CpuText,
                ["memory"] = bucket.MemoryText,
            })]),
            ["notes"] = new JsonArray([.. workload.Notes.Select(note => (JsonNode)note)]),
            ["highlights"] = new JsonArray([.. workload.Highlights.Select(line => (JsonNode)line)]),
            ["summary"] = new JsonArray([.. workload.Summary.Select(item =>
                (JsonNode)($"{item.Label}: {item.Value}" + (item.Coverage is { } coverage ? $" ({coverage})" : "")))]),
            ["outcomes"] = new JsonArray([.. workload.Outcomes.Select(row =>
                (JsonNode)$"{row.Title}: {row.Count} · {row.Elapsed} · {row.Cpu}")]),
        };
        var selected = fixture.View.SelectedJobId is { } id
            ? state.Active.Concat(state.Queue).Concat(state.Recent).FirstOrDefault(job => job.JobId == id)
            : null;
        if (selected is null)
        {
            result["selected"] = null;
        }
        else
        {
            var row = Presentation.Row(selected, state.Status?.Capacity, now, fixture.Home);
            var reason = selected.State == JobState.Finished ? FailureReason.Of(selected) : null;
            var command = JobSidebar.FormatCommand(selected.Command, fixture.Home);
            result["selected"] = new JsonObject
            {
                ["id"] = row.Id,
                ["command"] = row.Command,
                ["summary"] = row.Summary,
                ["warnings"] = new JsonArray([.. row.Warnings.Select(warning => (JsonNode)warning)]),
                ["weight"] = new JsonArray([.. Presentation.WeightDetails(selected).Select(line => (JsonNode)line)]),
                ["cwd"] = row.CwdDisplay,
                ["actions"] = new JsonArray([.. ControlAction.JobActions(selected, state.Queue).Select(action => (JsonNode)action.Title)]),
                ["headline"] = selected.State == JobState.Finished ? null : ActiveWork.Headline(selected, state, now),
                ["sidebar"] = new JsonObject
                {
                    ["worklog"] = row.Worklog is { } worklog ? JobSidebar.WorklogLabel(worklog) : null,
                    ["title"] = JobSidebar.IssueTitle(fixture.SidebarIssueTitle),
                    ["branch"] = JobSidebar.Branch(selected),
                    ["directory"] = row.Cwd,
                    ["platform"] = JobSidebar.Platform(selected, state.Health?.ServiceVersion, ClientOS.Macos, ClientArchitecture.Arm64, "26.1"),
                    ["lines"] = new JsonArray([.. command.Lines.Select(line => (JsonNode)new JsonArray(line.Flag, line.Value))]),
                    ["initialLineCount"] = command.InitialLineCount,
                    ["copy"] = command.Original,
                    ["details"] = new JsonArray([.. JobSidebar.ExtraDetails(selected, row.Worklog).Select(line => (JsonNode)line)]),
                    ["context"] = new JsonArray([.. JobSidebar.Context(selected).Select(item => (JsonNode)(
                        $"{item.Label}: {item.Value}" + (item.Url is { } url ? $" · link {url.AbsoluteUri.TrimEnd('/')}" : "")
                        + (item.Help is { } help ? $" · hover {help}" : "")))]),
                },
                ["reason"] = reason?.Reason,
                ["detail"] = reason?.Detail,
                ["context"] = new JsonArray([.. JobOutput.Context(selected).Select(item => (JsonNode)$"{item.Label}: {item.Value}")]),
                ["output"] = (selected.State == JobState.Finished ? JobOutput.Panel(state, selected) : null) is { } panel
                    ? new JsonObject
                    {
                        ["subtitle"] = panel.Subtitle,
                        ["lines"] = new JsonArray([.. panel.Lines.Select(line => (JsonNode)((line.Stderr ? "err " : "") + line.Text))]),
                        ["status"] = new JsonArray([.. panel.Status.Select(part => (JsonNode)part)]),
                        ["button"] = panel.Button,
                        ["enabled"] = panel.Enabled,
                        ["colors"] = fixture.View.Colors,
                        ["note"] = panel.Note,
                    }
                    : null,
            };
        }
        if (fixture.FullOutput is { } full)
        {
            var view = fixture.View;
            var outputFilter = JobOutput.AvailableFilter(full.Summary, view.OutputFilter);
            OutputText? previous = null;
            var viewerRows = new List<string>();
            foreach (var outputRow in JobOutput.Rows(full, outputFilter))
            {
                if (outputRow.Line is { } line)
                {
                    var label = JobOutput.Timestamp(line, view.TimestampMode, TimeZoneInfo.FindSystemTimeZoneById(view.OutputTimeZone), previous);
                    viewerRows.Add((label.Text is { } text ? text + " " : "") + (line.Stderr ? "err " : "") + line.Text);
                    previous = line;
                }
                else { viewerRows.Add(outputRow.Skipped!); }
            }
            result["viewer"] = new JsonObject
            {
                ["filter"] = JobOutput.Name(outputFilter),
                ["filterTitles"] = new JsonArray([.. Enum.GetValues<OutputFilter>().Select(option => (JsonNode)JobOutput.Title(option))]),
                ["timestampMode"] = view.TimestampMode.ToString().ToLowerInvariant(),
                ["wrapLines"] = view.WrapLines,
                ["colors"] = view.Colors,
                ["streams"] = new JsonObject(Enum.GetValues<OutputFilter>().Select(filter =>
                    KeyValuePair.Create(JobOutput.Name(filter), (JsonNode?)JobOutput.StreamAvailable(full.Summary, filter)))),
                ["rows"] = new JsonArray([.. viewerRows.Select(text => (JsonNode)text)]),
            };
        }
        else
        {
            result["viewer"] = null;
        }
        return result;
    }

    private static JsonArray Overview(Overview overview) =>
        [
            (JsonNode)overview.Title,
            .. overview.Items.Select(item => (JsonNode)$"{item.Label}: {item.Value}{(item.Attention ? " ⚠" : "")}"),
        ];

    private static string Name<T>(T value)
        where T : struct, Enum
    {
        var text = value.ToString();
        return char.ToLowerInvariant(text[0]) + text[1..];
    }

    private static string OutcomeName(FinishedOutcome outcome) =>
        outcome == FinishedOutcome.Succeeded ? "success" : Name(outcome);

    /// <summary>Every key in <paramref name="expected"/> must equal the observed value; arrays must match element by element.</summary>
    private static void Match(JsonNode? expected, JsonNode? observed, string path, List<string> mismatches)
    {
        switch (expected)
        {
            case null:
                if (observed is not null)
                {
                    mismatches.Add($"{path}: expected null, observed {observed.ToJsonString()}");
                }
                break;
            case JsonObject expectedObject when observed is JsonObject observedObject:
                foreach (var (key, value) in expectedObject)
                {
                    if (!observedObject.TryGetPropertyValue(key, out var actual))
                    {
                        mismatches.Add($"{path}.{key}: not observed");
                        continue;
                    }
                    Match(value, actual, $"{path}.{key}", mismatches);
                }
                break;
            case JsonArray expectedArray when observed is JsonArray observedArray:
                if (expectedArray.Count != observedArray.Count)
                {
                    mismatches.Add($"{path}: expected {expectedArray.Count} items, observed {observedArray.Count}: {observedArray.ToJsonString()}");
                    break;
                }
                for (var index = 0; index < expectedArray.Count; index++)
                {
                    Match(expectedArray[index], observedArray[index], $"{path}[{index}]", mismatches);
                }
                break;
            case JsonValue expectedValue when observed is JsonValue observedValue:
                var same = expectedValue.GetValueKind() switch
                {
                    JsonValueKind.Number => observedValue.GetValueKind() == JsonValueKind.Number
                        && expectedValue.GetValue<double>() == ParseNumber(observedValue),
                    _ => JsonNode.DeepEquals(JsonNode.Parse(expectedValue.ToJsonString()), JsonNode.Parse(observedValue.ToJsonString())),
                };
                if (!same)
                {
                    mismatches.Add($"{path}: expected {expectedValue.ToJsonString()}, observed {observedValue.ToJsonString()}");
                }
                break;
            default:
                mismatches.Add($"{path}: expected {expected.ToJsonString()}, observed {observed?.ToJsonString() ?? "null"}");
                break;
        }
    }

    private static double ParseNumber(JsonValue value) =>
        JsonDocument.Parse(value.ToJsonString()).RootElement.GetDouble();

    internal static string FixtureDirectory()
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var candidate = Path.Combine(directory.FullName, "docs", "design", "monitor", "fixtures");
            if (Directory.Exists(candidate))
            {
                return candidate;
            }
        }
        throw new DirectoryNotFoundException("docs/design/monitor/fixtures was not found above the test directory.");
    }
}
