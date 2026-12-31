using System.Text.RegularExpressions;

namespace Tuna.Monitor;

public static partial class JobSidebar
{
    public sealed record Line(string Flag, string Value);

    public sealed record Command(string Original, IReadOnlyList<Line> Lines)
    {
        public int InitialLineCount => this.Lines.Count > 8 ? 6 : this.Lines.Count;
    }

    [GeneratedRegex(@"(?:[A-Za-z0-9_@%+=:,./-]+|'[^']*'|\\')+", RegexOptions.NonBacktracking)]
    private static partial Regex Argument();

    public static Command FormatCommand(string original, string home)
    {
        var tokens = Argument().Matches(original).Select(match => match.Value).ToArray();
        if (tokens.Length == 0 || string.Join(" ", tokens) != original)
        {
            return new Command(original, [new("", Display(original))]);
        }

        var lines = new List<Line>();
        var options = true;
        for (var index = 0; index < tokens.Length; index++)
        {
            var token = tokens[index];
            if (index > 0 && token == "--")
            {
                options = false;
            }
            if (index == 0 || !options || !IsFlag(token))
            {
                lines.Add(new("", PathDisplay(token, home)));
            }
            else if (token.IndexOf('=') is var split && split >= 0)
            {
                var raw = token[(split + 1)..];
                var value = token.StartsWith('\'') ? PathDisplay("'" + raw, home)[1..] : PathDisplay(raw, home);
                lines.Add(new(token[..split], "=" + value));
            }
            else if (index + 1 < tokens.Length && !IsFlag(tokens[index + 1]) && tokens[index + 1] != "--")
            {
                lines.Add(new(token, " " + PathDisplay(tokens[++index], home)));
            }
            else
            {
                lines.Add(new(token, ""));
            }
        }
        return new Command(original, lines);
    }

    private static bool IsFlag(string token)
    {
        var candidate = token.StartsWith('\'') && token.EndsWith('\'') && token.Contains('=') ? token[1..] : token;
        return candidate.StartsWith('-') && candidate.TrimStart('-') is { Length: > 0 } name && char.IsAsciiLetter(name[0]);
    }

    private static string Display(string value) =>
        value.Replace("\r", "\\r", StringComparison.Ordinal).Replace("\n", "\\n", StringComparison.Ordinal);

    private static string PathDisplay(string token, string home)
    {
        var quote = token.StartsWith('\'') && token.EndsWith('\'') ? "'" : "";
        var path = quote.Length == 0 ? token : token[1..^1];
        home = home.TrimEnd('/', '\\');
        var windows = home.Contains('\\');
        if (home.Length == 0 || !path.StartsWith(home, windows ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal))
        {
            return Display(token);
        }
        var rest = path[home.Length..];
        return rest.Length == 0 || rest.StartsWith('/') || (windows && rest.StartsWith('\\'))
            ? Display(quote + "~" + (windows ? rest.Replace('\\', '/') : rest) + quote)
            : Display(token);
    }

    public static string WorklogLabel(WorklogReference worklog) =>
        (worklog.Repository?.Split('/', StringSplitOptions.RemoveEmptyEntries).LastOrDefault() is { } repo ? $"{repo} · " : "")
        + $"Worklog {worklog.Label}";

    public static string? IssueTitle(string? title) =>
        title?.StartsWith("Worklog: ", StringComparison.Ordinal) == true ? title["Worklog: ".Length..] : title;

    public static string? Branch(Job job, string? fallback = null) =>
        job.Attribution is { HasBranch: true, Branch.Length: > 0 } attribution ? attribution.Branch : fallback;

    public static IReadOnlyList<ContextItem> Context(Job job) =>
        [.. JobOutput.Context(job).Where(item => item.Label is "Repository" or "Commit" or "Purpose")];

    public static string? Platform(Job job, string? brokerVersion, ClientOS os, ClientArchitecture architecture, string osVersion)
    {
        if (job.Client is not { } client)
        {
            return null;
        }
        static string Normalize(string value) =>
            value.EndsWith(".0", StringComparison.Ordinal) && value.Count(c => c == '.') == 2 ? value[..^2] : value;

        var differs = (client.Os != ClientOS.Unspecified && client.Os != os)
            || (client.Architecture != ClientArchitecture.Unspecified && client.Architecture != architecture)
            || (client.OsVersion.Length > 0 && osVersion.Length > 0 && Normalize(client.OsVersion) != Normalize(osVersion))
            || (client.Version.Length > 0 && !string.IsNullOrEmpty(brokerVersion) && client.Version != brokerVersion);
        return differs ? Presentation.ClientText(job) : null;
    }

    public static IEnumerable<string> ExtraDetails(Job job, WorklogReference? worklog)
    {
        if (job.Attempt > 1)
        {
            yield return $"Attempt {job.Attempt}";
        }
        if (job.AdmittedByBackfill)
        {
            yield return "Admitted by backfill";
        }
        if (job.Attribution is { HasWorklog: true } attribution && worklog is null)
        {
            yield return $"Worklog: {attribution.Worklog}";
        }
        if (job.State == JobState.Finished && job.BrokerTermination is { } termination)
        {
            var suffix = Presentation.TerminationReasonText(termination.Reason) is { } reason ? $": {reason}" : "";
            yield return $"Broker took over termination{suffix}";
        }
    }
}
