"""Unit tests for scripts/split_opt_build.py."""

from __future__ import annotations

import io
import pathlib
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr

from scripts import split_opt_build as sob

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "split_opt_build.py"


class RuleLoadingAndMatchingTests(unittest.TestCase):
    def test_load_rules_ignores_comments_and_blank_lines(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-rules-") as tmp:
            path = pathlib.Path(tmp) / "rules.txt"
            path.write_text(
                "\n"
                "# leading comment\n"
                "  # indented comment\n"
                "  crypto.  \n"
                "!crypto.pcurves.\n"
                "exact:main.main\n"
                "!exact:crypto.slow\n"
                "exact:crypto.pcurves.fast\n"
                "\n",
                encoding="utf-8",
            )
            rules = sob.load_rules(path)

        self.assertEqual(frozenset({"main.main", "crypto.pcurves.fast"}), rules.exact_includes)
        self.assertEqual(("crypto.",), rules.prefix_includes)
        self.assertEqual(frozenset({"crypto.slow"}), rules.exact_excludes)
        self.assertEqual(("crypto.pcurves.",), rules.prefix_excludes)
        self.assertEqual(
            ("crypto.", "exact:main.main", "exact:crypto.pcurves.fast"),
            rules.include_rules,
        )

    def test_load_rules_rejects_empty_patterns(self) -> None:
        for bad in ("!", "exact:", "!exact:"):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    sob.parse_rules([bad])

    def test_match_rules_precedence(self) -> None:
        rules = sob.parse_rules(
            [
                "crypto.",
                "ui.app",
                "!crypto.pcurves.",
                "exact:crypto.pcurves.fast",
                "exact:main.main",
                "!exact:crypto.bad",
                "exact:both.exact",
                "!exact:both.exact",
            ]
        )
        # Prefix match (including exact equality with prefix lacking trailing dot).
        self.assertEqual("crypto.", sob.match_rules("crypto.aes.encrypt", rules))
        self.assertEqual("ui.app", sob.match_rules("ui.app", rules))
        self.assertEqual("ui.app", sob.match_rules("ui.approval_screen.open", rules))
        # Exact match does not match longer symbol names.
        self.assertEqual("exact:main.main", sob.match_rules("main.main", rules))
        self.assertIsNone(sob.match_rules("main.mainC", rules))
        # Wildcard exclusion overrides wildcard include.
        self.assertIsNone(sob.match_rules("crypto.pcurves.p256.add", rules))
        # Exact include overrides wildcard exclusion.
        self.assertEqual(
            "exact:crypto.pcurves.fast",
            sob.match_rules("crypto.pcurves.fast", rules),
        )
        self.assertIsNone(sob.match_rules("crypto.pcurves.fast2", rules))
        # Exact exclusion overrides wildcard include and exact include.
        self.assertIsNone(sob.match_rules("crypto.bad", rules))
        self.assertIsNone(sob.match_rules("both.exact", rules))
        # Unmatched symbol returns None.
        self.assertIsNone(sob.match_rules("other.module.fn", rules))

    def test_checked_in_rule_files(self) -> None:
        hot = sob.load_rules(sob.DEFAULT_HOT_PREFIXES)
        std = sob.load_rules(sob.DEFAULT_STD_NEUTRAL)

        self.assertIsNotNone(sob.match_rules("main.main", hot))
        self.assertIsNotNone(sob.match_rules("main.mainC", hot))
        self.assertIsNotNone(sob.match_rules("main.runNonBenchmark", hot))
        self.assertIsNotNone(sob.match_rules("main.writeStdoutFast", hot))
        self.assertIsNone(sob.match_rules("main", hot))
        self.assertIsNone(sob.match_rules("main.App.loadMcpHost", hot))
        self.assertIsNone(sob.match_rules("core.app.crash_panic.SimplePanic.unwrap", hot))

        self.assertIsNotNone(sob.match_rules("crypto.aes.Aes128.encrypt", hot))
        self.assertIsNone(sob.match_rules("crypto.pcurves.p256.scalar.add", hot))
        self.assertIsNone(sob.match_rules("crypto.Certificate.Bundle.deinit", hot))
        self.assertIsNone(sob.match_rules("crypto.25519.Ed25519.KeyPair.sign", hot))

        self.assertIsNotNone(sob.match_rules("core.config.load", hot))
        self.assertIsNone(sob.match_rules("core.config.settings_catalog.Menu.next", hot))
        self.assertIsNone(sob.match_rules("core.config.model_capabilities.merge", hot))

        self.assertIsNotNone(sob.match_rules("ui.terminal.write", hot))
        self.assertIsNone(sob.match_rules("ui.terminal.theme_monitor.Monitor.poll", hot))

        self.assertIsNotNone(sob.match_rules("core.output.diff.DeferredFullDiff.clone", hot))
        self.assertIsNotNone(sob.match_rules("unicode.utf8ValidateSlice", hot))
        self.assertIsNone(sob.match_rules("ui.app", hot))
        self.assertIsNotNone(sob.match_rules("schema.Fields.parseObject", hot))
        self.assertIsNotNone(sob.match_rules("core.shared.link_rows.RowCellsScan.next", hot))
        self.assertIsNotNone(sob.match_rules("core.agent.presentation.inline_render.parseBareUrl", hot))
        self.assertIsNotNone(sob.match_rules("hash.wyhash.Wyhash.hash", hot))
        self.assertIsNotNone(sob.match_rules("fmt.parseIntWithSign__func_1", hot))
        self.assertIsNotNone(sob.match_rules("fmt.charToDigit", hot))
        self.assertIsNone(sob.match_rules("fmt.charToDigitExtra", hot))
        self.assertIsNotNone(sob.match_rules("sort.pdq.pdq__func_1", hot))
        self.assertIsNotNone(sob.match_rules("heap.ArenaAllocator.alloc", hot))

        self.assertIsNotNone(sob.match_rules("mem.copyForwards", std))
        self.assertIsNotNone(sob.match_rules("array_list.Aligned.append", std))
        self.assertIsNone(sob.match_rules("core.cli.other", std))


class ClassifyFunctionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.hot = sob.parse_rules(["hot.", "mem.hot_override"])
        self.std = sob.parse_rules(["mem.", "Io."])

    def test_hot_std_neutral_and_cold(self) -> None:
        self.assertEqual(sob.CLASS_HOT, sob.classify_function("hot.run", self.hot, self.std))
        self.assertEqual(
            sob.CLASS_HOT, sob.classify_function("mem.hot_override", self.hot, self.std)
        )
        self.assertEqual(
            sob.CLASS_STD_NEUTRAL, sob.classify_function("mem.eql", self.hot, self.std)
        )
        self.assertEqual(sob.CLASS_COLD, sob.classify_function("cold.rare", self.hot, self.std))

    def test_already_cold_never_classified_hot(self) -> None:
        self.assertEqual(
            sob.CLASS_ALREADY_COLD,
            sob.classify_function("hot.panic_path", self.hot, self.std, has_cold=True),
        )
        self.assertEqual(
            sob.CLASS_ALREADY_COLD,
            sob.classify_function("cold.panic_path", self.hot, self.std, has_cold=True),
        )

    def test_llvm_intrinsics_and_special_attributes_skipped(self) -> None:
        hot_llvm = sob.parse_rules(["llvm."])
        self.assertEqual(
            sob.CLASS_SKIP, sob.classify_function("llvm.memcpy.p0.p0.i64", hot_llvm, self.std)
        )
        for attr in ("is_declaration", "has_alwaysinline", "has_optnone", "has_naked"):
            with self.subTest(attr=attr):
                self.assertEqual(
                    sob.CLASS_SKIP,
                    sob.classify_function("hot.run", self.hot, self.std, **{attr: True}),
                )

    def test_noinline_hot_receives_hot_while_cold_and_unmatched_skip(self) -> None:
        self.assertEqual(
            sob.CLASS_HOT,
            sob.classify_function("hot.displayUnitAt", self.hot, self.std, has_noinline=True),
        )
        self.assertEqual(
            sob.CLASS_SKIP,
            sob.classify_function(
                "hot.displayUnitAt", self.hot, self.std, has_noinline=True, has_cold=True
            ),
        )
        self.assertEqual(
            sob.CLASS_SKIP,
            sob.classify_function("mem.helper", self.hot, self.std, has_noinline=True),
        )
        self.assertEqual(
            sob.CLASS_SKIP,
            sob.classify_function("cold.rare", self.hot, self.std, has_noinline=True),
        )


class CliValidationAndArgvTests(unittest.TestCase):
    def test_rejects_cold_machine_outliner_on_non_aarch64(self) -> None:
        for target in ("x86_64-linux", "x86_64-macos"):
            with self.subTest(target=target):
                stderr = io.StringIO()
                with redirect_stderr(stderr), self.assertRaises(SystemExit) as ctx:
                    sob.parse_args(["--target", target, "--cold-machine-outliner"])
                self.assertEqual(2, ctx.exception.code)
                self.assertIn("aarch64", stderr.getvalue())

    def test_subprocess_rejects_cold_machine_outliner_on_x86_64_linux(self) -> None:
        res = subprocess.run(
            [sys.executable, "-B", str(SCRIPT_PATH), "--target", "x86_64-linux", "--cold-machine-outliner"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(2, res.returncode)
        self.assertIn("aarch64", res.stderr)

    def test_accepts_cold_machine_outliner_on_aarch64(self) -> None:
        for target in ("aarch64-macos", "aarch64-linux"):
            with self.subTest(target=target):
                args = sob.parse_args(["--target", target, "--cold-machine-outliner"])
                self.assertTrue(args.cold_machine_outliner)
                self.assertEqual(target, args.target)

    def test_accepts_all_artifacts_including_grep(self) -> None:
        for artifact in ("fx", "file_index", "grep", "ui_activity", "approval_review"):
            with self.subTest(artifact=artifact):
                args = sob.parse_args(["--artifact", artifact])
                self.assertEqual(artifact, args.artifact)

    def test_argv_builders(self) -> None:
        pgso_cmd = sob.build_pgso_ir_argv(
            "zig",
            artifact="grep",
            target="aarch64-macos",
            update_channel="dev",
            ir_prefix=pathlib.Path("/tmp/p"),
            ir_cache=pathlib.Path("/tmp/c"),
        )
        self.assertIn("-Dpgso-artifact=grep", pgso_cmd)
        self.assertIn("-Doptimize=ReleaseSafe", pgso_cmd)
        self.assertIn("-Dupdate-channel=dev", pgso_cmd)

        opt_cmd = sob.build_opt_argv("opt", pathlib.Path("a.bc"), pathlib.Path("b.bc"))
        self.assertEqual(["opt", "-passes=default<O3>,mergefunc,constmerge", "a.bc", "-o", "b.bc"], opt_cmd)
        self.assertNotIn("iroutliner", " ".join(opt_cmd))

        llc_plain = sob.build_llc_argv(
            "llc",
            pathlib.Path("b.bc"),
            pathlib.Path("b.o"),
            triple="aarch64-apple-macosx15.0.0",
            cpu="apple-m1",
            target="aarch64-macos",
            cold_machine_outliner=False,
        )
        self.assertNotIn("-enable-machine-outliner", llc_plain)
        self.assertNotIn("-function-sections", llc_plain)

        llc_out = sob.build_llc_argv(
            "llc",
            pathlib.Path("b.bc"),
            pathlib.Path("b.o"),
            triple="aarch64-apple-macosx15.0.0",
            cpu="apple-m1",
            target="aarch64-macos",
            cold_machine_outliner=True,
        )
        self.assertIn("-enable-machine-outliner", llc_out)
        self.assertIn("-machine-outliner-reruns=1", llc_out)
        self.assertIn("-homogeneous-prolog-epilog", llc_out)

        llc_linux = sob.build_llc_argv(
            "llc",
            pathlib.Path("b.bc"),
            pathlib.Path("b.o"),
            triple="x86_64-unknown-linux-musl",
            cpu="x86-64",
            target="x86_64-linux",
            cold_machine_outliner=False,
        )
        self.assertIn("-function-sections", llc_linux)
        self.assertIn("-data-sections", llc_linux)

        with self.assertRaises(sob.SplitOptError):
            sob.build_llc_argv(
                "llc",
                pathlib.Path("b.bc"),
                pathlib.Path("b.o"),
                triple="x86_64-unknown-linux-musl",
                cpu="x86-64",
                target="x86_64-linux",
                cold_machine_outliner=True,
            )

        ld_cmd = sob.build_macos_ld_argv(
            "/usr/bin/ld",
            arch="arm64",
            min_macos="15.0.0",
            sdk_ver="27.3",
            sdk="/SDK",
            map_path=pathlib.Path("/tmp/fx.link.map"),
            obj_path=pathlib.Path("/tmp/fx.o"),
            compiler_rt=pathlib.Path("/cache/libcompiler_rt.a"),
            output_path=pathlib.Path("/tmp/fx"),
        )
        self.assertLess(ld_cmd.index("/tmp/fx.o"), ld_cmd.index("-lSystem"))
        self.assertLess(ld_cmd.index("-lSystem"), ld_cmd.index("/cache/libcompiler_rt.a"))


if __name__ == "__main__":
    unittest.main()
