import contextlib
import csv
import importlib.util
import io
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "tuna_model_check", ROOT / "docs" / "model" / "check.py"
)
MODEL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODEL)
BENCHMARK_SPEC = importlib.util.spec_from_file_location(
    "tuna_model_benchmark", ROOT / "docs" / "model" / "benchmark.py"
)
BENCHMARK = importlib.util.module_from_spec(BENCHMARK_SPEC)
BENCHMARK_SPEC.loader.exec_module(BENCHMARK)


class ModelCommandTest(unittest.TestCase):
    def test_pinned_tlc_runs_safe_mutation_and_witness(self):
        with tempfile.TemporaryDirectory(prefix="tuna-model-test-") as logs:
            result = subprocess.run(
                [
                    sys.executable, str(ROOT / "docs" / "model" / "check.py"),
                    "StorageInitializationSafe", "StorageInitializationNoRetry",
                    "StorageInitializationRetryReached", "--timeout", "30",
                    "--logs", logs,
                ],
                cwd=ROOT,
                env=dict(os.environ, JAVA_TOOL_OPTIONS="-Xmx256m"),
                capture_output=True,
                text=True,
                timeout=90,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("StorageInitializationSafe: exit 0", result.stdout)
        self.assertIn("StorageInitializationNoRetry: exit 12", result.stdout)
        self.assertIn("StorageInitializationRetryReached: exit 12", result.stdout)

    def test_existing_unix_tlc_command_is_unchanged(self):
        self.assertEqual(MODEL.tlc_command(False, None), ["tlc"])

    def test_windows_uses_the_configured_jar_with_java(self):
        with tempfile.TemporaryDirectory(prefix="tuna model ") as temporary:
            jar = Path(temporary) / "tla2tools.jar"
            jar.touch()
            self.assertEqual(
                MODEL.tlc_command(True, str(jar)),
                ["java", "-cp", str(jar.resolve()), "tlc2.TLC"],
            )

    def test_windows_fails_if_the_jar_is_missing(self):
        with self.assertRaisesRegex(SystemExit, "TLA2TOOLS_JAR"):
            MODEL.tlc_command(True, None)
        with self.assertRaisesRegex(SystemExit, "TLA2TOOLS_JAR"):
            MODEL.tlc_command(True, "missing-tla2tools.jar")

    def test_windows_state_cleanup_retries_a_transient_lock(self):
        attempts = []

        def rmtree(path):
            attempts.append(path)
            if len(attempts) < 3:
                raise PermissionError(32, "being used by another process")

        with (
            patch.object(MODEL.shutil, "rmtree", side_effect=rmtree),
            patch.object(MODEL.time, "sleep") as sleep,
        ):
            MODEL.remove_state(Path("state"), windows=True)
        self.assertEqual(len(attempts), 3)
        self.assertEqual(sleep.call_count, 2)

    def test_state_cleanup_fails_if_the_lock_persists(self):
        for windows, expected_attempts in [(True, MODEL.CLEANUP_ATTEMPTS), (False, 1)]:
            with self.subTest(windows=windows):
                rmtree = patch.object(
                    MODEL.shutil, "rmtree", side_effect=PermissionError(32, "locked")
                )
                with rmtree as removal, patch.object(MODEL.time, "sleep"):
                    with self.assertRaises(PermissionError):
                        MODEL.remove_state(Path("state"), windows=windows)
                self.assertEqual(removal.call_count, expected_attempts)

    def test_state_cleanup_does_not_hide_a_missing_child(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            state.mkdir()
            missing = state / "missing.st"
            with patch.object(
                MODEL.shutil, "rmtree",
                side_effect=FileNotFoundError(2, "missing child", str(missing)),
            ):
                with self.assertRaises(FileNotFoundError):
                    MODEL.remove_state(state, windows=True)

    def test_state_cleanup_accepts_an_absent_root(self):
        with tempfile.TemporaryDirectory() as temporary:
            absent = Path(temporary) / "absent"
            MODEL.remove_state(absent, windows=True)
            with patch.object(
                MODEL.shutil, "rmtree",
                side_effect=FileNotFoundError(2, "missing root", absent),
            ):
                MODEL.remove_state(absent, windows=True)

    def test_coverage_can_be_requested_for_any_model_family(self):
        for case in [
            "BackfillScenarioSafety", "DescendantScanSafety", "RunnerFinishSafety"
        ]:
            for enabled in [False, True]:
                with self.subTest(case=case, enabled=enabled):
                    with tempfile.TemporaryDirectory() as temporary:
                        def run(command, **kwargs):
                            self.assertEqual("-coverage" in command, enabled)
                            kwargs["stdout"].write(
                                "Model checking completed. No error has been found.\n"
                            )
                            return SimpleNamespace(returncode=0)

                        argv = ["check.py", case, "--logs", temporary]
                        if enabled:
                            argv.append("--coverage")
                        with (
                            patch("sys.argv", argv),
                            patch.object(MODEL, "tlc_command", return_value=["tlc"]),
                            patch.object(MODEL.subprocess, "run", side_effect=run),
                            contextlib.redirect_stdout(io.StringIO()),
                        ):
                            MODEL.main()

    def test_temporal_counterexample_requires_expected_diagnostic_and_exit(self):
        for diagnostic, code, accepted in [
            ("Error: Temporal property AckWhileFinishBlocked was violated.", 13, True),
            ("Error: Temporal properties were violated.", 13, True),
            ("Error: Temporal property AnotherProperty was violated.", 13, False),
            ("Error: Temporal property AckWhileFinishBlocked was violated.", 0, False),
        ]:
            with self.subTest(diagnostic=diagnostic, code=code):
                with tempfile.TemporaryDirectory() as temporary:
                    def run(command, **kwargs):
                        kwargs["stdout"].write(diagnostic + "\n")
                        return SimpleNamespace(returncode=code)

                    with (
                        patch("sys.argv", ["check.py", "RunnerFinishBlocking", "--logs", temporary]),
                        patch.object(MODEL, "tlc_command", return_value=["tlc"]),
                        patch.object(MODEL.subprocess, "run", side_effect=run),
                        contextlib.redirect_stdout(io.StringIO()),
                    ):
                        if accepted:
                            MODEL.main()
                        else:
                            with self.assertRaisesRegex(SystemExit, "unexpected TLC outcome"):
                                MODEL.main()


class BenchmarkParserTest(unittest.TestCase):
    def test_final_tlc_reads_the_stopped_search_summary(self):
        log = (
            "TLC2 Version 2.19 of 08 August 2024 (rev: 5a47802)\n"
            "Progress(9) at 2026-12-01 04:27:05: 100 states generated\n"
            "Model checking completed. No error has been found.\n"
            "7,005,019 states generated, 1,316,084 distinct states found, "
            "748,196 states left on queue.\n"
            "The depth of the complete state graph search is 14.\n"
            "Finished in 01min 00s at (2026-12-01 04:28:02)\n"
        )
        final = BENCHMARK.final_tlc(log)
        self.assertEqual(
            (final["generated"], final["distinct"], final["queued"], final["depth"]),
            (7005019, 1316084, 748196, 14),
        )
        self.assertEqual(final["finished_in"], "01min 00s")
        self.assertEqual(final["tlc_version"], "2.19 rev 5a47802")
        self.assertEqual(len(final["progress_lines"]), 1)

    def test_final_tlc_has_no_counts_after_a_timeout_kill(self):
        final = BENCHMARK.final_tlc("Progress(9) at now: 100 states generated\n")
        self.assertNotIn("distinct", final)

    def test_gc_pauses_keep_kind_and_duration(self):
        log = (
            "[1.2s][info][gc] GC(0) Pause Young (Allocation Failure) 64M->9M(245M) 3.517ms\n"
            "[9.8s][info][gc] GC(7) Pause Full (Ergonomics) 400M->300M(490M) 48.250ms\n"
            "[9.9s][info][gc] Using Parallel\n"
        )
        self.assertEqual(
            BENCHMARK.gc_pauses(log), [("Young", 3.517), ("Full", 48.25)]
        )

    def test_tlc_java_follows_the_nix_wrapper(self):
        wrapper = 'exec "/nix/store/x-jdk/bin/java" -XX:+UseParallelGC -cp a tlc2.TLC "$@"'
        self.assertEqual(
            BENCHMARK.tlc_java(wrapper), Path("/nix/store/x-jdk/bin/java")
        )
        with self.assertRaisesRegex(SystemExit, "tlc wrapper"):
            BENCHMARK.tlc_java("exec java")

    def test_benchmark_results_identify_the_measured_run(self):
        summary = {
            "run": 1,
            "case": "Safety",
            "git_commit": "a" * 40,
            "tlc_version": "2.19 rev 5a47802",
            "heap": "1024m",
            "workers": 1,
            "fpmem": 0.05,
            "stop_elapsed_s": 60,
            "stop_reason": "deadline JMX stop",
            "completed": False,
            "final_tlc": {"generated": 30, "distinct": 20, "queued": 10, "depth": 3},
        }
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "results.csv"
            BENCHMARK.write_results(path, [summary])
            with path.open(newline="") as result_file:
                row = next(csv.DictReader(result_file))
        for field in (
            "case", "git_commit", "tlc_version", "heap", "workers", "fpmem",
            "stop_elapsed_s", "stop_reason",
        ):
            self.assertEqual(row[field], str(summary[field]))
        self.assertEqual(row["completed"], "false")
        for field in ("generated", "distinct", "queued", "depth"):
            self.assertEqual(row[field], str(summary["final_tlc"][field]))

    def test_resource_guards_stop_on_low_disk_critical_memory_or_lost_power(self):
        check = BENCHMARK.safety_stop_reason
        self.assertIsNone(check(30, 30, 2, True, True))
        self.assertEqual(check(29, 30, 0, False, None), "low disk space")
        self.assertEqual(check(30, 30, 3, False, None), "critical memory pressure")
        self.assertEqual(check(30, 30, 4, False, None), "critical memory pressure")
        self.assertEqual(check(30, 30, 0, True, False), "AC power unavailable")
        self.assertEqual(check(30, 30, 0, True, None), "AC power unavailable")
        with self.assertRaises(ValueError):
            check(30, 30, 5, False, None)

    @unittest.skipUnless(os.name == "posix", "process groups are Unix-only")
    def test_safety_stop_escalates_when_probe_does_not_stop_tlc(self):
        readings = iter([0, 3])

        def memory_snapshot():
            return {
                "pressure_level": next(readings, 3),
                "system_free_percent": 20,
                "swap_used_mib": 0,
            }

        spawn = subprocess.Popen

        def start_child(*_args, **kwargs):
            return spawn([sys.executable, "-c", "import time; time.sleep(30)"], **kwargs)

        args = SimpleNamespace(
            case="Safety", backstop_seconds=3, tuna="", port=49783,
            min_disk_gib=1, require_ac=False, sample_seconds=0.05, stop_seconds=2,
        )
        context = {"git_head": None, "git_dirty": False, "tuna_job_id": None}
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            with (
                patch.object(BENCHMARK, "SAFETY_STOP_GRACE_SECONDS", 0.25, create=True),
                patch.object(BENCHMARK, "host_conditions", return_value={}),
                patch.object(BENCHMARK, "memory_snapshot", side_effect=memory_snapshot),
                patch.object(BENCHMARK, "process_table", return_value=[]),
                patch.object(BENCHMARK, "disk_allocated_kib", return_value=0),
                patch.object(BENCHMARK.shutil, "disk_usage", return_value=SimpleNamespace(free=2**40)),
                patch.object(BENCHMARK.subprocess, "Popen", side_effect=start_child),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                summary = BENCHMARK.run_one(args, out, 1, "512m", Path("/unused"), context)
            run = out / "run1-512m"
            self.assertTrue((run / "safety-backstop.txt").exists())
            self.assertFalse((run / "wall-backstop.txt").exists())
            self.assertEqual(summary["stop_reason"], "safety: critical memory pressure")
            self.assertIn("safety backstop terminated the TLC process group", summary["problems"])

    def test_disconnected_probe_restarts_but_not_after_a_successful_stop(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = Path(temporary) / "probe.log"
            log.write_text("stop_not_invoked\n")
            self.assertTrue(BENCHMARK.probe_needs_restart(None, log))
            self.assertFalse(BENCHMARK.probe_needs_restart(
                SimpleNamespace(poll=lambda: None), log
            ))
            self.assertTrue(BENCHMARK.probe_needs_restart(
                SimpleNamespace(poll=lambda: 1), log
            ))
            log.write_text("stop_not_invoked\nstop_invoked\n")
            self.assertFalse(BENCHMARK.probe_needs_restart(
                SimpleNamespace(poll=lambda: 0), log
            ))

    @unittest.skipUnless(os.name == "posix", "process groups are Unix-only")
    def test_backstop_terminates_only_the_owned_process_group(self):
        process = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"],
            start_new_session=True,
        )
        try:
            BENCHMARK.terminate_run_group(process)
            self.assertIsNotNone(process.poll())
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)

    @unittest.skipUnless(os.name == "posix", "process groups are Unix-only")
    def test_sigterm_cleans_up_the_owned_process_group(self):
        helper = """
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace

root, out = Path(sys.argv[1]), Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("benchmark", root / "docs/model/benchmark.py")
benchmark = importlib.util.module_from_spec(spec)
spec.loader.exec_module(benchmark)
benchmark.host_conditions = lambda *_: {}
benchmark.memory_snapshot = lambda: {
    "pressure_level": 0, "system_free_percent": 100, "swap_used_mib": 0,
}
benchmark.disk_allocated_kib = lambda _: 0
benchmark.shutil.disk_usage = lambda _: SimpleNamespace(free=2**40)
spawn = subprocess.Popen
child = None
def start_child(*args, **kwargs):
    global child
    child = spawn([sys.executable, "-c", "import time; time.sleep(60)",
                   f"tuna-benchmark-test-{os.getpid()}"], **kwargs)
    return child
def process_table():
    print(f"ready {child.pid}", flush=True)
    return []
benchmark.subprocess.Popen = start_child
benchmark.process_table = process_table
args = SimpleNamespace(case="Safety", backstop_seconds=90, tuna="", port=49783,
                       min_disk_gib=1, require_ac=False, sample_seconds=1,
                       stop_seconds=60)
benchmark.run_one(args, out, 1, "512m", Path("/unused"), {})
"""
        child_pid = None
        with tempfile.TemporaryDirectory() as temporary:
            process = subprocess.Popen(
                [sys.executable, "-c", helper, str(ROOT), temporary],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                ready, _, _ = select.select([process.stdout], [], [], 10)
                self.assertTrue(ready, "benchmark did not start its child")
                line = process.stdout.readline()
                self.assertTrue(line.startswith("ready "), line)
                child_pid = int(line.split()[1])
                process.terminate()
                _, stderr = process.communicate(timeout=10)
                with self.assertRaises(ProcessLookupError):
                    os.kill(child_pid, 0)
                child_pid = None
                self.assertEqual(process.returncode, 128 + signal.SIGTERM, stderr)
            finally:
                if child_pid is not None:
                    command = subprocess.run(
                        ["/bin/ps", "-o", "command=", "-p", str(child_pid)],
                        capture_output=True, text=True, check=False,
                    )
                    if f"tuna-benchmark-test-{process.pid}" in command.stdout:
                        try:
                            os.kill(child_pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=10)


if __name__ == "__main__":
    unittest.main()
