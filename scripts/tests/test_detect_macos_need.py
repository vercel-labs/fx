from __future__ import annotations

import os
import pathlib
import re
import subprocess
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "detect-macos-need.sh"
PLATFORM_LIST = "tests/e2e/macos-platform-tests.json"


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
            "scripts/ci-diff-base.sh",
            "scripts/smoke-binary.sh",
            "tests/e2e/ci-run-files.sh",
            "tests/e2e/ci-shards.ts",
            "tests/e2e/macos-shard-weights.json",
        ):
            with self.subTest(path=path):
                self.write(path, f"# {path}\n")
                self.commit(path)
                self.assertIn(path, self.assert_needed())
                self.base = self.git("rev-parse", "HEAD")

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
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
        },
        {
            "name": "merge_group",
            "event_name": "merge_group",
            "action": None,
            "label": None,
            "pr_number": None,
            "ref": "refs/heads/gh-readonly-queue/main/pr-42-abc123",
            "run_id": "9009",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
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
                elif ch.isalnum() or ch in "._":
                    j = i + 1
                    while j < len(expr) and (expr[j].isalnum() or expr[j] in "._"):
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
        prefix = f"    {key}:"
        for line in cls._job_lines(lines, job_id):
            if line.startswith(prefix):
                return line[len(prefix) :].strip()
        return None

    def test_a_concurrency_group_isolates_dispatch_from_pull_request_runs(self) -> None:
        lines = self._workflow_lines()
        code = [line for line in lines if line.strip() and not line.lstrip().startswith("#")]
        start = code.index("concurrency:")
        group_line = code[start + 1]
        self.assertTrue(group_line.startswith("  group:"), group_line)
        group_expr = group_line.split(":", 1)[1].strip()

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
        lines = self._workflow_lines()
        code = [line for line in lines if line.strip() and not line.lstrip().startswith("#")]
        start = code.index("concurrency:")
        self.assertEqual("  cancel-in-progress: true", code[start + 2])
        self.assertFalse(code[start + 3].startswith(" "))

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

    def test_f2_every_label_triggered_workflow_runs_only_for_open_pull_requests(self) -> None:
        # A label added to a closed or merged pull request must not start a run.
        workflows = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"
        labeled = re.compile(r"^    types: \[[^\]]*\blabeled\b[^\]]*\]$", re.M)
        checked = []
        for path in sorted(workflows.glob("*.yml")):
            text = path.read_text()
            if not labeled.search(text):
                continue
            lines = text.splitlines()
            jobs_at = lines.index("jobs:")
            job_ids = [m.group(1) for line in lines[jobs_at + 1 :] if (m := re.match(r"^  ([A-Za-z0-9_-]+):$", line))]
            self.assertTrue(job_ids, path.name)
            for job_id in job_ids:
                job_text = "\n".join(self._job_lines(lines, job_id)).split("    steps:", 1)[0]
                with self.subTest(workflow=path.name, job=job_id):
                    self.assertIn("github.event.pull_request.state == 'open'", job_text)
            checked.append(path.name)
        self.assertIn("macos-label.yml", checked)
        self.assertIn("tla-mods.yml", checked)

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
