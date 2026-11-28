using System.Globalization;

namespace Tuna.Monitor;

public static class MonitorOptions
{
    /// <summary>
    /// <c>--port N</c>, then <c>TUNA_MONITOR_PORT</c>, then the broker's default port.
    /// </summary>
    public static int Port(IReadOnlyList<string> arguments, Func<string, string?> environment)
    {
        ArgumentNullException.ThrowIfNull(arguments);
        ArgumentNullException.ThrowIfNull(environment);
        for (var index = 0; index + 1 < arguments.Count; index++)
        {
            if (arguments[index] == "--port")
            {
                if (TryParse(arguments[index + 1], out var port))
                {
                    return port;
                }
                break;
            }
        }
        return TryParse(environment("TUNA_MONITOR_PORT"), out var configured) ? configured : GrpcBrokerClient.DefaultPort;
    }

    private static bool TryParse(string? text, out int port) =>
        int.TryParse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out port) && port is >= 1 and <= 65535;
}
