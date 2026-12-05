using System.Windows;

namespace Tuna.Monitor;

internal static class Program
{
    [STAThread]
    public static int Main(string[] arguments)
    {
        if (FixtureRenderer.Request(arguments) is var (fixture, output))
        {
            return FixtureRenderer.Run(fixture, output);
        }
        int port = MonitorOptions.Port(arguments, Environment.GetEnvironmentVariable);
        using var client = new GrpcBrokerClient(port);
        using var session = new MonitorSession(client);
        var application = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        var window = new MainWindow(session, port);
        using var tray = new TrayIndicator(session, window, application);
        session.Start();
        window.Show();
        int exit = application.Run();
        session.StopAsync().GetAwaiter().GetResult();
        return exit;
    }
}
