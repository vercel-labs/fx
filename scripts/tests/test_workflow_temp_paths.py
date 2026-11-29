from __future__ import annotations

import pathlib
import re
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
# /tmp on its own or at the start of a path, not inside another word or path.
FIXED_TMP = re.compile(r"(?<![\w.$}/-])/tmp(?![\w-])")


def fixed_tmp_lines(text: str) -> list[str]:
    """Lines that name a fixed /tmp path, leaving out YAML and shell comments."""
    return [
        line.strip()
        for line in text.splitlines()
        if not line.lstrip().startswith("#") and FIXED_TMP.search(line)
    ]


class WorkflowTempPathTests(unittest.TestCase):
    def test_no_workflow_writes_a_fixed_tmp_path(self) -> None:
        found = {
            path.name: lines
            for path in sorted(WORKFLOWS.glob("*.yml"))
            if (lines := fixed_tmp_lines(path.read_text(encoding="utf-8")))
        }
        self.assertEqual(
            found, {},
            "a fixed /tmp path is shared with every other run on the machine; use $RUNNER_TEMP, ${{ runner.temp }} or mktemp",
        )

    def test_the_check_finds_each_form_of_a_fixed_tmp_path(self) -> None:
        for line in (
            "run: echo x > /tmp/latest.txt",
            '--data-binary "@/tmp/dev.json"',
            "body_path: /tmp/release-notes.md",
            "npm install --prefix /tmp",
            "cd /tmp && ls",
        ):
            with self.subTest(line=line):
                self.assertEqual(fixed_tmp_lines(line), [line])
        for line in (
            'echo x > "$RUNNER_TEMP/latest.txt"',
            "body_path: ${{ runner.temp }}/release-notes.md",
            "# a fixed /tmp path is shared",
            "path: dist/tmp/file",
            "run: mktemp -p /tmpfs",
        ):
            with self.subTest(line=line):
                self.assertEqual(fixed_tmp_lines(line), [])


if __name__ == "__main__":
    unittest.main()
