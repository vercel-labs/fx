"""Tests for scripts/coverage_map.py: the recorded files, the addresses'
source files, and the merge of parts."""

from __future__ import annotations

import io
import json
import os
import pathlib
import shutil
import struct
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr
from unittest import mock

from scripts import coverage_map, select_checks
from scripts.tests.workflow_text import WORKFLOWS, run_script, workflow_job, workflow_step


class RecordedTests(unittest.TestCase):
    def folder(self) -> pathlib.Path:
        return pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_reads_the_written_addresses_of_a_sparse_file(self) -> None:
        folder = self.folder()
        path = folder / "41.cov"
        with open(path, "wb") as file:
            file.truncate(8 * (1 << 20))
            file.seek(8 * 3)
            file.write(struct.pack("<Q", 0x401000))
            file.seek(8 * 900_000)
            file.write(struct.pack("<QQ", 0x402000, 0))
        self.assertEqual(coverage_map.recorded_addresses(path), {0x401000, 0x402000})

    def test_collect_joins_every_process_and_empties_the_folder(self) -> None:
        folder = self.folder()
        (folder / "1.cov").write_bytes(struct.pack("<QQ", 0x10, 0x20))
        (folder / "2.cov").write_bytes(struct.pack("<QQ", 0x20, 0x30))
        (folder / "notes.txt").write_text("kept")
        self.assertEqual(coverage_map.collect(folder), {0x10, 0x20, 0x30})
        self.assertEqual(sorted(path.name for path in folder.iterdir()), ["notes.txt"])


class SourceFileTests(unittest.TestCase):
    def test_every_inlined_frame_under_src_counts_and_harness_files_are_excluded(self) -> None:
        output = "\n".join(
            [
                "0x0000000000401000",
                "/work/fx/src/core/shared/io.zig:12",
                "/work/fx/src/core/session/session.zig:40 (discriminator 2)",
                "/work/fx/src/coverage_test_runner.zig:125",
                "/work/fx/src/coverage_runtime.zig:76",
                "/opt/zig/lib/std/debug.zig:511",
                "0x0000000000402000",
                "??:0",
            ]
        )
        self.assertEqual(
            coverage_map.source_files(output, "/work/fx"),
            {0x401000: {"src/core/shared/io.zig", "src/core/session/session.zig"}, 0x402000: set()},
        )


class CheckTests(unittest.TestCase):
    def test_an_end_to_end_check_runs_its_file_with_bun(self) -> None:
        command, cwd = coverage_map.check_command("e2e:doctor.test.ts")
        self.assertEqual(command, ["bun", "test", "doctor.test.ts"])
        self.assertEqual(cwd, coverage_map.REPO_ROOT / "tests" / "e2e")

    def test_an_unknown_check_is_refused(self) -> None:
        for check in ("tla:mcp", "e2e:../x.test.ts", "e2e:helper.ts"):
            with self.assertRaises(coverage_map.MapError, msg=check):
                coverage_map.check_command(check)


class PlanTests(unittest.TestCase):
    def test_every_file_runs_whole_once(self) -> None:
        manifest = [{"file": "a.test.ts", "weight": 800}, {"file": "b.test.ts", "weight": 900, "parts": 3}, {"file": "c.test.ts", "weight": 100}]
        jobs = coverage_map.plan(manifest, ["a.test.ts", "b.test.ts", "c.test.ts"], 900)
        self.assertEqual(sorted(check for job in jobs for check in job), ["e2e:a.test.ts", "e2e:b.test.ts", "e2e:c.test.ts"])
        self.assertEqual(len(jobs), 2)

    def test_a_file_with_no_run_time_is_an_error(self) -> None:
        with self.assertRaises(coverage_map.MapError):
            coverage_map.plan([], ["new.test.ts"], 900)


class MergeTests(unittest.TestCase):
    def test_parts_join_into_one_map(self) -> None:
        merged = coverage_map.merge(
            [
                {"version": 1, "checks": {"e2e:b.test.ts": ["src/b.zig"]}, "failed": ["e2e:b.test.ts"]},
                {"version": 1, "checks": {"e2e:a.test.ts": ["src/a.zig"]}, "failed": []},
            ]
        )
        self.assertEqual(merged, {"version": 1, "checks": {"e2e:a.test.ts": ["src/a.zig"], "e2e:b.test.ts": ["src/b.zig"]}, "failed": ["e2e:b.test.ts"]})

    def test_a_check_in_two_parts_is_refused(self) -> None:
        part = {"version": 1, "checks": {"e2e:a.test.ts": []}}
        with self.assertRaises(coverage_map.MapError):
            coverage_map.merge([part, part])

    def test_merge_derives_e2e_measured_groups_from_list_and_json_file(self) -> None:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "tests" / "e2e").mkdir(parents=True)
        (root / "tests" / "e2e" / "macos.json").write_text('["a.test.ts", "b.test.ts"]\n', encoding="utf-8")
        groups = [
            select_checks.Group("macos", ("src/m.zig",), (), measure=select_checks.Measure("e2e", "tests/e2e/macos.json")),
            select_checks.Group("pair", ("src/p.zig",), (), measure=select_checks.Measure("e2e", ("a.test.ts",))),
            select_checks.Group("incomplete", ("src/i.zig",), (), measure=select_checks.Measure("e2e", ("a.test.ts", "missing.test.ts"))),
        ]
        parts = [
            {"version": 1, "checks": {"e2e:a.test.ts": ["src/a.zig", "src/shared.zig"]}, "failed": []},
            {"version": 1, "checks": {"e2e:b.test.ts": ["src/b.zig", "src/shared.zig"]}, "failed": []},
        ]
        err = io.StringIO()
        with redirect_stderr(err):
            merged = coverage_map.merge(parts, groups=groups, root=root)
        self.assertEqual(merged["checks"]["group:macos"], ["src/a.zig", "src/b.zig", "src/shared.zig"])
        self.assertEqual(merged["checks"]["group:pair"], ["src/a.zig", "src/shared.zig"])
        # Incomplete e2e group is omitted (fail-closed: treated as unmeasured).
        self.assertNotIn("group:incomplete", merged["checks"])
        self.assertIn("group:incomplete", err.getvalue())


class GroupCoverageTests(unittest.TestCase):
    def test_plan_packs_commands_libfx_and_zig_test_groups_and_skips_e2e_and_unmeasured(self) -> None:
        manifest = [{"file": "a.test.ts", "weight": 400}, {"file": "b.test.ts", "weight": 400}]
        groups = [
            select_checks.Group("tla-agents", ("src/core/agents/",), (), measure=select_checks.Measure("commands", ("bun test ./x",)), seconds=500),
            select_checks.Group("macos", ("src/m.zig",), (), measure=select_checks.Measure("e2e", ("a.test.ts",))),
            select_checks.Group("sdk", ("src/acp/",), (), measure=select_checks.Measure("libfx", ("npm run --prefix sdk test:node-napi",)), seconds=480),
            select_checks.Group("fuzz:x", ("src/x.zig",), (), measure=select_checks.Measure("zig-test", "x")),
            select_checks.Group("tla-hooks", ("src/hooks/",), ()),
        ]
        jobs = coverage_map.plan(manifest, ["a.test.ts", "b.test.ts"], 900, groups)
        flat = sorted(check for job in jobs for check in job)
        self.assertEqual(flat, ["e2e:a.test.ts", "e2e:b.test.ts", "group:fuzz:x", "group:sdk", "group:tla-agents"])

    def test_check_commands_handles_group_commands_and_libfx_and_refuses_others(self) -> None:
        groups = {
            "tla-agents": select_checks.Group("tla-agents", (), (), measure=select_checks.Measure("commands", ("echo one", "echo two"))),
            "sdk": select_checks.Group("sdk", (), (), measure=select_checks.Measure("libfx", ("npm run --prefix sdk test:node-napi",))),
            "macos": select_checks.Group("macos", (), (), measure=select_checks.Measure("e2e", ("a.test.ts",))),
        }
        cmds = coverage_map.check_commands("group:tla-agents", groups, root=pathlib.Path("/repo"))
        self.assertEqual(
            cmds,
            [
                (["bash", "-euo", "pipefail", "-c", "echo one"], pathlib.Path("/repo")),
                (["bash", "-euo", "pipefail", "-c", "echo two"], pathlib.Path("/repo")),
            ],
        )
        sdk_cmds = coverage_map.check_commands("group:sdk", groups, root=pathlib.Path("/repo"))
        self.assertEqual(
            sdk_cmds,
            [(["bash", "-euo", "pipefail", "-c", "npm run --prefix sdk test:node-napi"], pathlib.Path("/repo"))],
        )
        for bad in ("group:macos", "group:unknown", "group:"):
            with self.subTest(bad=bad), self.assertRaises(coverage_map.MapError):
                coverage_map.check_commands(bad, groups)

    def test_run_symbolizes_libfx_groups_against_libfx_binary(self) -> None:
        folder = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        groups = [
            select_checks.Group("tla-x", (), (), measure=select_checks.Measure("commands", ("fx-cmd",))),
            select_checks.Group("sdk", (), (), measure=select_checks.Measure("libfx", ("sdk-cmd",))),
        ]

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[bytes]:
            if argv[-1] == "fx-cmd":
                (folder / "1.cov").write_bytes(struct.pack("<Q", 0x1000))
            else:
                (folder / "2-7f0000.cov").write_bytes(struct.pack("<Q", 0x2000))
            return subprocess.CompletedProcess(argv, 0, b"", b"")

        symbolized: list[tuple[pathlib.Path, set[int]]] = []

        def fake_symbolize(binary: pathlib.Path, addrs: set[int]) -> dict[int, set[str]]:
            symbolized.append((binary, set(addrs)))
            if binary == pathlib.Path("libfx.node"):
                return {0x2000: {"src/acp/server.zig", "src/core/session_manager/session.zig"}}
            return {0x1000: {"src/main.zig"}}

        err = io.StringIO()
        with mock.patch.object(coverage_map.child_process, "run", side_effect=fake_run), mock.patch.object(
            coverage_map, "symbolize", side_effect=fake_symbolize
        ), redirect_stderr(err):
            result = coverage_map.run(
                pathlib.Path("fx"),
                folder,
                ["group:tla-x", "group:sdk"],
                groups=groups,
                libfx_binary=pathlib.Path("libfx.node"),
            )
        self.assertEqual(symbolized, [(pathlib.Path("fx"), {0x1000}), (pathlib.Path("libfx.node"), {0x2000})])
        self.assertEqual(
            result["checks"],
            {
                "group:tla-x": ["src/main.zig"],
                "group:sdk": ["src/acp/server.zig", "src/core/session_manager/session.zig"],
            },
        )
        self.assertEqual(result["failed"], [])

    def test_run_collects_edges_across_all_group_commands_even_on_failure(self) -> None:
        folder = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        groups = [
            select_checks.Group("tla-x", (), (), measure=select_checks.Measure("commands", ("cmd1", "cmd2"))),
        ]
        calls: list[list[str]] = []

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[bytes]:
            calls.append(argv)
            if argv[-1] == "cmd1":
                (folder / "1.cov").write_bytes(struct.pack("<Q", 0x1000))
                return subprocess.CompletedProcess(argv, 1, b"", b"")
            (folder / "2.cov").write_bytes(struct.pack("<Q", 0x2000))
            return subprocess.CompletedProcess(argv, 0, b"", b"")

        def fake_symbolize(_binary: pathlib.Path, addrs: set[int]) -> dict[int, set[str]]:
            return {0x1000: {"src/a.zig"}, 0x2000: {"src/b.zig"}}

        err = io.StringIO()
        with mock.patch.object(coverage_map.child_process, "run", side_effect=fake_run), mock.patch.object(
            coverage_map, "symbolize", side_effect=fake_symbolize
        ), redirect_stderr(err):
            result = coverage_map.run(pathlib.Path("fx"), folder, ["group:tla-x"], groups=groups)
        self.assertEqual(len(calls), 2)
        self.assertEqual(result["checks"], {"group:tla-x": ["src/a.zig", "src/b.zig"]})
        self.assertEqual(result["failed"], ["group:tla-x"])

    def test_zig_test_spec_routes_fx_and_session_manager_and_refuses_unknown(self) -> None:
        groups = {
            "fuzz:url_policy": select_checks.Group("fuzz:url_policy", (), (), measure=select_checks.Measure("zig-test", "url_policy")),
            "fuzz:snapshot_state": select_checks.Group("fuzz:snapshot_state", (), (), measure=select_checks.Measure("zig-test", "snapshot_state")),
            "fuzz:missing": select_checks.Group("fuzz:missing", (), (), measure=select_checks.Measure("zig-test", "missing")),
        }
        targets = {
            "url_policy": ("fx", "url policy test"),
            "snapshot_state": ("session_manager", "snapshot state test"),
        }
        fx_bin, fx_argv = coverage_map.zig_test_spec("group:fuzz:url_policy", groups, targets, pathlib.Path("zig-out/bin/fx"))
        self.assertEqual(fx_bin, pathlib.Path("zig-out/bin/fuzz-coverage-fx"))
        self.assertEqual(fx_argv, ["zig-out/bin/fuzz-coverage-fx", "--test-filter", "url policy test"])

        sm_bin, sm_argv = coverage_map.zig_test_spec("group:fuzz:snapshot_state", groups, targets, pathlib.Path("zig-out/bin/fx"))
        self.assertEqual(sm_bin, pathlib.Path("zig-out/bin/fuzz-coverage-session-manager"))
        self.assertEqual(sm_argv, ["zig-out/bin/fuzz-coverage-session-manager", "--test-filter", "snapshot state test"])

        with self.assertRaises(coverage_map.MapError):
            coverage_map.zig_test_spec("group:fuzz:missing", groups, targets, pathlib.Path("zig-out/bin/fx"))

    def test_run_measures_zig_test_groups_with_isolated_dirs_and_per_binary_symbolize(self) -> None:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        folder = root / "cov"
        folder.mkdir()
        (root / "tests" / "fuzz").mkdir(parents=True)
        (root / "tests" / "fuzz" / "targets.json").write_text(
            '{"targets": ['
            '{"name": "t_fx", "module": "fx", "test": "fx fuzz test", "iterations": 10},'
            '{"name": "t_sm", "module": "session_manager", "test": "sm fuzz test", "iterations": 10}'
            ']}\n',
            encoding="utf-8",
        )
        groups = [
            select_checks.Group("fuzz:t_fx", ("src/a.zig",), (), measure=select_checks.Measure("zig-test", "t_fx")),
            select_checks.Group("fuzz:t_sm", ("src/sm.zig",), (), measure=select_checks.Measure("zig-test", "t_sm")),
        ]
        seen_dirs: set[str] = set()
        symbolized_bins: list[pathlib.Path] = []

        def fake_run(argv: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
            env = kwargs["env"]
            assert isinstance(env, dict)
            cov_dir = pathlib.Path(env["FX_COVERAGE_DIR"])
            seen_dirs.add(str(cov_dir))
            if argv[0].endswith("fuzz-coverage-fx"):
                (cov_dir / "10.cov").write_bytes(struct.pack("<Q", 0x100))
                return subprocess.CompletedProcess(argv, 0, b"", b"")
            (cov_dir / "11.cov").write_bytes(struct.pack("<Q", 0x200))
            return subprocess.CompletedProcess(argv, 1, b"", b"")

        def fake_symbolize(binary: pathlib.Path, addrs: set[int]) -> dict[int, set[str]]:
            symbolized_bins.append(binary)
            if binary.name == "fuzz-coverage-fx":
                return {0x100: {"src/a.zig"}}
            return {0x200: {"src/sm.zig"}}

        err = io.StringIO()
        with mock.patch.object(coverage_map.child_process, "run", side_effect=fake_run), mock.patch.object(
            coverage_map, "symbolize", side_effect=fake_symbolize
        ), redirect_stderr(err):
            result = coverage_map.run(
                pathlib.Path("zig-out/bin/fx"),
                folder,
                ["group:fuzz:t_fx", "group:fuzz:t_sm"],
                groups=groups,
                root=root,
                workers=2,
            )
        self.assertEqual(len(seen_dirs), 2)
        self.assertEqual(sorted(b.name for b in symbolized_bins), ["fuzz-coverage-fx", "fuzz-coverage-session-manager"])
        self.assertEqual(
            result["checks"],
            {"group:fuzz:t_fx": ["src/a.zig"], "group:fuzz:t_sm": ["src/sm.zig"]},
        )
        self.assertEqual(result["failed"], ["group:fuzz:t_sm"])
        self.assertEqual(list(folder.iterdir()), [])


FAKE_GH = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
data = json.loads(pathlib.Path(os.environ["FAKE_GH_DATA"]).read_text(encoding="utf-8"))
args = sys.argv[1:]
if args[:1] == ["api"]:
    path = args[1]
    if path not in data:
        sys.stderr.write(f"unexpected gh api path: {path}\n")
        raise SystemExit(1)
    sys.stdout.write(json.dumps(data[path]))
    raise SystemExit(0)
if args[:2] == ["run", "download"]:
    run_id = args[2]
    dest = pathlib.Path(args[args.index("-D") + 1])
    dest.mkdir(parents=True, exist_ok=True)
    payload = data.get("downloads", {}).get(run_id)
    if payload is None:
        raise SystemExit(1)
    (dest / "coverage-map.json").write_text(json.dumps(payload), encoding="utf-8")
    raise SystemExit(0)
sys.stderr.write(f"unexpected gh args: {args}\n")
raise SystemExit(1)
'''


@unittest.skipIf(shutil.which("jq") is None, "jq is not installed")
class DownloadCoverageMapTests(unittest.TestCase):
    REPO = "vercel-labs/fx"

    def run_download(self, artifacts: list[dict[str, object]], runs: dict[int, dict[str, object]]) -> tuple[subprocess.CompletedProcess[str], pathlib.Path]:
        pr_text = (WORKFLOWS / "pr.yml").read_text(encoding="utf-8")
        step = workflow_step(workflow_job(pr_text, "plan"), "      - name: Download the coverage map\n")
        script = run_script(step, "        ")
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        tools = root / "tools"
        tools.mkdir()
        gh = tools / "gh"
        gh.write_text(FAKE_GH, encoding="utf-8")
        gh.chmod(0o755)
        runner_temp = root / "runner-temp"
        runner_temp.mkdir()
        data: dict[str, object] = {
            f"repos/{self.REPO}/actions/artifacts?name=coverage-map&per_page=30": {"artifacts": artifacts},
            "downloads": {str(run_id): {"version": 1, "from_run": run_id} for run_id in runs},
        }
        for run_id, record in runs.items():
            data[f"repos/{self.REPO}/actions/runs/{run_id}"] = record
        data_path = root / "gh-data.json"
        data_path.write_text(json.dumps(data), encoding="utf-8")
        env = {
            "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
            "GITHUB_REPOSITORY": self.REPO,
            "RUNNER_TEMP": str(runner_temp),
            "FAKE_GH_DATA": str(data_path),
        }
        result = subprocess.run(
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
            env=env, capture_output=True, text=True, timeout=30,
        )
        return result, runner_temp / "map" / "coverage-map.json"

    def artifact(self, run_id: int, *, repo_id: int = 1, head_repo_id: int = 1, branch: str = "main", expired: bool = False) -> dict[str, object]:
        return {
            "name": "coverage-map",
            "expired": expired,
            "workflow_run": {
                "id": run_id,
                "head_branch": branch,
                "repository_id": repo_id,
                "head_repository_id": head_repo_id,
            },
        }

    def run_record(self, run_id: int, **changes: object) -> dict[str, object]:
        record: dict[str, object] = {
            "id": run_id,
            "path": ".github/workflows/nightly.yml",
            "status": "completed",
            "event": "schedule",
            "head_branch": "main",
            "head_repository": {"full_name": self.REPO},
            "repository": {"full_name": self.REPO},
        }
        record.update(changes)
        return record

    def test_fork_pr_and_pull_request_runs_are_never_used(self) -> None:
        cases = {
            "fork repo id mismatch on artifact": (
                [self.artifact(10, repo_id=1, head_repo_id=99)],
                {10: self.run_record(10, head_repository={"full_name": "attacker/fx"})},
            ),
            "fork head_repository on run": (
                [self.artifact(11)],
                {11: self.run_record(11, head_repository={"full_name": "attacker/fx"})},
            ),
            "foreign repository on run": (
                [self.artifact(12)],
                {12: self.run_record(12, repository={"full_name": "attacker/fx"})},
            ),
            "pull_request event on same repo": (
                [self.artifact(13)],
                {13: self.run_record(13, event="pull_request")},
            ),
            "push event on nightly": (
                [self.artifact(14)],
                {14: self.run_record(14, event="push")},
            ),
            "non-main head_branch on run": (
                [self.artifact(15)],
                {15: self.run_record(15, head_branch="feature")},
            ),
            "other workflow path": (
                [self.artifact(16)],
                {16: self.run_record(16, path=".github/workflows/pr.yml")},
            ),
        }
        for name, (artifacts, runs) in cases.items():
            with self.subTest(case=name):
                result, map_file = self.run_download(artifacts, runs)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertFalse(map_file.exists(), f"{name} must not download a coverage map")
                self.assertIn("No coverage map yet", result.stdout)

    def test_trusted_main_nightly_schedule_and_dispatch_runs_are_used_over_forged_newer_ones(self) -> None:
        for event in ("schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                artifacts = [
                    self.artifact(20, repo_id=1, head_repo_id=99),
                    self.artifact(21),
                    self.artifact(22),
                ]
                runs = {
                    20: self.run_record(20, event="pull_request", head_repository={"full_name": "attacker/fx"}),
                    21: self.run_record(21, event="pull_request"),
                    22: self.run_record(22, event=event),
                }
                result, map_file = self.run_download(artifacts, runs)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertTrue(map_file.exists())
                self.assertEqual(22, json.loads(map_file.read_text(encoding="utf-8"))["from_run"])


if __name__ == "__main__":
    unittest.main()
