using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Threading.Channels;

namespace Tuna.Monitor.Tests;

/// <summary>
/// A clock that only moves when the test advances it, counting every read so
/// a test can wait until the session has observed the current time.
/// </summary>
internal sealed class ManualTime : TimeProvider
{
    private long ticks;
    private int reads;

    public override long TimestampFrequency => TimeSpan.TicksPerSecond;

    public int Reads => Volatile.Read(ref this.reads);

    public override long GetTimestamp()
    {
        Interlocked.Increment(ref this.reads);
        return Interlocked.Read(ref this.ticks);
    }

    public void Advance(TimeSpan by) => Interlocked.Add(ref this.ticks, by.Ticks);
}

/// <summary>
/// A scripted broker: each <see cref="EventsAsync"/> call gets the next stream
/// the test opened with <see cref="OpenStream"/>, and every request is recorded.
/// </summary>
internal sealed class FakeBroker : IBrokerClient
{
    private readonly object gate = new();
    private readonly Queue<Channel<BrokerEvent>> streams = new();
    private readonly List<long> watches = [];
    private readonly List<ControlAction> performed = [];
    private readonly List<GetJobAnalyticsRequest> analyticsRequests = [];
    private Func<GetJobAnalyticsResponse> analytics = () =>
        throw new BrokerFailure("unimplemented", null, "unknown method GetJobAnalytics");
    private readonly List<GetJobOutputRequest> outputRequests = [];
    private readonly Queue<GetJobOutputResponse> outputs = new();
    private Func<Health> health;
    private FinishedHistoryPage recent = new(0, []);
    private BrokerFailure? performFailure;
    private BrokerFailure? recentFailure;
    private bool recentIsSet;
    private int healthChecks;
    private int recentQueries;

    public FakeBroker(Health? health = null)
    {
        var value = health ?? LiveHealth();
        this.health = () => value;
    }

    public static Health LiveHealth() => new()
    {
        ServiceIdentity = TunaContract.ServiceIdentity,
        ServiceVersion = TunaContract.ServiceVersion,
        ProtocolVersion = TunaContract.ProtocolVersion,
        MinProtocolVersion = TunaContract.ProtocolVersion,
        Live = true,
        Ready = true,
    };

    public IReadOnlyList<long> Watches
    {
        get
        {
            lock (this.gate)
            {
                return [.. this.watches];
            }
        }
    }

    public IReadOnlyList<ControlAction> Performed
    {
        get
        {
            lock (this.gate)
            {
                return [.. this.performed];
            }
        }
    }

    public int HealthChecks
    {
        get
        {
            lock (this.gate)
            {
                return this.healthChecks;
            }
        }
    }

    public int RecentQueries
    {
        get
        {
            lock (this.gate)
            {
                return this.recentQueries;
            }
        }
    }

    /// <summary>Queues the stream returned by the next watch and returns its writer.</summary>
    public ChannelWriter<BrokerEvent> OpenStream()
    {
        var channel = Channel.CreateUnbounded<BrokerEvent>();
        lock (this.gate)
        {
            this.streams.Enqueue(channel);
        }
        return channel.Writer;
    }

    public void SetHealth(Health value)
    {
        lock (this.gate)
        {
            this.health = () => value;
        }
    }

    public void FailHealth(BrokerFailure failure)
    {
        lock (this.gate)
        {
            this.health = () => throw failure;
        }
    }

    public void SetRecent(long eventSeq, params Job[] jobs)
    {
        lock (this.gate)
        {
            this.recent = new FinishedHistoryPage(eventSeq, jobs);
            this.recentFailure = null;
            this.recentIsSet = true;
        }
    }

    public void FailRecent(BrokerFailure failure)
    {
        lock (this.gate)
        {
            this.recentFailure = failure;
        }
    }

    public void FailControls(BrokerFailure? failure)
    {
        lock (this.gate)
        {
            this.performFailure = failure;
        }
    }

    public IReadOnlyList<GetJobAnalyticsRequest> AnalyticsRequests
    {
        get
        {
            lock (this.gate)
            {
                return [.. this.analyticsRequests];
            }
        }
    }

    public void SetAnalytics(GetJobAnalyticsResponse response)
    {
        lock (this.gate)
        {
            this.analytics = () => response;
        }
    }

    public void FailAnalytics(BrokerFailure failure)
    {
        lock (this.gate)
        {
            this.analytics = () => throw failure;
        }
    }

    public Task<GetJobAnalyticsResponse> JobAnalyticsAsync(GetJobAnalyticsRequest request, CancellationToken cancellationToken)
    {
        lock (this.gate)
        {
            this.analyticsRequests.Add(request);
            try
            {
                return Task.FromResult(this.analytics());
            }
            catch (BrokerFailure failure)
            {
                return Task.FromException<GetJobAnalyticsResponse>(failure);
            }
        }
    }

    public IReadOnlyList<GetJobOutputRequest> OutputRequests
    {
        get
        {
            lock (this.gate)
            {
                return [.. this.outputRequests];
            }
        }
    }

    /// <summary>Queues responses for successive output requests; with none queued the call is unimplemented.</summary>
    public void QueueOutput(params GetJobOutputResponse[] responses)
    {
        lock (this.gate)
        {
            foreach (var response in responses)
            {
                this.outputs.Enqueue(response);
            }
        }
    }

    public Task<GetJobOutputResponse> JobOutputAsync(GetJobOutputRequest request, CancellationToken cancellationToken)
    {
        lock (this.gate)
        {
            this.outputRequests.Add(request);
            return this.outputs.TryDequeue(out var response)
                ? Task.FromResult(response)
                : Task.FromException<GetJobOutputResponse>(new BrokerFailure("unimplemented", null, "unknown method GetJobOutput"));
        }
    }

    public Task<Health> HealthAsync(CancellationToken cancellationToken)
    {
        lock (this.gate)
        {
            this.healthChecks++;
            return Task.FromResult(this.health());
        }
    }

    public async IAsyncEnumerable<BrokerEvent> EventsAsync(long afterEventSeq, [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        Channel<BrokerEvent>? next;
        lock (this.gate)
        {
            this.watches.Add(afterEventSeq);
            this.streams.TryDequeue(out next);
        }
        if (next is null)
        {
            // No scripted stream: stay open (silent) until cancelled.
            await Task.Delay(Timeout.Infinite, cancellationToken);
            yield break;
        }
        await foreach (var brokerEvent in next.Reader.ReadAllAsync(cancellationToken))
        {
            if (brokerEvent.EventCase == BrokerEvent.EventOneofCase.Snapshot)
            {
                lock (this.gate)
                {
                    if (!this.recentIsSet)
                    {
                        this.recent = new FinishedHistoryPage(brokerEvent.EventSeq, this.recent.Jobs);
                    }
                }
            }
            yield return brokerEvent;
        }
    }

    public Task<FinishedHistoryPage> RecentFinishedJobsAsync(uint limit, CancellationToken cancellationToken)
    {
        lock (this.gate)
        {
            this.recentQueries++;
            return this.recentFailure is { } failure
                ? Task.FromException<FinishedHistoryPage>(failure)
                : Task.FromResult(this.recent);
        }
    }

    public Task PerformAsync(ControlAction action, CancellationToken cancellationToken)
    {
        lock (this.gate)
        {
            this.performed.Add(action);
            return this.performFailure is { } failure ? Task.FromException(failure) : Task.CompletedTask;
        }
    }
}

internal static class Fixtures
{
    public static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_000);

    public static Job Job(
        string id,
        JobState state,
        uint weight = 1,
        bool forced = false,
        uint? position = null,
        BlockedReason blocked = BlockedReason.Unspecified)
    {
        var job = new Job
        {
            JobId = id,
            Command = $"make {id}",
            State = state,
            Weight = weight,
            Forced = forced,
            RunnerConnected = true,
            BlockedReason = blocked,
        };
        if (position is { } value)
        {
            job.QueuePosition = value;
        }
        return job;
    }

    public static Job Attributed(string id, JobState state, string? worklog = null, string? repository = null, string? cwd = null)
    {
        var job = Job(id, state);
        job.Attribution = new Attribution();
        if (worklog is not null)
        {
            job.Attribution.Worklog = worklog;
        }
        if (repository is not null)
        {
            job.Attribution.Repository = repository;
        }
        if (cwd is not null)
        {
            job.Cwd = cwd;
        }
        return job;
    }

    public static BrokerStatus Status(uint capacity = 2, uint occupied = 0, bool paused = false) =>
        new() { Capacity = capacity, Occupied = occupied, QueueMode = paused ? QueueMode.Paused : QueueMode.Enabled };

    public static BrokerEvent Snapshot(long seq, Job[]? queue = null, Job[]? active = null, BrokerStatus? status = null)
    {
        var snapshot = new BrokerSnapshot { Status = status ?? Status(), Queue = new Queue() };
        snapshot.Queue.Jobs.Add(queue ?? []);
        snapshot.ActiveJobs.Add(active ?? []);
        return new BrokerEvent { EventSeq = seq, Snapshot = snapshot };
    }

    public static BrokerEvent JobEvent(long seq, Job job) => new() { EventSeq = seq, JobChanged = job };

    public static BrokerEvent Heartbeat(long seq, long intervalMs = 0)
    {
        var heartbeat = new Heartbeat();
        if (intervalMs > 0)
        {
            heartbeat.HeartbeatInterval = new Google.Protobuf.WellKnownTypes.Duration
            {
                Seconds = intervalMs / 1000,
                Nanos = (int)(intervalMs % 1000) * 1_000_000,
            };
        }
        return new BrokerEvent { EventSeq = seq, Heartbeat = heartbeat };
    }

    /// <summary>Polls <paramref name="condition"/> until it holds or two seconds pass.</summary>
    public static async Task<bool> Eventually(Func<bool> condition)
    {
        var clock = Stopwatch.StartNew();
        while (clock.Elapsed < TimeSpan.FromSeconds(2))
        {
            if (condition())
            {
                return true;
            }
            await Task.Delay(5);
        }
        return condition();
    }
}
