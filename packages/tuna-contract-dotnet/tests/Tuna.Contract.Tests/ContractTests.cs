using Google.Protobuf;
using Google.Protobuf.WellKnownTypes;
using Google.Rpc;
using Grpc.Core;

[assembly: Parallelize(Scope = ExecutionScope.MethodLevel)]

namespace Tuna.Contract.Tests;

[TestClass]
public sealed class ContractTests
{
    // The Go bindings test in apps/tuna/gen/tunapb asserts the same bytes.
    private const string SubmitJobHex =
        "0a2431623461323765632d376537352d346333612d396436322d33323236326538613836343812096461727420746573"
        + "741a042f72657020022a0d0a0474756e611205302e302e3132150a0c626f756d656e6f742f7265702a056275696c643a"
        + "260a2430663162633533632d396135612d343165652d613232622d643462363139303734666233";

    private static SubmitJobRequest SampleSubmitJob() => new()
    {
        IdempotencyKey = "1b4a27ec-7e75-4c3a-9d62-32262e8a8648",
        Command = "dart test",
        Cwd = "/rep",
        Weight = 2,
        Client = new ClientInfo { Name = "tuna", Version = "0.0.1" },
        Attribution = new Attribution { Repository = "boumenot/rep", Purpose = "build" },
        Runner = new RunnerIncarnation { IncarnationId = "0f1bc53c-9a5a-41ee-a22b-d4b619074fb3" },
    };

    private static string Hex(IMessage message) => Convert.ToHexStringLower(message.ToByteArray());

    [TestMethod]
    public void SubmitJobMatchesGoEncoding()
    {
        var request = SampleSubmitJob();
        Assert.AreEqual(SubmitJobHex, Hex(request));
        var decoded = SubmitJobRequest.Parser.ParseFrom(request.ToByteArray());
        Assert.AreEqual(request, decoded);
        Assert.IsFalse(decoded.HasRetryOfJobId);
    }

    [TestMethod]
    public void FinishMeasurementsMatchGoEncoding()
    {
        var report = new ReportFinishedRequest
        {
            JobId = "job",
            GrantId = "grant",
            Process = new ProcessIdentity
            {
                Pid = 42,
                StartTime = new Timestamp { Seconds = 1_764_121_200, Nanos = 123_456_789 },
            },
            Elapsed = new Duration(),
            RootCpuTime = new Duration { Seconds = 1, Nanos = 234_000_000 },
        };
        Assert.AreEqual("0a036a6f6212056772616e742a0f082a120b08f0b499c90610959aef3a32003a07080110809dca6f", Hex(report));
        var decoded = ReportFinishedRequest.Parser.ParseFrom(report.ToByteArray());
        Assert.AreEqual(report, decoded);
        Assert.IsNotNull(decoded.Elapsed);
        Assert.AreEqual(new Duration(), decoded.Elapsed);
        Assert.AreEqual(new Duration { Seconds = 1, Nanos = 234_000_000 }, decoded.RootCpuTime);
    }

    [TestMethod]
    public void StatusLoadAveragesMatchGoEncoding()
    {
        var status = new BrokerStatus { LoadAverage1M = 1.25, LoadAverage5M = 2.5, LoadAverage15M = 0 };
        Assert.AreEqual("51000000000000f43f8101000000000000044089010000000000000000", Hex(status));
        var decoded = BrokerStatus.Parser.ParseFrom(status.ToByteArray());
        Assert.AreEqual(status, decoded);
        Assert.IsTrue(decoded.HasLoadAverage15M);
        Assert.AreEqual(0, decoded.LoadAverage15M);
    }

    [TestMethod]
    public void ContractNames()
    {
        Assert.AreEqual("tuna.RunnerService", RunnerService.Descriptor.FullName);
        Assert.AreEqual("tuna.ControlService", ControlService.Descriptor.FullName);
        Assert.AreEqual(5, (int)ErrorReason.JobNotWaiting);
        Assert.AreEqual("tuna", TunaContract.ErrorDomain);
    }

    [TestMethod]
    public void ServiceIdentityAndVersion()
    {
        var health = new Health
        {
            Live = true,
            Ready = false,
            ServiceIdentity = "tuna",
            ServiceVersion = TunaContract.ServiceVersion,
        };
        TunaContract.CheckService(health);

        AssertError(ServiceCompatibilityError.IdentityMismatch, () => TunaContract.CheckService(With(health, h => h.ServiceIdentity = "unrelated")));
        AssertError(ServiceCompatibilityError.IncompatibleVersion, () => TunaContract.CheckService(With(health, h => h.ServiceVersion = "4.0.0")));
        AssertError(ServiceCompatibilityError.IncompatibleVersion, () => TunaContract.CheckService(health, minimumMinor: 1));
        AssertError(ServiceCompatibilityError.MissingServiceVersion, () => TunaContract.CheckService(With(health, h => h.ServiceVersion = "")));
        AssertError(ServiceCompatibilityError.NotLive, () => TunaContract.CheckService(With(health, h => h.Live = false)));
    }

    [TestMethod]
    [DataRow("3.0.0-dev.1", "3.0.0-dev.1", 0u, true)]
    [DataRow("3.0.0-dev.1", "3.0.0-dev.2", 0u, false)]
    [DataRow("3.0.0-dev.3", "3.0.0-dev.3", 0u, true)]
    [DataRow("3.0.0-dev.3", "3.0.0-dev.2", 0u, false)]
    [DataRow("3.0.0-dev.1", "3.0.0", 0u, false)]
    [DataRow("3.0.0", "3.0.0-dev.1", 0u, false)]
    [DataRow("2.1.0", "2.3.5", 2u, true)]
    [DataRow("2.1.0", "2.1.9", 2u, false)]
    [DataRow("2.0.0+client", "2.1.0+server", 1u, true)]
    [DataRow("02.0.0", "2.0.0", 0u, false)]
    [DataRow("2.0.0-dev.01", "2.0.0-dev.01", 0u, false)]
    [DataRow("2.0.0", "2.0.0+bad+metadata", 0u, false)]
    public void VersionCompatibility(string client, string server, uint minimumMinor, bool compatible)
    {
        var health = new Health { Live = true, ServiceIdentity = "tuna", ServiceVersion = server };
        bool accepted;
        try
        {
            TunaContract.CheckService(health, client, minimumMinor);
            accepted = true;
        }
        catch (ServiceCompatibilityException)
        {
            accepted = false;
        }
        Assert.AreEqual(compatible, accepted);
    }

    [TestMethod]
    public void StructuredErrorReason()
    {
        var status = new Google.Rpc.Status
        {
            Code = (int)Code.FailedPrecondition,
            Message = "job is not waiting",
            Details = { Any.Pack(new ErrorInfo { Domain = "tuna", Reason = "JOB_NOT_WAITING" }) },
        };
        Assert.AreEqual(ErrorReason.JobNotWaiting, TunaContract.GetErrorReason(status.ToRpcException()));

        status.Details[0] = Any.Pack(new ErrorInfo { Domain = "other", Reason = "JOB_NOT_WAITING" });
        Assert.IsNull(TunaContract.GetErrorInfo(status.ToRpcException()));
        Assert.IsNull(TunaContract.GetErrorReason(new RpcException(new Grpc.Core.Status(StatusCode.Internal, "plain"))));
    }

    private static Health With(Health health, Action<Health> change)
    {
        var copy = health.Clone();
        change(copy);
        return copy;
    }

    private static void AssertError(ServiceCompatibilityError expected, Action action)
    {
        var exception = Assert.ThrowsExactly<ServiceCompatibilityException>(action);
        Assert.AreEqual(expected, exception.Error);
    }
}
