using System.Globalization;
using System.Text.Json.Nodes;
using Google.Protobuf;

namespace Tuna.Monitor.Tests;

[TestClass]
public sealed class AnsiOutputTests
{
    private static readonly JsonParser Parser = new(JsonParser.Settings.Default);

    public static IEnumerable<object[]> Cases =>
        Load()["cases"]!.AsArray().Select(entry => new object[] { (string)entry!["name"]! });

    [TestMethod]
    [DynamicData(nameof(Cases))]
    public void SharedParserContract(string name)
    {
        var entry = Load()["cases"]!.AsArray().Single(value => (string)value!["name"]! == name)!;
        var records = entry["records"]!.AsArray().Select(value => Parser.Parse<OutputLine>(value!.ToJsonString())).ToArray();
        var lines = JobOutput.Lines(records);
        var actual = new JsonArray(lines.Select(line => (JsonNode)Describe(line)).ToArray());
        Assert.IsTrue(JsonNode.DeepEquals(actual, entry["lines"]), $"{name}: {actual.ToJsonString()}");
        foreach (var line in lines)
        {
            Assert.AreEqual(line.Text, string.Concat(line.Spans.Select(span => span.Text)), name);
            Assert.IsFalse(line.Text.Contains('\u001b', StringComparison.Ordinal), name);
        }
        var filtered = JobOutput.Rows(new FullOutput(null, records), OutputFilter.Stderr).Select(row => row.Line!).ToArray();
        CollectionAssert.AreEqual(
            lines.Where(line => line.Stderr).Select(Describe).Select(value => value.ToJsonString()).ToArray(),
            filtered.Select(Describe).Select(value => value.ToJsonString()).ToArray(),
            $"{name}: filtering must not change style state");
    }

    [TestMethod]
    public void ContrastOnLightDarkStderrAndMidtoneSurfaces()
    {
        foreach (uint background in new uint[] { 0xffffff, 0xf2f2f7, 0xffeded, 0x1e1e1e, 0x352425, 0x757575 })
        {
            uint foreground = background is 0x1e1e1e or 0x352425 ? 0xffffffu : 0u;
            for (int index = 0; index < 256; index++)
            {
                var style = new AnsiStyle();
                _ = AnsiOutput.Parse($"\u001b[38;5;{index}mX", ref style);
                for (int variant = 0; variant < 3; variant++)
                {
                    style = style with { Dim = variant == 1, Inverse = variant == 2 };
                    var colors = AnsiOutput.Colors(style, foreground, background);
                    Assert.IsGreaterThanOrEqualTo(4.5 - 1e-10, Ratio(colors.Foreground, colors.Background));
                    Assert.AreEqual(style.Inverse ? style.Foreground!.Value : background, colors.Background);
                    if (variant == 0 && Ratio(style.Foreground!.Value, background) >= 4.5)
                    {
                        Assert.AreEqual(style.Foreground.Value, colors.Foreground);
                    }
                }
            }
        }
        var nearBlack = AnsiOutput.Colors(new AnsiStyle(Foreground: 0x050505), 0, 0x757575);
        Assert.IsLessThan(0x050505u, nearBlack.Foreground, "Prefer the nearby black solution, not an unnecessary flip to white.");
        var custom = AnsiOutput.Colors(new AnsiStyle(Foreground: 0xfefefe, Background: 0x010203), 0, 0xffffff);
        Assert.AreEqual(0x010203u, custom.Background);
    }

    [TestMethod]
    public void RepeatedCommandsAtTheRecordLimitRemainOneTextSpan()
    {
        var style = new AnsiStyle();
        var spans = AnsiOutput.Parse(string.Concat(Enumerable.Repeat("\u001b[31m", 13_000)) + "end", ref style);
        Assert.HasCount(1, spans);
        Assert.AreEqual("end", spans[0].Text);
        Assert.AreEqual(0xcd0000u, spans[0].Style.Foreground);
        var repeated = AnsiOutput.Parse(string.Concat(Enumerable.Repeat("\u001b[31mx", 10_000)), ref style);
        Assert.HasCount(1, repeated);
        Assert.AreEqual(new string('x', 10_000), repeated[0].Text);
        Assert.HasCount(0, AnsiOutput.Parse("\u001b]" + new string('x', 65_534), ref style));
        Assert.AreEqual("next", AnsiOutput.Parse("next", ref style)[0].Text);
    }

    private static JsonObject Describe(OutputText line)
    {
        var spans = new JsonArray();
        foreach (var span in line.Spans)
        {
            var value = new JsonObject { ["text"] = span.Text };
            if (span.Style.Bold) { value["bold"] = true; }
            if (span.Style.Dim) { value["dim"] = true; }
            if (span.Style.Italic) { value["italic"] = true; }
            if (span.Style.Underline) { value["underline"] = true; }
            if (span.Style.Inverse) { value["inverse"] = true; }
            if (span.Style.Foreground is { } foreground) { value["foreground"] = foreground.ToString("x6", CultureInfo.InvariantCulture); }
            if (span.Style.Background is { } background) { value["background"] = background.ToString("x6", CultureInfo.InvariantCulture); }
            spans.Add(value);
        }
        return new JsonObject { ["text"] = line.Text, ["spans"] = spans };
    }

    private static JsonNode Load() =>
        JsonNode.Parse(File.ReadAllText(Path.Combine(MonitorFixtureTests.FixtureDirectory(), "..", "ansi-output.json")))!;

    private static double Ratio(uint a, uint b)
    {
        static double Luminance(uint rgb)
        {
            static double Linear(uint component)
            {
                double c = component / 255.0;
                return c <= 0.04045 ? c / 12.92 : Math.Pow((c + 0.055) / 1.055, 2.4);
            }
            return (0.2126 * Linear((rgb >> 16) & 255)) + (0.7152 * Linear((rgb >> 8) & 255)) + (0.0722 * Linear(rgb & 255));
        }
        double x = Luminance(a);
        double y = Luminance(b);
        return (Math.Max(x, y) + 0.05) / (Math.Min(x, y) + 0.05);
    }
}
