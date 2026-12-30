"""Checks maintenance.yml, which deletes main's Zig cache entries of old
build files, and the rule it gives scripts/delete_stale_caches.py.

The rule is tested as a pure function and through the script with the fake
`gh` of test_delete_stale_caches. The workflow and setup-zig are read as text.
No test uses the network.
"""

from __future__ import annotations

import datetime
import hashlib
import os
import pathlib
import random
import re
import stat
import subprocess
import sys
import tempfile
import unittest

from scripts import delete_stale_caches as stale, zig_text
from scripts.tests.test_delete_stale_caches import FAKE_GH, api_line
from scripts.tests.workflow_text import WORKFLOWS, has_line, permissions_entries, step_index, top_level_block, workflow_job, workflow_jobs

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = WORKFLOWS / "maintenance.yml"
SETUP_ZIG = REPO_ROOT / ".github" / "actions" / "setup-zig" / "action.yml"
NOW = datetime.datetime(2026, 12, 12, 21, 0, tzinfo=datetime.timezone.utc)
CURRENT = "c" * 64
OLD = "0" * 64
KEEP = f"-{CURRENT}"
PREFIX = "zig-v1-"
SIX_HOURS = datetime.timedelta(hours=6)


def zig_key(job: str, build_hash: str) -> str:
    return f"zig-v1-Linux-X64-0.17.1-{job}-{build_hash}"


def entry(id: int, key: str, age: datetime.timedelta, ref: str = stale.MAIN) -> stale.Entry:
    return stale.Entry(id, key, ref, NOW - age)


def to_delete(entries: list[stale.Entry]) -> list[int]:
    return [e.id for e in stale.stale_entries(entries, PREFIX, KEEP, NOW, SIX_HOURS, hash_keys=True)]


class RuleTests(unittest.TestCase):
    def test_main_s_current_hash_is_kept_however_old(self) -> None:
        self.assertEqual([], to_delete([entry(1, zig_key("ci-build-ReleaseSafe", CURRENT), datetime.timedelta(days=30))]))

    def test_an_old_hash_stays_6_hours_after_its_last_read(self) -> None:
        under = entry(1, zig_key("ci-build-ReleaseSafe", OLD), datetime.timedelta(hours=5, minutes=59))
        exactly = entry(2, zig_key("ci-unit-ReleaseSafe-0", OLD), SIX_HOURS)
        over = entry(3, zig_key("ci-unit-ReleaseSafe-1", OLD), datetime.timedelta(hours=6, minutes=1))
        self.assertEqual([3], to_delete([under, exactly, over]))

    def test_other_prefixes_refs_and_keys_without_a_build_hash_are_untouched(self) -> None:
        old = datetime.timedelta(days=3)
        others = [
            entry(1, f"binary-size-base-v1-x86_64-linux-zig-0.17.1-{'1' * 40}", old),
            entry(2, f"setup-zig-tarball-zig-x86_64-linux-0.17.1", old),
            entry(3, f"bun-{OLD}", old),
            entry(4, zig_key("ci-build-ReleaseSafe", OLD), old, ref="refs/pull/7/merge"),
            # Under the prefix but not a setup-zig key: no 64-digit hash at the end.
            entry(5, "zig-v1-Linux-X64-0.17.1-ci-build-ReleaseSafe-abc", old),
            entry(6, f"zig-v1-Linux-X64-0.17.1-ci-build-{OLD}x", old),
            entry(7, f"zig-v1-Linux-X64-0.17.1-ci-build-{OLD.upper()[:63]}A", old),
            # The prefix and a hash with no job between them.
            entry(8, f"zig-v1-{OLD}", old),
            # The hash without the "-" before it.
            entry(9, f"zig-v1-Linux-X64-0.17.1-ci-build{OLD}", old),
            entry(10, f"zig-v2-Linux-X64-0.17.1-ci-build-{OLD}", old),
        ]
        self.assertEqual([], to_delete(others))

    def test_the_hash_rule_needs_a_hash_as_the_keep_suffix(self) -> None:
        self.assertIsNone(stale.argument_problem(PREFIX, KEEP, 6, hash_keys=True))
        for suffix in ("-", "-" + "c" * 63, "-" + "C" * 64, "c" * 65, f"-{CURRENT}-", f"-{'g' * 64}"):
            with self.subTest(suffix=suffix):
                self.assertIsNotNone(stale.argument_problem(PREFIX, suffix, 6, hash_keys=True))

    def test_the_age_limit_is_1_to_168_hours(self) -> None:
        for hours in (1, 6, 168):
            with self.subTest(hours=hours):
                self.assertIsNone(stale.argument_problem(PREFIX, KEEP, hours, hash_keys=True))
        for hours in (0, -6, 169):
            with self.subTest(hours=hours):
                self.assertIsNotNone(stale.argument_problem(PREFIX, KEEP, hours, hash_keys=True))

    def test_without_the_hash_rule_binary_size_keeps_its_12_hours(self) -> None:
        self.assertEqual(datetime.timedelta(hours=12), stale.MAX_AGE)
        key = f"binary-size-base-v1-x86_64-linux-zig-0.17.1-{'1' * 40}"
        kept = entry(1, key, datetime.timedelta(hours=11, minutes=59))
        gone = entry(2, key.replace("1" * 40, "2" * 40), datetime.timedelta(hours=12, minutes=1))
        self.assertEqual([gone], stale.stale_entries([kept, gone], "binary-size-base-v1-x86_64-linux-zig-", f"-{'e' * 40}", NOW))


class ScriptTests(unittest.TestCase):
    def test_the_workflow_s_arguments_delete_only_old_hashes_unread_for_6_hours(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            fake = folder / "bin"
            fake.mkdir()
            gh = fake / "gh"
            gh.write_text(FAKE_GH)
            gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
            lines = [
                api_line(1, zig_key("ci-build-ReleaseSafe", CURRENT), datetime.timedelta(days=2)),
                api_line(2, zig_key("ci-build-ReleaseSafe", OLD), datetime.timedelta(hours=7)),
                api_line(3, zig_key("ci-unit-ReleaseSafe-0", OLD), datetime.timedelta(hours=5)),
                api_line(4, "zig-v1-Linux-X64-0.17.1-ci-build-ReleaseSafe-abc", datetime.timedelta(days=2)),
                api_line(5, zig_key("ci-sdk-wasm", OLD), datetime.timedelta(hours=30)),
            ]
            (folder / "entries").write_text("".join(lines))
            env = {
                **os.environ,
                "PATH": f"{fake}{os.pathsep}{os.environ['PATH']}",
                "FAKE_GH_DIR": str(folder),
                "GITHUB_REPOSITORY": "vercel-labs/fx",
            }
            result = subprocess.run(
                [sys.executable, "-m", "scripts.delete_stale_caches", "--prefix", PREFIX, f"--keep-suffix={KEEP}", "--hash-keys", "--max-age-hours", "6"],
                cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=60,
            )
            calls = (folder / "calls").read_text().splitlines()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertTrue(calls[0].startswith(f"api --paginate repos/vercel-labs/fx/actions/caches?key={PREFIX}&ref=refs/heads/main&"), calls)
        self.assertEqual(["2", "5"], [call.rsplit("/", 1)[1] for call in calls if call.startswith("api -X DELETE ")])
        self.assertIn(f"{PREFIX}: 5 entries, 2 deleted, 0 not deleted, 3 kept, 0 items skipped", result.stdout)

    def test_a_missing_build_hash_fails_before_any_call(self) -> None:
        # hashFiles gives "" when the files are missing, so the suffix is "-".
        result = subprocess.run(
            [sys.executable, "-m", "scripts.delete_stale_caches", "--prefix", PREFIX, "--keep-suffix=-", "--hash-keys", "--max-age-hours", "6"],
            cwd=REPO_ROOT, env={**os.environ, "PATH": "/nonexistent", "GITHUB_REPOSITORY": "vercel-labs/fx"},
            capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(2, result.returncode, result.stdout + result.stderr)


def build_hash_line(text: str) -> str:
    """The one BUILD_HASH line in `text`, without its indent."""
    lines = [line.strip() for line in text.splitlines() if line.strip().startswith("BUILD_HASH:")]
    if len(lines) != 1:
        raise AssertionError(f"expected one BUILD_HASH line, found {lines}")
    return lines[0]


CHECKOUT_STEP = "      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4\n"
BUILD_HASH_ENV = "          BUILD_HASH: "
_HASH_FILES_RE = re.compile(r"BUILD_HASH: \$\{\{ hashFiles\(('[^']+'(?:, '[^']+')*)\) \}\}")


def hash_files_args(line: str) -> tuple[str, ...]:
    """Return the quoted path arguments inside a BUILD_HASH hashFiles() line."""
    match = _HASH_FILES_RE.fullmatch(line)
    if match is None:
        raise AssertionError(f"unexpected BUILD_HASH line: {line!r}")
    return tuple(re.findall(r"'([^']+)'", match.group(1)))


def std_tls_overlay_inputs() -> tuple[str, ...]:
    """Return unique b.path(...) inputs declared in build_std_tls.zig."""
    text = zig_text.read(REPO_ROOT / "build_std_tls.zig")
    return tuple(dict.fromkeys(re.findall(r'b\.path\("([^"]+)"\)', text)))


def hash_files_digest(paths: tuple[str, ...], contents: dict[str, bytes]) -> str:
    """Mirror GitHub Actions hashFiles(): SHA-256 over sorted per-file SHA-256 digests."""
    outer = hashlib.sha256()
    for path in sorted(set(paths)):
        outer.update(hashlib.sha256(contents[path]).digest())
    return outer.hexdigest()


def checkout_comes_first(job: str) -> bool:
    """Whether the job's checkout step comes before the step env that
    computes BUILD_HASH from the checked-out files. Both are read as whole
    lines at their indent, so a comment or a deeper copy of either is not
    the real line, and a missing one raises."""
    return step_index(job, CHECKOUT_STEP) < step_index(job, BUILD_HASH_ENV)


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = WORKFLOW.read_text(encoding="utf-8")
        self.setup_zig = SETUP_ZIG.read_text(encoding="utf-8")
        self.jobs = workflow_jobs(self.workflow)
        self.job = workflow_job(self.workflow, "prune")

    def test_the_kept_hash_is_computed_exactly_as_setup_zig_s_key(self) -> None:
        # setup-zig's key is its prefix, which ends in "-", then the hash of
        # the build files and stdlib TLS overlay inputs.
        self.assertEqual(
            "BUILD_HASH: ${{ hashFiles('build.zig', 'build.zig.zon', 'build_std_tls.zig', 'src/core/shared/cert_chain_check.zig') }}",
            build_hash_line(self.setup_zig),
        )
        self.assertIn("printf 'key=%s%s\\n' \"$PREFIX\" \"$BUILD_HASH\" >> \"$GITHUB_OUTPUT\"", self.setup_zig)
        prefix = re.search(r"^\s*PREFIX: (.+)$", self.setup_zig, re.MULTILINE)
        self.assertIsNotNone(prefix)
        self.assertTrue(prefix.group(1).startswith(PREFIX), prefix.group(1))
        self.assertTrue(prefix.group(1).endswith("-"), prefix.group(1))
        # This workflow computes the same hash and keeps the keys that end in it.
        self.assertEqual(build_hash_line(self.setup_zig), build_hash_line(self.workflow))
        self.assertIn('--keep-suffix="-$BUILD_HASH"', self.job)
        self.assertIn("--prefix zig-v1-", self.job)
        self.assertIn("--hash-keys", self.job)
        self.assertIn("--max-age-hours 6\n", self.job)
        # hashFiles reads the checked-out files, so checkout comes first.
        self.assertTrue(checkout_comes_first(self.job))

    def test_a_comment_left_where_checkout_was_is_not_checkout(self) -> None:
        # Checkout moved after the hash, with a comment of its line left in
        # its place.
        moved = self.job.replace(CHECKOUT_STEP, f"      # {CHECKOUT_STEP.lstrip()}", 1) + CHECKOUT_STEP
        self.assertNotEqual(self.job + CHECKOUT_STEP, moved)
        self.assertFalse(checkout_comes_first(moved))

    def test_it_runs_on_a_schedule_or_on_request_and_only_on_main(self) -> None:
        on = re.sub(r"(?m)^\s*(#.*)?\n", "", top_level_block(self.workflow, "on"))
        self.assertIn('cron: "41 * * * *"', on)
        self.assertIn("workflow_dispatch:", on)
        self.assertIn("prune", self.jobs)
        self.assertIn("github.ref == 'refs/heads/main'", self.job)

    def test_only_maintenance_jobs_may_write_actions(self) -> None:
        self.assertEqual({"contents": "read"}, permissions_entries(self.workflow, ""))
        self.assertTrue(has_line(self.job, "actions: write", indent="      "))

    def test_build_hash_covers_std_tls_overlay_inputs(self) -> None:
        setup_args = hash_files_args(build_hash_line(self.setup_zig))
        maint_args = hash_files_args(build_hash_line(self.workflow))
        overlay = std_tls_overlay_inputs()
        self.assertEqual(setup_args, maint_args)
        self.assertIn("build_std_tls.zig", overlay)
        self.assertTrue(set(overlay).issubset(setup_args), f"missing {set(overlay) - set(setup_args)}")
        for rel in setup_args:
            self.assertTrue((REPO_ROOT / rel).is_file(), rel)

    def test_build_hash_changes_when_overlay_bytes_mutate(self) -> None:
        args = hash_files_args(build_hash_line(self.setup_zig))
        overlay = std_tls_overlay_inputs()
        contents = {rel: (REPO_ROOT / rel).read_bytes() for rel in set(args) | set(overlay)}
        base = hash_files_digest(args, contents)
        rng = random.Random(20261228)
        for target in overlay:
            for _ in range(16):
                mutated = bytearray(contents[target])
                mutated[rng.randrange(len(mutated))] ^= rng.randrange(1, 256)
                updated = {**contents, target: bytes(mutated)}
                self.assertNotEqual(base, hash_files_digest(args, updated), target)


if __name__ == "__main__":
    unittest.main()
