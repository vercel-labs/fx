"""fx's version lives in src/version.zig alone, so the Release workflow can
start only on pushes that change it (its `paths` filter) instead of queuing
behind a release run for every push to main."""

from __future__ import annotations

import pathlib
import re
import subprocess
import unittest

from scripts.tests.workflow_text import top_level_block


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
VERSION_FILE = REPO_ROOT / "src" / "version.zig"
MAIN_FILE = REPO_ROOT / "src" / "main.zig"
RELEASE_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release.yml"
READER_PATHS = (".github", "scripts", "sdk", "tests", ".fx", "build.zig", "AGENTS.md", "CONTRIBUTING.md")
STRICT_VERSION_LINE = re.compile(r'^pub const version = "(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)";$', re.M)


class VersionFileTests(unittest.TestCase):
    def test_version_file_holds_one_strict_semver_version(self) -> None:
        self.assertTrue(VERSION_FILE.is_file(), "src/version.zig is missing")
        text = VERSION_FILE.read_text(encoding="utf-8")
        self.assertEqual(1, len(STRICT_VERSION_LINE.findall(text)), text)
        self.assertEqual(1, text.count("pub const version"), text)

    def test_main_takes_the_version_from_the_version_file(self) -> None:
        main = MAIN_FILE.read_text(encoding="utf-8")
        self.assertNotRegex(main, r'pub const version = "', "src/main.zig must not hold the version literal")
        self.assertIn('@import("version.zig").version', main)

    def test_no_reader_takes_the_version_from_main_zig(self) -> None:
        # A reader that can run on a tree from before src/version.zig, such as
        # a publish from an old tag, may fall back to src/main.zig, but only on
        # the line that tries src/version.zig first. The fixtures under
        # scripts/tests/ build such old trees on purpose.
        listed = subprocess.run(
            ["git", "ls-files", "-z", "--", *READER_PATHS],
            cwd=REPO_ROOT,
            check=True,
            capture_output=True,
        ).stdout.decode().split("\0")
        this_file = pathlib.Path(__file__).resolve().relative_to(REPO_ROOT).as_posix()
        offenders = []
        for rel in filter(None, listed):
            if rel == this_file or rel.startswith("scripts/tests/"):
                continue
            try:
                lines = (REPO_ROOT / rel).read_text(encoding="utf-8").splitlines()
            except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
                continue
            for number, line in enumerate(lines, 1):
                tries_version_file_first = 0 <= line.find("src/version.zig") < line.find("src/main.zig")
                if "main.zig" in line and "version" in line.lower() and not tries_version_file_first:
                    offenders.append(f"{rel}:{number}: {line.strip()}")
        self.assertEqual([], offenders, "read fx's version from src/version.zig:\n" + "\n".join(offenders))

    def test_release_starts_only_on_pushes_that_change_the_version(self) -> None:
        on = top_level_block(RELEASE_WORKFLOW.read_text(encoding="utf-8"), "on")
        push = on.split("  push:\n", 1)[1].split("\n  workflow_dispatch:", 1)[0]
        self.assertIn("    branches: [main]", push)
        self.assertIn("    paths: [src/version.zig]", push)
        self.assertIn("\n  workflow_dispatch:", on)


if __name__ == "__main__":
    unittest.main()
