"""Checks that every workflow job restores a Zig cache that main saves.

.github/actions/setup-zig restores the cache its `cache-key` names, and
.github/actions/save-zig-cache saves it, only on main. A job that restores a
key no job saves on main starts from an empty cache on every run. A save step
reads the outputs of its job's own setup-zig step, `id: zig`; without that step
it has no key to save.
"""

from __future__ import annotations

import pathlib
import re
import unittest

from scripts.tests.workflow_text import TOP_LEVEL_KEY, header_line, workflow_files, workflow_jobs

SETUP_ZIG = "./.github/actions/setup-zig"
SAVE_ZIG_CACHE = "./.github/actions/save-zig-cache"
STEP_START = re.compile(r"(?m)^      - ")
EXPRESSION = re.compile(r"\$\{\{.*?\}\}")


def unquoted(value: str) -> str:
    value = re.sub(r"[ \t]+#.*$", "", value).strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        return value[1:-1]
    return value


def job_steps(job: str) -> list[str]:
    """The text of each step of `job`, after its `- `. A step's first key is on
    its first line with no indent, and its other keys are at eight spaces."""
    return STEP_START.split(job)[1:]


def step_key(step: str, key: str) -> str | None:
    found = re.search(rf"(?m)^(?:        )?{re.escape(key)}:[ \t]*(.+?)[ \t]*$", step)
    return None if found is None else unquoted(found.group(1))


def step_input(step: str, name: str) -> str | None:
    found = re.search(rf"(?m)^          {re.escape(name)}:[ \t]*(.+?)[ \t]*$", step)
    return None if found is None else unquoted(found.group(1))


def runs_on_main(workflow: str) -> bool:
    """Whether main runs `workflow`: on a push, on a schedule, or after another
    workflow ends. GitHub runs a scheduled workflow and a workflow_run workflow
    on the default branch, so their github.ref is main."""
    block = header_line("", "on").search(workflow)
    if block is None:
        return False
    end = TOP_LEVEL_KEY.search(workflow, block.end())
    triggers = workflow[block.end() : None if end is None else end.start()]
    return re.search(r"(?m)^  (?:push|schedule|workflow_run):", triggers) is not None


CALLED_WORKFLOW = re.compile(r"(?m)^    uses: \./\.github/workflows/([^\s@]+)[ \t]*(?:#.*)?$")


def workflows_main_runs(workflows: dict[str, str]) -> set[str]:
    """The names of the workflows in `workflows` that main runs: each one that
    runs_on_main finds, and each reusable workflow that one of those calls,
    since a called workflow runs with its caller's github.ref."""
    found = {name for name, text in workflows.items() if runs_on_main(text)}
    pending = list(found)
    while pending:
        for called in CALLED_WORKFLOW.findall(workflows[pending.pop()]):
            if called in workflows and called not in found:
                found.add(called)
                pending.append(called)
    return found


def saved_key_matches(saved: str, key: str) -> bool:
    """Whether restoring `key` finds the cache a job saves under `saved`. Each
    expression in `saved`, such as `${{ matrix.shard }}`, stands for any value."""
    if saved == key:
        return True
    if EXPRESSION.search(key):
        return False
    pattern = ".+".join(re.escape(part) for part in EXPRESSION.split(saved))
    return re.fullmatch(pattern, key) is not None


def zig_cache_problems(workflows: dict[str, str]) -> list[str]:
    """Every restore of a key that no job saves on main, and every save step
    without a setup-zig step with id zig in its job, in `workflows`, which maps
    each workflow's file name to its text."""
    found = []
    saved = []
    restored = []
    main_runs = workflows_main_runs(workflows)
    for file_name, workflow in workflows.items():
        on_main = file_name in main_runs
        for job_name, job in workflow_jobs(workflow).items():
            steps = job_steps(job)
            setups = [step for step in steps if step_key(step, "uses") == SETUP_ZIG]
            zig = [step for step in setups if step_key(step, "id") == "zig"]
            for step in setups:
                restored.append((f"{file_name}: {job_name}", step_input(step, "cache-key")))
            for step in steps:
                if step_key(step, "uses") != SAVE_ZIG_CACHE:
                    continue
                reads_zig = step_input(step, "cache-key") == "${{ steps.zig.outputs.cache-key }}" and step_input(
                    step, "cache-hit"
                ) == "${{ steps.zig.outputs.cache-hit }}"
                if len(zig) != 1 or not reads_zig:
                    found.append(f"{file_name}: {job_name} saves the Zig cache without its own setup-zig step with id zig")
                elif on_main:
                    saved.append(step_input(zig[0], "cache-key"))
    for where, key in restored:
        if key is None or not any(saved_key_matches(name, key) for name in saved if name is not None):
            found.append(f"{where} restores Zig cache {key}, which no job saves on main")
    return found


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
# The files that build or qualify a release binary. No Zig cache from an
# earlier run may reach them, so every Zig install there turns the cache off.
RELEASE_BUILDS = (
    ".github/actions/setup-pgso/action.yml",
    ".github/workflows/release.yml",
    ".github/workflows/release-dry-run.yml",
)
MLUGG_SETUP_ZIG = re.compile(r"^\s*(?:- )?uses:[ \t]*mlugg/setup-zig@")
STEP_DASH = re.compile(r"^(\s*)- ")


def step_around(lines: list[str], at: int) -> list[str]:
    """The lines of the step that holds line `at`: from its `- ` line to the
    next step at the same indent or the end of its list."""
    start = at
    while start >= 0 and STEP_DASH.match(lines[start]) is None:
        start -= 1
    if start < 0:
        raise AssertionError(f"line {at + 1} is in no step")
    indent = len(STEP_DASH.match(lines[start]).group(1))
    end = start + 1
    while end < len(lines):
        line = lines[end]
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        end += 1
    return lines[start:end]


def release_cache_problems(files: dict[str, str]) -> list[str]:
    """Every way a Zig cache could reach a release binary in `files`, which
    maps each of RELEASE_BUILDS to its text: a mlugg/setup-zig step that does
    not set use-cache to false or that names a cache key, a step that uses the
    shared setup-zig action, which restores main's cache, and a file with no
    Zig install at all, which this check would pass without reading."""
    found = []
    for name, text in files.items():
        lines = text.splitlines()
        installs = 0
        for number, line in enumerate(lines):
            if step_key(line.strip().removeprefix("- "), "uses") == SETUP_ZIG:
                found.append(f"{name}:{number + 1} uses {SETUP_ZIG}, which restores a Zig cache")
            if MLUGG_SETUP_ZIG.match(line) is None:
                continue
            installs += 1
            step = "\n".join(step_around(lines, number))
            use_cache = re.search(r"(?m)^\s+use-cache:[ \t]*(.+?)[ \t]*$", step)
            if use_cache is None or unquoted(use_cache.group(1)) != "false":
                found.append(f"{name}:{number + 1} installs Zig without use-cache: false")
            if re.search(r"(?m)^\s+cache-key:", step):
                found.append(f"{name}:{number + 1} names a Zig cache key")
        if installs == 0:
            found.append(f"{name} installs no Zig with mlugg/setup-zig")
    return found


def release_files() -> dict[str, str]:
    return {name: (REPO_ROOT / name).read_text(encoding="utf-8") for name in RELEASE_BUILDS}


def job(steps: str, name: str = "a") -> str:
    return f"  {name}:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 10\n    steps:\n{steps}"


SETUP = (
    "      - name: Setup Zig\n"
    "        id: zig\n"
    "        uses: ./.github/actions/setup-zig\n"
    "        with:\n"
    '          version: "0.17.1"\n'
    "          cache-key: {key}\n"
)
SAVE = (
    "      - name: Save Zig cache\n"
    "        uses: ./.github/actions/save-zig-cache\n"
    "        with:\n"
    "          cache-key: ${{ steps.zig.outputs.cache-key }}\n"
    "          cache-hit: ${{ steps.zig.outputs.cache-hit }}\n"
)
ON_PUSH = "on:\n  push:\n    branches: [main]\n  pull_request:\njobs:\n"


class ZigCacheTests(unittest.TestCase):
    def test_every_job_restores_a_cache_main_saves(self) -> None:
        workflows = {path.name: path.read_text(encoding="utf-8") for path in workflow_files()}
        # An empty read would pass with nothing checked.
        self.assertIn("ci.yml", workflows)
        self.assertEqual([], zig_cache_problems(workflows))

    def test_a_key_main_saves_passes(self) -> None:
        saver = ON_PUSH + job(SETUP.format(key="ci-build") + SAVE, "build")
        restorer = "on:\n  pull_request:\njobs:\n" + job(SETUP.format(key="ci-build"))
        self.assertEqual([], zig_cache_problems({"ci.yml": saver, "tla.yml": restorer}))

    def test_a_key_a_matrix_job_saves_passes(self) -> None:
        saver = ON_PUSH + job(SETUP.format(key="ci-unit-${{ matrix.shard }}") + SAVE, "unit")
        restorer = ON_PUSH + job(SETUP.format(key="ci-unit-0"), "fuzz")
        self.assertEqual([], zig_cache_problems({"ci.yml": saver, "fuzz.yml": restorer}))

    def test_a_key_no_job_saves_fails(self) -> None:
        saver = ON_PUSH + job(SETUP.format(key="ci-build") + SAVE, "build")
        for key in ("ci-tla-mods", "ci-tla-mcp-host-${{ matrix.part }}", "ci-unit"):
            with self.subTest(key=key):
                restorer = ON_PUSH + job(SETUP.format(key=key), "tla")
                self.assertEqual(
                    [f"tla.yml: tla restores Zig cache {key}, which no job saves on main"],
                    zig_cache_problems({"ci.yml": saver, "tla.yml": restorer}),
                )

    def test_a_key_saved_only_by_a_workflow_main_never_runs_fails(self) -> None:
        for triggers in ("  pull_request:\n", "  workflow_dispatch:\n", "  pull_request:\n    branches: [main]\n"):
            with self.subTest(triggers=triggers):
                saver = f"on:\n{triggers}jobs:\n" + job(SETUP.format(key="ci-build") + SAVE, "build")
                self.assertEqual(
                    ["ci.yml: build restores Zig cache ci-build, which no job saves on main"],
                    zig_cache_problems({"ci.yml": saver}),
                )

    def test_a_key_saved_by_a_scheduled_or_workflow_run_workflow_passes(self) -> None:
        for triggers in (
            '  schedule:\n    - cron: "7,37 * * * *"\n  workflow_dispatch:\n',
            "  workflow_run:\n    workflows: [CI]\n    types: [completed]\n    branches: [main]\n",
        ):
            with self.subTest(triggers=triggers):
                saver = f"on:\n{triggers}jobs:\n" + job(SETUP.format(key="dev-release-${{ matrix.name }}") + SAVE, "build")
                restorer = "on:\n  pull_request:\njobs:\n" + job(SETUP.format(key="dev-release-linux-x86_64"))
                self.assertEqual([], zig_cache_problems({"dev-release.yml": saver, "tla.yml": restorer}))

    def test_a_key_saved_by_a_workflow_a_main_run_calls_passes(self) -> None:
        build = "on:\n  workflow_call:\njobs:\n" + job(SETUP.format(key="dev-release-${{ matrix.name }}") + SAVE, "build")
        caller = '  schedule:\n    - cron: "7,37 * * * *"\n'
        dev_release = f"on:\n{caller}jobs:\n  build:\n    uses: ./.github/workflows/dev-build.yml\n"
        restorer = "on:\n  pull_request:\njobs:\n" + job(SETUP.format(key="dev-release-linux-x86_64"))
        self.assertEqual(
            [], zig_cache_problems({"dev-release.yml": dev_release, "dev-build.yml": build, "tla.yml": restorer})
        )

    def test_a_key_saved_only_by_a_workflow_no_main_run_calls_fails(self) -> None:
        build = "on:\n  workflow_call:\njobs:\n" + job(SETUP.format(key="ci-build") + SAVE, "build")
        for caller in ("  pull_request:\n", "  workflow_dispatch:\n"):
            with self.subTest(caller=caller):
                dev_release = f"on:\n{caller}jobs:\n  build:\n    uses: ./.github/workflows/dev-build.yml\n"
                self.assertEqual(
                    ["dev-build.yml: build restores Zig cache ci-build, which no job saves on main"],
                    zig_cache_problems({"dev-release.yml": dev_release, "dev-build.yml": build}),
                )
        uncalled = "on:\n  workflow_call:\njobs:\n" + job(SETUP.format(key="ci-build") + SAVE, "build")
        self.assertEqual(
            ["dev-build.yml: build restores Zig cache ci-build, which no job saves on main"],
            zig_cache_problems({"dev-build.yml": uncalled}),
        )

    def test_no_zig_cache_reaches_a_release_binary(self) -> None:
        self.assertEqual([], release_cache_problems(release_files()))

    def test_a_cache_key_back_in_setup_pgso_fails(self) -> None:
        files = release_files()
        name = ".github/actions/setup-pgso/action.yml"
        self.assertEqual(2, files[name].count("        use-cache: false\n"))
        files[name] = files[name].replace("        use-cache: false\n", "        cache-key: pgso-macos-arm64\n", 1)
        problems = release_cache_problems(files)
        self.assertEqual(2, len(problems), problems)
        self.assertTrue(problems[0].endswith("installs Zig without use-cache: false"), problems)
        self.assertTrue(problems[1].endswith("names a Zig cache key"), problems)

    def test_a_cache_in_either_intel_build_fails(self) -> None:
        for name in (".github/workflows/release.yml", ".github/workflows/release-dry-run.yml"):
            for mutation in ("          use-cache: true\n", ""):
                with self.subTest(file=name, mutation=mutation or "line removed"):
                    files = release_files()
                    self.assertEqual(1, files[name].count("          use-cache: false\n"))
                    files[name] = files[name].replace("          use-cache: false\n", mutation)
                    problems = release_cache_problems(files)
                    self.assertEqual(1, len(problems), problems)
                    self.assertTrue(problems[0].startswith(f"{name}:"), problems)
                    self.assertTrue(problems[0].endswith("installs Zig without use-cache: false"), problems)

    def test_the_shared_setup_zig_in_a_release_build_fails(self) -> None:
        files = release_files()
        name = ".github/workflows/release.yml"
        files[name] = files[name].replace(
            "        uses: mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29 # v2\n",
            "        uses: ./.github/actions/setup-zig\n",
        )
        line = files[name].splitlines().index("        uses: ./.github/actions/setup-zig") + 1
        self.assertEqual(
            [f"{name}:{line} uses ./.github/actions/setup-zig, which restores a Zig cache",
             f"{name} installs no Zig with mlugg/setup-zig"],
            release_cache_problems(files),
        )

    def test_a_release_file_with_no_zig_install_fails(self) -> None:
        files = release_files()
        name = ".github/workflows/release-dry-run.yml"
        files[name] = "on:\n  workflow_dispatch:\njobs:\n" + job("      - run: true\n")
        self.assertEqual([f"{name} installs no Zig with mlugg/setup-zig"], release_cache_problems(files))

    def test_a_save_step_without_setup_zig_id_zig_fails(self) -> None:
        no_id = SETUP.format(key="ci-build").replace("        id: zig\n", "")
        other_id = SETUP.format(key="ci-build").replace("id: zig", "id: setup")
        for steps in ("      - uses: actions/checkout@v4\n" + SAVE, no_id + SAVE, other_id + SAVE):
            with self.subTest(steps=steps):
                workflow = ON_PUSH + job(SETUP.format(key="ci-build") + SAVE, "build") + job(steps, "conformance")
                self.assertIn(
                    "ci.yml: conformance saves the Zig cache without its own setup-zig step with id zig",
                    zig_cache_problems({"ci.yml": workflow}),
                )


if __name__ == "__main__":
    unittest.main()
