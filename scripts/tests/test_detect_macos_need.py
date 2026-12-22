from __future__ import annotations

import os
import pathlib
import re
import subprocess
import tempfile
import unittest

from scripts.tests import workflow_text
from scripts.tests.job_files import files_job_runs
from scripts.tests.test_pgso_concurrency import concurrency
from scripts.tests.workflow_text import TRIGGER_HEADER_LINE, space_indent, top_level_block, workflow_files, workflow_jobs


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "detect-macos-need.sh"
PLATFORM_LIST = "tests/e2e/macos-platform-tests.json"
MACOS_WORKFLOW = ".github/workflows/macos.yml"
DETECTOR_OUTPUT = re.compile(r"needs\.detect\.outputs\.(\w+) == 'true'")
# Every workflow that a pull request `labeled` event starts, with the label that
# starts its check. A new label-triggered workflow is added here on purpose.
LABEL_WORKFLOW_LABELS = {
    "arch-v2.yml": "architecture",
    "macos-label.yml": "ci:macos",
    "pr.yml": "macos",
    "tla-configured-provider.yml": "ci:tla-configured-provider",
    "tla-mcp-call.yml": "ci:tla-mcp-call",
}


def files_each_macos_job_runs(root: pathlib.Path = REPO_ROOT) -> dict[str, tuple[frozenset[str], set[str]]]:
    """Map each job of macos.yml to the detector outputs that start it and the
    files of the repository at `root` it runs (`job_files.files_job_runs`). A
    job that no output starts, the detector's own, counts as started by
    `needed`: the files it runs decide the macOS check, so a change to them
    is checked on macOS."""
    workflow = (root / MACOS_WORKFLOW).read_text(encoding="utf-8")
    runs: dict[str, tuple[frozenset[str], set[str]]] = {}
    for job, body in workflow_jobs(workflow).items():
        outputs = frozenset(DETECTOR_OUTPUT.findall(body)) or frozenset({"needed"})
        runs[job] = (outputs, files_job_runs(root, body))
    return runs


def _type_word(item: str) -> str:
    """One `types:` item, such as `labeled` or `'ready_for_review'`."""
    word = item.strip()
    if len(word) >= 2 and word[0] == word[-1] and word[0] in "'\"":
        word = word[1:-1]
    if not re.fullmatch(r"[a-z_]+", word):
        raise AssertionError(f"types item is not a plain word: {item.strip()!r}")
    return word


def _types_value(rest: str, following: list[str]) -> set[str]:
    """The types of a `types:` key at 4-space indent: a flow list on its line,
    or a block sequence below it. YAML lets the sequence's `-` sit at the key's
    own indent or deeper, and every item must share the first item's indent. A
    block sequence with no item raises, so a trigger cannot hide its types.
    Each type is a plain word, quoted or not; an anchor, alias, or tag raises."""
    rest = re.sub(r"\s+#.*$", "", rest).strip()
    if rest.startswith("["):
        if not rest.endswith("]"):
            raise AssertionError(f"types list is not closed: {rest!r}")
        return {_type_word(item) for item in rest[1:-1].split(",") if item.strip()}
    if rest:
        raise AssertionError(f"types must be a list, got {rest!r}")
    items: set[str] = set()
    item_indent: int | None = None
    for line in following:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        # A tab in the indent raises instead of ending the list early.
        space_indent(line)
        item = re.match(r"^( {4,})-(?:[ \t]+(.*))?$", line)
        if item is None:
            break
        if item_indent is None:
            item_indent = len(item.group(1))
        elif len(item.group(1)) != item_indent:
            raise AssertionError(f"types item is not at its list's indent: {line!r}")
        items.add(_type_word(re.sub(r"\s+#.*$", "", item.group(2) or "")))
    if not items:
        raise AssertionError("types: lists no types")
    return items


def _workflow_triggers(text: str) -> dict[str, set[str]]:
    """Map each trigger under `on:` to the types it lists, empty when it lists
    none. Only a block mapping is read, and each trigger holds a block or `{}`;
    any other shape raises, so a trigger cannot hide from the check."""
    if re.search(r"(?m)^on:[ \t]*[^ \t#\n]", text):
        raise AssertionError("on: must be a block mapping")
    lines = top_level_block(text, "on").splitlines()
    triggers: dict[str, set[str]] = {}
    current: str | None = None
    # The first line under a trigger header sets the indent of its settings,
    # and `types:` is read only at 4 spaces, so any other indent raises.
    first_setting = False
    holds_none = False
    for index, line in enumerate(lines):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 2:
            # A trigger header holds a block below it, or `{}` for none. An
            # inline value, such as `{ types: [labeled] }`, raises.
            trigger = TRIGGER_HEADER_LINE.fullmatch(line)
            if trigger is None:
                raise AssertionError(f"on: trigger must be a block or {{}}: {line!r}")
            current = trigger.group(1)
            triggers[current] = set()
            holds_none = trigger.group(2) is not None
            first_setting = True
            continue
        if current is None:
            raise AssertionError(f"on: triggers must sit at 2-space indent: {line!r}")
        if holds_none:
            # YAML refuses a block under a one-line value.
            raise AssertionError(f"on: has a setting under '{current}: {{}}': {line!r}")
        if indent < 4 or (first_setting and indent != 4):
            raise AssertionError(f"on: {current} settings must sit at 4-space indent: {line!r}")
        if indent == 4 and not re.match(r"    (?:[A-Za-z_][A-Za-z0-9_-]*:|-)(?:[ \t]|$)", line):
            # A quoted or spaced key, such as `"types":`, would hide its value.
            raise AssertionError(f"on: {current} setting must be a plain key or a list item: {line!r}")
        first_setting = False
        if line.startswith("    types:"):
            triggers[current] = _types_value(line[len("    types:") :], lines[index + 1 :])
    if not triggers:
        raise AssertionError("on: lists no triggers")
    return triggers


def _job_if(body: str, job: str) -> str | None:
    """The `if:` of one job body, which is the text after its header. Reads a
    plain, quoted, or folded or literal block value. A plain value goes on over
    the deeper lines below it, as in YAML; a comment line inside it, or a deeper
    line after a quoted value, raises."""
    lines = body.splitlines()
    found = [index for index, line in enumerate(lines) if re.match(r"    if:(?:[ \t]|$)", line)]
    if len(found) > 1:
        raise AssertionError(f"{job} has {len(found)} if: lines")
    if not found:
        return None
    index = found[0]
    value = lines[index][len("    if:") :].strip()
    if value[:1] in (">", "|"):
        # The block's lines sit deeper than the `if:` key. An indentation
        # indicator, such as `>1`, sets their indent; without one, the first
        # line sets it. A line between the key and that indent raises.
        header = re.sub(r"\s+#.*$", "", value)
        block = re.fullmatch(r"[>|](?:([1-9])[-+]?|[-+]([1-9])?)?", header)
        if block is None:
            raise AssertionError(f"{job} if: block header is not valid: {value!r}")
        indicator = block.group(1) or block.group(2)
        content_indent = 4 + int(indicator) if indicator else None
        parts: list[str] = []
        for line in lines[index + 1 :]:
            if not line.strip():
                continue
            indent = len(line) - len(line.lstrip(" "))
            if indent <= 4:
                # A tab in the indent raises instead of ending the block
                # early; a tab past the block's indent is part of its value.
                if not line.lstrip().startswith("#"):
                    space_indent(line)
                break
            if content_indent is None:
                content_indent = indent
            if indent < content_indent:
                raise AssertionError(f"{job} if: block line sits above its block's indent: {line!r}")
            parts.append(line.strip())
        return " ".join(parts)
    continued: list[str] = []
    for line in lines[index + 1 :]:
        if not line.strip():
            continue
        comment = line.lstrip().startswith("#")
        if not line.startswith("     "):
            if not comment:
                # A tab in the indent raises instead of ending the value early.
                space_indent(line)
            break
        if comment:
            raise AssertionError(f"{job} if: has a comment line inside its value: {line!r}")
        continued.append(re.sub(r"\s+#.*$", "", line).strip())
    if value[:1] in ("'", '"'):
        if len(value) < 2 or value[-1] != value[0]:
            raise AssertionError(f"{job} if: quote is not closed: {value!r}")
        if continued:
            raise AssertionError(f"{job} if: has lines after its quoted value: {continued!r}")
        return value[1:-1]
    return " ".join([part for part in [re.sub(r"\s+#.*$", "", value)] if part] + continued)


def _label_workflow_jobs(text: str, name: str) -> dict[str, str]:
    """`workflow_jobs`, which raises on a line left of the job keys that is
    not a plain `  id:` header (`JOB_HEADER_LINE`): an anchored, aliased,
    quoted, or flow-mapping job would join the job above it or drop out.
    Every 4-space key in a job is a plain word too, so a quoted or spaced
    `needs` or `if` cannot hide from the check."""
    try:
        jobs = workflow_jobs(text)
    except AssertionError as error:
        raise AssertionError(f"{name}: {error}") from error
    for job_id, body in jobs.items():
        for line in body.splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            indent = len(line) - len(line.lstrip(" "))
            if indent == 4 and not re.match(r"    [A-Za-z_][A-Za-z0-9_-]*:(?:[ \t]|$)", line):
                raise AssertionError(f"{name} {job_id}: job key is not a plain word: {line!r}")
    return jobs


def _label_event_cases(label: str) -> dict[str, dict[str, object]]:
    """The events a label-triggered workflow sees. A push or a manual dispatch
    carries no pull request, so its state, number, and head repository are
    null, as in GitHub Actions."""
    repo = "vercel-labs/fx"
    labeled = {
        "event_name": "pull_request",
        "action": "labeled",
        "label": label,
        "pr_number": "42",
        "ref": "refs/pull/42/merge",
        "run_id": "9100",
        "head_repo": repo,
        "repository": repo,
        "labels": [label],
    }
    return {
        "labeled on an open PR": {**labeled, "state": "open"},
        "labeled on a closed PR": {**labeled, "state": "closed"},
        "push": {
            "event_name": "push",
            "action": None,
            "label": None,
            "pr_number": None,
            "ref": "refs/heads/main",
            "run_id": "9101",
            "head_repo": None,
            "repository": repo,
            "labels": [],
            "state": None,
        },
        "workflow_dispatch": {
            "event_name": "workflow_dispatch",
            "action": None,
            "label": None,
            "pr_number": None,
            "ref": "refs/heads/fazxes/example",
            "run_id": "9102",
            "head_repo": None,
            "repository": repo,
            "labels": [],
            "state": None,
        },
    }


class DetectMacosNeedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": self.temp.name,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        self.git("init", "-q")
        self.write(PLATFORM_LIST, '["listed.test.ts"]\n')
        self.write("src/plain.zig", "pub fn plain() void {}\n")
        self.write("src/mac.zig", "if (builtin.os.tag == .macos) {}\n")
        self.write("README.md", "fx\n")
        self.base = self.commit("base")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def git(self, *args: str) -> str:
        result = subprocess.run(
            ["git", *args], cwd=self.root, env=self.env, check=True,
            capture_output=True, text=True,
        )
        return result.stdout.strip()

    def write(self, path: str, content: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def detect(
        self, base: str | None = None, head: str = "HEAD", **env: str,
    ) -> tuple[int, dict[str, str], str]:
        output_path = self.root.parent / f"{self.root.name}-output"
        output_path.write_text("", encoding="utf-8")
        result = subprocess.run(
            ["bash", str(SCRIPT_PATH), base or self.base, head],
            cwd=self.root,
            env={**self.env, "GITHUB_OUTPUT": str(output_path), **env},
            capture_output=True,
            text=True,
        )
        outputs = dict(
            line.split("=", 1)
            for line in output_path.read_text(encoding="utf-8").splitlines()
        )
        output_path.unlink()
        return result.returncode, outputs, result.stdout + result.stderr

    def assert_needed(self, *, sdk_native: bool = False, **env: str) -> str:
        code, outputs, text = self.detect(**env)
        self.assertEqual(0, code, text)
        self.assertEqual("true", outputs.get("needed"), text)
        self.assertEqual("true" if sdk_native else "false", outputs.get("sdk_native"), text)
        return text

    def assert_not_needed(self) -> None:
        code, outputs, text = self.detect()
        self.assertEqual(0, code, text)
        self.assertEqual({"needed": "false", "sdk_native": "false"}, outputs, text)

    def test_change_without_platform_behavior_skips_macos(self) -> None:
        self.write("README.md", "fx docs\n")
        self.write("src/plain.zig", "pub fn plain() u8 { return 1; }\n")
        self.write("src/windows.zig", "if (builtin.os.tag == .windows) {} else {}\n")
        self.write("src/linux_target.zig", "const name = .linux_x64;\n")
        self.write("tests/e2e/unlisted.test.ts", "test\n")
        self.commit("head")

        self.assert_not_needed()

    def test_zig_file_with_macos_code_needs_macos(self) -> None:
        self.write("src/mac.zig", "if (builtin.os.tag == .macos) { run(); }\n")
        self.commit("head")

        self.assertIn("src/mac.zig", self.assert_needed())

    def test_linux_branch_needs_macos_because_macos_takes_the_else_path(self) -> None:
        self.write("src/self_exe.zig", "if (comptime builtin.os.tag == .linux) {} else {}\n")
        self.commit("head")

        self.assertIn("src/self_exe.zig", self.assert_needed())

    def test_linux_namespace_and_bsd_checks_need_macos(self) -> None:
        self.write("src/syscall.zig", "const pid = std.os.linux.getpid();\n")
        self.write("src/bsd.zig", "if (builtin.os.tag.isBSD()) {}\n")
        self.commit("head")

        text = self.assert_needed()
        self.assertIn("src/syscall.zig", text)
        self.assertIn("src/bsd.zig", text)

    def test_removing_macos_code_needs_macos(self) -> None:
        self.write("src/mac.zig", "pub fn now_plain() void {}\n")
        self.commit("head")

        self.assertIn("src/mac.zig", self.assert_needed())

    def test_deleted_and_renamed_macos_files_need_macos(self) -> None:
        self.git("mv", "src/mac.zig", "src/renamed.zig")
        self.commit("head")

        text = self.assert_needed()
        self.assertIn("src/mac.zig", text)
        self.assertIn("src/renamed.zig", text)

    def test_build_and_signing_changes_need_macos(self) -> None:
        for path in ("build.zig", "build.zig.zon", "scripts/sign-and-notarize-macos.sh"):
            with self.subTest(path=path):
                self.write(path, f"{path}\n")
                self.commit(path)
                self.assertIn(path, self.assert_needed())
                self.base = self.git("rev-parse", "HEAD")

    def test_native_sdk_changes_also_check_the_addon(self) -> None:
        for path in ("src/napi_core_main.zig", "sdk/node.js", "sdk/tests/test-node-napi.mjs"):
            with self.subTest(path=path):
                self.write(path, f"// {path}\n")
                self.commit(path)
                self.assertIn(path, self.assert_needed(sdk_native=True))
                self.base = self.git("rev-parse", "HEAD")

    def test_macos_check_inputs_need_macos(self) -> None:
        self.write(".github/workflows/macos.yml", "name: macOS\n")
        self.commit("workflow")
        self.assert_needed(sdk_native=True)
        self.base = self.git("rev-parse", "HEAD")

        for path in (
            "scripts/detect-macos-need.sh",
            "scripts/zig_platform_code.py",
            "scripts/child_process.py",
            "scripts/clean_git.py",
            "scripts/clean-git.sh",
            "scripts/zig_facts.py",
            "scripts/zig_facts.zig",
            "scripts/__init__.py",
            "scripts/ci-diff-base.sh",
            "scripts/smoke-binary.sh",
            "scripts/unit_test_shards.py",
            "scripts/unit_test_weights.json",
            "scripts/zig_imports.py",
            "scripts/zig_text.py",
            "scripts/download-tla2tools.sh",
            "scripts/download-verified.sh",
            ".github/actions/setup-zig/action.yml",
            "tests/e2e/ci-run-files.sh",
            "tests/e2e/ci-retry-filter.ts",
            "tests/e2e/ci-shards.ts",
            "tests/e2e/e2e-part.ts",
            "tests/e2e/macos-shard-weights.json",
        ):
            with self.subTest(path=path):
                self.write(path, f"# {path}\n")
                self.commit(path)
                self.assertIn(path, self.assert_needed())
                self.base = self.git("rev-parse", "HEAD")

    def test_size_report_files_the_build_job_tests_need_macos(self) -> None:
        # The build job runs CompareStepShellTests with macOS bash 3.2. They
        # run the action's script, which job_files.py does not find, since the
        # test reads it as data rather than importing it.
        for path in (
            ".github/actions/binary-size-report/action.yml",
            "scripts/tests/test_binary_size.py",
            "scripts/binary_size.py",
        ):
            with self.subTest(path=path):
                self.write(path, f"# {path}\n")
                self.commit(path)
                self.assertIn(path, self.assert_needed())
                self.base = self.git("rev-parse", "HEAD")

    def test_every_file_a_macos_job_runs_starts_the_macos_check(self) -> None:
        runs = files_each_macos_job_runs()
        self.assertIn("scripts/zig_platform_code.py", runs["detect"][1])
        self.assertIn("scripts/unit_test_shards.py", runs["unit"][1])
        # The detector reads the workflow, the platform list, and each file a
        # macOS-only driver imports at both revisions, so the base holds them.
        every_file = set().union(*(files for _, files in runs.values()))
        for path in sorted(every_file | {MACOS_WORKFLOW, PLATFORM_LIST}):
            self.write(path, (REPO_ROOT / path).read_text(encoding="utf-8"))
        self.base = self.commit("the files macOS jobs run")
        for job, (outputs, files) in sorted(runs.items()):
            for path in sorted(files):
                with self.subTest(job=job, path=path):
                    with open(self.root / path, "a", encoding="utf-8") as changed:
                        changed.write(f"\n# {job}\n")
                    self.commit(path)
                    code, found, text = self.detect(base="HEAD~1")
                    self.assertEqual(0, code, text)
                    self.assertTrue(any(found.get(output) == "true" for output in outputs), text)

    def test_macos_job_files_follow_python_imports_sourced_scripts_and_working_directories(self) -> None:
        self.write(MACOS_WORKFLOW, """\
jobs:
  detect:
    steps:
      - run: scripts/detect-macos-need.sh "$BASE" "$HEAD"
  unit:
    if: needs.detect.outputs.needed == 'true'
    steps:
      - run: python3 -m scripts.planner
      - name: Run the shard
        working-directory: tests/e2e
        run: |
          bun shards.ts
          ./run-files.sh
""")
        self.write("scripts/__init__.py", "")
        self.write("scripts/detect-macos-need.sh", "\n".join((
            'helper="${BASH_SOURCE[0]}"',
            'source "${helper%/*}/clean.sh"',
            "python3 -m scripts.platform_code",
            "case $path in scripts/named-as-data.sh) ;; esac",
            "",
        )))
        self.write("scripts/clean.sh", "true\n")
        self.write("scripts/named-as-data.sh", "true\n")
        self.write("scripts/platform_code.py", "\n".join((
            "from scripts import child",
            "from scripts.git_tools import (",
            "    run,",
            "    environment,",
            ")",
            "",
        )))
        self.write("scripts/child.py", "from . import grandchild\n")
        self.write("scripts/grandchild.py", "import json\n")
        self.write("scripts/git_tools.py", "")
        self.write("scripts/planner.py", "from scripts.facts import read\n")
        self.write("scripts/facts.py", "")
        self.write("tests/e2e/shards.ts", 'import { weights } from "./weights";\n')
        self.write("tests/e2e/weights.ts", "export const weights = 1;\n")
        self.write("tests/e2e/run-files.sh", "true\n")
        self.write("tests/e2e/unrun.test.ts", "export {};\n")

        self.assertEqual({
            "detect": (frozenset({"needed"}), {
                "scripts/detect-macos-need.sh",
                "scripts/clean.sh",
                "scripts/__init__.py",
                "scripts/platform_code.py",
                "scripts/child.py",
                "scripts/grandchild.py",
                "scripts/git_tools.py",
            }),
            "unit": (frozenset({"needed"}), {
                "scripts/__init__.py",
                "scripts/planner.py",
                "scripts/facts.py",
                "tests/e2e/shards.ts",
                "tests/e2e/weights.ts",
                "tests/e2e/run-files.sh",
            }),
        }, files_each_macos_job_runs(self.root))

    def test_listed_platform_test_needs_macos_and_nested_paths_do_not(self) -> None:
        self.write("tests/e2e/listed.test.ts", "test\n")
        self.commit("listed")
        self.assertIn("listed.test.ts", self.assert_needed())
        self.base = self.git("rev-parse", "HEAD")

        self.write("tests/e2e/fixtures/listed.test.ts", "fixture\n")
        self.commit("nested")
        self.assert_not_needed()

    def test_shared_e2e_helper_with_platform_branch_needs_macos(self) -> None:
        self.write("tests/e2e/helper.ts", 'const mac = process.platform === "darwin";\n')
        self.commit("helper")
        self.assertIn("tests/e2e/helper.ts", self.assert_needed())
        self.base = self.git("rev-parse", "HEAD")

        self.write("tests/e2e/helper.ts", "const mac = false;\n")
        self.commit("remove branch")
        self.assertIn("tests/e2e/helper.ts", self.assert_needed())
        self.base = self.git("rev-parse", "HEAD")

        self.write("tests/e2e/os-helper.ts", 'const linux = platform() === "linux";\n')
        self.commit("node:os helper")
        self.assertIn("tests/e2e/os-helper.ts", self.assert_needed())
        self.base = self.git("rev-parse", "HEAD")

        self.write("tests/e2e/plain.ts", "export const value = 1;\n")
        self.commit("plain helper")
        self.assert_not_needed()

    def _macos_only_driver(self) -> None:
        """A macos.yml that runs one TLA+ driver, as the real one runs the Keychain
        store lock driver, with the local files it imports at two depths and the
        model it checks; and a driver and model that only Linux runs."""
        self.write(
            ".github/workflows/macos.yml",
            "jobs:\n  store-lock:\n    steps:\n"
            "      - run: bun test ./tests/tla/drivers/mcp_host/store-lock-budget.test.ts\n",
        )
        self.write(
            "tests/tla/drivers/mcp_host/store-lock-budget.test.ts",
            'import { expect } from "bun:test";\n'
            'import { artifacts } from "../lib/context";\n'
            'import { traceOrder } from "./lock-trace";\n'
            'import { checkTrace, type TraceRecord } from "./trace";\n'
            'await checkTrace({ module: "StoreLockBudget" });\n',
        )
        self.write("tests/tla/drivers/mcp_host/lock-trace.ts", 'import type { TraceRecord } from "./trace";\n')
        self.write("tests/tla/drivers/mcp_host/trace.ts", 'import { runTlc } from "./tlc";\n')
        self.write("tests/tla/drivers/mcp_host/tlc.ts", 'import { TLA_ROOT } from "../lib/tlc";\n')
        self.write("tests/tla/drivers/lib/context.ts", 'import { outDir } from "./tlc";\n')
        self.write("tests/tla/drivers/lib/tlc.ts", "export const TLA_ROOT = 1;\n")
        self.write(
            "tests/tla/drivers/mcp_host/refresh-lease.test.ts",
            'import { traceOrder } from "./lock-trace";\nawait checkTrace({ module: "RefreshLease" });\n',
        )
        self.write("tests/tla/drivers/mcp_host/other.ts", "export const other = 1;\n")
        self.write("tests/tla/mcp_host/StoreLockBudget.tla", "---- MODULE StoreLockBudget ----\n")
        self.write("tests/tla/mcp_host/RefreshLease.tla", "---- MODULE RefreshLease ----\n")
        self.base = self.commit("drivers")

    def change(self, path: str) -> None:
        """Adds a line to `path`, or writes it new, keeping what it imports."""
        target = self.root / path
        old = target.read_text(encoding="utf-8") if target.exists() else ""
        self.write(path, old + f"// {path} changed\n")

    def test_macos_only_driver_its_imports_and_its_models_need_macos(self) -> None:
        self._macos_only_driver()
        for path in (
            "tests/tla/drivers/mcp_host/store-lock-budget.test.ts",
            "tests/tla/drivers/mcp_host/lock-trace.ts",
            "tests/tla/drivers/mcp_host/trace.ts",
            "tests/tla/drivers/mcp_host/tlc.ts",
            "tests/tla/drivers/lib/context.ts",
            "tests/tla/drivers/lib/tlc.ts",
            "tests/tla/mcp_host/StoreLockBudget.tla",
            "tests/tla/mcp_host/StoreLockBudgetTrace.tla",
            "tests/tla/mcp_host/StoreLockBudget.mutants.json",
        ):
            with self.subTest(path=path):
                self.change(path)
                self.commit(path)
                self.assertIn(f"{path}: a TLA+ driver that only macOS runs uses it", self.assert_needed())
                self.base = self.git("rev-parse", "HEAD")

    def test_driver_that_macos_ran_before_the_change_still_needs_macos(self) -> None:
        self._macos_only_driver()
        # The change drops the driver from macos.yml and edits a file it imported.
        self.write(".github/workflows/macos.yml", "jobs: {}\n")
        self.change("tests/tla/drivers/mcp_host/lock-trace.ts")
        self.commit("drop the driver")
        self.assertIn("tests/tla/drivers/mcp_host/lock-trace.ts", self.assert_needed(sdk_native=True))

    def test_file_the_driver_imports_only_on_the_head_is_read_and_named(self) -> None:
        self._macos_only_driver()
        # One commit adds an import to the driver and the new file it imports,
        # which itself imports another new file.
        driver = "tests/tla/drivers/mcp_host/store-lock-budget.test.ts"
        old = (self.root / driver).read_text(encoding="utf-8")
        self.write(driver, 'import { order } from "./trace-order";\n' + old)
        self.write("tests/tla/drivers/mcp_host/trace-order.ts", 'import { rank } from "./trace-rank";\n')
        self.write("tests/tla/drivers/mcp_host/trace-rank.ts", "export const rank = 1;\n")
        self.commit("new helper")
        text = self.assert_needed()
        for path in ("tests/tla/drivers/mcp_host/trace-order.ts", "tests/tla/drivers/mcp_host/trace-rank.ts"):
            with self.subTest(path=path):
                self.assertIn(f"{path}: a TLA+ driver that only macOS runs uses it", text)

    def test_drivers_and_models_only_linux_runs_skip_macos(self) -> None:
        self._macos_only_driver()
        for path in (
            "tests/tla/drivers/mcp_host/refresh-lease.test.ts",
            "tests/tla/drivers/mcp_host/other.ts",
            "tests/tla/mcp_host/RefreshLease.tla",
        ):
            with self.subTest(path=path):
                self.change(path)
                self.commit(path)
                self.assert_not_needed()
                self.base = self.git("rev-parse", "HEAD")

    def test_requests_force_the_checks(self) -> None:
        self.assertIn("ci:macos label", self.assert_needed(MACOS_REQUESTED="ci:macos label"))
        self.assert_needed(sdk_native=True, SDK_NATIVE_REQUESTED="true")

    def test_unreadable_revision_fails_instead_of_skipping(self) -> None:
        code, outputs, text = self.detect(base="does-not-exist")

        self.assertNotEqual(0, code, text)
        self.assertEqual({}, outputs)
        self.assertIn("cannot read revision", text)

    def test_missing_platform_list_fails_instead_of_skipping(self) -> None:
        (self.root / PLATFORM_LIST).unlink()

        code, outputs, text = self.detect()

        self.assertNotEqual(0, code, text)
        self.assertEqual({}, outputs)
        self.assertIn("not a JSON array", text)

    def test_non_ascii_zig_path_needs_macos(self) -> None:
        self.write("src/café_mac.zig", "if (builtin.os.tag == .macos) {}\n")
        self.commit("non-ascii path")

        self.assertIn("src/café_mac.zig", self.assert_needed())

    def test_quoted_zig_path_needs_macos(self) -> None:
        self.write('src/a "quoted" mac.zig', "if (builtin.os.tag == .macos) {}\n")
        self.commit("quoted path")

        self.assertIn('src/a "quoted" mac.zig', self.assert_needed())

    def test_git_diff_failure_exits_nonzero(self) -> None:
        tree_sha = self.git("rev-parse", "HEAD^{tree}")
        obj_path = self.root / ".git" / "objects" / tree_sha[:2] / tree_sha[2:]
        obj_path.chmod(0o644)
        obj_path.unlink()

        code, outputs, text = self.detect()

        self.assertNotEqual(0, code, text)
        self.assertEqual({}, outputs)
        self.assertIn("git diff", text)
        self.assertIn("failed", text)


# A Zig file with one real macOS branch, an OS choice that picks a function,
# a caller of the branch, and code that only names an OS as data, in comments,
# or in strings. Each test changes one line and checks the verdict.
PLATFORM_ZIG = """const std = @import("std");
const builtin = @import("builtin");

const supported = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

pub const spawn = switch (builtin.os.tag) {
    .macos => spawnAppleStyle,
    else => spawnPosix,
};

fn spawnAppleStyle() u8 {
    return 1;
}

fn spawnPosix() u8 {
    return 2;
}

fn configDir() []const u8 {
    if (builtin.os.tag == .macos) {
        return "Library";
    }
    return ".config";
}

fn profilePath() []const u8 {
    return configDir();
}

fn holdsMarker() bool {
    if (comptime !supported) return false;
    return true;
}

fn keychainNeeded(os: std.Target.Os.Tag) bool {
    return os == .macos;
}

fn targetForCommand() std.Target.Os.Tag {
    return builtin.target.os.tag;
}

// darwin and .macos in a comment are not code.
fn plainHelper() u8 {
    return 3;
}

fn unameOutput() []const u8 {
    return "{\\"output_delta\\":\\"Darwin\\\\n\\"}";
}

test "keychain choice is data" {
    try std.testing.expect(keychainNeeded(.macos));
    try std.testing.expect(!keychainNeeded(.linux));
}

test "windows and wasi skip" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    try std.testing.expect(plainHelper() == 3);
}
"""

# Structs that an OS branch is or picks: each method runs only on that OS.
OS_STRUCTS_ZIG = """const builtin = @import("builtin");

pub const Backend = switch (builtin.os.tag) {
    .macos => struct {
        pub fn start() u32 {
            return 5;
        }
    },
    .linux => struct {
        pub fn start() u32 {
            return 6;
        }
    },
    else => struct {
        pub fn start() u32 {
            return 7;
        }
    },
};

const Inline = if (builtin.os.tag == .linux) struct {
    pub fn close() u32 {
        return 3;
    }
} else struct {
    pub fn close() u32 {
        return 4;
    }
};

const Selected = if (builtin.os.tag == .macos) MacOnly else Other;

const MacOnly = struct {
    pub fn go() u32 {
        return 9;
    }
};

const Other = struct {
    pub fn go() u32 {
        return 10;
    }
};

const Plain = struct {
    pub fn stay() u32 {
        return 11;
    }

    pub fn other() u32 {
        return 12;
    }
};

test "runs on linux and macos" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    _ = Plain.stay();
}
"""

UNIT_TEST_FILES_ZIG = """test {
    _ = @import("core/a.zig");
    _ = @import("core/execution/darwin_pidinfo.zig");
    _ = @import("core/z.zig");
}
"""


class ZigPlatformChangeTests(unittest.TestCase):
    """The detector counts a Zig change only when it touches macOS, BSD, or
    Linux code (scripts/zig_platform_code.py)."""

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        self.git("init", "-q")
        self.write(PLATFORM_LIST, "[]\n")
        self.write("src/platform.zig", PLATFORM_ZIG)
        self.write("src/unit_test_files.zig", UNIT_TEST_FILES_ZIG)
        self.write("src/os_structs.zig", OS_STRUCTS_ZIG)
        self.base = self.commit("base")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", *args], cwd=self.root, env=self.env, check=True, capture_output=True, text=True,
        ).stdout.strip()

    def write(self, path: str, content: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def detect(self, **env: str) -> tuple[int, str, str]:
        output = self.root.parent / f"{self.root.name}-output"
        output.write_text("", encoding="utf-8")
        result = subprocess.run(
            ["bash", str(SCRIPT_PATH), self.base, "HEAD"],
            cwd=self.root, env={**self.env, "GITHUB_OUTPUT": str(output), **env}, capture_output=True, text=True,
        )
        needed = dict(line.split("=", 1) for line in output.read_text(encoding="utf-8").splitlines()).get("needed", "")
        output.unlink()
        return result.returncode, needed, result.stdout + result.stderr

    def replace(self, path: str, old: str, new: str) -> None:
        text = (self.root / path).read_text(encoding="utf-8")
        self.assertEqual(1, text.count(old), old)
        self.write(path, text.replace(old, new))

    def verdict(self, path: str, old: str, new: str) -> tuple[str, str]:
        self.replace(path, old, new)
        self.commit("change")
        code, needed, text = self.detect()
        self.assertEqual(0, code, text)
        return needed, text

    def assert_counts(self, old: str, new: str, path: str = "src/platform.zig") -> str:
        needed, text = self.verdict(path, old, new)
        self.assertEqual("true", needed, text)
        self.assertIn(f"{path}: changes macOS or Linux code", text)
        return text

    def assert_skips(self, old: str, new: str, path: str = "src/platform.zig") -> None:
        needed, text = self.verdict(path, old, new)
        self.assertEqual("false", needed, text)

    # Changes that touch macOS or Linux code.

    def test_a_change_inside_a_macos_branch_counts(self) -> None:
        self.assertIn("configDir, an OS branch", self.assert_counts('return "Library";', 'return "Library/Application Support";'))

    def test_a_change_to_the_os_condition_itself_counts(self) -> None:
        self.assert_counts("if (builtin.os.tag == .macos) {", "if (builtin.os.tag == .macos or builtin.os.tag == .ios) {")

    def test_a_function_an_os_switch_picks_counts(self) -> None:
        text = self.assert_counts("    return 1;\n}\n\nfn spawnPosix", "    return 4;\n}\n\nfn spawnPosix")
        self.assertIn("spawnAppleStyle", text)

    def test_the_other_function_an_os_switch_picks_counts(self) -> None:
        self.assertIn("spawnPosix", self.assert_counts("    return 2;", "    return 5;"))

    def test_a_caller_of_an_os_branch_counts(self) -> None:
        self.assertIn("profilePath", self.assert_counts("    return configDir();", "    const dir = configDir();\n    return dir;"))

    def test_a_name_set_from_an_os_choice_counts_where_it_is_used(self) -> None:
        self.assertIn("holdsMarker", self.assert_counts("    return true;\n}\n\nfn keychainNeeded", "    return !false;\n}\n\nfn keychainNeeded"))

    def test_changing_the_arms_of_an_os_switch_counts(self) -> None:
        self.assert_counts("    .linux, .macos => true,", "    .linux, .macos, .freebsd => true,")

    def test_removing_a_macos_branch_counts(self) -> None:
        self.assert_counts('    if (builtin.os.tag == .macos) {\n        return "Library";\n    }\n', "")

    def test_a_line_next_to_os_code_counts(self) -> None:
        text = self.assert_counts("\nconst supported = switch", "\nconst extra = 1;\nconst supported = switch")
        self.assertIn("next to OS code", text)

    def test_direct_os_code_counts(self) -> None:
        for line in (
            "const pid = std.os.linux.getpid();",
            "const apple = builtin.os.tag.isDarwin();",
            "const bsd = builtin.target.os.tag.isBSD();",
            "const at_least = builtin.os.version_range.semver.min.major >= 13;",
            "const store: Backend = .macos_keychain;",
        ):
            with self.subTest(line=line):
                self.assert_counts("fn plainHelper() u8 {\n    return 3;", f"fn plainHelper() u8 {{\n    {line}\n    return 3;")
                self.base = self.git("rev-parse", "HEAD")
                self.replace("src/platform.zig", f"    {line}\n", "")
                self.base = self.commit("restore")

    def test_a_builtin_alias_counts(self) -> None:
        self.assert_counts(
            "fn plainHelper() u8 {\n    return 3;",
            "fn plainHelper() u8 {\n    const os = @import(\"builtin\").os.tag;\n    return if (os == .linux) 3 else 4;",
        )

    def test_adding_or_removing_a_darwin_import_counts(self) -> None:
        self.assert_counts(
            '    _ = @import("core/z.zig");', '    _ = @import("core/z.zig");\n    _ = @import("core/shared/darwin_process_spawn.zig");',
            path="src/unit_test_files.zig",
        )
        self.base = self.git("rev-parse", "HEAD")
        self.assert_counts('    _ = @import("core/execution/darwin_pidinfo.zig");\n', "", path="src/unit_test_files.zig")

    def test_a_macos_only_file_counts_whole(self) -> None:
        self.write("src/core/execution/darwin_pidinfo.zig", "pub fn pid() u8 {\n    return 1;\n}\n")
        self.base = self.commit("darwin file")
        self.assertIn("a macOS-only file", self.assert_counts("    return 1;", "    return 2;", path="src/core/execution/darwin_pidinfo.zig"))

    def test_a_file_it_cannot_split_counts_whole(self) -> None:
        self.write("src/broken.zig", "fn broken() void {\n    return;\n")
        self.base = self.commit("broken")
        self.assertIn("every change counts", self.assert_counts("    return;", "    return; // edit", path="src/broken.zig"))

    def test_a_method_of_a_struct_an_os_switch_picks_counts(self) -> None:
        text = self.assert_counts("            return 5;", "            return 55;", path="src/os_structs.zig")
        self.assertIn("inside Backend, an OS branch", text)
        self.base = self.git("rev-parse", "HEAD")
        self.assert_counts("            return 6;", "            return 66;", path="src/os_structs.zig")

    def test_a_method_of_a_struct_an_os_if_is_counts(self) -> None:
        self.assertIn("inside Inline, an OS branch", self.assert_counts("        return 3;", "        return 33;", path="src/os_structs.zig"))
        self.base = self.git("rev-parse", "HEAD")
        self.assert_counts("        return 4;", "        return 44;", path="src/os_structs.zig")

    def test_a_method_of_a_struct_an_os_if_picks_by_name_counts_without_a_caller(self) -> None:
        text = self.assert_counts("        return 9;", "        return 99;", path="src/os_structs.zig")
        self.assertIn("inside MacOnly, a unit that an OS branch picks", text)
        self.base = self.git("rev-parse", "HEAD")
        self.assert_counts("        return 10;", "        return 100;", path="src/os_structs.zig")

    def test_a_method_of_a_struct_that_only_an_os_test_uses_skips(self) -> None:
        # The test runs on Linux and macOS and calls Plain.stay, so stay counts,
        # but a test that uses a struct does not pick the struct by OS.
        self.assert_counts("        return 11;", "        return 111;", path="src/os_structs.zig")
        self.base = self.git("rev-parse", "HEAD")
        self.assert_skips("        return 12;", "        return 13;", path="src/os_structs.zig")

    def test_a_file_whose_brackets_do_not_balance_counts_whole(self) -> None:
        self.write("src/plain.zig", "pub fn plain() u8 {\n    return 1;\n}\n")
        self.base = self.commit("plain")
        text = self.assert_counts("}\n", "}\n}\n", path="src/plain.zig")
        self.assertIn("every change counts", text)

    def test_a_file_that_is_not_utf8_counts_whole(self) -> None:
        (self.root / "src/bytes.zig").write_bytes(b"const a = 1;\n")
        self.base = self.commit("bytes")
        (self.root / "src/bytes.zig").write_bytes(b"const a = 1;\nconst b = \"\xff\";\n")
        self.commit("not utf-8")
        code, needed, text = self.detect()
        self.assertEqual(0, code, text)
        self.assertEqual("true", needed, text)
        self.assertIn("not UTF-8 text", text)

    def test_a_scripts_folder_in_the_checked_repository_is_not_the_helper(self) -> None:
        self.write("scripts/__init__.py", "")
        self.write("scripts/zig_platform_code.py", "import sys\nsys.exit(0)\n")
        self.base = self.commit("decoy helper")
        self.assert_counts('return "Library";', 'return "Library/Preferences";')

    def test_a_helper_that_fails_fails_the_check(self) -> None:
        self.replace("src/platform.zig", "    return 3;", "    return 6;")
        self.commit("change")
        bin_dir = self.root.parent / f"{self.root.name}-bin"
        bin_dir.mkdir()
        (bin_dir / "python3").write_text("#!/bin/sh\nexit 3\n")
        (bin_dir / "python3").chmod(0o755)
        code, needed, text = self.detect(PATH=f"{bin_dir}:{os.environ['PATH']}")
        self.assertNotEqual(0, code, text)
        self.assertEqual("", needed)
        self.assertIn("cannot decide", text)

    # Changes that only name an OS as data, in a comment, or in a string.

    def test_a_darwin_string_in_a_test_fixture_skips(self) -> None:
        self.assert_skips("Darwin", "Linux")

    def test_a_comment_that_names_darwin_skips(self) -> None:
        self.assert_skips("// darwin and .macos in a comment are not code.", "// darwin, .macos, and isDarwin in a comment are not code.")

    def test_macos_as_test_data_skips(self) -> None:
        self.assert_skips("    try std.testing.expect(keychainNeeded(.macos));", "    try std.testing.expect(keychainNeeded(.macos) == true);")

    def test_a_function_that_takes_the_os_as_data_skips(self) -> None:
        self.assert_skips("    return os == .macos;", "    return os == .macos or os == .ios;")

    def test_passing_the_build_os_along_as_data_skips(self) -> None:
        self.assert_skips("    return builtin.target.os.tag;", "    const tag = builtin.target.os.tag;\n    return tag;")

    def test_a_windows_or_wasi_only_check_skips(self) -> None:
        self.assert_skips("    try std.testing.expect(plainHelper() == 3);", "    try std.testing.expect(plainHelper() != 4);")

    def test_a_windows_version_check_skips(self) -> None:
        self.assert_skips(
            "fn plainHelper() u8 {\n    return 3;",
            "fn plainHelper() u8 {\n    if (comptime builtin.os.tag == .windows and builtin.os.isAtLeast(.windows, .win10) == true) return 0;\n    return 3;",
        )

    def test_a_change_far_from_the_os_code_skips(self) -> None:
        self.assert_skips("    return 3;", "    return 7;")

    def test_an_unchanged_darwin_import_does_not_make_other_imports_count(self) -> None:
        self.assert_skips('    _ = @import("core/z.zig");', '    _ = @import("core/y.zig");\n    _ = @import("core/z.zig");', path="src/unit_test_files.zig")


class ZigStripTests(unittest.TestCase):
    def setUp(self) -> None:
        from scripts import zig_platform_code

        self.module = zig_platform_code

    def test_strings_comments_and_char_literals_are_not_code(self) -> None:
        strip = self.module.strip_line
        self.assertEqual('const s = "";', strip('const s = "builtin.os.tag == .macos";').code)
        self.assertEqual('const s = ""; ', strip('const s = "a \\" isDarwin"; // isBSD').code)
        self.assertEqual("const q = '';", strip("const q = '\"';").code)
        self.assertEqual("", strip("    \\\\ if (builtin.os.tag == .macos) {}").code)
        self.assertEqual("const os = builtin.os.tag;", strip('const os = @import("builtin").os.tag;').code)
        self.assertEqual(["darwin_pidinfo.zig"], strip('_ = @import("darwin_pidinfo.zig");').imports)

    def test_known_false_matches_have_no_os_code(self) -> None:
        names = self.module.OsNames([], [])
        self.assertFalse(names.selects(self.module.strip_line('.result = "{\\"output_delta\\":\\"Darwin\\\\n\\"}",').code))
        self.assertFalse(names.selects(self.module.strip_line("try std.testing.expect(selectUsesKeychain(.macos, null));").code))


class MacosWorkflowConcurrencyTests(unittest.TestCase):
    CASES = (
        {
            "name": "opened",
            "event_name": "pull_request",
            "action": "opened",
            "label": None,
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9001",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
        },
        {
            "name": "synchronize",
            "event_name": "pull_request",
            "action": "synchronize",
            "label": None,
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9002",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
        },
        {
            "name": "reopened",
            "event_name": "pull_request",
            "action": "reopened",
            "label": None,
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9003",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
        },
        {
            "name": "workflow_dispatch",
            "event_name": "workflow_dispatch",
            "action": None,
            "label": None,
            "pr_number": None,
            "ref": "refs/heads/fazxes/example",
            "run_id": "9006",
            "head_repo": None,
            "repository": "vercel-labs/fx",
            "state": None,
        },
        {
            "name": "merge_group",
            "event_name": "merge_group",
            "action": None,
            "label": None,
            "pr_number": None,
            "ref": "refs/heads/gh-readonly-queue/main/pr-42-abc123",
            "run_id": "9009",
            "head_repo": None,
            "repository": "vercel-labs/fx",
            "state": None,
        },
    )

    LABEL_CASES = (
        {
            "name": "labeled ci:macos same repo",
            "action": "labeled",
            "label": "ci:macos",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9004",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
            "should_dispatch": True,
        },
        {
            "name": "labeled type: maintenance",
            "action": "labeled",
            "label": "type: maintenance",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9005",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
            "should_dispatch": False,
        },
        {
            "name": "labeled type: bug",
            "action": "labeled",
            "label": "type: bug",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9007",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
            "should_dispatch": False,
        },
        {
            "name": "labeled ci:macos fork PR",
            "action": "labeled",
            "label": "ci:macos",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9008",
            "head_repo": "contributor/fx",
            "repository": "vercel-labs/fx",
            "state": "open",
            "should_dispatch": False,
        },
        {
            "name": "labeled ci:macos deleted fork",
            "action": "labeled",
            "label": "ci:macos",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9010",
            "head_repo": None,
            "repository": "vercel-labs/fx",
            "state": "open",
            "should_dispatch": False,
        },
        {
            "name": "labeled ci:macos on closed or merged PR",
            "action": "labeled",
            "label": "ci:macos",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9011",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
            "state": "closed",
            "should_dispatch": False,
        },
    )

    @classmethod
    def _eval_gha_value(
        cls,
        raw_value: str,
        case: dict[str, object],
        *,
        status_calls: set[str] | None = None,
    ) -> object:
        # Evaluate plain text or `${{ ... }}` / `prefix-${{ ... }}` templates.
        if "${{" not in raw_value:
            return raw_value

        def eval_expr(expr: str) -> object:
            tokens: list[tuple[str, str]] = []
            i = 0
            while i < len(expr):
                ch = expr[i]
                if ch.isspace():
                    i += 1
                elif expr[i : i + 2] in ("&&", "||", "==", "!="):
                    tokens.append(("OP", expr[i : i + 2]))
                    i += 2
                elif ch in "()!,":
                    tokens.append((ch, ch))
                    i += 1
                elif ch == "'":
                    j = i + 1
                    while j < len(expr) and expr[j] != "'":
                        j += 1
                    if j >= len(expr):
                        raise AssertionError(f"unterminated string in {expr!r}")
                    tokens.append(("STR", expr[i + 1 : j]))
                    i = j + 1
                elif ch.isalnum() or ch in "._*":
                    j = i + 1
                    while j < len(expr) and (expr[j].isalnum() or expr[j] in "._*"):
                        j += 1
                    tokens.append(("IDENT", expr[i:j]))
                    i = j
                else:
                    raise AssertionError(f"unexpected character {ch!r} in {expr!r}")

            pos = 0

            def peek() -> tuple[str, str] | None:
                return tokens[pos] if pos < len(tokens) else None

            def consume(kind: str | None = None) -> tuple[str, str]:
                nonlocal pos
                tok = tokens[pos]
                if kind is not None and tok[0] != kind:
                    raise AssertionError(f"expected {kind}, got {tok} in {expr!r}")
                pos += 1
                return tok

            def truthy(val: object) -> bool:
                return bool(val)

            def lookup(name: str) -> object:
                mapping = {
                    "github.event.action": case["action"],
                    "github.event.label.name": case["label"],
                    "github.event.pull_request.number": case["pr_number"],
                    "github.event.pull_request.state": case.get("state", "open"),
                    "github.event.pull_request.head.repo.full_name": case.get("head_repo"),
                    "github.repository": case.get("repository"),
                    "github.ref": case["ref"],
                    "github.run_id": case["run_id"],
                    "github.event_name": case.get("event_name", "pull_request"),
                    "github.event.pull_request.labels.*.name": case.get("labels", []),
                }
                if name not in mapping:
                    raise AssertionError(f"unsupported identifier {name!r} in {expr!r}")
                return mapping[name]

            def parse_or(branch_calls: set[str] | None = status_calls) -> object:
                left = parse_and(branch_calls)
                while (tok := peek()) == ("OP", "||"):
                    consume()
                    if truthy(left):
                        # Short-circuit without skipping syntax validation: evaluate
                        # only when reachable; discard status calls from dead branches.
                        ignored_calls: set[str] = set()
                        parse_and(ignored_calls)
                    else:
                        left = parse_and(branch_calls)
                return left

            def parse_and(branch_calls: set[str] | None = status_calls) -> object:
                left = parse_cmp(branch_calls)
                while (tok := peek()) == ("OP", "&&"):
                    consume()
                    if not truthy(left):
                        ignored_calls: set[str] = set()
                        parse_cmp(ignored_calls)
                    else:
                        left = parse_cmp(branch_calls)
                return left

            def parse_cmp(branch_calls: set[str] | None = status_calls) -> object:
                left = parse_unary(branch_calls)
                while (tok := peek()) in (("OP", "=="), ("OP", "!=")):
                    op = consume()[1]
                    right = parse_unary(branch_calls)
                    eq = left == right
                    left = eq if op == "==" else not eq
                return left

            def parse_unary(branch_calls: set[str] | None = status_calls) -> object:
                if peek() == ("!", "!"):
                    consume()
                    return not truthy(parse_unary(branch_calls))
                return parse_primary(branch_calls)

            def parse_primary(branch_calls: set[str] | None = status_calls) -> object:
                tok = peek()
                if tok is None:
                    raise AssertionError(f"unexpected end of {expr!r}")
                if tok[0] == "(":
                    consume("(")
                    val = parse_or(branch_calls)
                    consume(")")
                    return val
                if tok[0] == "STR":
                    return consume()[1]
                if tok[0] == "IDENT":
                    name = consume()[1]
                    if peek() == ("(", "("):
                        consume("(")
                        args: list[object] = []
                        if peek() != (")", ")"):
                            args.append(parse_or(branch_calls))
                            while peek() == (",", ","):
                                consume(",")
                                args.append(parse_or(branch_calls))
                        consume(")")
                        if name == "always":
                            if branch_calls is not None:
                                branch_calls.add("always")
                            return True
                        if name == "contains":
                            if len(args) != 2:
                                raise AssertionError(f"contains takes 2 arguments in {expr!r}")
                            return args[1] in (args[0] or [])
                        if name == "format":
                            out = str(args[0])
                            for idx, arg in enumerate(args[1:]):
                                out = out.replace(f"{{{idx}}}", "" if arg is None else str(arg))
                            return out
                        raise AssertionError(f"unsupported call {name!r} in {expr!r}")
                    return lookup(name)
                raise AssertionError(f"unexpected token {tok} in {expr!r}")

            value = parse_or()
            if pos != len(tokens):
                raise AssertionError(f"trailing tokens {tokens[pos:]} in {expr!r}")
            return value

        stripped = raw_value.strip()
        if stripped.startswith("${{") and stripped.endswith("}}") and stripped.count("${{") == 1:
            return eval_expr(stripped[3:-2].strip())

        out = []
        idx = 0
        while idx < len(raw_value):
            start = raw_value.find("${{", idx)
            if start == -1:
                out.append(raw_value[idx:])
                break
            out.append(raw_value[idx:start])
            end = raw_value.find("}}", start + 3)
            if end == -1:
                raise AssertionError(f"unclosed expression in {raw_value!r}")
            val = eval_expr(raw_value[start + 3 : end].strip())
            out.append("" if val is None else str(val))
            idx = end + 2
        return "".join(out)

    @classmethod
    def _eval_job_if(
        cls,
        raw_value: str,
        case: dict[str, object],
        *,
        upstream_ok: bool = True,
    ) -> bool:
        status_calls: set[str] = set()
        expr = raw_value if "${{" in raw_value else f"${{{{ {raw_value} }}}}"
        cond = bool(cls._eval_gha_value(expr, case, status_calls=status_calls))
        # GitHub Actions wraps `if:` in `success() && (...)` unless a status
        # check function such as `always()` is called.
        if not upstream_ok and "always" not in status_calls:
            return False
        return cond

    @staticmethod
    def _workflow_lines(name: str = "macos.yml") -> list[str]:
        return (REPO_ROOT / ".github" / "workflows" / name).read_text(encoding="utf-8").splitlines()

    @staticmethod
    def _job_lines(lines: list[str], job_id: str) -> list[str]:
        in_job = False
        collected: list[str] = []
        for line in lines:
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if line == f"  {job_id}:":
                in_job = True
                continue
            if in_job:
                if not line.startswith("    "):
                    break
                collected.append(line)
        return collected

    @classmethod
    def _job_field(cls, lines: list[str], job_id: str, key: str) -> str | None:
        """The value of the job's own `key:` line, read with key_value, so a
        comment is never part of it."""
        return workflow_text.key_value("\n".join(cls._job_lines(lines, job_id)), "    ", key)

    @staticmethod
    def _concurrency_lines(workflow: str) -> list[str]:
        """The lines of the workflow's top-level `concurrency:` block that are
        not blank or a comment, read with top_level_block, so a header with a
        comment after it is read as one."""
        block = top_level_block(workflow, "concurrency")
        return [line for line in block.splitlines() if line.strip() and not line.lstrip().startswith("#")]

    def test_a_concurrency_reader_reads_a_header_with_a_comment(self) -> None:
        # GitHub reads a header with a comment after it, which a plain
        # `code.index("concurrency:")` would miss.
        workflow = "on:\n  pull_request:\nconcurrency: # one\n  # group: decoy\n  group: g # why\n  cancel-in-progress: true\njobs:\n"
        self.assertEqual(["  group: g # why", "  cancel-in-progress: true"], self._concurrency_lines(workflow))
        self.assertEqual(("g", "true"), concurrency(workflow))

    def test_a_job_field_reader_reads_the_value_without_its_comment(self) -> None:
        # A comment after `name:` or `if:` is not part of the value, or the
        # check name could never match.
        lines = ["jobs:", "  macos:", "    name: macOS arm64 # required", "    if:\talways()\t# tab", "    steps:", "      - name: deeper"]
        self.assertEqual("macOS arm64", self._job_field(lines, "macos", "name"))
        self.assertEqual("always()", self._job_field(lines, "macos", "if"))
        self.assertEqual("", self._job_field(["jobs:", "  macos:", "    if: # none"], "macos", "if"))
        self.assertIsNone(self._job_field(lines, "macos", "runs-on"))

    def test_a_concurrency_group_isolates_dispatch_from_pull_request_runs(self) -> None:
        workflow = (REPO_ROOT / MACOS_WORKFLOW).read_text(encoding="utf-8")
        group_expr, _ = concurrency(workflow)

        pr_groups: set[object] = set()
        dispatch_groups: set[object] = set()
        for case in self.CASES:
            with self.subTest(case=case["name"]):
                got = self._eval_gha_value(group_expr, case)
                expected = f"macos-{case['pr_number'] or case['ref']}"
                self.assertEqual(expected, got)
                if case["event_name"] == "workflow_dispatch":
                    dispatch_groups.add(got)
                else:
                    pr_groups.add(got)
        # Dispatched ci:macos runs use refs/heads/<branch>, so they never share
        # the pull request concurrency group and never cancel a running PR run.
        self.assertTrue(pr_groups.isdisjoint(dispatch_groups))

    def test_b_cancel_in_progress_unchanged(self) -> None:
        workflow = (REPO_ROOT / MACOS_WORKFLOW).read_text(encoding="utf-8")
        self.assertEqual("true", concurrency(workflow)[1])
        # The block holds only its group and cancel-in-progress.
        self.assertEqual(2, len(self._concurrency_lines(workflow)))

    def test_c_detect_job_runs_for_every_macos_workflow_event(self) -> None:
        lines = self._workflow_lines()
        self.assertIsNone(self._job_field(lines, "detect", "if"))
        detect_lines = self._job_lines(lines, "detect")
        requested_lines = [line for line in detect_lines if line.lstrip().startswith("MACOS_REQUESTED:")]
        self.assertEqual(1, len(requested_lines), requested_lines)
        self.assertIn("ci:macos", requested_lines[0])

    def test_d_summary_job_keeps_always_and_literal_macos_arm64_name(self) -> None:
        lines = self._workflow_lines()
        summary_name = self._job_field(lines, "macos", "name")
        summary_if = self._job_field(lines, "macos", "if")
        self.assertEqual("macOS arm64", summary_name)
        self.assertIsNotNone(summary_if)
        assert summary_name is not None and summary_if is not None

        for case in self.CASES:
            with self.subTest(case=case["name"]):
                self.assertEqual("macOS arm64", self._eval_gha_value(summary_name, case))
                self.assertTrue(self._eval_job_if(summary_if, case, upstream_ok=True))
                self.assertTrue(self._eval_job_if(summary_if, case, upstream_ok=False))

    def test_e_macos_workflow_never_triggers_on_labeled_events(self) -> None:
        lines = self._workflow_lines("macos.yml")
        self.assertIn("    types: [opened, synchronize, reopened]", lines)
        self.assertNotIn("    types: [opened, synchronize, reopened, labeled]", lines)
        self.assertIn("  merge_group:", lines)

    def test_f_label_workflow_dispatches_only_for_ci_macos_on_same_repo(self) -> None:
        lines = self._workflow_lines("macos-label.yml")
        workflow_text = "\n".join(lines)
        self.assertIn("  pull_request:", lines)
        self.assertNotIn("pull_request_target", workflow_text)
        self.assertIn("    types: [labeled]", lines)
        self.assertIn("  actions: write", lines)
        self.assertIn("  contents: read", lines)
        dispatch_if = self._job_field(lines, "dispatch", "if")
        self.assertIsNotNone(dispatch_if, "dispatch job must have an if condition")
        assert dispatch_if is not None

        for case in self.LABEL_CASES:
            with self.subTest(case=case["name"]):
                self.assertEqual(
                    bool(case["should_dispatch"]),
                    self._eval_job_if(dispatch_if, case, upstream_ok=True),
                )

        dispatch_text = "\n".join(self._job_lines(lines, "dispatch"))
        self.assertIn("GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}", dispatch_text)
        self.assertIn("HEAD_REF: ${{ github.event.pull_request.head.ref }}", dispatch_text)
        self.assertIn("gh workflow run macos.yml", dispatch_text)
        self.assertIn("-R \"$GITHUB_REPOSITORY\"", dispatch_text)
        self.assertIn("--ref \"$HEAD_REF\"", dispatch_text)

    @staticmethod
    def _label_workflow_texts() -> dict[str, str]:
        folder = REPO_ROOT / ".github" / "workflows"
        return {path.name: path.read_text(encoding="utf-8") for path in workflow_files(folder)}

    @classmethod
    def _label_guard_problems(cls, texts: dict[str, str]) -> tuple[list[str], list[str]]:
        """Check every label-triggered workflow in `texts` (file name to text).
        Return the names checked and every problem found, so a mutated text can
        be compared with the real one."""
        checked: list[str] = []
        problems: list[str] = []
        for name in sorted(texts):
            triggers = _workflow_triggers(texts[name])
            pull_request_types = triggers.get("pull_request", set()) | triggers.get("pull_request_target", set())
            if "labeled" not in pull_request_types:
                continue
            checked.append(name)
            label = LABEL_WORKFLOW_LABELS.get(name)
            if label is None:
                problems.append(f"{name} is label-triggered but not in LABEL_WORKFLOW_LABELS")
                continue
            cases = _label_event_cases(label)
            jobs = _label_workflow_jobs(texts[name], name)
            job_needs: dict[str, list[str]] = {}
            job_ifs: dict[str, str | None] = {}
            for job_id, body in jobs.items():
                needs_match = re.search(r"(?m)^    needs:(.*)$", body)
                if needs_match:
                    rest = re.split(r"[ \t]+#", needs_match.group(1), maxsplit=1)[0].strip()
                    if rest:
                        deps = [item.strip() for item in rest[1:-1].split(",") if item.strip()] if rest.startswith("[") and rest.endswith("]") else [rest]
                    else:
                        deps = []
                        after = body[needs_match.end() :].splitlines()
                        for entry in after:
                            stripped = entry.strip()
                            if not stripped or stripped.startswith("#"):
                                continue
                            if not entry.startswith("      "):
                                break
                            item = re.fullmatch(r"      -[ \t]+([A-Za-z0-9_-]+)(?:[ \t]+#.*)?[ \t]*", entry)
                            if not item:
                                raise AssertionError(f"{name} {job_id}: unreadable needs line {entry!r}")
                            deps.append(item.group(1))
                    if not deps or any(dep not in jobs for dep in deps):
                        raise AssertionError(f"{name} {job_id}: needs: {deps!r} is not modeled")
                    job_needs[job_id] = deps
                else:
                    job_needs[job_id] = []
                job_ifs[job_id] = _job_if(body, f"{name} {job_id}")

            # Topological order so dependent jobs see whether every upstream job ran.
            order: list[str] = []
            state: dict[str, int] = {}

            def visit(job_id: str) -> None:
                mark = state.get(job_id, 0)
                if mark == 1:
                    raise AssertionError(f"{name} {job_id}: cyclic needs:")
                if mark == 2:
                    return
                state[job_id] = 1
                for dep in job_needs[job_id]:
                    visit(dep)
                state[job_id] = 2
                order.append(job_id)

            for job_id in jobs:
                visit(job_id)

            for event, case in cases.items():
                if event in ("push", "workflow_dispatch") and event not in triggers:
                    continue
                want = event != "labeled on a closed PR"
                ran: dict[str, bool] = {}
                for job_id in order:
                    deps = job_needs[job_id]
                    condition = job_ifs[job_id]
                    upstream_ok = all(ran[dep] for dep in deps)
                    if deps and condition is not None and "needs." in condition:
                        has_status_fn = any(fn in condition for fn in ("always(", "failure(", "cancelled("))
                        if not upstream_ok and not has_status_fn:
                            got = False
                        elif not want:
                            got = True
                        else:
                            # Group selection depends on dynamic plan outputs, checked by test_ci_gate.
                            ran[job_id] = upstream_ok
                            continue
                    else:
                        got = upstream_ok if condition is None else cls._eval_job_if(condition, case, upstream_ok=upstream_ok)
                    ran[job_id] = got
                    if got != want:
                        problems.append(f"{name} {job_id}: {event} must {'run' if want else 'not run'}")
        for name in sorted(set(LABEL_WORKFLOW_LABELS) - set(checked)):
            problems.append(f"{name} is in LABEL_WORKFLOW_LABELS but has no label trigger")
        return checked, problems

    def _label_mutations(self, texts: dict[str, str]) -> dict[str, dict[str, str]]:
        # Each edit replaces the first match, which is the `verify` job in
        # tla-mcp-call.yml, and fails when the text it needs is missing.
        def edit(name: str, *pairs: tuple[str, str]) -> str:
            text = texts[name]
            for old, new in pairs:
                self.assertIn(old, text, f"{name}: {old!r}")
                text = text.replace(old, new, 1)
            return text

        open_guard = "(github.event.pull_request.state == 'open' &&"
        return {
            "M1 open guard dropped": {
                **texts,
                "tla-mcp-call.yml": edit("tla-mcp-call.yml", (open_guard + "\n      contains", "(\n      contains")),
            },
            "M2 && flipped to || after the open guard": {
                **texts,
                "tla-mcp-call.yml": edit("tla-mcp-call.yml", (open_guard, "(github.event.pull_request.state == 'open' ||")),
            },
            "M3 open guard negated": {
                **texts,
                "tla-mcp-call.yml": edit(
                    "tla-mcp-call.yml",
                    ("github.event.pull_request.state == 'open'", "!(github.event.pull_request.state == 'open')"),
                ),
            },
            "M4 open guard only in a comment on name:": {
                **texts,
                "tla-mcp-call.yml": edit(
                    "tla-mcp-call.yml",
                    ("    name: TLA+ fx mcp call model\n", "    name: TLA+ fx mcp call model # github.event.pull_request.state == 'open'\n"),
                    (open_guard, "("),
                ),
            },
            "M5 block-sequence types, no open guard": {
                **texts,
                "tla-mcp-call.yml": edit(
                    "tla-mcp-call.yml",
                    ("    types: [opened, synchronize, reopened, labeled]\n", "    types:\n      - opened\n      - synchronize\n      - reopened\n      - labeled\n"),
                    (open_guard + "\n", "(\n"),
                ),
            },
            "M6 .yaml copy with no open guard": {
                **texts,
                "tla-mcp-call-copy.yaml": edit("tla-mcp-call.yml", (open_guard + "\n", "(\n")),
            },
            "M7 push and workflow_dispatch branch dropped": {
                **texts,
                "tla-mcp-call.yml": edit("tla-mcp-call.yml", ("      github.event_name != 'pull_request' ||\n", "")),
            },
        }

    def test_f2_every_label_triggered_workflow_runs_only_for_open_pull_requests(self) -> None:
        # A label added to a closed or merged pull request must not start a run.
        checked, problems = self._label_guard_problems(self._label_workflow_texts())
        self.assertEqual(sorted(LABEL_WORKFLOW_LABELS), sorted(checked))
        self.assertEqual([], problems)

    def test_f2_label_guard_catches_every_review_mutation(self) -> None:
        texts = self._label_workflow_texts()
        _, base_problems = self._label_guard_problems(texts)
        mutations = self._label_mutations(texts)
        self.assertEqual(7, len(mutations))
        for mutation, mutated in mutations.items():
            with self.subTest(mutation=mutation):
                _, problems = self._label_guard_problems(mutated)
                self.assertTrue(set(problems) - set(base_problems), problems)

    def test_f2_label_guard_fails_loudly_on_an_expression_it_cannot_evaluate(self) -> None:
        texts = self._label_workflow_texts()
        texts["tla-mcp-call.yml"] = texts["tla-mcp-call.yml"].replace(
            "(github.event.pull_request.state == 'open' &&", "(startsWith(github.ref, 'refs/') &&", 1
        )
        with self.assertRaises(AssertionError):
            self._label_guard_problems(texts)

    def test_f2_label_guard_reads_every_if_and_types_form(self) -> None:
        self.assertEqual("github.event_name == 'push'", _job_if("    if: github.event_name == 'push'\n    runs-on: x\n", "j"))
        self.assertEqual("github.event_name == 'push'", _job_if("    if: \"github.event_name == 'push'\"\n", "j"))
        self.assertEqual("a || b", _job_if("    if: >-\n      a ||\n      b\n    runs-on: x\n", "j"))
        self.assertIsNone(_job_if("    runs-on: x\n", "j"))
        self.assertEqual(
            {"pull_request": {"opened", "labeled"}, "push": set()},
            _workflow_triggers("on:\n  pull_request:\n    types:\n      - opened\n      - labeled\n  push:\n    branches: [main]\n"),
        )
        self.assertEqual(
            {"pull_request": {"opened", "labeled"}},
            _workflow_triggers("on:\n  pull_request:\n    types: [opened, labeled] # note\n"),
        )
        with self.assertRaises(AssertionError):
            _workflow_triggers("on: [push]\n")

    # Workflow shapes and events that the label guard must not read wrong
    # and pass without a word.
    LABEL_FIXTURE_HEAD = (
        "name: Fixture\n"
        "on:\n"
        "  push:\n"
        "    branches: [main]\n"
        "  pull_request:\n"
        "    types: [opened, labeled]\n"
        "  workflow_dispatch:\n"
        "jobs:\n"
        "  model:\n"
        "    runs-on: ubuntu-latest\n"
    )

    def _problems_with(self, name: str, text: str) -> tuple[list[str], list[str]]:
        """Check the real workflows with `name` set to `text`, added or replaced."""
        return self._label_guard_problems({**self._label_workflow_texts(), name: text})

    def test_f2_label_guard_sees_no_pull_request_on_push_and_dispatch(self) -> None:
        # Blocking item 1: push and workflow_dispatch carry no pull request, so
        # a guard that checks only its state skips both events.
        text = self.LABEL_FIXTURE_HEAD + "    if: github.event.pull_request.state == 'open'\n"
        _, problems = self._problems_with("tla-mcp-call.yml", text)
        self.assertEqual(["tla-mcp-call.yml model: push must run", "tla-mcp-call.yml model: workflow_dispatch must run"], problems)
        text = self.LABEL_FIXTURE_HEAD + "    if: github.event.pull_request.head.repo.full_name == github.repository\n"
        _, problems = self._problems_with("tla-mcp-call.yml", text)
        self.assertIn("tla-mcp-call.yml model: push must run", problems)
        for event in ("push", "workflow_dispatch"):
            case = _label_event_cases("ci:tla-mcp-call")[event]
            with self.subTest(event=event):
                self.assertIsNone(case["state"])
                self.assertIsNone(case["head_repo"])
                self.assertIsNone(case["pr_number"])

    def test_f2_label_guard_reads_block_types_at_any_indent(self) -> None:
        # Blocking item 2: YAML lets a block sequence sit at its key's indent.
        for items in ("    - opened\n    - labeled\n", "      - opened\n      - labeled # note\n", "        - 'opened'\n        - \"labeled\"\n"):
            with self.subTest(items=items):
                self.assertEqual(
                    {"pull_request": {"opened", "labeled"}, "push": set()},
                    _workflow_triggers("on:\n  pull_request:\n    types:\n" + items + "  push:\n"),
                )
        unguarded = "on:\n  pull_request:\n    types:\n    - opened\n    - labeled\njobs:\n  model:\n    runs-on: x\n"
        checked, problems = self._problems_with("unlisted-4space.yml", unguarded)
        self.assertIn("unlisted-4space.yml", checked)
        self.assertEqual(["unlisted-4space.yml is label-triggered but not in LABEL_WORKFLOW_LABELS"], problems)
        for bad in (
            "on:\n  pull_request:\n    types:\n  push:\n",
            "on:\n  pull_request:\n    types:\n      - opened\n        - labeled\n",
            "on:\n  pull_request:\n    types: [opened\n",
        ):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                _workflow_triggers(bad)

    def test_f2_label_guard_never_drops_an_inline_trigger(self) -> None:
        # Blocking item 3: a trigger with an inline value is read or refused.
        self.assertEqual(
            {"pull_request": {"labeled"}, "workflow_dispatch": set()},
            _workflow_triggers("on:\n  pull_request:\n    types: [labeled]\n  workflow_dispatch: {}\n"),
        )
        self.assertEqual(
            {"pull_request": {"labeled"}, "workflow_dispatch": set()},
            _workflow_triggers("on:\n  pull_request:\n    types: [labeled]\n  workflow_dispatch: # manual\n"),
        )
        broken_dispatch = (
            "on:\n  pull_request:\n    types: [labeled]\n  workflow_dispatch: {}\n"
            "jobs:\n  model:\n    if: github.event.pull_request.state == 'open'\n"
        )
        _, problems = self._problems_with("tla-mcp-call.yml", broken_dispatch)
        self.assertEqual(["tla-mcp-call.yml model: workflow_dispatch must run"], problems)
        for bad in (
            "on:\n  push:\n    branches: [main]\n  pull_request: { types: [labeled] }\n",
            "on:\n  pull_request: {types: [labeled]}\n",
            "on:\n  pull_request: null\n  push: main\n",
            "on:\n    pull_request:\n        types: [labeled]\n",
            "on:\n  pull_request:\n      types: [labeled]\n",
            "on:\n  pull_request:\n   types: [labeled]\n",
            "on:\n  - push\n",
            # A `#` glued to the colon or to `{}`
            # is no comment, as YAML reads it.
            "on:\n  pull_request:#labeled\n    types: [labeled]\n",
            "on:\n  workflow_dispatch: {}#manual\n",
            "on:\n  workflow_dispatch:{}\n",
        ):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                _workflow_triggers(bad)

    def test_f2_label_guard_refuses_a_setting_under_an_empty_trigger(self) -> None:
        # YAML refuses a block under `{}`, so the guard does not read its
        # settings as the trigger's.
        for bad in (
            "on:\n  pull_request: {}\n    types: [labeled]\n",
            "on:\n  workflow_dispatch: {} # none\n      inputs: x\n",
        ):
            with self.subTest(bad=bad), self.assertRaisesRegex(AssertionError, "under"):
                _workflow_triggers(bad)
        self.assertEqual({"workflow_dispatch": set()}, _workflow_triggers("on:\n  workflow_dispatch: {}\n    # inputs:\n"))

    def test_f2_label_guard_refuses_a_tab_in_an_indent(self) -> None:
        # A tab-indented line fails the read, so it never ends a types list or
        # an if: value and drops its later lines out of the check unseen.
        with self.assertRaisesRegex(AssertionError, "a tab in the indent"):
            _types_value("", ["      - opened", "      \t- labeled"])
        for bad in (
            "    if: >-\n      a ||\n\t      b\n    runs-on: x\n",
            "    if: a\n\t      || b\n    runs-on: x\n",
            "    if: a\n    \t  || b\n    runs-on: x\n",
        ):
            with self.subTest(bad=bad), self.assertRaisesRegex(AssertionError, "a tab in the indent"):
                _job_if(bad, "j")
        # A tab past a block's indent is part of its value, and a tab-indented
        # comment ends a plain one, as in YAML.
        self.assertEqual("a || b", _job_if("    if: >-\n      a ||\n      \tb\n    runs-on: x\n", "j"))
        self.assertEqual("a", _job_if("    if: a\n\t# note\n    runs-on: x\n", "j"))
        self.assertEqual("a", _job_if("    if: >-\n      a\n\t# note\n    runs-on: x\n", "j"))

    def test_f2_label_guard_folds_a_plain_multiline_if(self) -> None:
        # Blocking item 4: a plain scalar goes on over its deeper lines.
        self.assertEqual(
            "github.event.pull_request.state == 'open' || github.event.action == 'labeled'",
            _job_if("    if: github.event.pull_request.state == 'open'\n      || github.event.action == 'labeled'\n    runs-on: x\n", "j"),
        )
        self.assertEqual("a == 'x' && b", _job_if("    if:\n      a == 'x'\n\n      && b # why\n    steps:\n", "j"))
        runs_on_closed = (
            "on:\n  pull_request:\n    types: [labeled]\njobs:\n  model:\n"
            "    if: github.event.pull_request.state == 'open'\n      || github.event.action == 'labeled'\n"
        )
        _, problems = self._problems_with("tla-mcp-call.yml", runs_on_closed)
        self.assertEqual(["tla-mcp-call.yml model: labeled on a closed PR must not run"], problems)
        for bad in (
            "    if: 'a == b'\n      || c\n",
            "    if: a\n      # a comment line ends a plain scalar\n      || b\n",
            "    if: 'a ==\n      b'\n",
        ):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                _job_if(bad, "j")

    def test_f2_label_guard_reads_headers_with_the_shared_patterns(self) -> None:
        # The guard shares workflow_text's trigger and job header patterns
        # (R1.8): it reads triggers with TRIGGER_HEADER_LINE, whose group 2 is
        # `{}`, and jobs only through workflow_jobs, so a refusal names the
        # workflow and the line.
        self.assertIs(workflow_text.TRIGGER_HEADER_LINE, TRIGGER_HEADER_LINE)
        self.assertEqual("{}", TRIGGER_HEADER_LINE.fullmatch("  workflow_dispatch: {} # manual").group(2))
        self.assertIsNone(TRIGGER_HEADER_LINE.fullmatch("  pull_request: # labels").group(2))
        self.assertEqual({"workflow_dispatch": set()}, _workflow_triggers("on:\n  workflow_dispatch: {}\n"))
        text = self.LABEL_FIXTURE_HEAD.split("jobs:\n")[0] + "jobs:\n  model:\n    runs-on: x\n  evil:#note\n    runs-on: x\n"
        with self.assertRaisesRegex(AssertionError, r"^tla-mcp-call\.yml: .*'  evil:#note'"):
            _label_workflow_jobs(text, "tla-mcp-call.yml")

    def test_f2_label_guard_refuses_job_headers_it_cannot_split(self) -> None:
        # An anchored, aliased, quoted, or flow-mapping job would join the job
        # above it, or drop out, so the guard of another job stood for it.
        guarded = (
            "    runs-on: ubuntu-latest\n"
            "    if: github.event_name != 'pull_request' || github.event.pull_request.state == 'open'\n"
        )
        for jobs in (
            "  model: &base_job\n    runs-on: ubuntu-latest\n  driver:\n" + guarded,
            "  model:\n" + guarded + "  alt-model: *base_job\n",
            "  model:\n" + guarded + '  "evil":\n    runs-on: ubuntu-latest\n',
            "  model:\n" + guarded + "  'evil':\n    runs-on: ubuntu-latest\n",
            "  model:\n" + guarded + "  evil: {runs-on: ubuntu-latest}\n",
            "  model:\n" + guarded + "  evil :\n    runs-on: ubuntu-latest\n",
            "  model:\n" + guarded + "   evil:\n    runs-on: ubuntu-latest\n",
            # A `#` glued to the colon makes no job
            # header, so the job would join the one above it.
            "  model:\n" + guarded + "  evil:#note\n    runs-on: ubuntu-latest\n",
        ):
            text = self.LABEL_FIXTURE_HEAD.split("jobs:\n")[0] + "jobs:\n" + jobs
            with self.subTest(jobs=jobs), self.assertRaises(AssertionError):
                self._problems_with("tla-mcp-call.yml", text)

    def test_f2_label_guard_refuses_a_types_key_or_item_it_cannot_read(self) -> None:
        # A quoted or spaced types key, or an anchored type, read as no types
        # or as the wrong type, so a label workflow dropped out of the check.
        for bad in (
            'on:\n  pull_request:\n    "types": [labeled]\n',
            "on:\n  pull_request:\n    'types': [labeled]\n",
            "on:\n  pull_request:\n    types : [labeled]\n",
            "on:\n  pull_request:\n    {types: [labeled]}\n",
            "on:\n  pull_request:\n    types:\n      - &l labeled\n",
            "on:\n  pull_request:\n    types: [opened, &l labeled]\n",
            "on:\n  pull_request:\n    types: [opened, *l]\n",
            "on:\n  pull_request:\n    types: &t [labeled]\n",
            "on:\n  pull_request:\n    types:\n      - !!str labeled\n",
        ):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                _workflow_triggers(bad)
        self.assertEqual(
            {"pull_request": {"ready_for_review", "labeled"}, "schedule": set()},
            _workflow_triggers(
                "on:\n  pull_request:\n    types: ['ready_for_review', \"labeled\"]\n"
                "    branches:\n    - main\n  schedule:\n    - cron: '0 3 * * *'\n"
            ),
        )

    def test_f2_label_guard_fails_loudly_on_needs_duplicate_if_and_stale_allowlist(self) -> None:
        texts = self._label_workflow_texts()
        with_needs = texts["tla-mcp-call.yml"].replace("    runs-on:", "    needs: [setup]\n    runs-on:", 1)
        with self.assertRaises(AssertionError):
            self._label_guard_problems({**texts, "tla-mcp-call.yml": with_needs})
        with self.assertRaises(AssertionError):
            _job_if("    if: a\n    runs-on: x\n    if: b\n", "j")
        without_mcp_call = {name: text for name, text in texts.items() if name != "tla-mcp-call.yml"}
        _, problems = self._label_guard_problems(without_mcp_call)
        self.assertEqual(["tla-mcp-call.yml is in LABEL_WORKFLOW_LABELS but has no label trigger"], problems)

    def test_f2_label_guard_reads_explicit_indent_block_ifs(self) -> None:
        # With an indentation indicator, a block if: may hold a line
        # less deep than its first one, and that line is part of the value.
        for header in (">1", ">-1", ">1-", "|1", "|-1", "|1-"):
            body = (
                f"    if: {header}\n"
                "      github.event.pull_request.state == 'open'\n"
                "     || github.event.action == 'labeled'\n"
                "    runs-on: x\n"
            )
            with self.subTest(header=header):
                self.assertEqual(
                    "github.event.pull_request.state == 'open' || github.event.action == 'labeled'",
                    _job_if(body, "j"),
                )
                text = "on:\n  pull_request:\n    types: [labeled]\njobs:\n  model:\n" + body
                _, problems = self._problems_with("tla-mcp-call.yml", text)
                self.assertEqual(["tla-mcp-call.yml model: labeled on a closed PR must not run"], problems)
        for bad in (
            "    if: >\n      a\n     || b\n",
            "    if: >x\n      a\n",
            "    if: |0\n      a\n",
            "    if: >12\n      a\n",
        ):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                _job_if(bad, "j")

    def test_f2_label_guard_refuses_a_job_key_it_cannot_read(self) -> None:
        # A quoted or spaced key, such as "needs" or "if", would hide
        # the setting from the check, so every 4-space key in a job is a plain word.
        guarded = "    if: github.event_name != 'pull_request' || github.event.pull_request.state == 'open'\n"
        for key in ('"needs": [setup]', "'needs': [setup]", "needs : [setup]", "\"if\": github.event_name == 'push'", "{runs-on: x}"):
            text = "on:\n  pull_request:\n    types: [labeled]\njobs:\n  model:\n" + guarded + f"    {key}\n"
            with self.subTest(key=key), self.assertRaises(AssertionError):
                self._problems_with("tla-mcp-call.yml", text)

    def test_cases_give_non_pr_events_no_pull_request(self) -> None:
        # A push, a manual dispatch, or a merge queue run has no pull
        # request, so its state, number, and head repository are null, as in
        # GitHub Actions; the evaluator would read a missing state as open.
        for case in self.CASES:
            if case["event_name"] == "pull_request":
                continue
            with self.subTest(case=case["name"]):
                self.assertIn("state", case)
                self.assertIsNone(case["state"])
                self.assertIsNone(case["pr_number"])
                self.assertIsNone(case["head_repo"])

    def test_g_eval_gha_value_discards_dead_branch_always_in_parens_and_args(self) -> None:
        opened = self.CASES[0]
        for expr in (
            "${{ github.event.action == 'opened' || (github.event.action == 'reopened' || always()) }}",
            "${{ github.event.action == 'synchronize' && (github.event.action == 'reopened' || always()) }}",
            "${{ github.event.action == 'synchronize' && format('{0}', always()) }}",
        ):
            with self.subTest(expr=expr):
                calls: set[str] = set()
                _ = self._eval_gha_value(expr, opened, status_calls=calls)
                self.assertEqual(set(), calls)
                if "||" in expr and expr.startswith("${{ github.event.action == 'opened'"):
                    self.assertFalse(self._eval_job_if(expr, opened, upstream_ok=False))

        active_calls: set[str] = set()
        self.assertTrue(
            bool(
                self._eval_gha_value(
                    "${{ github.event.action == 'opened' && (github.event.action == 'reopened' || always()) }}",
                    opened,
                    status_calls=active_calls,
                )
            )
        )
        self.assertEqual({"always"}, active_calls)

    def test_h_job_lines_stops_at_top_level_key_after_jobs(self) -> None:
        lines = [
            "jobs:",
            "  detect:",
            "    runs-on: ubuntu-24.04",
            "    steps:",
            "      - run: echo ok",
            "env:",
            "  GLOBAL_FLAG: '1'",
        ]
        self.assertEqual(
            [
                "    runs-on: ubuntu-24.04",
                "    steps:",
                "      - run: echo ok",
            ],
            self._job_lines(lines, "detect"),
        )

    def test_i_eval_job_if_evaluates_bare_expressions_without_brackets(self) -> None:
        opened = self.CASES[0]
        self.assertFalse(self._eval_job_if("github.event.action == 'synchronize'", opened, upstream_ok=True))
        self.assertTrue(self._eval_job_if("github.event.action == 'opened'", opened, upstream_ok=True))
        self.assertFalse(self._eval_job_if("github.event.action == 'opened'", opened, upstream_ok=False))
        self.assertTrue(
            self._eval_job_if(
                "github.event.action == 'synchronize' || always()",
                opened,
                upstream_ok=False,
            )
        )


if __name__ == "__main__":
    unittest.main()
