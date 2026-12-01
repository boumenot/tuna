import contextlib
import importlib.util
import io
from pathlib import Path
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


class ModelCommandTest(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
