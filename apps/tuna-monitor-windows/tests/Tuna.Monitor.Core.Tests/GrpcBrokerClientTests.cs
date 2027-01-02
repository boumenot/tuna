using System.Buffers.Binary;
using System.Net;
using Google.Protobuf;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.Extensions.Logging;

namespace Tuna.Monitor.Tests;

[TestClass]
public sealed class GrpcBrokerClientTests
{
    [TestMethod]
    public async Task RecentFinishedJobsAcceptsResponsesOverFourMebibytes()
    {
        var response = new ListJobsResponse { EventSeq = 7 };
        for (var i = 0; i < 500; i++)
        {
            response.Jobs.Add(new Job { JobId = $"job-{i}", Command = new string('x', 9_000), State = JobState.Finished });
        }
        var message = response.ToByteArray();
        Assert.IsGreaterThan(4 * 1024 * 1024, message.Length);

        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(kestrel =>
            kestrel.Listen(IPAddress.Loopback, 0, listen => listen.Protocols = HttpProtocols.Http2));
        await using var app = builder.Build();
        app.MapPost("/tuna.ControlService/ListJobs", async context =>
        {
            context.Response.ContentType = "application/grpc";
            var prefix = new byte[5];
            BinaryPrimitives.WriteUInt32BigEndian(prefix.AsSpan(1), (uint)message.Length);
            await context.Response.Body.WriteAsync(prefix);
            await context.Response.Body.WriteAsync(message);
            context.Response.AppendTrailer("grpc-status", "0");
        });
        await app.StartAsync();

        using var client = new GrpcBrokerClient(new Uri(app.Urls.Single()).Port);
        var page = await client.RecentFinishedJobsAsync(500, CancellationToken.None);

        Assert.AreEqual(7, page.EventSeq);
        Assert.HasCount(500, page.Jobs);
    }
}
