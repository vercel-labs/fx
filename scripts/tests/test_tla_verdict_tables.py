"""Checks the verdict table of every tests/tla check script that uses tlc_verdicts.

tests/tla/lib/tlc.sh reads one check per row: <Spec> <config> <expect> [flags].
A row with fewer fields, or one that names a spec or config with no file,
fails only when someone runs that script with no arguments, which CI does not
do for most models. This test reads each table without running TLC.
"""

from __future__ import annotations

import pathlib
import re
import subprocess
import tempfile
import unittest
from collections.abc import Iterable, Mapping

from scripts.tests.test_ci_modules import code_of
from scripts.tests.test_shellcheck_list import CALLED_SCRIPT
from scripts.tests.test_zig_cache import job_steps
from scripts.tests.workflow_text import (
    WORKFLOWS,
    header_line,
    key_value,
    run_script,
    space_indent,
    workflow_files,
    workflow_jobs,
)

ROOT = pathlib.Path(__file__).resolve().parents[2]
TLA = ROOT / "tests" / "tla"

TABLE_START = re.compile(r"""^tlc_verdicts\b.*<<-?\s*(['"]?)(\w+)\1""")
WORK_DIR = re.compile(r"""^CDPATH='' cd -- "\$\(dirname -- "\$0"\)/([^"]*)"$""", re.MULTILINE)


def verdict_rows(script: pathlib.Path) -> list[tuple[int, list[str]]]:
    """Returns each table row's line number and fields, without blank and # lines."""
    rows: list[tuple[int, list[str]]] = []
    lines = script.read_text().splitlines()
    index = 0
    while index < len(lines):
        start = TABLE_START.match(lines[index])
        index += 1
        if not start:
            continue
        end_tag = start.group(2)
        while index < len(lines) and lines[index] != end_tag:
            fields = lines[index].split()
            if fields and not fields[0].startswith("#"):
                rows.append((index + 1, fields))
            index += 1
        index += 1
    return rows


def work_dir(script: pathlib.Path) -> pathlib.Path:
    """Returns the folder the script runs TLC from, as its cd line names it."""
    found = WORK_DIR.search(script.read_text())
    if found is None:
        raise AssertionError(f"{script.relative_to(ROOT)} has no cd to its own folder")
    return (script.parent / found.group(1)).resolve()


def table_scripts() -> list[pathlib.Path]:
    return sorted(path for path in TLA.rglob("*.sh") if path.parent.name != "lib" and verdict_rows(path))


class TlaVerdictTablesTest(unittest.TestCase):
    def test_the_tables_are_found(self) -> None:
        scripts = table_scripts()
        self.assertIn(TLA / "session" / "check.sh", scripts)
        self.assertGreater(len(verdict_rows(TLA / "session" / "check.sh")), 100)

    def test_every_row_names_a_spec_a_config_and_a_verdict(self) -> None:
        for script in table_scripts():
            folder = work_dir(script)
            for line, fields in verdict_rows(script):
                where = f"{script.relative_to(ROOT)}:{line}: {' '.join(fields)}"
                with self.subTest(row=where):
                    self.assertGreaterEqual(len(fields), 3, f"{where}: want <Spec> <config> <expect>")
                    spec, config = fields[0], fields[1]
                    self.assertTrue((folder / f"{spec}.tla").is_file(), f"{where}: no {spec}.tla")
                    self.assertTrue((folder / f"{config}.cfg").is_file(), f"{where}: no {config}.cfg")


class TlcDefaultWorkersTest(unittest.TestCase):
    def _default_workers(self, cfg_text: str, expect: str) -> str:
        tlc_sh = TLA / "lib" / "tlc.sh"
        with tempfile.TemporaryDirectory() as tmp:
            cfg = pathlib.Path(tmp) / "test.cfg"
            cfg.write_text(cfg_text, encoding="utf-8")
            result = subprocess.run(
                ["sh", "-eu", "-c", '. "$1"; tlc_default_workers "$2" "$3"', "_", str(tlc_sh), str(cfg), expect],
                check=True,
                capture_output=True,
                text=True,
            )
            return result.stdout.strip()

    def test_line_comment_with_open_block_marker_does_not_hide_later_invariants(self) -> None:
        cfg = (
            "INIT Init\n"
            "NEXT Next\n"
            "\\* note (* not a block comment\n"
            "INVARIANT Inv1\n"
            "INVARIANT Inv2\n"
        )
        self.assertEqual(self._default_workers(cfg, "Inv1"), "1")

    def test_block_comment_with_line_comment_marker_still_closes_before_invariant(self) -> None:
        cfg = (
            "INIT Init\n"
            "NEXT Next\n"
            "INVARIANT Inv1\n"
            "(* note \\* still inside block *) INVARIANT Inv2\n"
        )
        self.assertEqual(self._default_workers(cfg, "Inv1"), "1")

    def test_block_and_line_comments_do_not_force_single_worker(self) -> None:
        cfg = (
            "INIT Init\n"
            "NEXT Next\n"
            "(* INVARIANT IgnoredBlock1\n"
            "   IgnoredBlock2 *)\n"
            "INVARIANT (* inline *) TypeOK \\* INVARIANT IgnoredLine\n"
            "INVARIANT Inv1\n"
        )
        self.assertEqual(self._default_workers(cfg, "Inv1"), "auto")

    def test_single_vs_multi_and_special_verdicts(self) -> None:
        single_with_typeok = "INIT Init\nNEXT Next\nINVARIANT TypeOK\nINVARIANT Inv1\n"
        self.assertEqual(self._default_workers(single_with_typeok, "Inv1"), "auto")
        self.assertEqual(self._default_workers(single_with_typeok, "TypeOK"), "1")
        self.assertEqual(self._default_workers(single_with_typeok, "deadlock"), "1")
        self.assertEqual(self._default_workers(single_with_typeok, "temporal"), "auto")
        self.assertEqual(self._default_workers(single_with_typeok, "-"), "auto")
        self.assertEqual(self._default_workers("INIT Init\nNEXT Next\n", "deadlock"), "auto")


# TLA+ check.sh scripts not yet executed directly in CI, mapped to the factual
# reason each remains unwired. Keep keys sorted; remove an entry when wired.
UNWIRED_TLA_CHECKS: dict[str, str] = {
    "tests/tla/assistant_stream/check.sh": "CI runs paced-trace.test.ts driver only; check.sh exceeded 90s cap on 4-vCPU amd64, needs up to 15m timing",
    "tests/tla/clipboard_protocol/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/clipboard_read/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/compaction/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/doctor/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/flight_recorder/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/flow_ledger/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/fuzzy_match/check.sh": "Calls bun run verify, requiring tests/e2e, zig, src/, and a built fx binary",
    "tests/tla/gemini_auth/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/image_route/check.sh": "Calls bun run verify, requiring tests/e2e, zig, src/, and a built fx binary",
    "tests/tla/incremental_transcript/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/indexer/check.sh": "Exceeded 90s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/intercom/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/mcp/check.sh": "CI runs run.py check directly; full check.sh exceeded 45s cap on 4-vCPU amd64",
    "tests/tla/mcp_host/check.sh": "CI runs models via drivers/mcp_host/models.test.ts; check.sh exceeded 45s cap on 4-vCPU amd64",
    "tests/tla/monitor/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/process_group/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/prompt_context/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/runner/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/screen_proof/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/session_manager/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/session_picker/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/team_readiness/check.sh": "Listed in pr.yml shellcheck only; exceeded 45s cap on 4-vCPU amd64",
    "tests/tla/theme/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/toolbox/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/turn_clock/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
    "tests/tla/usage/check.sh": "Exceeded 45s cap on 4-vCPU amd64; needs longer timing before wiring",
}

_RUN_BLOCK_HEADER = re.compile(r"(?m)^        run: [|>][-+]?(?:[ \t]+(?:#.*)?)?$")


def _steps_block(job: str) -> str:
    """Return the body of a job's own `steps:` block, or empty when absent."""
    header = header_line("    ", "steps").search(job)
    if header is None:
        return ""
    lines: list[str] = []
    for line in job[header.end() :].splitlines(keepends=True):
        if line.strip() and not line.lstrip().startswith("#") and space_indent(line) <= 4:
            break
        lines.append(line)
    return "".join(lines)


def _step_run_text(step: str) -> str | None:
    """Return the command text of a step's `run:` key, whether inline or block."""
    normalized = "        " + step
    value = key_value(normalized, "        ", "run")
    if value is None:
        return None
    if value == "|":
        return run_script(normalized, "        ")
    if value in ("|-", "|+", ">", ">-", ">+"):
        # run_script expects plain `run: |`; normalize other block indicators so
        # block-indent checks stay in workflow_text.
        rewritten = _RUN_BLOCK_HEADER.sub("        run: |", normalized, count=1)
        return run_script(rewritten, "        ")
    return value


def executed_tla_checks(workflows: Mapping[str, str] | None = None) -> set[str]:
    """Return `tests/tla/**/check.sh` paths executed in `run:` steps of
    `workflows` (filename -> YAML text), excluding comment lines and `pr.yml`'s
    `shellcheck` job."""
    if workflows is None:
        workflows = {path.name: path.read_text(encoding="utf-8") for path in workflow_files(WORKFLOWS)}
    found: set[str] = set()
    for filename, text in workflows.items():
        for job_name, job_body in workflow_jobs(text).items():
            if filename == "pr.yml" and job_name == "shellcheck":
                continue
            for step in job_steps(_steps_block(job_body)):
                script = _step_run_text(step)
                if script is None:
                    continue
                for line in script.splitlines():
                    for match in CALLED_SCRIPT.findall(code_of(line)):
                        if match.startswith("tests/tla/") and match.endswith("/check.sh"):
                            found.add(match)
    return found


def all_tla_check_scripts(root: pathlib.Path = ROOT) -> set[str]:
    """Return every `tests/tla/**/check.sh` file under `root`, POSIX-relative."""
    return {path.relative_to(root).as_posix() for path in (root / "tests" / "tla").rglob("check.sh") if path.is_file()}


def tla_check_coverage_problems(
    on_disk: Iterable[str],
    executed: Iterable[str],
    unwired: Mapping[str, object],
) -> list[str]:
    """Return all coverage discrepancies between `on_disk`, `executed`, and
    `unwired`."""
    disk_set = set(on_disk)
    exec_set = set(executed)
    unwired_keys = list(unwired)
    unwired_set = set(unwired_keys)
    problems: list[str] = []
    for path in sorted(disk_set - exec_set - unwired_set):
        problems.append(f"{path} is not executed by any workflow and not listed in UNWIRED_TLA_CHECKS")
    for path in sorted(unwired_set - disk_set):
        problems.append(f"{path} is in UNWIRED_TLA_CHECKS but does not exist on disk")
    for path in sorted(unwired_set & exec_set):
        problems.append(f"{path} is executed by a workflow; remove it from UNWIRED_TLA_CHECKS")
    if unwired_keys != sorted(unwired_keys):
        problems.append("UNWIRED_TLA_CHECKS keys must be sorted alphabetically")
    for path, reason in unwired.items():
        if not isinstance(reason, str) or len(reason.strip()) < 10:
            problems.append(f"{path} needs a string reason with at least 10 non-whitespace characters")
    return problems


class TlaWorkflowCoverageTest(unittest.TestCase):
    def test_every_tla_check_script_is_executed_or_listed(self) -> None:
        on_disk = all_tla_check_scripts()
        executed = executed_tla_checks()
        self.assertIn("tests/tla/acp/check.sh", executed)
        self.assertIn("tests/tla/acp_eof/check.sh", executed)
        self.assertNotIn("tests/tla/team_readiness/check.sh", executed)
        self.assertEqual([], tla_check_coverage_problems(on_disk, executed, UNWIRED_TLA_CHECKS))

    def test_unwired_new_script_is_rejected(self) -> None:
        problems = tla_check_coverage_problems(
            {"tests/tla/a/check.sh", "tests/tla/new_model/check.sh"},
            {"tests/tla/a/check.sh"},
            {},
        )
        self.assertEqual(
            ["tests/tla/new_model/check.sh is not executed by any workflow and not listed in UNWIRED_TLA_CHECKS"],
            problems,
        )

    def test_shellcheck_job_comments_and_non_run_decoys_do_not_count(self) -> None:
        pr_yml = (
            "on:\n  push:\n"
            "env:\n  TOP_DECOY: tests/tla/top_decoy/check.sh\n"
            "jobs:\n"
            "  shellcheck:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps:\n"
            "      - name: Lint\n"
            "        run: |\n"
            "          scripts=(\n"
            "            tests/tla/lint_only/check.sh\n"
            "          )\n"
            "  real:\n"
            "    runs-on: ubuntu-24.04\n"
            "    env:\n"
            "      JOB_DECOY: tests/tla/job_decoy/check.sh\n"
            "    steps:\n"
            "      - name: tests/tla/name_decoy/check.sh\n"
            "        env:\n"
            "          STEP_DECOY: tests/tla/step_decoy/check.sh\n"
            "        run: |\n"
            "          # tests/tla/comment_decoy/check.sh\n"
            "          echo ok # tests/tla/inline_comment_decoy/check.sh\n"
            "          tests/tla/block_real/check.sh\n"
            "      - run: TLA2TOOLS_JAR=x tests/tla/inline_real/check.sh\n"
        )
        self.assertEqual(
            {"tests/tla/block_real/check.sh", "tests/tla/inline_real/check.sh"},
            executed_tla_checks({"pr.yml": pr_yml}),
        )

    def test_missing_or_already_executed_unwired_entry_is_rejected(self) -> None:
        problems = tla_check_coverage_problems(
            {"tests/tla/live/check.sh"},
            {"tests/tla/live/check.sh"},
            {
                "tests/tla/ghost/check.sh": "No longer exists on disk after cleanup",
                "tests/tla/live/check.sh": "Already wired into a workflow job",
            },
        )
        self.assertEqual(
            [
                "tests/tla/ghost/check.sh is in UNWIRED_TLA_CHECKS but does not exist on disk",
                "tests/tla/live/check.sh is executed by a workflow; remove it from UNWIRED_TLA_CHECKS",
            ],
            problems,
        )

    def test_blank_reason_and_unsorted_keys_are_rejected(self) -> None:
        on_disk = {"tests/tla/a/check.sh", "tests/tla/b/check.sh"}
        self.assertEqual(
            ["tests/tla/a/check.sh needs a string reason with at least 10 non-whitespace characters"],
            tla_check_coverage_problems(on_disk, {"tests/tla/b/check.sh"}, {"tests/tla/a/check.sh": "   \t  "}),
        )
        self.assertEqual(
            ["UNWIRED_TLA_CHECKS keys must be sorted alphabetically"],
            tla_check_coverage_problems(
                on_disk,
                set(),
                {
                    "tests/tla/b/check.sh": "Exceeded 45s cap on 4-vCPU amd64",
                    "tests/tla/a/check.sh": "Exceeded 90s cap on 4-vCPU amd64",
                },
            ),
        )


if __name__ == "__main__":
    unittest.main()
