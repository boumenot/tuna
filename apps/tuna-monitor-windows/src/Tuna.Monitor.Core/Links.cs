namespace Tuna.Monitor;

/// <summary>Attribution extra keys recorded by the tuna runner.</summary>
public static class AttributionKey
{
    public const string RepositoryHost = "repository_host";
    public const string WorklogUrl = "worklog_url";
    public const string AiAgent = "ai_agent";
}

/// <summary>
/// A worklog issue named by a job's attribution. The repository is never
/// inferred: it is either explicit (<c>owner/repo#N</c> or the job's
/// repository attribution) or left unknown.
/// </summary>
public sealed record WorklogReference(string? Repository, int Number, Uri? Url = null)
{
    public static WorklogReference? From(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        var attribution = job.Attribution;
        if (attribution is null || !attribution.HasWorklog)
        {
            return null;
        }
        var value = attribution.Worklog.Trim(' ', '\t');
        var host = attribution.Extra.TryGetValue(AttributionKey.RepositoryHost, out var recordedHost) && recordedHost.Length > 0
            ? recordedHost
            : null;
        var jobRepository = attribution.HasRepository ? attribution.Repository : null;
        string Qualified(string path) =>
            host is not null && jobRepository is not null && string.Equals(path, jobRepository, StringComparison.OrdinalIgnoreCase)
                ? $"{host}/{path}"
                : path;

        string? repository;
        int number;
        var hash = value.LastIndexOf('#');
        if (hash >= 0)
        {
            var path = value[..hash];
            if (!TryParseNumber(value[(hash + 1)..], out number))
            {
                return null;
            }
            repository = path.Length == 0 ? (jobRepository is null ? null : Qualified(jobRepository)) : Qualified(path);
        }
        else
        {
            if (!TryParseNumber(value, out number))
            {
                return null;
            }
            repository = jobRepository is null ? null : Qualified(jobRepository);
        }
        Uri? url = null;
        if (attribution.Extra.TryGetValue(AttributionKey.WorklogUrl, out var recorded)
            && Uri.TryCreate(recorded, UriKind.Absolute, out var parsed)
            && parsed.Scheme == Uri.UriSchemeHttps
            && parsed.Host.Length > 0)
        {
            url = parsed;
        }
        if (url is null && repository is not null && repository.Split('/').Length == 3
            && Uri.TryCreate($"https://{repository}/issues/{number}", UriKind.Absolute, out var built))
        {
            url = built;
        }
        return new WorklogReference(repository, number, url);
    }

    /// <summary>The short label, e.g. <c>#18</c>.</summary>
    public string Label => $"#{this.Number}";

    /// <summary>The label naming the repository when known, e.g. <c>owner/repo#18</c>.</summary>
    public string QualifiedLabel => this.Repository is null
        ? this.Label
        : string.Join("/", this.Repository.Split('/').TakeLast(2)) + this.Label;

    private static bool TryParseNumber(string text, out int number) =>
        int.TryParse(text, System.Globalization.NumberStyles.AllowLeadingSign, System.Globalization.CultureInfo.InvariantCulture, out number)
        && number > 0;
}

/// <summary>
/// The Copilot session that submitted a job. <see cref="Url"/> opens it in
/// the GitHub Copilot app and is set only when that app reported the session.
/// </summary>
public sealed record AgentSession(string Id, Uri? Url)
{
    public static AgentSession? From(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        var attribution = job.Attribution;
        if (attribution is null || !attribution.HasAgentSession || attribution.AgentSession.Length == 0)
        {
            return null;
        }
        var id = attribution.AgentSession;
        var valid = id.Length <= 128 && id.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '_' or '-');
        var app = attribution.Extra.TryGetValue(AttributionKey.AiAgent, out var agent) && agent == "github_copilot_app_agent";
        return new AgentSession(id, app && valid ? new Uri($"ghapp://sessions/{id}") : null);
    }
}
