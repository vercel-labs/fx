"""Checks scripts/tests/ci_modules.txt, the test modules that CI's "Test CI and
release scripts" step runs, one per line.

Every scripts/tests/test_*.py file must run in CI: in that list, in another
step that names it (RUN_ELSEWHERE), or be named in NOT_IN_CI with the reason.
The list keeps every module the step ran when it was one long command line
(OLD_LINE), so moving to the list dropped none.
"""

from __future__ import annotations

import pathlib
import re
import unittest

from scripts.tests.workflow_text import step_start, workflow_step

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
LIST = REPO_ROOT / "scripts" / "tests" / "ci_modules.txt"
CI = REPO_ROOT / ".github" / "workflows" / "pr.yml"
MODULE = re.compile(r"scripts\.tests\.test_[a-z0-9_]+")

# The modules the step ran, in this order, as one command line before the list.
OLD_LINE = (
    "scripts.tests.test_macos_signing scripts.tests.test_signed_macos scripts.tests.test_detect_macos_need "
    "scripts.tests.test_detect_ci_need scripts.tests.test_dev_channel_forward scripts.tests.test_fuzz_nightly "
    "scripts.tests.test_check_cli_shape scripts.tests.test_check_provider_versions scripts.tests.test_publish_libfx "
    "scripts.tests.test_workflow_temp_paths scripts.tests.test_dev_release scripts.tests.test_green_main "
    "scripts.tests.test_pgso_concurrency scripts.tests.test_release_dry_run scripts.tests.test_macos_e2e "
    "scripts.tests.test_cdn_backfill scripts.tests.test_unit_test_shards scripts.tests.test_e2e_shard_weights "
    "scripts.tests.test_check_test_sleeps scripts.tests.test_ci_job_limits scripts.tests.test_shellcheck_list "
    "scripts.tests.test_workflow_text scripts.tests.test_sdk_package_sizes scripts.tests.test_sdk_model_check "
    "scripts.tests.test_zig_cache scripts.tests.test_zig_imports scripts.tests.test_check_boundaries "
    "scripts.tests.test_child_process scripts.tests.test_process_state scripts.tests.test_shell_paths "
    "scripts.tests.test_e2e_apt_install scripts.tests.test_themes scripts.tests.test_version_file "
    "scripts.tests.test_delete_older_caches"
).split()

# The test modules another CI step runs by name, with the workflow it is in.
RUN_ELSEWHERE = {
    "scripts.tests.test_binary_size": "pr.yml",
    "scripts.tests.test_check_libfx_boundary": "pr.yml",
    "scripts.tests.test_check_public_surface": "pr.yml",
    "scripts.tests.test_check_unused_imports": "pr.yml",
    "scripts.tests.test_download_verified": "pr.yml",
    "scripts.tests.test_merge_group": "pr.yml",
    "scripts.tests.test_merge_group_base": "pr.yml",
    "scripts.tests.test_pgso_size_estimate": "pr.yml",
}

# The test modules no CI step runs, each with the reason. None today.
NOT_IN_CI: dict[str, str] = {}

STEP_NAME = "      - name: Test CI and release scripts\n"
STEP_BODY = (
    "        env:\n"
    "          PART: ${{ matrix.part }}\n"
    "        run: |\n"
    "          mapfile -t modules < <(awk -v part=\"$PART\" 'NR % 4 == part % 4' scripts/tests/ci_modules.txt)\n"
    '          test "${#modules[@]}" -gt 0\n'
    '          python3 -m unittest "${modules[@]}"\n'
)
STEP = STEP_NAME + STEP_BODY


def code_of(line: str) -> str:
    """`line` without its comment: a "#" at the line's start or after
    whitespace, in YAML and in shell alike."""
    return re.split(r"(?:^|\s)#", line, maxsplit=1)[0]


def listed_modules(listed_text: str) -> list[str]:
    """The modules in the list's text, one per line."""
    return [line for line in listed_text.split("\n") if MODULE.fullmatch(line)]


def ci_runs_the_list(ci: str) -> bool:
    """Whether pr.yml's text has the step that runs the list, once, and names
    the list nowhere else outside a comment."""
    named = sum("scripts/tests/ci_modules.txt" in code_of(line) for line in ci.splitlines())
    start = step_start(ci, STEP_NAME)
    if start == -1 or step_start(ci[start + len(STEP_NAME) :], STEP_NAME) != -1:
        return False
    return workflow_step(ci, STEP_NAME).startswith(STEP_BODY) and named == 1


def runs_module(ci: str, listed_text: str, module: str) -> bool:
    """Whether pr.yml's text `ci` runs `module`, such as
    "scripts.tests.test_zig_cache", through the list in `listed_text`."""
    return ci_runs_the_list(ci) and module in listed_modules(listed_text)


def ci_runs_module(module: str) -> bool:
    """Whether the real pr.yml runs `module` through the real list."""
    return runs_module(CI.read_text(encoding="utf-8"), LIST.read_text(encoding="utf-8"), module)


def module_problems(listed_text: str, test_files: list[str], workflows: dict[str, str]) -> list[str]:
    """Every way the list in `listed_text` could run a test module other than
    as it should: a line that is not one module, a module out of order, twice,
    or without its file, a module of OLD_LINE missing, a file in `test_files`
    (scripts/tests/test_*.py names, without .py) that runs nowhere, and a
    RUN_ELSEWHERE module its workflow does not run. `workflows` maps each
    workflow's file name to its text."""
    found = []
    lines = listed_text.split("\n")
    if lines[-1] != "":
        found.append("the list does not end with a newline")
    listed = lines[:-1] if lines[-1] == "" else lines
    for number, line in enumerate(listed, 1):
        if MODULE.fullmatch(line) is None:
            found.append(f"line {number} is not one scripts.tests module: {line!r}")
    modules = listed_modules(listed_text)
    if modules != sorted(modules):
        found.append("the list is not sorted")
    for module in sorted({module for module in modules if modules.count(module) > 1}):
        found.append(f"{module} is listed more than once")
    files = {f"scripts.tests.{name}" for name in test_files}
    for module in modules:
        if module not in files:
            found.append(f"{module} is listed but has no file")
    for module in OLD_LINE:
        if module not in modules:
            found.append(f"{module} ran before the list and is missing from it")
    for module in sorted(files):
        places = (module in modules) + (module in RUN_ELSEWHERE) + (module in NOT_IN_CI)
        if places == 0:
            found.append(f"{module} runs in no CI step; list it, or name it in NOT_IN_CI with the reason")
        elif places > 1:
            found.append(f"{module} is in more than one of the list, RUN_ELSEWHERE, and NOT_IN_CI")
    for module, workflow in RUN_ELSEWHERE.items():
        runs = re.compile(rf"(?m)^[ \t]*(?:-[ \t]+)?(?:run:[ \t]+)?python3 -m unittest\b[^\n#]*\b{re.escape(module)}\b")
        if not runs.search(workflows.get(workflow, "")):
            found.append(f"{module} is not run by {workflow}")
    for module, reason in NOT_IN_CI.items():
        if not reason.strip():
            found.append(f"{module} is not run in CI and gives no reason")
    return found


def real_inputs() -> tuple[str, list[str], dict[str, str]]:
    test_files = sorted(path.stem for path in (REPO_ROOT / "scripts" / "tests").glob("test_*.py"))
    workflows = {path.name: path.read_text(encoding="utf-8") for path in (REPO_ROOT / ".github" / "workflows").glob("*.yml")}
    return LIST.read_text(encoding="utf-8"), test_files, workflows


class CiModulesTests(unittest.TestCase):
    def test_the_list_runs_every_test_module(self) -> None:
        listed, test_files, workflows = real_inputs()
        self.assertEqual([], module_problems(listed, test_files, workflows))
        self.assertEqual(len(OLD_LINE), len(set(OLD_LINE)))
        self.assertLessEqual(set(OLD_LINE) | {"scripts.tests.test_ci_modules"}, set(listed_modules(listed)))

    def test_ci_runs_the_list(self) -> None:
        ci = CI.read_text(encoding="utf-8")
        self.assertTrue(ci_runs_the_list(ci))
        broken = {
            "the step removed": ci.replace(STEP, ""),
            "the step twice": ci.replace(STEP, STEP + "\n" + STEP),
            "the empty check removed": ci.replace('          test "${#modules[@]}" -gt 0\n', ""),
            "a discover instead": ci.replace(
                '          python3 -m unittest "${modules[@]}"\n',
                "          python3 -m unittest discover -s scripts/tests\n",
            ),
            "the list read by another step too": ci.replace(
                "      - name: Test the verified download script\n",
                "      - run: cat scripts/tests/ci_modules.txt\n      - name: Test the verified download script\n",
            ),
        }
        for case, text in broken.items():
            with self.subTest(case=case):
                self.assertNotEqual(ci, text)
                self.assertFalse(ci_runs_the_list(text))

    def test_a_comment_that_names_the_step_is_not_the_step(self) -> None:
        # The step's name line does not match at the end of a longer line,
        # here a comment in a renamed step.
        ci = CI.read_text(encoding="utf-8")
        renamed = ci.replace(STEP_NAME, f"      - name: Test scripts\n        #{STEP_NAME}", 1)
        self.assertIn(STEP, renamed)
        self.assertFalse(ci_runs_the_list(renamed))

    def test_each_broken_list_fails(self) -> None:
        listed, test_files, workflows = real_inputs()
        first, second = listed.split("\n")[:2]
        cases = {
            "a module removed": (listed.replace("scripts.tests.test_zig_cache\n", ""), "scripts.tests.test_zig_cache ran before the list and is missing from it"),
            "two modules swapped": (listed.replace(f"{first}\n{second}\n", f"{second}\n{first}\n", 1), "the list is not sorted"),
            "a module twice": (listed.replace(f"{first}\n", f"{first}\n{first}\n", 1), f"{first} is listed more than once"),
            "a blank line": (listed.replace(f"{first}\n", f"{first}\n\n", 1), "line 2 is not one scripts.tests module: ''"),
            "two modules on one line": (listed.replace(f"{first}\n{second}\n", f"{first} {second}\n", 1), f"line 1 is not one scripts.tests module: '{first} {second}'"),
            "a module with no file": (listed.replace(f"{first}\n", f"{first}\nscripts.tests.test_aaa_missing\n", 1), "scripts.tests.test_aaa_missing is listed but has no file"),
            "a commented module": (listed.replace("scripts.tests.test_zig_cache\n", "# scripts.tests.test_zig_cache\n"), "scripts.tests.test_zig_cache ran before the list and is missing from it"),
            "a trailing space": (listed.replace(f"{first}\n", f"{first} \n", 1), f"line 1 is not one scripts.tests module: '{first} '"),
            "no final newline": (listed.rstrip("\n"), "the list does not end with a newline"),
        }
        for case, (text, problem) in cases.items():
            with self.subTest(case=case):
                self.assertIn(problem, module_problems(text, test_files, workflows))

    def test_a_test_file_that_runs_nowhere_fails(self) -> None:
        listed, test_files, workflows = real_inputs()
        self.assertEqual(
            ["scripts.tests.test_new_thing runs in no CI step; list it, or name it in NOT_IN_CI with the reason"],
            module_problems(listed, [*test_files, "test_new_thing"], workflows),
        )

    def test_a_module_another_step_stops_running_fails(self) -> None:
        listed, test_files, workflows = real_inputs()
        changed = {**workflows, "pr.yml": workflows["pr.yml"].replace(" scripts.tests.test_download_verified", "")}
        self.assertEqual(
            ["scripts.tests.test_download_verified is not run by pr.yml"],
            module_problems(listed, test_files, changed),
        )
        # A comment that names it does not run it.
        changed = {**workflows, "pr.yml": workflows["pr.yml"].replace(
            "        run: python3 -m unittest scripts.tests.test_download_verified\n",
            "        run: true  # python3 -m unittest scripts.tests.test_download_verified\n",
        )}
        self.assertEqual(
            ["scripts.tests.test_download_verified is not run by pr.yml"],
            module_problems(listed, test_files, changed),
        )


if __name__ == "__main__":
    unittest.main()
