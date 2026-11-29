import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "check-host-toolchain.sh"


class HostToolchainTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.bin = Path(self.temporary.name)
        self.environment = {
            **os.environ,
            "PATH": str(self.bin),
            "GOTOOLCHAIN": "auto",
            "CGO_ENABLED": "1",
            "CC": "cc",
        }
        self.write_tool("dirname", 'printf "%s\\n" "${1%/*}"')
        # Models Go: default CC is gcc; cgo is disabled when CC is not found.
        self.write_tool(
            "go",
            '[ "$GOTOOLCHAIN" = local ] || exit 99\n'
            '[ "$1" = -C ] || exit 98\n'
            'if [ "$3" = env ] && [ "$4" = CGO_ENABLED ] && [ "$5" = CC ]; then\n'
            '  cc="${CC:-gcc}"\n'
            '  if [ -n "$CGO_ENABLED" ]; then cgo="$CGO_ENABLED"\n'
            '  elif command -v "${cc%% *}" >/dev/null; then cgo=1\n'
            "  else cgo=0; fi\n"
            '  printf "%s\\n%s\\n" "$cgo" "$cc"; exit 0\n'
            "fi\n"
            '[ "$3" = list ] && [ "$4" = -m ] || exit 98\n'
            'printf "boumenot/tuna\\n"',
        )

    def write_tool(self, name, contents):
        tool = self.bin / name
        tool.write_text("#!/bin/bash\n" + contents + "\n")
        tool.chmod(0o755)

    def check(self, *arguments):
        return subprocess.run(
            ["/bin/bash", str(SCRIPT), *arguments],
            env=self.environment,
            capture_output=True,
            text=True,
        )

    def test_checks_module_with_local_go(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_old_go_failure_is_not_hidden(self):
        self.write_tool("go", 'echo "go.mod requires go >= 1.27.3" >&2; exit 1')
        result = self.check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("go.mod requires go >= 1.27.3", result.stderr)
        self.assertIn("GOTOOLCHAIN=local", result.stderr)

    def test_missing_go_has_clear_diagnostic(self):
        (self.bin / "go").unlink()
        result = self.check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Host Go is missing", result.stderr)

    def test_race_requires_host_compiler(self):
        result = self.check("--race")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Host C compiler", result.stderr)

    def test_race_accepts_working_compiler(self):
        self.write_tool("cc", '[ "$1" = --version ] || exit 97')
        result = self.check("--race")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_broken_compiler_failure_is_not_hidden(self):
        self.write_tool("cc", 'echo "compiler failed" >&2; exit 1')
        result = self.check("--race")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("compiler failed", result.stderr)
        self.assertIn("Host C compiler", result.stderr)

    def test_race_refuses_disabled_cgo(self):
        self.write_tool("cc", "exit 0")
        self.environment["CGO_ENABLED"] = "0"
        result = self.check("--race")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CGO_ENABLED=1", result.stderr)

    def test_race_uses_go_default_compiler_not_cc(self):
        self.write_tool("cc", "exit 0")
        del self.environment["CC"]
        del self.environment["CGO_ENABLED"]
        result = self.check("--race")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CC 'gcc'", result.stderr)

    def test_race_accepts_go_default_compiler(self):
        self.write_tool("gcc", '[ "$1" = --version ] || exit 97')
        del self.environment["CC"]
        del self.environment["CGO_ENABLED"]
        result = self.check("--race")
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
