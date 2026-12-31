------------------------------ MODULE AutoWeight ------------------------------
\* Automatic job weights (#205): one match key, accepted and retransmitted
\* submissions, concurrently growing history, a no-wait admission boundary
\* and broker crashes. Each Accept step is one storage write transaction
\* (storage.Tx.Submit with the scheduler's resolution and no-wait decision).
\* An observation carries its own target weight, ceil(cores / cores per slot):
\* ceil is monotone, so the nearest-rank p90 of the targets equals the target
\* of the p90 cores. With at most nine runs in the window the nearest-rank
\* p90 is the maximum. Queue order, capacity changes, process lifetime and
\* event delivery are modeled elsewhere or abstracted.
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS Mutation, MaxObs
ASSUME Mutation \in {"none", "recompute", "nostep", "unusable", "early"}
ASSUME MaxObs \in 1..6

Keys == {"a", "b", "c"}
Mode == [k \in Keys |-> IF k = "b" THEN "nowait" ELSE "queued"]
Cap == 3
Default == 2
MinRuns == 2
Step == 2
Window == 3
None == [weight |-> 0, held |-> 0]
\* Free capacity seen by a no-wait decision: one slot, or all of them.
Free == {1, Cap}

VARIABLES obs, est, jobs, busy, net, replied, free, up,
          first, chg, considered, stray

vars == <<obs, est, jobs, busy, net, replied, free, up,
          first, chg, considered, stray>>

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Min2(a, b) == IF a < b THEN a ELSE b

\* Durable usable history and the newest Window usable observations.
Usable == {i \in 1..Len(obs) : Mutation = "unusable" \/ obs[i].usable}
RECURSIVE Newest(_, _)
Newest(S, n) == IF S = {} \/ n = 0 THEN {}
                ELSE LET m == Max(S) IN {m} \cup Newest(S \ {m}, n - 1)
Win == Newest(Usable, Window)
Since == Cardinality({i \in Usable : i > est.step})

\* The resolution: weight, the estimate afterwards and the observations used.
Resolve ==
  IF Cardinality(Win) < MinRuns
  THEN [w |-> Default, e |-> est, used |-> {}]
  ELSE LET target == Max({obs[i].level : i \in Win})
           newest == Max(Win)
       IN IF target > est.weight
          THEN [w |-> target, e |-> [weight |-> target, step |-> newest], used |-> Win]
          ELSE IF target < est.weight /\ Mutation = "nostep"
          THEN [w |-> target, e |-> [weight |-> target, step |-> newest], used |-> Win]
          ELSE IF target < est.weight /\ Since >= Step
          THEN [w |-> est.weight - 1, e |-> [weight |-> est.weight - 1, step |-> newest], used |-> Win]
          ELSE [w |-> est.weight, e |-> est, used |-> Win]

TypeOK ==
  /\ obs \in Seq([usable : BOOLEAN, level : 1..Cap]) /\ Len(obs) <= MaxObs
  /\ est \in [weight : 1..Cap, step : 0..MaxObs]
  /\ jobs \in [Keys -> [weight : 0..Cap, held : 0..Cap]]
  /\ busy \subseteq Keys /\ net \subseteq Keys
  /\ replied \subseteq (Keys \X (0..Cap))
  /\ free \in 0..Cap /\ up \in BOOLEAN
  /\ first \in [Keys -> 0..Cap]
  /\ chg \in [old : 1..Cap, new : 1..Cap, since : 0..MaxObs]
  /\ considered \subseteq 1..MaxObs
  /\ stray \in BOOLEAN

Init ==
  /\ obs = <<>> /\ est = [weight |-> Default, step |-> 0]
  /\ jobs = [k \in Keys |-> None] /\ busy = {} /\ net = {} /\ replied = {}
  /\ free \in Free /\ up = TRUE
  /\ first = [k \in Keys |-> 0]
  /\ chg = [old |-> Default, new |-> Default, since |-> 0]
  /\ considered = {} /\ stray = FALSE

\* The runner sends, or retransmits after a lost reply, with the same payload.
Send(k) ==
  /\ k \notin net
  /\ net' = net \cup {k}
  /\ UNCHANGED <<obs, est, jobs, busy, replied, free, up, first, chg, considered, stray>>

\* A run with this key finishes and its finish report records an observation
\* (usable or not) under the next durable observation sequence.
Observe(u, l) ==
  /\ up /\ Len(obs) < MaxObs
  /\ obs' = Append(obs, [usable |-> u, level |-> l])
  /\ UNCHANGED <<est, jobs, busy, net, replied, free, up, first, chg, considered, stray>>

\* Other work starts or finishes; only the no-wait decision reads it. An
\* unusable observation's level never matters to a correct estimate, so it
\* is fixed at the most harmful value.
Load(n) ==
  /\ free' = n
  /\ UNCHANGED <<obs, est, jobs, busy, net, replied, up, first, chg, considered, stray>>

Accept(k) ==
  /\ up /\ k \in net
  /\ net' = net \ {k}
  /\ IF jobs[k] # None /\ Mutation # "recompute"
     THEN \* Existing key: the stored decision, never recomputed.
          /\ replied' = replied \cup {<<k, jobs[k].weight>>}
          /\ UNCHANGED <<obs, est, jobs, busy, free, up, first, chg, considered, stray>>
     ELSE IF k \in busy
     THEN UNCHANGED <<obs, est, jobs, busy, replied, free, up, first, chg, considered, stray>>
     ELSE LET r == Resolve
              grant == Min2(r.w, Cap)
              admit == Mode[k] = "queued" \/ grant <= free
          IN /\ considered' = r.used
             /\ IF admit
                THEN /\ jobs' = [jobs EXCEPT ![k] =
                                   [weight |-> r.w,
                                    held |-> IF Mode[k] = "nowait" THEN grant ELSE 0]]
                     /\ first' = [first EXCEPT ![k] = IF @ = 0 THEN r.w ELSE @]
                     /\ est' = r.e
                     /\ chg' = IF r.e = est THEN chg
                               ELSE [old |-> est.weight, new |-> r.e.weight, since |-> Since]
                     /\ replied' = replied \cup {<<k, r.w>>}
                     /\ busy' = busy /\ stray' = stray
                     /\ free' = free - (IF Mode[k] = "nowait" THEN grant ELSE 0)
                ELSE \* A durable no-wait refusal keeps only the key.
                     /\ busy' = busy \cup {k}
                     /\ est' = IF Mutation = "early" THEN r.e ELSE est
                     /\ stray' = (stray \/ (Mutation = "early" /\ r.e # est))
                     /\ UNCHANGED <<jobs, first, chg, replied, free>>
             /\ UNCHANGED <<obs, up>>

\* The reply is lost or the broker stops; durable state survives.
Lose(k) ==
  /\ k \in net
  /\ net' = net \ {k}
  /\ UNCHANGED <<obs, est, jobs, busy, replied, free, up, first, chg, considered, stray>>

Crash ==
  /\ up /\ up' = FALSE /\ net' = {}
  /\ UNCHANGED <<obs, est, jobs, busy, replied, free, first, chg, considered, stray>>

Restart ==
  /\ ~up /\ up' = TRUE
  /\ UNCHANGED <<obs, est, jobs, busy, net, replied, free, first, chg, considered, stray>>

Next ==
  \/ \E k \in Keys : Send(k) \/ Accept(k) \/ Lose(k)
  \/ \E l \in 1..Cap : Observe(TRUE, l)
  \/ Observe(FALSE, Cap)
  \/ \E n \in Free : Load(n)
  \/ Crash \/ Restart

Spec == Init /\ [][Next]_vars

\* Every reply for a key is the weight first committed for it, whatever
\* history arrived since; committed weights never change.
StableDecision ==
  /\ \A p \in replied : p[2] = first[p[1]]
  /\ \A k \in Keys : jobs[k] = None \/ jobs[k].weight = first[k]

\* Raising is immediate; lowering is one step, and only after Step usable
\* observations since the previous step.
LowerSlowly == chg.new >= chg.old \/ (chg.new = chg.old - 1 /\ chg.since >= Step)

\* The estimate never uses an observation that is not usable.
OnlyUsable == \A i \in considered : i <= Len(obs) /\ obs[i].usable

\* The estimate changes only together with a committed job.
EstimateWithJob == ~stray

\* A no-wait reservation holds the resolved weight, clamped to capacity.
HeldMatches ==
  \A k \in Keys : jobs[k] # None /\ Mode[k] = "nowait" =>
    jobs[k].held = Min2(jobs[k].weight, Cap)

\* Witnesses: expected to be violated, proving the states are reachable.
NeverLowered == est.weight >= Default
NeverRaised == est.weight <= Default
NeverStaleRetransmit ==
  ~(\E k \in Keys : jobs[k] # None /\ jobs[k].weight # Resolve.w /\ k \in net)
=============================================================================
