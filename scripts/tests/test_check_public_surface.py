"""Tests for scripts/check-public-surface.sh on small git repositories."""

from __future__ import annotations

import io
import os
import pathlib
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

    def check(self) -> tuple[int, str]:
        subprocess.run(["git", "add", "-A"], cwd=self.root, env=self.env, check=True)
        result = subprocess.run(
            ["bash", str(SCRIPT_PATH)],
            cwd=self.root,
            env=self.env,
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


if __name__ == "__main__":
    unittest.main()
