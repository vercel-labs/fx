"""Tests for scripts/check-public-surface.sh on small git repositories."""

from __future__ import annotations

import io
import os
import pathlib
import shlex
import subprocess
import tarfile
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "check-public-surface.sh"
CAPTURE = "tests/e2e/fixtures/fx-render-bug-20260510-075848.tar.gz"

# Built at run time, so this file holds no path or team id that the script itself would reject.
PERSONAL_PATH = "/Users/" + "someone/"
REAL_TEAM_ID = "team_" + "AbCdEfGhIjKlMnOpQrStUvWx"
ZERO_TEAM_ID = "team_" + "0" * 24
# Allowed only inside the render fixture archive, so it is built at run time too.
ARCHIVE_GUEST_PATH = "/Users/" + "guest/"
# History notes the script rejects in the code folders, built at run time for the same reason.
TICKET_ID = "FXC" + "-1234"
REVIEW_NOTE = "From #" + "1234's deep" + " review"
FINDING_ID = "vercel-labs/fx/" + "89"
LOWER_TICKET_ID = "fx" + "c2158"
BARE_TICKET_ID = "FX" + "C2245"
PR_REF = "#" + "4922"
SPACE = " "


def utf8_locale() -> str:
    """A UTF-8 locale this machine has: CI runs with C.UTF-8, and macOS has en_US.UTF-8."""
    names = subprocess.run(["locale", "-a"], capture_output=True, text=True).stdout.split()
    for name in ("C.UTF-8", "C.utf8", "en_US.UTF-8", "en_US.utf8"):
        if name in names:
            return name
    raise unittest.SkipTest("no UTF-8 locale")


class CheckPublicSurfaceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": self.temp.name,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "LC_ALL": "C",
        }
        subprocess.run(["git", "init", "-q"], cwd=self.root, env=self.env, check=True)
        self.write("README.md", b"fx\n")
        self.archive({"final-grid.txt": b"sanitized-v1\n"})

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write(self, path: str, content: bytes) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)

    def archive(self, files: dict[str, bytes]) -> None:
        """Writes the render fixture archive with root owners, as the real one has."""
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
            for name, content in files.items():
                info = tarfile.TarInfo(f"fx-render-bug-20260510-075848/{name}")
                info.size = len(content)
                info.uid = info.gid = 0
                info.uname = info.gname = "root"
                tar.addfile(info, io.BytesIO(content))
        self.write(CAPTURE, buffer.getvalue())

    def check(self, shell: str = "bash", **env: str) -> tuple[int, str]:
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            [shell, str(SCRIPT_PATH)],
            cwd=self.root,
            env={**self.env, **env},
            capture_output=True,
        )
        return result.returncode, (result.stdout + result.stderr).decode("utf-8", "replace")

    def test_allowed_paths_and_the_zero_team_id_pass_in_text_binary_and_the_archive(self) -> None:
        self.write("notes.md", f"/Users/example/ and /Users/<you>/ and {ZERO_TEAM_ID}\n".encode())
        self.write("corpus/input", b"\x00\x01 /Users/tester/ \xff\n")
        self.archive({"final-grid.txt": f"sanitized-v1 {ARCHIVE_GUEST_PATH}\n".encode(), "bug.fxtape": b"\x00/Users/me/\x00\n"})
        code, output = self.check()
        self.assertEqual(0, code, output)

    def test_a_personal_path_on_the_same_line_as_an_allowed_one_fails(self) -> None:
        self.write("notes.md", f"see /Users/example/ or {PERSONAL_PATH}\n".encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(f"notes.md:1:{PERSONAL_PATH}", output)

    def test_a_personal_path_in_a_binary_file_next_to_an_allowed_one_fails(self) -> None:
        self.write("corpus/input", b"\x00\x01/Users/example/ " + PERSONAL_PATH.encode() + b"\xff\n")
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(PERSONAL_PATH, output)

    def test_a_real_team_id_on_the_same_line_as_the_zero_one_fails(self) -> None:
        self.write("config.json", f'{{"a": "{ZERO_TEAM_ID}", "b": "{REAL_TEAM_ID}"}}\n'.encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(f"config.json:1:{REAL_TEAM_ID}", output)

    def test_a_personal_path_on_the_same_line_as_an_allowed_one_in_the_archive_fails(self) -> None:
        self.archive({"final-grid.txt": f"sanitized-v1 {ARCHIVE_GUEST_PATH} {PERSONAL_PATH}\n".encode()})
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(PERSONAL_PATH, output)

    def test_a_personal_path_in_a_binary_file_of_the_archive_fails(self) -> None:
        self.archive({"final-grid.txt": b"sanitized-v1\n", "bug.fxtape": b"\x00\x1b[2J" + PERSONAL_PATH.encode() + b"\x00\n"})
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(PERSONAL_PATH, output)


    def test_a_personal_path_right_after_an_allowed_one_fails(self) -> None:
        self.write("notes.md", ("see /Users/example" + PERSONAL_PATH + "\n").encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn("notes.md:1:" + PERSONAL_PATH[1:], output)

    def test_a_personal_path_right_after_an_allowed_one_in_the_archive_fails(self) -> None:
        self.archive({"final-grid.txt": ("sanitized-v1 " + ARCHIVE_GUEST_PATH[:-1] + PERSONAL_PATH + "\n").encode()})
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(PERSONAL_PATH[1:], output)

    def test_a_personal_path_in_a_binary_file_fails_in_a_utf8_locale_too(self) -> None:
        self.write("corpus/input", b"\x00\x01/Users/example/ " + PERSONAL_PATH.encode() + b" \xff\n")
        code, output = self.check(LC_ALL=utf8_locale())
        self.assertEqual(1, code, output)
        self.assertIn(PERSONAL_PATH, output)

    def test_a_user_name_with_a_byte_that_is_not_utf8_fails_in_a_utf8_locale_too(self) -> None:
        self.write("corpus/input", b"\x00/Users/" + b"al\xffice/\n")
        code, output = self.check(LC_ALL=utf8_locale())
        self.assertEqual(1, code, output)
        self.assertIn("corpus/input:1:/Users/al", output)

    def test_a_ticket_id_in_a_code_comment_fails(self) -> None:
        self.write("src/a.zig", f"// Keeps the row ({TICKET_ID}).\n".encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(f"src/a.zig:1:// Keeps the row ({TICKET_ID}).", output)

    def test_a_review_note_in_a_test_name_fails(self) -> None:
        self.write("tests/e2e/a.test.ts", f'test("{REVIEW_NOTE}: a row stays", () => {{}});\n'.encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(f'tests/e2e/a.test.ts:1:test("{REVIEW_NOTE}', output)

    def test_a_security_finding_id_in_a_script_comment_fails(self) -> None:
        self.write("scripts/a.py", f"# The scan stays bounded ({FINDING_ID}).\n".encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(f"scripts/a.py:1:# The scan stays bounded ({FINDING_ID}).", output)

    def test_a_ticket_id_in_any_case_and_without_its_dash_fails(self) -> None:
        self.write("src/a.zig", f'const call = toolCall("{LOWER_TICKET_ID}-o1", "write_file", args);\n'.encode())
        self.write("tests/e2e/a.test.ts", f'finalText("{BARE_TICKET_ID}_ACP_DONE");\n'.encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn(f"src/a.zig:1:const call = toolCall(\"{LOWER_TICKET_ID}-o1\"", output)
        self.assertIn(f'tests/e2e/a.test.ts:1:finalText("{BARE_TICKET_ID}_ACP_DONE");', output)

    def test_a_pull_request_number_in_a_comment_fails(self) -> None:
        self.write("tests/tla/a.cfg", f"\\* Planted bug, fx in {PR_REF}: a stop latches the next turn.\n".encode())
        self.write("tests/tla/A.tla", f"(*   counted   fx in {PR_REF}: a stop latches   *)\n".encode())
        self.write("scripts/a.py", f"x = 1\n    # The gate of {PR_REF}: the triggers.\n".encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        for shown in ("tests/tla/a.cfg:1:", "tests/tla/A.tla:1:", "scripts/a.py:2:"):
            self.assertIn(shown, output)

    def test_upper_case_notes_and_every_comment_form_fail(self) -> None:
        self.write("src/a.zig", f"// From the DEEP{SPACE}REVIEW and the SHIP{SPACE}GATE.\n".encode())
        self.write("src/b.zig", f"const a = 1;// keeps it {PR_REF}\n".encode())
        self.write("src/c.c", f"/* keeps it {PR_REF} */\n".encode())
        self.write("tests/d.ts", f"/**\n * keeps it {PR_REF}\n */\n// see FX{PR_REF}\n".encode())
        self.write("tests/e.html", f"<!-- keeps it {PR_REF} -->\n".encode())
        self.write("tests/f/CONTEXT.md", f"The matcher from {PR_REF}.\n".encode())
        code, output = self.check()
        self.assertEqual(1, code, output)
        for shown in ("src/a.zig:1:", "src/b.zig:1:", "src/c.c:1:", "tests/d.ts:2:", "tests/d.ts:4:", "tests/e.html:1:", "tests/f/CONTEXT.md:1:"):
            self.assertIn(shown, output)

    def test_colors_upstream_issues_written_ordinals_and_numbers_in_strings_pass(self) -> None:
        self.write(
            "src/a.zig",
            b"// Flipping to light reads pair-light (#445566), not #DDEEFF.\n"
            b"// See ziglang/zig#19876; the 100th event ends it.\n"
            b"// A deep reviewer and a ship gated release are words, not stages.\n"
            b'.{ .input = "Opened PR #536 end", .shown = "PR #536" },\n',
        )
        self.write("tests/f/NOTES.md", b"# Colors\n\nThe theme uses #445566 and https://example.com/#1234.\n")
        code, output = self.check()
        self.assertEqual(0, code, output)

    def test_a_failed_scan_fails_the_check(self) -> None:
        # A git that fails only the history scan, as a broken pattern or
        # pathspec would; the check must not read that as no match.
        bin_dir = self.root / "fake-bin"
        bin_dir.mkdir()
        real_git = subprocess.run(["sh", "-c", "command -v git"], capture_output=True, text=True, check=True).stdout.strip()
        fake = bin_dir / "git"
        fake.write_text(
            "#!/bin/sh\n"
            'case "$*" in *"[Ff][Xx][Cc]"*) echo "fatal: bad pattern" >&2; exit 128;; esac\n'
            f'exec {shlex.quote(real_git)} "$@"\n'
        )
        fake.chmod(0o755)
        code, output = self.check(PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}")
        self.assertEqual(2, code, output)
        self.assertIn("The scan for ticket IDs and review notes failed (scan exit 128 and 1)", output)

    def test_a_ticket_named_file_outside_the_code_folders_and_a_longer_word_pass(self) -> None:
        self.write(f"ci/arch-v2/{TICKET_ID}.json", f'{{"ticket": "{TICKET_ID}"}}\n'.encode())
        self.write("src/a.zig", f'const name = "X{TICKET_ID}";\n'.encode())
        code, output = self.check()
        self.assertEqual(0, code, output)

    def check_bytes(self) -> tuple[int, bytes]:
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(["bash", str(SCRIPT_PATH)], cwd=self.root, env=self.env, capture_output=True)
        return result.returncode, result.stdout + result.stderr

    def assert_reported_safely(self, output: bytes, shown: bytes) -> None:
        # A finding prints text from the repository, so its control bytes are
        # written as \xNN and cannot drive the terminal.
        for raw in (b"\x1b", b"\x07", b"\x9b"):
            self.assertNotIn(raw, output)
        self.assertIn(shown, output)

    def test_a_personal_path_with_control_bytes_is_reported_safely(self) -> None:
        self.write("src/leak.txt", b"/Users/" + b"alice\x1b]52;c;aGk=\x07/file\n")
        code, output = self.check_bytes()
        self.assertEqual(1, code, output)
        self.assert_reported_safely(output, b"src/leak.txt:1:/Users/" + b"alice\\x1b]52;c;aGk=\\x07/")

    def test_an_internal_slug_line_with_control_bytes_is_reported_safely(self) -> None:
        self.write("notes.md", b"vercel-internal-" + b"team \x1b[2J\x07\n")
        code, output = self.check_bytes()
        self.assertEqual(1, code, output)
        self.assert_reported_safely(output, b"notes.md:1:vercel-internal-" + b"team \\x1b[2J\\x07")

    def test_an_archive_match_with_control_bytes_is_reported_safely(self) -> None:
        self.archive({"final-grid.txt": b"sanitized-v1\n", "bug.fxtape": b"\x00/Users/" + b"ali\x1b]0;x\x07ce/\x00\n"})
        code, output = self.check_bytes()
        self.assertEqual(1, code, output)
        self.assert_reported_safely(output, b"/Users/" + b"ali\\x1b]0;x\\x07ce/")

    def test_an_archive_owner_with_control_bytes_is_reported_safely(self) -> None:
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
            info = tarfile.TarInfo("fx-render-bug-20260510-075848/final-grid.txt")
            content = b"sanitized-v1\n"
            info.size = len(content)
            info.uid = info.gid = 501
            info.uname = "al\x1b]0;x\x07ice"
            info.gname = "staff"
            tar.addfile(info, io.BytesIO(content))
        self.write(CAPTURE, buffer.getvalue())
        code, output = self.check_bytes()
        self.assertEqual(1, code, output)
        self.assert_reported_safely(output, b"non-root owner")

    def test_a_call_by_a_relative_path_from_a_subfolder_keeps_the_finding(self) -> None:
        # The script changes to the repository root, so it keeps its own path
        # whole first, to find zig_imports.py next to it.
        for name in ("check-public-surface.sh", "zig_imports.py", "clean-git.sh"):
            self.write(f"scripts/{name}", (REPO_ROOT / "scripts" / name).read_bytes())
        self.write("src/leak.txt", b"/Users/" + b"alice/file\n")
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            ["bash", "../scripts/check-public-surface.sh"], cwd=self.root / "src", env=self.env, capture_output=True
        )
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"Tracked personal paths found:\nsrc/leak.txt:1:/Users/" + b"alice/", result.stderr)

    def test_a_finding_leaves_no_python_bytecode(self) -> None:
        # report runs Python with -B, so a finding writes no scripts/__pycache__,
        # which would make a sandbox sync of the worktree refuse.
        for name in ("check-public-surface.sh", "zig_imports.py", "clean-git.sh"):
            self.write(f"scripts/{name}", (REPO_ROOT / "scripts" / name).read_bytes())
        self.write("src/leak.txt", b"/Users/" + b"alice/file\n")
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        self.assertNotIn("PYTHONDONTWRITEBYTECODE", self.env)
        result = subprocess.run(["bash", "scripts/check-public-surface.sh"], cwd=self.root, env=self.env, capture_output=True)
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"Tracked personal paths found:", result.stderr)
        self.assertEqual([], [str(p) for p in self.root.rglob("__pycache__")])

    def test_a_script_name_that_starts_with_a_dash_still_runs(self) -> None:
        # dirname takes a leading - as an option unless -- comes first.
        self.write("scripts/-check-public-surface.sh", SCRIPT_PATH.read_bytes())
        for name in ("zig_imports.py", "clean-git.sh"):
            self.write(f"scripts/{name}", (REPO_ROOT / "scripts" / name).read_bytes())
        self.write("src/leak.txt", b"/Users/" + b"alice/file\n")
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            ["bash", "--", "-check-public-surface.sh"], cwd=self.root / "scripts", env=self.env, capture_output=True
        )
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"\nsrc/leak.txt:1:/Users/" + b"alice/", result.stderr)

    def test_a_script_in_a_folder_whose_name_starts_with_a_dash_still_runs(self) -> None:
        # dirname -- gives -tree/scripts, which source reads as an option
        # unless -- comes first.
        for name in ("check-public-surface.sh", "zig_imports.py", "clean-git.sh"):
            self.write(f"-tree/scripts/{name}", (REPO_ROOT / "scripts" / name).read_bytes())
        self.write("src/leak.txt", b"/Users/" + b"alice/file\n")
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            ["bash", "--", "-tree/scripts/check-public-surface.sh"], cwd=self.root, env=self.env, capture_output=True
        )
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"\nsrc/leak.txt:1:/Users/" + b"alice/", result.stderr)

    def test_a_script_in_a_folder_named_dash_still_runs(self) -> None:
        # dirname gives -, and cd -- - goes to $OLDPWD instead.
        for name in ("check-public-surface.sh", "zig_imports.py", "clean-git.sh"):
            self.write(f"-/{name}", (REPO_ROOT / "scripts" / name).read_bytes())
        self.write("src/leak.txt", b"/Users/" + b"alice/file\n")
        (self.root / "elsewhere").mkdir()
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            ["bash", "--", "-/check-public-surface.sh"], cwd=self.root,
            env={**self.env, "OLDPWD": str(self.root / "elsewhere")}, capture_output=True,
        )
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"\nsrc/leak.txt:1:/Users/" + b"alice/", result.stderr)

    def test_a_finding_is_reported_with_cdpath_exported(self) -> None:
        for name in ("check-public-surface.sh", "zig_imports.py", "clean-git.sh"):
            self.write(f"scripts/{name}", (REPO_ROOT / "scripts" / name).read_bytes())
        self.write("src/leak.txt", b"/Users/" + b"alice/file\n")
        elsewhere = self.root / "elsewhere"
        (elsewhere / "scripts").mkdir(parents=True)
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            ["bash", "scripts/check-public-surface.sh"], cwd=self.root,
            env={**self.env, "CDPATH": f".:{elsewhere}"}, capture_output=True,
        )
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"Tracked personal paths found:\nsrc/leak.txt:1:/Users/" + b"alice/", result.stderr)

    def test_every_finding_with_outside_text_goes_through_report(self) -> None:
        for number, line in enumerate(SCRIPT_PATH.read_text(encoding="utf-8").splitlines(), 1):
            if line.lstrip().startswith("printf") and "%s" in line:
                with self.subTest(line=number):
                    self.assertTrue(line.rstrip().endswith("| report"), line)

    def test_a_match_in_the_archive_is_named_by_its_path_inside_the_archive(self) -> None:
        self.archive({"final-grid.txt": b"sanitized-v1\n", "frames/one.txt": ("a " + PERSONAL_PATH + "\n").encode()})
        code, output = self.check()
        self.assertEqual(1, code, output)
        self.assertIn("\nfx-render-bug-20260510-075848/frames/one.txt:1:" + PERSONAL_PATH, output)

    def test_an_extract_folder_with_a_space_and_glob_characters_is_cut_as_text(self) -> None:
        # macOS `mktemp -d` ignores TMPDIR, so a stand-in on PATH names the folder on every system. It lives
        # outside the repository, so the audit never scans it, and its folder is quoted for any TMPDIR.
        tools = tempfile.TemporaryDirectory()
        self.addCleanup(tools.cleanup)
        if os.pathsep in tools.name:
            self.skipTest(f"a PATH entry cannot hold {os.pathsep!r}, so the stand-in cannot go on PATH")
        odd = shlex.quote(str(pathlib.Path(tools.name) / "tmp x [a]* y"))
        called = pathlib.Path(tools.name) / "called"
        bin_dir = pathlib.Path(tools.name) / "bin"
        bin_dir.mkdir()
        stand_in = bin_dir / "mktemp"
        stand_in.write_text(f"#!/bin/sh\n: > {shlex.quote(str(called))}\nmkdir -p {odd} && printf '%s\\n' {odd}\n")
        stand_in.chmod(0o755)
        self.archive({"final-grid.txt": b"sanitized-v1\n", "frames/one.txt": ("a " + PERSONAL_PATH + "\n").encode()})
        for shell in ("bash", "/bin/bash"):
            code, output = self.check(shell, PATH=f"{bin_dir}{os.pathsep}{self.env['PATH']}")
            self.assertTrue(called.exists(), f"{shell}: the audit did not run the stand-in mktemp")
            called.unlink()
            self.assertEqual(1, code, output)
            self.assertEqual(
                ["fx-render-bug-20260510-075848/frames/one.txt:1:" + PERSONAL_PATH],
                output.splitlines()[1:],
                f"{shell}: {output}",
            )

    def test_no_temporary_folder_is_left_behind(self) -> None:
        # The audit unpacks the render fixture into a folder of its own, and
        # its trap removes it.
        tools = tempfile.TemporaryDirectory()
        self.addCleanup(tools.cleanup)
        if os.pathsep in tools.name:
            self.skipTest(f"a PATH entry cannot hold {os.pathsep!r}, so the stand-in cannot go on PATH")
        made = pathlib.Path(tools.name) / "made"
        made.mkdir()
        bin_dir = pathlib.Path(tools.name) / "bin"
        bin_dir.mkdir()
        stand_in = bin_dir / "mktemp"
        stand_in.write_text(
            "#!/bin/sh\n"
            f"path={shlex.quote(str(made))}/t$$.$(ls {shlex.quote(str(made))} | wc -l | tr -d ' ')\n"
            'if [ "$1" = -d ]; then mkdir "$path"; else : > "$path"; fi\n'
            "printf '%s\\n' \"$path\"\n"
        )
        stand_in.chmod(0o755)
        self.write("notes.md", f"see {PERSONAL_PATH}\n".encode())
        code, output = self.check(PATH=f"{bin_dir}{os.pathsep}{self.env['PATH']}")
        self.assertEqual(1, code, output)
        self.assertEqual([], sorted(made.iterdir()), output)
        self.write("notes.md", b"fx\n")
        code, output = self.check(PATH=f"{bin_dir}{os.pathsep}{self.env['PATH']}")
        self.assertEqual(0, code, output)
        self.assertEqual([], sorted(made.iterdir()), output)

    def test_archive_paths_are_the_same_with_the_system_bash(self) -> None:
        # macOS ships Bash 3.2 as /bin/bash, and a developer may run the audit with it.
        self.archive({
            "final-grid.txt": b"sanitized-v1\n",
            "a/one.txt": ("a " + PERSONAL_PATH + "\n").encode(),
            "b/c/two.txt": ("b " + PERSONAL_PATH + "\n").encode(),
        })
        code, output = self.check("/bin/bash")
        self.assertEqual(1, code, output)
        lines = output.splitlines()[1:]
        self.assertEqual(sorted(lines), [
            "fx-render-bug-20260510-075848/a/one.txt:1:" + PERSONAL_PATH,
            "fx-render-bug-20260510-075848/b/c/two.txt:1:" + PERSONAL_PATH,
        ], output)


if __name__ == "__main__":
    unittest.main()
