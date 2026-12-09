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
# The only lines that may name src/main.zig beside the version: the readers
# that can run on a tree from before src/version.zig, such as a libfx publish
# from the v0.0.19 tag (#5013), try src/version.zig first and fall back to
# src/main.zig, and the tests that build such old trees.
FALLBACK_LINES = frozenset({
    (".github/workflows/publish-libfx.yml",
     "# A tag from before src/version.zig existed, such as v0.0.19, keeps the version in src/main.zig."),
    (".github/workflows/publish-libfx.yml",
     "if [ -f src/version.zig ]; then VERSION_FILE=src/version.zig; else VERSION_FILE=src/main.zig; fi"),
    (".github/workflows/release.yml",
     "# A push from before src/version.zig existed kept it in src/main.zig."),
    (".github/workflows/release.yml",
     '''PREVIOUS=$({ git show "${BEFORE_SHA}:src/version.zig" 2>/dev/null || git show "${BEFORE_SHA}:src/main.zig" 2>/dev/null; } | grep 'pub const version' | head -1 | sed 's/.*"\\(.*\\)".*/\\1/' || true)'''),
    ("scripts/tests/test_macos_signing.py",
     '''f"  'show before:src/main.zig') printf 'pub const version = \\"{previous}\\";\\\\n' ;;\\n"'''),
    ("scripts/tests/test_publish_libfx.py",
     '''version in src/main.zig, and a manual stable publish from it still runs."""'''),
})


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
        offenders = []
        seen = set()
        for rel, number, line in self.main_zig_version_lines():
            if (rel, line) in FALLBACK_LINES:
                seen.add((rel, line))
            else:
                offenders.append(f"{rel}:{number}: {line}")
        self.assertEqual([], offenders, "read fx's version from src/version.zig:\n" + "\n".join(offenders))
        stale = sorted(FALLBACK_LINES - seen)
        self.assertEqual([], stale, "FALLBACK_LINES names lines the tree no longer has")

    @staticmethod
    def main_zig_version_lines() -> list[tuple[str, int, str]]:
        listed = subprocess.run(
            ["git", "ls-files", "-z", "--", *READER_PATHS],
            cwd=REPO_ROOT,
            check=True,
            capture_output=True,
        ).stdout.decode().split("\0")
        this_file = pathlib.Path(__file__).resolve().relative_to(REPO_ROOT).as_posix()
        found = []
        for rel in filter(None, listed):
            if rel == this_file:
                continue
            try:
                lines = (REPO_ROOT / rel).read_text(encoding="utf-8").splitlines()
            except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
                continue
            for number, line in enumerate(lines, 1):
                if "main.zig" in line and "version" in line.lower():
                    found.append((rel, number, line.strip()))
        return found

    def test_release_starts_only_on_pushes_that_change_the_version(self) -> None:
        on = top_level_block(RELEASE_WORKFLOW.read_text(encoding="utf-8"), "on")
        push = on.split("  push:\n", 1)[1].split("\n  workflow_dispatch:", 1)[0]
        self.assertIn("    branches: [main]", push)
        self.assertIn("    paths: [src/version.zig]", push)
        self.assertIn("\n  workflow_dispatch:", on)


if __name__ == "__main__":
    unittest.main()
