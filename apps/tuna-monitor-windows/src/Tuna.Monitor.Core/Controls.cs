namespace Tuna.Monitor;

/// <summary>
/// The job a control targets, captured when the user chose it so the
/// confirmation names the job that will receive the request.
/// </summary>
public sealed record JobReference(string Id, string Command, JobState State)
{
    public static JobReference From(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        return new JobReference(job.JobId, job.Command, job.State);
    }
}

/// <summary>What the monitor asks before sending a control.</summary>
public sealed record Confirmation(string Title, string Message, string ConfirmTitle, string KeepTitle);

public enum ControlKind
{
    Pause,
    Resume,
    MoveToFront,
    MoveToBack,
    ForceStart,
    Cancel,
}

/// <summary>
/// The monitor's queue controls. History deletion is deliberately absent: it
/// remains a REST/gRPC operation, not a monitor control.
/// </summary>
public sealed record ControlAction(ControlKind Kind, JobReference? Job = null)
{
    /// <summary>Recorded by the broker as the cancellation reason.</summary>
    public const string CancelReason = "cancelled from tuna monitor";

    public static readonly ControlAction Pause = new(ControlKind.Pause);
    public static readonly ControlAction Resume = new(ControlKind.Resume);

    public static ControlAction MoveToFront(JobReference job) => new(ControlKind.MoveToFront, job);

    public static ControlAction MoveToBack(JobReference job) => new(ControlKind.MoveToBack, job);

    public static ControlAction ForceStart(JobReference job) => new(ControlKind.ForceStart, job);

    public static ControlAction Cancel(JobReference job) => new(ControlKind.Cancel, job);

    public string Title => this.Kind switch
    {
        ControlKind.Pause => "Pause Queue",
        ControlKind.Resume => "Resume Queue",
        ControlKind.MoveToFront => "Move to Front",
        ControlKind.MoveToBack => "Move to Back",
        ControlKind.ForceStart => "Force Start…",
        _ => "Cancel…",
    };

    /// <summary>A Segoe MDL2 Assets / Segoe Fluent Icons glyph.</summary>
    public string Glyph => this.Kind switch
    {
        ControlKind.Pause => "\uE769",
        ControlKind.Resume => "\uE768",
        ControlKind.MoveToFront => "\uE74A",
        ControlKind.MoveToBack => "\uE74B",
        ControlKind.ForceStart => "\uE945",
        _ => "\uE711",
    };

    /// <summary>The control's name in messages.</summary>
    public string Name => this.Kind switch
    {
        ControlKind.ForceStart => "Force start",
        ControlKind.Cancel => "Cancel",
        _ => this.Title,
    };

    /// <summary>
    /// Every cancellation and force-start is confirmed, whatever the job's
    /// state; pause, resume and reorder are sent without confirmation.
    /// </summary>
    public Confirmation? Confirmation
    {
        get
        {
            switch (this.Kind)
            {
                case ControlKind.ForceStart:
                    return new Confirmation(
                        "Force-start this job?",
                        $"{this.Job!.Command}\n\nIt starts now, out of queue order and even while the queue is paused, "
                            + "bypassing capacity, memory and load checks. Its weight still counts toward "
                            + "occupied capacity, so the machine may be overloaded.",
                        "Force Start",
                        "Don't Start");
                case ControlKind.Cancel:
                    var consequence = this.Job!.State == JobState.Queued
                        ? "It loses its queue position. If it is admitted before the request arrives, it is stopped instead."
                        : "Its processes are stopped immediately without a graceful shutdown. This cannot be undone.";
                    return new Confirmation(
                        $"Cancel this {Presentation.StateName(this.Job.State).ToLowerInvariant()} job?",
                        $"{this.Job.Command}\n\n{consequence}",
                        "Cancel Job",
                        "Keep Job");
                default:
                    return null;
            }
        }
    }

    /// <summary>
    /// Job controls offered for a job in its current state. A move is
    /// omitted when it would leave <paramref name="queue"/>, in broker order,
    /// unchanged: the broker only reorders, so moving the head to the front
    /// or the tail to the back has no effect.
    /// </summary>
    public static IReadOnlyList<ControlAction> JobActions(Job job, IReadOnlyList<Job> queue)
    {
        ArgumentNullException.ThrowIfNull(job);
        ArgumentNullException.ThrowIfNull(queue);
        var reference = JobReference.From(job);
        switch (job.State)
        {
            case JobState.Queued:
                var actions = new List<ControlAction>();
                if (queue.Count == 0 || queue[0].JobId != job.JobId)
                {
                    actions.Add(MoveToFront(reference));
                }
                if (queue.Count == 0 || queue[^1].JobId != job.JobId)
                {
                    actions.Add(MoveToBack(reference));
                }
                actions.Add(ForceStart(reference));
                actions.Add(Cancel(reference));
                return actions;
            case JobState.Reserved or JobState.Running or JobState.Finishing:
                return [Cancel(reference)];
            default:
                return [];
        }
    }
}
