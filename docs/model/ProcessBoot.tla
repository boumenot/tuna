---------------------------- MODULE ProcessBoot -----------------------------
\* One persisted process identity across a broker restart or one OS reboot.
\* This is a bounded proposal for #5, not a proof of the implementation.
\* A certified same-boot PID reuse has a different start key; a new boot may
\* reuse both the PID and start key. A legacy row has no boot identity.
EXTENDS Naturals

CONSTANTS AssumeUnknown, DeniedIsExit

VARIABLES
  boot, recordedBoot, originalLive, owner, foreignKey,
  handle, checked, denied, exited, released, sent, foreignSignalled,
  staleAttempt

vars == <<boot, recordedBoot, originalLive, owner, foreignKey, handle,
          checked, denied, exited, released, sent, foreignSignalled,
          staleAttempt>>

TypeOK ==
  /\ boot \in {"boot0", "boot1"}
  /\ recordedBoot \in {"boot0", "unknown"}
  /\ originalLive \in BOOLEAN
  /\ owner \in {"original", "none", "foreign"}
  /\ foreignKey \in {"none", "same", "other"}
  /\ handle \in {"none", "original", "foreign"}
  /\ checked \in BOOLEAN /\ denied \in BOOLEAN
  /\ exited \in BOOLEAN /\ released \in BOOLEAN /\ sent \in BOOLEAN
  /\ foreignSignalled \in BOOLEAN /\ staleAttempt \in BOOLEAN

Init ==
  /\ boot = "boot0" /\ recordedBoot \in {"boot0", "unknown"}
  /\ originalLive = TRUE /\ owner = "original" /\ foreignKey = "none"
  /\ handle = "none" /\ checked = FALSE /\ denied = FALSE
  /\ exited = FALSE /\ released = FALSE /\ sent = FALSE
  /\ foreignSignalled = FALSE /\ staleAttempt = FALSE

\* An exited process can be reaped, and its numeric PID can be reused.
OriginalExit ==
  /\ originalLive
  /\ originalLive' = FALSE
  /\ UNCHANGED <<boot, recordedBoot, owner, foreignKey, handle, checked,
                 denied, exited, released, sent, foreignSignalled, staleAttempt>>

\* A reboot destroys processes and open handles but not the durable row.
Reboot ==
  /\ boot = "boot0"
  /\ boot' = "boot1" /\ originalLive' = FALSE /\ owner' = "none"
  /\ foreignKey' = "none" /\ handle' = "none" /\ checked' = FALSE
  /\ UNCHANGED <<recordedBoot, denied, exited, released, sent,
                 foreignSignalled, staleAttempt>>

Reuse ==
  /\ ~originalLive /\ owner \in {"original", "none"}
  /\ owner' = "foreign"
  /\ foreignKey' \in IF boot = "boot0" THEN {"other"} ELSE {"same", "other"}
  /\ UNCHANGED <<boot, recordedBoot, originalLive, handle, checked, denied,
                 exited, released, sent, foreignSignalled, staleAttempt>>

\* Open a pidfd or process handle first; it continues to name that process.
Open ==
  /\ handle = "none"
  /\ ((owner = "original" /\ originalLive) \/ owner = "foreign")
  /\ handle' = owner /\ checked' = FALSE
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, denied,
                 exited, released, sent, foreignSignalled, staleAttempt>>

\* The subsequent PID observation may describe a replacement; the held
\* handle remains bound to the process selected by Open.
Verify ==
  /\ handle # "none" /\ ~checked
  /\ (recordedBoot = boot \/ (AssumeUnknown /\ recordedBoot = "unknown"))
  /\ ((owner = "original" /\ originalLive) \/
      (owner = "foreign" /\ foreignKey = "same"))
  /\ checked' = TRUE
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, handle,
                 denied, exited, released, sent, foreignSignalled, staleAttempt>>

Signal ==
  /\ handle # "none" /\ checked
  /\ sent' = (sent \/ (handle = "original" /\ originalLive) \/ handle = "foreign")
  /\ foreignSignalled' = (foreignSignalled \/ handle = "foreign")
  /\ staleAttempt' = (staleAttempt \/
       (handle = "original" /\ ~originalLive /\ owner = "foreign"))
  /\ handle' = "none" /\ checked' = FALSE
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, denied,
                 exited, released>>

\* A broker crash loses transient handles, but the persisted identity remains.
BrokerCrash ==
  /\ handle # "none"
  /\ handle' = "none" /\ checked' = FALSE
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, denied,
                 exited, released, sent, foreignSignalled, staleAttempt>>

\* A known earlier boot, an absent PID, a zombie, or a different start key
\* can prove exit. An unknown boot with a matching live PID cannot.
Probe ==
  /\ ~exited
  /\ \/ recordedBoot # "unknown" /\ recordedBoot # boot
     \/ owner = "none"
     \/ owner = "original" /\ ~originalLive
     \/ owner = "foreign" /\ foreignKey = "other"
  /\ exited' = TRUE
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, handle,
                 checked, denied, released, sent, foreignSignalled, staleAttempt>>

ProbeDenied ==
  /\ ~denied
  /\ denied' = TRUE
  /\ exited' = IF DeniedIsExit THEN TRUE ELSE exited
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, handle,
                 checked, released, sent, foreignSignalled, staleAttempt>>

Release ==
  /\ exited /\ ~released
  /\ released' = TRUE
  /\ UNCHANGED <<boot, recordedBoot, originalLive, owner, foreignKey, handle,
                 checked, denied, exited, sent, foreignSignalled, staleAttempt>>

Next ==
  OriginalExit \/ Reboot \/ Reuse \/ Open \/ Verify \/ Signal \/
  BrokerCrash \/ Probe \/ ProbeDenied \/ Release

Spec == Init /\ [][Next]_vars

NoForeignSignal == ~foreignSignalled
NoFalseExit == exited => ~originalLive
NoFalseRelease == released => ~originalLive
NoUnknownSignal == recordedBoot = "unknown" => ~sent
NeverRebootAlias ==
  ~(boot = "boot1" /\ recordedBoot = "unknown" /\ owner = "foreign" /\ foreignKey = "same")
NeverStaleHandle == ~staleAttempt
=============================================================================
