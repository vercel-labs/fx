"""Unit tests for scripts/check_ui_design.py."""

from __future__ import annotations

import pathlib
import tempfile
import unittest

from scripts import check_ui_design


class CheckUiDesignTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.write("AGENTS.md", "Read [src/ui/AGENTS.md](src/ui/AGENTS.md) and [src/ui/DESIGN.md](src/ui/DESIGN.md).\n")
        self.write("src/ui/render.zig", "// owner\n")
        self.write(
            "src/ui/DESIGN.md",
            "# Design\n- [sample](design/sample.md)\n- **UI-CORE-1 (One home):** rule\n",
        )
        self.write("src/ui/AGENTS.md", "# UI agents\nRead [DESIGN.md](DESIGN.md).\n")
        self.write(
            "src/ui/design/sample.md",
            "# Sample\n- **UI-F4.1 (One row):** `src/ui/render.zig`\n",
        )
        self.write(
            "src/ui/design_contract_tests.zig",
            'test "UI-F4.1 sample" {}\n',
        )

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write(self, rel_path: str, content: str) -> None:
        path = self.root / rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def test_valid_tree_passes(self) -> None:
        self.assertEqual(check_ui_design.check_repo(self.root), [])

    def test_real_repository_passes(self) -> None:
        self.assertEqual(check_ui_design.check_repo(check_ui_design.REPO_ROOT), [])

    def test_duplicate_rule_id_fails(self) -> None:
        self.write(
            "src/ui/design/sample.md",
            "# Sample\n- **UI-CORE-1 (Dup):** `src/ui/render.zig`\n- **UI-F4.1 (One row):** ok\n",
        )
        errors = check_ui_design.check_repo(self.root)
        self.assertTrue(any("duplicate rule ID UI-CORE-1" in e for e in errors), errors)

    def test_broken_link_and_missing_code_path_fail(self) -> None:
        self.write(
            "src/ui/design/sample.md",
            "# Sample\n- **UI-F4.1 (One row):** [missing](nope.md) `src/ui/missing.zig`\n",
        )
        errors = check_ui_design.check_repo(self.root)
        self.assertTrue(any("broken link" in e for e in errors), errors)
        self.assertTrue(any("missing referenced repo path" in e for e in errors), errors)

    def test_unindexed_design_doc_fails(self) -> None:
        self.write("src/ui/design/orphan.md", "# Orphan\n- **UI-X9.1 (Orphan):** rule\n")
        errors = check_ui_design.check_repo(self.root)
        self.assertTrue(any("unindexed design spec" in e for e in errors), errors)

    def test_unknown_rule_citation_in_contract_tests_fails(self) -> None:
        self.write("src/ui/design_contract_tests.zig", 'test "UI-Z9.9 bogus" {}\n')
        errors = check_ui_design.check_repo(self.root)
        self.assertTrue(any("undefined rule ID: UI-Z9.9" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
