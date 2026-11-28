------------------------ MODULE StorageInitialization ------------------------
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Actors, MaxTicks, RetryBusy
VARIABLES pc, readers, writer, wal, schema, remaining, reason
vars == <<pc, readers, writer, wal, schema, remaining, reason>>
Active == {a \in Actors : pc[a] \notin {"ready", "failed"}}

Init ==
    /\ pc = [a \in Actors |-> "attempt"]
    /\ readers = {}
    /\ writer = 0
    /\ wal = FALSE
    /\ schema = FALSE
    /\ remaining = [a \in Actors |-> MaxTicks]
    /\ reason = [a \in Actors |-> "none"]

ReadWAL(a) ==
    /\ pc[a] = "attempt" /\ remaining[a] > 0
    /\ pc' = [pc EXCEPT ![a] = IF wal THEN "bootstrap" ELSE "read"]
    /\ readers' = IF wal THEN readers ELSE readers \cup {a}
    /\ UNCHANGED <<writer, wal, schema, remaining, reason>>

Reserve(a) ==
    /\ pc[a] = "read" /\ writer = 0
    /\ writer' = a
    /\ pc' = [pc EXCEPT ![a] = "promote"]
    /\ UNCHANGED <<readers, wal, schema, remaining, reason>>

Busy(a) ==
    /\ ((pc[a] = "read" /\ writer \notin {0, a})
        \/ (pc[a] = "promote" /\ readers # {a}))
    /\ pc' = [pc EXCEPT ![a] = IF RetryBusy THEN "retry" ELSE "failed"]
    /\ reason' = [reason EXCEPT ![a] = IF RetryBusy THEN "none" ELSE "busy"]
    /\ readers' = readers \ {a}
    /\ writer' = IF writer = a THEN 0 ELSE writer
    /\ UNCHANGED <<wal, schema, remaining>>

Retry(a) ==
    /\ pc[a] = "retry" /\ remaining[a] > 0
    /\ pc' = [pc EXCEPT ![a] = "attempt"]
    /\ UNCHANGED <<readers, writer, wal, schema, remaining, reason>>

EnableWAL(a) ==
    /\ pc[a] = "promote" /\ readers = {a} /\ writer = a
    /\ wal' = TRUE
    /\ readers' = {}
    /\ writer' = 0
    /\ pc' = [pc EXCEPT ![a] = "bootstrap"]
    /\ UNCHANGED <<schema, remaining, reason>>

BeginBootstrap(a) ==
    /\ pc[a] = "bootstrap" /\ writer = 0
    /\ writer' = a
    /\ pc' = [pc EXCEPT ![a] = "write"]
    /\ UNCHANGED <<readers, wal, schema, remaining, reason>>

CommitBootstrap(a) ==
    /\ pc[a] = "write" /\ writer = a
    /\ schema' = TRUE
    /\ writer' = 0
    /\ pc' = [pc EXCEPT ![a] = "ready"]
    /\ UNCHANGED <<readers, wal, remaining, reason>>

Tick ==
    /\ \E a \in Active : remaining[a] > 0
    /\ remaining' = [a \in Actors |->
        IF a \in Active /\ remaining[a] > 0 THEN remaining[a] - 1 ELSE remaining[a]]
    /\ UNCHANGED <<pc, readers, writer, wal, schema, reason>>

Stop(a, why) ==
    /\ a \in Active
    /\ why \in {"cancel", "error", "timeout"}
    /\ (why = "timeout" => remaining[a] = 0)
    /\ pc' = [pc EXCEPT ![a] = "failed"]
    /\ reason' = [reason EXCEPT ![a] = why]
    /\ readers' = readers \ {a}
    /\ writer' = IF writer = a THEN 0 ELSE writer
    /\ UNCHANGED <<wal, schema, remaining>>

Step(a) == ReadWAL(a) \/ Reserve(a) \/ Busy(a) \/ Retry(a) \/ EnableWAL(a)
    \/ BeginBootstrap(a) \/ CommitBootstrap(a)
    \/ \E why \in {"cancel", "error", "timeout"} : Stop(a, why)
Next == Tick \/ \E a \in Actors : Step(a)
Spec == Init /\ [][Next]_vars /\ WF_vars(Tick)
    /\ \A a \in Actors : WF_vars(Step(a))

TypeOK ==
    /\ pc \in [Actors -> {"attempt", "read", "promote", "retry", "bootstrap",
                         "write", "ready", "failed"}]
    /\ readers \subseteq Actors /\ writer \in Actors \cup {0}
    /\ wal \in BOOLEAN /\ schema \in BOOLEAN
    /\ remaining \in [Actors -> 0..MaxTicks]
    /\ reason \in [Actors -> {"none", "busy", "cancel", "error", "timeout"}]
ReadyDurable == \A a \in Actors : pc[a] = "ready" => wal /\ schema
NoTransientFailure == \A a \in Actors : reason[a] # "busy"
LockOwnership == writer # 0 => pc[writer] \in {"promote", "write"}
Terminates == <>(Active = {})
NeverRetry == \A a \in Actors : pc[a] # "retry"
=============================================================================
