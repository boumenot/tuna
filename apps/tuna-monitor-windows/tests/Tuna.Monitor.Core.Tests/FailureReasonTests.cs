using System.Text.Json.Nodes;
using Google.Protobuf;

namespace Tuna.Monitor.Tests;

/// <summary>
/// Checks every case in <c>docs/design/monitor/failure-reasons.json</c>,
/// which the macOS Core and the CLI also check, so the three cannot drift
/// apart.
/// </summary>
[TestClass]
public sealed class FailureReasonTests
{
    private static readonly JsonParser Parser = new(JsonParser.Settings.Default);

    public static IEnumerable<object[]> Cases =>
        Load().Select(entry => new object[] { (string)entry["name"]! });

    [TestMethod]
    public void CasesExist() => Assert.IsGreaterThanOrEqualTo(20, Cases.Count());

    [TestMethod]
    [DynamicData(nameof(Cases))]
    public void MatchesSharedCase(string name)
    {
        var shared = Load().Single(entry => (string)entry["name"]! == name);
        var job = Parser.Parse<Job>(shared["job"]!.ToJsonString());
        var outcome = FinishedHistory.Classify(job) switch
        {
            FinishedOutcome.Succeeded => "success",
            var other => other.ToString().ToLowerInvariant(),
        };
        Assert.AreEqual((string)shared["outcome"]!, outcome);
        var expected = shared["reason"] is { } reason
            ? new FailureReason((string)reason!, (string?)shared["detail"])
            : null;
        Assert.AreEqual(expected, FailureReason.Of(job));
    }

    private static IEnumerable<JsonObject> Load()
    {
        var path = Path.Combine(MonitorFixtureTests.FixtureDirectory(), "..", "failure-reasons.json");
        var file = JsonNode.Parse(File.ReadAllText(path))!;
        return file["cases"]!.AsArray().Select(entry => entry!.AsObject());
    }
}
