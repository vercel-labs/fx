"""Checks scripts/zig-imports.sh, which finds Zig imports for the module
boundary checks: it reads each file name only as data, finds every import
form Zig accepts, and fails when it cannot read a file."""

from __future__ import annotations

import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HELPER = ROOT / "scripts" / "zig-imports.sh"
COMPACTOR_CHECK = ROOT / "scripts" / "check-compactor-boundary.sh"
HOSTILE = "src/;touch pwned_marker|"


def git(cwd: pathlib.Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)


class ZigImportsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.repo = pathlib.Path(self.temp.name)
        git(self.repo, "init", "-q")
        (self.repo / "scripts").mkdir()
        shutil.copy(HELPER, self.repo / "scripts" / "zig-imports.sh")
        (self.repo / "src").mkdir()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write(self, path: str, text: str) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(text.encode())

    def imports(self, *arguments: str, function: str = "zig_imports_in") -> subprocess.CompletedProcess[str]:
        # The file names reach bash as arguments, never as script text.
        script = f'set -euo pipefail; source scripts/zig-imports.sh; {function} "$@"'
        return subprocess.run(["bash", "-c", script, "bash", *arguments], cwd=self.repo, capture_output=True, text=True)

    def test_a_file_name_never_runs_as_a_command(self) -> None:
        # Perl's two-argument open, which -n and <> use, runs a name that
        # ends in | through the shell.
        self.write(HOSTILE, 'const std = @import("std");\n')
        result = self.imports("--untracked", "--", "src", function="zig_imports")
        self.assertFalse((self.repo / "pwned_marker").exists(), result.stderr)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f'{HOSTILE}:1:@import("std")\n', result.stdout)

    def test_names_that_two_argument_open_reads_another_way(self) -> None:
        for name in ("src/-", "src/ <x.zig", "src/>x.zig", "src/x.zig ", "src/|echo hi"):
            with self.subTest(name):
                self.write(name, 'const a = @import("a.zig");\n')
                result = self.imports(name)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(f'{name}:1:@import("a.zig")\n', result.stdout)

    def test_a_file_it_cannot_read_fails(self) -> None:
        result = self.imports("src/missing.zig")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("src/missing.zig", result.stderr)

    def test_every_form_zig_accepts_is_found_on_its_line(self) -> None:
        self.write(
            "src/forms.zig",
            "\n".join(
                (
                    'const a = @import("a.zig");',
                    'const b = @import ("b.zig");',
                    "const c = @import",
                    '    ("c.zig");',
                    "const d = @import // note",
                    '    ("d.zig");',
                    "const e = @import(",
                    '    "e.zig",',
                    ");",
                    'const f = @import("f.zig");\r',
                    'const g = @import_other("g.zig");',
                    "// see @import",
                    '// ("not_an_import.zig")',
                    'const h = @import("h.zig"); const i = @import("i.zig");',
                    'const j = @import("j.zig") // at the end',
                )
            ),
        )
        self.write("src/empty.zig", "")
        result = self.imports("src/forms.zig", "src/empty.zig")
        self.assertEqual(0, result.returncode, result.stderr)
        found = [line.split(":", 2)[1:] for line in result.stdout.splitlines()]
        self.assertEqual(
            [
                ["1", '@import("a.zig")'],
                ["2", '@import("b.zig")'],
                ["3", '@import("c.zig")'],
                ["5", '@import("d.zig")'],
                ["7", '@import("e.zig")'],
                ["10", '@import("f.zig")'],
                ["14", '@import("h.zig")'],
                ["14", '@import("i.zig")'],
                ["15", '@import("j.zig")'],
            ],
            found,
        )

    def test_a_boundary_check_finds_a_split_import_and_runs_no_file_name(self) -> None:
        shutil.copy(COMPACTOR_CHECK, self.repo / "scripts" / "check-compactor-boundary.sh")
        self.write("src/core/compactor/compactor.zig", "pub fn run() void {}\n")
        self.write("src/core/compactor/checkpoint.zig", "pub fn save() void {}\n")
        self.write(HOSTILE, 'const std = @import("std");\n')
        self.write("src/app.zig", 'const inner = @import // note\n    ("core/compactor/checkpoint.zig");\n')
        git(self.repo, "add", "-A")
        result = subprocess.run(
            ["bash", "scripts/check-compactor-boundary.sh"], cwd=self.repo, capture_output=True, text=True
        )
        self.assertFalse((self.repo / "pwned_marker").exists(), result.stderr)
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn('src/app.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)


if __name__ == "__main__":
    unittest.main()
