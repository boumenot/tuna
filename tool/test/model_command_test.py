import importlib.util
from pathlib import Path
import tempfile
import unittest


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


if __name__ == "__main__":
    unittest.main()
