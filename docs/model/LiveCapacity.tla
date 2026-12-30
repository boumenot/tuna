----------------------------- MODULE LiveCapacity -----------------------------
\* The live admission-limit lock boundary. Queue order, memory and settling,
\* publication delivery and process verification are modeled elsewhere or
\* abstracted: Admit chooses an otherwise eligible queued job.
EXTENDS Integers, FiniteSets

CONSTANT IgnoreCapacity
ASSUME IgnoreCapacity \in BOOLEAN

Jobs == {"heavy", "light"}
Limits == 1..3
Startup == 3
Weight == [j \in Jobs |-> IF j = "heavy" THEN 3 ELSE 1]

VARIABLES capacity, loadLimit, queued, held, paused, maintenance, running, ready,
          shrunk, resumed, last

vars == <<capacity, loadLimit, queued, held, paused, maintenance, running, ready,
          shrunk, resumed, last>>

RECURSIVE Occupied(_,_)
Occupied(h, jobs) ==
  IF jobs = {} THEN 0
  ELSE LET j == CHOOSE k \in jobs : TRUE
       IN h[j] + Occupied(h, jobs \ {j})

Units(h) == Occupied(h, Jobs)
Grant(j) == IF Weight[j] < capacity THEN Weight[j] ELSE capacity
Open == running /\ ready /\ ~paused /\ ~maintenance
SharingOK == Units(held) = 0 \/ loadLimit = 2
Record(kind) == [kind |-> kind, held |-> held, limit |-> capacity,
                 load |-> loadLimit, open |-> Open]

TypeOK ==
  /\ capacity \in Limits /\ loadLimit \in 1..2
  /\ queued \subseteq Jobs /\ held \in [Jobs -> 0..3]
  /\ \A j \in queued : held[j] = 0
  /\ <<paused, maintenance, running, ready, shrunk, resumed>> \in [1..6 -> BOOLEAN]
  /\ last \in [kind : {"init", "resize", "retune", "admit", "other", "restart"},
               held : [Jobs -> 0..3], limit : Limits, load : 1..2, open : BOOLEAN]

Init ==
  /\ capacity = Startup /\ loadLimit = 2 /\ queued = Jobs /\ held = [j \in Jobs |-> 0]
  /\ paused = FALSE /\ maintenance = FALSE /\ running = TRUE /\ ready = TRUE
  /\ shrunk = FALSE /\ resumed = FALSE
  /\ last = Record("init")

Resize(n) ==
  /\ running /\ n # capacity
  /\ capacity' = n
  /\ shrunk' = (IF n < capacity /\ Units(held) > n THEN TRUE
                ELSE IF n > capacity THEN FALSE ELSE shrunk)
  /\ last' = Record("resize")
  /\ UNCHANGED <<loadLimit, queued, held, paused, maintenance, running, ready, resumed>>

Retune(n) ==
  /\ running /\ n # loadLimit
  /\ loadLimit' = n
  /\ last' = Record("retune")
  /\ UNCHANGED <<capacity, queued, held, paused, maintenance, running, ready, shrunk, resumed>>

Admit(j) ==
  /\ Open /\ SharingOK /\ j \in queued
  /\ (IgnoreCapacity \/ Units(held) + Grant(j) <= capacity)
  /\ queued' = queued \ {j}
  /\ held' = [held EXCEPT ![j] = Grant(j)]
  /\ resumed' = (resumed \/ shrunk)
  /\ last' = Record("admit")
  /\ UNCHANGED <<capacity, loadLimit, paused, maintenance, running, ready, shrunk>>

Release(j) ==
  /\ running /\ held[j] > 0
  /\ held' = [held EXCEPT ![j] = 0]
  /\ last' = Record("other")
  /\ UNCHANGED <<capacity, loadLimit, queued, paused, maintenance, running, ready, shrunk, resumed>>

PauseOrResume ==
  /\ running /\ ~maintenance
  /\ paused' = ~paused
  /\ last' = Record("other")
  /\ UNCHANGED <<capacity, loadLimit, queued, held, maintenance, running, ready, shrunk, resumed>>

ToggleMaintenance ==
  /\ running /\ maintenance' = ~maintenance
  /\ last' = Record("other")
  /\ UNCHANGED <<capacity, loadLimit, queued, held, paused, running, ready, shrunk, resumed>>

Crash ==
  /\ running /\ running' = FALSE /\ ready' = FALSE
  /\ last' = Record("other")
  /\ UNCHANGED <<capacity, loadLimit, queued, held, paused, maintenance, shrunk, resumed>>

Restart ==
  /\ ~running /\ running' = TRUE
  /\ capacity' = Startup /\ loadLimit' = 2 /\ shrunk' = FALSE
  /\ last' = Record("restart")
  /\ UNCHANGED <<queued, held, paused, maintenance, ready, resumed>>

MarkReady ==
  /\ running /\ ~ready /\ ready' = TRUE
  /\ last' = Record("other")
  /\ UNCHANGED <<capacity, loadLimit, queued, held, paused, maintenance, running, shrunk, resumed>>

Next ==
  \/ \E n \in Limits : Resize(n)
  \/ \E n \in 1..2 : Retune(n)
  \/ \E j \in Jobs : Admit(j) \/ Release(j)
  \/ PauseOrResume \/ ToggleMaintenance \/ Crash \/ Restart \/ MarkReady

Spec == Init /\ [][Next]_vars

NoResizePreemption == last.kind \in {"resize", "retune", "restart"} => held = last.held
ValidAdmission ==
  last.kind = "admit" =>
    /\ last.open
    /\ (Units(last.held) = 0 \/ last.load = 2)
    /\ \A j \in Jobs :
         IF last.held[j] > 0 THEN held[j] = last.held[j]
         ELSE held[j] > 0 =>
           /\ Units(held) <= last.limit
           /\ held[j] <= Weight[j] /\ held[j] <= last.limit
           /\ (held[j] = Weight[j] \/ held[j] = last.limit)

\* Expected failure: overload after a decrease is followed by admission
\* without first raising capacity or restarting.
NeverAdmitAfterShrink == ~resumed
=============================================================================
