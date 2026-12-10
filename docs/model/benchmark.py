#!/usr/bin/env python3
"""Measure fixed-duration TLC resource use for one positive check.py case.

Each run launches ``check.py <case>`` with ``JAVA_TOOL_OPTIONS=-Xmx<heap>``
and a GC log, samples the TLC JVM once per second, and stops the search
through TLC's ``tlc2.tool:type=ModelChecker`` MBean (``BenchmarkProbe.java``)
at ``--stop-seconds`` after launch, so TLC prints final state counts.
``check.py --timeout`` is only a backstop. macOS only; run it under the
shared Tuna broker (see benchmark.md).
"""

import argparse
import csv
import ctypes
from datetime import datetime, timezone
import importlib.util
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MODEL_SPEC = importlib.util.spec_from_file_location("tuna_model_check", HERE / "check.py")
MODEL = importlib.util.module_from_spec(MODEL_SPEC)
MODEL_SPEC.loader.exec_module(MODEL)
SAMPLE_INTERVAL = 1.0
DISK_INTERVAL = 2.0
MEMORY_INTERVAL = 5.0
SAFETY_STOP_GRACE_SECONDS = 30.0

RESULT_FIELDS = [
    "run", "case", "git_commit", "git_dirty", "tlc_version", "tuna_job_id",
    "workers", "fpmem", "heap", "start_utc", "tlc_heap_offheap",
    "stop_elapsed_s", "harness_wall_seconds", "stop_reason", "completed",
    "generated", "distinct", "queued", "depth",
    "jmx_distinct_per_s_mean", "jmx_distinct_per_s_last10_mean",
    "java_cpu_seconds_window", "java_avg_cpu_percent_window",
    "java_peak_5s_cpu_percent_window", "java_peak_rss_mib",
    "java_peak_phys_footprint_mib", "jmx_heap_used_peak_mib",
    "jmx_heap_committed_peak_mib", "young_gc_count", "young_gc_ms", "full_gc_count",
    "full_gc_ms", "gc_log_pause_total_ms", "gc_log_pause_max_ms",
    "scratch_at_stop_mib", "java_disk_read_mib", "java_disk_written_mib",
    "java_pageins", "load1_mean_window", "load1_max_window",
    "min_system_free_percent", "max_swap_used_mib",
]


class RusageV2(ctypes.Structure):
    _fields_ = [("ri_uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64)
        for name in (
            "ri_user_time", "ri_system_time", "ri_pkg_idle_wkups",
            "ri_interrupt_wkups", "ri_pageins", "ri_wired_size",
            "ri_resident_size", "ri_phys_footprint", "ri_proc_start_abstime",
            "ri_proc_exit_abstime", "ri_child_user_time", "ri_child_system_time",
            "ri_child_pkg_idle_wkups", "ri_child_interrupt_wkups",
            "ri_child_pageins", "ri_child_elapsed_abstime",
            "ri_diskio_bytesread", "ri_diskio_byteswritten",
        )
    ]


_LIBPROC = None


def rusage(pid):
    global _LIBPROC
    if _LIBPROC is None:
        _LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib")
    info = RusageV2()
    # RUSAGE_INFO_V2 is flavor 2.
    if _LIBPROC.proc_pid_rusage(pid, 2, ctypes.byref(info)) != 0:
        return {}
    return {
        "pageins": info.ri_pageins,
        "phys_footprint": info.ri_phys_footprint,
        "disk_read": info.ri_diskio_bytesread,
        "disk_written": info.ri_diskio_byteswritten,
    }


def cpu_seconds(value):
    total = 0.0
    for field in value.split(":"):
        total = total * 60 + float(field)
    return total


def process_table():
    text = subprocess.check_output(
        ["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,%cpu=,rss=,time=,command="],
        text=True,
        timeout=10,
    )
    rows = []
    for line in text.splitlines():
        pid, ppid, pgid, state, pcpu, rss, cpu_time, command = line.strip().split(None, 7)
        rows.append({
            "pid": int(pid), "ppid": int(ppid), "pgid": int(pgid), "state": state,
            "pcpu": float(pcpu),
            "rss_kib": int(rss), "cpu_seconds": cpu_seconds(cpu_time),
            "command": command,
        })
    return rows


def descendants(rows, root):
    selected = {root}
    while True:
        new = {row["pid"] for row in rows if row["ppid"] in selected}
        if new <= selected:
            break
        selected.update(new)
    return [row for row in rows if row["pid"] in selected]


def memory_snapshot():
    pressure = subprocess.check_output(
        ["/usr/bin/memory_pressure"], text=True, timeout=10
    )
    swap = subprocess.check_output(
        ["/usr/sbin/sysctl", "vm.swapusage"], text=True, timeout=10
    )
    level = int(subprocess.check_output(
        ["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"],
        text=True, timeout=10,
    ).strip())
    free = re.search(r"System-wide memory free percentage:\s*(\d+)%", pressure)
    used = re.search(r"\bused\s*=\s*([\d.]+)([KMG])", swap)
    if not free or not used:
        raise RuntimeError("Could not parse macOS memory pressure or swap usage")
    factors = {"K": 1 / 1024, "M": 1, "G": 1024}
    return {
        "system_free_percent": int(free.group(1)),
        "pressure_level": level,
        "swap_used_mib": float(used.group(1)) * factors[used.group(2)],
        "memory_pressure_raw": pressure,
        "swap_raw": swap.strip(),
    }


def ac_power_available():
    text = subprocess.check_output(
        ["/usr/bin/pmset", "-g", "batt"], text=True, timeout=10
    )
    if "Now drawing from 'AC Power'" in text:
        return True
    if "Now drawing from 'Battery Power'" in text:
        return False
    raise RuntimeError("Could not determine whether the Mac is on AC power")


def safety_stop_reason(free_disk, min_disk, pressure_level, require_ac, on_ac):
    if pressure_level not in range(5):
        raise ValueError(f"Unknown macOS memory pressure level: {pressure_level}")
    if free_disk < min_disk:
        return "low disk space"
    if pressure_level >= 3:
        return "critical memory pressure"
    if require_ac and on_ac is not True:
        return "AC power unavailable"
    return None


def probe_needs_restart(probe, log):
    if probe is None:
        return True
    if probe.poll() is None:
        return False
    return "stop_invoked" not in log.read_text().split()


def git_state():
    head = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=10
    ).strip()
    dirty = bool(subprocess.check_output(
        ["git", "status", "--porcelain"], cwd=ROOT, text=True, timeout=10
    ).strip())
    return head, dirty


def owned_group(process, rows):
    leader = next((row for row in rows if row["pid"] == process.pid), None)
    if leader is None or leader["ppid"] != os.getpid() or leader["pgid"] != process.pid:
        raise RuntimeError("Cannot verify ownership of the TLC process group")
    live = [
        row for row in rows
        if row["pgid"] == process.pid and not row["state"].startswith("Z")
    ]
    return leader, live


def owned_group_has_live_members(process):
    _, live = owned_group(process, process_table())
    if live:
        return True
    if sys.platform != "darwin":
        return False
    try:
        os.killpg(process.pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        # Darwin reports EPERM for a group containing only zombies.
        _, live = owned_group(process, process_table())
        if live:
            raise
        return False
    return True


def terminate_run_group(process):
    if process.returncode is not None:
        return False
    _, live = owned_group(process, process_table())
    signalled = False
    try:
        os.killpg(process.pid, signal.SIGTERM)
        # Darwin rejects a signal to a group containing only zombies.
        signalled = bool(live) or sys.platform == "darwin"
    except ProcessLookupError:
        pass
    except PermissionError:
        _, live = owned_group(process, process_table())
        if live:
            raise
    deadline = time.monotonic() + 10
    while True:
        if not owned_group_has_live_members(process):
            break
        if time.monotonic() >= deadline:
            raise RuntimeError("TLC process group remains alive after SIGTERM")
        time.sleep(0.1)
    process.wait(timeout=10)
    return signalled


def host_conditions(tuna, port):
    def run(command):
        return subprocess.run(command, capture_output=True, text=True).stdout.strip()
    return {
        "utc": datetime.now(timezone.utc).isoformat(),
        "loadavg": os.getloadavg(),
        "pmset_therm": run(["/usr/bin/pmset", "-g", "therm"]),
        "pmset_batt": run(["/usr/bin/pmset", "-g", "batt"]),
        "lowpowermode": run(["/bin/sh", "-c", "/usr/bin/pmset -g | grep -i lowpowermode"]),
        "broker_status": run([tuna, "status", "--port", str(port)]),
        "top_cpu": run(["/bin/sh", "-c", "/bin/ps -axo pid=,%cpu=,rss=,comm= -r | head -8"]),
    }


def disk_allocated_kib(path):
    return int(subprocess.check_output(
        ["/usr/bin/du", "-sk", str(path)], text=True, timeout=10
    ).split()[0])


def jvm_identity(pid):
    def ps(field):
        return subprocess.check_output(
            ["/bin/ps", "-o", f"{field}=", "-p", str(pid)], text=True, timeout=10
        ).strip()
    executable = ps("comm")
    real = os.path.realpath(executable)
    flags = ps("flags")
    return {
        "pid": pid,
        "executable": executable,
        "realpath": real,
        "command": ps("command"),
        "file": subprocess.check_output(
            ["/usr/bin/file", real], text=True, timeout=10
        ).strip(),
        "ps_flags_hex": flags,
        # P_TRANSLATED (0x20000) is set for Rosetta-translated processes.
        "rosetta_translated": bool(int(flags, 16) & 0x20000),
    }


def tlc_java(wrapper_text):
    """Return the JDK `java` that the Nix `tlc` wrapper executes."""
    match = re.search(r'exec "([^"]+/bin/java)"', wrapper_text)
    if not match:
        raise SystemExit("Cannot find the JDK in the tlc wrapper")
    return Path(match.group(1))


def final_tlc(text):
    """Parse TLC's end-of-run summary; empty counts mean no summary was printed."""
    out = {}
    version = re.search(
        r"^TLC2 Version ([\d.]+) of .* \(rev: ([\w]+)\)$", text, re.M
    )
    if version:
        out["tlc_version"] = f"{version.group(1)} rev {version.group(2)}"
    counts = re.findall(
        r"^([\d,]+) states generated, ([\d,]+) distinct states found, "
        r"([\d,]+) states left on queue\.",
        text, re.M,
    )
    if counts:
        generated, distinct, queued = (int(v.replace(",", "")) for v in counts[-1])
        out.update(generated=generated, distinct=distinct, queued=queued)
    depth = re.search(r"The depth of the complete state graph search is (\d+)", text)
    if depth:
        out["depth"] = int(depth.group(1))
    finished = re.search(r"^Finished in (.*) at", text, re.M)
    if finished:
        out["finished_in"] = finished.group(1)
    out["progress_lines"] = re.findall(r"^Progress\(.*$", text, re.M)
    return out


def gc_pauses(text):
    """Return (kind, milliseconds) for each pause in a -Xlog:gc log."""
    pauses = []
    for line in text.splitlines():
        match = re.search(r"Pause (\w+).* ([\d.]+)ms$", line)
        if match:
            pauses.append((match.group(1), float(match.group(2))))
    return pauses


def run_plan(heaps, workers):
    """Pair heaps with worker counts; a single value applies to every run."""
    if len(heaps) == 1:
        heaps = heaps * len(workers)
    if len(workers) == 1:
        workers = workers * len(heaps)
    if len(heaps) != len(workers):
        raise SystemExit("--heaps and --workers must have equal lengths or one value")
    return list(zip(heaps, workers))


def run_one(args, out, index, heap, java, context, workers=MODEL.WORKERS):
    launching = False
    pending_signal = None

    def handle_sigterm(signum, _frame):
        nonlocal pending_signal
        if launching:
            pending_signal = signum
            return
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        raise SystemExit(128 + signum)

    def begin_launch():
        nonlocal launching
        launching = True

    def finish_launch():
        nonlocal launching
        launching = False
        if pending_signal is not None:
            handle_sigterm(pending_signal, None)

    previous_handler = signal.signal(signal.SIGTERM, handle_sigterm)
    try:
        return _run_one(args, out, index, heap, java, context, workers,
                        begin_launch, finish_launch)
    finally:
        signal.signal(signal.SIGTERM, previous_handler)


def _run_one(args, out, index, heap, java, context, workers, begin_launch, finish_launch):
    run_dir = out / f"run{index}-{heap}"
    run_dir.mkdir()
    scratch = run_dir / "tmp"
    scratch.mkdir()
    logs = run_dir / "logs"
    gc_log = run_dir / "gc.log"
    probe_log = run_dir / "probe.log"
    stop_request = run_dir / "stop-request.txt"
    backstop = run_dir / "wall-backstop.txt"
    safety_backstop = run_dir / "safety-backstop.txt"
    command = [sys.executable, str(HERE / "check.py"), args.case,
               "--timeout", str(args.backstop_seconds + 60), "--logs", str(logs),
               "--workers", str(workers)]
    tool_options = f"-Xmx{heap} -Xlog:gc:file={gc_log}:uptime,level,tags"
    env = dict(os.environ, JAVA_TOOL_OPTIONS=tool_options, TMPDIR=str(scratch))
    probe_env = {k: v for k, v in os.environ.items() if k != "JAVA_TOOL_OPTIONS"}
    (run_dir / "conditions-before.json").write_text(
        json.dumps(host_conditions(args.tuna, args.port), indent=2) + "\n")
    before = memory_snapshot()
    min_disk = int(args.min_disk_gib * 2**30)
    reason = safety_stop_reason(
        shutil.disk_usage(scratch).free, min_disk, before["pressure_level"],
        args.require_ac, ac_power_available() if args.require_ac else None,
    )
    if reason:
        raise RuntimeError(f"Cannot start benchmark: {reason}")
    samples, identity, probe = [], {}, None
    fields = ["elapsed_s", "java_pid", "java_cpu_s", "java_pcpu", "java_rss_kib",
              "java_phys_footprint_kib", "java_disk_read_bytes", "java_disk_written_bytes",
              "java_pageins", "process_tree_rss_kib", "all_processes_pcpu", "load1",
              "scratch_allocated_kib", "system_free_percent", "swap_used_mib"]
    last_disk, last_memory = None, before
    next_disk, next_memory, next_sample, next_probe = 0.0, 0.0, 0.0, 0.0
    safety_started = None
    with (run_dir / "wrapper.log").open("w") as stdout, \
            (run_dir / "samples.csv").open("w", newline="") as output, \
            probe_log.open("w") as probe_out:
        writer = csv.DictWriter(output, fieldnames=fields)
        writer.writeheader()
        launch_epoch = time.time()
        start = time.monotonic()
        # A signal during Popen must wait until the child can be cleaned up.
        begin_launch()
        proc = subprocess.Popen(command, cwd=ROOT, env=env, stdout=stdout,
                                stderr=subprocess.STDOUT, start_new_session=True)
        try:
            finish_launch()
            while True:
                iteration_start = time.monotonic()
                elapsed = time.time() - launch_epoch
                rows = process_table()
                leader, _ = owned_group(proc, rows)
                if leader["state"].startswith("Z"):
                    break
                if stop_request.exists():
                    if safety_started is None:
                        safety_started = (time.time(), iteration_start)
                    elif (time.time() - safety_started[0] >= SAFETY_STOP_GRACE_SECONDS
                          or iteration_start - safety_started[1] >= SAFETY_STOP_GRACE_SECONDS):
                        safety_backstop.write_text("safety stop did not finish in time\n")
                        terminate_run_group(proc)
                        break
                if (elapsed >= args.backstop_seconds
                        or iteration_start - start >= args.backstop_seconds):
                    backstop.write_text("wall-clock backstop\n")
                    terminate_run_group(proc)
                    break
                tree = descendants(rows, proc.pid)
                tlc = [r for r in tree if r["command"].split(None, 1)[0].endswith("/java")
                       and "tlc2.TLC" in r["command"]]
                if len(tlc) > 1:
                    raise RuntimeError("multiple TLC JVMs found")
                if tlc and identity and tlc[0]["pid"] != identity["pid"]:
                    raise RuntimeError("TLC JVM identity changed during the run")
                if tlc and not identity:
                    identity.update(jvm_identity(tlc[0]["pid"]))
                    (run_dir / "jvm-identity.json").write_text(
                        json.dumps(identity, indent=2) + "\n")
                if (tlc and elapsed >= next_probe
                        and probe_needs_restart(probe, probe_log)):
                    if probe is not None:
                        print("JMX probe disconnected; retrying", file=probe_out, flush=True)
                    probe = subprocess.Popen(
                        [str(java), "-cp", str(out / "probe"), "BenchmarkProbe",
                         str(tlc[0]["pid"]),
                         str(int((launch_epoch + args.stop_seconds) * 1000)),
                         str(run_dir / "jmx.csv"),
                         str(max(1, int(args.sample_seconds * 1000))), str(stop_request)],
                        env=probe_env, stdout=probe_out, stderr=subprocess.STDOUT)
                    next_probe = elapsed + 2
                if elapsed >= next_disk:
                    last_disk = disk_allocated_kib(scratch)
                    next_disk = elapsed + max(DISK_INTERVAL, args.sample_seconds)
                if elapsed >= next_memory:
                    last_memory = memory_snapshot()
                    next_memory = elapsed + MEMORY_INTERVAL
                    reason = safety_stop_reason(
                        shutil.disk_usage(scratch).free, min_disk,
                        last_memory["pressure_level"], args.require_ac,
                        ac_power_available() if args.require_ac else None,
                    )
                    if reason and not stop_request.exists():
                        stop_request.write_text(reason + "\n")
                        print(f"Safety stop requested: {reason}", flush=True)
                if tlc and elapsed >= next_sample:
                    usage = rusage(tlc[0]["pid"])
                    row = {
                        "elapsed_s": round(elapsed, 3),
                        "java_pid": tlc[0]["pid"],
                        "java_cpu_s": tlc[0]["cpu_seconds"],
                        "java_pcpu": tlc[0]["pcpu"],
                        "java_rss_kib": tlc[0]["rss_kib"],
                        "java_phys_footprint_kib": usage.get("phys_footprint", 0) // 1024,
                        "java_disk_read_bytes": usage.get("disk_read"),
                        "java_disk_written_bytes": usage.get("disk_written"),
                        "java_pageins": usage.get("pageins"),
                        "process_tree_rss_kib": sum(i["rss_kib"] for i in tree),
                        "all_processes_pcpu": round(sum(i["pcpu"] for i in rows), 1),
                        "load1": round(os.getloadavg()[0], 2),
                        "scratch_allocated_kib": last_disk,
                        "system_free_percent": last_memory["system_free_percent"],
                        "swap_used_mib": last_memory["swap_used_mib"],
                    }
                    writer.writerow(row)
                    output.flush()
                    samples.append(row)
                    next_sample = elapsed + args.sample_seconds
                remaining = min(args.sample_seconds, MEMORY_INTERVAL) - (
                    time.monotonic() - iteration_start
                )
                if remaining > 0:
                    time.sleep(remaining)
        finally:
            terminate = True
            try:
                # Keep the leader unreaped until its group has stopped, so its
                # process-group ID cannot be reused by an unrelated process.
                terminate = terminate_run_group(proc)
            finally:
                if probe is not None:
                    if (probe.poll() is None
                            and (terminate or backstop.exists() or safety_backstop.exists())):
                        try:
                            probe.terminate()
                        except ProcessLookupError:
                            pass
                    try:
                        probe.wait(timeout=30)
                    except subprocess.TimeoutExpired:
                        try:
                            probe.terminate()
                        except ProcessLookupError:
                            pass
                        probe.wait(timeout=10)
        wall_s = time.time() - launch_epoch
    after = memory_snapshot()
    (run_dir / "memory-before.json").write_text(json.dumps(before, indent=2) + "\n")
    (run_dir / "memory-after.json").write_text(json.dumps(after, indent=2) + "\n")
    (run_dir / "conditions-after.json").write_text(
        json.dumps(host_conditions(args.tuna, args.port), indent=2) + "\n")
    shutil.rmtree(scratch)
    return summarize(run_dir, index, heap, args, launch_epoch, wall_s, proc.returncode,
                     samples, before, after, tool_options, context, workers)


def summarize(run_dir, index, heap, args, launch_epoch, wall_s, exit_code,
              samples, before, after, tool_options, context, workers=MODEL.WORKERS):
    wrapper = (run_dir / "wrapper.log").read_text()
    probe_text = (run_dir / "probe.log").read_text()
    log = run_dir / "logs" / f"{args.case}.log"
    text = log.read_text() if log.exists() else ""
    problems = []
    if exit_code != 0 or f"{args.case}: exit 0" not in wrapper:
        problems.append(f"wrapper exit {exit_code}: {wrapper[-400:]}")
    if "exceeded" in wrapper:
        problems.append("backstop timeout fired")
    stopped = "stop_invoked" in probe_text.split()
    if not stopped:
        problems.append(f"probe did not invoke stop: {probe_text[-400:]}")
    final = final_tlc(text)
    if "distinct" not in final:
        problems.append("no final TLC state counts")
    if "tlc_version" not in final:
        problems.append("no TLC version in the log")
    safety = run_dir / "stop-request.txt"
    if (run_dir / "wall-backstop.txt").exists():
        stop_reason = "wall-clock backstop"
        problems.append("wall-clock backstop terminated the TLC process group")
    elif safety.exists():
        stop_reason = f"safety: {safety.read_text().strip()}"
        problems.append(stop_reason)
        if (run_dir / "safety-backstop.txt").exists():
            problems.append("safety backstop terminated the TLC process group")
    elif stopped:
        stop_reason = "deadline JMX stop"
    else:
        stop_reason = "not stopped"
    metadata = {
        "run": index,
        "case": args.case,
        "git_commit": context["git_head"],
        "git_dirty": context["git_dirty"],
        "tlc_version": final.get("tlc_version"),
        "tuna_job_id": context["tuna_job_id"],
        "workers": workers,
        "fpmem": MODEL.FPMEM,
        "heap": heap,
        "start_utc": datetime.fromtimestamp(launch_epoch, timezone.utc).isoformat(),
        "harness_wall_seconds": round(wall_s, 2),
        "stop_reason": stop_reason,
        "completed": False if stopped else None,
    }
    if not samples:
        problems.append("no JVM samples")
        summary = {**metadata, "problems": problems}
        (run_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
        return summary
    stop_ms = re.search(r"stop_epoch_ms=(\d+)", probe_text)
    stop_elapsed = int(stop_ms.group(1)) / 1000 - launch_epoch if stop_ms else None
    window = [s for s in samples if stop_elapsed is None or s["elapsed_s"] <= stop_elapsed]
    first, last_in_window = window[0], window[-1]
    span = last_in_window["elapsed_s"] - first["elapsed_s"]
    peaks = []
    for i, end in enumerate(window):
        for begin in reversed(window[:i]):
            if end["elapsed_s"] - begin["elapsed_s"] >= 5:
                peaks.append(100 * (end["java_cpu_s"] - begin["java_cpu_s"])
                             / (end["elapsed_s"] - begin["elapsed_s"]))
                break
    jmx_path = run_dir / "jmx.csv"
    jmx = list(csv.DictReader(jmx_path.open())) if jmx_path.exists() else []
    collectors = sorted({k[:-6] for row in jmx[:1] for k in row if k.endswith("_count")})
    pre_stop = [r for r in jmx if r["stop_invoked"] == "0"]
    rates = []
    for a, b in zip(pre_stop, pre_stop[1:]):
        dt = (int(b["epoch_ms"]) - int(a["epoch_ms"])) / 1000
        if dt > 0:
            rates.append((int(b["distinct"]) - int(a["distinct"])) / dt)
    pauses = gc_pauses(Path(run_dir / "gc.log").read_text()) if (run_dir / "gc.log").exists() else []
    last = samples[-1]
    summary = {
        **metadata,
        "problems": problems,
        "java_tool_options": tool_options,
        "stop_seconds_target": args.stop_seconds,
        "stop_elapsed_s": round(stop_elapsed, 2) if stop_elapsed else None,
        "final_tlc": {k: v for k, v in final.items() if k != "progress_lines"},
        "tlc_progress_lines": final.get("progress_lines"),
        "banner": next((l for l in text.splitlines() if l.startswith("Running ")), None),
        "jmx_samples": len(jmx),
        "jmx_last_pre_stop": pre_stop[-1] if pre_stop else None,
        "jmx_distinct_per_s_mean": round(statistics.mean(rates), 1) if rates else None,
        "jmx_distinct_per_s_min": round(min(rates), 1) if rates else None,
        "jmx_distinct_per_s_max": round(max(rates), 1) if rates else None,
        "jmx_distinct_per_s_last10_mean": round(statistics.mean(rates[-10:]), 1) if rates else None,
        "jmx_gc_final": {c: {"count": int(jmx[-1][c + "_count"]), "ms": int(jmx[-1][c + "_ms"])}
                         for c in collectors} if jmx else None,
        "jmx_heap_used_peak_mib": round(max(int(r["heap_used"]) for r in jmx) / 2**20, 1) if jmx else None,
        "jmx_heap_committed_peak_mib": round(max(int(r["heap_committed"]) for r in jmx) / 2**20, 1) if jmx else None,
        "gc_log_pauses": len(pauses),
        "gc_log_pause_total_ms": round(sum(p for _, p in pauses), 1),
        "gc_log_pause_max_ms": max((p for _, p in pauses), default=None),
        "gc_log_full_pauses": sum(1 for kind, _ in pauses if kind == "Full"),
        "java_sample_count_window": len(window),
        "java_cpu_seconds_window": round(last_in_window["java_cpu_s"] - first["java_cpu_s"], 2),
        "java_avg_cpu_percent_window": round(
            100 * (last_in_window["java_cpu_s"] - first["java_cpu_s"]) / span, 1) if span else None,
        "java_peak_5s_cpu_percent_window": round(max(peaks), 1) if peaks else None,
        "java_cpu_seconds_total_observed": last["java_cpu_s"],
        "java_peak_rss_mib": round(max(r["java_rss_kib"] for r in samples) / 1024, 1),
        "java_peak_phys_footprint_mib": round(
            max(r["java_phys_footprint_kib"] for r in samples) / 1024, 1),
        "tree_peak_rss_mib": round(max(r["process_tree_rss_kib"] for r in samples) / 1024, 1),
        "scratch_at_stop_mib": round(last_in_window["scratch_allocated_kib"] / 1024, 1),
        "scratch_peak_mib": round(max(r["scratch_allocated_kib"] for r in samples) / 1024, 1),
        "java_disk_read_mib_last_observed": round((last["java_disk_read_bytes"] or 0) / 2**20, 1),
        "java_disk_written_mib_last_observed": round((last["java_disk_written_bytes"] or 0) / 2**20, 1),
        "java_pageins_last_observed": last["java_pageins"],
        "load1_mean_window": round(statistics.mean(r["load1"] for r in window), 2),
        "load1_max_window": max(r["load1"] for r in window),
        "min_system_free_percent": min(r["system_free_percent"] for r in samples),
        "max_swap_used_mib": max(r["swap_used_mib"] for r in samples),
        "swap_used_mib_before": before["swap_used_mib"],
        "swap_used_mib_after": after["swap_used_mib"],
    }
    (run_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    return summary


def result_row(summary):
    """Flatten one run summary into a benchmark-results.csv row."""
    banner = summary.get("banner") or ""
    memory = re.search(r"with (\d+MB heap and \d+MB offheap)", banner)
    gc = summary.get("jmx_gc_final") or {}
    young = next((v for k, v in gc.items() if "Scavenge" in k or "Young" in k), {})
    full = next((v for k, v in gc.items() if "MarkSweep" in k or "Old" in k), {})
    final = summary.get("final_tlc") or {}
    row = {key: summary.get(key) for key in RESULT_FIELDS}
    row.update(
        tlc_heap_offheap=memory.group(1) if memory else None,
        generated=final.get("generated"), distinct=final.get("distinct"),
        queued=final.get("queued"), depth=final.get("depth"),
        young_gc_count=young.get("count"), young_gc_ms=young.get("ms"),
        full_gc_count=full.get("count"), full_gc_ms=full.get("ms"),
        java_disk_read_mib=summary.get("java_disk_read_mib_last_observed"),
        java_disk_written_mib=summary.get("java_disk_written_mib_last_observed"),
        java_pageins=summary.get("java_pageins_last_observed"),
    )
    for field in ("git_dirty", "completed"):
        if row.get(field) is not None:
            row[field] = str(row[field]).lower()
    return row


def write_results(path, summaries):
    with path.open("w", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=RESULT_FIELDS, lineterminator="\n")
        writer.writeheader()
        for summary in summaries:
            writer.writerow(result_row(summary))


def positive_case(case):
    return case in MODEL.CASES and MODEL.CASES[case] is None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True,
                        help="evidence directory parent, outside the checkout")
    parser.add_argument("--heaps", default="512m,1024m,2048m,2048m,1024m,512m",
                        help="comma-separated -Xmx values, run in this order")
    parser.add_argument("--workers", default=str(MODEL.WORKERS),
                        help="comma-separated TLC worker counts paired with --heaps; "
                             "one value applies to every run")
    parser.add_argument("--case", default="Safety")
    parser.add_argument("--stop-seconds", type=float, default=60)
    parser.add_argument("--backstop-seconds", type=float, default=150)
    parser.add_argument("--pause-seconds", type=float, default=10)
    parser.add_argument("--sample-seconds", type=float, default=SAMPLE_INTERVAL)
    parser.add_argument("--min-disk-gib", type=float, default=30)
    parser.add_argument("--require-ac", action="store_true")
    parser.add_argument("--allow-dirty", action="store_true",
                        help="allow diagnostic runs whose source does not match a commit")
    parser.add_argument("--port", type=int, default=49783)
    parser.add_argument("--tuna", default=str(Path.home() / ".local/bin/tuna"))
    args = parser.parse_args()
    if sys.platform != "darwin":
        raise SystemExit("benchmark.py uses macOS process and memory tools")
    if not os.environ.get("TUNA_JOB_ID"):
        raise SystemExit("Benchmarks must run under a Tuna admission")
    if not positive_case(args.case):
        raise SystemExit(f"{args.case} is not a positive check.py case")
    if not all(math.isfinite(value) for value in (
        args.stop_seconds, args.backstop_seconds, args.pause_seconds,
        args.sample_seconds, args.min_disk_gib,
    )):
        raise SystemExit("Durations and the disk reserve must be finite")
    if args.stop_seconds <= 0 or args.backstop_seconds <= args.stop_seconds:
        raise SystemExit("--backstop-seconds must exceed --stop-seconds")
    if args.pause_seconds < 0 or args.sample_seconds <= 0 or args.min_disk_gib <= 0:
        raise SystemExit("Pause must be nonnegative; sampling and disk reserve must be positive")
    heaps = [heap.strip() for heap in args.heaps.split(",") if heap.strip()]
    if not heaps or any(not re.fullmatch(r"[1-9]\d*[mMgG]", heap) for heap in heaps):
        raise SystemExit("--heaps must contain positive JVM heap sizes such as 512m")
    workers = [value.strip() for value in args.workers.split(",") if value.strip()]
    if not workers or any(not re.fullmatch(r"[1-9]\d*", value) for value in workers):
        raise SystemExit("--workers must contain positive integers")
    plan = run_plan(heaps, [int(value) for value in workers])
    wrapper = shutil.which("tlc")
    if not wrapper:
        raise SystemExit("tlc is not on PATH; run inside nix develop")
    wrapper_text = Path(wrapper).read_text()
    java = tlc_java(wrapper_text)
    git_head, git_dirty = git_state()
    if git_dirty and not args.allow_dirty:
        raise SystemExit("Benchmark evidence requires a clean worktree; --allow-dirty is diagnostic only")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out = args.out.resolve() / f"tlc-benchmark-{args.case}-{stamp}"
    (out / "probe").mkdir(parents=True)
    subprocess.check_call([str(java.with_name("javac")), "-d", str(out / "probe"),
                           str(HERE / "BenchmarkProbe.java")])
    print(f"Evidence directory: {out}", flush=True)
    context = {
        "tuna_job_id": os.environ["TUNA_JOB_ID"],
        "case": args.case,
        "plan": [{"heap": heap, "workers": count} for heap, count in plan],
        "stop_seconds": args.stop_seconds,
        "backstop_seconds": args.backstop_seconds,
        "pause_between_runs_s": args.pause_seconds,
        "sample_seconds": args.sample_seconds,
        "min_disk_gib": args.min_disk_gib,
        "safety_stop_grace_seconds": SAFETY_STOP_GRACE_SECONDS,
        "require_ac": args.require_ac,
        "host": {
            "platform": platform.platform(),
            "machine": platform.machine(),
            "cpus": os.cpu_count(),
            "hw_model": subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "hw.model"], text=True).strip(),
            "memsize": int(subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "hw.memsize"], text=True)),
        },
        "tlc_wrapper": wrapper_text,
        "git_head": git_head,
        "git_dirty": git_dirty,
    }
    (out / "context.json").write_text(json.dumps(context, indent=2) + "\n")
    summaries = []
    for index, (heap, count) in enumerate(plan, 1):
        if index > 1:
            time.sleep(args.pause_seconds)
        current_head, current_dirty = git_state()
        if current_head != git_head or (not git_dirty and current_dirty):
            raise SystemExit("Worktree changed before the benchmark run")
        summary = run_one(args, out, index, heap, java, context, count)
        current_head, current_dirty = git_state()
        if current_head != git_head or (not git_dirty and current_dirty):
            summary["problems"].append("worktree changed during the benchmark run")
            (out / f"run{index}-{heap}" / "summary.json").write_text(
                json.dumps(summary, indent=2) + "\n"
            )
        summaries.append(summary)
        print(json.dumps({k: summary.get(k) for k in (
            "run", "heap", "workers", "problems", "stop_elapsed_s", "final_tlc",
            "java_avg_cpu_percent_window", "java_peak_rss_mib")}), flush=True)
        if summary["problems"]:
            break
    (out / "summary.json").write_text(json.dumps(summaries, indent=2) + "\n")
    write_results(out / "results.csv", summaries)
    failed = [s["run"] for s in summaries if s["problems"]]
    print(f"Completed {len(summaries)} runs; runs with problems: {failed}", flush=True)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
