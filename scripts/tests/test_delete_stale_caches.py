"""Checks scripts/delete_stale_caches.py, which binary-size.yml runs on each
push to main, and the job that runs it.

The rule is tested as a pure function. The script's calls are tested with a
fake `gh` first on PATH: it answers the list call from a file of API cache
objects, one JSON object per line, and records every call. Like the API, it
answers only the first 100 entries unless the call asks for every page with
--paginate. No test uses the network.
"""

from __future__ import annotations

import contextlib
import datetime
import io
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts import delete_stale_caches as stale
from scripts.tests.workflow_text import WORKFLOWS, has_line, run_script, top_level_block, workflow_job, workflow_jobs, workflow_step

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
BINARY_SIZE = WORKFLOWS / "binary-size.yml"
NOW = datetime.datetime(2026, 12, 12, 8, 0, tzinfo=datetime.timezone.utc)
HEAD = "e" * 40
PREFIX = "binary-size-base-v1-x86_64-linux-zig-"
KEEP = f"-{HEAD}"
JOB = "prune-base-cache"
TARGETS = ["x86_64-linux", "aarch64-linux", "x86_64-macos", "aarch64-macos"]
PRUNE_STEP = "      - name: Delete entries no job read for 12 hours\n"


def prune_script(job: str) -> str:
    """The script of the job's prune step: its own `run: |` block, read from
    the whole line at the step's key indent. A step that lost its `run:`
    raises instead of reading a deeper copy of the line or the next step."""
    return run_script(workflow_step(job, PRUNE_STEP), "        ").strip() + "\n"


def key(target: str, commit: str) -> str:
    return f"binary-size-base-v1-{target}-zig-0.17.1-{commit}"


def entry(id: int, key: str, age: datetime.timedelta, ref: str = "refs/heads/main") -> stale.Entry:
    return stale.Entry(id, key, ref, NOW - age)


def hours(value: float) -> datetime.timedelta:
    return datetime.timedelta(hours=value)


class RuleTests(unittest.TestCase):
    def test_the_limit_is_12_hours(self) -> None:
        self.assertEqual(datetime.timedelta(hours=12), stale.MAX_AGE)

    def test_an_entry_read_just_under_the_limit_stays_and_just_over_goes(self) -> None:
        under = entry(1, key("x86_64-linux", "1" * 40), datetime.timedelta(hours=11, minutes=59))
        over = entry(2, key("x86_64-linux", "2" * 40), datetime.timedelta(hours=12, minutes=1))
        exactly = entry(3, key("x86_64-linux", "3" * 40), stale.MAX_AGE)
        self.assertEqual([over], stale.stale_entries([under, over, exactly], PREFIX, KEEP, NOW))

    def test_other_prefixes_targets_and_refs_are_never_touched(self) -> None:
        old = hours(48)
        others = [
            entry(1, key("x86_64-macos", "1" * 40), old),
            entry(2, key("aarch64-linux", "2" * 40), old),
            # A target whose name starts with this one's.
            entry(3, f"binary-size-base-v1-x86_64-linux-musl-zig-0.17.1-{'3' * 40}", old),
            entry(4, "zig-v1-Linux-X64-0.17.1-ci-build-ReleaseSafe-" + "4" * 64, old),
            entry(5, "binary-size-base-v2-x86_64-linux-zig-0.17.1-" + "5" * 40, old),
            entry(6, key("x86_64-linux", "6" * 40), old, ref="refs/pull/1/merge"),
            # The prefix after other text, which a substring match would take.
            entry(7, "x-" + key("x86_64-linux", "7" * 40), old),
            # The prefix without its last "-", which a match on the prefix
            # with its trailing "-" cut off would take.
            entry(8, f"binary-size-base-v1-x86_64-linux-zig0.17.1-{'8' * 40}", old),
        ]
        self.assertEqual([], stale.stale_entries(others, PREFIX, KEEP, NOW))

    def test_the_commit_just_saved_is_never_touched(self) -> None:
        saved = entry(1, key("x86_64-linux", HEAD), hours(48))
        self.assertEqual([], stale.stale_entries([saved], PREFIX, KEEP, NOW))

    def test_api_times_are_read_in_utc(self) -> None:
        self.assertEqual(
            datetime.datetime(2026, 12, 12, 8, 8, 21, 936795, tzinfo=datetime.timezone.utc),
            stale.parse_time("2026-12-12T08:08:21.936795Z"),
        )
        self.assertEqual(
            datetime.datetime(2026, 12, 12, 8, 8, 21, 123456, tzinfo=datetime.timezone.utc),
            stale.parse_time("2026-12-12T08:08:21.1234567Z"),
        )
        self.assertEqual(
            datetime.datetime(2026, 12, 12, 8, 8, 21, tzinfo=datetime.timezone.utc),
            stale.parse_time("2026-12-12T08:08:21Z"),
        )

    def test_a_time_with_an_offset_is_converted_to_utc_at_the_boundary(self) -> None:
        # NOW is 08:00 UTC, so 20:01 UTC the day before is 11h59 old and
        # stays, and 19:59 UTC is 12h01 old and goes, in every zone.
        times = {
            "Z": ("2026-12-11T20:01:00Z", "2026-12-11T19:59:00Z"),
            "+00:00": ("2026-12-11T20:01:00+00:00", "2026-12-11T19:59:00+00:00"),
            "-05:00": ("2026-12-11T15:01:00-05:00", "2026-12-11T14:59:00-05:00"),
            "+05:30": ("2026-12-12T01:31:00+05:30", "2026-12-12T01:29:00+05:30"),
            "-05:00 with a fraction": ("2026-12-11T15:01:00.123456789-05:00", "2026-12-11T14:59:00.5-05:00"),
        }
        for zone, (stays, goes) in times.items():
            with self.subTest(zone=zone):
                kept = stale.Entry(1, key("x86_64-linux", "1" * 40), stale.MAIN, stale.parse_time(stays))
                gone = stale.Entry(2, key("x86_64-linux", "2" * 40), stale.MAIN, stale.parse_time(goes))
                self.assertEqual([gone], stale.stale_entries([kept, gone], PREFIX, KEEP, NOW))
                self.assertEqual(datetime.timezone.utc, kept.last_accessed.tzinfo)

    def test_text_that_is_not_an_api_time_is_refused(self) -> None:
        for text in ("", "yesterday", "2026-12-12T08:00:00.Z", "2026-12-12T08:00:00+0500", "2026-12-12 08:00:00Z", "2026-12-12T08:00:00Zjunk"):
            with self.subTest(text=text):
                with self.assertRaises(ValueError):
                    stale.parse_time(text)

    def test_a_line_nested_too_deeply_is_skipped_alone(self) -> None:
        with mock.patch.object(stale.json, "loads", side_effect=RecursionError("maximum recursion depth exceeded")):
            self.assertEqual(
                "it is nested too deeply to read (RecursionError: maximum recursion depth exceeded)",
                stale.parse_entry("[[[]]]"),
            )

    def test_any_exception_while_reading_a_line_skips_only_that_line(self) -> None:
        # Any exception, of any type, while reading one line only skips that
        # line, such as OverflowError from a time outside years 1 to 9999.
        class Planted(Exception):
            pass

        good = [json.dumps({"id": id, "key": key("x86_64-linux", str(id) * 40), "ref": stale.MAIN, "last_accessed_at": "2026-12-11T08:00:00Z"}) for id in (1, 2)]
        marked = json.dumps({"id": 3, "key": key("x86_64-linux", "3" * 40), "ref": stale.MAIN, "last_accessed_at": "2026-12-11T09:00:00Z"})
        real_parse_time = stale.parse_time

        def parse_time(text: str) -> datetime.datetime:
            if text == "2026-12-11T09:00:00Z":
                raise Planted("planted in parse_time")
            return real_parse_time(text)

        with mock.patch.object(stale, "parse_time", side_effect=parse_time):
            entries, skipped = stale.parse_entries("\n".join([good[0], marked, good[1]]))
        self.assertEqual([1, 2], [entry.id for entry in entries])
        self.assertEqual([(marked, "its last_accessed_at is not a time (Planted: planted in parse_time)")], skipped)
        # Raised outside the time, it is caught around the whole line.
        with mock.patch.object(stale.json, "loads", side_effect=Planted("planted in loads")):
            self.assertEqual("reading it raised Planted: planted in loads", stale.parse_entry(good[0]))

    def test_a_time_outside_years_1_to_9999_in_utc_is_not_a_time(self) -> None:
        for text in ("0001-01-01T00:00:00+01:00", "9999-12-31T23:59:59-01:00"):
            with self.subTest(text=text):
                line = json.dumps({"id": 1, "key": key("x86_64-linux", "1" * 40), "ref": stale.MAIN, "last_accessed_at": text})
                self.assertEqual("its last_accessed_at is not a time (OverflowError: date value out of range)", stale.parse_entry(line))

    def test_a_listed_item_that_is_not_a_cache_entry_is_skipped_with_its_reason(self) -> None:
        good = {"id": 7, "key": key("x86_64-linux", "7" * 40), "ref": "refs/heads/main", "last_accessed_at": "2026-12-12T08:00:00Z"}
        self.assertEqual(stale.Entry(7, good["key"], "refs/heads/main", NOW), stale.parse_entry(json.dumps(good)))
        cases = {
            "not json": "it is not JSON",
            "5": "it is not an object",
            "null": "it is not an object",
            "[]": "it is not an object",
            json.dumps([1, good]): "it is not an object",
            json.dumps({**good, "last_accessed_at": None}): "its last_accessed_at is not a string",
            json.dumps({**good, "last_accessed_at": 5}): "its last_accessed_at is not a string",
            json.dumps({**good, "last_accessed_at": "yesterday"}): "its last_accessed_at is not a time",
            json.dumps({**good, "id": "7"}): "its id is not an integer",
            json.dumps({**good, "id": True}): "its id is not an integer",
            json.dumps({k: v for k, v in good.items() if k != "key"}): "its key is not a string",
            json.dumps({**good, "ref": None}): "its ref is not a string",
        }
        for line, why in cases.items():
            with self.subTest(line=line):
                reason = stale.parse_entry(line)
                self.assertIsInstance(reason, str)
                # A reason from an exception names it after the reason.
                self.assertTrue(reason == why or reason.startswith(f"{why} ("), reason)
        entries, skipped = stale.parse_entries(f"5\n\n{json.dumps(good)}\nnull\n")
        self.assertEqual([stale.parse_entry(json.dumps(good))], entries)
        self.assertEqual([("5", "it is not an object"), ("null", "it is not an object")], skipped)

    def test_a_prefix_or_suffix_that_could_match_too_much_is_refused(self) -> None:
        self.assertIsNone(stale.argument_problem(PREFIX, KEEP))
        # The shortest prefix taken is 7 characters, which is zig-v1-.
        self.assertIsNone(stale.argument_problem("zig-v1-", KEEP))
        for prefix, suffix in (("", KEEP), ("binary-size-base-v1-x86_64-linux", KEEP), ("b-", KEEP), ("zig-v-", KEEP), (PREFIX, ""), (PREFIX, "-e")):
            with self.subTest(prefix=prefix, suffix=suffix):
                self.assertIsNotNone(stale.argument_problem(prefix, suffix))


FAKE_GH = """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_GH_DIR/calls"
case "$*" in
  "api -X DELETE "*)
    id=$(printf '%s' "$*" | sed 's|.*/||')
    if grep -qx "$id" "$FAKE_GH_DIR/fail-delete" 2>/dev/null; then echo "HTTP 500" >&2; exit 1; fi
    exit 0 ;;
  "api --paginate repos/"*"/actions/caches?"*)
    if [ -f "$FAKE_GH_DIR/fail-list" ]; then echo "HTTP 504" >&2; exit 1; fi
    cat "$FAKE_GH_DIR/entries" ;;
  "api repos/"*"/actions/caches?"*) head -n 100 "$FAKE_GH_DIR/entries" ;;
  *) echo "fake gh refuses: $*" >&2; exit 1 ;;
esac
"""


def api_line(id: int, key: str, age: datetime.timedelta, ref: str = "refs/heads/main") -> str:
    accessed = (datetime.datetime.now(datetime.timezone.utc) - age).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    return json.dumps({"id": id, "key": key, "ref": ref, "last_accessed_at": accessed, "size_in_bytes": 1}) + "\n"


class ScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        gh = self.bin / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(gh.stat().st_mode | stat.S_IXUSR)

    def run_script(self, lines: list[str], *args: str, path: str | None = None) -> subprocess.CompletedProcess[str]:
        (self.tmp / "entries").write_text("".join(lines))
        env = {
            **os.environ,
            "PATH": path if path is not None else f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_DIR": str(self.tmp),
            "GITHUB_REPOSITORY": "vercel-labs/fx",
        }
        arguments = args or ("--prefix", PREFIX, f"--keep-suffix={KEEP}")
        return subprocess.run(
            [sys.executable, "-m", "scripts.delete_stale_caches", *arguments],
            cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=60,
        )

    def calls(self) -> list[str]:
        path = self.tmp / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def deleted(self) -> list[str]:
        return [call.rsplit("/", 1)[1] for call in self.calls() if call.startswith("api -X DELETE ")]

    def test_it_deletes_only_main_entries_of_the_prefix_not_read_for_12_hours(self) -> None:
        lines = [
            api_line(1, key("x86_64-linux", "1" * 40), hours(13)),
            api_line(2, key("x86_64-linux", "2" * 40), hours(11)),
            api_line(3, key("x86_64-linux", HEAD), hours(30)),
            api_line(4, key("x86_64-linux", "4" * 40), hours(40)),
        ]
        result = self.run_script(lines)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertTrue(
            self.calls()[0].startswith(f"api --paginate repos/vercel-labs/fx/actions/caches?key={PREFIX}&ref=refs/heads/main&"),
            self.calls(),
        )
        self.assertEqual(["1", "4"], self.deleted())
        self.assertIn(f"deleted {key('x86_64-linux', '1' * 40)}, last read 13.0 h ago", result.stdout)
        self.assertIn(f"{PREFIX}: 4 entries, 2 deleted, 0 not deleted, 2 kept, 0 items skipped", result.stdout)

    def test_it_reads_every_page(self) -> None:
        lines = [api_line(id, key("x86_64-linux", f"{id:040x}"), hours(20)) for id in range(1, 151)]
        result = self.run_script(lines)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual([str(id) for id in range(1, 151)], self.deleted())

    def test_a_failed_list_deletes_nothing_and_passes(self) -> None:
        (self.tmp / "fail-list").write_text("")
        result = self.run_script([api_line(1, key("x86_64-linux", "1" * 40), hours(20))])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual([], self.deleted())
        self.assertIn(f"::warning::could not list the cache entries under {PREFIX}, so every one stays: HTTP 504", result.stdout)

    def test_items_that_are_not_cache_entries_are_skipped_and_the_rest_pruned(self) -> None:
        good = json.loads(api_line(9, key("x86_64-linux", "9" * 40), hours(20)))
        bad = [
            "not json",
            "5",
            "null",
            "[]",
            json.dumps([1, good]),
            json.dumps({**good, "id": 10, "last_accessed_at": None}),
            json.dumps({**good, "id": 11, "last_accessed_at": 5}),
        ]
        result = self.run_script([*(line + "\n" for line in bad), json.dumps(good) + "\n"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stdout + result.stderr)
        self.assertEqual(["9"], self.deleted())
        for line in bad:
            with self.subTest(line=line):
                self.assertIn(f"::warning::skipped a listed item under {PREFIX}, because ", result.stdout)
                self.assertIn(f", so it stays: {line[:200]}\n", result.stdout)
        self.assertIn(f"{PREFIX}: 1 entries, 1 deleted, 0 not deleted, 0 kept, 7 items skipped", result.stdout)

    def test_a_time_that_overflows_utc_skips_only_that_line(self) -> None:
        good = json.loads(api_line(3, key("x86_64-linux", "3" * 40), hours(20)))
        lines = [
            api_line(1, key("x86_64-linux", "1" * 40), hours(20)),
            json.dumps({**good, "last_accessed_at": "0001-01-01T00:00:00+01:00"}) + "\n",
            json.dumps({**good, "last_accessed_at": "9999-12-31T23:59:59-01:00"}) + "\n",
            api_line(2, key("x86_64-linux", "2" * 40), hours(20)),
        ]
        result = self.run_script(lines)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("stopped", result.stdout)
        self.assertEqual(["1", "2"], self.deleted())
        self.assertEqual(2, result.stdout.count("because its last_accessed_at is not a time (OverflowError: date value out of range)"))
        self.assertIn(f"{PREFIX}: 2 entries, 2 deleted, 0 not deleted, 0 kept, 2 items skipped", result.stdout)

    def test_a_deeply_nested_line_skips_only_that_line(self) -> None:
        # Some Python versions raise RecursionError for this line, others read
        # it as a list; either way only this line is skipped.
        deep = "[" * 100_000 + "]" * 100_000
        lines = [
            api_line(1, key("x86_64-linux", "1" * 40), hours(20)),
            deep + "\n",
            api_line(2, key("x86_64-linux", "2" * 40), hours(20)),
        ]
        result = self.run_script(lines)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("stopped", result.stdout)
        self.assertEqual(["1", "2"], self.deleted())
        self.assertIn(f"{PREFIX}: 2 entries, 2 deleted, 0 not deleted, 0 kept, 1 items skipped", result.stdout)

    def test_an_exception_message_with_a_newline_prints_one_line(self) -> None:
        # A newline in an exception message, printed raw, would start a line
        # that GitHub reads as a workflow command.
        class Planted(Exception):
            pass

        marked = json.loads(api_line(3, key("x86_64-linux", "3" * 40), hours(20)))
        lines = [api_line(1, key("x86_64-linux", "1" * 40), hours(20)), json.dumps(marked) + "\n"]
        (self.tmp / "entries").write_text("".join(lines))
        real_loads = json.loads

        def loads(text: str) -> object:
            if '"id": 3,' in text:
                raise Planted("boom\n::error::x")
            return real_loads(text)

        env = {"PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}", "FAKE_GH_DIR": str(self.tmp), "GITHUB_REPOSITORY": "vercel-labs/fx"}
        output = io.StringIO()
        with mock.patch.dict(os.environ, env), mock.patch.object(stale.json, "loads", side_effect=loads), contextlib.redirect_stdout(output):
            self.assertEqual(0, stale.main(["--prefix", PREFIX, f"--keep-suffix={KEEP}"]))
        printed = output.getvalue().splitlines()
        self.assertEqual([], [line for line in printed if line.startswith("::error::")], printed)
        skips = [line for line in printed if line.startswith("::warning::skipped a listed item")]
        self.assertEqual(1, len(skips), printed)
        self.assertIn("because reading it raised Planted: boom\\x0a::error::x, so it stays", skips[0])
        self.assertEqual(["1"], self.deleted())

    def test_a_key_with_a_lone_surrogate_prints_escaped_and_the_prune_goes_on(self) -> None:
        # JSON can hold a lone surrogate, which a UTF-8 print refuses.
        odd = PREFIX + "0.17.1-\ud800" + "1" * 40
        lines = [
            json.dumps({**json.loads(api_line(1, key("x86_64-linux", "0" * 40), hours(20))), "key": odd}) + "\n",
            api_line(2, key("x86_64-linux", "2" * 40), hours(20)),
        ]
        result = self.run_script(lines)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("stopped", result.stdout)
        self.assertEqual(["1", "2"], self.deleted())
        self.assertIn(f"deleted {PREFIX}0.17.1-\\ud800{'1' * 40}, last read 20.0 h ago", result.stdout)

    def test_any_other_error_only_warns_and_passes(self) -> None:
        env_less = {key: value for key, value in os.environ.items() if key != "GITHUB_REPOSITORY"}
        result = subprocess.run(
            [sys.executable, "-m", "scripts.delete_stale_caches", "--prefix", PREFIX, f"--keep-suffix={KEEP}"],
            cwd=REPO_ROOT, env={**env_less, "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}", "FAKE_GH_DIR": str(self.tmp)},
            capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn(f"::warning::pruning {PREFIX} stopped, so the entries not yet deleted stay: KeyError('GITHUB_REPOSITORY')", result.stdout)
        self.assertEqual([], self.calls())

    def test_a_failed_delete_names_what_stays_and_goes_on(self) -> None:
        (self.tmp / "fail-delete").write_text("1\n")
        lines = [
            api_line(1, key("x86_64-linux", "1" * 40), hours(20)),
            api_line(2, key("x86_64-linux", "2" * 40), hours(20)),
        ]
        result = self.run_script(lines)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(["1", "2"], self.deleted())
        self.assertIn(f"::warning::could not delete {key('x86_64-linux', '1' * 40)}, last read 20.0 h ago, so it stays: HTTP 500", result.stdout)
        self.assertIn(f"{PREFIX}: 2 entries, 1 deleted, 1 not deleted, 1 kept, 0 items skipped", result.stdout)

    def test_a_missing_gh_deletes_nothing_and_passes(self) -> None:
        empty = self.tmp / "empty"
        empty.mkdir()
        result = self.run_script([], path=str(empty))
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("::warning::could not list the cache entries", result.stdout)

    def test_a_bad_prefix_fails_before_any_call(self) -> None:
        result = self.run_script([], "--prefix", "binary-size-base-v1-x86_64-linux", f"--keep-suffix={KEEP}")
        self.assertEqual(2, result.returncode, result.stdout + result.stderr)
        self.assertEqual([], self.calls())


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = BINARY_SIZE.read_text(encoding="utf-8")
        self.jobs = workflow_jobs(self.workflow)
        self.job = workflow_job(self.workflow, JOB)

    def test_the_job_runs_only_on_a_push_to_main_after_the_saves(self) -> None:
        self.assertTrue(has_line(self.job, "needs: compare", indent="    "))
        self.assertTrue(
            has_line(
                self.job,
                "if: ${{ !cancelled() && github.event_name == 'push' && github.ref == 'refs/heads/main' }}",
                indent="    ",
            )
        )
        # The workflow runs on pull requests and on pushes to main only.
        self.assertEqual(
            "  pull_request:\n  push:\n    branches: [main]\n",
            re.sub(r"(?m)^\s*(#.*)?\n", "", top_level_block(self.workflow, "on")),
        )

    def test_only_this_job_may_write_actions(self) -> None:
        self.assertTrue(has_line(self.job, "actions: write", indent="      "))
        self.assertTrue(has_line(top_level_block(self.workflow, "permissions"), "contents: read", indent="  "))
        for name, body in self.jobs.items():
            with self.subTest(job=name):
                self.assertEqual(name == JOB, "actions: write" in body)
        self.assertNotIn("actions: write", top_level_block(self.workflow, "permissions"))

    def test_it_prunes_every_target_the_push_saves_and_keeps_this_commit(self) -> None:
        compare = workflow_job(self.workflow, "compare")
        self.assertIn("""'["linux", "macos"]'""", compare)
        self.assertTrue(has_line(compare, "arch: [x86_64, aarch64]", indent="        "))
        self.assertIn("key: binary-size-base-v1-${{ env.TARGET }}-zig-${{ steps.zig-versions.outputs.head }}-${{ env.HEAD_SHA }}", compare)
        self.assertIn(f"          for target in {' '.join(TARGETS)}; do\n", self.job)
        self.assertIn('--prefix "binary-size-base-v1-$target-zig-"', self.job)
        self.assertIn('--keep-suffix="-$HEAD_SHA"', self.job)
        self.assertTrue(has_line(self.job, "HEAD_SHA: ${{ github.sha }}", indent="      "))

    def test_a_prune_step_that_no_longer_runs_its_script_is_found(self) -> None:
        # The step's `run:` became another key, whose block holds a deeper
        # copy of the line above the same script.
        broken = self.job.replace(
            PRUNE_STEP + "        run: |\n",
            PRUNE_STEP + "        with:\n          script: |\n            run: |\n",
            1,
        )
        self.assertNotEqual(self.job, broken)
        with self.assertRaisesRegex(ValueError, "no step line"):
            prune_script(broken)

    def test_a_failed_target_does_not_stop_the_others(self) -> None:
        # The step's own script, run as GitHub runs it (bash -e, pipefail),
        # with a python3 that fails for the first target and a fake gh that
        # lists one stale entry of each target.
        script = prune_script(self.job)
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            fake = folder / "bin"
            fake.mkdir()
            (fake / "gh").write_text(FAKE_GH)
            (fake / "python3").write_text(
                "#!/bin/sh\n"
                'case "$*" in *binary-size-base-v1-x86_64-linux-zig-*) echo "planted failure" >&2; exit 3 ;; esac\n'
                'exec "$REAL_PYTHON" "$@"\n'
            )
            for tool in ("gh", "python3"):
                (fake / tool).chmod(0o755)
            (folder / "entries").write_text("".join(api_line(id, key(target, f"{id:040x}"), hours(20)) for id, target in enumerate(TARGETS, 1)))
            (folder / "step.sh").write_text(script)
            env = {
                **os.environ,
                "PATH": f"{fake}{os.pathsep}{os.environ['PATH']}",
                "FAKE_GH_DIR": str(folder),
                "REAL_PYTHON": sys.executable,
                "GITHUB_REPOSITORY": "vercel-labs/fx",
                "HEAD_SHA": HEAD,
            }
            result = subprocess.run(
                ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(folder / "step.sh")],
                cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=120,
            )
            calls = (folder / "calls").read_text().splitlines()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("::warning::pruning the x86_64-linux entries failed; they stay", result.stdout)
        deleted = [call.rsplit("/", 1)[1] for call in calls if call.startswith("api -X DELETE ")]
        self.assertEqual(["2", "3", "4"], deleted)

    def test_no_size_check_waits_for_it(self) -> None:
        for name, body in self.jobs.items():
            with self.subTest(job=name):
                self.assertNotIn(JOB, body)


if __name__ == "__main__":
    unittest.main()
