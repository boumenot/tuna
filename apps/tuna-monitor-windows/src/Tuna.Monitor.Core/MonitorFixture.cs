using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Google.Protobuf;

namespace Tuna.Monitor;

public enum MonitorPage
{
    Active,
    Finished,
    Workload,
}

/// <summary>What a fixture shows: the page, tab, selection and history options.</summary>
public sealed record MonitorFixtureView(
    MonitorPage Page,
    ActiveTab Tab,
    string? SelectedJobId,
    int FinishedLimit,
    FinishedOutcome? Outcome,
    bool WorklogExpanded,
    WorkloadWindow WorkloadWindow,
    bool OutputViewer = false,
    OutputFilter OutputFilter = OutputFilter.All,
    bool Timestamps = false,
    bool RevealOutput = false,
    OutputTimestampMode TimestampMode = OutputTimestampMode.Off,
    bool WrapLines = false,
    string OutputTimeZone = "UTC",
    double OutputScrollX = 0,
    bool Colors = true,
    bool OutputFocused = false);

/// <summary>
/// A named, broker-independent monitor scenario from
/// <c>docs/design/monitor/fixtures</c>, shared with the macOS monitor.
/// Loading one replays its events through <see cref="MonitorState.Apply"/>
/// and <see cref="MonitorState.SetRecent"/>, so fixtures exercise the same
/// paths as a live broker.
/// </summary>
public sealed class MonitorFixture
{
    public const int FixedWidth = 1080;
    public const int FixedHeight = 760;

    private static readonly JsonParser Parser = new(JsonParser.Settings.Default);

    private MonitorFixture(string name, JsonObject root)
    {
        this.Name = name;
        this.Description = root["description"]?.GetValue<string>() ?? "";
        this.Now = Date(root["now"], "now", name);
        var window = root["window"] as JsonObject;
        this.Width = window?["width"]?.GetValue<int>() ?? FixedWidth;
        this.Height = window?["height"]?.GetValue<int>() ?? FixedHeight;
        this.Port = root["port"]?.GetValue<int>() ?? 49783;
        this.Home = root["home"]?.GetValue<string>() ?? "/home/user";

        var state = new MonitorState();
        var applied = root["lastUpdate"] is { } lastUpdate ? Date(lastUpdate, "lastUpdate", name) : this.Now;
        var events = root["events"] as JsonArray ?? [];
        for (var index = 0; index < events.Count; index++)
        {
            var brokerEvent = Message<BrokerEvent>(events[index], $"events[{index}]", name);
            if (state.Apply(brokerEvent, applied) != ApplyResult.Applied)
            {
                throw Invalid(name, $"events[{index}] was not applied");
            }
        }
        if (root["health"] is { } health)
        {
            state.Health = Message<Health>(health, "health", name);
        }
        if (root["recent"] is JsonObject recent)
        {
            var jobs = (recent["jobs"] as JsonArray ?? [])
                .Select((job, index) => Message<Job>(job, $"recent.jobs[{index}]", name))
                .ToArray();
            var seq = recent["eventSeq"] is { } seqNode ? ParseInt64(seqNode) : state.LastEventSeq;
            if (!state.SetRecent(new FinishedHistoryPage(seq, jobs)))
            {
                throw Invalid(name, "recent.eventSeq is older than the events");
            }
        }
        var connection = root["connection"] as JsonObject;
        var message = connection?["message"]?.GetValue<string>() ?? "";
        state.Connection = (connection?["kind"]?.GetValue<string>() ?? "live") switch
        {
            "live" => Connection.Live,
            "connecting" => Connection.Connecting,
            "unavailable" => Connection.Unavailable(message),
            "incompatible" => Connection.Incompatible(message),
            "brokerError" => Connection.BrokerError(message),
            var other => throw Invalid(name, $"unknown connection kind {other}"),
        };
        state.Notice = root["notice"]?.GetValue<string>();
        state.ControlError = root["controlError"]?.GetValue<string>();

        var view = root["view"] as JsonObject;
        var workloadWindow = Workload.Parse(view?["workloadWindow"]?.GetValue<string>() ?? "24h")
            ?? throw Invalid(name, "unknown workloadWindow");
        if (root["analytics"] is { } analytics)
        {
            state.Analytics = Message<GetJobAnalyticsResponse>(analytics, "analytics", name);
            state.AnalyticsWindow = workloadWindow;
            state.AnalyticsLoad = AnalyticsLoad.Available;
        }
        switch (root["analyticsLoad"]?.GetValue<string>())
        {
            case null:
                break;
            case "loading":
                state.AnalyticsLoad = AnalyticsLoad.Loading;
                break;
            case "unsupported":
                state.AnalyticsLoad = AnalyticsLoad.Unsupported;
                break;
            case "unavailable":
                state.AnalyticsLoad = AnalyticsLoad.Unavailable;
                state.AnalyticsError = root["analyticsError"]?.GetValue<string>() ?? "";
                break;
            case var other:
                throw Invalid(name, $"unknown analyticsLoad {other}");
        }
        if (root["output"] is { } output)
        {
            state.Output = Message<GetJobOutputResponse>(output, "output", name);
            state.OutputJobId = view?["selectedJobId"]?.GetValue<string>();
            state.OutputLoad = OutputLoad.Available;
        }
        switch (root["outputLoad"]?.GetValue<string>())
        {
            case null:
                break;
            case "loading":
                state.OutputLoad = OutputLoad.Loading;
                break;
            case "unsupported":
                state.OutputLoad = OutputLoad.Unsupported;
                break;
            case "unavailable":
                state.OutputLoad = OutputLoad.Unavailable;
                state.OutputError = root["outputError"]?.GetValue<string>() ?? "";
                break;
            case var other:
                throw Invalid(name, $"unknown outputLoad {other}");
        }
        if (root["outputLoad"] is not null)
        {
            state.OutputJobId = view?["selectedJobId"]?.GetValue<string>();
        }
        if (root["fullOutput"] is { } full)
        {
            var response = Message<GetJobOutputResponse>(full, "fullOutput", name);
            this.FullOutput = new FullOutput(response.Summary, [.. response.Lines]);
        }
        this.State = state;

        var filter = JobOutput.ParseFilter(view?["outputFilter"]?.GetValue<string>() ?? "all")
            ?? throw Invalid(name, "unknown outputFilter");
        var page = (view?["page"]?.GetValue<string>() ?? "active") switch
        {
            "active" => MonitorPage.Active,
            "finished" => MonitorPage.Finished,
            "workload" => MonitorPage.Workload,
            var other => throw Invalid(name, $"unknown view page {other}"),
        };
        var tab = (view?["tab"]?.GetValue<string>() ?? "active") switch
        {
            "active" => ActiveTab.Active,
            "running" => ActiveTab.Running,
            "queued" => ActiveTab.Queued,
            "attention" => ActiveTab.Attention,
            var other => throw Invalid(name, $"unknown view tab {other}"),
        };
        FinishedOutcome? outcome = view?["outcome"]?.GetValue<string>() switch
        {
            null => null,
            "success" => FinishedOutcome.Succeeded,
            "failed" => FinishedOutcome.Failed,
            "cancelled" => FinishedOutcome.Cancelled,
            "unknown" => FinishedOutcome.Unknown,
            var other => throw Invalid(name, $"unknown outcome {other}"),
        };
        var limit = view?["finishedLimit"]?.GetValue<int>() ?? FinishedHistory.DefaultLimit;
        if (!FinishedHistory.AvailableLimits.Contains(limit))
        {
            throw Invalid(name, $"finishedLimit {limit} is not an available window");
        }
        this.View = new MonitorFixtureView(
            page,
            tab,
            view?["selectedJobId"]?.GetValue<string>(),
            limit,
            outcome,
            view?["worklogExpanded"]?.GetValue<bool>() ?? false,
            workloadWindow,
            view?["outputViewer"]?.GetValue<bool>() ?? false,
            filter,
            view?["timestamps"]?.GetValue<bool>() ?? false,
            view?["revealOutput"]?.GetValue<bool>() ?? false,
            Enum.TryParse<OutputTimestampMode>(view?["timestampMode"]?.GetValue<string>()
                ?? ((view?["timestamps"]?.GetValue<bool>() ?? false) ? "elapsed" : "off"), true, out var mode) && Enum.IsDefined(mode)
                ? mode : throw Invalid(name, "unknown timestampMode"),
            view?["wrapLines"]?.GetValue<bool>() ?? false,
            view?["outputTimeZone"]?.GetValue<string>() ?? "UTC",
            view?["outputScrollX"]?.GetValue<double>() ?? 0,
            view?["colors"]?.GetValue<bool>() ?? true,
            view?["outputFocused"]?.GetValue<bool>() ?? false);
        this.Expect = root["expect"] as JsonObject ?? [];
    }

    public string Name { get; }

    public string Description { get; }

    public DateTimeOffset Now { get; }

    public int Width { get; }

    public int Height { get; }

    public int Port { get; }

    public string Home { get; }

    public MonitorState State { get; }

    public MonitorFixtureView View { get; }

    /// <summary>The fixture's expectations, for tests.</summary>
    public JsonObject Expect { get; }

    /// <summary>The selected job's retained output for the viewer.</summary>
    public FullOutput? FullOutput { get; }

    /// <summary>The observation time for ages: <see cref="Now"/> while live, otherwise frozen.</summary>
    public DateTimeOffset? ObservedAt => Presentation.ObservationTime(this.State, this.Now);

    public static MonitorFixture Load(string path)
    {
        ArgumentNullException.ThrowIfNull(path);
        return Parse(File.ReadAllText(path), Path.GetFileNameWithoutExtension(path));
    }

    public static MonitorFixture Parse(string json, string name)
    {
        ArgumentNullException.ThrowIfNull(json);
        ArgumentNullException.ThrowIfNull(name);
        JsonNode? root;
        try
        {
            root = JsonNode.Parse(json);
        }
        catch (JsonException error)
        {
            throw Invalid(name, error.Message);
        }
        return root is JsonObject value ? new MonitorFixture(name, value) : throw Invalid(name, "the fixture is not a JSON object");
    }

    // Protobuf JSON writes int64 as a string; accept either form.
    private static long ParseInt64(JsonNode value) =>
        value.GetValueKind() == JsonValueKind.String
            ? long.Parse(value.GetValue<string>(), CultureInfo.InvariantCulture)
            : value.GetValue<long>();

    private static DateTimeOffset Date(JsonNode? value, string field, string name) =>
        value?.GetValueKind() == JsonValueKind.String
        && DateTimeOffset.TryParse(value.GetValue<string>(), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var date)
            ? date.ToUniversalTime()
            : throw Invalid(name, $"{field} must be an ISO 8601 UTC time");

    private static T Message<T>(JsonNode? value, string field, string name)
        where T : IMessage<T>, new()
    {
        try
        {
            return Parser.Parse<T>(value?.ToJsonString() ?? "null");
        }
        catch (Exception error) when (error is InvalidProtocolBufferException or InvalidJsonException or FormatException)
        {
            throw Invalid(name, $"{field}: {error.Message}");
        }
    }

    private static InvalidDataException Invalid(string name, string message) => new($"{name}: {message}");
}
