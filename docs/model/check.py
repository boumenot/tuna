#!/usr/bin/env python3
"""Run bounded TLC cases; fail unless their documented outcomes occur."""

import argparse
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time


# Windows can briefly lock files after TLC exits; give it a bounded window.
CLEANUP_ATTEMPTS = 121
CLEANUP_DELAY_SECONDS = 0.25
WORKERS = 1
FPMEM = 0.05

CASES = {
    "StorageInitializationSafe": None,
    "StorageInitializationNoRetry": "NoTransientFailure",
    "StorageInitializationRetryReached": "NeverRetry",
    "Safety": None,
    "Scheduling": None,
    "StorageSchedulingSafety": None,
    "Recovery": None,
    "Stress": None,
    "ClaimSafety": None,
    "TimeoutSafety": None,
    "RecoveryClaimSafety": None,
    "RecoveryReportSafety": None,
    "StorageRecoverySafety": None,
    "CompletionSafety": None,
    "KnownChildRace": None,
    "RecoverySchedulingSafety": None,
    "RecoveryAdmissionSafety": None,
    "BackfillScenarioSafety": None,
    "NoWaitBackfillSafety": None,
    "NoWaitOrderSafety": None,
    "NoWaitHeadSafety": None,
    "NoWaitDisconnectedSafety": None,
    "NoWaitStrictSafety": None,
    "NoWaitPausedSafety": None,
    "NoWaitRegistrationSafety": None,
    "NoWaitLaunchSafety": None,
    "RunnerDeathCleanup": None,
    "CrashBeforeLaunch": "NeverCrashBeforeLaunchUnknown",
    "PreventedClaim": "NeverReleasePreventedClaim",
    "SealNoSpawn": "NeverReleaseSealedNoSpawn",
    "FinishFirst": "NeverFinishBeforeStart",
    "RecoveryReports": "NeverRecoveryReport",
    "RecoverySpawn": "NeverSpawnWhileRecovering",
    "StorageFailureSpawn": "NeverSpawnWhileStorageFailed",
    "ForcePaused": "NeverForcedWhilePaused",
    "GraceSafety": None,
    "GraceReset": "NeverGraceReset",
    "VolatileFence": "NoDuplicateLaunch",
    "UnfencedAbsence": "NoLiveUnreserved",
    "IncompleteTracking": "NoLiveUnreserved",
    "ForcedOverload": "NeverForcedOverload",
    "RecoveryBlocked": "RecoveryAcceptsPendingIdentity",
    "HeadBlocked": "NeverHeadBlocked",
    "Backfill": "NeverBackfill",
    "ReadyWithUncertain": "NeverReadyWithUnreconciled",
    "RecoveryAdmission": "NeverAdmissionBesideUncertain",
    "BackfillDisconnected": "NeverBackfillPastDisconnected",
    "NoWaitBackfill": "NeverNoWaitBackfill",
    "NoWaitOrder": "NeverNoWaitCandidateBusy",
    "NoWaitLaunch": "NeverNoWaitLaunched",
    "DescendantScanQuick": None,
    "DescendantScanSafety": None,
    "DescendantScanNoBarrier": "NoCapturedLiveUnreserved",
    "DescendantScanUnstable": "NoUnstableDescendants",
    "DescendantScanStable": "NeverStableCaptured",
    "DescendantScanRestart": "NeverRestartWithKnown",
    "DescendantScanFailure": "NeverScanFailed",
    "RunnerFinishSafety": None,
    "RunnerFinishBlocking": "temporal:AckWhileFinishBlocked",
    "RunnerFinishDropped": "NoDroppedEarlyFinal",
    "RunnerFinishEarlyAck": "NeverEarlyAck",
    "RunnerFinishEarlyFinal": "NeverEarlyFinal",
    "RunnerExitSafety": None,
    "RunnerExitFailureSafety": None,
    "RunnerExitOldRule": "NoSpuriousTakeover",
    "RunnerExitNoBarrier": "NoCapturedLiveUnreserved",
    "RunnerExitCleanRelease": "NeverCleanExitRelease",
    "RunnerExitDeathTakeover": "NeverDeathTakeover",
    "MonitorDelivery": None,
    "MonitorLoss": None,
    "MonitorRestart": None,
    "MonitorStorage": None,
    "MonitorGap": None,
    "MonitorFair": None,
    "MonitorUnknownSafe": None,
    "MonitorEmptySafe": None,
    "MonitorStaleLive": "NoDetectedLossLive",
    "MonitorStaleMode": "NonLiveModeUnknown",
    "MonitorUnknownMode": "EnabledOnlyWhenKnown",
    "MonitorBlindReplay": "LiveHasAttemptHealth",
    "MonitorUnknownEvent": "LiveReflectsDeliveredSeq",
    "MonitorEmptyFirst": "LiveHasSnapshot",
    "MonitorReplayReached": "NeverReplayAfterDisconnect",
    "MonitorGapReached": "NeverGapRefresh",
    "MonitorStorageReached": "NeverStorageObserved",
    "MonitorRecoveryReached": "NeverRecoveringLive",
    "MonitorEpochWitness": "LiveHealthSameEpoch",
    "MonitorLagWitness": "LiveAtBrokerHead",
    "QueuePriorityQuick": None,
    "QueuePrioritySafety": None,
    "QueuePriorityStrictSafety": None,
    "QueuePriorityBadHistory": "TypeOK",
    "QueuePriorityBadJob": "TypeOK",
    "QueuePriorityBadTarget": "TypeOK",
    "QueuePrioritySeqOnly": "OrderedAdmission",
    "QueuePriorityNoClamp": "MoveExact",
    "QueuePriorityNoWaitAppend": "NoWaitExact",
    "QueuePriorityNoWaitFront": "OrderedAdmission",
    "QueuePriorityOvertake": "NeverPriorityOvertake",
    "QueuePriorityHeld": "NeverLowerWaitsBehindHeld",
    "QueuePriorityClamp": "NeverClamp",
    "QueuePriorityRestart": "NeverOvertakeAfterRestart",
    "SSEReplaySafety": None,
    "SSEReplayFair": None,
    "SSEReplayOldEpoch": "EpochFenced",
    "SSEReplayReached": "NeverResume",
    "FinishedHistorySafe": None,
    "FinishedHistoryNoFence": "CorrectProjection",
    "FinishedHistoryAhead": "NeverAhead",
    "WindowsSafety": None,
    "WindowsReopenKill": "NoForeignKill",
    "WindowsUncheckedKill": "NoForeignKill",
    "WindowsLateAssign": "NoLiveDescendantUnreserved",
    "WindowsNoKillOnClose": "NoLiveDescendantUnreserved",
    "WindowsBrokerOnlyHandle": "NoKillWhileRunnerLive",
    "WindowsByName": "NoForeignKill",
    "WindowsSkipJob": "NoLiveDescendantUnreserved",
    "WindowsDeniedExit": "NoTrackedLiveUnreserved",
    "WindowsDyingFork": "NoLiveDescendantUnreserved",
    "WindowsJobRelease": "NeverJobRelease",
    "WindowsFallbackRelease": "NeverFallbackRelease",
    "LinuxSafety": None,
    "LinuxReopenKill": "NoForeignKill",
    "LinuxUncheckedKill": "NoForeignKill",
    "LinuxSameTick": "NoForeignKill",
    "LinuxLatePlace": "NoLiveContainedDescendant",
    "LinuxRunnerInCgroup": "NoRunnerKill",
    "LinuxUnverifiedPath": "NoForeignKill",
    "LinuxSkipCgroup": "NoLiveContainedDescendant",
    "LinuxFalseExit": "NoTrackedLiveUnreserved",
    "LinuxMemberEscape": "NoLiveContainedDescendant",
    "LinuxCgroupRelease": "NeverCgroupRelease",
    "LinuxFallbackRelease": "NeverFallbackRelease",
    "LinuxFallbackSurvivor": "NeverFallbackSurvivor",
    "ProcessBootSafety": None,
    "ProcessBootUnknown": "NoForeignSignal",
    "ProcessBootDenied": "NoFalseExit",
    "ProcessBootRebootWitness": "NeverRebootAlias",
    "ProcessBootStaleWitness": "NeverStaleHandle",
    "ReleasePublicationSafe": None,
    "ReleasePublicationNoVerify": "NoPartialPublication",
    "ReleasePublicationReplaceFinal": "NoOverwrite",
    "ReleasePublicationNoPublishedCheck": "SinglePublication",
    "ReleasePublicationStagingPublished": "NoPartialPublication",
    "ReleasePublicationPublishedReached": "NeverPublished",
    "ReleasePublicationReplacedReached": "NeverReplaced",
    "MaintenanceUpgradeSafe": None,
    "MaintenanceUpgradeSameSchema": None,
    "MaintenanceUpgradeForceStart": "QuiescentSwap",
    "MaintenanceUpgradeRollbackRestart": "NoOldOnNewSchema",
    "MaintenanceUpgradeSwapReached": "NeverWaitingRunnerResumes",
    "MaintenanceUpgradeExpiryNoGuard": "QuiescentSwap",
    "MaintenanceUpgradeExpiryReached": "NeverReadmittedAfterExpiry",
    "LiveCapacitySafe": None,
    "LiveCapacityNoGuard": "ValidAdmission",
    "LiveCapacityDrainReached": "NeverAdmitAfterShrink",
    "AutoWeightQuick": None,
    "AutoWeightSafe": None,
    "AutoWeightRecompute": "StableDecision",
    "AutoWeightNoStep": "LowerSlowly",
    "AutoWeightUnusable": "OnlyUsable",
    "AutoWeightEarly": "EstimateWithJob",
    "AutoWeightLowered": "NeverLowered",
    "AutoWeightRaised": "NeverRaised",
    "AutoWeightStale": "NeverStaleRetransmit",
}


def tlc_command(windows, jar):
    if not windows:
        return ["tlc"]
    if not jar or not Path(jar).is_file():
        raise SystemExit("TLA2TOOLS_JAR must name the pinned tla2tools.jar file")
    return ["java", "-cp", str(Path(jar).resolve()), "tlc2.TLC"]


def remove_state(path, windows):
    attempts = CLEANUP_ATTEMPTS if windows else 1
    for attempt in range(1, attempts + 1):
        try:
            shutil.rmtree(path)
            return
        except FileNotFoundError as error:
            if (
                error.filename is not None
                and os.fspath(error.filename) == os.fspath(path)
            ):
                return
            raise
        except PermissionError:
            if attempt == attempts:
                raise
            time.sleep(CLEANUP_DELAY_SECONDS)


def positive_workers(value):
    try:
        workers = int(value)
    except ValueError:
        workers = 0
    if workers <= 0 or str(workers) != value.strip():
        raise argparse.ArgumentTypeError("must be a positive integer")
    return workers


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", nargs="+", choices=CASES)
    parser.add_argument("--logs", type=Path, required=True)
    parser.add_argument("--timeout", type=float, help="maximum seconds per TLC case")
    parser.add_argument(
        "--coverage", action="store_true",
        help="enable TLC action coverage for cases without it by default",
    )
    parser.add_argument(
        "--workers", type=positive_workers, default=WORKERS,
        help=f"TLC worker threads (default {WORKERS})",
    )
    args = parser.parse_args()
    if args.timeout is not None and (not math.isfinite(args.timeout) or args.timeout <= 0):
        parser.error("--timeout must be finite and positive")
    tlc = tlc_command(os.name == "nt", os.environ.get("TLA2TOOLS_JAR"))
    args.logs.mkdir(parents=True, exist_ok=True)

    for case in args.cases:
        log = args.logs.resolve() / f"{case}.log"
        tmp = tempfile.mkdtemp(prefix=f"tuna-{case}-")
        try:
            with log.open("w") as output:
                command = [
                    *tlc, "-workers", str(args.workers), "-fpmem", str(FPMEM),
                    "-metadir", tmp,
                ]
                if args.coverage or case.startswith(
                    (
                        "Monitor", "RunnerExit", "QueuePriority", "SSEReplay",
                        "FinishedHistory", "Windows", "Linux",
                        "ProcessBoot", "StorageInitialization", "ReleasePublication",
                        "AutoWeight",
                    )
                ):
                    command.extend(["-coverage", "1"])
                command.extend([
                    "-config", f"{case}.cfg",
                    (
                        "DescendantScan.tla" if case.startswith("DescendantScan")
                        else "RunnerFinish.tla" if case.startswith("RunnerFinish")
                        else "RunnerExit.tla" if case.startswith("RunnerExit")
                        else "MonitorFreshness.tla" if case.startswith("Monitor")
                        else "QueuePriority.tla" if case.startswith("QueuePriority")
                        else "SSEReplay.tla" if case.startswith("SSEReplay")
                        else "FinishedHistory.tla" if case.startswith("FinishedHistory")
                        else "WindowsProcess.tla" if case.startswith("Windows")
                        else "LinuxProcess.tla" if case.startswith("Linux")
                        else "ProcessBoot.tla" if case.startswith("ProcessBoot")
                        else "StorageInitialization.tla" if case.startswith("StorageInitialization")
                        else "ReleasePublication.tla" if case.startswith("ReleasePublication")
                        else "MaintenanceUpgrade.tla" if case.startswith("MaintenanceUpgrade")
                        else "LiveCapacity.tla" if case.startswith("LiveCapacity")
                        else "AutoWeight.tla" if case.startswith("AutoWeight")
                        else "BrokerRunner.tla"
                    ),
                ])
                try:
                    began = time.monotonic()
                    result = subprocess.run(
                        command,
                        cwd=Path(__file__).resolve().parent,
                        stdout=output,
                        stderr=subprocess.STDOUT,
                        check=False,
                        timeout=args.timeout,
                    )
                    wall = time.monotonic() - began
                except subprocess.TimeoutExpired:
                    raise SystemExit(f"{case}: exceeded {args.timeout}s; log: {log}")
                except FileNotFoundError as error:
                    raise SystemExit(f"Cannot run {command[0]}: {error}")
        finally:
            remove_state(tmp, os.name == "nt")
        text = log.read_text()
        expected = CASES[case]
        violation = re.search(r"Error: Invariant (\w+) is violated\.", text)
        if expected is None:
            ok = result.returncode == 0 and (
                "Model checking completed. No error has been found." in text
            )
        elif expected.startswith("temporal:"):
            property_name = expected.removeprefix("temporal:")
            ok = result.returncode == 13 and (
                "Error: Temporal properties were violated." in text
                or f"Error: Temporal property {property_name} was violated." in text
            )
        else:
            ok = (
                result.returncode == 12
                and violation is not None
                and violation.group(1) == expected
            )
        print(f"{case}: exit {result.returncode}; wall {wall:.1f}s; log: {log}", flush=True)
        for line in text.splitlines():
            if (
                "states generated," in line
                or "state graph search" in line
                or line.startswith("Finished in")
                or line.startswith("Error:")
            ):
                print(line, flush=True)
        if not ok:
            print(text, flush=True)
            raise SystemExit(f"{case}: unexpected TLC outcome")


if __name__ == "__main__":
    main()
