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
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import sys
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SAMPLE_INTERVAL = 1.0
DISK_INTERVAL = 2.0
MEMORY_INTERVAL = 5.0

RESULT_FIELDS = [
    "run", "heap", "tlc_heap_offheap", "stop_elapsed_s", "generated", "distinct",
    "queued", "depth", "jmx_distinct_per_s_mean", "jmx_distinct_per_s_last10_mean",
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
        ["/bin/ps", "-axo", "pid=,ppid=,%cpu=,rss=,time=,command="], text=True
    )
    rows = []
    for line in text.splitlines():
        pid, ppid, pcpu, rss, cpu_time, command = line.strip().split(None, 5)
        rows.append({
            "pid": int(pid), "ppid": int(ppid), "pcpu": float(pcpu),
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
    pressure = subprocess.check_output(["/usr/bin/memory_pressure"], text=True)
    swap = subprocess.check_output(["/usr/sbin/sysctl", "vm.swapusage"], text=True)
    free = re.search(r"System-wide memory free percentage:\s*(\d+)%", pressure)
    used = re.search(r"\bused\s*=\s*([\d.]+)([KMG])", swap)
    if not free or not used:
        raise RuntimeError("Could not parse macOS memory pressure or swap usage")
    factors = {"K": 1 / 1024, "M": 1, "G": 1024}
    return {
        "system_free_percent": int(free.group(1)),
        "swap_used_mib": float(used.group(1)) * factors[used.group(2)],
        "memory_pressure_raw": pressure,
        "swap_raw": swap.strip(),
    }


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
    return int(subprocess.check_output(["/usr/bin/du", "-sk", str(path)], text=True).split()[0])


def jvm_identity(pid):
    def ps(field):
        return subprocess.check_output(
            ["/bin/ps", "-o", f"{field}=", "-p", str(pid)], text=True
        ).strip()
    executable = ps("comm")
    real = os.path.realpath(executable)
    flags = ps("flags")
    return {
        "pid": pid,
        "executable": executable,
        "realpath": real,
        "command": ps("command"),
        "file": subprocess.check_output(["/usr/bin/file", real], text=True).strip(),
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


def run_one(args, out, index, heap, java):
    run_dir = out / f"run{index}-{heap}"
    run_dir.mkdir()
    scratch = run_dir / "tmp"
    scratch.mkdir()
    logs = run_dir / "logs"
    gc_log = run_dir / "gc.log"
    command = [sys.executable, str(HERE / "check.py"), args.case,
               "--timeout", str(args.backstop_seconds), "--logs", str(logs)]
    tool_options = f"-Xmx{heap} -Xlog:gc:file={gc_log}:uptime,level,tags"
    env = dict(os.environ, JAVA_TOOL_OPTIONS=tool_options, TMPDIR=str(scratch))
    probe_env = {k: v for k, v in os.environ.items() if k != "JAVA_TOOL_OPTIONS"}
    (run_dir / "conditions-before.json").write_text(
        json.dumps(host_conditions(args.tuna, args.port), indent=2) + "\n")
    before = memory_snapshot()
    samples, identity, probe = [], {}, None
    fields = ["elapsed_s", "java_pid", "java_cpu_s", "java_pcpu", "java_rss_kib",
              "java_phys_footprint_kib", "java_disk_read_bytes", "java_disk_written_bytes",
              "java_pageins", "process_tree_rss_kib", "all_processes_pcpu", "load1",
              "scratch_allocated_kib", "system_free_percent", "swap_used_mib"]
    last_disk, last_memory, next_disk, next_memory = None, before, 0.0, 0.0
    with (run_dir / "wrapper.log").open("w") as stdout, \
            (run_dir / "samples.csv").open("w", newline="") as output, \
            (run_dir / "probe.log").open("w") as probe_out:
        writer = csv.DictWriter(output, fieldnames=fields)
        writer.writeheader()
        launch_epoch = time.time()
        start = time.monotonic()
        proc = subprocess.Popen(command, cwd=ROOT, env=env, stdout=stdout,
                                stderr=subprocess.STDOUT)
        try:
            while proc.poll() is None:
                elapsed = time.monotonic() - start
                rows = process_table()
                tree = descendants(rows, proc.pid)
                tlc = [r for r in tree if r["command"].split(None, 1)[0].endswith("/java")
                       and "tlc2.TLC" in r["command"]]
                if len(tlc) > 1:
                    raise RuntimeError("multiple TLC JVMs found")
                if tlc and not identity:
                    identity.update(jvm_identity(tlc[0]["pid"]))
                    (run_dir / "jvm-identity.json").write_text(
                        json.dumps(identity, indent=2) + "\n")
                    probe = subprocess.Popen(
                        [str(java), "-cp", str(out / "probe"), "BenchmarkProbe",
                         str(tlc[0]["pid"]),
                         str(int((launch_epoch + args.stop_seconds) * 1000)),
                         str(run_dir / "jmx.csv"), "1000"],
                        env=probe_env, stdout=probe_out, stderr=subprocess.STDOUT)
                if elapsed >= next_disk:
                    last_disk = disk_allocated_kib(scratch)
                    next_disk = elapsed + DISK_INTERVAL
                if elapsed >= next_memory:
                    last_memory = memory_snapshot()
                    next_memory = elapsed + MEMORY_INTERVAL
                if tlc:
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
                remaining = SAMPLE_INTERVAL - (time.monotonic() - start - elapsed)
                if remaining > 0:
                    time.sleep(remaining)
        finally:
            # Do not abandon an admitted child if sampling fails.
            if proc.poll() is None:
                proc.wait()
            if probe is not None:
                try:
                    probe.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    probe.terminate()
                    probe.wait()
        wall_s = time.monotonic() - start
    after = memory_snapshot()
    (run_dir / "memory-before.json").write_text(json.dumps(before, indent=2) + "\n")
    (run_dir / "memory-after.json").write_text(json.dumps(after, indent=2) + "\n")
    (run_dir / "conditions-after.json").write_text(
        json.dumps(host_conditions(args.tuna, args.port), indent=2) + "\n")
    shutil.rmtree(scratch)
    return summarize(run_dir, index, heap, args, launch_epoch, wall_s, proc.returncode,
                     samples, before, after, tool_options)


def summarize(run_dir, index, heap, args, launch_epoch, wall_s, exit_code,
              samples, before, after, tool_options):
    wrapper = (run_dir / "wrapper.log").read_text()
    probe_text = (run_dir / "probe.log").read_text()
    log = run_dir / "logs" / f"{args.case}.log"
    text = log.read_text() if log.exists() else ""
    problems = []
    if exit_code != 0 or f"{args.case}: exit 0" not in wrapper:
        problems.append(f"wrapper exit {exit_code}: {wrapper[-400:]}")
    if "exceeded" in wrapper:
        problems.append("backstop timeout fired")
    if "stop_invoked" not in probe_text.split():
        problems.append(f"probe did not invoke stop: {probe_text[-400:]}")
    final = final_tlc(text)
    if "distinct" not in final:
        problems.append("no final TLC state counts")
    if not samples:
        problems.append("no JVM samples")
        summary = {"run": index, "heap": heap, "problems": problems}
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
        "run": index,
        "heap": heap,
        "problems": problems,
        "java_tool_options": tool_options,
        "stop_seconds_target": args.stop_seconds,
        "stop_elapsed_s": round(stop_elapsed, 2) if stop_elapsed else None,
        "harness_wall_seconds": round(wall_s, 2),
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
    return row


def write_results(path, summaries):
    with path.open("w", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=RESULT_FIELDS, lineterminator="\n")
        writer.writeheader()
        for summary in summaries:
            writer.writerow(result_row(summary))


def positive_case(case):
    spec = importlib.util.spec_from_file_location("tuna_model_check", HERE / "check.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return case in module.CASES and module.CASES[case] is None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True,
                        help="evidence directory parent, outside the checkout")
    parser.add_argument("--heaps", default="512m,1024m,2048m,2048m,1024m,512m",
                        help="comma-separated -Xmx values, run in this order")
    parser.add_argument("--case", default="Safety")
    parser.add_argument("--stop-seconds", type=float, default=60)
    parser.add_argument("--backstop-seconds", type=float, default=150)
    parser.add_argument("--pause-seconds", type=float, default=10)
    parser.add_argument("--port", type=int, default=49783)
    parser.add_argument("--tuna", default=str(Path.home() / ".local/bin/tuna"))
    args = parser.parse_args()
    if sys.platform != "darwin":
        raise SystemExit("benchmark.py uses macOS process and memory tools")
    if not os.environ.get("TUNA_JOB_ID"):
        raise SystemExit("Benchmarks must run under a Tuna admission")
    if not positive_case(args.case):
        raise SystemExit(f"{args.case} is not a positive check.py case")
    if args.backstop_seconds <= args.stop_seconds:
        raise SystemExit("--backstop-seconds must exceed --stop-seconds")
    heaps = [heap.strip() for heap in args.heaps.split(",") if heap.strip()]
    wrapper = shutil.which("tlc")
    if not wrapper:
        raise SystemExit("tlc is not on PATH; run inside nix develop")
    wrapper_text = Path(wrapper).read_text()
    java = tlc_java(wrapper_text)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out = args.out.resolve() / f"tlc-benchmark-{args.case}-{stamp}"
    (out / "probe").mkdir(parents=True)
    subprocess.check_call([str(java.with_name("javac")), "-d", str(out / "probe"),
                           str(HERE / "BenchmarkProbe.java")])
    print(f"Evidence directory: {out}", flush=True)
    context = {
        "tuna_job_id": os.environ["TUNA_JOB_ID"],
        "case": args.case,
        "plan": heaps,
        "stop_seconds": args.stop_seconds,
        "backstop_seconds": args.backstop_seconds,
        "pause_between_runs_s": args.pause_seconds,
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
        "git_head": subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
    }
    (out / "context.json").write_text(json.dumps(context, indent=2) + "\n")
    summaries = []
    for index, heap in enumerate(heaps, 1):
        if index > 1:
            time.sleep(args.pause_seconds)
        summary = run_one(args, out, index, heap, java)
        summaries.append(summary)
        print(json.dumps({k: summary.get(k) for k in (
            "run", "heap", "problems", "stop_elapsed_s", "final_tlc",
            "java_avg_cpu_percent_window", "java_peak_rss_mib")}), flush=True)
    (out / "summary.json").write_text(json.dumps(summaries, indent=2) + "\n")
    write_results(out / "results.csv", summaries)
    failed = [s["run"] for s in summaries if s["problems"]]
    print(f"Completed {len(summaries)} runs; runs with problems: {failed}", flush=True)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
