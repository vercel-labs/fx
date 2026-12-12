"""Checks scripts/delete-older-caches.sh, which macos-zig-cache.yml runs after
it saves a Zig cache entry on main.

A fake `gh` first on PATH answers the list call from a file of entries, one
`<id> <key>` line each, and records every call. Like the API, it answers only
the first 100 entries unless the call asks for every page with --paginate.
No test uses the network.
"""

from __future__ import annotations

import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "delete-older-caches.sh"
PREFIX = "zig-v1-macOS-ARM64-0.17.1-macos-unit-ReleaseSafe-"
NEW = PREFIX + "a" * 64
OLD = PREFIX + "b" * 64
OLDER = PREFIX + "c" * 64
# The API's key filter is a prefix, so a longer job name with the same start
# comes back too, and must stay.
OTHER_JOB = "zig-v1-macOS-ARM64-0.17.1-macos-unit-ReleaseSafe-extra-" + "d" * 64

FAKE_GH = """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_GH_DIR/calls"
case "$*" in
  "api -X DELETE "*) exit 0 ;;
  "api --paginate repos/"*"/actions/caches?"*) cat "$FAKE_GH_DIR/entries" ;;
  "api repos/"*"/actions/caches?"*) head -n 100 "$FAKE_GH_DIR/entries" ;;
  *) echo "fake gh refuses: $*" >&2; exit 1 ;;
esac
"""


class DeleteOlderCachesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        gh = self.bin / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(gh.stat().st_mode | stat.S_IXUSR)

    def run_script(self, entries: list[tuple[int, str]], *args: str) -> subprocess.CompletedProcess[str]:
        (self.tmp / "entries").write_text("".join(f"{id} {key}\n" for id, key in entries))
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_DIR": str(self.tmp),
            "GITHUB_REPOSITORY": "vercel-labs/fx",
        }
        return subprocess.run(["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True, timeout=60)

    def calls(self) -> list[str]:
        path = self.tmp / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_it_deletes_only_the_older_entries_of_the_same_key(self) -> None:
        result = self.run_script([(1, OLDER), (2, NEW), (3, OLD), (4, OTHER_JOB)], NEW)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertTrue(
            self.calls()[0].startswith(f"api --paginate repos/vercel-labs/fx/actions/caches?key={PREFIX}&ref=refs/heads/main&"),
            self.calls(),
        )
        deleted = [call.rsplit("/", 1)[1] for call in self.calls() if call.startswith("api -X DELETE ")]
        self.assertEqual(["1", "3"], deleted)
        self.assertIn(f"{NEW}: kept, 2 older entries deleted", result.stdout)

    def test_it_reads_every_page(self) -> None:
        # 150 entries: the new one last, after more than a page of older ones.
        older = [(id, PREFIX + f"{id:064x}") for id in range(1, 150)]
        result = self.run_script([*older, (150, NEW)], NEW)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        deleted = [call.rsplit("/", 1)[1] for call in self.calls() if call.startswith("api -X DELETE ")]
        self.assertEqual([str(id) for id, _ in older], deleted)
        self.assertIn(f"{NEW}: kept, 149 older entries deleted", result.stdout)

    def test_it_keeps_every_entry_when_the_new_one_is_missing(self) -> None:
        result = self.run_script([(1, OLDER), (3, OLD)], NEW)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual([], [call for call in self.calls() if call.startswith("api -X DELETE ")])
        self.assertIn(f"::warning::{NEW} is not in the cache, so its older entries stay", result.stdout)

    def test_it_deletes_nothing_when_only_the_new_entry_exists(self) -> None:
        result = self.run_script([(2, NEW)], NEW)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(1, len(self.calls()))
        self.assertIn(f"{NEW}: kept, 0 older entries deleted", result.stdout)

    def test_it_refuses_a_key_without_a_build_file_hash(self) -> None:
        for args in ((), (NEW, NEW), (PREFIX + "abc",), ("a" * 64,), (PREFIX + "g" * 64,)):
            with self.subTest(args=args):
                (self.tmp / "calls").unlink(missing_ok=True)
                result = self.run_script([(1, OLD)], *args)
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertEqual([], self.calls())

    def test_a_failed_delete_fails_the_script(self) -> None:
        failing = self.bin / "gh"
        failing.write_text(FAKE_GH.replace('"api -X DELETE "*) exit 0 ;;', '"api -X DELETE "*) exit 1 ;;'))
        result = self.run_script([(2, NEW), (3, OLD)], NEW)
        self.assertNotEqual(0, result.returncode, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
