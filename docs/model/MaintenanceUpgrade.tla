------------------------- MODULE MaintenanceUpgrade -------------------------
(* Pause-and-swap broker upgrades (#89): a durable maintenance mode is a   *)
(* full admission barrier, the installer swaps executables only after it   *)
(* observed quiescent maintenance, queued runners that saw the broker      *)
(* announce maintenance or shutdown wait across the swap, and a failed     *)
(* activation never restarts an executable older than the stored schema.   *)
(* A drain deadline (#237) lets the broker restore the previous mode by     *)
(* itself, but never once maintenance is quiescent.                        *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Jobs, ForceInMaintenance, RollbackGuard, SchemaChange, ExpiryGuard
VARIABLES mode, prev, broker, installed, schema, job, conn, announced, inst,
          armed, expiry
vars == <<mode, prev, broker, installed, schema, job, conn, announced, inst,
          armed, expiry>>

Up == broker # "down"
Quiescent == mode = "maintenance" /\ \A j \in Jobs : job[j] # "running"

Init ==
    /\ mode = "enabled" /\ prev = "enabled"
    /\ broker = "old" /\ installed = "old" /\ schema = "old"
    /\ job = [j \in Jobs |-> "queued"]
    /\ conn = [j \in Jobs |-> "connected"]
    /\ announced = [j \in Jobs |-> FALSE]
    /\ inst = "idle"
    /\ armed = FALSE /\ expiry = "none"

\* Normal and no-wait admission need an enabled queue. expiry records,
\* for the witness, an admission after a drain deadline restored the mode.
Admit(j) ==
    /\ Up /\ mode = "enabled" /\ job[j] = "queued" /\ conn[j] = "connected"
    /\ job' = [job EXCEPT ![j] = "running"]
    /\ expiry' = IF expiry = "restored" THEN "readmitted" ELSE expiry
    /\ UNCHANGED <<mode, prev, broker, installed, schema, conn, announced, inst, armed>>

\* Forced admission bypasses a pause but never maintenance.
Force(j) ==
    /\ Up /\ (mode # "maintenance" \/ ForceInMaintenance)
    /\ job[j] = "queued" /\ conn[j] = "connected"
    /\ job' = [job EXCEPT ![j] = "running"]
    /\ UNCHANGED <<mode, prev, broker, installed, schema, conn, announced, inst, armed, expiry>>

Finish(j) ==
    /\ job[j] = "running"
    /\ job' = [job EXCEPT ![j] = "done"]
    /\ UNCHANGED <<mode, prev, broker, installed, schema, conn, announced, inst, armed, expiry>>

\* Ordinary pause and resume cannot leave maintenance.
Pause ==
    /\ Up /\ mode = "enabled" /\ mode' = "paused"
    /\ UNCHANGED <<prev, broker, installed, schema, job, conn, announced, inst, armed, expiry>>
Resume ==
    /\ Up /\ mode = "paused" /\ mode' = "enabled"
    /\ UNCHANGED <<prev, broker, installed, schema, job, conn, announced, inst, armed, expiry>>

\* Only the call that enters maintenance may arm a drain deadline; a retry
\* in maintenance is a no-op (not enabled here), keeping the deadline.
BeginMaintenance ==
    /\ Up /\ mode # "maintenance"
    /\ prev' = mode /\ mode' = "maintenance"
    /\ \E a \in BOOLEAN : armed' = a
    /\ UNCHANGED <<broker, installed, schema, job, conn, announced, inst, expiry>>

\* Assumption: the operator ends maintenance only when no install is between
\* its quiescence check and activation (the installer also re-checks).
EndMaintenance ==
    /\ Up /\ mode = "maintenance" /\ inst \notin {"checked", "stopped", "swapped"}
    /\ mode' = prev /\ armed' = FALSE
    /\ UNCHANGED <<prev, broker, installed, schema, job, conn, announced, inst, expiry>>

\* The broker's periodic expiry transaction (storage ExpireMaintenanceDrain).
\* The deadline's wall-clock time is abstracted: it may pass at any step.
\* Unlike an operator, the broker does not know an install is in progress;
\* ExpiryGuard is its check, in the same transaction, that reservations are
\* still unreleased.
DrainExpire ==
    /\ Up /\ mode = "maintenance" /\ armed
    /\ (~Quiescent \/ ~ExpiryGuard)
    /\ mode' = prev /\ armed' = FALSE /\ expiry' = "restored"
    /\ UNCHANGED <<prev, broker, installed, schema, job, conn, announced, inst>>

\* The same transaction disarms a quiescent drain; maintenance stays.
Disarm ==
    /\ Up /\ armed /\ Quiescent /\ ExpiryGuard
    /\ armed' = FALSE
    /\ UNCHANGED <<mode, prev, broker, installed, schema, job, conn, announced, inst, expiry>>

\* A connected runner receives the MAINTENANCE notice.
Announce(j) ==
    /\ Up /\ mode = "maintenance" /\ conn[j] = "connected" /\ job[j] = "queued"
    /\ announced' = [announced EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<mode, prev, broker, installed, schema, job, conn, inst, armed, expiry>>

\* The installer reads quiescence from broker status.
Check ==
    /\ inst = "idle" /\ Up /\ Quiescent
    /\ inst' = "checked"
    /\ UNCHANGED <<mode, prev, broker, installed, schema, job, conn, announced, armed, expiry>>

\* Graceful stop: the SHUTDOWN notice reaches some connected runners. Each
\* dropped runner keeps the long window only if it saw a notice.
Stop ==
    /\ inst = "checked"
    /\ \E delivered \in SUBSET Jobs :
        LET seen == [j \in Jobs |->
                announced[j] \/ (j \in delivered /\ conn[j] = "connected")]
        IN /\ announced' = seen
           /\ conn' = [j \in Jobs |->
                IF conn[j] = "connected"
                THEN IF seen[j] THEN "waiting" ELSE "short"
                ELSE conn[j]]
    /\ broker' = "down" /\ inst' = "stopped"
    /\ UNCHANGED <<mode, prev, installed, schema, job, armed, expiry>>

\* Only an unannounced queued runner can outlive its short window; the long
\* window is assumed to cover the swap.
Expire(j) ==
    /\ conn[j] = "short" /\ job[j] = "queued"
    /\ conn' = [conn EXCEPT ![j] = "lost"]
    /\ UNCHANGED <<mode, prev, broker, installed, schema, job, announced, inst, armed, expiry>>

\* Each reconnect re-checks compatibility; the new broker accepts the
\* previous protocol.
Reconnect(j) ==
    /\ Up /\ conn[j] \in {"waiting", "short"}
    /\ conn' = [conn EXCEPT ![j] = "connected"]
    /\ UNCHANGED <<mode, prev, broker, installed, schema, job, announced, inst, armed, expiry>>

Swap ==
    /\ inst = "stopped"
    /\ installed' = "new" /\ inst' = "swapped"
    /\ UNCHANGED <<mode, prev, broker, schema, job, conn, announced, armed, expiry>>

\* The new broker migrates storage on start; maintenance is durable.
Activate ==
    /\ inst = "swapped"
    /\ broker' = "new" /\ inst' = "done"
    /\ schema' = IF SchemaChange THEN "new" ELSE schema
    /\ UNCHANGED <<mode, prev, installed, job, conn, announced, armed, expiry>>

\* Activation can fail before or after the migration commits.
ActivateFails ==
    /\ inst = "swapped"
    /\ \E migrated \in BOOLEAN :
        schema' = IF SchemaChange /\ migrated THEN "new" ELSE schema
    /\ inst' = "failed"
    /\ UNCHANGED <<mode, prev, broker, installed, job, conn, announced, armed, expiry>>

\* The guard compares the executables' schema versions, not whether the
\* migration ran: with a schema change the new executable stays, stopped.
Rollback ==
    /\ inst = "failed"
    /\ inst' = "rolledback"
    /\ IF RollbackGuard /\ SchemaChange
       THEN UNCHANGED <<broker, installed>>
       ELSE broker' = "old" /\ installed' = "old"
    /\ UNCHANGED <<mode, prev, schema, job, conn, announced, armed, expiry>>

Next ==
    \/ Pause \/ Resume \/ BeginMaintenance \/ EndMaintenance
    \/ DrainExpire \/ Disarm
    \/ Check \/ Stop \/ Swap \/ Activate \/ ActivateFails \/ Rollback
    \/ \E j \in Jobs : Admit(j) \/ Force(j) \/ Finish(j) \/ Announce(j)
        \/ Expire(j) \/ Reconnect(j)
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ mode \in {"enabled", "paused", "maintenance"}
    /\ prev \in {"enabled", "paused"}
    /\ broker \in {"old", "new", "down"}
    /\ installed \in {"old", "new"} /\ schema \in {"old", "new"}
    /\ job \in [Jobs -> {"queued", "running", "done"}]
    /\ conn \in [Jobs -> {"connected", "waiting", "short", "lost"}]
    /\ announced \in [Jobs -> BOOLEAN]
    /\ inst \in {"idle", "checked", "stopped", "swapped", "done", "failed",
                 "rolledback"}
    /\ armed \in BOOLEAN /\ expiry \in {"none", "restored", "readmitted"}
    /\ armed => mode = "maintenance"
\* No reservation is held while the broker is replaced.
QuiescentSwap ==
    inst \in {"stopped", "swapped"} => \A j \in Jobs : job[j] # "running"
\* An executable never runs against a schema newer than it understands.
NoOldOnNewSchema == broker = "old" => schema = "old"
\* A runner that saw the announcement is never dropped by the short window.
AnnouncedSurvive == \A j \in Jobs : announced[j] => conn[j] # "lost"
\* Reachability witness: a waiting runner reconnects to the new broker.
NeverWaitingRunnerResumes ==
    ~(broker = "new" /\ \E j \in Jobs :
        announced[j] /\ conn[j] = "connected" /\ job[j] = "queued")
\* Reachability witness: a drain deadline restores admission and a queued
\* job is admitted after it.
NeverReadmittedAfterExpiry == expiry # "readmitted"
=============================================================================
