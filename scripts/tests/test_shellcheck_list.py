"""Checks that CI lints every shell script the workflows call.

The required Shellcheck job runs `bash -n` and `shellcheck -x` on a list of
scripts in .github/workflows/ci.yml. A script that a workflow runs but that
list leaves out is never linted, so an edit to it can break CI or a release
unnoticed.
"""

from __future__ import annotations

import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"


def linted_scripts(ci: str) -> set[str]:
    """The scripts in the Shellcheck job's `scripts=(...)` list."""
    start = ci.index("          scripts=(\n")
    end = ci.index("          )\n", start)
    return set(re.findall(r"(?m)^            (\S+\.sh)$", ci[start:end]))


def called_scripts() -> set[str]:
    """Every shell script under scripts/ that some workflow names."""
    found = set()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        found |= set(re.findall(r"(scripts/[A-Za-z0-9_./-]+\.sh)\b", path.read_text(encoding="utf-8")))
    return found


class ShellcheckListTests(unittest.TestCase):
    def test_ci_lints_every_script_a_workflow_calls(self) -> None:
        linted = linted_scripts((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))
        self.assertEqual([], sorted(called_scripts() - linted))

    def test_every_linted_script_exists(self) -> None:
        for script in sorted(linted_scripts((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))):
            with self.subTest(script):
                self.assertTrue((REPO_ROOT / script).is_file())


if __name__ == "__main__":
    unittest.main()
