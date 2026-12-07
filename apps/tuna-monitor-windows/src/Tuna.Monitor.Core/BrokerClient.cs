using System.Runtime.CompilerServices;
using Grpc.Core;
using Grpc.Net.Client;

namespace Tuna.Monitor;

/// <summary>
/// The broker operations the monitor uses. The gRPC implementation talks to a
/// <c>tuna service</c> broker; tests substitute a scripted client.
/// </summary>
public interface IBrokerClient
{
    Task<Health> HealthAsync(CancellationToken cancellationToken);

    /// <summary>Broker events after <paramref name="afterEventSeq"/>; 0 starts with a fresh snapshot.</summary>
    IAsyncEnumerable<BrokerEvent> EventsAsync(long afterEventSeq, CancellationToken cancellationToken);

    /// <summary>A bounded, completion-ordered finished-history page and its atomic event-stream fence.</summary>
    Task<FinishedHistoryPage> RecentFinishedJobsAsync(uint limit, CancellationToken cancellationToken);

    Task PerformAsync(ControlAction action, CancellationToken cancellationToken);

    /// <summary>Job and host analytics; brokers older than the call fail <c>unimplemented</c>.</summary>
    Task<GetJobAnalyticsResponse> JobAnalyticsAsync(GetJobAnalyticsRequest request, CancellationToken cancellationToken);

    /// <summary>A job's captured output; brokers older than the call fail <c>unimplemented</c>.</summary>
    Task<GetJobOutputResponse> JobOutputAsync(GetJobOutputRequest request, CancellationToken cancellationToken);
}

public sealed record FinishedHistoryPage(long EventSeq, IReadOnlyList<Job> Jobs);

/// <summary>A client for a monitor that must not contact a broker; every call fails.</summary>
public sealed class UnavailableBrokerClient(string message) : IBrokerClient
{
    public Task<Health> HealthAsync(CancellationToken cancellationToken) =>
        Task.FromException<Health>(this.Failure());

    public async IAsyncEnumerable<BrokerEvent> EventsAsync(
        long afterEventSeq, [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        await Task.Yield();
        throw this.Failure();
#pragma warning disable CS0162 // An iterator needs a yield to be one.
        yield break;
#pragma warning restore CS0162
    }

    public Task<FinishedHistoryPage> RecentFinishedJobsAsync(uint limit, CancellationToken cancellationToken) =>
        Task.FromException<FinishedHistoryPage>(this.Failure());

    public Task PerformAsync(ControlAction action, CancellationToken cancellationToken) =>
        Task.FromException(this.Failure());

    public Task<GetJobAnalyticsResponse> JobAnalyticsAsync(GetJobAnalyticsRequest request, CancellationToken cancellationToken) =>
        Task.FromException<GetJobAnalyticsResponse>(this.Failure());

    public Task<GetJobOutputResponse> JobOutputAsync(GetJobOutputRequest request, CancellationToken cancellationToken) =>
        Task.FromException<GetJobOutputResponse>(this.Failure());

    private BrokerFailure Failure() => new("error", null, message);
}

/// <summary>A broker or transport failure reduced to what the monitor presents.</summary>
public sealed class BrokerFailure : Exception
{
    public BrokerFailure(string code, string? reason, string detail)
        : base(detail)
    {
        this.Code = code;
        this.Reason = reason;
        this.Detail = detail;
    }

    public BrokerFailure()
        : this("error", null, "")
    {
    }

    public BrokerFailure(string message)
        : this("error", null, message)
    {
    }

    public BrokerFailure(string message, Exception innerException)
        : base(message, innerException)
    {
        this.Code = "error";
        this.Detail = message;
    }

    /// <summary>The gRPC status code name in camel case, e.g. <c>unavailable</c>.</summary>
    public string Code { get; }

    /// <summary>The <c>tuna</c> <c>ErrorInfo</c> reason, e.g. <c>EVENTS_EXPIRED</c>, when present.</summary>
    public string? Reason { get; }

    public string Detail { get; }

    public bool IsEventsExpired => this.Reason == "EVENTS_EXPIRED";

    public override string ToString()
    {
        var detail = this.Detail.Length == 0 ? this.Code : this.Detail;
        return this.Reason is null ? detail : $"{this.Reason}: {detail}";
    }

    public static BrokerFailure From(Exception error)
    {
        switch (error)
        {
            case BrokerFailure failure:
                return failure;
            case RpcException rpc:
                string? reason = null;
                try
                {
                    reason = TunaContract.GetErrorInfo(rpc)?.Reason;
                }
                catch (Google.Protobuf.InvalidProtocolBufferException)
                {
                }
                return new BrokerFailure(CodeName(rpc.StatusCode), reason, rpc.Status.Detail);
            case OperationCanceledException:
                return new BrokerFailure("cancelled", null, "request cancelled");
            default:
                return new BrokerFailure("error", null, error.Message);
        }
    }

    private static string CodeName(StatusCode code)
    {
        var name = code.ToString();
        return char.ToLowerInvariant(name[0]) + name[1..];
    }
}

/// <summary>
/// Plaintext gRPC to the broker on the IPv4 loopback address. The broker API
/// is unauthenticated; any local process can reach the same port.
/// </summary>
public sealed class GrpcBrokerClient : IBrokerClient, IDisposable
{
    public const int DefaultPort = 49783;

    private readonly GrpcChannel channel;
    private readonly ControlService.ControlServiceClient control;
    private readonly TimeSpan timeout;

    public GrpcBrokerClient(int port = DefaultPort, TimeSpan? timeout = null)
    {
        this.channel = GrpcChannel.ForAddress($"http://127.0.0.1:{port}");
        this.control = new ControlService.ControlServiceClient(this.channel);
        this.timeout = timeout ?? TimeSpan.FromSeconds(5);
    }

    public void Dispose() => this.channel.Dispose();

    public Task<Health> HealthAsync(CancellationToken cancellationToken) =>
        this.CallAsync(async options => await this.control.GetHealthAsync(new GetHealthRequest(), options), cancellationToken);

    public Task<FinishedHistoryPage> RecentFinishedJobsAsync(uint limit, CancellationToken cancellationToken) =>
        this.CallAsync<FinishedHistoryPage>(async options =>
        {
            var request = new ListJobsRequest { PageSize = limit, OrderByFinishedAt = true };
            request.States.Add(JobState.Finished);
            var response = await this.control.ListJobsAsync(request, options);
            return new FinishedHistoryPage(response.EventSeq, [.. response.Jobs]);
        }, cancellationToken);

    public Task<GetJobAnalyticsResponse> JobAnalyticsAsync(GetJobAnalyticsRequest request, CancellationToken cancellationToken) =>
        this.CallAsync(async options => await this.control.GetJobAnalyticsAsync(request, options), cancellationToken);

    public Task<GetJobOutputResponse> JobOutputAsync(GetJobOutputRequest request, CancellationToken cancellationToken) =>
        this.CallAsync(async options => await this.control.GetJobOutputAsync(request, options), cancellationToken);

    public Task PerformAsync(ControlAction action, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(action);
        return this.CallAsync<object?>(async options =>
        {
            switch (action.Kind)
            {
                case ControlKind.Pause:
                    await this.control.PauseQueueAsync(new PauseQueueRequest(), options);
                    break;
                case ControlKind.Resume:
                    await this.control.ResumeQueueAsync(new ResumeQueueRequest(), options);
                    break;
                case ControlKind.MoveToFront:
                    await this.control.MoveJobAsync(new MoveJobRequest { JobId = action.Job!.Id, ToFront = true }, options);
                    break;
                case ControlKind.MoveToBack:
                    await this.control.MoveJobAsync(new MoveJobRequest { JobId = action.Job!.Id, ToBack = true }, options);
                    break;
                case ControlKind.ForceStart:
                    await this.control.ForceStartJobAsync(new ForceStartJobRequest { JobId = action.Job!.Id }, options);
                    break;
                case ControlKind.Cancel:
                    await this.control.CancelJobAsync(
                        new CancelJobRequest { JobId = action.Job!.Id, Reason = ControlAction.CancelReason }, options);
                    break;
            }
            return null;
        }, cancellationToken);
    }

    public async IAsyncEnumerable<BrokerEvent> EventsAsync(
        long afterEventSeq, [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        using var call = this.control.WatchEvents(
            new WatchEventsRequest { AfterEventSeq = afterEventSeq }, cancellationToken: cancellationToken);
        var stream = call.ResponseStream;
        while (true)
        {
            bool next;
            try
            {
                next = await stream.MoveNext(cancellationToken);
            }
            catch (RpcException error) when (!cancellationToken.IsCancellationRequested)
            {
                throw BrokerFailure.From(error);
            }
            if (!next)
            {
                yield break;
            }
            yield return stream.Current;
        }
    }

    private async Task<T> CallAsync<T>(Func<CallOptions, Task<T>> body, CancellationToken cancellationToken = default)
    {
        try
        {
            return await body(new CallOptions(deadline: DateTime.UtcNow + this.timeout, cancellationToken: cancellationToken));
        }
        catch (RpcException error)
        {
            throw BrokerFailure.From(error);
        }
    }
}
