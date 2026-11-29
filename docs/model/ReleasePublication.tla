------------------------- MODULE ReleasePublication -------------------------
(* Staging a GitHub release draft from a tag-triggered workflow. Runs for one
   tag are serialized by the workflow's concurrency group but may crash or be
   cancelled after any API call and be retried; each run may build different
   bytes. The user reviews drafts and publishes one, or deletes drafts, at any
   time. README.md maps the actions to tool/lib/release.dart. *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Runs,                   \* number of workflow runs (attempts) for the tag
    Ids,                    \* release ids GitHub may assign
    Assets,                 \* asset names every complete release carries
    Bytes,                  \* possible build outputs of a run
    VerifyBeforeFinalize,   \* re-read digests before marking the draft final
    ReplaceOnlyStaging,     \* retries delete only drafts still marked staging
    RefusePublished,        \* refuse when the tag already has a published release
    UserPublishesOnlyFinal  \* assumption: the user never publishes a staging draft

Absent == "absent"
Broken == "broken"
Values == Bytes \cup {Absent, Broken}
Active == {"list", "delete", "create", "upload", "verify", "finalize"}
Done == {"idle", "ok", "failed", "crashed"}

VARIABLES rel, snap, snapped, used, run, pc, bytes, mine, target, okGood, replaced
vars == <<rel, snap, snapped, used, run, pc, bytes, mine, target, okGood, replaced>>

Release == [exists : BOOLEAN, draft : BOOLEAN,
            title : {"staging", "final"}, assets : [Assets -> Values]]
NoRelease == [exists |-> FALSE, draft |-> TRUE, title |-> "staging",
              assets |-> [a \in Assets |-> Absent]]

Live == {r \in Ids : rel[r].exists}
Published == {r \in Live : ~rel[r].draft}
Complete(r, b) == \A a \in Assets : rel[r].assets[a] = b

TypeOK ==
    /\ rel \in [Ids -> Release]
    /\ snap \in [Ids -> [Assets -> Values]]
    /\ snapped \subseteq Ids
    /\ used \subseteq Ids
    /\ run \in 0..Runs
    /\ pc \in Active \cup Done
    /\ bytes \in Bytes \cup {"none"}
    /\ mine \in Ids \cup {"none"}
    /\ target \in Ids \cup {"none"}
    /\ okGood \in BOOLEAN
    /\ replaced \in BOOLEAN

Init ==
    /\ rel = [r \in Ids |-> NoRelease]
    /\ snap = [r \in Ids |-> [a \in Assets |-> Absent]]
    /\ snapped = {}
    /\ used = {}
    /\ run = 0
    /\ pc = "idle"
    /\ bytes = "none"
    /\ mine = "none"
    /\ target = "none"
    /\ okGood = FALSE
    /\ replaced = FALSE

\* A new attempt (first run, re-run or new workflow run) builds its bytes.
Start ==
    /\ pc \in Done /\ run < Runs
    /\ run' = run + 1
    /\ \E b \in Bytes : bytes' = b
    /\ pc' = "list"
    /\ mine' = "none"
    /\ target' = "none"
    /\ okGood' = FALSE
    /\ UNCHANGED <<rel, snap, snapped, used, replaced>>

\* One read of every release for the tag, drafts included.
List ==
    /\ pc = "list"
    /\ LET finals == {r \in Live : rel[r].draft /\ rel[r].title = "final"}
           stagings == {r \in Live : rel[r].draft /\ rel[r].title = "staging"}
           replaceable == IF ReplaceOnlyStaging THEN stagings
                          ELSE stagings \cup finals
       IN  IF RefusePublished /\ Published # {} THEN
               /\ pc' = "failed"
               /\ UNCHANGED <<target, okGood>>
           ELSE IF ReplaceOnlyStaging /\ finals # {} THEN
               \* A reviewed draft exists: accept identical bytes, else refuse.
               \E r \in finals :
                   /\ okGood' = Complete(r, bytes)
                   /\ pc' = IF Complete(r, bytes) THEN "ok" ELSE "failed"
                   /\ UNCHANGED target
           ELSE IF replaceable # {} THEN
               \E r \in replaceable :
                   /\ target' = r
                   /\ pc' = "delete"
                   /\ UNCHANGED okGood
           ELSE
               /\ pc' = "create"
               /\ UNCHANGED <<target, okGood>>
    /\ UNCHANGED <<rel, snap, snapped, used, run, bytes, mine, replaced>>

\* DELETE is unconditional on GitHub: it removes a release even if the user
\* published it after the List read.
Delete ==
    /\ pc = "delete"
    /\ rel' = [rel EXCEPT ![target].exists = FALSE]
    /\ replaced' = TRUE
    /\ pc' = "list"
    /\ target' = "none"
    /\ UNCHANGED <<snap, snapped, used, run, bytes, mine, okGood>>

Create ==
    /\ pc = "create"
    /\ \E r \in Ids \ used :
        /\ rel' = [rel EXCEPT ![r] = [exists |-> TRUE, draft |-> TRUE,
                    title |-> "staging", assets |-> [a \in Assets |-> Absent]]]
        /\ used' = used \cup {r}
        /\ mine' = r
    /\ pc' = "upload"
    /\ UNCHANGED <<snap, snapped, run, bytes, target, okGood, replaced>>

\* Uploads one asset; a reported success may still leave a damaged asset.
\* An upload to a release the user deleted fails the run.
Upload ==
    /\ pc = "upload"
    /\ IF ~rel[mine].exists THEN
           /\ pc' = "failed"
           /\ UNCHANGED rel
       ELSE IF \A a \in Assets : rel[mine].assets[a] # Absent THEN
           /\ pc' = IF VerifyBeforeFinalize THEN "verify" ELSE "finalize"
           /\ UNCHANGED rel
       ELSE
           /\ \E a \in Assets, v \in {bytes, Broken} :
                /\ rel[mine].assets[a] = Absent
                /\ rel' = [rel EXCEPT ![mine].assets[a] = v]
           /\ UNCHANGED pc
    /\ UNCHANGED <<snap, snapped, used, run, bytes, mine, target, okGood, replaced>>

\* Re-reads the draft and compares every asset digest with the local bytes.
Verify ==
    /\ pc = "verify"
    /\ pc' = IF rel[mine].exists /\ rel[mine].draft /\ Complete(mine, bytes)
             THEN "finalize" ELSE "failed"
    /\ UNCHANGED <<rel, snap, snapped, used, run, bytes, mine, target, okGood, replaced>>

\* Marks the still-draft release final (reviewable); it never publishes.
Finalize ==
    /\ pc = "finalize"
    /\ IF rel[mine].exists /\ rel[mine].draft THEN
           /\ rel' = [rel EXCEPT ![mine].title = "final"]
           /\ okGood' = Complete(mine, bytes)
           /\ pc' = "ok"
       ELSE
           /\ pc' = "failed"
           /\ UNCHANGED <<rel, okGood>>
    /\ UNCHANGED <<snap, snapped, used, run, bytes, mine, target, replaced>>

\* Cancellation, runner loss or an API error after any call.
Crash ==
    /\ pc \in Active
    /\ pc' = "crashed"
    /\ UNCHANGED <<rel, snap, snapped, used, run, bytes, mine, target, okGood, replaced>>

UserPublish ==
    /\ \E r \in Live :
        /\ rel[r].draft
        /\ (UserPublishesOnlyFinal => rel[r].title = "final")
        /\ rel' = [rel EXCEPT ![r].draft = FALSE]
        /\ snap' = [snap EXCEPT ![r] = rel[r].assets]
        /\ snapped' = snapped \cup {r}
    /\ UNCHANGED <<used, run, pc, bytes, mine, target, okGood, replaced>>

UserDeleteDraft ==
    /\ \E r \in Live :
        /\ rel[r].draft
        /\ rel' = [rel EXCEPT ![r].exists = FALSE]
    /\ UNCHANGED <<snap, snapped, used, run, pc, bytes, mine, target, okGood, replaced>>

Next ==
    \/ Start \/ List \/ Delete \/ Create \/ Upload \/ Verify \/ Finalize
    \/ Crash \/ UserPublish \/ UserDeleteDraft

Spec == Init /\ [][Next]_vars

\* A published release holds every asset, all from one build.
NoPartialPublication ==
    \A r \in Published : \E b \in Bytes : Complete(r, b)

\* A published release is never deleted and its assets never change.
NoOverwrite ==
    \A r \in snapped :
        /\ rel[r].exists /\ ~rel[r].draft /\ rel[r].assets = snap[r]

SinglePublication == Cardinality(Published) <= 1

\* A run reports success only for a complete reviewable draft of its bytes.
SuccessMeansComplete == pc = "ok" => okGood

\* Reachability witnesses: expected to be violated.
NeverPublished == snapped = {}
NeverReplaced == ~replaced
=============================================================================
