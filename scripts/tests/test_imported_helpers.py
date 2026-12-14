from __future__ import annotations

import json
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts.tests import imported_helpers as helpers


class FakeRepoTests(unittest.TestCase):
    """Each check reads a small repository of its own, with the module's REPO
    and WORKFLOWS pointed at it."""

    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        for name, value in (("REPO", self.root), ("WORKFLOWS", self.root / ".github" / "workflows")):
            patcher = mock.patch.object(helpers, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def write(self, path: str, text: str = "") -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


# From #6130's review (FXC-4384): `_direct` read only absolute imports of
# modules, so a relative import and a package's __init__.py were left out.
class ImportedHelpersTests(FakeRepoTests):
    def test_relative_imports_and_each_package_init_are_imports(self) -> None:
        self.write("scripts/__init__.py")
        self.write("scripts/entry.py", "import scripts.pkg.mod\nfrom scripts.plain import name\n")
        self.write("scripts/plain.py", "from scripts import other\nname = 1\n")
        self.write("scripts/other.py")
        self.write("scripts/pkg/__init__.py")
        self.write("scripts/pkg/mod.py", "from . import sibling\nfrom .. import top\nfrom .sub import deep\n")
        self.write("scripts/pkg/sibling.py")
        self.write("scripts/top.py")
        self.write("scripts/pkg/sub/__init__.py")
        self.write("scripts/pkg/sub/deep.py")
        self.write("scripts/unused.py")
        self.assertEqual(
            {
                "scripts/__init__.py",
                "scripts/other.py",
                "scripts/pkg/__init__.py",
                "scripts/pkg/mod.py",
                "scripts/pkg/sibling.py",
                "scripts/pkg/sub/__init__.py",
                "scripts/pkg/sub/deep.py",
                "scripts/plain.py",
                "scripts/top.py",
            },
            helpers.imported_helpers("scripts/entry.py"),
        )

    def test_a_relative_import_past_the_top_and_an_outside_module_add_nothing(self) -> None:
        self.write("scripts/__init__.py")
        self.write("scripts/entry.py", "from ... import far\nimport json\nfrom tests import x\n")
        self.write("far.py")
        self.write("tests/x.py")
        self.assertEqual(set(), helpers.imported_helpers("scripts/entry.py"))


class RealImportsTests(unittest.TestCase):
    def test_every_scripts_file_python_runs_for_an_entry_is_a_helper(self) -> None:
        # What Python itself loads when it imports the entry, from its
        # sys.modules: the AST reader may list more (an import inside a
        # function), never less.
        for module in ("scripts.fuzz_nightly", "scripts.pgso.stale", "scripts.unit_test_shards"):
            with self.subTest(module=module):
                code = (
                    "import importlib, json, sys\n"
                    f"importlib.import_module({module!r})\n"
                    "print(json.dumps(sorted(m.__file__ for n, m in sys.modules.items()"
                    " if (n == 'scripts' or n.startswith('scripts.')) and getattr(m, '__file__', None))))\n"
                )
                loaded = subprocess.run(
                    [sys.executable, "-c", code], cwd=helpers.REPO, check=True, capture_output=True, text=True,
                ).stdout
                files = {pathlib.Path(file).resolve().relative_to(helpers.REPO).as_posix() for file in json.loads(loaded)}
                entry = module.replace(".", "/") + ".py"
                self.assertEqual([], sorted(files - helpers.imported_helpers(entry) - {entry}))


# From #6130's review (FXC-4384): a quoted path kept its single quotes, a
# comment after a path stayed in it, and a comment line ended the list.
class PullRequestPathsTests(FakeRepoTests):
    def test_paths_lose_their_quotes_and_comments(self) -> None:
        self.write(
            ".github/workflows/w.yml",
            "on:\n"
            "  pull_request:\n"
            "    types: [opened]\n"
            "    paths:  # what starts it\n"
            "      - \"scripts/pgso/**\"  # the pipeline\n"
            "      # a note between two paths\n"
            "      - 'scripts/one.py'\n"
            "\n"
            "      - build.zig\n"
            "  workflow_dispatch:\n"
            "jobs:\n"
            "  a:\n"
            "    runs-on: x\n",
        )
        self.assertEqual(["scripts/pgso/**", "scripts/one.py", "build.zig"], helpers.pull_request_paths("w.yml"))

    def test_a_workflow_with_no_pull_request_paths_is_an_error(self) -> None:
        self.write(".github/workflows/w.yml", "on:\n  push:\n    paths:\n      - a\njobs:\n  a:\n    runs-on: x\n")
        with self.assertRaisesRegex(AssertionError, "has no pull_request paths"):
            helpers.pull_request_paths("w.yml")


# From #6162's review and gate (FXC-4384): the reader matched a path in a
# comment, missed `./scripts/...`, `"$GITHUB_WORKSPACE/scripts/..."`, and
# `python3 -m` of a package, and did not follow local composite actions.
class ScriptsRunByTests(FakeRepoTests):
    def setUp(self) -> None:
        super().setUp()
        for path in (
            "scripts/__init__.py",
            "scripts/pkg/__init__.py",
            "scripts/pkg/__main__.py",
            "scripts/smoke.sh",
            "scripts/fetch.sh",
            "scripts/one.sh",
            "scripts/two.sh",
            "scripts/hidden.sh",
            "scripts/outside.sh",
            "scripts/comment.py",
            "scripts/sibling.sh",
        ):
            self.write(path)
        self.write(
            ".github/workflows/w.yml",
            "# The jobs run scripts/outside.sh, says this comment.\n"
            "on:\n"
            "  pull_request:\n"
            "    paths:\n"
            "      - scripts/outside.sh\n"
            "jobs:\n"
            "  build:\n"
            "    runs-on: x\n"
            "    steps:\n"
            "      # see scripts/comment.py\n"
            "      - uses: ./.github/actions/one\n"
            "      - run: ./scripts/smoke.sh ./zig-out/bin/fx\n"
            "      - run: |\n"
            "          \"$GITHUB_WORKSPACE/scripts/fetch.sh\" url  # and scripts/hidden.sh\n"
            "          python3 -m scripts.pkg build\n"
            "          ../scripts/sibling.sh\n",
        )
        self.write(
            ".github/actions/one/action.yml",
            "runs:\n"
            "  using: composite\n"
            "  steps:\n"
            "    - uses: './.github/actions/two'\n"
            "    - run: scripts/one.sh\n"
            "      shell: bash\n",
        )
        self.write(
            ".github/actions/two/action.yaml",
            "runs:\n"
            "  using: composite\n"
            "  steps:\n"
            "    # - uses: ./.github/actions/gone\n"
            "    - run: \"${GITHUB_WORKSPACE}/scripts/two.sh\"\n"
            "      shell: bash\n",
        )

    def test_scripts_run_by_reads_job_code_and_the_local_actions(self) -> None:
        self.assertEqual(
            {
                "scripts/__init__.py",
                "scripts/fetch.sh",
                "scripts/one.sh",
                "scripts/pkg/__init__.py",
                "scripts/pkg/__main__.py",
                "scripts/smoke.sh",
                "scripts/two.sh",
            },
            helpers.scripts_run_by("w.yml"),
        )

    def test_local_actions_follow_an_action_that_another_uses(self) -> None:
        self.assertEqual({".github/actions/one", ".github/actions/two"}, helpers.local_actions("w.yml"))

    def test_an_action_with_no_metadata_file_is_an_error(self) -> None:
        (self.root / ".github/actions/two/action.yaml").unlink()
        with self.assertRaisesRegex(AssertionError, "has no action.yml"):
            helpers.local_actions("w.yml")


# From #6162's review (FXC-4384): `covered` used fnmatch, whose `*` crosses
# `/`, and it did not read `!` as an exclusion.
class CoveredTests(unittest.TestCase):
    def test_paths_match_as_github_reads_them(self) -> None:
        cases = [
            ("scripts/pgso/sub/x.py", ["scripts/pgso/*"], False),
            ("scripts/pgso/x.py", ["scripts/pgso/*"], True),
            ("scripts/pgso/sub/x.py", ["scripts/pgso/**"], True),
            ("scripts/a.py", ["*.py"], False),
            ("scripts/a.py", ["**.py"], True),
            ("scripts/smoke-binary.sh", ["scripts/**", "!scripts/smoke-binary.sh"], False),
            ("scripts/other.sh", ["scripts/**", "!scripts/smoke-binary.sh"], True),
            ("scripts/smoke-binary.sh", ["scripts/**", "!scripts/smoke-binary.sh", "scripts/smoke-binary.sh"], True),
            ("scripts/smoke-binary.sh", ["!scripts/smoke-binary.sh"], False),
            ("docs/fil.md", ["docs/file?.md"], True),
            ("docs/file.md", ["docs/file?.md"], True),
            ("docs/fileee.md", ["docs/file+.md"], True),
            ("docs/b.md", ["docs/[abc].md"], True),
            ("docs/d.md", ["docs/[abc].md"], False),
            ("a*b", ["a\\*b"], True),
            ("axb", ["a\\*b"], False),
            ("a.b", ["a.b"], True),
            ("axb", ["a.b"], False),
            # `**/` matches zero folders too, as in GitHub's filter pattern
            # cheat sheet (#6250's gate).
            ("README.md", ["**/README.md"], True),
            ("a/b/README.md", ["**/README.md"], True),
            ("xREADME.md", ["**/README.md"], False),
            ("README.md", ["**", "!**/README.md"], False),
            ("docs/README.md", ["docs/**/*.md"], True),
            ("docs/hello.md", ["**/docs/**"], True),
        ]
        for path, paths, expected in cases:
            with self.subTest(path=path, paths=paths):
                self.assertEqual(expected, helpers.covered(path, paths))


if __name__ == "__main__":
    unittest.main()
