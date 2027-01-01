from __future__ import annotations

import pathlib
import re
import tempfile
import unittest

from scripts.tests.workflow_text import WORKFLOWS, workflow_files

# /tmp on its own or at the start of a path, not inside another word or path.
FIXED_TMP = re.compile(r"(?<![\w.$}/-])/tmp(?![\w-])")


def fixed_tmp_lines(text: str) -> list[str]:
    """Lines that name a fixed /tmp path, leaving out YAML and shell comments."""
    return [
        line.strip()
        for line in text.splitlines()
        if not line.lstrip().startswith("#") and FIXED_TMP.search(line)
    ]


def fixed_tmp_workflows(folder: pathlib.Path = WORKFLOWS) -> dict[str, list[str]]:
    """Each workflow in `folder` that names a fixed /tmp path, with those lines."""
    return {
        path.name: lines
        for path in workflow_files(folder)
        if (lines := fixed_tmp_lines(path.read_text(encoding="utf-8")))
    }


class WorkflowTempPathTests(unittest.TestCase):
    def test_no_workflow_writes_a_fixed_tmp_path(self) -> None:
        self.assertEqual(
            fixed_tmp_workflows(), {},
            "a fixed /tmp path is shared with every other run on the machine; use $RUNNER_TEMP, ${{ runner.temp }} or mktemp",
        )

    def test_a_yaml_workflow_is_checked_too(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            (folder / "a.yml").write_text("run: echo x > /tmp/a.txt\n", encoding="utf-8")
            (folder / "b.yaml").write_text("run: echo x > /tmp/b.txt\n", encoding="utf-8")
            self.assertEqual(["a.yml", "b.yaml"], sorted(fixed_tmp_workflows(folder)))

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
