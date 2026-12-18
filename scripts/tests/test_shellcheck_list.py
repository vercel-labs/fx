"""Checks that CI lints every shell script the workflows call.

The required Shellcheck job runs `bash -n` and `shellcheck -x` on a list of
scripts in .github/workflows/ci.yml. A script that a workflow runs but that
list leaves out is never linted, so an edit to it can break CI or a release
unnoticed. The arch-v2 workflow runs the commands of the check files in
ci/arch-v2/ (ci/arch-v2/run.py), so a script one of them runs counts too.
"""

from __future__ import annotations

import importlib.util
import pathlib
import re
import sys
import tempfile
import unittest

from scripts.tests.workflow_text import WORKFLOWS, run_script, workflow_files, workflow_job, workflow_step

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def load_check_files():
    """ci/arch-v2/check_files.py, which reads the check files; its folder is
    no package."""
    name = "arch_v2_check_files"
    spec = importlib.util.spec_from_file_location(name, REPO_ROOT / "ci" / "arch-v2" / "check_files.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    # dataclasses looks the module up by name.
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


check_files = load_check_files()
# A script under scripts/, a model's checker under tests/tla/, or a benchmark
# script, with or without a leading ./.
CALLED_SCRIPT = re.compile(
    r"((?:scripts/[A-Za-z0-9_./-]+|tests/tla/[A-Za-z0-9_./-]+/check|benchmarks/[A-Za-z0-9_-]+)\.sh)\b"
)


SHELLCHECK_STEP = "      - name: Shellcheck Fx scripts\n"


def linted_scripts(ci: str) -> set[str]:
    """The scripts in the `scripts=(...)` list of the Shellcheck job's step:
    the lines between its whole `scripts=(` and `)` lines, read only from that
    step's own `run:` script, so a copy of the list elsewhere in ci.yml does
    not stand in for it."""
    script = run_script(workflow_step(workflow_job(ci, "lint-scripts"), SHELLCHECK_STEP), "        ")
    start = re.search(r"(?m)^scripts=\($\n", script)
    if start is None:
        raise AssertionError("the Shellcheck step has no scripts=( line")
    end = re.compile(r"(?m)^\)$").search(script, start.end())
    if end is None:
        raise AssertionError("the Shellcheck step's scripts=( list has no ) line")
    return set(re.findall(r"(?m)^  (\S+\.sh)$", script[start.end() : end.start()]))


def named_scripts(workflow: str) -> set[str]:
    """Every script `workflow` names outside a comment line: under scripts/,
    a tests/tla/**/check.sh, or a benchmarks/*.sh."""
    found = set()
    for line in workflow.splitlines():
        if not line.lstrip().startswith("#"):
            found |= set(CALLED_SCRIPT.findall(line))
    return found


def called_scripts(folder: pathlib.Path = WORKFLOWS) -> set[str]:
    """Every script that some workflow in `folder` calls."""
    found = set()
    for path in workflow_files(folder):
        found |= named_scripts(path.read_text(encoding="utf-8"))
    return found


def check_file_scripts(repo: pathlib.Path = REPO_ROOT) -> set[str]:
    """Every script that a command of a check file in repo/ci/arch-v2/ runs."""
    found = set()
    for file in check_files.tree_files(repo).values():
        for check in file.checks:
            for arg in check.argv:
                found |= set(CALLED_SCRIPT.findall(arg))
    return found


class ShellcheckListTests(unittest.TestCase):
    def test_ci_lints_every_script_a_workflow_calls(self) -> None:
        linted = linted_scripts((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))
        self.assertEqual([], sorted(called_scripts() - linted))

    def test_ci_lints_every_script_an_arch_v2_check_file_runs(self) -> None:
        # A check file in ci/arch-v2/ runs
        # scripts/check-architecture-ratchet.sh, which no workflow names.
        linted = linted_scripts((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))
        self.assertEqual([], sorted(check_file_scripts() - linted))

    def test_a_script_a_check_file_runs_is_found(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = pathlib.Path(folder)
            (repo / "ci" / "arch-v2").mkdir(parents=True)
            # The ticket is built at run time: scripts/check-public-surface.sh
            # rejects ticket IDs in scripts/, though check files carry them.
            ticket = "FXC" + "-1"
            (repo / "ci" / "arch-v2" / f"{ticket}.json").write_text(
                f'{{"ticket": "{ticket}", "state": "pending", "checks": ['
                '{"name": "a", "argv": ["bash", "scripts/check-a.sh", "--ci"]},'
                '{"name": "b", "argv": ["./scripts/sub/check-b.sh"]},'
                '{"name": "c", "argv": ["python3", "-m", "scripts.check_c"]}]}',
                encoding="utf-8",
            )
            (repo / "ci" / "arch-v2" / "notes.json").write_text('{"argv": ["scripts/not-a-check.sh"]}', encoding="utf-8")
            self.assertEqual({"scripts/check-a.sh", "scripts/sub/check-b.sh"}, check_file_scripts(repo))

    def test_a_copy_of_the_list_elsewhere_is_not_the_shellcheck_list(self) -> None:
        # The list is read from the Shellcheck step's own `scripts=(`, not
        # the first one in ci.yml, so a copy in an earlier job does not stand
        # in for it after a script drops out of it.
        ci = (WORKFLOWS / "ci.yml").read_text(encoding="utf-8")
        start = ci.index("          scripts=(\n")
        copy = ci[start : ci.index("          )\n", start) + len("          )\n")]
        dropped = "            scripts/check-agents-boundary.sh\n"
        self.assertIn(dropped, copy)
        broken = ci.replace(copy, copy.replace(dropped, "", 1), 1).replace(
            "\n  lint-scripts:\n", f"\n  lint-copy:\n    runs-on: x\n    steps:\n      - run: |\n{copy}\n  lint-scripts:\n", 1
        )
        self.assertIn(dropped, broken)
        self.assertIn("scripts/check-agents-boundary.sh", linted_scripts(ci))
        self.assertNotIn("scripts/check-agents-boundary.sh", linted_scripts(broken))

    def test_each_kind_of_called_script_is_found(self) -> None:
        workflow = (
            "    steps:\n"
            "      - run: ./scripts/check-public-surface.sh\n"
            "      - run: scripts/pgso/collect-crash-reports.sh out\n"
            '      - run: TLA2TOOLS_JAR="$jar" tests/tla/acp/check.sh --ci\n'
            "      - run: tests/tla/drivers/deep/check.sh\n"
            "      - run: ./benchmarks/startup.sh --ci\n"
            "      # tests/tla/mcp/check.sh and benchmarks/by-hand.sh run by hand.\n"
            "      - run: python3 benchmarks/check_budgets.py\n"
        )
        self.assertEqual(
            {
                "scripts/check-public-surface.sh",
                "scripts/pgso/collect-crash-reports.sh",
                "tests/tla/acp/check.sh",
                "tests/tla/drivers/deep/check.sh",
                "benchmarks/startup.sh",
            },
            named_scripts(workflow),
        )

    def test_every_linted_script_exists(self) -> None:
        for script in sorted(linted_scripts((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))):
            with self.subTest(script):
                self.assertTrue((REPO_ROOT / script).is_file())


if __name__ == "__main__":
    unittest.main()
