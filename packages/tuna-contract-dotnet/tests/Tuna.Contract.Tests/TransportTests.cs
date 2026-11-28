using System.Globalization;
using System.Text.Json;
using Grpc.Core;
using Grpc.Net.Client;

namespace Tuna.Contract.Tests;

[TestClass]
public sealed class TransportTests
{
    public TestContext TestContext { get; set; } = null!;

    // Run through TestDotnetGRPCCompatibility in apps/tuna/transport, which
    // serves a fake broker on one shared port and sets TUNA_TEST_DOTNET_PORT.
    [TestMethod]
    public async Task DotnetGrpcSharedPort()
    {
        var portText = Environment.GetEnvironmentVariable("TUNA_TEST_DOTNET_PORT");
        if (portText is null)
        {
            Assert.Inconclusive("Run through the shared-port Go integration probe.");
        }
        Assert.IsTrue(
            int.TryParse(portText, NumberStyles.None, CultureInfo.InvariantCulture, out var port) && port is >= 1 and <= 65535,
            $"Invalid TUNA_TEST_DOTNET_PORT: {portText}");

        var cancellation = this.TestContext.CancellationToken;
        var address = new Uri($"http://127.0.0.1:{port}");
        using var channel = GrpcChannel.ForAddress(address);
        var control = new ControlService.ControlServiceClient(channel);

        var health = await control.GetHealthAsync(new GetHealthRequest(), cancellationToken: cancellation);
        TunaContract.CheckService(health);
        Assert.IsFalse(health.Ready);

        var paused = await control.PauseQueueAsync(new PauseQueueRequest(), cancellationToken: cancellation);
        // The shared-port fake broker reports the legacy flag, as the Swift probe reads it.
#pragma warning disable CS0612
        Assert.IsTrue(paused.Paused);
#pragma warning restore CS0612
        using (var http = new HttpClient())
        {
            using var response = await http.GetAsync(new Uri(address, "/status"), cancellation);
            Assert.AreEqual(System.Net.HttpStatusCode.OK, response.StatusCode);
            using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync(cancellation));
            Assert.IsTrue(json.RootElement.GetProperty("paused").GetBoolean());
        }

        using (var watch = control.WatchEvents(new WatchEventsRequest(), cancellationToken: cancellation))
        {
            Assert.IsTrue(await watch.ResponseStream.MoveNext(cancellation), "WatchEvents ended without an event.");
            Assert.AreEqual(42L, watch.ResponseStream.Current.EventSeq);
        }

        var error = await Assert.ThrowsExactlyAsync<RpcException>(async () =>
            await control.CancelJobAsync(new CancelJobRequest { JobId = "job-1" }, cancellationToken: cancellation));
        Assert.AreEqual(StatusCode.FailedPrecondition, error.StatusCode);
        var info = TunaContract.GetErrorInfo(error);
        Assert.IsNotNull(info);
        Assert.AreEqual("tuna", info.Domain);
        Assert.AreEqual("JOB_NOT_WAITING", info.Reason);
        Assert.AreEqual(ErrorReason.JobNotWaiting, TunaContract.GetErrorReason(error));
    }
}
