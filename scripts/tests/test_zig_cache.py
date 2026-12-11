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
# A block-style mapping key, quoted or not, with its value. The check reads
# only this plain form; any other way to write a step is refused.
KEY_LINE = re.compile(r"""^(?P<indent>[ ]*)(?P<dash>-[ ]+)?(?P<quote>["']?)(?P<key>[A-Za-z0-9_-]+)(?P=quote)[ \t]*:(?:[ \t]+(?P<value>.*?))?[ \t]*$""")
BLOCK_SCALAR = re.compile(r"^[|>][-+0-9]*$")
QUOTED = re.compile(r""""(?:[^"\\]|\\.)*"|'(?:[^']|'')*'""")
MLUGG = re.compile(r"mlugg/setup-zig", re.IGNORECASE)
SHARED_SETUP_ZIG = re.compile(r"\.github/actions/setup-zig\b", re.IGNORECASE)
ACTIONS_CACHE = re.compile(r"\bactions/cache\b", re.IGNORECASE)
# An anchor (&name), an alias (*name), or a merge key (<<), where YAML reads one.
ANCHOR = re.compile(r"(?:^|[\s\[{,:])[&*][A-Za-z0-9_]|<<[ \t]*:")


def without_comment(line: str) -> str:
    """`line` without its comment: a # at the start or after a space, outside quotes."""
    quote = ""
    for at, char in enumerate(line):
        if quote:
            if char == quote:
                quote = ""
        elif char in "\"'":
            quote = char
        elif char == "#" and (at == 0 or line[at - 1] in " \t"):
            return line[:at].rstrip()
    return line.rstrip()


def yaml_lines(text: str) -> list[tuple[int, str]]:
    """Each line of `text` that YAML reads as structure, with its 1-based
    number and without its comment: block scalars, such as a run: script,
    and blank lines are left out."""
    found = []
    block_indent = None
    for number, raw in enumerate(text.splitlines(), 1):
        if block_indent is not None:
            if not raw.strip() or len(raw) - len(raw.lstrip(" ")) > block_indent:
                continue
            block_indent = None
        line = without_comment(raw)
        if not line.strip():
            continue
        found.append((number, line))
        key = KEY_LINE.match(line)
        if key and key.group("value") is not None and BLOCK_SCALAR.match(key.group("value")):
            block_indent = len(key.group("indent")) + len(key.group("dash") or "")
    return found


def step_inputs(lines: list[tuple[int, str]], at: int) -> list[tuple[str, str]]:
    """Each key and value under the with: of the step that holds lines[at]:
    from the step's `- ` line to the next line at its indent or less."""
    def dash_of(line: str) -> re.Match[str] | None:
        key = KEY_LINE.match(line)
        return key if key and key.group("dash") else None

    start = at
    while start >= 0 and dash_of(lines[start][1]) is None:
        start -= 1
    if start < 0:
        raise AssertionError(f"line {lines[at][0]} is in no step")
    dash = dash_of(lines[start][1])
    dash_indent = len(dash.group("indent"))
    key_indent = dash_indent + len(dash.group("dash"))
    inputs = []
    inside_with = False
    for offset, (_, line) in enumerate(lines[start:]):
        indent = len(line) - len(line.lstrip(" "))
        if offset > 0 and indent <= dash_indent:
            break
        key = KEY_LINE.match(line)
        if key is None:
            continue
        if (key_indent if offset == 0 else indent) == key_indent:
            inside_with = key.group("key") == "with" and key.group("value") is None
        elif inside_with and key.group("dash") is None:
            inputs.append((key.group("key"), unquoted(key.group("value") or "")))
    return inputs


def release_cache_problems(files: dict[str, str]) -> list[str]:
    """Every way a Zig cache could reach a release binary in `files`, which
    maps each of RELEASE_BUILDS to its text: a mlugg/setup-zig step whose
    with: does not set use-cache to false exactly once or that names a cache
    key, the shared setup-zig action, which restores main's cache, any
    actions/cache step, which could restore one, a form of
    YAML this check does not read (a flow mapping, an anchor, an alias, a
    merge key, or mlugg/setup-zig outside a plain uses: line), and a file
    with no Zig install at all, which this check would pass without reading."""
    found = []
    for name, text in files.items():
        lines = yaml_lines(text)
        installs = 0
        for at, (number, line) in enumerate(lines):
            bare = QUOTED.sub('""', EXPRESSION.sub("", line))
            if "{" in bare or re.search(r"\[[^\]]*:", bare):
                found.append(f"{name}:{number} uses a flow mapping, which this check does not read")
            if ANCHOR.search(bare):
                found.append(f"{name}:{number} uses a YAML anchor, alias, or merge key, which this check does not read")
            if SHARED_SETUP_ZIG.search(line):
                found.append(f"{name}:{number} uses ./.github/actions/setup-zig, which restores a Zig cache")
            if ACTIONS_CACHE.search(line):
                found.append(f"{name}:{number} uses actions/cache, which could restore a Zig cache")
            if not MLUGG.search(line):
                continue
            key = KEY_LINE.match(line)
            uses = unquoted(key.group("value") or "") if key and key.group("key") == "uses" else ""
            if not uses.lower().startswith("mlugg/setup-zig@"):
                found.append(f"{name}:{number} names mlugg/setup-zig outside a plain uses: line")
                continue
            installs += 1
            inputs = step_inputs(lines, at)
            use_cache = [value for input_name, value in inputs if input_name == "use-cache"]
            if use_cache != ["false"]:
                found.append(f"{name}:{number} installs Zig without use-cache: false")
            if any(input_name == "cache-key" for input_name, _ in inputs):
                found.append(f"{name}:{number} names a Zig cache key")
        if installs == 0:
            found.append(f"{name} installs no Zig with mlugg/setup-zig")
    return found


def release_files() -> dict[str, str]:
    return {name: (REPO_ROOT / name).read_text(encoding="utf-8") for name in RELEASE_BUILDS}


def with_step_before_zig(text: str, step: str) -> str:
    """`text` with `step`, written with its `- ` at no indent, put in as a
    new step right before the file's first Setup Zig step."""
    found = re.search(r"(?m)^([ ]*)- name: Setup Zig\n", text)
    if found is None:
        raise AssertionError("the file has no Setup Zig step")
    indent = found.group(1)
    placed = "".join(f"{indent}{line}\n" if line else "\n" for line in step.splitlines())
    return text[: found.start()] + placed + text[found.start() :]


ZIG_PIN = "d1434d08867e3ee9daa34448df10607b98908d29"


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

    def test_each_way_to_write_a_cached_zig_install_fails(self) -> None:
        cases = {
            "a quoted uses value": (
                f'- name: Zig\n  uses: "mlugg/setup-zig@{ZIG_PIN}"\n  with:\n    version: "0.17.1"\n    use-cache: true\n',
                "installs Zig without use-cache: false",
            ),
            "an upper-case owner": (
                f"- name: Zig\n  uses: MLUGG/Setup-Zig@{ZIG_PIN}\n  with:\n    version: \"0.17.1\"\n    use-cache: true\n",
                "installs Zig without use-cache: false",
            ),
            "a flow-style mlugg step": (
                f'- {{name: Zig, uses: mlugg/setup-zig@{ZIG_PIN}, with: {{version: "0.17.1", use-cache: true}}}}\n',
                "uses a flow mapping, which this check does not read",
            ),
            "a flow-style shared setup-zig step": (
                '- {name: Zig, uses: ./.github/actions/setup-zig, with: {version: "0.17.1", cache-key: release}}\n',
                "uses ./.github/actions/setup-zig, which restores a Zig cache",
            ),
            "a YAML anchor": (
                f'- name: Zig\n  uses: &zig mlugg/setup-zig@{ZIG_PIN}\n  with:\n    version: "0.17.1"\n    use-cache: true\n',
                "uses a YAML anchor, alias, or merge key, which this check does not read",
            ),
            "a YAML alias": (
                '- name: Zig\n  uses: *zig\n  with:\n    version: "0.17.1"\n',
                "uses a YAML anchor, alias, or merge key, which this check does not read",
            ),
            "use-cache under env, not with": (
                f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n  env:\n    use-cache: false\n  with:\n    version: "0.17.1"\n',
                "installs Zig without use-cache: false",
            ),
            "a quoted cache-key": (
                f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n  with:\n    version: "0.17.1"\n    use-cache: false\n    "cache-key": release\n',
                "names a Zig cache key",
            ),
            "a quoted use-cache set to true": (
                f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n  with:\n    version: "0.17.1"\n    "use-cache": true\n',
                "installs Zig without use-cache: false",
            ),
            "use-cache given twice": (
                f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n  with:\n    use-cache: false\n    use-cache: true\n',
                "installs Zig without use-cache: false",
            ),
            "an actions/cache step": (
                "- name: Restore Zig\n  uses: actions/cache/restore@v4\n  with:\n    path: .zig-cache\n    key: zig\n",
                "uses actions/cache, which could restore a Zig cache",
            ),
        }
        for name in RELEASE_BUILDS:
            for case, (step, problem) in cases.items():
                with self.subTest(file=name, case=case):
                    files = release_files()
                    files[name] = with_step_before_zig(files[name], step)
                    problems = release_cache_problems(files)
                    self.assertTrue(any(found.startswith(f"{name}:") and found.endswith(problem) for found in problems), problems)

    def test_a_run_script_that_names_these_actions_is_not_a_step(self) -> None:
        files = release_files()
        name = ".github/workflows/release.yml"
        step = "- name: Note\n  run: |\n    echo 'uses: ./.github/actions/setup-zig and mlugg/setup-zig {a: b} &x'\n"
        files[name] = with_step_before_zig(files[name], step)
        self.assertEqual([], release_cache_problems(files))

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
