using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Threading;

namespace Tuna.Monitor;

internal sealed class SidebarCommandView : Border
{
    private readonly StackPanel lines = new();
    private readonly Button toggle = new() { Margin = new Thickness(0, 3, 5, 0) };
    private JobSidebar.Command? command;
    private string? jobId;
    private bool expanded;

    public SidebarCommandView()
    {
        this.Background = MainWindow.Tint(MainWindow.Secondary, 0.08);
        this.BorderBrush = MainWindow.Rule;
        this.BorderThickness = new Thickness(1);
        this.CornerRadius = new CornerRadius(4);
        this.Padding = new Thickness(5);
        this.Margin = new Thickness(0, 0, 0, 6);
        var copy = new Button { Content = "Copy", Margin = new Thickness(0, 3, 0, 0) };
        AutomationProperties.SetName(copy, "Copy command");
        copy.Click += (_, _) =>
        {
            if (this.command is { } command)
            {
                SidebarActions.Copy(command.Original);
            }
        };
        this.toggle.Click += (_, _) =>
        {
            this.expanded = !this.expanded;
            this.Render();
        };
        var actions = new DockPanel { LastChildFill = false };
        DockPanel.SetDock(copy, Dock.Right);
        actions.Children.Add(copy);
        actions.Children.Add(this.toggle);
        this.Child = new StackPanel
        {
            Children =
            {
                new ScrollViewer
                {
                    Content = this.lines,
                    HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                    VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
                },
                actions,
            },
        };
    }

    public void Update(Job job, string home)
    {
        if (job.JobId != this.jobId || job.Command != this.command?.Original)
        {
            this.jobId = job.JobId;
            this.command = JobSidebar.FormatCommand(job.Command, home);
            this.expanded = false;
            this.Render();
        }
    }

    private void Render()
    {
        if (this.command is not { } command)
        {
            return;
        }
        this.lines.Children.Clear();
        foreach (var line in command.Lines.Take(this.expanded ? command.Lines.Count : command.InitialLineCount))
        {
            var block = new TextBlock { FontFamily = MainWindow.Mono };
            if (this.lines.Children.Count > 0)
            {
                block.Margin = new Thickness(12, 0, 0, 0);
            }
            block.Inlines.Add(new Run(line.Flag) { Foreground = MainWindow.Secondary });
            block.Inlines.Add(new Run(line.Value));
            this.lines.Children.Add(block);
        }
        this.toggle.Content = this.expanded ? "Show fewer lines" : $"Show all {command.Lines.Count} lines";
        this.toggle.Visibility = command.InitialLineCount == command.Lines.Count ? Visibility.Collapsed : Visibility.Visible;
    }
}

internal sealed class SidebarHeading : StackPanel
{
    private readonly TextBlock title = new() { Text = "Selected job", FontWeight = FontWeights.SemiBold, FontSize = 14, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button copy = new()
    {
        Content = "\uE8C8",
        FontFamily = MainWindow.Glyphs,
        Foreground = MainWindow.Secondary,
        Background = Brushes.Transparent,
        BorderThickness = new Thickness(0),
        Padding = new Thickness(3, 1, 3, 1),
        Margin = new Thickness(6, 0, 0, 0),
        VerticalAlignment = VerticalAlignment.Center,
        ToolTip = "Copy job ID",
        Visibility = Visibility.Collapsed,
    };
    private readonly DispatcherTimer revert = new() { Interval = TimeSpan.FromSeconds(1.5) };
    private string? jobId;

    public SidebarHeading()
    {
        this.revert.Tick += (_, _) => this.ShowCopied(false);
        this.Orientation = Orientation.Horizontal;
        this.Margin = new Thickness(0, 0, 0, 6);
        AutomationProperties.SetName(this.copy, "Copy job ID");
        this.copy.Click += (_, _) =>
        {
            if (this.jobId is { } id && SidebarActions.Copy(id))
            {
                this.ShowCopied(true);
            }
        };
        this.Children.Add(this.title);
        this.Children.Add(this.copy);
    }

    public void Show(FrameworkElement sidebar, string? id)
    {
        if (id == this.jobId)
        {
            return;
        }
        this.jobId = id;
        this.ShowCopied(false);
        this.title.ToolTip = id;
        this.copy.Visibility = id is null ? Visibility.Collapsed : Visibility.Visible;
        sidebar.ContextMenu = id is null ? null : new ContextMenu { Items = { SidebarActions.CopyJobId(id) } };
    }

    private void ShowCopied(bool copied)
    {
        this.revert.Stop();
        this.copy.Content = copied ? "\uE73E" : "\uE8C8";
        this.copy.Foreground = copied ? MainWindow.Green : MainWindow.Secondary;
        this.copy.ToolTip = copied ? "Copied" : "Copy job ID";
        AutomationProperties.SetName(this.copy, copied ? "Copied job ID" : "Copy job ID");
        if (copied)
        {
            this.revert.Start();
        }
    }
}

internal static class SidebarActions
{
    public static MenuItem CopyJobId(string id)
    {
        var item = new MenuItem { Header = "Copy job ID" };
        item.Click += (_, _) => Copy(id);
        return item;
    }

    public static bool Copy(string text)
    {
        try
        {
            Clipboard.SetDataObject(text, true);
            return true;
        }
        catch (ExternalException error)
        {
            MessageBox.Show(error.Message, "Could not copy to the clipboard");
            return false;
        }
    }

    public static bool IsLocalDirectoryPath(string? path) =>
        path is { Length: >= 3 } && char.IsAsciiLetter(path[0]) && path[1] == ':'
            && path[2] is '\\' or '/' && !path.Contains('\0');

    public static void OpenTerminal(string directory)
    {
        if (!IsLocalDirectoryPath(directory) || !Directory.Exists(directory))
        {
            MessageBox.Show("The checkout directory no longer exists.", "Could not open Windows Terminal");
            return;
        }
        var alias = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WindowsApps", "wt.exe");
        var start = new ProcessStartInfo(alias)
        {
            UseShellExecute = false,
            WorkingDirectory = directory,
            ArgumentList = { "new-tab", "--startingDirectory", "." },
        };
        try
        {
            using var terminal = Process.Start(start);
        }
        catch (Win32Exception error)
        {
            MessageBox.Show(error.Message, "Could not open Windows Terminal");
        }
    }
}

internal sealed class SidebarMetadataView(bool live, string? fixtureIssueTitle) : StackPanel
{
    private readonly Dictionary<WorklogReference, Task<Issue?>> issues = new();
    private readonly Dictionary<string, Task<Checkout?>> checkouts = new(StringComparer.OrdinalIgnoreCase);
    private (string Id, WorklogReference? Worklog, string? Branch, string? Cwd, string? Platform, string Details, string Context)? shown;

    public void Update(Job job, JobRow row, string? brokerVersion)
    {
        var os = Environment.OSVersion.Version;
        var architecture = RuntimeInformation.OSArchitecture == Architecture.Arm64 ? ClientArchitecture.Arm64 : ClientArchitecture.Amd64;
        var platform = JobSidebar.Platform(job, brokerVersion, live ? ClientOS.Windows : ClientOS.Macos,
            live ? architecture : ClientArchitecture.Arm64, live ? os.ToString(3) : "26.1");
        var branch = JobSidebar.Branch(job);
        var details = string.Join("\n", JobSidebar.ExtraDetails(job, row.Worklog));
        var context = JobSidebar.Context(job);
        var next = (job.JobId, row.Worklog, branch, row.Cwd, platform, details, string.Join("\n", context));
        if (next == this.shown)
        {
            return;
        }
        this.shown = next;
        this.Children.Clear();
        if (row.Worklog is { } worklog)
        {
            var links = new StackPanel();
            this.Children.Add(links);
            SetIssue(links, worklog, fixtureIssueTitle is null ? null : new Issue(fixtureIssueTitle, worklog.Url),
                live && worklog.Repository is not null ? "Loading title…" : "Title unavailable");
            if (live && worklog.Repository is { } repository)
            {
                if (!this.issues.TryGetValue(worklog, out var issue))
                {
                    issue = LookupIssue(repository, worklog.Number);
                    this.issues.Add(worklog, issue);
                }
                _ = ShowIssue(links, worklog, issue);
            }
        }
        if (row.Cwd is { } cwd && (!live || SidebarActions.IsLocalDirectoryPath(cwd)))
        {
            var checkoutLink = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis };
            this.Children.Add(checkoutLink);
            SetCheckout(checkoutLink, branch, cwd);
            if (live)
            {
                if (!this.checkouts.TryGetValue(cwd, out var checkout))
                {
                    checkout = LookupCheckout(cwd);
                    this.checkouts.Add(cwd, checkout);
                }
                _ = ShowCheckout(checkoutLink, branch, checkout);
            }
        }
        else if (branch is not null)
        {
            this.Children.Add(new TextBlock { Text = branch, ToolTip = "Checkout directory unavailable", TextTrimming = TextTrimming.CharacterEllipsis });
        }
        foreach (var detail in new[] { platform, details }.Where(text => !string.IsNullOrEmpty(text)))
        {
            this.Children.Add(new TextBlock { Text = detail, Foreground = MainWindow.Secondary, TextWrapping = TextWrapping.Wrap });
        }
        if (OutputViews.Context(context) is { } contextView)
        {
            this.Children.Add(contextView);
        }
    }

    private static async Task ShowIssue(StackPanel links, WorklogReference worklog, Task<Issue?> lookup) =>
        SetIssue(links, worklog, await lookup, "Title unavailable");

    private static void SetIssue(StackPanel links, WorklogReference worklog, Issue? issue, string fallback)
    {
        links.Children.Clear();
        var url = issue?.Url ?? worklog.Url;
        var tooltip = issue?.Title ?? url?.AbsoluteUri;
        links.Children.Add(IssueLine(JobSidebar.WorklogLabel(worklog), url, tooltip));
        links.Children.Add(IssueLine(JobSidebar.IssueTitle(issue?.Title) ?? fallback, issue is null ? null : url, tooltip));
    }

    private static TextBlock IssueLine(string text, Uri? url, string? tooltip)
    {
        var line = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis, ToolTip = tooltip };
        if (url is { Scheme: "https" })
        {
            line.Inlines.Add(MainWindow.Link(text, url, tooltip));
        }
        else
        {
            line.Text = text;
        }
        return line;
    }

    private static async Task ShowCheckout(TextBlock link, string? branch, Task<Checkout?> lookup)
    {
        if (await lookup is { } checkout)
        {
            SetCheckout(link, branch ?? checkout.Branch, checkout.Directory);
        }
    }

    private static void SetCheckout(TextBlock target, string? branch, string directory)
    {
        target.Inlines.Clear();
        var link = new Hyperlink(new Run(branch ?? "Open working directory")) { ToolTip = directory };
        link.Click += (_, _) => SidebarActions.OpenTerminal(directory);
        target.Inlines.Add(link);
    }

    private static async Task<Issue?> LookupIssue(string repository, int number)
    {
        var output = await Run("gh.exe", ["issue", "view", number.ToString(CultureInfo.InvariantCulture), "--json", "title,url", $"--repo={repository}"]);
        if (output is null)
        {
            return null;
        }
        try
        {
            using var json = JsonDocument.Parse(output);
            var root = json.RootElement;
            return root.ValueKind == JsonValueKind.Object
                && root.TryGetProperty("title", out var title) && title.ValueKind == JsonValueKind.String
                ? new Issue(title.GetString()!, root.TryGetProperty("url", out var value) && value.ValueKind == JsonValueKind.String
                    && Uri.TryCreate(value.GetString(), UriKind.Absolute, out var url)
                    && url.Scheme == "https" ? url : null)
                : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static async Task<Checkout?> LookupCheckout(string cwd)
    {
        var output = await Run("git.exe", ["-C", cwd, "rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD"]);
        var lines = output?.TrimEnd('\r', '\n').Split('\n');
        if (lines is not [var path, var branch] || !SidebarActions.IsLocalDirectoryPath(path))
        {
            return null;
        }
        return new Checkout(path.TrimEnd('\r'), branch.TrimEnd('\r') is "HEAD" ? "Detached HEAD" : branch.TrimEnd('\r'));
    }

    private static async Task<string?> Run(string executable, string[] arguments)
    {
        var start = new ProcessStartInfo(executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            StandardOutputEncoding = Encoding.UTF8,
        };
        start.Environment.Remove("GH_REPO");
        start.Environment["GH_PROMPT_DISABLED"] = "1";
        foreach (var argument in arguments)
        {
            start.ArgumentList.Add(argument);
        }
        try
        {
            using var process = Process.Start(start);
            if (process is null)
            {
                return null;
            }
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            try
            {
                var output = await process.StandardOutput.ReadToEndAsync(deadline.Token);
                await process.WaitForExitAsync(deadline.Token);
                return process.ExitCode == 0 ? output : null;
            }
            catch (OperationCanceledException) when (deadline.IsCancellationRequested)
            {
                if (!process.HasExited)
                {
                    process.Kill(entireProcessTree: true);
                }
                return null;
            }
        }
        catch (Win32Exception)
        {
            return null;
        }
    }

    private sealed record Issue(string Title, Uri? Url);
    private sealed record Checkout(string Directory, string Branch);
}
