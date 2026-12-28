"""fx's version lives in src/version.zig alone, so the Release workflow can
start only on pushes that change it (its `paths` filter) instead of queuing
behind a release run for every push to main."""

from __future__ import annotations

import pathlib
import re
import unittest

from scripts import zig_text
from scripts.tests.git_env import run_git
from scripts.tests.workflow_text import has_line, header_line, top_level_block


def push_block(on: str) -> str:
    """The `push:` block of a workflow's `on:` block: the lines after its
    whole header line at two spaces, up to the next line with content at two
    spaces or less that is not a comment. A deeper copy or a comment of the
    header is not the block."""
    header = header_line("  ", "push").search(on)
    if header is None:
        raise AssertionError("the workflow's on: block has no push:")
    end = re.search(r"(?m)^ {0,2}[^ #\n]", on[header.end() :])
    return on[header.end() : len(on) if end is None else header.end() + end.start()]


def release_push_filters(on: str) -> bool:
    """Whether a push starts a release only on main and only when it changes
    src/version.zig: both filters are whole lines of the push block at its
    key indent, so a comment of a filter is no filter."""
    push = push_block(on)
    return has_line(push, "branches: [main]", "    ") and has_line(push, "paths: [src/version.zig]", "    ")


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
VERSION_FILE = REPO_ROOT / "src" / "version.zig"
MAIN_FILE = REPO_ROOT / "src" / "main.zig"
RELEASE_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release.yml"
READER_PATHS = (".github", "scripts", "sdk", "tests", ".fx", "build.zig", "AGENTS.md", "CONTRIBUTING.md")
STRICT_VERSION_LINE = re.compile(r'^pub const version = "(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)";$', re.M)
# The only lines that may name src/main.zig beside the version: the readers
# that can run on a tree from before src/version.zig, such as a libfx publish
# from the v0.0.19 tag, try src/version.zig first and fall back to
# src/main.zig, and the tests that build such old trees.
FALLBACK_LINES = frozenset({
    (".github/release-draft/release.yml",
     "# A push from before src/version.zig existed kept it in src/main.zig."),
    (".github/release-draft/release.yml",
     '''PREVIOUS=$({ git show "${BEFORE_SHA}:src/version.zig" 2>/dev/null || git show "${BEFORE_SHA}:src/main.zig" 2>/dev/null; } | grep 'pub const version' | head -1 | sed 's/.*"\\(.*\\)".*/\\1/' || true)'''),
    (".github/release-draft/release.yml",
     "# A tag from before src/version.zig existed, such as v0.0.19, keeps the version in src/main.zig."),
    (".github/release-draft/release.yml",
     "if [ -f src/version.zig ]; then VERSION_FILE=src/version.zig; else VERSION_FILE=src/main.zig; fi"),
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
        text = zig_text.read(VERSION_FILE)
        self.assertEqual(1, len(STRICT_VERSION_LINE.findall(text)), text)
        self.assertEqual(1, text.count("pub const version"), text)

    def test_main_takes_the_version_from_the_version_file(self) -> None:
        main = zig_text.read(MAIN_FILE)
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
        listed = run_git(REPO_ROOT, "ls-files", "-z", "--", *READER_PATHS).split("\0")
        this_file = pathlib.Path(__file__).resolve().relative_to(REPO_ROOT).as_posix()
        found = []
        for rel in filter(None, listed):
            if rel == this_file:
                continue
            path = REPO_ROOT / rel
            if not path.is_file():
                continue
            for number, line in enumerate(zig_text.lines(zig_text.read(path)), 1):
                if "main.zig" in line and "version" in line.lower():
                    found.append((rel, number, line.strip()))
        return found

    def test_release_starts_only_on_pushes_that_change_the_version(self) -> None:
        on = top_level_block(RELEASE_WORKFLOW.read_text(encoding="utf-8"), "on")
        self.assertTrue(release_push_filters(on))
        self.assertTrue(has_line(on, "workflow_dispatch:", "  "))

    def test_a_commented_out_paths_filter_is_no_filter(self) -> None:
        # A filter in a comment line is no filter, or a release would start
        # on every push to main.
        on = top_level_block(RELEASE_WORKFLOW.read_text(encoding="utf-8"), "on")
        broken = on.replace("    paths: [src/version.zig]\n", "#    paths: [src/version.zig]\n", 1)
        self.assertNotEqual(on, broken)
        self.assertFalse(release_push_filters(broken))


if __name__ == "__main__":
    unittest.main()
