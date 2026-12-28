using System.Reflection;
using Google.Protobuf.Reflection;
using Google.Rpc;
using Grpc.Core;

namespace Tuna;

/// <summary>
/// Constants and checks shared by every Tuna client. The protobuf messages
/// and gRPC clients in this assembly are generated from docs/tuna.proto.
/// </summary>
public static class TunaContract
{
    /// <summary>The <c>google.rpc.ErrorInfo</c> domain attached to every non-OK status.</summary>
    public const string ErrorDomain = "tuna";

    public const string ServiceIdentity = "tuna";

    /// <summary>Informational; compatibility uses the protocol range.</summary>
    public static string ServiceVersion { get; } = typeof(TunaContract).Assembly
        .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion
        ?? throw new InvalidOperationException("Tuna.Contract has no informational version.");

    /// <summary>The wire protocol this client speaks.</summary>
    public const uint ProtocolVersion = 1;

    /// <summary>
    /// Accepts a live Tuna broker whose protocol range includes
    /// <paramref name="clientProtocol"/>. Service versions are informational.
    /// </summary>
    public static void CheckService(Health health, uint clientProtocol = ProtocolVersion)
    {
        ArgumentNullException.ThrowIfNull(health);
        if (health.ServiceIdentity != ServiceIdentity)
        {
            throw new ServiceCompatibilityException(ServiceCompatibilityError.IdentityMismatch);
        }
        if (health.MinProtocolVersion == 0 || health.ProtocolVersion == 0)
        {
            throw new ServiceCompatibilityException(ServiceCompatibilityError.MissingProtocolVersion);
        }
        if (clientProtocol < health.MinProtocolVersion || clientProtocol > health.ProtocolVersion)
        {
            throw new ServiceCompatibilityException(ServiceCompatibilityError.IncompatibleVersion);
        }
        if (!health.Live)
        {
            throw new ServiceCompatibilityException(ServiceCompatibilityError.NotLive);
        }
    }

    /// <summary>
    /// Returns the Tuna <see cref="ErrorInfo"/> carried in a failed call's
    /// <c>grpc-status-details-bin</c> trailer, or null when there is none.
    /// </summary>
    public static ErrorInfo? GetErrorInfo(RpcException exception)
    {
        ArgumentNullException.ThrowIfNull(exception);
        return exception.GetRpcStatus()?.GetDetail<ErrorInfo>() is { Domain: ErrorDomain } info ? info : null;
    }

    /// <summary>Returns the Tuna error reason of a failed call, or null when it carries none.</summary>
    public static ErrorReason? GetErrorReason(RpcException exception)
    {
        var reason = GetErrorInfo(exception)?.Reason;
        return reason is null ? null : ErrorReasonDescriptor.FindValueByName(reason) is { } value ? (ErrorReason)value.Number : null;
    }

    private static readonly EnumDescriptor ErrorReasonDescriptor =
        TunaReflection.Descriptor.EnumTypes.Single(type => type.ClrType == typeof(ErrorReason));
}

public enum ServiceCompatibilityError
{
    IdentityMismatch,
    IncompatibleVersion,
    MissingProtocolVersion,
    NotLive,
}

public sealed class ServiceCompatibilityException : Exception
{
    public ServiceCompatibilityException(ServiceCompatibilityError error)
        : base($"Tuna service compatibility check failed: {error}.")
    {
        this.Error = error;
    }

    public ServiceCompatibilityError Error { get; }
}
