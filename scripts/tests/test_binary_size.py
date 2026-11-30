from __future__ import annotations

import json
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

from scripts.binary_size import (
    BinarySizeError,
    append_delta_table,
    build_report,
    markdown_report,
    parse_macho_sections,
)


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "binary-size.yml"


class BinarySizeCliTests(unittest.TestCase):
    def test_empty_delta_table_uses_generic_message(self) -> None:
        lines: list[str] = []

        append_delta_table(lines, "## Segment changes", {})

        self.assertEqual(["", "## Segment changes", "", "No changes detected."], lines)

    def test_threshold_increase_emits_warning_and_exact_evidence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
            root = pathlib.Path(tmp)
            base_binary = root / "base-fx"
            head_binary = root / "head-fx"
            base_binary.write_bytes(b"b" * 100_000)
            head_binary.write_bytes(b"h" * 152_429)
            base_sections = root / "base-sections.txt"
            head_sections = root / "head-sections.txt"
            base_sections.write_text(
                "Segment __TEXT: 65536\n"
                "\tSection __text: 50000\n"
                "\ttotal 50000\n"
                "Segment __LINKEDIT: 32768\n"
                "total 98304\n",
                encoding="utf-8",
            )
            head_sections.write_text(
                "Segment __TEXT: 114688\n"
                "\tSection __text: 102429\n"
                "\ttotal 102429\n"
                "Segment __LINKEDIT: 32768\n"
                "total 147456\n",
                encoding="utf-8",
            )
            json_path = root / "report.json"
            markdown_path = root / "report.md"
            github_output = root / "github-output.txt"

            result = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "scripts.binary_size",
                    "--base-binary",
                    str(base_binary),
                    "--head-binary",
                    str(head_binary),
                    "--base-sections",
                    str(base_sections),
                    "--head-sections",
                    str(head_sections),
                    "--base-sha",
                    "a" * 40,
                    "--head-sha",
                    "b" * 40,
                    "--target",
                    "aarch64-macos",
                    "--warning-bytes",
                    "52429",
                    "--output-json",
                    str(json_path),
                    "--output-markdown",
                    str(markdown_path),
                    "--github-output",
                    str(github_output),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            report = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual(1, report["schema_version"])
            self.assertEqual("warning", report["status"])
            self.assertEqual(52_429, report["delta"]["size_bytes"])
            self.assertEqual(52_429, report["section_deltas_bytes"]["__TEXT.__text"])
            self.assertEqual(49_152, report["segment_deltas_bytes"]["__TEXT"])
            self.assertEqual(100_000, report["base"]["size_bytes"])
            self.assertEqual(152_429, report["head"]["size_bytes"])
            self.assertEqual("a" * 40, report["base"]["source_sha"])
            self.assertEqual("b" * 40, report["head"]["source_sha"])
            markdown = markdown_path.read_text(encoding="utf-8")
            self.assertIn("+52,429 bytes", markdown)
            self.assertIn("52,429 bytes (0.050000 MiB)", markdown)
            self.assertIn("## Segment changes", markdown)
            self.assertIn("| `__TEXT` | +49,152 |", markdown)
            self.assertIn("## Largest section changes", markdown)
            self.assertIn("| `__TEXT.__text` | +52,429 |", markdown)
            self.assertEqual(
                "warning=true\ndelta_bytes=52429\nstatus=warning\n",
                github_output.read_text(encoding="utf-8"),
            )

    def test_linux_report_attributes_elf_section_growth(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
            root = pathlib.Path(tmp)
            base_binary = root / "base-fx"
            head_binary = root / "head-fx"
            base_binary.write_bytes(b"b" * 100_000)
            head_binary.write_bytes(b"h" * 100_100)
            base_sections = root / "base-sections.txt"
            head_sections = root / "head-sections.txt"
            base_sections.write_text(
                f"{base_binary}  :\n"
                "section              size       addr\n"
                ".text               70000      16384\n"
                ".rodata             20000      86016\n"
                ".data                1000     106496\n"
                "Total               91000\n",
                encoding="utf-8",
            )
            head_sections.write_text(
                f"{head_binary}  :\n"
                "section              size       addr\n"
                ".text               70060      16384\n"
                ".rodata             20040      86016\n"
                ".data                1000     106496\n"
                "Total               91100\n",
                encoding="utf-8",
            )
            json_path = root / "report.json"
            markdown_path = root / "report.md"

            result = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "scripts.binary_size",
                    "--base-binary",
                    str(base_binary),
                    "--head-binary",
                    str(head_binary),
                    "--base-sections",
                    str(base_sections),
                    "--head-sections",
                    str(head_sections),
                    "--base-sha",
                    "a" * 40,
                    "--head-sha",
                    "b" * 40,
                    "--target",
                    "x86_64-linux",
                    "--output-json",
                    str(json_path),
                    "--output-markdown",
                    str(markdown_path),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            report = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual({}, report["segment_deltas_bytes"])
            self.assertEqual(60, report["section_deltas_bytes"][".text"])
            self.assertEqual(40, report["section_deltas_bytes"][".rodata"])
            self.assertIn("| `.text` | +60 |", markdown_path.read_text())

    def test_section_parser_rejects_duplicate_architecture_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
            report = pathlib.Path(tmp) / "sections.txt"
            report.write_text(
                "Segment __TEXT: 65536\n"
                "\tSection __text: 50000\n"
                "Segment __TEXT: 73728\n"
                "\tSection __text: 60000\n",
                encoding="utf-8",
            )

            with self.assertRaisesRegex(BinarySizeError, "duplicate segment __TEXT"):
                parse_macho_sections(report)

    def test_decrease_is_informational_and_named_explicitly(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
            root = pathlib.Path(tmp)
            base_binary = root / "base-fx"
            head_binary = root / "head-fx"
            base_binary.write_bytes(b"b" * 100)
            head_binary.write_bytes(b"h" * 90)
            base_sections = root / "base-sections.txt"
            head_sections = root / "head-sections.txt"
            base_sections.write_text("Segment __TEXT: 100\n", encoding="utf-8")
            head_sections.write_text("Segment __TEXT: 90\n", encoding="utf-8")

            report = build_report(
                base_binary=base_binary,
                head_binary=head_binary,
                base_sections=base_sections,
                head_sections=head_sections,
                base_sha="a" * 40,
                head_sha="b" * 40,
                target="aarch64-macos",
                warning_bytes=52_429,
            )

            delta = report["delta"]
            self.assertIsInstance(delta, dict)
            assert isinstance(delta, dict)
            self.assertEqual("ok", report["status"])
            self.assertEqual("decrease", delta.get("direction"))
            self.assertIn(
                "The PR binary is smaller than the base binary.",
                markdown_report(report),
            )

    def test_section_parser_requires_executable_text_segment(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
            report = pathlib.Path(tmp) / "sections.txt"
            report.write_text("Segment __DATA: 16384\n", encoding="utf-8")

            with self.assertRaisesRegex(BinarySizeError, "missing __TEXT segment"):
                parse_macho_sections(report)


# The indent of each compare job key the tests read.
JOB_KEY_INDENT = {
    "name": 4,
    "runs-on": 4,
    "os": 8,
    "arch": 8,
    "BASE_SHA": 6,
    "HEAD_SHA": 6,
    "TARGET": 6,
    "SECTION_FORMAT": 6,
    "EXPECTED_FILE": 6,
}


def workflow_value(workflow: str, key: str) -> str:
    """Returns the one value the compare job gives `key`, such as `runs-on`."""
    indent = " " * JOB_KEY_INDENT[key]
    values = re.findall(rf"^{indent}{re.escape(key)}: (.+)$", workflow, re.MULTILINE)
    if len(values) != 1:
        raise AssertionError(f"{key} appears {len(values)} times in the workflow")
    return values[0]


def evaluate_expression(expression: str, context: dict[str, str]) -> object:
    """Evaluates the subset of GitHub expression syntax the workflow uses.

    `&&` and `||` return an operand, as Python's `and` and `or` do, so a
    straight translation keeps their meaning.
    """
    python = re.sub(
        r"\b(?:github|matrix)\.[a-z_]+\b",
        lambda match: repr(context[match.group(0)]),
        expression,
    )
    python = python.replace("&&", " and ").replace("||", " or ")
    functions = {"fromJSON": json.loads, "format": lambda template, *args: template.format(*args)}
    return eval(python, {"__builtins__": {}}, functions)  # noqa: S307 - the workflow text is trusted


def expand_template(template: str, context: dict[str, str]) -> str:
    return re.sub(
        r"\$\{\{(.+?)\}\}",
        lambda match: str(evaluate_expression(match.group(1), context)),
        template,
    )


def size_jobs(workflow: str, event_name: str) -> list[dict[str, str]]:
    """Expands the compare job's matrix for one event, as GitHub would."""
    event = {"github.event_name": event_name}
    os_values = evaluate_expression(workflow_value(workflow, "os").removeprefix("${{").removesuffix("}}"), event)
    arch_values = workflow_value(workflow, "arch").strip("[]").split(", ")
    jobs = []
    for os_value in os_values:
        for arch in arch_values:
            context = {**event, "matrix.os": os_value, "matrix.arch": arch}
            jobs.append(
                {
                    key: expand_template(workflow_value(workflow, key), context)
                    for key in ("name", "runs-on", "TARGET", "SECTION_FORMAT", "EXPECTED_FILE")
                }
            )
    return jobs


LINUX_SIZE_JOBS = [
    {
        "name": "ReleaseSafe delta (linux-x86_64)",
        "runs-on": "ubuntu-24.04",
        "TARGET": "x86_64-linux",
        "SECTION_FORMAT": "elf",
        "EXPECTED_FILE": "ELF 64-bit LSB.*x86-64",
    },
    {
        "name": "ReleaseSafe delta (linux-aarch64)",
        "runs-on": "ubuntu-24.04-arm",
        "TARGET": "aarch64-linux",
        "SECTION_FORMAT": "elf",
        "EXPECTED_FILE": "ELF 64-bit LSB.*ARM aarch64",
    },
]

MACOS_SIZE_JOBS = [
    {
        "name": "ReleaseSafe delta (macos-x86_64)",
        "runs-on": "macos-15-intel",
        "TARGET": "x86_64-macos",
        "SECTION_FORMAT": "macho",
        "EXPECTED_FILE": "Mach-O 64-bit executable x86_64",
    },
    {
        "name": "ReleaseSafe delta (macos-aarch64)",
        "runs-on": "macos-15",
        "TARGET": "aarch64-macos",
        "SECTION_FORMAT": "macho",
        "EXPECTED_FILE": "Mach-O 64-bit executable arm64",
    },
]


def checkout_fetches_full_history(workflow: str) -> bool:
    """The compare job checks out every commit, so the base commit is there."""
    return re.search(r"^          fetch-depth: 0(?:[ \t]+(?:#.*)?)?$", workflow, re.MULTILINE) is not None


# The step gates the workflow tests check: the cache save on a push, the
# base measurement, and the comparison.
GATE_LINES = (
    "if: github.event_name == 'push'",
    "if: steps.base-cache.outputs.cache-hit == 'true' || steps.base-build.outputs.built == 'true'",
    "if: steps.base.outcome == 'success'",
)


def has_line(text: str, line: str) -> bool:
    """Whether `line` is a whole YAML line of `text`, maybe with a comment
    after it; a commented-out line does not count."""
    return re.search(rf"(?m)^[ \t]*{re.escape(line)}(?:[ \t]+(?:#.*)?)?$", text) is not None


def reads_contents(workflow: str) -> bool:
    """The workflow token gets read access to the repository contents."""
    return re.search(r"^permissions:\n  contents: read(?:[ \t]+(?:#.*)?)?$", workflow, re.MULTILINE) is not None


class BinarySizeWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.assertTrue(WORKFLOW_PATH.is_file(), "binary-size workflow is missing")
        self.workflow = WORKFLOW_PATH.read_text(encoding="utf-8")

    def test_pull_request_measures_only_the_linux_targets(self) -> None:
        self.assertEqual(LINUX_SIZE_JOBS, size_jobs(self.workflow, "pull_request"))

    def test_push_to_main_measures_every_release_target(self) -> None:
        self.assertEqual(LINUX_SIZE_JOBS + MACOS_SIZE_JOBS, size_jobs(self.workflow, "push"))

    def test_expected_file_patterns_match_real_file_output(self) -> None:
        samples = {
            "x86_64-linux": "fx: ELF 64-bit LSB executable, x86-64, version 1 (SYSV), statically linked, stripped",
            "aarch64-linux": "fx: ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, stripped",
            "x86_64-macos": "fx: Mach-O 64-bit executable x86_64",
            "aarch64-macos": "fx: Mach-O 64-bit executable arm64",
        }
        for job in LINUX_SIZE_JOBS + MACOS_SIZE_JOBS:
            for target, sample in samples.items():
                matches = re.search(job["EXPECTED_FILE"], sample) is not None
                self.assertEqual(target == job["TARGET"], matches, (job["TARGET"], target))

    def test_base_is_the_pull_request_base_or_the_previous_main_commit(self) -> None:
        self.assertEqual(
            "${{ github.event.pull_request.base.sha || github.event.before }}",
            workflow_value(self.workflow, "BASE_SHA"),
        )
        self.assertEqual("${{ github.sha }}", workflow_value(self.workflow, "HEAD_SHA"))

    def test_main_saves_its_binary_under_the_key_pull_requests_restore(self) -> None:
        keys = re.findall(r"^ *key: (.+)$", self.workflow, re.MULTILINE)
        self.assertEqual(
            [
                "binary-size-base-v1-${{ env.TARGET }}-zig-${{ steps.zig-versions.outputs.head }}-${{ env.HEAD_SHA }}",
                "binary-size-base-v1-${{ env.TARGET }}-zig-${{ steps.zig-versions.outputs.base }}-${{ env.BASE_SHA }}",
            ],
            keys,
        )
        save = self.workflow.index("uses: actions/cache/save@v4")
        self.assertTrue(has_line(self.workflow[save - 200 : save], "if: github.event_name == 'push'"))

    def test_main_saves_from_the_path_pull_requests_restore(self) -> None:
        # actions/cache folds the path list into the cache version, so a save
        # and a restore with different paths never meet.
        cache_steps = re.findall(
            r"uses: actions/cache/(save|restore)@v4\n\s+(?:id: [\w-]+\n\s+)?with:\n\s+path: (.+)\n",
            self.workflow,
        )
        self.assertEqual(
            [
                ("save", "${{ runner.temp }}/fx-binary-size-base-bin"),
                ("restore", "${{ runner.temp }}/fx-binary-size-base-bin"),
            ],
            cache_steps,
        )
        keep = self.workflow.index("- name: Keep head binary for later pull requests")
        save = self.workflow.index("uses: actions/cache/save@v4")
        self.assertIn('"$RUNNER_TEMP/fx-binary-size-base-bin/fx"', self.workflow[keep:save])

    def test_a_base_that_does_not_build_warns_and_skips_the_comparison(self) -> None:
        self.assertIn("::warning title=Base commit does not build::", self.workflow)
        self.assertIn('echo "built=false" >> "$GITHUB_OUTPUT"', self.workflow)
        for gate in GATE_LINES[1:]:
            self.assertTrue(has_line(self.workflow, gate), gate)

    def test_a_commented_out_step_gate_is_not_a_gate(self) -> None:
        save = self.workflow.index("uses: actions/cache/save@v4")
        push_gate = self.workflow.rindex(GATE_LINES[0], 0, save)
        broken = self.workflow[:push_gate] + "# " + self.workflow[push_gate:]
        self.assertFalse(has_line(broken[save - 200 : save + 2], GATE_LINES[0]))
        for gate in GATE_LINES[1:]:
            with self.subTest(gate):
                broken = re.sub(rf"(?m)^([ \t]+){re.escape(gate)}$", lambda m: f"{m.group(1)}# {gate}", self.workflow, count=1)
                self.assertNotEqual(self.workflow, broken)
                self.assertFalse(has_line(broken, gate))

    def test_the_full_history_check_sees_a_commented_out_depth(self) -> None:
        self.assertFalse(checkout_fetches_full_history(self.workflow.replace("fetch-depth: 0", "# fetch-depth: 0")))

    def test_the_permissions_check_sees_a_commented_out_read_scope(self) -> None:
        self.assertTrue(reads_contents(self.workflow))
        self.assertFalse(reads_contents(self.workflow.replace("  contents: read", "  # contents: read")))
        self.assertFalse(reads_contents(self.workflow.replace("  contents: read", "  contents: write")))

    def test_workflow_builds_measures_and_reports_both_commits(self) -> None:
        workflow = self.workflow
        self.assertNotIn("pull_request_target", workflow)
        self.assertTrue(reads_contents(workflow))
        self.assertTrue(checkout_fetches_full_history(workflow))
        self.assertIn('test "$(git rev-parse HEAD)" = "$HEAD_SHA"', workflow)
        self.assertIn(
            'test "$(git -C "$base_worktree" rev-parse HEAD)" = "$BASE_SHA"',
            workflow,
        )
        self.assertEqual(2, workflow.count('-Dtarget="$TARGET"'))
        self.assertEqual(2, workflow.count("-Doptimize=ReleaseSafe"))
        self.assertGreaterEqual(workflow.count("size -m"), 2)
        self.assertGreaterEqual(workflow.count("size -A -d"), 2)
        self.assertIn("python3 -m scripts.binary_size", workflow)
        self.assertIn("$GITHUB_STEP_SUMMARY", workflow)
        self.assertIn("::warning title=Binary size increase::", workflow)
        self.assertIn("binary-size-evidence-${{ env.EVIDENCE_NAME }}", workflow)
        self.assertIn("binary-size-binaries-${{ env.EVIDENCE_NAME }}", workflow)


if __name__ == "__main__":
    unittest.main()
