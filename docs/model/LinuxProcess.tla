---------------------------- MODULE LinuxProcess ----------------------------
\* Linux (Ubuntu 26.04 LTS x64) process identity, containment and termination
\* for one claimed job (design section 3, #102). The model informed the
\* implemented runtime, but abstracts it and is not an implementation proof.
\*
\* The runner creates a job cgroup v2 leaf in a delegated subtree when one is
\* available and starts the root directly inside it with clone3
\* CLONE_INTO_CGROUP; the runner itself stays outside it. Without delegation
\* the job runs uncontained under the macOS-equivalent best-effort policy.
\* Signals go through a pidfd opened before the identity is read. A PID plus a
\* 10 ms start key is exact only for a certified identity: one recorded after a
\* start-key tick boundary passed while the process still held its PID, so any
\* later holder of that PID has a later key. Linux has no
\* kill-on-close: the cgroup and its members survive both runner and broker
\* death, and the broker reacquires the cgroup by its recorded path, checked
\* against the recorded cgroup id. Release with recorded containment requires
\* the cgroup to be empty or verifiably removed. The launch fence and outcome
\* checks are assumed satisfied and are abstracted away, as in
\* WindowsProcess.tla.
\*
\* Each mutation constant restores one rejected alternative, or the known
\* MemberEscape limitation, so that its counterexample can be reproduced; see
\* the .cfg files and README.
EXTENDS Naturals

CONSTANTS
  KillMode,       \* "bound": pidfd_open, compare start, pidfd_send_signal
                  \* "reopen": compare start via /proc, then kill(2) the PID
                  \* "nocheck": signal the opened PID without comparing start
  AtomicPlace,    \* TRUE: clone3 places the root before any instruction runs
  RunnerInCgroup, \* TRUE: the runner is a member of the job cgroup
  VerifyCgroupId, \* TRUE: the broker checks the reopened path's cgroup id
  ConsultCgroup,  \* TRUE: release must use recorded containment
  FalseExit,      \* TRUE: EPERM, hidden /proc or an unstable key reads as exit
  MemberEscape,   \* TRUE: a member may write itself into another cgroup
  CertifyIdentity,\* TRUE: record an identity only once certified (see above)
  MaxBrokerCrashes

VARIABLES
  runner,    \* the exact runner incarnation: "up" or "dead"
  delegated, \* the runner started inside a writable delegated cgroup subtree
  cg,        \* our job cgroup: "none", "made" or "removed" (rmdir)
  broker,    \* "up" or "down"
  bCg,       \* the broker's cgroup fd: "none", "auth" (ours) or "foreign"
  squat,     \* an unrelated cgroup created at the freed path, with a process
  root, child,
  rootIn, childIn,
  pid,       \* the incarnation now owning the root's PID: "root" or "foreign"
  foreign,   \* an unrelated process that reused the root's PID
  aged,      \* a start-key tick boundary passed while the root held its PID
  fKey,      \* the reusing process's start key: "none", "same" or "other"
  tracked,   \* identities committed to storage
  recCg,     \* the job's cgroup path and id are committed to storage
  cancel,    \* explicit cancellation committed
  verified,  \* "reopen" only: the broker verified the root's identity
  runnerHit, \* the broker killed a live runner
  released,  \* "no", "cgroup" (empty or removed) or "fallback" (identities)
  crashes

ctlVars == <<runner, delegated, cg, broker, bCg, squat>>
idVars == <<pid, foreign, aged, fKey>>
procVars == <<root, child, rootIn, childIn, idVars>>
bookVars == <<tracked, recCg, cancel, verified, runnerHit, released, crashes>>
vars == <<ctlVars, procVars, bookVars>>

PState == {"none", "live", "dying", "exited"}

TypeOK ==
  /\ runner \in {"up", "dead"} /\ delegated \in BOOLEAN
  /\ cg \in {"none", "made", "removed"}
  /\ broker \in {"up", "down"} /\ bCg \in {"none", "auth", "foreign"}
  /\ squat \in {"none", "live", "killed"}
  /\ root \in PState /\ child \in PState
  /\ rootIn \in BOOLEAN /\ childIn \in BOOLEAN
  /\ pid \in {"root", "foreign"} /\ foreign \in {"none", "live", "killed"}
  /\ aged \in BOOLEAN /\ fKey \in {"none", "same", "other"}
  /\ tracked \subseteq {"root", "child"} /\ recCg \in BOOLEAN
  /\ cancel \in BOOLEAN /\ verified \in BOOLEAN /\ runnerHit \in BOOLEAN
  /\ released \in {"no", "cgroup", "fallback"}
  /\ crashes \in 0..MaxBrokerCrashes

Init ==
  /\ runner = "up" /\ delegated \in BOOLEAN /\ cg = "none"
  /\ broker = "up" /\ bCg = "none" /\ squat = "none"
  /\ root = "none" /\ child = "none" /\ rootIn = FALSE /\ childIn = FALSE
  /\ pid = "root" /\ foreign = "none" /\ aged = FALSE /\ fKey = "none"
  /\ tracked = {} /\ recCg = FALSE /\ cancel = FALSE /\ verified = FALSE
  /\ runnerHit = FALSE /\ released = "no" /\ crashes = 0

\* "dying": SIGKILL or cgroup.kill was delivered; the task still exists until
\* the kernel finishes its exit. Neither call is exit proof. A task with a
\* pending fatal signal cannot fork, and cgroup.kill also covers concurrent
\* forks, so a dying member creates no new member.
Running(s) == s \in {"live", "dying"}
Kill(s) == IF s = "live" THEN "dying" ELSE s

\* cgroup.events "populated": any live member, including dying ones.
Populated ==
  \/ rootIn /\ Running(root)
  \/ childIn /\ Running(child)
  \/ RunnerInCgroup /\ cg = "made" /\ runner = "up"

-----------------------------------------------------------------------------
\* Runner launch.

\* mkdir of a job leaf under the runner's delegated subtree. Without
\* delegation (SSH or login session scopes, system services, foreign PID or
\* cgroup namespaces) mkdir fails and the job runs uncontained.
MakeCgroup ==
  /\ runner = "up" /\ delegated /\ cg = "none" /\ root = "none"
  /\ cg' = "made"
  /\ UNCHANGED <<runner, delegated, broker, bCg, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

\* clone3 with CLONE_INTO_CGROUP (Go SysProcAttr.UseCgroupFD). The mutation
\* starts the root outside and writes its PID to cgroup.procs afterwards.
Spawn ==
  /\ runner = "up" /\ root = "none"
  /\ cg = "made" \/ ~delegated
  /\ root' = "live" /\ rootIn' = (cg = "made" /\ AtomicPlace)
  /\ UNCHANGED <<child, childIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

LatePlace ==
  /\ ~AtomicPlace /\ runner = "up" /\ cg = "made" /\ root = "live" /\ ~rootIn
  /\ rootIn' = TRUE
  /\ UNCHANGED <<root, child, childIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* Children inherit the cgroup, including through double fork and setsid.
Fork ==
  /\ root = "live" /\ child = "none"
  /\ child' = "live" /\ childIn' = rootIn
  /\ UNCHANGED <<root, rootIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* Known limitation: delegation gives the user write access to every
\* cgroup.procs in the subtree, so a member can deliberately move itself out.
Escape ==
  /\ MemberEscape /\ childIn /\ child = "live"
  /\ childIn' = FALSE
  /\ UNCHANGED <<root, child, rootIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

RootExit ==
  /\ Running(root) /\ root' = "exited"
  /\ UNCHANGED <<child, rootIn, childIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

ChildExit ==
  /\ Running(child) /\ child' = "exited"
  /\ UNCHANGED <<root, rootIn, childIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* Unlike a Windows handle, a pidfd does not pin the PID number: once the
\* exited root is reaped (by the runner, a subreaper or init) the PID can be
\* reused while every pidfd stays open. The runner reaps its root only after
\* reporting it. Linux allocates PIDs cyclically, but a reuse within the
\* root's start tick (pid_max wrap, a small PID namespace) is not excluded and
\* then has the root's 10 ms start key.
PidReuse ==
  /\ root = "exited" /\ pid = "root"
  /\ runner = "dead" \/ "root" \in tracked
  /\ pid' = "foreign" /\ foreign' = "live"
  /\ fKey' \in IF aged THEN {"other"} ELSE {"same", "other"}
  /\ UNCHANGED <<root, child, rootIn, childIn, aged>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* CLOCK_BOOTTIME crosses the root's start tick while its PID is unreused.
TickPasses ==
  /\ root # "none" /\ pid = "root" /\ ~aged
  /\ aged' = TRUE
  /\ UNCHANGED <<root, child, rootIn, childIn, pid, foreign, fKey>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* rmdir succeeds only for an unpopulated cgroup without children. The
\* runner, the broker or systemd's scope cleanup may remove it.
RemoveCgroup ==
  /\ cg = "made" /\ root # "none" /\ ~Populated
  /\ cg' = "removed"
  /\ UNCHANGED <<runner, delegated, broker, bCg, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

\* An unrelated same-user process creates a cgroup at the freed path. The
\* new cgroup has a different id, so only the unverified mutation reaches it.
Squat ==
  /\ ~VerifyCgroupId /\ cg = "removed" /\ squat = "none"
  /\ squat' = "live"
  /\ UNCHANGED <<runner, delegated, cg, broker, bCg>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

-----------------------------------------------------------------------------
\* Broker observation.

\* ReportStarted carries the root identity read from the runner's pidfd and
\* the cgroup path and id; both are committed together. The runner certifies
\* the identity first: after a CLOCK_BOOTTIME read in a later tick than the
\* start key, pidfd_send_signal(fd, 0) still succeeds (the unreaped root, even
\* a zombie, holds its PID). The mutation records an uncertified key.
ReportStarted ==
  /\ runner = "up" /\ broker = "up" /\ root # "none" /\ "root" \notin tracked
  /\ CertifyIdentity => aged
  /\ tracked' = tracked \union {"root"}
  /\ recCg' = (cg # "none")
  /\ UNCHANGED <<cancel, verified, runnerHit, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

\* Discovery by cgroup.procs or parent PID; it may never happen.
Discover ==
  /\ broker = "up" /\ released = "no" /\ "root" \in tracked /\ Running(child)
  /\ "child" \notin tracked
  /\ tracked' = tracked \union {"child"}
  /\ UNCHANGED <<recCg, cancel, verified, runnerHit, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

\* open(O_DIRECTORY) of the recorded path and, unless mutated, a check that
\* its cgroup id equals the recorded id. No runner cooperation is needed.
OpenCgroup ==
  /\ broker = "up" /\ bCg = "none" /\ recCg
  /\ \/ cg = "made" /\ bCg' = "auth"
     \/ cg = "removed" /\ ~VerifyCgroupId /\ squat # "none" /\ bCg' = "foreign"
  /\ UNCHANGED <<runner, delegated, cg, broker, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

-----------------------------------------------------------------------------
\* Process-holder loss. There is no kill-on-close: neither death kills.

\* Normal exit or crash of the runner incarnation; it never restarts.
RunnerDies ==
  /\ runner = "up" /\ runner' = "dead"
  /\ UNCHANGED <<delegated, cg, broker, bCg, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

BrokerCrash ==
  /\ broker = "up" /\ crashes < MaxBrokerCrashes
  /\ broker' = "down" /\ bCg' = "none" /\ verified' = FALSE
  /\ crashes' = crashes + 1
  /\ UNCHANGED <<runner, delegated, cg, squat>>
  /\ UNCHANGED procVars
  /\ UNCHANGED <<tracked, recCg, cancel, runnerHit, released>>

BrokerRestart ==
  /\ broker = "down" /\ broker' = "up"
  /\ UNCHANGED <<runner, delegated, cg, bCg, squat>>
  /\ UNCHANGED procVars /\ UNCHANGED bookVars

-----------------------------------------------------------------------------
\* Termination: explicit cancellation, or takeover after verified runner death.

Cancel ==
  /\ broker = "up" /\ ~cancel /\ released = "no"
  /\ cancel' = TRUE
  /\ UNCHANGED <<tracked, recCg, verified, runnerHit, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

\* The runner signals its root through its own pidfd and writes cgroup.kill
\* on its job cgroup fd.
RunnerTerminate ==
  /\ runner = "up" /\ cancel /\ released = "no"
  /\ root = "live" \/ (cg = "made" /\ childIn /\ child = "live")
  /\ root' = Kill(root)
  /\ child' = IF cg = "made" /\ childIn THEN Kill(child) ELSE child
  /\ UNCHANGED <<rootIn, childIn, idVars>>
  /\ UNCHANGED ctlVars /\ UNCHANGED bookVars

\* cgroup.kill on an acquired cgroup, plus a signal to each tracked identity.
\* "bound": pidfd_open the PID, then compare its /proc start key, then signal
\* through that pidfd, so a reused PID with a different key is skipped. A
\* reuser with the same key passes the comparison; certification excludes it.
BrokerTerminate ==
  /\ broker = "up" /\ (cancel \/ runner = "dead") /\ released = "no"
  /\ LET viaCg == bCg = "auth"
         rootById == "root" \in tracked /\ pid = "root" /\ KillMode # "reopen"
         foreignHit == /\ "root" \in tracked
                       /\ pid = "foreign" /\ foreign = "live"
                       /\ \/ KillMode = "nocheck"
                          \/ KillMode = "bound" /\ fKey = "same"
     IN /\ root' = IF (viaCg /\ rootIn) \/ rootById THEN Kill(root) ELSE root
        /\ child' = IF (viaCg /\ childIn) \/ "child" \in tracked
                      THEN Kill(child) ELSE child
        /\ foreign' = IF foreignHit THEN "killed" ELSE foreign
        /\ squat' = IF bCg = "foreign" /\ squat = "live" THEN "killed" ELSE squat
        /\ runnerHit' = (runnerHit \/
                         (viaCg /\ RunnerInCgroup /\ cg = "made" /\ runner = "up"))
  /\ <<root', child', foreign', squat', runnerHit'>>
       # <<root, child, foreign, squat, runnerHit>>
  /\ UNCHANGED <<rootIn, childIn, pid, aged, fKey>>
  /\ UNCHANGED <<runner, delegated, cg, broker, bCg>>
  /\ UNCHANGED <<tracked, recCg, cancel, verified, released, crashes>>

\* Mutation: verify through /proc, then kill(2) the numeric PID later.
BrokerVerify ==
  /\ KillMode = "reopen" /\ broker = "up" /\ (cancel \/ runner = "dead")
  /\ released = "no" /\ "root" \in tracked /\ pid = "root" /\ root = "live"
  /\ ~verified
  /\ verified' = TRUE
  /\ UNCHANGED <<tracked, recCg, cancel, runnerHit, released, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

BrokerKillByPid ==
  /\ verified /\ broker = "up"
  /\ root' = IF pid = "root" THEN Kill(root) ELSE root
  /\ foreign' = IF pid = "foreign" /\ foreign = "live" THEN "killed" ELSE foreign
  /\ verified' = FALSE
  /\ UNCHANGED <<child, rootIn, childIn, pid, aged, fKey>>
  /\ UNCHANGED <<tracked, recCg, cancel, runnerHit, released, crashes>>
  /\ UNCHANGED ctlVars

-----------------------------------------------------------------------------
\* Release. Root exit is proven by pidfd_open ESRCH, a readable pidfd, a
\* zombie or a different start key; EPERM, a hidden /proc entry or any other
\* error is not. With recorded containment the cgroup must also be empty
\* through an acquired fd, or the recorded path must no longer hold it.
Release ==
  /\ broker = "up" /\ released = "no" /\ "root" \in tracked
  /\ \/ root = "exited"
     \/ FalseExit /\ Running(root)
  /\ "child" \in tracked => child = "exited"
  /\ IF recCg /\ ConsultCgroup
       THEN \/ bCg = "auth" /\ ~Populated /\ released' = "cgroup"
            \/ bCg = "foreign" /\ squat # "live" /\ released' = "cgroup"
            \/ /\ bCg = "none" /\ cg = "removed"
               /\ VerifyCgroupId \/ squat = "none"
               /\ released' = "cgroup"
       ELSE released' = "fallback"
  /\ UNCHANGED <<tracked, recCg, cancel, verified, runnerHit, crashes>>
  /\ UNCHANGED ctlVars /\ UNCHANGED procVars

Next ==
  \/ MakeCgroup \/ Spawn \/ LatePlace \/ Fork \/ Escape \/ RootExit
  \/ ChildExit \/ PidReuse \/ TickPasses \/ RemoveCgroup \/ Squat \/ ReportStarted
  \/ Discover \/ OpenCgroup \/ RunnerDies \/ BrokerCrash \/ BrokerRestart
  \/ Cancel \/ RunnerTerminate \/ BrokerTerminate
  \/ BrokerVerify \/ BrokerKillByPid \/ Release

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Safety.

\* No unrelated process (a reused PID or a squatter's cgroup) is ever killed.
NoForeignKill == foreign # "killed" /\ squat # "killed"

\* The broker never signals a live runner (design section 3).
NoRunnerKill == ~runnerHit

\* The existing release rule: the root and every tracked process exited.
NoTrackedLiveUnreserved ==
  released # "no" => root = "exited" /\ ("child" \in tracked => child = "exited")

\* With recorded containment, no descendant is left running, unkilled, after
\* release. Without it the macOS best-effort policy applies unchanged.
NoLiveContainedDescendant ==
  released # "no" /\ recCg => child # "live"

\* Reachability witnesses: each must be violated.
NeverCgroupRelease == released # "cgroup"
NeverFallbackRelease == released # "fallback"
\* The accepted uncontained (best-effort) consequence is reachable.
NeverFallbackSurvivor == ~(released = "fallback" /\ child = "live")
=============================================================================
