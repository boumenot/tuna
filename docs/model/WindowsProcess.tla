--------------------------- MODULE WindowsProcess ---------------------------
\* Approved Windows x64 process identity, containment and termination for one
\* claimed job (design section 3); native API validation remains required.
\* The runner creates a job object, launches its root into it atomically and
\* holds both the job handle and the root's process handle until it exits.
\* The broker obtains its own job handle by duplicating the runner's handle
\* from the verified runner process. The job kills its members when its last
\* handle closes. Release is checked against an acquired job's emptiness, and
\* falls back to recorded identities only when the job can no longer be
\* acquired. The launch fence and outcome checks are assumed satisfied and are
\* abstracted away, as in DescendantScan.tla.
\*
\* Each mutation constant restores one rejected alternative so that its
\* counterexample can be reproduced; see the .cfg files and README.
EXTENDS Naturals

CONSTANTS
  KillMode,          \* "bound": verify and terminate through one opened handle
                     \* "reopen": verify through a handle, close it, reopen the PID to kill
                     \* "nocheck": kill the opened PID without comparing creation time
  AtomicAssign,      \* TRUE: the root is a job member before any instruction runs
  KillOnClose,       \* TRUE: JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
  RunnerHoldsHandle, \* TRUE: the runner keeps its job handle until it exits
  AcquireByName,     \* TRUE: the broker may open the job by a name, which can be squatted
  ConsultJob,        \* TRUE: release must use the job while it can still be acquired
  DeniedIsExited,    \* TRUE: an access-denied process open is taken as exit
  DyingCanFork,      \* TRUE: a member being terminated can still create a live member
  MaxBrokerCrashes

VARIABLES
  runner,    \* the exact runner incarnation: "up" or "dead"
  rHandle,   \* the runner holds its job handle
  broker,    \* "up" or "down"
  bJob,      \* the broker's job handle: "none", "auth" (our job) or "foreign"
  job,       \* our job object has been created
  squat,     \* an unrelated job holding a freed name, with one process
  root, child,
  rootIn, childIn,
  pid,       \* the incarnation now owning the root's PID: "root" or "foreign"
  foreign,   \* an unrelated process that reused the root's PID
  tracked,   \* identities committed to storage
  cancel,    \* explicit cancellation committed
  verified,  \* "reopen" only: the broker verified the root and closed its handle
  badKill,   \* a job member was killed while its runner was live, uncancelled
  released,  \* "no", "job" (empty acquired job) or "fallback" (identities)
  crashes

ctlVars == <<runner, rHandle, broker, bJob, job, squat>>
procVars == <<root, child, rootIn, childIn, pid, foreign>>
bookVars == <<tracked, cancel, verified, badKill, released, crashes>>
vars == <<ctlVars, procVars, bookVars>>

PState == {"none", "live", "dying", "exited"}

TypeOK ==
  /\ runner \in {"up", "dead"} /\ rHandle \in BOOLEAN
  /\ broker \in {"up", "down"} /\ bJob \in {"none", "auth", "foreign"}
  /\ job \in BOOLEAN /\ squat \in {"none", "live", "killed"}
  /\ root \in PState /\ child \in PState
  /\ rootIn \in BOOLEAN /\ childIn \in BOOLEAN
  /\ pid \in {"root", "foreign"} /\ foreign \in {"none", "live", "killed"}
  /\ tracked \subseteq {"root", "child"}
  /\ cancel \in BOOLEAN /\ verified \in BOOLEAN /\ badKill \in BOOLEAN
  /\ released \in {"no", "job", "fallback"}
  /\ crashes \in 0..MaxBrokerCrashes

Init ==
  /\ runner = "up" /\ rHandle = FALSE /\ broker = "up" /\ bJob = "none"
  /\ job = FALSE /\ squat = "none"
  /\ root = "none" /\ child = "none" /\ rootIn = FALSE /\ childIn = FALSE
  /\ pid = "root" /\ foreign = "none"
  /\ tracked = {} /\ cancel = FALSE /\ verified = FALSE /\ badKill = FALSE
  /\ released = "no" /\ crashes = 0

\* "dying": TerminateProcess/TerminateJobObject was applied; the process still
\* runs until the kernel finishes terminating it. Neither call is exit proof.
Running(s) == s \in {"live", "dying"}
Kill(s) == IF s = "live" THEN "dying" ELSE s

\* DuplicateHandle from the opened, identity-checked runner process succeeds
\* only while that runner is alive and still holds its job handle.
Acquirable == job /\ runner = "up" /\ rHandle
\* A job name resolves only while some handle to the job is open.
Named == job /\ (rHandle \/ bJob = "auth")

-----------------------------------------------------------------------------
\* Runner launch.

\* CreateJobObject with no breakaway limits; the runner keeps the handle.
CreateJob ==
  /\ runner = "up" /\ ~job
  /\ job' = TRUE /\ rHandle' = TRUE
  /\ UNCHANGED <<runner, broker, bJob, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

\* CreateProcess with PROC_THREAD_ATTRIBUTE_JOB_LIST (or CREATE_SUSPENDED,
\* AssignProcessToJobObject, ResumeThread). The mutation assigns afterwards.
Spawn ==
  /\ runner = "up" /\ rHandle /\ root = "none"
  /\ root' = "live" /\ rootIn' = AtomicAssign
  /\ UNCHANGED <<child, childIn, pid, foreign>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

LateAssign ==
  /\ ~AtomicAssign /\ runner = "up" /\ rHandle /\ root = "live" /\ ~rootIn
  /\ rootIn' = TRUE
  /\ UNCHANGED <<root, child, childIn, pid, foreign>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* Children inherit job membership; breakaway is not permitted.
Fork ==
  /\ child = "none"
  /\ \/ root = "live"
     \/ DyingCanFork /\ root = "dying"
  /\ child' = "live" /\ childIn' = rootIn
  /\ UNCHANGED <<root, rootIn, pid, foreign>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

RootExit ==
  /\ Running(root) /\ root' = "exited"
  /\ UNCHANGED <<child, rootIn, childIn, pid, foreign>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

ChildExit ==
  /\ Running(child) /\ child' = "exited"
  /\ UNCHANGED <<root, rootIn, childIn, pid, foreign>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* A PID is reusable only after every handle to the exited process closes.
\* The runner holds the root's handle until it exits; the broker's handles
\* are transient within one action, except in the "reopen" mutation.
PidReuse ==
  /\ root = "exited" /\ pid = "root" /\ runner = "dead"
  /\ pid' = "foreign" /\ foreign' = "live"
  /\ UNCHANGED <<root, child, rootIn, childIn>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* With names, an unrelated same-user process can create a job under a freed
\* name. Handle duplication has no name to squat.
Squat ==
  /\ AcquireByName /\ job /\ ~Named /\ squat = "none"
  /\ squat' = "live"
  /\ UNCHANGED <<runner, rHandle, broker, bJob, job>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

-----------------------------------------------------------------------------
\* Broker observation.

\* ReportStarted carries the identity read from the runner's root handle.
ReportStarted ==
  /\ runner = "up" /\ broker = "up" /\ root # "none" /\ "root" \notin tracked
  /\ tracked' = tracked \union {"root"}
  /\ UNCHANGED <<cancel, verified, badKill, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

\* Discovery by job membership or parent PID; it may never happen.
Discover ==
  /\ broker = "up" /\ released = "no" /\ "root" \in tracked /\ Running(child)
  /\ "child" \notin tracked
  /\ tracked' = tracked \union {"child"}
  /\ UNCHANGED <<cancel, verified, badKill, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

OpenJob ==
  /\ broker = "up" /\ bJob = "none" /\ job
  /\ \/ /\ Acquirable /\ bJob' = "auth"
     \/ /\ AcquireByName /\ ~Named /\ squat # "none" /\ bJob' = "foreign"
  /\ UNCHANGED <<runner, rHandle, broker, job, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

-----------------------------------------------------------------------------
\* Handle loss. Closing the last handle with kill-on-close terminates every
\* member; nothing else does.

RunnerDropHandle ==
  /\ ~RunnerHoldsHandle /\ runner = "up" /\ rHandle /\ bJob = "auth"
  /\ rHandle' = FALSE
  /\ UNCHANGED <<runner, broker, bJob, job, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

\* Normal exit or crash of the runner incarnation; it never restarts.
RunnerDies ==
  /\ runner = "up"
  /\ LET last == job /\ rHandle /\ bJob # "auth" /\ KillOnClose IN
       /\ root' = IF last /\ rootIn THEN Kill(root) ELSE root
       /\ child' = IF last /\ childIn THEN Kill(child) ELSE child
  /\ runner' = "dead" /\ rHandle' = FALSE
  /\ UNCHANGED <<rootIn, childIn, pid, foreign, broker, bJob, job, squat>>
  /\ UNCHANGED bookVars

BrokerCrash ==
  /\ broker = "up" /\ crashes < MaxBrokerCrashes
  /\ LET last == job /\ bJob = "auth" /\ ~rHandle /\ KillOnClose
         hit == last /\ ((rootIn /\ root = "live") \/ (childIn /\ child = "live"))
     IN /\ root' = IF last /\ rootIn THEN Kill(root) ELSE root
        /\ child' = IF last /\ childIn THEN Kill(child) ELSE child
        /\ badKill' = (badKill \/ (hit /\ runner = "up" /\ ~cancel))
  /\ broker' = "down" /\ bJob' = "none" /\ verified' = FALSE
  /\ crashes' = crashes + 1
  /\ UNCHANGED <<rootIn, childIn, pid, foreign, runner, rHandle, job, squat>>
  /\ UNCHANGED <<tracked, cancel, released>>

BrokerRestart ==
  /\ broker = "down" /\ broker' = "up"
  /\ UNCHANGED <<runner, rHandle, bJob, job, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

-----------------------------------------------------------------------------
\* Termination: explicit cancellation, or takeover after verified runner death.

Cancel ==
  /\ broker = "up" /\ ~cancel /\ released = "no"
  /\ cancel' = TRUE
  /\ UNCHANGED <<tracked, verified, badKill, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

\* TerminateJobObject on its own handle, and TerminateProcess on the root's
\* pinned handle.
RunnerTerminate ==
  /\ runner = "up" /\ cancel /\ released = "no"
  /\ root = "live" \/ (rHandle /\ childIn /\ child = "live")
  /\ root' = Kill(root)
  /\ child' = IF rHandle /\ childIn THEN Kill(child) ELSE child
  /\ UNCHANGED <<rootIn, childIn, pid, foreign>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* TerminateJobObject on an acquired job, plus TerminateProcess on each
\* tracked identity. "bound": open the PID, compare its creation time on that
\* handle, and terminate through the same handle, so a reused PID is skipped.
BrokerTerminate ==
  /\ broker = "up" /\ (cancel \/ runner = "dead") /\ released = "no"
  /\ LET viaJob == bJob = "auth"
         rootById == "root" \in tracked /\ pid = "root" /\ KillMode # "reopen"
         foreignHit == /\ KillMode = "nocheck" /\ "root" \in tracked
                       /\ pid = "foreign" /\ foreign = "live"
     IN /\ root' = IF (viaJob /\ rootIn) \/ rootById THEN Kill(root) ELSE root
        /\ child' = IF (viaJob /\ childIn) \/ "child" \in tracked
                      THEN Kill(child) ELSE child
        /\ foreign' = IF foreignHit THEN "killed" ELSE foreign
        /\ squat' = IF bJob = "foreign" /\ squat = "live" THEN "killed" ELSE squat
  /\ <<root', child', foreign', squat'>> # <<root, child, foreign, squat>>
  /\ UNCHANGED <<rootIn, childIn, pid, runner, rHandle, broker, bJob, job>>
  /\ UNCHANGED bookVars

\* Mutation: verification and termination use different handles.
BrokerVerify ==
  /\ KillMode = "reopen" /\ broker = "up" /\ (cancel \/ runner = "dead")
  /\ released = "no" /\ "root" \in tracked /\ pid = "root" /\ root = "live"
  /\ ~verified
  /\ verified' = TRUE
  /\ UNCHANGED <<tracked, cancel, badKill, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

BrokerKillByPid ==
  /\ verified /\ broker = "up"
  /\ root' = IF pid = "root" THEN Kill(root) ELSE root
  /\ foreign' = IF pid = "foreign" /\ foreign = "live" THEN "killed" ELSE foreign
  /\ verified' = FALSE
  /\ UNCHANGED <<child, rootIn, childIn, pid>>
  /\ UNCHANGED <<tracked, cancel, badKill, released, crashes>>
  /\ UNCHANGED ctlVars

-----------------------------------------------------------------------------
\* Release. Root exit is verified by opening the PID: absent, a different
\* creation time or a signalled handle is exit; any open failure is not.
Release ==
  /\ broker = "up" /\ released = "no" /\ "root" \in tracked
  /\ \/ root = "exited"
     \/ DeniedIsExited /\ Running(root)
  /\ "child" \in tracked => child = "exited"
  /\ \/ /\ bJob = "auth"
        /\ ~(rootIn /\ Running(root))
        /\ ~(childIn /\ Running(child))
        /\ released' = "job"
     \/ /\ bJob # "auth"
        /\ ~ConsultJob \/ ~Acquirable
        /\ released' = "fallback"
  /\ UNCHANGED <<tracked, cancel, verified, badKill, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

Next ==
  \/ CreateJob \/ Spawn \/ LateAssign \/ Fork \/ RootExit \/ ChildExit
  \/ PidReuse \/ Squat \/ ReportStarted \/ Discover \/ OpenJob
  \/ RunnerDropHandle \/ RunnerDies \/ BrokerCrash \/ BrokerRestart
  \/ Cancel \/ RunnerTerminate \/ BrokerTerminate
  \/ BrokerVerify \/ BrokerKillByPid \/ Release

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Safety.

\* No unrelated process (a reused PID or a squatter's job) is ever killed.
NoForeignKill == foreign # "killed" /\ squat # "killed"

\* A broker crash alone never kills job processes: they are killed only on
\* cancellation or after their runner incarnation died.
NoKillWhileRunnerLive == ~badKill

\* The existing release rule: the root and every tracked process exited.
NoTrackedLiveUnreserved ==
  released # "no" => root = "exited" /\ ("child" \in tracked => child = "exited")

\* Stronger than the macOS best-effort rule: a descendant is never left
\* running, unkilled, after release. "dying" is killed but not yet gone.
NoLiveDescendantUnreserved == released # "no" => child # "live"

\* Reachability witnesses: each must be violated.
NeverJobRelease == released # "job"
NeverFallbackRelease == released # "fallback"
=============================================================================
