"""The strict size check of `architecture` pull requests (size_rule.py), end to
end: fixture report.json files go through the real Binary Size reader
(size_report.fetch, with only `gh` faked) and run.py ci decides. Growth needs a
`Size reason:` line, 16 KB or more also needs the `size-ok` label, and a size
that cannot be read is unknown, never 0, and fails without that label."""

from __future__ import annotations

import json
import pathlib
import subprocess
from unittest import mock

import size_report
import size_rule
import test_run

BASE_SHA = "b" * 40
MERGE_SHA = "e" * 40
BASE_BYTES = 19_000_000
BODY = "Ticket: FXC-7\nKind: docs\nSize: see the report\n"
REAL_RUN = subprocess.run
REASON = "Size reason: adds the session table the TUI reads\n"


def report(target: str, delta: int) -> dict:
    """A report.json as .github/actions/binary-size-report writes it, for a
    merge commit whose first parent is the base it measured."""
    return {
        "target": target,
        "base": {"size_bytes": BASE_BYTES, "source_sha": BASE_SHA},
        "head": {"size_bytes": BASE_BYTES + delta, "source_sha": MERGE_SHA},
        "delta": {"size_bytes": delta},
    }


class StrictSizeTests(test_run.CiCase):
    def size_ci(self, labels: list[str], body: str, reports: dict[str, dict | None]) -> int:
        """Runs run.py ci on an `architecture` pull request whose Binary Size
        run uploaded `reports` (target -> report.json; None: no artifact)."""

        def download(argv: list[str], **kwargs: object) -> subprocess.CompletedProcess:
            # size_report's subprocess is the shared module, so the runner's
            # git calls come here too.
            if argv[:3] != ["gh", "run", "download"]:
                return REAL_RUN(argv, **kwargs)
            name, folder = argv[argv.index("-n") + 1], pathlib.Path(argv[argv.index("-D") + 1])
            target = next(t for t in size_report.TARGETS if size_report.artifact_name(t, 7) == name)
            if reports.get(target) is None:
                return subprocess.CompletedProcess(argv, 1, "", "no artifact matches any of the names")
            folder.mkdir(parents=True, exist_ok=True)
            (folder / "report.json").write_text(json.dumps(reports[target]), encoding="utf-8")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with (
            mock.patch.object(size_report, "find_run", return_value=(5, "")),
            mock.patch.object(size_report.subprocess, "run", side_effect=download),
            mock.patch.object(size_report, "first_parent", return_value=BASE_SHA),
        ):
            return self.ci(["architecture", *labels], body)

    def both(self, delta: int) -> dict[str, dict | None]:
        return {target: report(target, delta) for target in size_report.TARGETS}

    def shown(self) -> str:
        return self.summary.read_text(encoding="utf-8")

    def test_planted_growth_of_20000_bytes_with_no_label_fails(self) -> None:
        self.assertEqual(1, self.size_ci([], BODY + REASON, self.both(20_000)))
        summary = self.shown()
        self.assertIn("x86_64-linux: +20,000 bytes", summary)
        self.assertIn("grows 20,000 bytes, 16 KB or more, and needs the `size-ok` label", summary)

    def test_growth_of_20000_bytes_with_a_reason_and_the_label_passes(self) -> None:
        self.assertEqual(0, self.size_ci([size_rule.OK_LABEL], BODY + REASON, self.both(20_000)))

    def test_planted_growth_of_20000_bytes_with_the_label_and_no_reason_fails(self) -> None:
        self.assertEqual(1, self.size_ci([size_rule.OK_LABEL], BODY, self.both(20_000)))
        self.assertIn("needs exactly one filled `Size reason:` line", self.shown())

    def test_growth_of_100_bytes_with_a_reason_passes(self) -> None:
        self.assertEqual(0, self.size_ci([], BODY + REASON, self.both(100)))
        self.assertIn("x86_64-linux: +100 bytes", self.shown())

    def test_planted_growth_of_100_bytes_with_no_reason_fails(self) -> None:
        self.assertEqual(1, self.size_ci([], BODY, self.both(100)))
        self.assertIn("grows 100 bytes and needs exactly one filled `Size reason:` line", self.shown())

    def test_planted_growth_of_1_byte_with_no_reason_fails(self) -> None:
        self.assertEqual(1, self.size_ci([], BODY, self.both(1)))
        self.assertIn("grows 1 bytes and needs exactly one filled `Size reason:` line", self.shown())

    def test_planted_growth_on_one_target_only_fails(self) -> None:
        reports = {"x86_64-linux": report("x86_64-linux", -50), "aarch64-linux": report("aarch64-linux", 8)}
        self.assertEqual(1, self.size_ci([], BODY, reports))
        self.assertIn("aarch64-linux grows 8 bytes", self.shown())

    def test_planted_empty_two_or_commented_reason_lines_fail(self) -> None:
        for body in (BODY + "Size reason:   \n", BODY + REASON + REASON, BODY + "<!-- Size reason: x -->\n"):
            with self.subTest(body=body):
                self.assertEqual(1, self.size_ci([], body, self.both(100)))

    def test_no_growth_needs_no_reason(self) -> None:
        for delta in (0, -4_096):
            with self.subTest(delta=delta):
                self.assertEqual(0, self.size_ci([], BODY, self.both(delta)))

    def test_16_kb_is_the_label_threshold(self) -> None:
        self.assertEqual(16 * 1024, size_rule.LABEL_GROWTH_BYTES)
        self.assertEqual(0, self.size_ci([], BODY + REASON, self.both(16 * 1024 - 1)))
        self.assertEqual(1, self.size_ci([], BODY + REASON, self.both(16 * 1024)))

    def test_planted_missing_base_is_unknown_never_zero_and_fails(self) -> None:
        self.assertEqual(1, self.size_ci([], BODY + REASON, {"x86_64-linux": None, "aarch64-linux": report("aarch64-linux", 0)}))
        summary = self.shown()
        self.assertIn("x86_64-linux: unknown (no binary-size-evidence-linux-x86_64-7 in run 5", summary)
        self.assertNotIn("x86_64-linux: +0 bytes", summary)
        self.assertIn("x86_64-linux: the size is unknown", summary)

    def test_planted_stale_base_is_unknown_and_fails(self) -> None:
        # The measured merge commit's first parent is not the report's base,
        # so main's own changes are in the delta.
        stale = size_report.read_report("x86_64-linux", self.write_report(report("x86_64-linux", -10)), lambda sha: "c" * 40)
        self.assertIsNone(stale.delta_bytes)
        problems = size_rule.problems([stale, size_report.TargetSize("aarch64-linux", 0, 1, 1, "")], set(), BODY)
        self.assertEqual(1, len(problems), problems)
        self.assertIn("x86_64-linux: the size is unknown", problems[0])

    def test_an_unknown_size_with_the_label_passes(self) -> None:
        self.assertEqual(0, self.size_ci([size_rule.OK_LABEL], BODY, {"x86_64-linux": None, "aarch64-linux": None}))

    def test_planted_missing_target_counts_as_unknown(self) -> None:
        only_one = [size_report.TargetSize("x86_64-linux", 0, 1, 1, "")]
        self.assertEqual(["aarch64-linux: the size is unknown (no report for this target); the binary may have grown, "
                          "so it must be measured, or the `size-ok` label accepts it"], size_rule.problems(only_one, set(), BODY))

    def test_a_reason_without_growth_is_fine(self) -> None:
        self.assertEqual(0, self.size_ci([], BODY + REASON, self.both(-1)))

    def write_report(self, body: dict) -> pathlib.Path:
        path = self.repo.root.parent / f"{self.repo.root.name}-report.json"
        self.addCleanup(path.unlink, missing_ok=True)
        path.write_text(json.dumps(body), encoding="utf-8")
        return path

    def test_the_template_names_the_reason_line_and_the_label(self) -> None:
        template = (test_run.REPO_ROOT / ".github" / "pull_request_template.md").read_text(encoding="utf-8")
        self.assertIn(f"`{size_rule.REASON_FIELD}:`", template)
        self.assertIn(f"`{size_rule.OK_LABEL}`", template)
        # A comment line, so it never counts as a filled reason.
        self.assertEqual([], [line for line in template.split("\n") if line.startswith(f"{size_rule.REASON_FIELD}:")])
