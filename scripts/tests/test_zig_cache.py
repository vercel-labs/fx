"""Checks that every workflow job restores a Zig cache that main saves.

.github/actions/setup-zig restores the cache its `cache-key` names, and
.github/actions/save-zig-cache saves it, only on main. A job that restores a
key no job saves on main starts from an empty cache on every run. A save step
reads the outputs of its job's own setup-zig step, `id: zig`; without that step
it has no key to save.
"""

from __future__ import annotations

import pathlib
import random
import re
import unittest

from scripts.tests.workflow_text import CALLED_WORKFLOW, header_line, key_value, trigger_blocks, workflow_files, workflow_jobs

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
    on the default branch, so their github.ref is main. The triggers are read
    with trigger_blocks, so a trigger that YAML does not read as one, such as
    `  push:#note`, raises instead of counting, and so does a one-line value,
    such as `on: push`. A workflow with no on: line does not run on main."""
    if re.search(r"(?m)^on:", workflow) is None:
        return False
    return not {"push", "schedule", "workflow_run"}.isdisjoint(trigger_blocks(workflow))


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


# pr.yml runs macOS jobs only for pull requests, so maintenance.yml saves main's
# entries for its jobs, and must build what they build for the entry to help.
MACOS = "pr.yml"
MACOS_JOBS = frozenset({"macos-build"})
MACOS_FILL = "maintenance.yml"
SHARDS = re.compile(r'(?m)^          - shard: (\d+)\n            label: "([^"]*)"$')
SHARD_ENV = re.compile(r"(?m)^      (UNIT_SHARD\w*: .*)$")
# pr.yml passes -Dupgrade-test-pubkey so macOS E2E can verify signed upgrades,
# while maintenance.yml must stay free of test keys (test_release_guard.py).
# In build.zig this option only enters fx's root build_options module (like
# git_commit), so maintenance.yml still warms the same dependencies, libc, and
# compiler_rt for macos-build.
UPGRADE_TEST_PUBKEY_FLAG = re.compile(r" -Dupgrade-test-pubkey=[0-9a-f]{64}(?:,[0-9a-f]{64})?(?=[ \t\n]|$)")


DELETE_OLDER_CACHES = "scripts/delete-older-caches.sh"
DELETE_OLDER_CACHES_CALL = re.compile(r'(?:^|[\s;&|("\'])(?:\./)?scripts/delete-older-caches\.sh["\']?[ \t]+(?!#)\S')
STATUS_CHECK_FN = re.compile(r"\b(?:always|cancelled|failure|success)\s*\(", re.IGNORECASE)


def step_scalar(step: str, key: str) -> str | None:
    """One-line or multiline scalar of `key:` in `step`, via `workflow_text.key_value`."""
    lines = ("        " + step).splitlines()
    head = key_value("\n".join(lines), "        ", key)
    if head is None:
        return None
    body = []
    for ln in lines[next(i for i, ln in enumerate(lines) if ln.startswith(f"        {key}:")) + 1 :]:
        if ln.strip() and not ln.startswith("         "):
            break
        body.append(ln)
    if head[:1] in ("|", ">"):
        return "\n".join(body).rstrip("\n")
    return " ".join(p for p in (head, *(re.sub(r"[ \t]+#.*$", "", ln).strip() for ln in body if ln.strip() and not ln.lstrip().startswith("#"))) if p)


def build_runs(job_text: str) -> list[str]:
    """The body of each run step in `job_text` that runs zig build."""
    return [b for s in job_steps(job_text) if "zig build" in (b := step_scalar(s, "run") or "")]


def cache_save_condition_problems(workflows: dict[str, str]) -> list[str]:
    """Every save-zig-cache or delete-older-caches.sh call whose `if:` names a status-check function."""
    found = []
    for name, text in workflows.items():
        for job_name, job_text in workflow_jobs(text).items():
            for s in job_steps(job_text):
                save = step_key(s, "uses") == SAVE_ZIG_CACHE
                delete = any(DELETE_OLDER_CACHES_CALL.search(ln) for ln in (step_scalar(s, "run") or "").splitlines() if not ln.lstrip().startswith("#"))
                if (save or delete) and (cond := step_scalar(s, "if")) and STATUS_CHECK_FN.search(cond):
                    label = step_key(s, "name") or (SAVE_ZIG_CACHE if save else DELETE_OLDER_CACHES)
                    found.append(f"{name}: {job_name}: {label} uses a status check in if: ({' '.join(cond.split())}); drop it (including explicit success()) to rely on implicit success()")
    return found


def macos_cache_problems(workflows: dict[str, str]) -> list[str]:
    """Every macOS cache job in pr.yml whose Zig cache no maintenance.yml job
    saves by building the same thing, in `workflows`, which maps each workflow's
    file name to its text: the same zig build steps, word for word (ignoring at
    most one well-formed -Dupgrade-test-pubkey flag on pr.yml's side only, since
    maintenance.yml must not carry test keys), for the same unit shards and
    shard variables."""
    def keyed_jobs(
        text: str, only: frozenset[str] | None = None, *, allow_test_pubkey: bool = False
    ) -> dict[str, tuple[list[str], list[tuple[str, str]], list[str]]]:
        found = {}
        for job_name, job_text in workflow_jobs(text).items():
            if only is not None and job_name not in only:
                continue
            runs = build_runs(job_text)
            if allow_test_pubkey:
                runs = [UPGRADE_TEST_PUBKEY_FLAG.sub("", run, count=1) for run in runs]
            for step in job_steps(job_text):
                if step_key(step, "uses") == SETUP_ZIG:
                    found[step_input(step, "cache-key")] = (
                        runs, SHARDS.findall(job_text), SHARD_ENV.findall(job_text)
                    )
        return found

    fill = keyed_jobs(workflows[MACOS_FILL])
    found = []
    for key, build in keyed_jobs(workflows[MACOS], MACOS_JOBS, allow_test_pubkey=True).items():
        if not build[0]:
            found.append(f"{MACOS} builds nothing with zig build for Zig cache {key}")
        elif key not in fill:
            found.append(f"{MACOS_FILL} saves no Zig cache {key}")
        elif fill[key] != build:
            found.append(f"{MACOS_FILL} builds something other than {MACOS} for Zig cache {key}")
    return found


MAIN_GUARD = "    if: github.ref == 'refs/heads/main'\n"
MAIN_REF = "github.ref == 'refs/heads/main'"


def macos_fill_problems(workflow: str) -> list[str]:
    """Every way maintenance.yml, whose text is `workflow`, could run
    somewhere other than on main: a trigger other than schedule and
    workflow_dispatch, and a job without the refs/heads/main guard. A trigger
    that trigger_blocks cannot read, such as a quoted `  'push':`, raises."""
    found = []
    triggers = sorted(trigger_blocks(workflow))
    if triggers != ["schedule", "workflow_dispatch"]:
        found.append(f"{MACOS_FILL} starts on {triggers}, not only on schedule and workflow_dispatch")
    for job_name, job_text in workflow_jobs(workflow).items():
        steps = header_line("    ", "steps").search(job_text)
        before_steps = job_text if steps is None else job_text[: steps.start()]
        if not re.search(r"(?m)^    if:.*(?:\n      .*)*" + re.escape(MAIN_REF), before_steps):
            found.append(f"{MACOS_FILL}: {job_name} runs without the refs/heads/main guard")
    return found


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
# The files that build or qualify a release binary. No Zig cache from an
# earlier run may reach them.
RELEASE_BUILDS = (
    ".github/actions/setup-pgso/action.yml",
    ".github/actions/setup-llvm/action.yml",
    ".github/workflows/_release-build.yml",
    ".github/workflows/release.yml",
    ".github/workflows/release-dry-run.yml",
    ".github/workflows/pgso-linux-arm64.yml",
    ".github/workflows/pgso-linux-x86_64.yml",
    ".github/workflows/pgso-macos-arm64.yml",
)
RELEASE_WORKFLOWS = tuple(name for name in RELEASE_BUILDS if name.startswith(".github/workflows/"))
NO_CACHE = "use-cache: false"
NO_WORKFLOW_CACHE = "cache-mode: none"
BUN_NO_CACHE = "no-cache: true"
BUN_USES = "uses: oven-sh/setup-bun@0c5077e51419868618aeaa5fe8019c62421857d6 # v2"
BUN_VERSION_LINE = re.compile(r'bun-version: "[0-9]+\.[0-9]+\.[0-9]+"')
# The one Zig setup action these files may use: mlugg/setup-zig at the commit
# its v2 tag named when it was pinned. Another setup-zig action, such as
# goto-bus-stop/setup-zig, caches by default without a line that names a cache.
ZIG_USES = "uses: mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29 # v2"
# The local actions these files may use, both read by this check: setup-pgso,
# which the PGSO workflows use, and setup-llvm, which setup-pgso uses. Another
# one could wrap the shared setup-zig action or a cache step unseen.
RELEASE_ACTIONS = frozenset({
    "uses: ./.github/actions/setup-pgso",
    "uses: ./.github/actions/setup-llvm",
})
# The workflows a release job may call: the reusable release-build workflow and
# the three PGSO workflows, all of which this check reads too. Another one,
# such as dev-build.yml, installs Zig through the shared setup-zig action and
# restores main's cache.
RELEASE_CALLS = frozenset({
    "uses: ./.github/workflows/_release-build.yml",
    "uses: ./.github/workflows/pgso-linux-arm64.yml",
    "uses: ./.github/workflows/pgso-linux-x86_64.yml",
    "uses: ./.github/workflows/pgso-macos-arm64.yml",
})
# Each Zig install there is a mlugg/setup-zig uses: line followed by these
# lines, with nothing between them.
ZIG_INSTALL_TAIL = ("with:", 'version: "0.17.1"', NO_CACHE)
# The other lines in those files that name a cache, each trimmed: two CDN
# headers in Release's upload and the Zig runtime files the PGSO seed keeps.
# None of them restores a cache. A new line that names one must be added here.
ALLOWED_CACHE_LINES = frozenset({
    '-H "x-cache-control-max-age: 31536000" \\',
    '-H "x-cache-control-max-age: 60" \\',
    "${{ runner.temp }}/fx-pgso-seed/cache/global/o/*/crt1.o",
    "${{ runner.temp }}/fx-pgso-seed/cache/global/o/*/libc.a",
    "${{ runner.temp }}/fx-pgso-seed/cache/global/o/*/libcompiler_rt.a",
})


def release_cache_problems(files: dict[str, str]) -> list[str]:
    """Every line of `files`, which maps each of RELEASE_BUILDS to its text,
    that could let a Zig cache reach a release binary. The rule reads lines,
    not YAML, so a new way of writing a step cannot slip past it: every line
    that is not a comment and names a cache, in any case, must be
    `use-cache: false` or an allowed line; every line that names a setup-zig
    action must be the pinned mlugg/setup-zig uses: line, followed by `with:`,
    the Zig version, and `use-cache: false`; every line that names a workflow
    must call an allowed release workflow (_release-build.yml or a PGSO
    workflow); every line that names a local
    action must use setup-pgso or setup-llvm; and the shared setup-zig action,
    which restores main's cache, must not appear at all. Each release workflow
    must also set top-level `cache-mode: none`, and every `setup-bun` line must
    be the pinned oven-sh/setup-bun uses: line with `with:`, a pinned semver
    `bun-version`, and `no-cache: true` indented under `with:`. It looks for an
    accidental cache, not for one written to hide."""
    found = []
    for name, text in files.items():
        if name in RELEASE_WORKFLOWS and key_value(text, "", "cache-mode") != "none":
            found.append(f"{name}:1 does not set top-level {NO_WORKFLOW_CACHE}")
        raw_lines = [(number, raw, raw.strip()) for number, raw in enumerate(text.splitlines(), 1)]
        code = [(number, raw, line) for number, raw, line in raw_lines if line and not line.startswith("#")]
        bun_no_cache: set[int] = set()
        for number, _, line in raw_lines:
            if ".github/actions/setup-zig" in line.lower():
                found.append(f"{name}:{number} names .github/actions/setup-zig, which restores a Zig cache")
        for at, (number, raw, line) in enumerate(code):
            allowed = line == NO_CACHE or line in ALLOWED_CACHE_LINES or number in bun_no_cache or (raw == NO_WORKFLOW_CACHE and name in RELEASE_WORKFLOWS)
            if "cache" in line.lower() and not allowed:
                found.append(f"{name}:{number} names a cache: {line}")
            if "setup-zig" in line.lower() and ".github/actions/setup-zig" not in line.lower() and line != ZIG_USES:
                found.append(f"{name}:{number} uses a setup-zig action other than the pinned mlugg/setup-zig: {line}")
            if "setup-bun" in line.lower():
                pad, tail = " " * (len(raw) - len(raw.lstrip(" "))), code[at + 1 : at + 4]
                if line != BUN_USES:
                    found.append(f"{name}:{number} uses a setup-bun action other than the pinned oven-sh/setup-bun: {line}")
                elif raw == f"{pad}{BUN_USES}" and len(tail) == 3 and tail[0][1] == f"{pad}with:" and tail[1][1].startswith(f"{pad}  ") and BUN_VERSION_LINE.fullmatch(tail[1][1][len(pad) + 2 :]) and tail[2][1] == f"{pad}  {BUN_NO_CACHE}":
                    bun_no_cache.add(tail[2][0])
                else:
                    found.append(f"{name}:{number} installs Bun without with:, bun-version, and {BUN_NO_CACHE} on the next lines")
            if ".github/workflows/" in line.lower() and line not in RELEASE_CALLS:
                found.append(f"{name}:{number} calls a workflow other than the allowed release workflows: {line}")
            lowered = line.lower()
            if ".github/actions/" in lowered and ".github/actions/setup-zig" not in lowered and line not in RELEASE_ACTIONS:
                found.append(f"{name}:{number} uses a local action other than setup-pgso and setup-llvm: {line}")
            if "mlugg/setup-zig" in line.lower():
                tail = tuple(following for _, _, following in code[at + 1 : at + 1 + len(ZIG_INSTALL_TAIL)])
                if tail != ZIG_INSTALL_TAIL:
                    found.append(f"{name}:{number} installs Zig without with:, its version, and use-cache: false on the next lines")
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


def before_first(text: str, step: str) -> str:
    """`text` with `step`, written with its `- ` at no indent, put in as a
    new step right before the file's first step."""
    found = re.search(r"(?m)^([ ]*)- (?:name|uses):", text)
    if found is None:
        raise AssertionError("the file has no step")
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
        self.assertIn("pr.yml", workflows)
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
        for key in ("ci-tla-mcp-call", "ci-tla-mcp-host-${{ matrix.part }}", "ci-unit"):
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

    def test_a_call_with_a_glued_hash_names_another_file(self) -> None:
        # A `#` glued to the path is part of it, as YAML reads it, so the
        # call names no workflow here; a comment after whitespace does not.
        build = "on:\n  workflow_call:\njobs:\n" + job(SETUP.format(key="ci-build") + SAVE, "build")
        caller = "on:\n  push:\njobs:\n  build:\n    uses: ./.github/workflows/dev-build.yml{}\n"
        workflows = {"dev-build.yml": build}
        self.assertEqual({"dev-release.yml"}, workflows_main_runs({**workflows, "dev-release.yml": caller.format("#x")}))
        self.assertEqual(
            {"dev-release.yml", "dev-build.yml"}, workflows_main_runs({**workflows, "dev-release.yml": caller.format(" # x")})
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

    def test_the_macos_cache_jobs_build_what_macos_yml_builds(self) -> None:
        workflows = {path.name: path.read_text(encoding="utf-8") for path in workflow_files()}
        self.assertEqual([], macos_cache_problems(workflows))
        # The check reads macos-build's cache so it cannot pass on none.
        self.assertIn("cache-key: macos-build-ReleaseSafe-baseline\n", workflows[MACOS])
        self.assertNotIn("cache-key: macos-unit-ReleaseSafe-", workflows[MACOS])

    def test_a_macos_cache_job_that_builds_something_else_fails(self) -> None:
        workflows = {path.name: path.read_text(encoding="utf-8") for path in workflow_files()}
        for old, new, key, job_name in (
            ("zig build -Doptimize=ReleaseSafe -Dcpu=baseline", "zig build -Doptimize=ReleaseSafe", "macos-build-ReleaseSafe-baseline", "macos-build"),
        ):
            with self.subTest(new=new or f"no {old.strip()}"):
                self.assertIn(old, workflows[MACOS_FILL])
                changed = {**workflows, MACOS_FILL: workflows[MACOS_FILL].replace(old, new, 1)}
                self.assertEqual(
                    [f"{MACOS_FILL} builds something other than {MACOS} for Zig cache {key}"], macos_cache_problems(changed)
                )
                # The same change in pr.yml's macOS job alone fails too.
                pr_job = workflow_jobs(workflows[MACOS])[job_name]
                changed = {**workflows, MACOS: workflows[MACOS].replace(pr_job, pr_job.replace(old, new, 1), 1)}
                self.assertEqual(1, len(macos_cache_problems(changed)))

    def test_macos_cache_test_pubkey_exception_stays_narrow(self) -> None:
        workflows = {path.name: path.read_text(encoding="utf-8") for path in workflow_files()}
        key_hex = "a" * 64
        base_cmd = "zig build -Doptimize=ReleaseSafe -Dcpu=baseline -Dupdate-channel=dev"
        expected = [f"{MACOS_FILL} builds something other than {MACOS} for Zig cache macos-build-ReleaseSafe-baseline"]
        # maintenance.yml must not carry -Dupgrade-test-pubkey (also guarded by test_release_guard.py).
        fill_with_key = {**workflows, MACOS_FILL: workflows[MACOS_FILL].replace(base_cmd, f"{base_cmd} -Dupgrade-test-pubkey={key_hex}", 1)}
        self.assertEqual(expected, macos_cache_problems(fill_with_key))
        # Malformed, duplicated, or extra flags alongside -Dupgrade-test-pubkey in pr.yml still fail.
        pr_job = workflow_jobs(workflows[MACOS])["macos-build"]
        match = UPGRADE_TEST_PUBKEY_FLAG.search(pr_job)
        self.assertIsNotNone(match)
        flag = match.group(0)
        for bad in (
            " -Dupgrade-test-pubkey=deadbeef",
            f" -Dupgrade-test-pubkey={key_hex},{key_hex},{key_hex}",
            f"{flag}{flag}",
            f"{flag} -Dstrip=false",
        ):
            with self.subTest(bad=bad):
                changed = {**workflows, MACOS: workflows[MACOS].replace(pr_job, pr_job.replace(flag, bad, 1), 1)}
                self.assertEqual(expected, macos_cache_problems(changed))

    def test_the_macos_cache_workflow_runs_only_on_main(self) -> None:
        workflow = {path.name: path.read_text(encoding="utf-8") for path in workflow_files()}[MACOS_FILL]
        self.assertEqual([], macos_fill_problems(workflow))
        self.assertEqual(2, workflow.count(MAIN_REF))
        for trigger in ("  push:\n    branches: [main]\n", "  pull_request:\n", "  merge_group:\n"):
            with self.subTest(trigger=trigger):
                changed = workflow.replace("  workflow_dispatch:\n", "  workflow_dispatch:\n" + trigger, 1)
                self.assertEqual(1, len(macos_fill_problems(changed)), macos_fill_problems(changed))
        for guard in ("true", "github.ref != 'refs/heads/main'"):
            with self.subTest(guard=guard):
                changed = workflow.replace(MAIN_REF, guard, 1)
                self.assertEqual(
                    [f"{MACOS_FILL}: prune runs without the refs/heads/main guard"], macos_fill_problems(changed)
                )

    def test_the_trigger_readers_read_only_whole_header_lines(self) -> None:
        # A `#` glued to `push:` is no push, as YAML reads it, so a save there
        # does not count as main's, and a quoted trigger stays in the macOS
        # cache workflow's trigger list.
        saver = "jobs:\n" + job(SETUP.format(key="ci-build") + SAVE, "build")
        self.assertTrue(runs_on_main(f"on: # main\n  push: # every push\n    branches: [main]\n{saver}"))
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            runs_on_main(f"on:\n  pull_request:\n  push:#main\n{saver}")
        on = "on:\n  schedule:\n    - cron: '0 3 * * *'\n  workflow_dispatch:\n"
        job_text = f"{MAIN_GUARD}    runs-on: macos-15\n    steps:\n      - run: real\n"
        self.assertEqual([], macos_fill_problems(f"{on.replace('on:', 'on: # c', 1)}jobs:\n  unit:\n{job_text}"))
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            macos_fill_problems(f"{on}  'pull_request':\njobs:\n  unit:\n{job_text}")

    def test_a_one_line_on_value_raises_instead_of_not_running_on_main(self) -> None:
        # header_line refuses a one-line value, so `on: push` raises instead
        # of reading as no on: line, which would drop its workflow out of the
        # workflows main runs.
        saver = "jobs:\n" + job(SETUP.format(key="ci-build") + SAVE, "build")
        for on in ("on: push", "on: [push, pull_request]", "on: push # main"):
            with self.subTest(on=on), self.assertRaisesRegex(AssertionError, "on: must be a block mapping"):
                runs_on_main(f"{on}\n{saver}")
        self.assertFalse(runs_on_main(saver))

    def test_a_deeper_steps_line_does_not_hide_the_main_guard(self) -> None:
        # A `steps:` line in an env block scalar does not cut the job before
        # its guard.
        on = "on:\n  schedule:\n    - cron: '0 3 * * *'\n  workflow_dispatch:\n"
        job = f"    runs-on: macos-15\n    env:\n      DOC: |\n        steps:\n{MAIN_GUARD}    steps:\n      - run: real\n"
        self.assertEqual([], macos_fill_problems(f"{on}jobs:\n  unit:\n{job}"))
        # A guard after the job's own steps: line is not the job's guard.
        late = job.replace(MAIN_GUARD, "") + MAIN_GUARD
        self.assertEqual(
            [f"{MACOS_FILL}: unit runs without the refs/heads/main guard"], macos_fill_problems(f"{on}jobs:\n  unit:\n{late}")
        )

    def test_a_macos_cache_no_job_saves_fails(self) -> None:
        workflows = {path.name: path.read_text(encoding="utf-8") for path in workflow_files()}
        changed = {**workflows, MACOS: workflows[MACOS].replace("cache-key: macos-build-ReleaseSafe-baseline\n", "cache-key: macos-build-Debug-baseline\n")}
        self.assertEqual([f"{MACOS_FILL} saves no Zig cache macos-build-Debug-baseline"], macos_cache_problems(changed))

    def test_no_zig_cache_reaches_a_release_binary(self) -> None:
        files = release_files()
        self.assertEqual([], release_cache_problems(files))
        # The rule reads every release workflow and tool install, so it cannot pass on none.
        self.assertEqual(6, len(RELEASE_WORKFLOWS))
        self.assertEqual(6, sum(name in RELEASE_WORKFLOWS for name in files))
        self.assertEqual(4, sum(text.lower().count("mlugg/setup-zig@") for text in files.values()))
        self.assertEqual(1, sum(text.lower().count("oven-sh/setup-bun@") for text in files.values()))
        self.assertEqual(1, sum(text.count(f"{BUN_NO_CACHE}\n") for text in files.values()))

    def test_a_cache_key_back_in_setup_pgso_fails(self) -> None:
        files = release_files()
        name = ".github/actions/setup-pgso/action.yml"
        self.assertEqual(2, files[name].count(f"        {NO_CACHE}\n"))
        files[name] = files[name].replace(f"        {NO_CACHE}\n", "        cache-key: pgso-macos-arm64\n", 1)
        problems = release_cache_problems(files)
        self.assertEqual(
            [
                f"{name}:44 installs Zig without with:, its version, and use-cache: false on the next lines",
                f"{name}:47 names a cache: cache-key: pgso-macos-arm64",
            ],
            problems,
        )

    def test_a_cache_in_either_intel_build_fails(self) -> None:
        needle = f"          {NO_CACHE}\n"
        for name, expected_count in (
            (".github/workflows/_release-build.yml", 2),
        ):
            for mutation in ("          use-cache: true\n", ""):
                for index in range(expected_count):
                    with self.subTest(file=name, mutation=mutation or "line removed", index=index):
                        files = release_files()
                        parts = files[name].split(needle)
                        self.assertEqual(expected_count + 1, len(parts))
                        files[name] = needle.join(parts[: index + 1]) + mutation + needle.join(parts[index + 1 :])
                        problems = release_cache_problems(files)
                        self.assertTrue(problems and all(found.startswith(f"{name}:") for found in problems), problems)
                        self.assertTrue(any("installs Zig without" in found for found in problems), problems)

    def test_each_way_to_write_a_cached_zig_install_fails(self) -> None:
        tail = '  with:\n    version: "0.17.1"\n'
        cases = {
            "a quoted uses value": f'- name: Zig\n  uses: "mlugg/setup-zig@{ZIG_PIN}"\n{tail}    use-cache: true\n',
            "an upper-case owner": f"- name: Zig\n  uses: MLUGG/Setup-Zig@{ZIG_PIN}\n{tail}    use-cache: true\n",
            "an upper-case input beside use-cache: false": f"- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n{tail}    use-cache: false\n    USE-CACHE: true\n",
            "a flow-style mlugg step": f'- {{name: Zig, uses: mlugg/setup-zig@{ZIG_PIN}, with: {{version: "0.17.1", use-cache: true}}}}\n',
            "a flow-style shared setup-zig step": '- {name: Zig, uses: ./.github/actions/setup-zig, with: {version: "0.17.1"}}\n',
            "a YAML anchor": f"- name: Zig\n  uses: &zig mlugg/setup-zig@{ZIG_PIN}\n{tail}    use-cache: true\n",
            "a YAML alias with an anchored with": "- name: Zig\n  uses: *zig\n  with: &w {use-cache: true}\n",
            "use-cache under env, not with": f"- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n  env:\n    use-cache: false\n{tail}",
            "a quoted cache-key": f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n{tail}    use-cache: false\n    "cache-key": release\n',
            "a quoted use-cache set to true": f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n{tail}    "use-cache": true\n',
            "use-cache given twice": f"- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n{tail}    use-cache: false\n    use-cache: true\n",
            "use-cache false with a comment": f"- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n{tail}    use-cache: false # on\n",
            "an actions/cache step": "- name: Restore Zig\n  uses: actions/cache/restore@v4\n  with:\n    path: .zig-cache\n    key: zig\n",
            "a Zig cache folder in a run script": "- name: Seed\n  run: cp -R \"$HOME/.cache/zig\" .zig-cache\n",
        }
        names = (".github/actions/setup-pgso/action.yml", ".github/workflows/release.yml", ".github/workflows/_release-build.yml")
        for name in names:
            for case, step in cases.items():
                with self.subTest(file=name, case=case):
                    files = release_files()
                    inject = before_first if name == ".github/workflows/release.yml" else with_step_before_zig
                    files[name] = inject(files[name], step)
                    problems = release_cache_problems(files)
                    self.assertTrue(problems and all(found.startswith(f"{name}:") for found in problems), problems)

    def test_another_setup_zig_action_fails(self) -> None:
        files = release_files()
        # Every Zig install there today is the pinned line.
        self.assertEqual(4, sum(text.count(f"{ZIG_USES}\n") for text in files.values()))
        tail = '  with:\n    version: "0.17.1"\n'
        cases = {
            "goto-bus-stop/setup-zig, which caches by default": "- name: Zig\n  uses: goto-bus-stop/setup-zig@v2\n  with:\n    version: 0.17.1\n",
            "another fork": f"- name: Zig\n  uses: korandoru/setup-zig@v1\n{tail}",
            "mlugg/setup-zig by its moving tag": f"- name: Zig\n  uses: mlugg/setup-zig@v2\n{tail}    use-cache: false\n",
            "mlugg/setup-zig at another commit": f"- name: Zig\n  uses: mlugg/setup-zig@{'0' * 40} # v2\n{tail}    use-cache: false\n",
            "a flow-style step": "- {name: Zig, uses: goto-bus-stop/setup-zig@v2}\n",
            "the step on the dash line": "- uses: goto-bus-stop/setup-zig@v2\n",
        }
        for name in (".github/actions/setup-pgso/action.yml", ".github/workflows/release.yml", ".github/workflows/_release-build.yml"):
            for case, step in cases.items():
                with self.subTest(file=name, case=case):
                    inject = before_first if name == ".github/workflows/release.yml" else with_step_before_zig
                    changed = {**files, name: inject(files[name], step)}
                    problems = release_cache_problems(changed)
                    self.assertTrue(
                        any(found.startswith(f"{name}:") and "uses a setup-zig action other than the pinned mlugg/setup-zig" in found for found in problems),
                        problems,
                    )
        # A comment that names one is not a step.
        name = ".github/workflows/release.yml"
        changed = {**files, name: before_first(files[name], "# Not goto-bus-stop/setup-zig, which caches by default.\n")}
        self.assertEqual([], release_cache_problems(changed))

    def test_a_call_of_another_workflow_fails(self) -> None:
        files = release_files()
        # Both Release and the dry run call _release-build.yml today.
        self.assertEqual(2, sum(text.count(f"    {call}\n") for text in files.values() for call in RELEASE_CALLS))
        job = "  dev-build:\n    uses: {target}\n    with:\n      ref: ${{{{ github.sha }}}}\n      artifact-prefix: release\n\n"
        cases = {
            "dev-build.yml, which restores main's Zig cache": "./.github/workflows/dev-build.yml",
            "ci.yml": "./.github/workflows/ci.yml",
            "a PGSO workflow by another path": "./.github/workflows/../workflows/pgso-linux-arm64.yml",
            "this repository's workflow by its full name": "vercel-labs/fx/.github/workflows/dev-build.yml@main",
            "an upper-case path": "./.GITHUB/WORKFLOWS/dev-build.yml",
        }
        for name in (".github/workflows/release.yml", ".github/workflows/release-dry-run.yml", ".github/workflows/_release-build.yml"):
            for case, target in cases.items():
                with self.subTest(file=name, case=case):
                    text = files[name]
                    self.assertIn("\njobs:\n", text)
                    changed = {**files, name: text.replace("\njobs:\n", "\njobs:\n" + job.format(target=target), 1)}
                    problems = release_cache_problems(changed)
                    self.assertEqual(1, len(problems), problems)
                    self.assertTrue(problems[0].startswith(f"{name}:"), problems)
                    self.assertTrue(problems[0].endswith(f"calls a workflow other than the allowed release workflows: uses: {target}"), problems)
        # A comment that names one is not a call.
        name = ".github/workflows/release.yml"
        changed = {**files, name: files[name].replace("\njobs:\n", "\njobs:\n  # Never call ./.github/workflows/dev-build.yml here.\n", 1)}
        self.assertEqual([], release_cache_problems(changed))

    def test_another_local_action_fails(self) -> None:
        files = release_files()
        # The PGSO workflows use setup-pgso, and setup-pgso uses setup-llvm, today.
        uses = sum(text.count(f"{action}\n") for text in files.values() for action in RELEASE_ACTIONS)
        self.assertGreater(uses, 0)
        cases = {
            "a composite that wraps the shared setup-zig": "./.github/actions/release-zig",
            "a composite that wraps actions/cache/restore": "./.github/actions/restore-zig",
            "setup-pgso by another path": "./.github/actions/setup-pgso/../restore-zig",
            "an upper-case path": "./.GITHUB/ACTIONS/release-zig",
            "an action of this repository by its full name": "vercel-labs/fx/.github/actions/release-zig@main",
        }
        for name in (".github/workflows/release.yml", ".github/workflows/pgso-linux-arm64.yml", ".github/actions/setup-pgso/action.yml"):
            for case, target in cases.items():
                with self.subTest(file=name, case=case):
                    step = f"- name: Zig\n  uses: {target}\n"
                    changed = {**files, name: before_first(files[name], step)}
                    problems = release_cache_problems(changed)
                    self.assertEqual(
                        [f"uses a local action other than setup-pgso and setup-llvm: uses: {target}"],
                        [found.split(" ", 1)[1] for found in problems],
                    )
                    self.assertTrue(problems[0].startswith(f"{name}:"), problems)

    def test_a_cache_in_setup_llvm_fails(self) -> None:
        files = release_files()
        name = ".github/actions/setup-llvm/action.yml"
        cases = {
            "an actions/cache step": "- name: Restore LLVM\n  uses: actions/cache/restore@v4\n  with:\n    path: ${{ runner.temp }}/llvm\n    key: llvm\n",
            "the shared setup-zig action": '- name: Zig\n  uses: ./.github/actions/setup-zig\n  with:\n    version: "0.17.1"\n    cache-key: llvm\n',
            "a cached Zig install": f'- name: Zig\n  uses: mlugg/setup-zig@{ZIG_PIN}\n  with:\n    version: "0.17.1"\n',
            "another local action": "- name: Zig\n  uses: ./.github/actions/release-zig\n",
        }
        for case, step in cases.items():
            with self.subTest(case=case):
                changed = {**files, name: before_first(files[name], step)}
                problems = release_cache_problems(changed)
                self.assertTrue(problems and all(found.startswith(f"{name}:") for found in problems), problems)

    def test_a_cache_in_a_pgso_workflow_fails(self) -> None:
        for name in (".github/workflows/pgso-linux-arm64.yml", ".github/workflows/pgso-linux-x86_64.yml", ".github/workflows/pgso-macos-arm64.yml"):
            with self.subTest(file=name):
                files = release_files()
                self.assertIn("      - uses: actions/checkout@", files[name])
                files[name] = files[name].replace(
                    "      - uses: actions/checkout@",
                    "      - uses: actions/cache/restore@v4\n        with:\n          path: .zig-cache\n          key: pgso\n      - uses: actions/checkout@",
                    1,
                )
                problems = release_cache_problems(files)
                self.assertTrue(problems and all(found.startswith(f"{name}:") for found in problems), problems)

    def test_a_comment_that_names_a_cache_is_not_a_step(self) -> None:
        files = release_files()
        name = ".github/workflows/release.yml"
        files[name] = before_first(files[name], "# This step must never restore a cache.\n")
        self.assertEqual([], release_cache_problems(files))

    def test_release_workflows_require_top_level_cache_mode_none(self) -> None:
        files = release_files()
        for name in RELEASE_WORKFLOWS:
            lines = files[name].splitlines()
            self.assertEqual(1, lines.count(NO_WORKFLOW_CACHE), name)
            ln = lines.index(NO_WORKFLOW_CACHE) + 1
            missing = f"{name}:1 does not set top-level {NO_WORKFLOW_CACHE}"
            cases = {
                "missing": (None, [missing]),
                "commented": (f"# {NO_WORKFLOW_CACHE}", [missing]),
                "indented": (f"    {NO_WORKFLOW_CACHE}", [missing, f"{name}:{ln} names a cache: {NO_WORKFLOW_CACHE}"]),
                "trailing space": (f"{NO_WORKFLOW_CACHE} ", [f"{name}:{ln} names a cache: {NO_WORKFLOW_CACHE}"]),
                "trailing comment": (f"{NO_WORKFLOW_CACHE} # off", [f"{name}:{ln} names a cache: {NO_WORKFLOW_CACHE} # off"]),
                **{m: (f"cache-mode: {m}", [missing, f"{name}:{ln} names a cache: cache-mode: {m}"]) for m in ("read", "write", "write-only")},
            }
            for case, (repl, expected) in cases.items():
                with self.subTest(file=name, case=case):
                    updated = lines[: ln - 1] + ([] if repl is None else [repl]) + lines[ln:]
                    self.assertEqual(expected, release_cache_problems({**files, name: "\n".join(updated) + "\n"}))
            for prefix, pattern in ((NO_WORKFLOW_CACHE, "a second cache-mode: key"), ("cache-mode:#note", "not a whole cache-mode: line")):
                with self.subTest(file=name, bad=prefix), self.assertRaisesRegex(AssertionError, pattern):
                    release_cache_problems({**files, name: f"{prefix}\n{files[name]}"})
            at = next(i for i in range(lines.index("jobs:") + 1, len(lines)) if re.fullmatch(r"  [A-Za-z0-9_-]+:", lines[i])) + 1
            with self.subTest(file=name, case="job override"):
                updated = lines[:at] + ["    cache-mode: write"] + lines[at:]
                self.assertEqual([f"{name}:{at + 1} names a cache: cache-mode: write"], release_cache_problems({**files, name: "\n".join(updated) + "\n"}))
        for name in (".github/actions/setup-pgso/action.yml", ".github/actions/setup-llvm/action.yml"):
            with self.subTest(file=name, case="action cache-mode"):
                self.assertEqual([f"{name}:1 names a cache: {NO_WORKFLOW_CACHE}"], release_cache_problems({**files, name: f"{NO_WORKFLOW_CACHE}\n{files[name]}"}))

    def test_release_bun_setup_disables_cache(self) -> None:
        files = release_files()
        name = ".github/actions/setup-pgso/action.yml"
        lines = files[name].splitlines()
        self.assertEqual(1, lines.count(f"      {BUN_USES}"))
        self.assertEqual(1, lines.count(f"        {BUN_NO_CACHE}"))
        uses_no, nc_no = lines.index(f"      {BUN_USES}") + 1, lines.index(f"        {BUN_NO_CACHE}") + 1
        tail_msg = f"{name}:{uses_no} installs Bun without with:, bun-version, and {BUN_NO_CACHE} on the next lines"
        cases = {
            "missing": (None, [tail_msg]),
            "false": ("        no-cache: false", [tail_msg, f"{name}:{nc_no} names a cache: no-cache: false"]),
            "comment": (f"        {BUN_NO_CACHE} # on", [tail_msg, f"{name}:{nc_no} names a cache: {BUN_NO_CACHE} # on"]),
            "wrong indent": (f"      {BUN_NO_CACHE}", [tail_msg, f"{name}:{nc_no} names a cache: {BUN_NO_CACHE}"]),
        }
        for case, (repl, expected) in cases.items():
            with self.subTest(case=case):
                updated = lines[: nc_no - 1] + ([] if repl is None else [repl]) + lines[nc_no:]
                self.assertEqual(expected, release_cache_problems({**files, name: "\n".join(updated) + "\n"}))
        with self.subTest(case="under env"):
            env_step = f"- name: Env\n  env:\n    {BUN_NO_CACHE}\n  run: true\n"
            self.assertEqual([f"{name}:{lines.index('    - name: Setup Zig') + 3} names a cache: {BUN_NO_CACHE}"], release_cache_problems({**files, name: with_step_before_zig(files[name], env_step)}))
        for bad_uses in ("uses: oven-sh/setup-bun@v2", "uses: other/setup-bun@v2"):
            with self.subTest(uses=bad_uses):
                updated = lines[: uses_no - 1] + [f"      {bad_uses}"] + lines[uses_no:]
                expected = [f"{name}:{uses_no} uses a setup-bun action other than the pinned oven-sh/setup-bun: {bad_uses}", f"{name}:{nc_no} names a cache: {BUN_NO_CACHE}"]
                self.assertEqual(expected, release_cache_problems({**files, name: "\n".join(updated) + "\n"}))
        ver_no = uses_no + 2
        self.assertEqual("      with:", lines[uses_no])
        for case, target, repl in (("unpinned bun-version", ver_no, '        bun-version: "latest"'), ("bun with as env", uses_no + 1, "      env:")):
            with self.subTest(case=case):
                updated = lines[: target - 1] + [repl] + lines[target:]
                self.assertEqual([tail_msg, f"{name}:{nc_no} names a cache: {BUN_NO_CACHE}"], release_cache_problems({**files, name: "\n".join(updated) + "\n"}))
        with self.subTest(case="bun version bump"):
            bumped = '        bun-version: "1.4.2"' if lines[ver_no - 1] != '        bun-version: "1.4.2"' else '        bun-version: "1.4.3"'
            updated = lines[: ver_no - 1] + [bumped] + lines[ver_no:]
            self.assertEqual([], release_cache_problems({**files, name: "\n".join(updated) + "\n"}))

    def test_release_cache_problems_fuzz(self) -> None:
        rng, cm, nc = random.Random(0x20261228), NO_WORKFLOW_CACHE, BUN_NO_CACHE
        toks = (cm, "cache-mode: write", "cache-mode:#x", "cache-mode: 'x", BUN_USES, "uses: oven-sh/setup-bun@v2", "with:", 'bun-version: "1.2.3"', nc, "no-cache: false", "cache", "# cache", "\t", "  ", " # c", "\n", "\r\n")
        adds = {"act-cm": (cm, "cache-mode: write", "cache-mode:#x"), "override": ("  cache-mode: write", "    cache-mode: write", f"\t{cm}"), "stray": ("cache-key: x", "  CACHE: 1", "uses: actions/cache@v4", f"  {nc}", "no-cache: false")}
        for trial in range(1000):
            name = rng.choice(RELEASE_BUILDS)
            wf = name in RELEASE_WORKFLOWS
            blob = "".join(rng.choice(toks) if rng.random() < 0.7 else chr(rng.randrange(256)) for _ in range(rng.randint(0, 60)))
            try:
                raw_res = release_cache_problems({name: blob})
            except AssertionError as exc:
                self.assertTrue(wf and "cache-mode:" in str(exc), (trial, name, blob, exc))
            else:
                self.assertTrue(isinstance(raw_res, list) and all(x.startswith(f"{name}:") for x in raw_res), raw_res)
            lines = [cm] * wf + [rng.choice(("name: x", "  run: ok", "", "  ", "  # cache-mode: write", "# setup-bun", "jobs:")) for _ in range(rng.randint(0, 4))]
            rng.shuffle(lines)
            p = " " * rng.randint(0, 12)
            b = [f"{p}{BUN_USES}", f"{p}with:", f'{p}  bun-version: "{rng.randint(0, 9)}.{rng.randint(0, 20)}.{rng.randint(0, 20)}"', f"{p}  {nc}"]
            lines += [*b[: (k := rng.randint(1, 3))], rng.choice(("", "  ", f"{p}# cache")), *b[k:]] if rng.random() < 0.5 else []
            fault = rng.choice(("ok", "ok", "bun", "stray") + (("bad-cm", "raise-cm", "override") if wf else ("act-cm",)))
            if fault == "raise-cm":
                lines.insert(rng.randint(0, len(lines)), rng.choice((cm, "cache-mode: write", "cache-mode:#x", "cache-mode:x", 'cache-mode: "none', 'cache-mode: "none" x', "cache-mode:\x00")))
                self.assertRaisesRegex(AssertionError, "cache-mode:", release_cache_problems, {name: "\n".join(lines)})
                continue
            if fault == "bad-cm":
                lines[lines.index(cm)] = rng.choice(("cache-mode: read", "cache-mode: write", "cache-mode: write-only", "cache-mode:", 'cache-mode: "none"', f"{cm} ", f"{cm}\t", f"{cm} # x", f"{cm}\x00", f"  {cm}", f"# {cm}", ""))
            elif fault == "bun":
                i = rng.randrange(4)
                pad_bad = f"\t{b[i]}" if i == 0 else (f" {b[i]}" if rng.random() < 0.5 or not p else b[i][1:])
                lines += rng.choice((b[:3] + ([f"{p}run: ok"] if i == 0 else []), [*b[:3], f"{p}  " + rng.choice(("no-cache: false", "no-cache: 'true'"))], [b[0], f"{p}env:", *b[2:]],
                    [p + rng.choice(("uses: oven-sh/setup-bun@v2", "uses: other/setup-bun@v2", f"- {BUN_USES}")), *b[1:]], [*b[:2], f"{p}  " + rng.choice(('bun-version: "latest"', "bun-version: 1.2.3")), b[3]],
                    [*b[:i], pad_bad, *b[i + 1 :]], [*b[:i], b[i] + rng.choice((" ", "\t", " # x")), *b[i + 1 :]]))
            elif fault != "ok":
                lines.insert(0 if fault == "act-cm" else len(lines), rng.choice(adds[fault]))
            res = release_cache_problems({name: rng.choice(("\n", "\r\n")).join(lines)})
            self.assertEqual(fault == "ok", not res, (trial, name, fault, res, lines))

    def test_zig_cache_save_and_prune_steps_run_only_on_success(self) -> None:
        wfs = {p.name: p.read_text(encoding="utf-8") for p in workflow_files()}
        self.assertEqual([], cache_save_condition_problems(wfs))
        steps = {step_key(s, "name"): s for s in job_steps(workflow_jobs(wfs[MACOS_FILL])["macos-build"])}
        self.assertEqual((SAVE_ZIG_CACHE, None), (step_key(steps["Save Zig cache"], "uses"), step_scalar(steps["Save Zig cache"], "if")))
        self.assertEqual("steps.zig.outputs.cache-hit != 'true'", step_scalar(steps["Delete older entries"], "if"))
        check = lambda body: cache_save_condition_problems({"ci.yml": ON_PUSH + job(body, "b")})
        save_if = lambda line: SAVE.replace("        uses:", f"{line}        uses:", 1)
        for c in ("${{ !cancelled() }}", "always()", "failure()", "ALWAYS()", "${{ !success() }}", "success()", '"a # b && always()"', ">-\n         !cancelled()", "vars.X == 'true' &&\n         !cancelled()"):
            self.assertEqual(2, len(check(save_if(f"        if: {c}\n") + f'      - if: {c}\n        run: |-\n         ./{DELETE_OLDER_CACHES} "$KEY"')), c)
        for cmd in (f"bash -e {DELETE_OLDER_CACHES} k", f'GH_TOKEN=x "{DELETE_OLDER_CACHES}" k', f"if true; then exec {DELETE_OLDER_CACHES} k; fi", f"({DELETE_OLDER_CACHES} k)"):
            self.assertEqual(1, len(check(f"      - if: always()\n        run: {cmd}")), cmd)
        for c in ("# always()", "# always()\n         vars.X == 'true'", "vars.X == 'true' # always()", "steps.zig.outputs.cache-hit != 'true'"):
            self.assertEqual([], check(save_if(f"        if: {c}\n")), c)
        for bad in ("        if:always()\n", "        if: vars.X == 'true'\n        if: !cancelled()\n"):
            self.assertRaises(AssertionError, check, save_if(bad))
        self.assertEqual([], check(f'      - if: always()\n        run: |\n          scripts=(\n            {DELETE_OLDER_CACHES}\n          )\n          # {DELETE_OLDER_CACHES} "$KEY"\n'))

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
