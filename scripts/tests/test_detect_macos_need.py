from __future__ import annotations

import os
import pathlib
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
            "ignored": False,
        },
        {
            "name": "synchronize",
            "event_name": "pull_request",
            "action": "synchronize",
            "label": None,
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9002",
            "ignored": False,
        },
        {
            "name": "reopened",
            "event_name": "pull_request",
            "action": "reopened",
            "label": None,
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9003",
            "ignored": False,
        },
        {
            "name": "labeled ci:macos",
            "event_name": "pull_request",
            "action": "labeled",
            "label": "ci:macos",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9004",
            "ignored": False,
        },
        {
            "name": "labeled type: bug",
            "event_name": "pull_request",
            "action": "labeled",
            "label": "type: bug",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "run_id": "9005",
            "ignored": True,
        },
        {
            "name": "workflow_dispatch",
            "event_name": "workflow_dispatch",
            "action": None,
            "label": None,
            "pr_number": None,
            "ref": "refs/heads/main",
            "run_id": "9006",
            "ignored": False,
        },
    )

    @staticmethod
    def _eval_gha_value(raw_value: str, case: dict[str, object]) -> object:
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
                    "github.ref": case["ref"],
                    "github.run_id": case["run_id"],
                }
                if name not in mapping:
                    raise AssertionError(f"unsupported identifier {name!r} in {expr!r}")
                return mapping[name]

            def parse_or() -> object:
                left = parse_and()
                while (tok := peek()) == ("OP", "||"):
                    consume()
                    right = parse_and()
                    left = left if truthy(left) else right
                return left

            def parse_and() -> object:
                left = parse_cmp()
                while (tok := peek()) == ("OP", "&&"):
                    consume()
                    right = parse_cmp()
                    left = right if truthy(left) else left
                return left

            def parse_cmp() -> object:
                left = parse_unary()
                while (tok := peek()) in (("OP", "=="), ("OP", "!=")):
                    op = consume()[1]
                    right = parse_unary()
                    eq = left == right
                    left = eq if op == "==" else not eq
                return left

            def parse_unary() -> object:
                if peek() == ("!", "!"):
                    consume()
                    return not truthy(parse_unary())
                return parse_primary()

            def parse_primary() -> object:
                tok = peek()
                if tok is None:
                    raise AssertionError(f"unexpected end of {expr!r}")
                if tok[0] == "(":
                    consume("(")
                    val = parse_or()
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
                            args.append(parse_or())
                            while peek() == (",", ","):
                                consume(",")
                                args.append(parse_or())
                        consume(")")
                        if name == "always":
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

    @staticmethod
    def _workflow_lines() -> list[str]:
        return (REPO_ROOT / ".github" / "workflows" / "macos.yml").read_text(encoding="utf-8").splitlines()

    @staticmethod
    def _job_field(lines: list[str], job_id: str, key: str) -> str | None:
        in_job = False
        prefix = f"    {key}:"
        for line in lines:
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if line == f"  {job_id}:":
                in_job = True
                continue
            if in_job:
                if line.startswith("  ") and not line.startswith("    "):
                    break
                if line.startswith(prefix):
                    return line[len(prefix) :].strip()
        return None

    def test_a_concurrency_group_isolates_ignored_label_events(self) -> None:
        lines = self._workflow_lines()
        code = [line for line in lines if line.strip() and not line.lstrip().startswith("#")]
        start = code.index("concurrency:")
        group_line = code[start + 1]
        self.assertTrue(group_line.startswith("  group:"), group_line)
        group_expr = group_line.split(":", 1)[1].strip()

        seen_ignored_groups: set[str] = set()
        for case in self.CASES:
            with self.subTest(case=case["name"]):
                got = self._eval_gha_value(group_expr, case)
                if case["ignored"]:
                    self.assertNotEqual(f"macos-{case['pr_number'] or case['ref']}", got)
                    self.assertEqual(f"macos-label-{case['run_id']}", got)
                    seen_ignored_groups.add(str(got))
                else:
                    expected = f"macos-{case['pr_number'] or case['ref']}"
                    self.assertEqual(expected, got)

        other_ignored = dict(self.CASES[4], run_id="9999")
        self.assertNotEqual(
            self._eval_gha_value(group_expr, self.CASES[4]),
            self._eval_gha_value(group_expr, other_ignored),
        )
        self.assertEqual(1, len(seen_ignored_groups))

    def test_b_cancel_in_progress_unchanged(self) -> None:
        lines = self._workflow_lines()
        code = [line for line in lines if line.strip() and not line.lstrip().startswith("#")]
        start = code.index("concurrency:")
        self.assertEqual("  cancel-in-progress: ${{ github.event.action != 'labeled' }}", code[start + 2])
        self.assertFalse(code[start + 3].startswith(" "))

    def test_c_detect_job_if_excludes_ignored_label_events(self) -> None:
        lines = self._workflow_lines()
        detect_if = self._job_field(lines, "detect", "if")
        self.assertIsNotNone(detect_if, "detect job must have an if condition")
        assert detect_if is not None

        for case in self.CASES:
            with self.subTest(case=case["name"]):
                self.assertEqual(not bool(case["ignored"]), bool(self._eval_gha_value(detect_if, case)))

    def test_d_summary_job_never_names_ignored_label_run_macos_arm64(self) -> None:
        lines = self._workflow_lines()
        summary_name = self._job_field(lines, "macos", "name")
        summary_if = self._job_field(lines, "macos", "if")
        self.assertIsNotNone(summary_name)
        self.assertIsNotNone(summary_if)
        assert summary_name is not None and summary_if is not None

        for case in self.CASES:
            with self.subTest(case=case["name"]):
                name_val = self._eval_gha_value(summary_name, case)
                if_val = bool(self._eval_gha_value(summary_if, case))
                if case["ignored"]:
                    self.assertNotEqual("macOS arm64", name_val)
                    self.assertFalse(if_val)
                else:
                    self.assertEqual("macOS arm64", name_val)
                    self.assertTrue(if_val)

    def test_e_labeled_event_and_ci_macos_label_check_stay_intact(self) -> None:
        lines = self._workflow_lines()
        self.assertIn("    types: [opened, synchronize, reopened, labeled]", lines)
        requested = [line for line in lines if "MACOS_REQUESTED:" in line]
        self.assertEqual(1, len(requested))
        self.assertIn("ci:macos", requested[0])


if __name__ == "__main__":
    unittest.main()
