using System.Globalization;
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

    public const string ServiceVersion = "3.0.0-dev.3";

    public static void CheckService(Health health, string clientVersion = ServiceVersion, uint minimumMinor = 0)
    {
        ArgumentNullException.ThrowIfNull(health);
        ArgumentNullException.ThrowIfNull(clientVersion);
        if (health.ServiceIdentity != ServiceIdentity)
        {
            throw new ServiceCompatibilityException(ServiceCompatibilityError.IdentityMismatch);
        }
        if (health.ServiceVersion.Length == 0)
        {
            throw new ServiceCompatibilityException(ServiceCompatibilityError.MissingServiceVersion);
        }
        if (ParseVersion(clientVersion) is not { } client
            || ParseVersion(health.ServiceVersion) is not { } server
            || client.Major != server.Major
            || server.Minor < minimumMinor
            || ((client.Prerelease || server.Prerelease) && clientVersion != health.ServiceVersion))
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

    private readonly record struct Version(ulong Major, ulong Minor, bool Prerelease);

    private static Version? ParseVersion(string text)
    {
        var plus = text.IndexOf('+');
        if (plus >= 0 && !Identifiers(text[(plus + 1)..], rejectLeadingZeros: false))
        {
            return null;
        }
        var withoutBuild = plus >= 0 ? text[..plus] : text;
        var dash = withoutBuild.IndexOf('-');
        if (dash >= 0 && !Identifiers(withoutBuild[(dash + 1)..], rejectLeadingZeros: true))
        {
            return null;
        }
        var core = (dash >= 0 ? withoutBuild[..dash] : withoutBuild).Split('.');
        if (core.Length != 3
            || !core.All(IsNumber)
            || !ulong.TryParse(core[0], NumberStyles.None, CultureInfo.InvariantCulture, out var major)
            || !ulong.TryParse(core[1], NumberStyles.None, CultureInfo.InvariantCulture, out var minor))
        {
            return null;
        }
        return new Version(major, minor, dash >= 0);
    }

    private static bool IsNumber(string text) =>
        text.Length > 0 && (text.Length == 1 || text[0] != '0') && text.All(char.IsAsciiDigit);

    private static bool Identifiers(string text, bool rejectLeadingZeros) =>
        text.Split('.').All(identifier =>
            identifier.Length > 0
            && identifier.All(c => char.IsAsciiLetterOrDigit(c) || c == '-')
            && !(rejectLeadingZeros && identifier.Length > 1 && identifier[0] == '0' && identifier.All(char.IsAsciiDigit)));
}

public enum ServiceCompatibilityError
{
    IdentityMismatch,
    IncompatibleVersion,
    MissingServiceVersion,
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
