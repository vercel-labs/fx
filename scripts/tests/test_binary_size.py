from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

from scripts.tests.workflow_text import (
    comment_out,
    first_code_line,
    has_line,
    permissions_entries,
    run_script,
    step_index,
    workflow_job,
    workflow_step,
)

from scripts import binary_size, binary_size_attribution, zig_text
from scripts.binary_size import (
    CEILINGS_FILE,
    ENFORCE_BUDGET,
    FAIL_GROWTH_BYTES,
    KIB,
    MIB,
    NEAR_CEILING_HEADROOM_BYTES,
    WARN_GROWTH_BYTES,
    BinarySizeError,
    append_delta_table,
    build_report,
    judge_budget,
    load_ceilings,
    markdown_report,
    parse_changed_files,
    parse_macho_sections,
)
from scripts.binary_size_attribution import (
    diff_symbol_sizes,
    format_attribution_markdown,
    namespace_of,
    parse_nm_symbols,
    read_elf64_function_symbols,
    zig_build_argv,
)


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "pr.yml"
NIGHTLY_WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "nightly.yml"
REPORT_ACTION_PATH = REPO_ROOT / ".github" / "actions" / "binary-size-report" / "action.yml"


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
                    "--no-enforce",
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
            self.assertIn("52,429 bytes (0.050000 MiB, 51.20 KiB)", markdown)
            self.assertIn("## Segment changes", markdown)
            self.assertIn("| `__TEXT` | +49,152 |", markdown)
            self.assertIn("## Largest section changes", markdown)
            self.assertIn("| `__TEXT.__text` | +52,429 |", markdown)
            self.assertEqual(
                "warning=true\nneeds_attribution=true\nwould_fail=true\ndelta_bytes=52429\nstatus=warning\n",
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
            base_sections.write_text("Segment __TEXT: 100\n\tSection __text: 100\n", encoding="utf-8")
            head_sections.write_text("Segment __TEXT: 90\n\tSection __text: 90\n", encoding="utf-8")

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


# The indent of each job key the tests read.
JOB_KEY_INDENT = {
    "name": 4,
    "runs-on": 4,
    "timeout-minutes": 4,
    "os": 8,
    "arch": 8,
    "BASE_SHA": 6,
    "HEAD_SHA": 6,
    "TARGET": 6,
    "SECTION_FORMAT": 6,
    "EXPECTED_FILE": 6,
    "EVIDENCE_NAME": 6,
}


def workflow_value(job: str, key: str) -> str:
    """Returns the one value a job's text gives `key`, such as `runs-on`."""
    indent = " " * JOB_KEY_INDENT[key]
    values = re.findall(rf"^{indent}{re.escape(key)}: (.+)$", job, re.MULTILINE)
    if len(values) != 1:
        raise AssertionError(f"{key} appears {len(values)} times in the job")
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


def size_jobs(job: str, event_name: str) -> list[dict[str, str]]:
    """Expands a job's matrix for one event, as GitHub would. A job with no
    `os` in its matrix gets `matrix.os` from its name."""
    event = {"github.event_name": event_name}
    if re.search(r"^        os: ", job, re.MULTILINE):
        os_values = evaluate_expression(workflow_value(job, "os").removeprefix("${{").removesuffix("}}"), event)
    else:
        os_values = [None]
    arch_values = workflow_value(job, "arch").strip("[]").split(", ")
    jobs = []
    for os_value in os_values:
        for arch in arch_values:
            context = {**event, "matrix.arch": arch}
            if os_value is not None:
                context["matrix.os"] = os_value
            jobs.append(
                {
                    key: expand_template(workflow_value(job, key), context)
                    for key in ("name", "runs-on", "TARGET", "SECTION_FORMAT", "EXPECTED_FILE")
                }
            )
    return jobs


def measured_on_linux(jobs: list[dict[str, str]]) -> list[dict[str, str]]:
    return [job for job in jobs if job["TARGET"].endswith("-linux")]


def built_for_macos(jobs: list[dict[str, str]]) -> list[dict[str, str]]:
    """The compare rows that only build a macOS target, with the keys that
    matter for a build."""
    return [
        {key: job[key] for key in ("name", "runs-on", "TARGET")}
        for job in jobs
        if job["TARGET"].endswith("-macos")
    ]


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

# The compare rows that build the macOS targets on Linux. A Linux cross build
# with the workflow's flags gives the same bytes as a build on macOS.
MACOS_BUILD_JOBS = [
    {
        "name": "ReleaseSafe build (macos-x86_64)",
        "runs-on": "ubuntu-24.04",
        "TARGET": "x86_64-macos",
    },
    {
        "name": "ReleaseSafe build (macos-aarch64)",
        "runs-on": "ubuntu-24.04",
        "TARGET": "aarch64-macos",
    },
]

# The macos job's rows, which measure and run the binaries on macOS.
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


# The step gates the workflow tests check: the cache save on a push and the
# base measurement in the workflow, and the comparison in the report action.
# The cache save step; its push gate keeps pull requests from saving.
BASE_STEP = "      - name: Name the base commit\n"
SAVE_STEP = "      - name: Save head binary\n"
KEEP_STEP = "      - name: Keep head binary for later pull requests\n"
SAVE_USES = "        uses: actions/cache/save@0057852bfaa89a56745cba8c7296529d2fc39830 # v4\n"


def keep_before_save(workflow: str) -> str:
    """The text from the step that keeps the head binary to the first cache
    save. The save step must be there as its whole `uses:` line at its step
    key indent, so a save that is gone raises instead of ending the text at a
    comment of it. The text ends at the first other line that names a cache
    save, in any form, so a second save before the copy cuts it short (RULES M2);
    a comment line is not a save."""
    keep = step_index(workflow, KEEP_STEP)
    step_index(workflow, SAVE_USES)
    return workflow[keep : max(keep, first_code_line(workflow, "actions/cache/save@"))]

GATE_LINES = (
    "if: github.event_name == 'push'",
    "if: steps.base-cache.outputs.cache-hit == 'true' || steps.base-build.outputs.built == 'true'",
)
REPORT_GATE_LINES = (
    "if: inputs.has-base == 'true'",
    "if: steps.base.outcome == 'success'",
)
REPORT_ACTION = "uses: ./.github/actions/binary-size-report"
MACOS_INPUT = "binary-size-input-${{ env.EVIDENCE_NAME }}"


def action_step(action: str, name: str) -> str:
    """Returns the text of the composite action step named `name`, up to the
    next step. Composite steps sit at four spaces, not a workflow's six."""
    start = step_index(action, f"    - name: {name}\n")
    later = re.compile(r"^    - ", re.MULTILINE).search(action, start + 1)
    return action[start : len(action) if later is None else later.start()]


def reads_contents(workflow: str) -> bool:
    """The workflow token gets read access to the repository contents: the
    workflow's own permissions: block, read by permissions_entries, sets
    `contents: read`."""
    return (permissions_entries(workflow, "") or {}).get("contents") == "read"


class ActionStepTests(unittest.TestCase):
    def test_a_deeper_copy_of_the_step_line_is_not_the_step(self) -> None:
        # A workflow-depth `- name:` line, as in a
        # block scalar, holds the composite step's line as a substring.
        doc = "    - name: Doc\n      run: |\n        - name: Smoke\n"
        step = "    - name: Smoke\n      run: fx --version\n"
        self.assertEqual(step, action_step(f"runs:\n  steps:\n{doc}{step}", "Smoke"))


COMPARE_STEP = "Compare binary sizes"
# macOS runners run `shell: bash` steps with /bin/bash 3.2, where "${a[@]}" or
# "${a[*]}" of an empty array is an unbound variable under `set -u`. Only the
# guarded form expands to nothing there.
UNGUARDED_ARRAY = re.compile(r"\$\{\w+\[[@*]\]\}")
GUARDED_ARRAY = re.compile(r"\$\{(\w+)\[([@*])\]\+\"\$\{\1\[\2\]\}\"\}")
FAKE_PYTHON = "#!/bin/sh\nprintf '%s\\0' \"$@\" > \"$ARGS_FILE\"\n"


def bash_shells() -> list[str]:
    """Each distinct bash to run a step's script with: the one on PATH and
    /bin/bash, which on a Mac is the 3.2 that macOS runners use."""
    shells: dict[str, str] = {}
    for shell in (shutil.which("bash"), "/bin/bash"):
        if shell is not None and pathlib.Path(shell).is_file():
            shells.setdefault(str(pathlib.Path(shell).resolve()), shell)
    return list(shells.values())


def run_compare_step(shell: str, tmp: pathlib.Path, event: str, changed_files: str) -> list[str]:
    """Runs the action's comparison script with `shell` and a fake python3,
    and returns the arguments the script passed to it."""
    script = run_script(action_step(REPORT_ACTION_PATH.read_text(encoding="utf-8"), COMPARE_STEP), "      ")
    bin_dir = tmp / "bin"
    bin_dir.mkdir()
    fake = bin_dir / "python3"
    fake.write_text(FAKE_PYTHON, encoding="utf-8")
    fake.chmod(0o755)
    args_file = tmp / "args"
    env = {
        "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
        "ARGS_FILE": str(args_file),
        "RUNNER_TEMP": str(tmp),
        "GITHUB_OUTPUT": str(tmp / "output"),
        "GITHUB_STEP_SUMMARY": str(tmp / "summary"),
        "BASE_SHA": "base",
        "HEAD_SHA": "head",
        "TARGET": "x86_64-macos",
        "EVENT_NAME": event,
        "CHANGED_FILES": changed_files,
        "CEILINGS_PATH": "scripts/binary-size-ceilings.json",
    }
    result = subprocess.run([shell, "-c", script], env=env, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise AssertionError(f"{shell} exited {result.returncode}: {result.stderr}")
    return args_file.read_text(encoding="utf-8").split("\0")[:-1]


def unguarded_array_expansions(script: str) -> list[str]:
    """Each whole-array expansion in `script` that bash 3.2 refuses for an
    empty array under `set -u`."""
    return UNGUARDED_ARRAY.findall(GUARDED_ARRAY.sub("", script))


class UnguardedArrayTests(unittest.TestCase):
    def test_only_the_quoted_guarded_form_passes(self) -> None:
        self.assertEqual([], unguarded_array_expansions('run ${args[@]+"${args[@]}"}'))
        self.assertEqual([], unguarded_array_expansions('run ${args[*]+"${args[*]}"}'))
        for script in (
            'run "${args[@]}"',
            'run "${args[*]}"',
            "run ${args[@]+${args[@]}}",
            "run ${args[*]+${args[*]}}",
        ):
            with self.subTest(script=script):
                self.assertNotEqual([], unguarded_array_expansions(script))


class CompareStepShellTests(unittest.TestCase):
    def shells(self) -> list[str]:
        shells = bash_shells()
        self.assertTrue(shells, "no bash to run the step's script with")
        return shells

    def test_array_expansions_are_guarded_for_macos_bash(self) -> None:
        action = REPORT_ACTION_PATH.read_text(encoding="utf-8")
        script = run_script(action_step(action, COMPARE_STEP), "      ")
        self.assertEqual([], unguarded_array_expansions(script), 'write ${name[@]+"${name[@]}"} for macOS bash 3.2')

    def test_push_without_extra_arguments_runs_in_every_bash(self) -> None:
        for shell in self.shells():
            with self.subTest(shell=shell), tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
                args = run_compare_step(shell, pathlib.Path(tmp), "push", "")
                self.assertEqual(["-m", "scripts.binary_size"], args[:2])
                self.assertNotIn("--growth-label", args)
                self.assertNotIn("--changed-files", args)
                self.assertEqual("--output-json", args[args.index("push") + 1])

    def test_pull_request_passes_the_changed_files(self) -> None:
        for shell in self.shells():
            with self.subTest(shell=shell), tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
                changed = str(pathlib.Path(tmp) / "changed files.txt")
                args = run_compare_step(shell, pathlib.Path(tmp), "pull_request", changed)
                at = args.index("pull_request") + 1
                self.assertNotIn("--growth-label", args)
                self.assertEqual(["--changed-files", changed, "--output-json"], args[at : at + 3])

    def test_merge_group_omits_changed_files_and_growth_label(self) -> None:
        for shell in self.shells():
            with self.subTest(shell=shell), tempfile.TemporaryDirectory(prefix="fx-binary-size-") as tmp:
                changed = str(pathlib.Path(tmp) / "changed files.txt")
                args = run_compare_step(shell, pathlib.Path(tmp), "merge_group", changed)
                self.assertNotIn("--growth-label", args)
                self.assertNotIn("--changed-files", args)
                self.assertEqual("--output-json", args[args.index("merge_group") + 1])


class NoShellTests(unittest.TestCase):
    def test_the_step_tests_fail_when_no_bash_is_found(self) -> None:
        # With no bash, the loops would run nothing and pass.
        with unittest.mock.patch(f"{__name__}.bash_shells", return_value=[]):
            for name in (
                "test_push_without_extra_arguments_runs_in_every_bash",
                "test_pull_request_passes_the_changed_files",
                "test_merge_group_omits_changed_files_and_growth_label",
            ):
                with self.subTest(name=name):
                    result = unittest.TestResult()
                    CompareStepShellTests(name).run(result)
                    self.assertEqual(1, len(result.failures), result.failures)


class BinarySizeWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.assertTrue(WORKFLOW_PATH.is_file(), "pr workflow is missing")
        self.assertTrue(NIGHTLY_WORKFLOW_PATH.is_file(), "nightly workflow is missing")
        self.assertTrue(REPORT_ACTION_PATH.is_file(), "binary-size-report action is missing")
        self.workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.nightly = NIGHTLY_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.report = REPORT_ACTION_PATH.read_text(encoding="utf-8")
        self.compare = workflow_job(self.workflow, "binary-size")
        self.macos_build = workflow_job(self.nightly, "binary-size-macos-build")
        self.macos = workflow_job(self.nightly, "binary-size-macos")

    def test_pull_request_measures_only_the_linux_targets(self) -> None:
        self.assertTrue(has_line(self.compare, "arch: [x86_64, aarch64]", "        "))
        self.assertIn("TARGET: ${{ matrix.arch }}-linux", self.compare)
        self.assertNotIn("macos", workflow_value(self.compare, "TARGET"))

    def test_nightly_measures_the_macos_targets(self) -> None:
        self.assertTrue(has_line(self.macos_build, "arch: [x86_64, aarch64]", "        "))
        self.assertIn("TARGET: ${{ matrix.arch }}-macos", self.macos_build)
        self.assertTrue(has_line(self.macos, "needs: binary-size-macos-build", "    "))
        self.assertTrue(has_line(self.macos, "arch: [x86_64, aarch64]", "        "))

    def test_expected_file_patterns_match_real_file_output(self) -> None:
        samples = {
            "x86_64-linux": "fx: ELF 64-bit LSB executable, x86-64, version 1 (SYSV), statically linked, stripped",
            "aarch64-linux": "fx: ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, stripped",
            "x86_64-macos": "fx: Mach-O 64-bit executable x86_64",
            "aarch64-macos": "fx: Mach-O 64-bit executable arm64",
        }
        measuring = LINUX_SIZE_JOBS + MACOS_SIZE_JOBS
        for job in measuring:
            for target, sample in samples.items():
                matches = re.search(job["EXPECTED_FILE"], sample) is not None
                self.assertEqual(target == job["TARGET"], matches, (job["TARGET"], target))

    def name_base(self, event: str, push_before: str) -> subprocess.CompletedProcess[str]:
        """Runs the compare job's "Name the base commit" step in a fixture
        repository whose HEAD is a pull request's merge commit. Returns the
        result, with the GITHUB_ENV text as its stdout."""
        step = workflow_step(self.compare, BASE_STEP)
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-base-") as tmp:
            root = pathlib.Path(tmp)
            (root / "scripts").mkdir()
            for name in ("ci-diff-base.sh", "clean-git.sh"):
                shutil.copy(REPO_ROOT / "scripts" / name, root / "scripts" / name)

            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
                     "-c", "commit.gpgsign=false", *args],
                    cwd=root, check=True, capture_output=True, text=True,
                ).stdout.strip()

            git("init", "-q", "-b", "main")
            git("commit", "-q", "--allow-empty", "-m", "recorded base")
            self.recorded = git("rev-parse", "HEAD")
            git("switch", "-q", "-c", "pr")
            git("commit", "-q", "--allow-empty", "-m", "pull request")
            git("switch", "-q", "main")
            git("commit", "-q", "--allow-empty", "-m", "main moved")
            self.main = git("rev-parse", "HEAD")
            git("switch", "-q", "--detach", "main")
            git("merge", "-q", "--no-ff", "--no-edit", "pr")
            env_file = root / "env"
            env_file.write_text("", encoding="utf-8")
            result = subprocess.run(
                ["bash", "-c", run_script(step, "        ")],
                cwd=root,
                env={**os.environ, "GITHUB_EVENT_NAME": event, "PUSH_BEFORE": push_before, "GITHUB_ENV": str(env_file)},
                capture_output=True, text=True, check=False, timeout=30,
            )
            return subprocess.CompletedProcess(result.args, result.returncode, env_file.read_text(encoding="utf-8"), result.stderr)

    def test_a_pull_request_measures_against_the_merge_commits_first_parent(self) -> None:
        # The base the pull request recorded lags behind main once main moves,
        # so its delta would include main's own changes.
        self.assertNotIn("pull_request.base.sha", self.compare)
        self.assertEqual([], re.findall(r"^      BASE_SHA:", self.compare, re.MULTILINE))
        step = workflow_step(self.compare, BASE_STEP)
        self.assertTrue(has_line(step, "PUSH_BEFORE: ${{ github.event.before }}"))
        self.assertIn('base="$(scripts/ci-diff-base.sh)"', step)
        self.assertLess(step_index(self.compare, BASE_STEP), step_index(self.compare, "      - name: Read Zig versions\n"))
        result = self.name_base("pull_request", "a" * 40)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"BASE_SHA={self.main}\n", result.stdout)
        self.assertNotIn(self.recorded, result.stdout)

    def test_a_push_measures_against_the_main_commit_before_it(self) -> None:
        result = self.name_base("push", "a" * 40)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"BASE_SHA={'a' * 40}\n", result.stdout)

    def test_planted_base_that_is_not_a_commit_fails(self) -> None:
        for before in ("", "main", "a" * 40 + "\nTARGET=x"):
            with self.subTest(before=before):
                result = self.name_base("push", before)
                self.assertNotEqual(0, result.returncode)
                self.assertEqual("", result.stdout)

    def test_head_is_the_measured_commit(self) -> None:
        self.assertEqual("${{ github.sha }}", workflow_value(self.compare, "HEAD_SHA"))
        self.assertEqual("${{ github.sha }}", workflow_value(self.macos, "HEAD_SHA"))

    def test_macos_measures_the_binaries_the_linux_build_uploads(self) -> None:
        self.assertEqual(
            "linux-${{ matrix.arch }}-${{ github.event.pull_request.number || github.sha }}",
            workflow_value(self.compare, "EVIDENCE_NAME"),
        )
        self.assertEqual("macos-${{ matrix.arch }}-${{ github.sha }}", workflow_value(self.macos, "EVIDENCE_NAME"))
        upload = workflow_step(self.macos_build, "      - name: Upload macOS binaries for the macOS runner\n")
        self.assertTrue(has_line(upload, f"name: {MACOS_INPUT}"))
        self.assertIn("${{ runner.temp }}/fx-binary-size-evidence/head-fx", upload)
        self.assertIn("${{ runner.temp }}/fx-binary-size-evidence/base-fx", upload)
        download = workflow_step(self.macos, "      - name: Download macOS binaries\n")
        self.assertTrue(has_line(download, f"name: {MACOS_INPUT}"))
        self.assertTrue(has_line(download, "path: ${{ runner.temp }}/fx-binary-size-evidence"))
        self.assertIn('chmod +x "$evidence_dir/head-fx"', self.macos)
        linux_report = workflow_step(self.compare, "      - name: Report Linux binary size\n")
        self.assertTrue(has_line(linux_report, REPORT_ACTION))
        self.assertTrue(has_line(linux_report, "has-base: ${{ steps.base-binary.outcome == 'success' }}"))
        macos_report = workflow_step(self.macos, "      - name: Report macOS binary size\n")
        self.assertNotIn("if:", macos_report)
        self.assertTrue(has_line(macos_report, REPORT_ACTION))
        self.assertTrue(has_line(macos_report, "has-base: ${{ steps.base-binary.outputs.found == 'true' }}"))
        self.assertNotIn("zig build", self.macos)

    def test_report_smoke_tests_the_head_binary_without_credentials(self) -> None:
        smoke = action_step(self.report, "Smoke test native binary")
        self.assertTrue(has_line(smoke, 'AI_GATEWAY_API_KEY: ""'))
        self.assertTrue(has_line(smoke, 'VERCEL_OIDC_TOKEN: ""'))
        self.assertTrue(has_line(smoke, 'run: scripts/smoke-binary.sh "$RUNNER_TEMP/fx-binary-size-evidence/head-fx"'))
        self.assertNotIn("if:", smoke)

    def test_main_saves_its_binary_under_the_key_pull_requests_restore(self) -> None:
        keys = re.findall(r"^ *key: (binary-size-base-v1-.+)$", self.compare, re.MULTILINE)
        self.assertEqual(
            [
                "binary-size-base-v1-${{ env.TARGET }}-zig-${{ steps.zig-versions.outputs.head }}-${{ env.HEAD_SHA }}",
                "binary-size-base-v1-${{ env.TARGET }}-zig-${{ steps.zig-versions.outputs.head }}-${{ env.HEAD_SHA }}",
                "binary-size-base-v1-${{ env.TARGET }}-zig-${{ steps.zig-versions.outputs.base }}-${{ env.BASE_SHA }}",
            ],
            keys,
        )
        self.assertIn("github.event_name == 'push'", workflow_step(self.compare, SAVE_STEP))

    def test_main_saves_from_the_path_pull_requests_restore(self) -> None:
        # actions/cache folds the path list into the cache version, so a save
        # and a restore with different paths never meet.
        cache_steps = re.findall(
            r"(?m)^(?:      - |        )uses: actions/cache/(save|restore)@([^\s#]+)(?:[ \t]+(?:#.*)?)?\n\s+with:\n\s+path: (.+)\n",
            self.compare,
        )
        self.assertEqual({"0057852bfaa89a56745cba8c7296529d2fc39830"}, {ref for _, ref, _ in cache_steps})
        cache_steps = [(kind, path) for kind, _, path in cache_steps]
        self.assertEqual(
            [
                ("restore", "${{ runner.temp }}/fx-binary-size-base-bin"),
                ("save", "${{ runner.temp }}/fx-binary-size-base-bin"),
                ("restore", "${{ runner.temp }}/fx-binary-size-base-bin"),
            ],
            cache_steps,
        )
        self.assertNotIn("actions/cache", self.macos)
        self.assertNotIn("actions/cache", self.report)
        self.assertIn('"$RUNNER_TEMP/fx-binary-size-base-bin/fx"', keep_before_save(self.compare))

    def test_a_commented_out_cache_save_is_not_the_save(self) -> None:
        broken = comment_out(self.compare, SAVE_USES.strip())
        with self.assertRaisesRegex(ValueError, "no step line"):
            keep_before_save(broken)
        decoy = self.compare.replace(
            "          set -euo pipefail\n          mkdir -p",
            f"          set -euo pipefail\n          # {SAVE_USES.strip()}\n          mkdir -p",
            1,
        )
        self.assertNotEqual(self.compare, decoy)
        self.assertIn('"$RUNNER_TEMP/fx-binary-size-base-bin/fx"', keep_before_save(decoy))

    def test_a_second_cache_save_before_the_copy_is_found(self) -> None:
        keep = step_index(self.compare, KEEP_STEP)
        for early in (
            "      - uses: actions/cache/save@v4\n        with:\n          path: early\n          key: early\n",
            "      - name: Save early\n        uses: actions/cache/save@v4 # early\n        with:\n          path: early\n          key: early\n",
        ):
            with self.subTest(early=early):
                broken = self.compare[:keep] + early + self.compare[keep:]
                self.assertNotIn('"$RUNNER_TEMP/fx-binary-size-base-bin/fx"', keep_before_save(broken))

    def test_a_base_that_does_not_build_warns_and_skips_the_comparison(self) -> None:
        self.assertIn("::warning title=Base commit does not build::", self.compare)
        self.assertIn('echo "built=false" >> "$GITHUB_OUTPUT"', self.compare)
        for gate in GATE_LINES[1:]:
            self.assertTrue(has_line(self.compare, gate), gate)
        for gate in REPORT_GATE_LINES:
            self.assertTrue(has_line(self.report, gate), gate)

    def test_a_commented_out_step_gate_is_not_a_gate(self) -> None:
        for gate in GATE_LINES[1:]:
            with self.subTest(gate):
                self.assertFalse(has_line(comment_out(self.compare, gate), gate))
        for gate in REPORT_GATE_LINES:
            with self.subTest(gate):
                self.assertFalse(has_line(comment_out(self.report, gate), gate))

    def test_the_full_history_check_sees_a_commented_out_depth(self) -> None:
        self.assertFalse(checkout_fetches_full_history(self.compare.replace("fetch-depth: 0", "# fetch-depth: 0")))

    def test_the_permissions_check_sees_a_commented_out_read_scope(self) -> None:
        self.assertTrue(reads_contents(self.workflow))
        self.assertFalse(reads_contents(self.workflow.replace("  contents: read", "  # contents: read", 1)))
        self.assertFalse(reads_contents(self.workflow.replace("  contents: read", "  contents: write", 1)))

    def test_the_permissions_check_reads_only_the_workflows_whole_block(self) -> None:
        block = "permissions:\n  contents: read\n  actions: read\n"
        self.assertIn(f"\n{block}", self.workflow)
        self.assertTrue(reads_contents(self.workflow.replace(block, "permissions: # least\n  actions: read\n  contents: read # only\n", 1)))
        for bad in (
            "permissions:\n  contents: read\n  contents: write\n",
            "permissions:\n  contents: read\npermissions: write-all\n",
            "permissions:#least\n  contents: read\n",
            "permissions: write-all\n  contents: read\n",
        ):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                reads_contents(self.workflow.replace(block, bad, 1))

    def test_workflow_builds_measures_and_reports_both_commits(self) -> None:
        workflow = self.workflow
        report = self.report
        self.assertNotIn("pull_request_target", workflow)
        self.assertTrue(reads_contents(workflow))
        self.assertTrue(checkout_fetches_full_history(self.compare))
        self.assertIn('test "$(git rev-parse HEAD)" = "$HEAD_SHA"', self.compare)
        self.assertIn(
            'test "$(git -C "$base_worktree" rev-parse HEAD)" = "$BASE_SHA"',
            self.compare,
        )
        self.assertEqual(2, self.compare.count('-Dtarget="$TARGET"'))
        self.assertEqual(2, self.compare.count("-Doptimize=ReleaseSafe"))
        self.assertGreaterEqual(report.count("size -m"), 2)
        self.assertGreaterEqual(report.count("size -A -d"), 2)
        self.assertIn("python3 -m scripts.binary_size", report)
        self.assertIn("--warning-bytes 16384", report)
        self.assertIn("--fail-bytes 32768", report)
        self.assertIn('--ceilings "$CEILINGS_PATH"', report)
        self.assertIn("default: scripts/binary-size-ceilings.json", report)
        self.assertIn("$GITHUB_STEP_SUMMARY", report)
        self.assertIn("Binary size increase", report)
        self.assertIn("binary-size-evidence-${{ env.EVIDENCE_NAME }}", report)
        self.assertIn("binary-size-binaries-${{ env.EVIDENCE_NAME }}", report)
        self.assertIn("Attribute Linux size growth", self.compare)
        self.assertNotIn("pull-requests: write", workflow)


def make_minimal_elf64(func_symbols: list[tuple[str, int, int, int]]) -> bytes:
    """Build a minimal valid little-endian ELF64 file with `.symtab`, `.strtab`,
    and `.shstrtab`. Each tuple is `(name, st_info, address, size)`."""
    import struct

    shstrtab = b"\x00.shstrtab\x00.strtab\x00.symtab\x00"
    strtab_parts = [b"\x00"]
    sym_entries = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
    str_offset = 1
    for name, st_info, addr, size in func_symbols:
        encoded = name.encode("utf-8") + b"\x00"
        strtab_parts.append(encoded)
        sym_entries.append(struct.pack("<IBBHQQ", str_offset, st_info, 0, 1, addr, size))
        str_offset += len(encoded)
    strtab = b"".join(strtab_parts)
    symtab = b"".join(sym_entries)

    ehdr_size = 64
    shstr_off = ehdr_size
    str_off = shstr_off + len(shstrtab)
    sym_off = str_off + len(strtab)
    # Align symtab to 8 bytes
    sym_pad = (-sym_off) % 8
    sym_off += sym_pad
    shoff = sym_off + len(symtab)
    sh_pad = (-shoff) % 8
    shoff += sh_pad

    e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
    ehdr = e_ident + struct.pack(
        "<HHIQQQIHHHHHH",
        2, 183, 1, 0, 0, shoff, 0, ehdr_size, 0, 0, 64, 4, 1,
    )
    sh_null = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    sh_shstr = struct.pack("<IIQQQQIIQQ", 1, 3, 0, 0, shstr_off, len(shstrtab), 0, 0, 1, 0)
    sh_str = struct.pack("<IIQQQQIIQQ", 11, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0)
    sh_sym = struct.pack("<IIQQQQIIQQ", 19, 2, 0, 0, sym_off, len(symtab), 2, 1, 8, 24)
    return ehdr + shstrtab + strtab + (b"\x00" * sym_pad) + symtab + (b"\x00" * sh_pad) + sh_null + sh_shstr + sh_str + sh_sym


class BinarySizeBudgetTests(unittest.TestCase):
    def test_default_constants_and_enforcement_switch(self) -> None:
        self.assertEqual(16 * KIB, WARN_GROWTH_BYTES)
        self.assertEqual(32 * KIB, FAIL_GROWTH_BYTES)
        self.assertEqual(64 * KIB, NEAR_CEILING_HEADROOM_BYTES)
        self.assertFalse(hasattr(binary_size, "GROWTH_LABEL"))
        self.assertEqual("scripts/binary-size-ceilings.json", CEILINGS_FILE)
        self.assertTrue(ENFORCE_BUDGET)

    def test_checked_in_ceilings_cover_all_four_targets(self) -> None:
        ceilings = load_ceilings(REPO_ROOT / CEILINGS_FILE)
        self.assertEqual(
            {"aarch64-linux", "x86_64-linux", "aarch64-macos", "x86_64-macos"},
            set(ceilings),
        )
        for target, limit in ceilings.items():
            self.assertGreater(limit, 10 * MIB, target)
            self.assertLess(limit, 30 * MIB, target)

    def test_growth_thresholds_by_event(self) -> None:
        ceiling = 20 * MIB
        base = 16 * MIB
        # Under +16 KiB: ok
        ok = judge_budget(
            target="aarch64-linux",
            head_bytes=base + 16 * KIB - 1,
            base_bytes=base,
            head_sections={".text": base + 16 * KIB - 1},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="pull_request",
        )
        self.assertEqual([], ok["warnings"])
        self.assertEqual([], ok["failures"])
        self.assertFalse(ok["needs_attribution"])

        # +16 KiB to < +32 KiB: warn only
        warn = judge_budget(
            target="aarch64-linux",
            head_bytes=base + 16 * KIB,
            base_bytes=base,
            head_sections={".text": base + 16 * KIB},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="pull_request",
        )
        self.assertEqual(1, len(warn["warnings"]))
        self.assertEqual([], warn["failures"])
        self.assertTrue(warn["needs_attribution"])

        # >= +32 KiB on pull_request and merge_group: hard failure (no label bypass)
        for event in ("pull_request", "merge_group"):
            with self.subTest(event=event):
                fail = judge_budget(
                    target="aarch64-linux",
                    head_bytes=base + 32 * KIB,
                    base_bytes=base,
                    head_sections={".text": base + 32 * KIB},
                    base_sections={".text": base},
                    ceiling_bytes=ceiling,
                    event=event,
                )
                self.assertEqual([], fail["warnings"])
                self.assertEqual(1, len(fail["failures"]))
                self.assertIn("+32.00 KiB limit", fail["failures"][0])
                self.assertNotIn("ci:size-growth", fail["failures"][0])
                self.assertNotIn("growth_label", fail)
                self.assertTrue(fail["needs_attribution"])

        # The old growth_label bypass argument is gone
        with self.assertRaises(TypeError):
            judge_budget(  # type: ignore[call-arg]
                target="aarch64-linux",
                head_bytes=base + 64 * KIB,
                base_bytes=base,
                head_sections={".text": base + 64 * KIB},
                base_sections={".text": base},
                ceiling_bytes=ceiling,
                event="pull_request",
                growth_label=True,
            )

        # >= +32 KiB on push, schedule, and workflow_dispatch: warning only
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                non_pr = judge_budget(
                    target="aarch64-linux",
                    head_bytes=base + 64 * KIB,
                    base_bytes=base,
                    head_sections={".text": base + 64 * KIB},
                    base_sections={".text": base},
                    ceiling_bytes=ceiling,
                    event=event,
                )
                self.assertEqual([], non_pr["failures"])
                self.assertEqual(1, len(non_pr["warnings"]))
                self.assertIn(f"warn-only on {event}", non_pr["warnings"][0])

    def test_ceiling_breach_and_near_ceiling_warning(self) -> None:
        # At today's main (~256 KiB below the checked-in ceilings), a PR adding
        # a few KiB must NOT warn.
        ceilings = load_ceilings(REPO_ROOT / CEILINGS_FILE)
        for target, main_bytes in (
            ("aarch64-linux", 16_016_632),
            ("x86_64-linux", 19_063_608),
        ):
            small_pr = judge_budget(
                target=target,
                head_bytes=main_bytes + 4 * KIB,
                base_bytes=main_bytes,
                head_sections={".text": main_bytes + 4 * KIB},
                base_sections={".text": main_bytes},
                ceiling_bytes=ceilings[target],
                event="pull_request",
            )
            self.assertEqual([], small_pr["failures"], target)
            self.assertEqual([], small_pr["warnings"], target)
            self.assertFalse(small_pr["needs_attribution"], target)

        ceiling = 16 * MIB
        # Exactly 64 KiB remaining headroom: does not warn
        at_margin = judge_budget(
            target="aarch64-linux",
            head_bytes=ceiling - 64 * KIB,
            base_bytes=ceiling - 68 * KIB,
            head_sections={".text": ceiling - 64 * KIB},
            base_sections={".text": ceiling - 68 * KIB},
            ceiling_bytes=ceiling,
            event="pull_request",
        )
        self.assertEqual([], at_margin["failures"])
        self.assertEqual([], at_margin["warnings"])
        self.assertFalse(at_margin["needs_attribution"])

        # Below 64 KiB remaining headroom: warns on PR and push, names KiB and MiB,
        # and does NOT trigger symbol attribution below +16 KiB growth
        for event, base_b in (("pull_request", ceiling - 64 * KIB), ("push", ceiling - 64 * KIB + 1)):
            near = judge_budget(
                target="aarch64-linux",
                head_bytes=ceiling - 64 * KIB + 1,
                base_bytes=base_b,
                head_sections={".text": ceiling - 64 * KIB + 1},
                base_sections={".text": base_b},
                ceiling_bytes=ceiling,
                event=event,
            )
            self.assertEqual([], near["failures"], event)
            self.assertEqual(1, len(near["warnings"]), event)
            self.assertIn("64.00 KiB", near["warnings"][0])
            self.assertIn("MiB", near["warnings"][0])
            self.assertFalse(near["needs_attribution"])

        # Over ceiling: fails on pull_request, merge_group, and push
        for event in ("pull_request", "merge_group", "push"):
            over = judge_budget(
                target="aarch64-linux",
                head_bytes=ceiling + 1,
                base_bytes=ceiling,
                head_sections={".text": ceiling + 1},
                base_sections={".text": ceiling},
                ceiling_bytes=ceiling,
                event=event,
            )
            self.assertEqual(1, len(over["failures"]), event)
            self.assertIn("ceiling", over["failures"][0])
            self.assertTrue(over["needs_attribution"])

    def test_ceiling_change_must_be_a_standalone_pull_request(self) -> None:
        ceiling = 20 * MIB
        base = 16 * MIB
        # Standalone edit to ceilings file passes
        alone = judge_budget(
            target="aarch64-linux",
            head_bytes=base,
            base_bytes=base,
            head_sections={".text": base},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="pull_request",
            changed_files=(("M", CEILINGS_FILE),),
        )
        self.assertEqual([], alone["failures"])

        # Initial addition ("A") alongside other files passes
        added = judge_budget(
            target="aarch64-linux",
            head_bytes=base,
            base_bytes=base,
            head_sections={".text": base},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="pull_request",
            changed_files=(("A", CEILINGS_FILE), ("M", "scripts/binary_size.py")),
        )
        self.assertEqual([], added["failures"])

        # Modifying ceilings file alongside another file fails on PR
        mixed = judge_budget(
            target="aarch64-linux",
            head_bytes=base,
            base_bytes=base,
            head_sections={".text": base},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="pull_request",
            changed_files=(("M", CEILINGS_FILE), ("M", "src/main.zig")),
        )
        self.assertEqual(1, len(mixed["failures"]))
        self.assertIn("pull request of its own", mixed["failures"][0])

        # Stacked merge_group commits may combine a standalone ceiling PR with
        # other PRs, so the standalone-ceiling check stays scoped to pull_request.
        queued_mixed = judge_budget(
            target="aarch64-linux",
            head_bytes=base,
            base_bytes=base,
            head_sections={".text": base},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="merge_group",
            changed_files=(("M", CEILINGS_FILE), ("M", "src/main.zig")),
        )
        self.assertEqual([], queued_mixed["failures"])

        # Rename / delete parsed from git diff --name-status also caught
        parsed = parse_changed_files("R100\tscripts/binary-size-ceilings.json\tother.json\nM\tsrc/main.zig\n")
        renamed = judge_budget(
            target="aarch64-linux",
            head_bytes=base,
            base_bytes=base,
            head_sections={".text": base},
            base_sections={".text": base},
            ceiling_bytes=ceiling,
            event="pull_request",
            changed_files=parsed,
        )
        self.assertEqual(1, len(renamed["failures"]))

    def test_cli_enforce_switch_controls_exit_code(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-enforce-") as tmp:
            root = pathlib.Path(tmp)
            base_bin = root / "base-fx"
            head_bin = root / "head-fx"
            base_bin.write_bytes(b"b" * 100_000)
            head_bin.write_bytes(b"h" * (100_000 + 40 * KIB))
            base_sec = root / "base-sections.txt"
            head_sec = root / "head-sections.txt"
            base_sec.write_text(".text 70000 16384\n", encoding="utf-8")
            head_sec.write_text(".text 110960 16384\n", encoding="utf-8")
            ceilings = root / "ceilings.json"
            ceilings.write_text(json.dumps({"aarch64-linux": {"bytes": 500_000}}), encoding="utf-8")

            common = [
                sys.executable, "-m", "scripts.binary_size",
                "--base-binary", str(base_bin),
                "--head-binary", str(head_bin),
                "--base-sections", str(base_sec),
                "--head-sections", str(head_sec),
                "--base-sha", "a" * 40,
                "--head-sha", "b" * 40,
                "--target", "aarch64-linux",
                "--ceilings", str(ceilings),
                "--event", "pull_request",
                "--output-json", str(root / "report.json"),
                "--output-markdown", str(root / "report.md"),
                "--github-output", str(root / "out.txt"),
            ]
            default_enforced = subprocess.run(common, cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(1, default_enforced.returncode, default_enforced.stdout + default_enforced.stderr)
            self.assertIn("::error title=Binary size budget::", default_enforced.stdout)
            out_text = (root / "out.txt").read_text(encoding="utf-8")
            self.assertIn("would_fail=true\n", out_text)
            self.assertIn("needs_attribution=true\n", out_text)
            self.assertIn("status=fail\n", out_text)
            self.assertTrue(json.loads((root / "report.json").read_text(encoding="utf-8"))["budget"]["enforced"])

            warn_only = subprocess.run([*common, "--no-enforce"], cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(0, warn_only.returncode, warn_only.stdout + warn_only.stderr)
            self.assertIn("::warning title=Binary size budget (warn-only)::", warn_only.stdout)
            warn_out = (root / "out.txt").read_text(encoding="utf-8")
            self.assertIn("would_fail=true\n", warn_out)
            self.assertIn("needs_attribution=true\n", warn_out)
            self.assertIn("status=warning\n", warn_out)
            self.assertFalse(json.loads((root / "report.json").read_text(encoding="utf-8"))["budget"]["enforced"])

            enforced = subprocess.run([*common, "--enforce"], cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(1, enforced.returncode, enforced.stdout + enforced.stderr)
            self.assertIn("::error title=Binary size budget::", enforced.stdout)

            merge_group_cmd = [arg if arg != "pull_request" else "merge_group" for arg in common]
            queued = subprocess.run(merge_group_cmd, cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(1, queued.returncode, queued.stdout + queued.stderr)
            self.assertIn("::error title=Binary size budget::", queued.stdout)
            self.assertIn("status=fail\n", (root / "out.txt").read_text(encoding="utf-8"))

            push_cmd = [arg if arg != "pull_request" else "push" for arg in common]
            pushed = subprocess.run(push_cmd, cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(0, pushed.returncode, pushed.stdout + pushed.stderr)
            self.assertIn("would_fail=false\n", (root / "out.txt").read_text(encoding="utf-8"))
            self.assertIn("status=warning\n", (root / "out.txt").read_text(encoding="utf-8"))

            removed_flag = subprocess.run([*common, "--growth-label"], cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(2, removed_flag.returncode, removed_flag.stdout + removed_flag.stderr)

    def test_elf64_and_nm_attribution_parsers_and_markdown(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-elf-") as tmp:
            root = pathlib.Path(tmp)
            # STT_FUNC = 2, STB_GLOBAL = 1 -> st_info = (1<<4)|2 = 0x12; STT_OBJECT = 1 -> 0x11
            base_elf = root / "base.elf"
            head_elf = root / "head.elf"
            base_elf.write_bytes(make_minimal_elf64([
                ("core.agent.loop.run", 0x12, 0x1000, 1000),
                ("core.agent.loop.run_alias", 0x12, 0x1000, 1000),  # same addr+size -> dedup
                ("ui.transcript.paint", 0x12, 0x2000, 500),
                ("not_a_func", 0x11, 0x3000, 9999),
                ("zero_func", 0x12, 0x4000, 0),
            ]))
            head_elf.write_bytes(make_minimal_elf64([
                ("core.agent.loop.run", 0x12, 0x1000, 4000),
                ("ui.transcript.paint", 0x12, 0x2000, 300),  # shrunk -> excluded from top growers
                ("tools.shell.exec.run", 0x12, 0x5000, 2048),
                ("array_list.Aligned(u8,null).append", 0x12, 0x6000, 512),
            ]))

            base_syms = read_elf64_function_symbols(base_elf)
            head_syms = read_elf64_function_symbols(head_elf)
            self.assertEqual({"core.agent.loop.run": 1000, "ui.transcript.paint": 500}, base_syms)
            self.assertEqual(
                {
                    "core.agent.loop.run": 4000,
                    "ui.transcript.paint": 300,
                    "tools.shell.exec.run": 2048,
                    "array_list.Aligned(u8,null).append": 512,
                },
                head_syms,
            )

            self.assertEqual("core.agent", namespace_of("core.agent.loop.run"))
            self.assertEqual("ui.transcript", namespace_of("ui.transcript.paint"))
            self.assertEqual("tools.shell", namespace_of("tools.shell.exec.run"))
            self.assertEqual("array_list", namespace_of("array_list.Aligned(u8,null).append"))

            diff = diff_symbol_sizes(base_syms, head_syms, top_namespaces=10, top_functions=15)
            self.assertEqual(4000 - 1000 + 300 - 500 + 2048 + 512, diff["total_code_delta_bytes"])
            self.assertEqual("core.agent", diff["top_namespaces"][0]["namespace"])
            self.assertEqual(3000, diff["top_namespaces"][0]["delta_bytes"])
            self.assertEqual("core.agent.loop.run", diff["top_functions"][0]["name"])
            self.assertEqual(3000, diff["top_functions"][0]["delta_bytes"])

            md = format_attribution_markdown(
                target="aarch64-linux",
                total_delta_bytes=20 * KIB,
                diff=diff,
                pgso_ratio=0.53,
                pgso_nightly_sha="1" * 40,
            )
            self.assertIn("+20.00 KiB", md)
            self.assertIn("Estimated PGSO delta", md)
            self.assertIn("Top 10 growing namespaces", md)
            self.assertIn("Top 15 growing functions", md)
            self.assertIn("`core.agent`", md)
            self.assertIn("`core.agent.loop.run`", md)

            # Malformed ELF rejected cleanly
            bad_elf = root / "bad.elf"
            bad_elf.write_bytes(b"not an elf")
            with self.assertRaises(BinarySizeError):
                read_elf64_function_symbols(bad_elf)

            # llvm-nm / nm -S --defined-only parser
            nm_syms = parse_nm_symbols(
                "0000000000001000 0000000000000400 T core.agent.loop.run\n"
                "0000000000001000 0000000000000400 T core.agent.loop.run_alias\n"
                "0000000000002000 0000000000000100 D some_data\n"
                "0000000000003000 0000000000000200 t ui.transcript.paint\n"
            )
            self.assertEqual({"core.agent.loop.run": 0x400, "ui.transcript.paint": 0x200}, nm_syms)

    def test_unstripped_build_is_one_zig_build_that_keeps_symbols(self) -> None:
        argv = zig_build_argv(
            zig="/opt/zig-0.17.1/zig",
            target="aarch64-linux",
            cache_dir=pathlib.Path("/tmp/cache"),
            prefix=pathlib.Path("/tmp/out"),
        )
        self.assertEqual(
            (
                "/opt/zig-0.17.1/zig", "build",
                "-Dtarget=aarch64-linux", "-Doptimize=ReleaseSafe", "-Dstrip=false",
                "--cache-dir", "/tmp/cache", "--prefix", "/tmp/out",
            ),
            argv,
        )

    def test_changed_files_preserves_spaces_quotes_and_nul_format(self) -> None:
        # Trailing space on second file must NOT collapse into CEILINGS_FILE
        spaced = parse_changed_files(f"M\t{CEILINGS_FILE}\nA\t{CEILINGS_FILE} \n")
        verdict = judge_budget(
            target="aarch64-linux",
            head_bytes=16 * MIB,
            base_bytes=16 * MIB,
            head_sections={".text": 16 * MIB},
            base_sections={".text": 16 * MIB},
            ceiling_bytes=20 * MIB,
            event="pull_request",
            changed_files=spaced,
        )
        self.assertEqual(1, len(verdict["failures"]))

        # Whitespace-only filename must not crash
        ws = parse_changed_files("A\t   \n")
        self.assertEqual((("A", "   "),), ws)

        # Git C-quoted path is unquoted
        quoted = parse_changed_files(f'M\t"{CEILINGS_FILE}"\nM\t" leading.txt"\n')
        self.assertEqual((("M", CEILINGS_FILE), ("M", " leading.txt")), quoted)

        # NUL-delimited (-z) including rename
        nul = parse_changed_files(f"R100\x00{CEILINGS_FILE}\x00other.json\x00M\x00src/main.zig\x00")
        self.assertEqual(
            (("R100", CEILINGS_FILE), ("R100", "other.json"), ("M", "src/main.zig")),
            nul,
        )

    def test_zero_delta_warning_does_not_claim_growth_threshold_and_missing_changed_files_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-edge-") as tmp:
            root = pathlib.Path(tmp)
            base_bin = root / "base-fx"
            head_bin = root / "head-fx"
            base_bin.write_bytes(b"b" * 100_000)
            head_bin.write_bytes(b"h" * 100_000)
            sec = root / "sec.txt"
            sec.write_text(".text 70000 16384\n", encoding="utf-8")

            report = build_report(
                base_binary=base_bin,
                head_binary=head_bin,
                base_sections=sec,
                head_sections=sec,
                base_sha="a" * 40,
                head_sha="b" * 40,
                target="aarch64-linux",
                ceiling_bytes=101_000,
                event="push",
            )
            md = markdown_report(report)
            self.assertNotIn("meets the warning threshold", md)

            # Missing explicit --changed-files path fails cleanly
            missing_res = subprocess.run(
                [
                    sys.executable, "-m", "scripts.binary_size",
                    "--base-binary", str(base_bin),
                    "--head-binary", str(head_bin),
                    "--base-sections", str(sec),
                    "--head-sections", str(sec),
                    "--base-sha", "a" * 40,
                    "--head-sha", "b" * 40,
                    "--target", "aarch64-linux",
                    "--changed-files", str(root / "does-not-exist.txt"),
                    "--output-json", str(root / "r.json"),
                    "--output-markdown", str(root / "r.md"),
                ],
                cwd=REPO_ROOT, capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(0, missing_res.returncode)

    def test_attribute_cli_supports_nm_inputs_and_rejects_bad_pgso_ratio(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-nm-") as tmp:
            root = pathlib.Path(tmp)
            base_nm = root / "base.nm"
            head_nm = root / "head.nm"
            base_nm.write_text("00001000 00000100 T core.agent.run\n", encoding="utf-8")
            head_nm.write_text("00001000 00000500 T core.agent.run\n", encoding="utf-8")
            bad_pgso = root / "pgso.json"
            bad_pgso.write_text('{"nightly_sha":"' + "a" * 40 + '","targets":{"aarch64-linux":{"ratio":true}}}', encoding="utf-8")
            res = subprocess.run(
                [
                    sys.executable, "-m", "scripts.binary_size_attribution",
                    "--target", "aarch64-linux",
                    "--total-delta-bytes", "16384",
                    "--base-nm", str(base_nm),
                    "--head-nm", str(head_nm),
                    "--pgso-estimate-json", str(bad_pgso),
                    "--output-json", str(root / "attr.json"),
                    "--output-markdown", str(root / "attr.md"),
                ],
                cwd=REPO_ROOT, capture_output=True, text=True, check=False,
            )
            self.assertEqual(0, res.returncode, res.stdout + res.stderr)
            md = (root / "attr.md").read_text(encoding="utf-8")
            self.assertIn("`core.agent.run`", md)
            self.assertIn("unavailable", md)

    def test_enforced_failure_still_runs_attribution_and_uploads(self) -> None:
        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        action = REPORT_ACTION_PATH.read_text(encoding="utf-8")
        for step_name in ("Estimate the PGSO size", "Attribute Linux size growth", "Upload size growth attribution"):
            step = workflow_step(workflow, f"      - name: {step_name}\n")
            self.assertIn("!cancelled()", step, step_name)
        for step_name in ("Annotate notable growth", "Upload binaries for investigation"):
            step = action_step(action, step_name)
            self.assertIn("!cancelled()", step, step_name)


def compare_command(root: pathlib.Path, *extra: str) -> list[str]:
    """The compare command on two fake binaries in `root`: base 100,000 bytes
    and head 100,100 bytes, under a ceiling of 150,000 bytes unless `extra`
    names other ceilings."""
    (root / "base-fx").write_bytes(b"b" * 100_000)
    (root / "head-fx").write_bytes(b"h" * 100_100)
    (root / "sections.txt").write_text(".text 70000 16384\n", encoding="utf-8")
    ceilings = root / "ceilings.json"
    if not ceilings.exists():
        ceilings.write_text(json.dumps({"aarch64-linux": {"bytes": 150_000}}), encoding="utf-8")
    return [
        sys.executable, "-m", "scripts.binary_size",
        "--base-binary", str(root / "base-fx"),
        "--head-binary", str(root / "head-fx"),
        "--base-sections", str(root / "sections.txt"),
        "--head-sections", str(root / "sections.txt"),
        "--base-sha", "a" * 40,
        "--head-sha", "b" * 40,
        "--target", "aarch64-linux",
        "--ceilings", str(ceilings),
        "--event", "pull_request",
        "--output-json", str(root / "report.json"),
        "--output-markdown", str(root / "report.md"),
        "--github-output", str(root / "out.txt"),
        *extra,
    ]


class CompareInputTests(unittest.TestCase):
    """Outside input that the compare command reads."""

    def test_empty_status_or_path_is_refused_in_both_formats(self) -> None:
        for text in ("M\x00\x00", "\x00foo.txt\x00", "\tfoo.txt\n", "M\t\n", " \tfoo.txt\n"):
            with self.subTest(text=text), self.assertRaises(BinarySizeError):
                parse_changed_files(text)

    def test_changed_files_that_are_not_utf8_are_shown_escaped(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-bytes-") as tmp:
            root = pathlib.Path(tmp)
            changed = root / "changed.txt"
            changed.write_bytes(b"M\x00caf\xe9.txt\x00M\x00" + CEILINGS_FILE.encode() + b"\x00")
            result = subprocess.run(
                compare_command(root, "--changed-files", str(changed)),
                cwd=REPO_ROOT, capture_output=True, text=True, check=False,
            )
            self.assertEqual(1, result.returncode, result.stdout + result.stderr)
            self.assertNotIn("Traceback", result.stderr)
            self.assertIn("caf\\xe9.txt", result.stdout)
            self.assertIn("caf\\xe9.txt", (root / "report.md").read_text(encoding="utf-8"))

    def test_an_unreadable_changed_files_path_fails_without_a_traceback(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-bytes-") as tmp:
            root = pathlib.Path(tmp)
            folder = root / "changed"
            folder.mkdir()
            result = subprocess.run(
                compare_command(root, "--changed-files", str(folder)),
                cwd=REPO_ROOT, capture_output=True, text=True, check=False,
            )
            self.assertEqual(1, result.returncode)
            self.assertNotIn("Traceback", result.stderr)

    def test_every_budget_warning_is_an_annotation(self) -> None:
        # 50,000 bytes of headroom is under the 64 KiB warning line, and the
        # growth of 100 bytes triggers nothing else.
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-near-") as tmp:
            root = pathlib.Path(tmp)
            result = subprocess.run(compare_command(root), cwd=REPO_ROOT, capture_output=True, text=True, check=False)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            warnings = [line for line in result.stdout.splitlines() if line.startswith("::warning title=Binary size budget::")]
            self.assertEqual(1, len(warnings), result.stdout)
            self.assertIn("left under its ceiling", warnings[0])
            self.assertIn("needs_attribution=false\n", (root / "out.txt").read_text(encoding="utf-8"))

    def test_thresholds_that_are_not_whole_kib_keep_their_fraction(self) -> None:
        verdict = judge_budget(
            target="aarch64-linux",
            head_bytes=16 * MIB + 60_000,
            base_bytes=16 * MIB,
            head_sections={".text": 16 * MIB + 60_000},
            base_sections={".text": 16 * MIB},
            ceiling_bytes=20 * MIB,
            warn_growth_bytes=1_000,
            fail_growth_bytes=52_429,
        )
        self.assertIn("+51.20 KiB limit", verdict["failures"][0])
        warned = judge_budget(
            target="aarch64-linux",
            head_bytes=16 * MIB + 2_000,
            base_bytes=16 * MIB,
            head_sections={".text": 16 * MIB + 2_000},
            base_sections={".text": 16 * MIB},
            ceiling_bytes=20 * MIB,
            warn_growth_bytes=1_000,
            fail_growth_bytes=52_429,
        )
        self.assertIn("+0.98 KiB warning threshold", warned["warnings"][0])

    def test_the_old_warning_constant_is_gone(self) -> None:
        self.assertFalse(hasattr(binary_size, "DEFAULT_WARNING_BYTES"))


class ElfEdgeTests(unittest.TestCase):
    """Malformed ELF files the attribution reads."""

    SECTION_HEADER_BYTES = 64

    def broken(self, change: str) -> bytes:
        elf = bytearray(make_minimal_elf64([("core.agent.run", 0x12, 0x1000, 100)]))
        (shoff,) = struct.unpack_from("<Q", elf, 40)
        strtab = shoff + 2 * self.SECTION_HEADER_BYTES
        symtab = shoff + 3 * self.SECTION_HEADER_BYTES
        if change == "strtab type":
            struct.pack_into("<I", elf, strtab + 4, 1)
        elif change == "truncated section table":
            del elf[shoff + 3 * self.SECTION_HEADER_BYTES + 10 :]
        elif change == "link out of range":
            struct.pack_into("<I", elf, symtab + 40, 9)
        elif change == "strtab without NUL":
            (size,) = struct.unpack_from("<Q", elf, strtab + 32)
            struct.pack_into("<Q", elf, strtab + 32, size - 1)
        elif change == "small entries":
            struct.pack_into("<Q", elf, symtab + 56, 16)
        return bytes(elf)

    def test_each_malformed_file_is_refused(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-elf-") as tmp:
            path = pathlib.Path(tmp) / "fx"
            path.write_bytes(self.broken("none"))
            self.assertEqual({"core.agent.run": 100}, read_elf64_function_symbols(path))
            for change in ("strtab type", "truncated section table", "link out of range", "strtab without NUL", "small entries"):
                with self.subTest(change=change):
                    path.write_bytes(self.broken(change))
                    with self.assertRaises(BinarySizeError):
                        read_elf64_function_symbols(path)


FAKE_ZIG = """#!/bin/sh
set -eu
{{
  printf 'cwd=%s\\n' "$PWD"
  printf 'rev=%s\\n' "$(git rev-parse HEAD)"
  for arg in "$@"; do printf 'arg=%s\\n' "$arg"; done
  printf 'end\\n'
}} >> '{log}'
prefix=""
while [ $# -gt 0 ]; do
  if [ "$1" = --prefix ]; then prefix="$2"; fi
  shift
done
{mode}
mkdir -p "$prefix/bin"
cp '{elf}' "$prefix/bin/fx"
"""

ZIG_MODES = {
    "build": "",
    "fail": "printf 'error: invalid option: -Dstrip\\n' >&2\nexit 3",
    # Python's child_process passes the signal on and stops this group.
    "sigterm": "kill -TERM \"$PPID\"\nexec sleep 600",
    "sighup": "kill -HUP \"$PPID\"\nexec sleep 600",
    "hang": "exec sleep 600",
}


class AttributionBuildTests(unittest.TestCase):
    """The attribution's builds, with fake Zig executables: one unstripped
    build per commit, each with its own Zig, and no
    worktree or temporary folder left on any failure."""

    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory(prefix="fx-binary-size-attr-test-")
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name).resolve()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.tmp = self.root / "tmp"
        self.tmp.mkdir()
        self.git("init", "-q")
        (self.repo / "base.txt").write_text("base\n", encoding="utf-8")
        self.git("add", "base.txt")
        self.git("commit", "-q", "-m", "base")
        self.base_sha = self.git("rev-parse", "HEAD")
        (self.repo / "head.txt").write_text("head\n", encoding="utf-8")
        self.git("add", "head.txt")
        self.git("commit", "-q", "-m", "head")
        self.head_sha = self.git("rev-parse", "HEAD")
        (self.root / "base.elf").write_bytes(make_minimal_elf64([("core.agent.run", 0x12, 0x1000, 100)]))
        (self.root / "head.elf").write_bytes(make_minimal_elf64([("core.agent.run", 0x12, 0x1000, 900)]))

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
             "-c", "commit.gpgsign=false", *args],
            capture_output=True, text=True, check=True,
        ).stdout.strip()

    def zig(self, name: str, mode: str) -> pathlib.Path:
        path = self.root / f"{name}-zig"
        path.write_text(
            FAKE_ZIG.format(log=self.root / f"{name}.log", elf=self.root / f"{name}.elf", mode=ZIG_MODES[mode]),
            encoding="utf-8",
        )
        path.chmod(0o755)
        return path

    def calls(self, name: str) -> list[list[str]]:
        log = self.root / f"{name}.log"
        if not log.exists():
            return []
        return [record.splitlines() for record in log.read_text(encoding="utf-8").split("end\n") if record]

    def argv(self, base_mode: str, head_mode: str = "build") -> list[str]:
        return [
            "--target", "x86_64-linux",
            "--total-delta-bytes", "20000",
            "--repo-root", str(self.repo),
            "--base-sha", self.base_sha,
            "--head-zig", str(self.zig("head", head_mode)),
            "--base-zig", str(self.zig("base", base_mode)),
            "--head-cache-dir", str(self.root / "head-cache"),
            "--base-cache-dir", str(self.root / "base-cache"),
            "--global-cache-dir", str(self.root / "global-cache"),
            "--output-json", str(self.root / "attr.json"),
            "--output-markdown", str(self.root / "attr.md"),
        ]

    def run_attribution(self, base_mode: str, head_mode: str = "build") -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-m", "scripts.binary_size_attribution", *self.argv(base_mode, head_mode)],
            cwd=REPO_ROOT, env={**os.environ, "TMPDIR": str(self.tmp)},
            capture_output=True, text=True, check=False, timeout=120, stdin=subprocess.DEVNULL,
        )

    def assert_nothing_left(self) -> None:
        self.assertEqual([], sorted(os.listdir(self.tmp)))
        worktrees = self.git("worktree", "list", "--porcelain")
        self.assertEqual(1, worktrees.count("worktree "), worktrees)

    def test_each_commit_builds_once_unstripped_with_its_own_zig(self) -> None:
        result = self.run_attribution("build")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        head_calls = self.calls("head")
        base_calls = self.calls("base")
        self.assertEqual(1, len(head_calls), head_calls)
        self.assertEqual(1, len(base_calls), base_calls)
        for call, sha in ((head_calls[0], self.head_sha), (base_calls[0], self.base_sha)):
            self.assertIn(f"rev={sha}", call)
            self.assertIn("arg=build", call)
            self.assertIn("arg=-Dstrip=false", call)
            self.assertIn("arg=-Doptimize=ReleaseSafe", call)
            self.assertIn("arg=-Dtarget=x86_64-linux", call)
            self.assertNotIn("arg=--verbose", call)
        self.assertIn(f"cwd={self.repo}", head_calls[0])
        attribution = json.loads((self.root / "attr.json").read_text(encoding="utf-8"))
        self.assertEqual(800, attribution["total_code_delta_bytes"])
        self.assert_nothing_left()

    def test_a_failed_build_names_its_error_and_cleans_up(self) -> None:
        result = self.run_attribution("fail")
        self.assertEqual(1, result.returncode)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("exit 3", result.stderr)
        self.assertIn("error: invalid option: -Dstrip", result.stderr)
        self.assert_nothing_left()

    def test_a_signal_during_a_build_cleans_up(self) -> None:
        for mode, name in (("sigterm", "SIGTERM"), ("sighup", "SIGHUP")):
            with self.subTest(mode=mode):
                result = self.run_attribution(mode)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                self.assertIn(f"cancelled by {name}", result.stderr)
                self.assert_nothing_left()

    def test_a_build_past_its_time_limit_cleans_up(self) -> None:
        with unittest.mock.patch.object(binary_size_attribution, "ZIG_BUILD_TIMEOUT_S", 0.5):
            with unittest.mock.patch.object(tempfile, "tempdir", str(self.tmp)):
                with self.assertRaises(SystemExit) as stopped:
                    binary_size_attribution.main(self.argv("hang"))
        self.assertIn("timed out after 0.5 s", str(stopped.exception.code))
        self.assert_nothing_left()

    def test_symbol_names_that_are_not_utf8_are_shown_escaped(self) -> None:
        base_nm = self.root / "base.nm"
        head_nm = self.root / "head.nm"
        base_nm.write_bytes(b"00001000 00000100 T caf\xe9.run\n")
        head_nm.write_bytes(b"00001000 00000500 T caf\xe9.run\n")
        result = subprocess.run(
            [
                sys.executable, "-m", "scripts.binary_size_attribution",
                "--target", "x86_64-linux", "--total-delta-bytes", "1024",
                "--base-nm", str(base_nm), "--head-nm", str(head_nm),
                "--output-json", str(self.root / "attr.json"),
                "--output-markdown", str(self.root / "attr.md"),
            ],
            cwd=REPO_ROOT, capture_output=True, text=True, check=False,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("`caf\\xe9.run`", (self.root / "attr.md").read_text(encoding="utf-8"))

    def test_compare_has_no_attribute_command(self) -> None:
        self.assertFalse(hasattr(binary_size, "main_attribute"))
        self.assertFalse(hasattr(binary_size, "read_elf64_function_symbols"))


def run_bash(script: str, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", "-c", script], env={**os.environ, **env},
        capture_output=True, text=True, check=False, timeout=30,
    )


class WorkflowFollowUpTests(unittest.TestCase):
    """The workflow and the report action."""

    def setUp(self) -> None:
        self.workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.action = REPORT_ACTION_PATH.read_text(encoding="utf-8")
        self.compare = workflow_job(self.workflow, "binary-size")

    def test_report_action_has_no_growth_label_bypass(self) -> None:
        self.assertNotIn("ci:size-growth", self.action)
        self.assertNotIn("growth-label", self.action)
        self.assertNotIn("GROWTH_LABEL", self.action)

    def test_binary_size_job_has_no_growth_label_bypass(self) -> None:
        self.assertNotIn("Read the size growth label", self.compare)
        self.assertNotIn("ci:size-growth", self.compare)
        self.assertNotIn("growth-label", self.compare)
        self.assertNotIn("github.event.pull_request.labels", self.compare)

    def test_attribution_builds_each_commit_with_its_own_zig(self) -> None:
        self.assertLess(
            step_index(self.compare, "      - name: Setup Zig\n"),
            step_index(self.compare, "      - name: Locate head Zig\n"),
        )
        self.assertLess(
            step_index(self.compare, "      - name: Setup base Zig\n"),
            step_index(self.compare, "      - name: Locate base Zig\n"),
        )
        setup_base = workflow_step(self.compare, "      - name: Setup base Zig\n")
        self.assertTrue(has_line(
            setup_base,
            "if: steps.base-cache.outputs.cache-hit != 'true' || steps.zig-versions.outputs.head != steps.zig-versions.outputs.base",
        ))
        for name in ("head", "base"):
            step = workflow_step(self.compare, f"      - name: Locate {name} Zig\n")
            self.assertTrue(has_line(step, f"id: {name}-zig"))
            with tempfile.TemporaryDirectory(prefix="fx-binary-size-zig-") as tmp:
                root = pathlib.Path(tmp)
                (root / "zig").write_text("#!/bin/sh\n", encoding="utf-8")
                (root / "zig").chmod(0o755)
                result = run_bash(
                    run_script(step, "        "),
                    {"PATH": f"{root}{os.pathsep}{os.environ['PATH']}", "GITHUB_OUTPUT": str(root / "output")},
                )
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(f"path={root / 'zig'}\n", (root / "output").read_text(encoding="utf-8"))
        attribute = workflow_step(self.compare, "      - name: Attribute Linux size growth\n")
        self.assertIn("python3 -m scripts.binary_size_attribution", attribute)
        self.assertTrue(has_line(attribute, "HEAD_ZIG: ${{ steps.head-zig.outputs.path }}"))
        self.assertTrue(has_line(attribute, "BASE_ZIG: ${{ steps.base-zig.outputs.path }}"))
        self.assertIn('--head-zig "$HEAD_ZIG"', attribute)
        self.assertIn('--base-zig "$BASE_ZIG"', attribute)
        self.assertTrue(has_line(attribute, "timeout-minutes: 30"))
        self.assertEqual("60", workflow_value(self.compare, "timeout-minutes"))
        build_zig = zig_text.read(REPO_ROOT / "build.zig")
        self.assertIsNotNone(re.search(r'const strip = b\.option\(\s*bool,\s*"strip",', build_zig))
        self.assertEqual(1, build_zig.count(".strip = strip,"))

    def test_changed_files_diff_against_the_ci_diff_base(self) -> None:
        step = workflow_step(self.compare, "      - name: Record changed files for ceiling checks\n")
        script = run_script(step, "        ")
        self.assertIn('base="$(scripts/ci-diff-base.sh)"', script)
        self.assertIn('git diff --name-status -z "$base" HEAD >', script)
        self.assertNotIn("$BASE_SHA", script)

    def annotation(self, delta: str, section_format: str) -> str:
        step = action_step(self.action, "Annotate notable growth")
        result = run_bash(
            run_script(step, "      "),
            {"TARGET": "aarch64-macos", "DELTA_BYTES": delta, "SECTION_FORMAT": section_format},
        )
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout

    def test_the_growth_annotation_fits_the_platform_and_the_delta(self) -> None:
        grown = self.annotation("40000", "elf")
        self.assertTrue(grown.startswith("::warning title=Binary size increase::"), grown)
        self.assertIn("symbol attribution", grown)
        macos = self.annotation("40000", "macho")
        self.assertTrue(macos.startswith("::warning title=Binary size increase::"), macos)
        self.assertNotIn("symbol attribution", macos)
        shrunk = self.annotation("-100", "elf")
        self.assertTrue(shrunk.startswith("::warning title=Binary size budget::"), shrunk)
        self.assertNotIn("increase", shrunk)


class SectionSumBudgetTests(unittest.TestCase):
    """Growth budget gates real file-backed loaded section sizes, not page-padded file size."""

    def test_page_padding_file_growth_with_small_real_section_delta_passes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-section-pass-") as tmp:
            root = pathlib.Path(tmp)
            # Case 1: +65,544 file delta with +0 real section sum (and large NOBITS/padding/.comment changes).
            base_bin = root / "base-zero"
            head_bin = root / "head-zero"
            base_bin.write_bytes(b"b" * 100_000)
            head_bin.write_bytes(b"h" * (100_000 + 65_544))
            base_sec = root / "base-zero-sections.txt"
            head_sec = root / "head-zero-sections.txt"
            base_sec.write_text(
                "section size addr\n"
                ".rodata 20000 16777728\n"
                ".text 70000 18205056\n"
                ".tbss 65956 32198112\n"
                ".got 64 32263648\n"
                ".relro_padding 480 32263712\n"
                ".data 3784 32329248\n"
                ".bss 2251407 32333056\n"
                ".comment 40 0\n"
                "Total 2411731\n",
                encoding="utf-8",
            )
            head_sec.write_text(
                "section size addr\n"
                ".rodata 20000 16777728\n"
                ".text 70000 18205056\n"
                ".tbss 131492 32198128\n"
                ".got 64 32263656\n"
                ".relro_padding 472 32263720\n"
                ".data 3784 32329256\n"
                ".bss 2351407 32333056\n"
                ".comment 1064 0\n"
                "Total 2578283\n",
                encoding="utf-8",
            )
            report = build_report(
                base_binary=base_bin,
                head_binary=head_bin,
                base_sections=base_sec,
                head_sections=head_sec,
                base_sha="a" * 40,
                head_sha="b" * 40,
                target="aarch64-linux",
                ceiling_bytes=500_000,
                event="pull_request",
            )
            self.assertEqual("ok", report["status"])
            self.assertEqual([], report["budget"]["failures"])
            self.assertEqual([], report["budget"]["warnings"])
            self.assertFalse(report["budget"]["needs_attribution"])
            self.assertEqual(65_544, report["delta"]["size_bytes"])
            self.assertEqual(0, report["delta"]["section_bytes"])
            md = markdown_report(report)
            self.assertIn("+65,544 bytes", md)
            self.assertIn("+0 bytes", md)

            # Case 2: aarch64 64 KiB page-step growth (+65,544 file, +8 .rodata, -8 .relro_padding).
            v7850 = judge_budget(
                target="aarch64-linux",
                head_bytes=15_425_504,
                base_bytes=15_359_960,
                head_sections={
                    ".rodata": 1_361_800,
                    ".text": 13_993_056,
                    ".tbss": 65_956,
                    ".got": 64,
                    ".relro_padding": 472,
                    ".data": 3_784,
                    ".bss": 2_251_407,
                    ".comment": 40,
                },
                base_sections={
                    ".rodata": 1_361_792,
                    ".text": 13_993_056,
                    ".tbss": 65_956,
                    ".got": 64,
                    ".relro_padding": 480,
                    ".data": 3_784,
                    ".bss": 2_251_407,
                    ".comment": 40,
                },
                ceiling_bytes=16_279_552,
                event="pull_request",
            )
            self.assertEqual([], v7850["failures"])
            self.assertEqual([], v7850["warnings"])
            self.assertFalse(v7850["needs_attribution"])
            self.assertEqual(8, v7850["section_delta_bytes"])
            self.assertEqual(65_544, v7850["file_delta_bytes"])

            # Case 3: small real .text growth crossing a 64 KiB page boundary (+70,392 file, +4,720 .text).
            v7809 = judge_budget(
                target="aarch64-linux",
                head_bytes=15_430_352,
                base_bytes=15_359_960,
                head_sections={".rodata": 1_361_792, ".text": 13_997_776, ".got": 64, ".data": 3_784},
                base_sections={".rodata": 1_361_792, ".text": 13_993_056, ".got": 64, ".data": 3_784},
                ceiling_bytes=16_279_552,
                event="pull_request",
            )
            self.assertEqual([], v7809["failures"])
            self.assertEqual([], v7809["warnings"])
            self.assertFalse(v7809["needs_attribution"])
            self.assertEqual(4_720, v7809["section_delta_bytes"])
            self.assertEqual(70_392, v7809["file_delta_bytes"])

    def test_real_section_growth_over_32_kib_fails_even_when_file_size_is_unchanged(self) -> None:
        for grown_section in (".text", ".rodata"):
            with self.subTest(section=grown_section), tempfile.TemporaryDirectory(prefix="fx-binary-size-hidden-") as tmp:
                root = pathlib.Path(tmp)
                base_bin = root / "base-fx"
                head_bin = root / "head-fx"
                # Identical file size (padding hides the real +33 KiB section growth).
                base_bin.write_bytes(b"b" * 200_000)
                head_bin.write_bytes(b"h" * 200_000)
                base_sec = root / "base-sections.txt"
                head_sec = root / "head-sections.txt"
                base_text, base_rodata = 70_000, 20_000
                head_text = base_text + (33 * KIB if grown_section == ".text" else 0)
                head_rodata = base_rodata + (33 * KIB if grown_section == ".rodata" else 0)
                base_sec.write_text(
                    f".text {base_text} 16384\n.rodata {base_rodata} 86016\n.data 1000 106496\n",
                    encoding="utf-8",
                )
                head_sec.write_text(
                    f".text {head_text} 16384\n.rodata {head_rodata} 86016\n.data 1000 106496\n",
                    encoding="utf-8",
                )
                report = build_report(
                    base_binary=base_bin,
                    head_binary=head_bin,
                    base_sections=base_sec,
                    head_sections=head_sec,
                    base_sha="a" * 40,
                    head_sha="b" * 40,
                    target="aarch64-linux",
                    ceiling_bytes=500_000,
                    event="pull_request",
                )
                self.assertEqual("fail", report["status"])
                self.assertEqual(1, len(report["budget"]["failures"]))
                failure = report["budget"]["failures"][0]
                self.assertIn("+33,792 bytes", failure)
                self.assertIn("+33.00 KiB", failure)
                self.assertIn("+0 bytes", failure)
                self.assertIn("+32.00 KiB limit", failure)
                self.assertTrue(report["budget"]["needs_attribution"])

    def test_missing_or_malformed_section_list_fails_closed(self) -> None:
        # Missing section dicts in judge_budget fail closed when base_bytes is given.
        for kwargs in (
            {"base_sections": None, "head_sections": {".text": 1000}},
            {"base_sections": {".text": 1000}, "head_sections": None},
            {"base_sections": {}, "head_sections": {".text": 1000}},
            {"base_sections": {".bss": 1000}, "head_sections": {".text": 1000}},
            {"base_sections": {".text": -1}, "head_sections": {".text": 1000}},
        ):
            with self.subTest(kwargs=kwargs), self.assertRaises(BinarySizeError):
                judge_budget(
                    target="aarch64-linux",
                    head_bytes=200_000,
                    base_bytes=200_000,
                    ceiling_bytes=500_000,
                    **kwargs,
                )

        # Malformed ELF section line and sectionless Mach-O report fail closed.
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-bad-sec-") as tmp:
            root = pathlib.Path(tmp)
            bad_elf = root / "bad-elf.txt"
            bad_elf.write_text(".text 70000 16384\n.rodata not-a-size 86016\n", encoding="utf-8")
            with self.assertRaises(BinarySizeError):
                binary_size.parse_elf_sections(bad_elf)

            empty_elf = root / "empty-elf.txt"
            empty_elf.write_text("section size addr\nTotal 0\n", encoding="utf-8")
            with self.assertRaises(BinarySizeError):
                binary_size.parse_elf_sections(empty_elf)

            sectionless_macho = root / "bad-macho.txt"
            sectionless_macho.write_text("Segment __TEXT: 65536\n", encoding="utf-8")
            with self.assertRaises(BinarySizeError):
                parse_macho_sections(sectionless_macho)


if __name__ == "__main__":
    unittest.main()
