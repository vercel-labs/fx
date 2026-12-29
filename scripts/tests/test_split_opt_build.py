"""Unit tests for scripts/split_opt_build.py."""

from __future__ import annotations

import io
import json
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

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
        self.assertIsNotNone(sob.match_rules("crypto.tls.Client.readv", hot))
        self.assertIsNone(sob.match_rules("crypto.tls.Client.init", hot))
        self.assertIsNotNone(sob.match_rules("crypto.tls.Client.initExtra", hot))
        self.assertIsNone(sob.match_rules("crypto.pcurves.p256.scalar.add", hot))
        self.assertIsNone(sob.match_rules("crypto.Certificate.Bundle.deinit", hot))
        self.assertIsNone(sob.match_rules("crypto.25519.Ed25519.KeyPair.sign", hot))
        self.assertIsNone(sob.match_rules("crypto.25519.edwards25519.Fe.mul", hot))
        self.assertIsNone(sob.match_rules("crypto.25519.field.Fe.invert", hot))
        self.assertIn("crypto.25519.", hot.prefix_excludes)
        self.assertNotIn("crypto.25519.Ed25519.KeyPair", hot.prefix_excludes)
        self.assertNotIn("crypto.25519.edwards25519.", hot.prefix_excludes)
        hot_text = sob.DEFAULT_HOT_PREFIXES.read_text(encoding="utf-8")
        self.assertNotIn("crypto.tls.Client.handshake", hot.prefix_excludes)
        self.assertNotIn("crypto.tls.Client.handshake", hot.exact_excludes)
        self.assertNotIn("!crypto.tls.Client.handshake", hot_text)
        for line in hot_text.splitlines():
            stripped = line.strip()
            if stripped and not stripped.startswith("#"):
                self.assertNotIn("__func_", stripped)

        self.assertIsNotNone(sob.match_rules("core.config.load", hot))
        self.assertIsNone(sob.match_rules("core.config.settings_catalog.Menu.next", hot))
        self.assertIsNone(sob.match_rules("core.config.settings_store.save", hot))
        self.assertIsNone(sob.match_rules("core.config.model_capabilities.merge", hot))

        self.assertIsNone(sob.match_rules("core.cli.cli_surface.runNonInteractive", hot))
        self.assertIsNone(sob.match_rules("core.cli.cli_surface.parseLaunchFlags", hot))
        self.assertNotIn("core.cli.cli_surface.runNonInteractive", hot.include_rules)
        self.assertNotIn("core.cli.cli_surface.parseLaunchFlags", hot.include_rules)
        self.assertIsNotNone(sob.match_rules("core.cli.cli_surface.parse", hot))

        self.assertIsNotNone(sob.match_rules("core.indexer.scan", hot))
        self.assertIsNone(sob.match_rules("core.indexer.git_config.load", hot))

        self.assertIsNotNone(sob.match_rules("api.Manager.list", hot))
        self.assertIsNone(sob.match_rules("api.Manager.openFork", hot))
        self.assertIsNone(sob.match_rules("api.Manager.openResume", hot))
        self.assertIsNone(sob.match_rules("api.Manager.open", hot))
        self.assertIsNotNone(sob.match_rules("fold.decodeState", hot))
        self.assertIsNone(sob.match_rules("fold.encodeState", hot))

        self.assertIsNotNone(sob.match_rules("ui.footer.approval_ui.render", hot))
        self.assertIsNotNone(sob.match_rules("core.shared.theme.resolve", hot))
        self.assertIsNotNone(sob.match_rules("approval_review.run", hot))
        self.assertIsNotNone(sob.match_rules("ui.render_engine.transcript_blocks.build", hot))
        self.assertIsNotNone(
            sob.match_rules("ui.render_engine.transcript_blocks.renderSemanticNoticeForPresentationInterruptible", hot)
        )
        self.assertIsNotNone(
            sob.match_rules("ui.render_engine.transcript_blocks.appendLinkedNoticeText", hot)
        )
        self.assertIsNotNone(sob.match_rules("ui.transcript.tool_group_projection.fillProjection", hot))
        self.assertIsNone(sob.match_rules("ui.transcript.tool_group_projection.writeGroupBlock", hot))
        self.assertIsNotNone(sob.match_rules("core.shared.text_utils.encodeTerminalSafe", hot))
        self.assertIsNotNone(sob.match_rules("core.shared.text_utils.IncrementalTerminalSafeEncoder.append", hot))
        self.assertIsNone(sob.match_rules("core.shared.text_utils.matchesPasswordOrCookie", hot))
        self.assertIsNone(sob.match_rules("core.shared.text_utils.maskToolSecrets", hot))
        self.assertIsNotNone(sob.match_rules("session.loadFolded", hot))
        self.assertIsNone(sob.match_rules("session.openForkWithChildren", hot))
        for shadowed in (
            "core.app.app_entry_runtime.",
            "session.",
            "core.shared.zstd_decompress.",
        ):
            self.assertNotIn(shadowed, hot.include_rules)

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

        rodata_text = sob.DEFAULT_RODATA_EXCLUDE_PREFIXES.read_text(encoding="utf-8")
        rodata = sob.load_rules(sob.DEFAULT_RODATA_EXCLUDE_PREFIXES)
        for line in rodata_text.splitlines():
            stripped = line.strip()
            if stripped and not stripped.startswith("#"):
                self.assertNotIn("__func_", stripped)
        for sym in (
            "main.rawEnvValue__func_0",
            "main.needsFullEntryConfig",
            "main.writeTopLevelHelpFast",
            "core.mcp_host.owner.isModeRaw",
            "core.terminal.native_session.isControlModeRaw",
            "core.terminal.native_session.isLauncherModeRaw",
            "core.app.app_control_runtime.protectBeforeStart",
            "core.cli.cli_surface.argsAfterGlobalLaunchArgs",
            "core.cli.cli_flags.Parser.next",
            "core.slash_commands.command_specs.renderTopLevelHelpWithStyle",
            "core.upgrade.upgrade_helpers.isCheckModeRaw",
            "core.cli.cli_surface.runNonInteractiveWithDeps",
            "core.shared.profile_paths.rootName",
            "core.session.session_adapter.Store.checkedHome",
            "core.session.session_adapter.Store.open",
            "core.session.session_adapter.Store.openFromEnv",
            "core.session.session_adapter.readV1Roots",
            "core.session.session_adapter.listPage",
            "core.session.session_store.Store.readOnlyCandidateInDir",
            "core.session.session_discovery.classifyReadOnlyCandidateWithCancellation",
            "core.session.session_log.isConversationMetadata",
            "core.session.session_log.decodeConversationMetadata",
            "core.shared.debug_trace.configureFromEnv",
            "core.shared.process_group.spawnUnreported",
            "main.needsEarlyThreadedIo",
            "main.topLevelHelpColumns",
            "core.cli.cli_surface.parseInteractiveLaunch",
            "multi_array_list.MultiArrayList(u8).ensureTotalCapacity",
            "core.session.session_log.readManagedFileAlloc",
            "core.session.session_authority.loadClassifiedAuthorityMarker",
            "core.shared.io.handlePathAlloc",
            "core.shared.io.dirRealpathAlloc",
            "core.auth.store.placeOf",
            "core.hosts.native_secret_store.keyPlace",
        ):
            with self.subTest(rodata_sym=sym):
                self.assertIsNotNone(sob.match_rules(sym, rodata))
        self.assertIsNone(sob.match_rules("core.app.crash_panic.unwrap", rodata))

    def test_checked_in_tier_c_hot_exclusions(self) -> None:
        hot = sob.load_rules(sob.DEFAULT_HOT_PREFIXES)
        for excluded in (
            "ui.transcript.shimmer_runtime.x",
            "core.config.model_provider.parse",
            "core.shared.text_utils.readShellWord",
        ):
            with self.subTest(excluded=excluded):
                self.assertIsNone(sob.match_rules(excluded, hot))
        for kept_hot in (
            "schema.bodyOf",
            "fold.decodeSnapshotState",
            "core.config.config_runtime.parseStartupStatusObject",
            "core.shared.text_utils.cutShortSecretStart",
            "core.shared.text_utils.matchesInlineKey",
            "core.shared.text_utils.matchesAwsAccessKey",
            "core.shared.text_utils.sensitiveAssignmentFrom",
        ):
            with self.subTest(kept_hot=kept_hot):
                self.assertIsNotNone(sob.match_rules(kept_hot, hot))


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
        self.assertEqual(
            sob.CLASS_ALREADY_COLD,
            sob.classify_function("mem.cold_helper", self.hot, self.std, has_cold=True),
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

    def test_noinline_classification_follows_rules_unless_already_cold(self) -> None:
        self.assertEqual(
            sob.CLASS_HOT,
            sob.classify_function("hot.displayUnitAt", self.hot, self.std, has_noinline=True),
        )
        self.assertEqual(
            sob.CLASS_STD_NEUTRAL,
            sob.classify_function("mem.helper", self.hot, self.std, has_noinline=True),
        )
        self.assertEqual(
            sob.CLASS_COLD,
            sob.classify_function("cold.rare", self.hot, self.std, has_noinline=True),
        )
        for name in ("hot.displayUnitAt", "mem.helper", "cold.rare"):
            with self.subTest(name=name):
                self.assertEqual(
                    sob.CLASS_SKIP,
                    sob.classify_function(
                        name, self.hot, self.std, has_noinline=True, has_cold=True
                    ),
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

    def test_outliner_suffix_defaults_and_overrides(self) -> None:
        self.assertTrue(sob.parse_args([]).outliner_suffix)
        for target in ("aarch64-macos", "aarch64-linux"):
            with self.subTest(default_target=target):
                self.assertTrue(sob.parse_args(["--target", target]).outliner_suffix)
            with self.subTest(disabled_target=target):
                self.assertFalse(
                    sob.parse_args(["--target", target, "--no-outliner-suffix"]).outliner_suffix
                )
            with self.subTest(enabled_target=target):
                self.assertTrue(
                    sob.parse_args(["--target", target, "--outliner-suffix"]).outliner_suffix
                )
        for target in ("x86_64-linux", "x86_64-macos"):
            with self.subTest(default_target=target):
                self.assertFalse(sob.parse_args(["--target", target]).outliner_suffix)
            with self.subTest(disabled_target=target):
                self.assertFalse(
                    sob.parse_args(["--target", target, "--no-outliner-suffix"]).outliner_suffix
                )
        combo = sob.parse_args(
            ["--target", "aarch64-macos", "--outliner-suffix", "--no-cold-machine-outliner"]
        )
        self.assertTrue(combo.outliner_suffix)
        self.assertFalse(combo.cold_machine_outliner)

    def test_rejects_outliner_suffix_on_non_aarch64(self) -> None:
        for target in ("x86_64-linux", "x86_64-macos"):
            with self.subTest(target=target):
                stderr = io.StringIO()
                with redirect_stderr(stderr), self.assertRaises(SystemExit) as ctx:
                    sob.parse_args(["--target", target, "--outliner-suffix"])
                self.assertEqual(2, ctx.exception.code)
                self.assertIn("aarch64", stderr.getvalue())

        res = subprocess.run(
            [sys.executable, "-B", str(SCRIPT_PATH), "--target", "x86_64-linux", "--outliner-suffix"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(2, res.returncode)
        self.assertIn("aarch64", res.stderr)

    def test_cold_machine_outliner_defaults_and_opt_out(self) -> None:
        for target in ("aarch64-macos", "aarch64-linux"):
            with self.subTest(default_target=target):
                self.assertTrue(sob.parse_args(["--target", target]).cold_machine_outliner)
            with self.subTest(disabled_target=target):
                self.assertFalse(
                    sob.parse_args(["--target", target, "--no-cold-machine-outliner"]).cold_machine_outliner
                )
        for target in ("x86_64-linux", "x86_64-macos"):
            with self.subTest(default_target=target):
                self.assertFalse(sob.parse_args(["--target", target]).cold_machine_outliner)
            with self.subTest(disabled_target=target):
                self.assertFalse(
                    sob.parse_args(["--target", target, "--no-cold-machine-outliner"]).cold_machine_outliner
                )

    def test_data_size_pass_flags_defaults_and_overrides(self) -> None:
        defaults = sob.parse_args([])
        self.assertTrue(defaults.cold_machine_outliner)
        self.assertTrue(defaults.outliner_suffix)
        self.assertTrue(defaults.data_size_passes)
        self.assertFalse(defaults.no_compact_error_names)
        self.assertTrue(defaults.compress_cold_rodata)
        self.assertIsNone(defaults.rodata_exclude_functions)
        self.assertEqual(sob.DEFAULT_RODATA_EXCLUDE_PREFIXES, defaults.rodata_exclude_prefixes)

        disabled = sob.parse_args(["--no-data-size-passes"])
        self.assertFalse(disabled.data_size_passes)
        self.assertTrue(sob.parse_args(["--data-size-passes"]).data_size_passes)

        self.assertFalse(sob.parse_args(["--no-compress-cold-rodata"]).compress_cold_rodata)

        fast = sob.parse_args(["--no-compact-error-names"])
        self.assertTrue(fast.no_compact_error_names)

        ccr = sob.parse_args(
            [
                "--compress-cold-rodata",
                "--rodata-exclude-functions",
                "ex.txt",
                "--rodata-exclude-prefixes",
                "pref.txt",
            ]
        )
        self.assertTrue(ccr.compress_cold_rodata)
        self.assertEqual(pathlib.Path("ex.txt"), ccr.rodata_exclude_functions)
        self.assertEqual(pathlib.Path("pref.txt"), ccr.rodata_exclude_prefixes)

    def test_cold_frame_guard_and_cool_cold_std_flags(self) -> None:
        defaults = sob.parse_args([])
        self.assertTrue(defaults.cold_frame_guard)
        self.assertEqual(2048, defaults.cold_frame_max_alloca)
        self.assertEqual(400, defaults.cold_frame_max_insns)
        self.assertTrue(defaults.cool_cold_std)

        disabled = sob.parse_args(["--no-cold-frame-guard", "--no-cool-cold-std"])
        self.assertFalse(disabled.cold_frame_guard)
        self.assertFalse(disabled.cool_cold_std)

        custom = sob.parse_args(
            [
                "--cold-frame-guard",
                "--cold-frame-max-alloca",
                "1024",
                "--cold-frame-max-insns",
                "200",
                "--cool-cold-std",
            ]
        )
        self.assertTrue(custom.cold_frame_guard)
        self.assertEqual(1024, custom.cold_frame_max_alloca)
        self.assertEqual(200, custom.cold_frame_max_insns)
        self.assertTrue(custom.cool_cold_std)

        for bad in (["--cold-frame-max-alloca", "0"], ["--cold-frame-max-insns", "-1"]):
            with self.subTest(bad=bad):
                with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
                    sob.parse_args(bad)
                self.assertEqual(2, ctx.exception.code)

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
        self.assertIn("-aarch64-min-jump-table-entries=10", llc_plain)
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
        self.assertIn("-aarch64-min-jump-table-entries=10", llc_out)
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
        self.assertNotIn("-aarch64-min-jump-table-entries=10", llc_linux)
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

    def test_outliner_suffix_argv_builders(self) -> None:
        dis_cmd = sob.build_llvm_dis_argv(
            "/llvm/bin/llvm-dis", pathlib.Path("b.bc"), pathlib.Path("b.ll")
        )
        self.assertEqual(["/llvm/bin/llvm-dis", "b.bc", "-o", "b.ll"], dis_cmd)

        llc_asm = sob.build_llc_argv(
            "/llvm/bin/llc",
            pathlib.Path("b.bc"),
            pathlib.Path("b.s"),
            triple="aarch64-apple-macosx15.0.0",
            cpu="apple-m1",
            target="aarch64-macos",
            cold_machine_outliner=True,
            filetype="asm",
        )
        self.assertEqual(
            [
                "/llvm/bin/llc",
                "-filetype=asm",
                "-O=3",
                "-mtriple=aarch64-apple-macosx15.0.0",
                "-mcpu=apple-m1",
                *sob.AARCH64_CODEGEN_FLAGS,
                *sob.AARCH64_OUTLINER_FLAGS,
                "b.bc",
                "-o",
                "b.s",
            ],
            llc_asm,
        )

        llc_asm_no_mo = sob.build_llc_argv(
            "/llvm/bin/llc",
            pathlib.Path("b.bc"),
            pathlib.Path("b.s"),
            triple="aarch64-unknown-linux-musl",
            cpu="generic",
            target="aarch64-linux",
            cold_machine_outliner=False,
            filetype="asm",
        )
        self.assertEqual("-filetype=asm", llc_asm_no_mo[1])
        self.assertIn("-aarch64-min-jump-table-entries=10", llc_asm_no_mo)
        self.assertNotIn("-enable-machine-outliner", llc_asm_no_mo)
        self.assertIn("-function-sections", llc_asm_no_mo)
        self.assertIn("-data-sections", llc_asm_no_mo)

        with self.assertRaises(sob.SplitOptError):
            sob.build_llc_argv(
                "/llvm/bin/llc",
                pathlib.Path("b.bc"),
                pathlib.Path("b.out"),
                triple="aarch64-apple-macosx15.0.0",
                cpu="apple-m1",
                target="aarch64-macos",
                filetype="null",
            )

        mc_cmd = sob.build_llvm_mc_argv(
            "/llvm/bin/llvm-mc",
            pathlib.Path("b.opt.s"),
            pathlib.Path("b.o"),
            triple="aarch64-apple-macosx15.0.0",
            cpu="apple-m1",
        )
        self.assertEqual(
            [
                "/llvm/bin/llvm-mc",
                "-triple=aarch64-apple-macosx15.0.0",
                "-mcpu=apple-m1",
                "-filetype=obj",
                "b.opt.s",
                "-o",
                "b.o",
            ],
            mc_cmd,
        )

        for no_cpu in (None, ""):
            with self.subTest(cpu=no_cpu):
                mc_plain = sob.build_llvm_mc_argv(
                    "/llvm/bin/llvm-mc",
                    pathlib.Path("b.opt.s"),
                    pathlib.Path("b.o"),
                    triple="aarch64-unknown-linux-musl",
                    cpu=no_cpu,
                )
                self.assertEqual(
                    [
                        "/llvm/bin/llvm-mc",
                        "-triple=aarch64-unknown-linux-musl",
                        "-filetype=obj",
                        "b.opt.s",
                        "-o",
                        "b.o",
                    ],
                    mc_plain,
                )


class _FakeFunction:
    def __init__(
        self,
        name: str,
        *,
        is_decl: bool = False,
        attrs: set[str] | None = None,
        linkage: int = sob.LLVM_LINKAGE_PRIVATE,
        insns: list[tuple[int, int, int | None]] | None = None,
        uses: list[object] | None = None,
    ) -> None:
        self.name = name
        self.is_decl = is_decl
        self.attrs: set[str] = set(attrs or ())
        self.linkage = linkage
        # Each insn entry: (opcode, abi_size_bytes, array_count_or_none_for_dynamic).
        self.insns: list[tuple[int, int, int | None]] = list(insns or ())
        self.uses: list[object] = list(uses or ())


class _FakeUser:
    def __init__(
        self,
        kind: str,
        *,
        caller_idx: int = 0,
        callee_idx: int = 0,
    ) -> None:
        self.kind = kind  # "call", "invoke", "callbr", "other"
        self.caller_idx = caller_idx
        self.callee_idx = callee_idx


class _FakeLibLlvm:
    def __init__(self, functions: list[_FakeFunction]) -> None:
        self.functions = functions
        self.kind_by_name = {
            "minsize": 1,
            "optsize": 2,
            "cold": 3,
            "noinline": 4,
            "alwaysinline": 5,
            "optnone": 6,
            "naked": 7,
        }
        self.name_by_kind = {v: k for k, v in self.kind_by_name.items()}
        self.disposed = False

    def LLVMGetTarget(self, _mod: object) -> bytes:
        return b"aarch64-apple-macosx15.0.0"

    def LLVMGetModuleDataLayout(self, _mod: object) -> int:
        return 1

    def LLVMGetEnumAttributeKindForName(self, name: bytes, _length: int) -> int:
        return self.kind_by_name.get(name.decode("ascii"), 0)

    def LLVMCreateEnumAttribute(self, _ctx: object, kind: int, _val: int) -> str:
        return self.name_by_kind[kind]

    def LLVMCreateStringAttribute(
        self, _ctx: object, key: bytes, _klen: int, _val: bytes, _vlen: int
    ) -> str:
        return key.decode("ascii")

    def LLVMRemoveStringAttributeAtIndex(
        self, fn: int, _idx: int, key: bytes, _klen: int
    ) -> None:
        self.functions[fn - 1].attrs.discard(key.decode("ascii"))

    def LLVMGetFirstFunction(self, _mod: object) -> int:
        return 1 if self.functions else 0

    def LLVMGetNextFunction(self, fn: int) -> int:
        return fn + 1 if fn < len(self.functions) else 0

    def LLVMIsDeclaration(self, fn: int) -> int:
        return 1 if self.functions[fn - 1].is_decl else 0

    def LLVMGetLinkage(self, fn: int) -> int:
        return self.functions[fn - 1].linkage

    def LLVMGetEnumAttributeAtIndex(self, fn: int, _idx: int, kind: int) -> int:
        return 1 if self.name_by_kind[kind] in self.functions[fn - 1].attrs else 0

    def LLVMAddAttributeAtIndex(self, fn: int, _idx: int, attr: str) -> None:
        self.functions[fn - 1].attrs.add(attr)

    def LLVMGetFirstBasicBlock(self, fn: int) -> int:
        return fn if self.functions[fn - 1].insns else 0

    def LLVMGetNextBasicBlock(self, _bb: int) -> int:
        return 0

    def LLVMGetFirstInstruction(self, bb: int) -> tuple[int, int] | None:
        return (bb, 0) if self.functions[bb - 1].insns else None

    def LLVMGetNextInstruction(self, inst: tuple[int, int]) -> tuple[int, int] | None:
        fn_idx, pos = inst
        nxt = pos + 1
        return (fn_idx, nxt) if nxt < len(self.functions[fn_idx - 1].insns) else None

    def LLVMGetInstructionOpcode(self, inst: tuple[int, int]) -> int:
        fn_idx, pos = inst
        return self.functions[fn_idx - 1].insns[pos][0]

    def LLVMGetAllocatedType(self, inst: tuple[int, int]) -> tuple[str, int]:
        fn_idx, pos = inst
        return ("ty", self.functions[fn_idx - 1].insns[pos][1])

    def LLVMTypeIsSized(self, _ty: tuple[str, int]) -> int:
        return 1

    def LLVMABISizeOfType(self, _dl: int, ty: tuple[str, int]) -> int:
        return ty[1]

    def LLVMGetNumOperands(self, inst: tuple[int, int]) -> int:
        return 1 if self.LLVMGetInstructionOpcode(inst) == sob.LLVM_OPCODE_ALLOCA else 0

    def LLVMGetOperand(self, inst: tuple[int, int], _idx: int) -> tuple[str, int | None]:
        fn_idx, pos = inst
        return ("cnt", self.functions[fn_idx - 1].insns[pos][2])

    def LLVMIsAConstantInt(self, val: tuple[str, int | None]) -> int:
        return 1 if val[1] is not None else 0

    def LLVMTypeOf(self, _val: tuple[str, int | None]) -> str:
        return "i64"

    def LLVMGetIntTypeWidth(self, _ty: str) -> int:
        return 64

    def LLVMConstIntGetZExtValue(self, val: tuple[str, int | None]) -> int:
        assert val[1] is not None
        return val[1]

    def LLVMGetFirstUse(self, fn: int) -> tuple[int, int] | None:
        return (fn, 0) if self.functions[fn - 1].uses else None

    def LLVMGetNextUse(self, use: tuple[int, int]) -> tuple[int, int] | None:
        fn_idx, pos = use
        nxt = pos + 1
        return (fn_idx, nxt) if nxt < len(self.functions[fn_idx - 1].uses) else None

    def LLVMGetUser(self, use: tuple[int, int]) -> object:
        fn_idx, pos = use
        return self.functions[fn_idx - 1].uses[pos]

    def LLVMIsACallInst(self, user: object) -> int:
        return 1 if isinstance(user, _FakeUser) and user.kind == "call" else 0

    def LLVMIsAInvokeInst(self, user: object) -> int:
        return 1 if isinstance(user, _FakeUser) and user.kind == "invoke" else 0

    def LLVMIsACallBrInst(self, user: object) -> int:
        return 1 if isinstance(user, _FakeUser) and user.kind == "callbr" else 0

    def LLVMGetCalledValue(self, user: _FakeUser) -> int:
        return user.callee_idx

    def LLVMGetInstructionParent(self, user: _FakeUser) -> int:
        return user.caller_idx

    def LLVMGetBasicBlockParent(self, bb: int) -> int:
        return bb

    def LLVMWriteBitcodeToFile(self, _mod: object, path: bytes) -> int:
        pathlib.Path(path.decode("utf-8")).write_bytes(sob.BITCODE_MAGIC + b"ok")
        return 0

    def LLVMDisposeModule(self, _mod: object) -> None:
        self.disposed = True

    def LLVMContextDispose(self, _ctx: object) -> None:
        pass


class AnnotateBitcodeTests(unittest.TestCase):
    def _run_annotate(self, cold_mode: str) -> tuple[dict[str, set[str]], dict[str, object]]:
        hot = sob.parse_rules(["hot."])
        std = sob.parse_rules(["mem."])
        funcs = [
            _FakeFunction("ext.decl", is_decl=True),
            _FakeFunction("hot.run"),
            _FakeFunction("hot.noinline_fn", attrs={"noinline"}),
            _FakeFunction("hot.already_cold", attrs={"cold"}),
            _FakeFunction("mem.eql"),
            _FakeFunction("mem.noinline_helper", attrs={"noinline"}),
            _FakeFunction("mem.already_cold", attrs={"cold"}),
            _FakeFunction("cold.rare"),
            _FakeFunction("cold.noinline_fn", attrs={"noinline"}),
            _FakeFunction("cold.cold_noinline", attrs={"noinline", "cold"}),
            _FakeFunction("cold.alwaysinline_fn", attrs={"alwaysinline"}),
            _FakeFunction("cold.optnone_fn", attrs={"optnone"}),
            _FakeFunction("cold.naked_fn", attrs={"naked"}),
            _FakeFunction("cold.already_cold", attrs={"cold"}),
        ]
        lib = _FakeLibLlvm(funcs)
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-ann-") as tmp:
            work = pathlib.Path(tmp)
            in_bc = work / "in.bc"
            out_bc = work / "out.bc"
            in_bc.write_bytes(sob.BITCODE_MAGIC)
            with (
                mock.patch.object(sob, "_load_extended_libllvm", return_value=lib),
                mock.patch.object(sob, "_load_module", return_value=(object(), object())),
                mock.patch.object(sob, "_value_name", side_effect=lambda _l, fn: funcs[fn - 1].name),
            ):
                stats = sob.annotate_bitcode(
                    in_bc,
                    out_bc,
                    hot,
                    std,
                    libllvm_path=work / "libLLVM.dylib",
                    cold_mode=cold_mode,
                )
            self.assertTrue(out_bc.is_file())
        self.assertTrue(lib.disposed)
        return {fn.name: fn.attrs for fn in funcs}, stats

    def test_annotate_oz_tags_std_neutral_nooutline_and_cold_noinline_minsize(self) -> None:
        attrs, stats = self._run_annotate("oz")
        self.assertEqual({"nooutline"}, attrs["hot.run"])
        self.assertEqual({"noinline", "nooutline"}, attrs["hot.noinline_fn"])
        self.assertEqual({"cold"}, attrs["hot.already_cold"])
        self.assertEqual({"nooutline"}, attrs["mem.eql"])
        self.assertEqual({"noinline", "nooutline"}, attrs["mem.noinline_helper"])
        self.assertEqual({"cold", "minsize"}, attrs["mem.already_cold"])
        self.assertEqual({"minsize", "cold"}, attrs["cold.rare"])
        self.assertEqual({"noinline", "minsize", "cold"}, attrs["cold.noinline_fn"])
        self.assertEqual({"noinline", "cold"}, attrs["cold.cold_noinline"])
        self.assertEqual({"alwaysinline"}, attrs["cold.alwaysinline_fn"])
        self.assertEqual({"optnone"}, attrs["cold.optnone_fn"])
        self.assertEqual({"naked"}, attrs["cold.naked_fn"])
        self.assertEqual({"cold", "minsize"}, attrs["cold.already_cold"])
        self.assertEqual(set(), attrs["ext.decl"])

        self.assertEqual(1, stats["cold_noinline"])
        self.assertEqual(1, stats["hot_noinline"])
        self.assertEqual(1, stats["std_neutral_noinline"])
        self.assertEqual(4, stats["tagged_nooutline"])
        self.assertEqual(2, stats["tagged_minsize_cold"])
        self.assertEqual(1, stats["skipped_noinline"])
        self.assertEqual(3, stats["skipped_special"])

    def test_annotate_os_tags_cold_noinline_optsize_and_preserves_noinline(self) -> None:
        attrs, stats = self._run_annotate("os")
        self.assertEqual({"nooutline"}, attrs["mem.eql"])
        self.assertEqual({"noinline", "optsize"}, attrs["cold.noinline_fn"])
        self.assertEqual({"optsize"}, attrs["cold.rare"])
        self.assertEqual({"cold", "optsize"}, attrs["cold.already_cold"])
        self.assertEqual(1, stats["cold_noinline"])
        self.assertEqual(2, stats["tagged_optsize"])
        self.assertEqual(0, stats["tagged_minsize_cold"])


class DataSizePipelineTests(unittest.TestCase):
    def test_plan_default_fx_order_and_flags(self) -> None:
        work = pathlib.Path("work-dir")
        in_bc = work / "fx.opt.bc"
        steps = sob.plan_data_size_passes(
            in_bc,
            work,
            artifact="fx",
            opt_path=pathlib.Path("/llvm/bin/opt"),
            libllvm_path=pathlib.Path("/llvm/lib/libLLVM.dylib"),
            cold_machine_outliner=True,
            python="/usr/bin/python3",
        )
        names = [name for name, _argv, _out in steps]
        self.assertEqual(
            [
                "sparse-constants",
                "overlay-constants",
                "zero-fill-globals",
                "compact-error-names",
                "tail-merge-strings",
                "cold-memops",
                "merge-similar-cold",
                "compress-cold-rodata",
                "overlay-pointer-constants",
                "cold-frame-pointer",
                "opt-globaldce",
                "zeroext-i16",
            ],
            names,
        )
        # Verify exact module invocation, libllvm flag, and chained work_dir outputs.
        prev = in_bc
        for name, argv, out_bc in steps:
            self.assertEqual(work, out_bc.parent)
            if name == "opt-globaldce":
                self.assertEqual(
                    ["/llvm/bin/opt", "-passes=globaldce", str(prev), "-o", str(out_bc)],
                    argv,
                )
            elif name == "merge-similar-cold":
                self.assertEqual(
                    [
                        "/usr/bin/python3",
                        "-m",
                        "scripts.pgso.ir_merge_similar",
                        "--libllvm",
                        "/llvm/lib/libLLVM.dylib",
                        str(prev),
                        str(out_bc),
                    ],
                    argv,
                )
            elif name == "cold-frame-pointer":
                self.assertEqual(
                    [
                        "/usr/bin/python3",
                        "-m",
                        "scripts.pgso.ir_size",
                        "--libllvm",
                        "/llvm/lib/libLLVM.dylib",
                        "--mode",
                        "non-leaf",
                        "cold-frame-pointer",
                        str(prev),
                        str(out_bc),
                    ],
                    argv,
                )
            else:
                self.assertEqual(
                    [
                        "/usr/bin/python3",
                        "-m",
                        "scripts.pgso.ir_size",
                        "--libllvm",
                        "/llvm/lib/libLLVM.dylib",
                        name,
                        str(prev),
                        str(out_bc),
                    ],
                    argv,
                )
            prev = out_bc

    def test_plan_compress_cold_rodata_and_optional_skips(self) -> None:
        work = pathlib.Path("work-dir")
        in_bc = work / "fx.opt.bc"
        excl = pathlib.Path("excludes.txt")
        with_ccr = sob.plan_data_size_passes(
            in_bc,
            work,
            artifact="fx",
            opt_path="opt",
            libllvm_path="libLLVM.dylib",
            cold_machine_outliner=False,
            compact_error_names=False,
            compress_cold_rodata=True,
            rodata_exclude_functions=excl,
        )
        names = [name for name, _argv, _out in with_ccr]
        self.assertNotIn("compact-error-names", names)
        self.assertNotIn("cold-frame-pointer", names)
        self.assertIn("compress-cold-rodata", names)
        self.assertLess(names.index("merge-similar-cold"), names.index("compress-cold-rodata"))
        self.assertLess(names.index("compress-cold-rodata"), names.index("overlay-pointer-constants"))
        ccr_argv = dict((name, argv) for name, argv, _out in with_ccr)["compress-cold-rodata"]
        idx = ccr_argv.index("--exclude-functions")
        self.assertEqual(str(excl), ccr_argv[idx + 1])

        without_ccr = [
            name
            for name, _argv, _out in sob.plan_data_size_passes(
                in_bc,
                work,
                artifact="fx",
                opt_path="opt",
                libllvm_path="libLLVM.dylib",
                cold_machine_outliner=True,
                compress_cold_rodata=False,
            )
        ]
        self.assertNotIn("compress-cold-rodata", without_ccr)

        for bench in ("file_index", "grep", "ui_activity", "approval_review"):
            with self.subTest(artifact=bench):
                bench_names = [
                    name
                    for name, _argv, _out in sob.plan_data_size_passes(
                        work / f"{bench}.opt.bc",
                        work,
                        artifact=bench,
                        opt_path="opt",
                        libllvm_path="libLLVM.dylib",
                        cold_machine_outliner=True,
                        compact_error_names=True,
                        compress_cold_rodata=True,
                    )
                ]
                self.assertNotIn("compact-error-names", bench_names)
                self.assertNotIn("compress-cold-rodata", bench_names)
                self.assertIn("cold-frame-pointer", bench_names)

    def test_run_data_size_passes_uses_scratch_env_and_records_sizes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-passes-") as tmp:
            work = pathlib.Path(tmp) / "work"
            work.mkdir()
            in_bc = work / "fx.opt.bc"
            in_bc.write_bytes(b"in-bitcode")
            calls: list[tuple[list[str], object, dict[str, str] | None]] = []

            def fake_run(cmd, *, timeout_s, cwd=None, env=None, **_kwargs):
                self.assertGreater(timeout_s, 0)
                calls.append((list(cmd), cwd, env))
                out_bc = pathlib.Path(cmd[-1])
                out_bc.write_bytes(b"x" * (100 + len(calls)))
                payload = "" if "-passes=globaldce" in cmd else json.dumps({"ok": len(calls)}) + "\n"
                return subprocess.CompletedProcess(cmd, 0, stdout=payload, stderr="")

            with mock.patch.object(sob.child_process, "run", side_effect=fake_run), redirect_stdout(io.StringIO()):
                final_bc, records, commands = sob.run_data_size_passes(
                    in_bc,
                    work,
                    artifact="fx",
                    opt_path="/llvm/bin/opt",
                    libllvm_path="/llvm/lib/libLLVM.dylib",
                    cold_machine_outliner=True,
                    repo_root=REPO_ROOT,
                )

            expected_scratch = str(work / "scratch")
            self.assertTrue((work / "scratch").is_dir())
            self.assertEqual(12, len(calls))
            self.assertEqual(12, len(records))
            self.assertEqual(12, len(commands))
            for _cmd, cwd, env in calls:
                self.assertEqual(REPO_ROOT, cwd)
                self.assertIsNotNone(env)
                assert env is not None
                self.assertEqual(expected_scratch, env["TMPDIR"])
                self.assertEqual(expected_scratch, env["TEMP"])
                self.assertEqual(expected_scratch, env["TMP"])
            for idx, rec in enumerate(records, start=1):
                self.assertEqual(100 + idx, rec["bc_size_bytes"])
                self.assertIsInstance(rec["wall_s"], float)
            self.assertTrue(in_bc.is_file())
            self.assertTrue(final_bc.is_file())
            self.assertEqual("fx.zeroext-i16.bc", final_bc.name)
            self.assertFalse((work / "fx.sparse-constants.bc").exists())

    def test_run_build_respects_no_data_size_passes_and_writes_summary(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-build-") as tmp:
            root = pathlib.Path(tmp)
            llvm_bin = root / "llvm" / "bin"
            llvm_lib = root / "llvm" / "lib"
            llvm_bin.mkdir(parents=True)
            llvm_lib.mkdir(parents=True)
            for tool in ("opt", "llc"):
                p = llvm_bin / tool
                p.write_text("#!/bin/sh\n", encoding="utf-8")
                p.chmod(p.stat().st_mode | stat.S_IXUSR)
            lib_name = "libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so"
            (llvm_lib / lib_name).write_bytes(b"lib")
            reuse_bc = root / "reuse.bc"
            reuse_bc.write_bytes(sob.BITCODE_MAGIC)

            for disable in (True, False):
                work = root / f"work-{disable}"
                argv = [
                    "--work-dir",
                    str(work),
                    "--reuse-bc",
                    str(reuse_bc),
                    "--llvm-bin",
                    str(llvm_bin),
                    "--skip-link",
                    "--no-outliner-suffix",
                    "--no-cool-cold-std",
                    "--no-compact-error-names",
                    "--no-compress-cold-rodata",
                ]
                if disable:
                    argv.append("--no-data-size-passes")
                args = sob.parse_args(argv)
                seen_envs: list[dict[str, str] | None] = []

                def fake_run(cmd, *, timeout_s, cwd=None, env=None, **_kwargs):
                    seen_envs.append(env)
                    out = pathlib.Path(cmd[-1])
                    out.write_bytes(b"data")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

                def fake_annotate(_in, out_bc, *_a, **_k):
                    out_bc.write_bytes(sob.BITCODE_MAGIC)
                    return {
                        "module_triple": "aarch64-apple-macosx15.0.0",
                        "total_defined": 1,
                        "hot": 0,
                        "std_neutral": 1,
                        "cold": 0,
                        "cold_noinline": 0,
                        "already_cold": 0,
                        "skipped": 0,
                    }

                with (
                    mock.patch.object(sob, "annotate_bitcode", side_effect=fake_annotate),
                    mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                    redirect_stdout(io.StringIO()),
                ):
                    summary = sob.run_build(args, repo_root=REPO_ROOT)

                written = json.loads((work / "summary.json").read_text(encoding="utf-8"))
                self.assertEqual(summary, written)
                scratch = str(work / "scratch")
                for env in seen_envs:
                    self.assertIsNotNone(env)
                    assert env is not None
                    self.assertEqual(scratch, env["TMPDIR"])
                if disable:
                    self.assertEqual([], written["data_size_passes"])
                    self.assertFalse(written["compress_cold_rodata"])
                    self.assertEqual(written["outputs"]["opt_bc"], written["outputs"]["codegen_bc"])
                    self.assertEqual(2, len(seen_envs))
                else:
                    self.assertEqual(10, len(written["data_size_passes"]))
                    self.assertFalse(written["compress_cold_rodata"])
                    self.assertTrue(written["outputs"]["codegen_bc"].endswith("fx.zeroext-i16.bc"))
                    self.assertIn("data_size.sparse-constants", written["timings_s"])
                    self.assertIn("data_size.sparse-constants_bc", written["sizes_bytes"])
                    self.assertIn("-aarch64-min-jump-table-entries=10", written["commands"]["llc"])
                    self.assertIn("-enable-machine-outliner", written["commands"]["llc"])
                self.assertEqual(0, written["rodata_exclude_count"])

    def test_expand_and_merge_rodata_exclude_prefixes(self) -> None:
        funcs = [
            _FakeFunction("main.rawEnvValue__func_0"),
            _FakeFunction("main.rawEnvValue__func_7"),
            _FakeFunction("main.rawEnvValue__decl", is_decl=True),
            _FakeFunction("core.cli.keepExact"),
            _FakeFunction("core.cli.skipMe"),
            _FakeFunction("core.cli.other"),
            _FakeFunction("unrelated.fn"),
        ]
        lib = _FakeLibLlvm(funcs)
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-rodata-") as tmp:
            root = pathlib.Path(tmp)
            pref = root / "prefixes.txt"
            pref.write_text(
                "# comment\nmain.rawEnvValue\nexact:core.cli.keepExact\n!core.cli.skipMe\n",
                encoding="utf-8",
            )
            explicit = root / "explicit.txt"
            explicit.write_text(
                "\n  manual.extraFn  \nmain.rawEnvValue__func_0\n\n",
                encoding="utf-8",
            )
            in_bc = root / "in.bc"
            in_bc.write_bytes(sob.BITCODE_MAGIC)
            out_path = root / "rodata_exclude_functions.txt"
            with (
                mock.patch.object(sob, "_load_extended_libllvm", return_value=lib),
                mock.patch.object(sob, "_load_module", return_value=(object(), object())),
                mock.patch.object(sob, "_value_name", side_effect=lambda _l, fn: funcs[fn - 1].name),
            ):
                written_path, count = sob.write_rodata_exclude_functions(
                    in_bc,
                    out_path,
                    libllvm_path=root / "libLLVM.dylib",
                    prefix_rules_path=pref,
                    explicit_functions_path=explicit,
                )
            self.assertEqual(out_path, written_path)
            self.assertEqual(4, count)
            self.assertTrue(lib.disposed)
            self.assertEqual(
                [
                    "core.cli.keepExact",
                    "main.rawEnvValue__func_0",
                    "main.rawEnvValue__func_7",
                    "manual.extraFn",
                ],
                out_path.read_text(encoding="utf-8").splitlines(),
            )

            empty_pref = root / "empty.txt"
            empty_pref.write_text("# only comments\n\n", encoding="utf-8")
            empty_out = root / "empty_out.txt"
            written_empty, empty_count = sob.write_rodata_exclude_functions(
                in_bc,
                empty_out,
                libllvm_path=root / "libLLVM.dylib",
                prefix_rules_path=empty_pref,
            )
            self.assertIsNone(written_empty)
            self.assertEqual(0, empty_count)

    def test_run_data_size_passes_expands_rodata_prefixes_before_ccr(self) -> None:
        funcs = [
            _FakeFunction("main.rawEnvValue__func_1"),
            _FakeFunction("other.fn"),
        ]
        lib = _FakeLibLlvm(funcs)
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-ccr-run-") as tmp:
            work = pathlib.Path(tmp) / "work"
            work.mkdir()
            in_bc = work / "fx.opt.bc"
            in_bc.write_bytes(b"in")
            pref = pathlib.Path(tmp) / "pref.txt"
            pref.write_text("main.rawEnvValue\n", encoding="utf-8")
            explicit = pathlib.Path(tmp) / "explicit.txt"
            explicit.write_text("extra.fn\n", encoding="utf-8")
            loaded_bc: list[pathlib.Path] = []
            ccr_cmd: list[str] = []

            def fake_load_module(_lib, path):
                loaded_bc.append(pathlib.Path(path))
                return object(), object()

            def fake_run(cmd, *, timeout_s, cwd=None, env=None, **_kwargs):
                if "compress-cold-rodata" in cmd:
                    ccr_cmd.extend(cmd)
                pathlib.Path(cmd[-1]).write_bytes(b"out")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with (
                mock.patch.object(sob, "_load_extended_libllvm", return_value=lib),
                mock.patch.object(sob, "_load_module", side_effect=fake_load_module),
                mock.patch.object(sob, "_value_name", side_effect=lambda _l, fn: funcs[fn - 1].name),
                mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                redirect_stdout(io.StringIO()),
            ):
                _final, records, _cmds = sob.run_data_size_passes(
                    in_bc,
                    work,
                    artifact="fx",
                    opt_path="/llvm/bin/opt",
                    libllvm_path="/llvm/lib/libLLVM.dylib",
                    cold_machine_outliner=True,
                    compact_error_names=False,
                    compress_cold_rodata=True,
                    rodata_exclude_functions=explicit,
                    rodata_exclude_prefixes=pref,
                    repo_root=REPO_ROOT,
                )

            self.assertEqual([work / "fx.merge-similar-cold.bc"], loaded_bc)
            merged_file = work / "rodata_exclude_functions.txt"
            self.assertEqual(
                ["extra.fn", "main.rawEnvValue__func_1"],
                merged_file.read_text(encoding="utf-8").splitlines(),
            )
            idx = ccr_cmd.index("--exclude-functions")
            self.assertEqual(str(merged_file), ccr_cmd[idx + 1])
            ccr_rec = next(r for r in records if r["name"] == "compress-cold-rodata")
            self.assertEqual(2, ccr_rec["rodata_exclude_count"])

            # Verify run_build threads rodata_exclude_count into summary.json.
            build_work = pathlib.Path(tmp) / "build-work"
            llvm_bin = pathlib.Path(tmp) / "llvm" / "bin"
            llvm_lib = pathlib.Path(tmp) / "llvm" / "lib"
            llvm_bin.mkdir(parents=True)
            llvm_lib.mkdir(parents=True)
            for tool in ("opt", "llc"):
                p = llvm_bin / tool
                p.write_text("#!/bin/sh\n", encoding="utf-8")
                p.chmod(p.stat().st_mode | stat.S_IXUSR)
            (llvm_lib / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")).write_bytes(b"l")
            reuse = pathlib.Path(tmp) / "reuse.bc"
            reuse.write_bytes(sob.BITCODE_MAGIC)
            args = sob.parse_args(
                [
                    "--work-dir", str(build_work),
                    "--reuse-bc", str(reuse),
                    "--llvm-bin", str(llvm_bin),
                    "--skip-link",
                    "--no-outliner-suffix",
                    "--no-compact-error-names",
                    "--compress-cold-rodata",
                    "--rodata-exclude-prefixes", str(pref),
                    "--rodata-exclude-functions", str(explicit),
                ]
            )
            with (
                mock.patch.object(
                    sob,
                    "annotate_bitcode",
                    side_effect=lambda _i, o, *_a, **_k: (
                        o.write_bytes(sob.BITCODE_MAGIC),
                        {
                            "module_triple": "aarch64-apple-macosx15.0.0",
                            "total_defined": 1, "hot": 0, "std_neutral": 0,
                            "cold": 1, "cold_noinline": 0, "already_cold": 0, "skipped": 0,
                        },
                    )[1],
                ),
                mock.patch.object(sob, "_load_extended_libllvm", return_value=lib),
                mock.patch.object(sob, "_load_module", return_value=(object(), object())),
                mock.patch.object(sob, "_value_name", side_effect=lambda _l, fn: funcs[fn - 1].name),
                mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                redirect_stdout(io.StringIO()),
            ):
                sob.run_build(args, repo_root=REPO_ROOT)
            written = json.loads((build_work / "summary.json").read_text(encoding="utf-8"))
            self.assertTrue(written["compress_cold_rodata"])
            self.assertEqual(2, written["rodata_exclude_count"])
            self.assertEqual(str(pref.resolve()), written["inputs"]["rodata_exclude_prefixes"])


class ColdFrameGuardAndCoolStdTests(unittest.TestCase):
    def test_cold_frame_guard_thresholds_and_exclusions(self) -> None:
        hot = sob.parse_rules(["hot."])
        std = sob.parse_rules(["mem."])
        nop = (1, 0, None)
        alloca = sob.LLVM_OPCODE_ALLOCA
        funcs = [
            _FakeFunction("cold.small", insns=[(alloca, 64, 1), nop]),
            _FakeFunction("cold.big_alloca", insns=[(alloca, 256, 2)]),  # 512 B >= 512
            _FakeFunction("cold.big_insns", insns=[nop, nop, nop, nop]),  # 4 >= 4
            _FakeFunction("cold.already_cold_big", attrs={"cold"}, insns=[(alloca, 512, 1)]),
            _FakeFunction("cold.already_noinline", attrs={"noinline"}, insns=[(alloca, 1024, 1)]),
            _FakeFunction("cold.alwaysinline_big", attrs={"alwaysinline"}, insns=[(alloca, 1024, 1)]),
            _FakeFunction("cold.optnone_big", attrs={"optnone"}, insns=[(alloca, 1024, 1)]),
            _FakeFunction("cold.naked_big", attrs={"naked"}, insns=[(alloca, 1024, 1)]),
            _FakeFunction("hot.big", insns=[(alloca, 1024, 1)]),
            _FakeFunction("hot.already_cold_big", attrs={"cold"}, insns=[(alloca, 1024, 1)]),
            _FakeFunction("mem.big", insns=[(alloca, 1024, 1)]),
        ]

        def run(guard: bool) -> tuple[dict[str, set[str]], dict[str, object]]:
            cloned = [
                _FakeFunction(f.name, attrs=set(f.attrs), insns=list(f.insns)) for f in funcs
            ]
            lib = _FakeLibLlvm(cloned)
            with tempfile.TemporaryDirectory(prefix="fx-split-opt-cfg-") as tmp:
                work = pathlib.Path(tmp)
                in_bc = work / "in.bc"
                out_bc = work / "out.bc"
                in_bc.write_bytes(sob.BITCODE_MAGIC)
                with (
                    mock.patch.object(sob, "_load_extended_libllvm", return_value=lib),
                    mock.patch.object(sob, "_load_module", return_value=(object(), object())),
                    mock.patch.object(sob, "_value_name", side_effect=lambda _l, fn: cloned[fn - 1].name),
                ):
                    stats = sob.annotate_bitcode(
                        in_bc,
                        out_bc,
                        hot,
                        std,
                        libllvm_path=work / "libLLVM.dylib",
                        cold_frame_guard=guard,
                        cold_frame_max_alloca=512,
                        cold_frame_max_insns=4,
                    )
            return {f.name: f.attrs for f in cloned}, stats

        attrs_on, stats_on = run(True)
        self.assertEqual(3, stats_on["cold_frame_guarded"])
        self.assertEqual({"minsize", "cold"}, attrs_on["cold.small"])
        self.assertEqual({"minsize", "cold", "noinline"}, attrs_on["cold.big_alloca"])
        self.assertEqual({"minsize", "cold", "noinline"}, attrs_on["cold.big_insns"])
        self.assertEqual({"minsize", "cold", "noinline"}, attrs_on["cold.already_cold_big"])
        self.assertEqual({"minsize", "cold", "noinline"}, attrs_on["cold.already_noinline"])
        self.assertEqual(1, stats_on["cold_noinline"])
        self.assertNotIn("noinline", attrs_on["cold.alwaysinline_big"])
        self.assertNotIn("noinline", attrs_on["cold.optnone_big"])
        self.assertNotIn("noinline", attrs_on["cold.naked_big"])
        self.assertNotIn("noinline", attrs_on["hot.big"])
        self.assertNotIn("noinline", attrs_on["hot.already_cold_big"])
        self.assertNotIn("noinline", attrs_on["mem.big"])

        attrs_off, stats_off = run(False)
        self.assertEqual(0, stats_off["cold_frame_guarded"])
        self.assertEqual({"minsize", "cold"}, attrs_off["cold.big_alloca"])
        self.assertEqual({"minsize", "cold"}, attrs_off["cold.big_insns"])
        self.assertEqual({"minsize", "cold"}, attrs_off["cold.already_cold_big"])

    def test_resolve_pinned_std_neutral_fixed_point(self) -> None:
        candidates = ["a", "b", "c", "d", "e", "x", "y"]
        # a -> b -> c -> a (cycle pinned by a), b -> d; x <-> y (cold-only cycle); e isolated.
        edges = {
            "a": ["b"],
            "b": ["c", "d"],
            "c": ["a"],
            "x": ["y"],
            "y": ["x"],
        }
        pinned = sob.resolve_pinned_std_neutral(candidates, ["a"], edges)
        self.assertEqual({"a", "b", "c", "d"}, pinned)

    def test_cool_cold_only_std_neutral_pinning_and_modes(self) -> None:
        hot = sob.parse_rules(["hot.", "mem.hot_override"])
        std = sob.parse_rules(["mem."])
        for cold_mode, size_attr in (("oz", "minsize"), ("os", "optsize")):
            with self.subTest(cold_mode=cold_mode):
                # 1-based indices:
                # 1: hot.caller
                # 2: cold.caller (minsize/optsize)
                # 3: mem.cold_leaf (called by cold.caller -> cool)
                # 4: mem.cold_mid (called by cold.caller, calls mem.cold_deep -> cool)
                # 5: mem.cold_deep (called by mem.cold_mid via invoke -> cool)
                # 6: mem.hot_mid (called by hot.caller -> pin)
                # 7: mem.hot_deep (called by mem.hot_mid -> transitively pinned)
                # 8: mem.addr_taken (non-call user -> pin)
                # 9: mem.public (external linkage -> pin)
                # 10: mem.public_callee (called by mem.public -> transitively pinned)
                # 11: mem.self_arg (call @11(ptr @11) -> pin)
                # 12: mem.already_sized (skipped)
                # 13: mem.hot_override (skipped)
                self_arg_call = _FakeUser("call", caller_idx=2, callee_idx=11)
                funcs = [
                    _FakeFunction("hot.caller", attrs={"nooutline"}),
                    _FakeFunction("cold.caller", attrs={size_attr, "cold"}),
                    _FakeFunction(
                        "mem.cold_leaf",
                        attrs={"nooutline", "noinline"},
                        uses=[_FakeUser("call", caller_idx=2, callee_idx=3)],
                    ),
                    _FakeFunction(
                        "mem.cold_mid",
                        attrs={"nooutline"},
                        uses=[_FakeUser("call", caller_idx=2, callee_idx=4)],
                    ),
                    _FakeFunction(
                        "mem.cold_deep",
                        attrs={"nooutline"},
                        uses=[_FakeUser("invoke", caller_idx=4, callee_idx=5)],
                    ),
                    _FakeFunction(
                        "mem.hot_mid",
                        attrs={"nooutline"},
                        uses=[_FakeUser("call", caller_idx=1, callee_idx=6)],
                    ),
                    _FakeFunction(
                        "mem.hot_deep",
                        attrs={"nooutline"},
                        uses=[_FakeUser("callbr", caller_idx=6, callee_idx=7)],
                    ),
                    _FakeFunction(
                        "mem.addr_taken",
                        attrs={"nooutline"},
                        uses=[_FakeUser("other")],
                    ),
                    _FakeFunction(
                        "mem.public",
                        attrs={"nooutline"},
                        linkage=0,
                    ),
                    _FakeFunction(
                        "mem.public_callee",
                        attrs={"nooutline"},
                        uses=[_FakeUser("call", caller_idx=9, callee_idx=10)],
                    ),
                    _FakeFunction(
                        "mem.self_arg",
                        attrs={"nooutline"},
                        uses=[self_arg_call, self_arg_call],
                    ),
                    _FakeFunction("mem.already_sized", attrs={size_attr}),
                    _FakeFunction("mem.hot_override", attrs={"nooutline"}),
                ]
                lib = _FakeLibLlvm(funcs)
                with tempfile.TemporaryDirectory(prefix="fx-split-opt-cool-") as tmp:
                    work = pathlib.Path(tmp)
                    in_bc = work / "opt.bc"
                    out_bc = work / "cooled.bc"
                    in_bc.write_bytes(sob.BITCODE_MAGIC)
                    with (
                        mock.patch.object(sob, "_load_extended_libllvm", return_value=lib),
                        mock.patch.object(sob, "_load_module", return_value=(object(), object())),
                        mock.patch.object(
                            sob, "_value_name", side_effect=lambda _l, fn: funcs[fn - 1].name
                        ),
                    ):
                        stats = sob.cool_cold_only_std_neutral(
                            in_bc,
                            out_bc,
                            hot,
                            std,
                            libllvm_path=work / "libLLVM.dylib",
                            cold_mode=cold_mode,
                        )
                    self.assertTrue(out_bc.is_file())

                self.assertEqual(
                    {"candidates": 9, "cooled_std_neutral": 3, "pinned_std_neutral": 6},
                    stats,
                )
                by_name = {f.name: f.attrs for f in funcs}
                self.assertEqual({"noinline", size_attr, "cold"}, by_name["mem.cold_leaf"])
                self.assertEqual({size_attr, "cold"}, by_name["mem.cold_mid"])
                self.assertEqual({size_attr, "cold"}, by_name["mem.cold_deep"])
                for pinned_name in (
                    "mem.hot_mid",
                    "mem.hot_deep",
                    "mem.addr_taken",
                    "mem.public",
                    "mem.public_callee",
                    "mem.self_arg",
                ):
                    self.assertEqual({"nooutline"}, by_name[pinned_name], pinned_name)
                self.assertEqual({size_attr}, by_name["mem.already_sized"])
                self.assertEqual({"nooutline"}, by_name["mem.hot_override"])

    def test_run_build_threads_cold_frame_guard_and_cool_cold_std(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-p4-build-") as tmp:
            root = pathlib.Path(tmp)
            llvm_bin = root / "llvm" / "bin"
            llvm_lib = root / "llvm" / "lib"
            llvm_bin.mkdir(parents=True)
            llvm_lib.mkdir(parents=True)
            for tool in ("opt", "llc"):
                p = llvm_bin / tool
                p.write_text("#!/bin/sh\n", encoding="utf-8")
                p.chmod(p.stat().st_mode | stat.S_IXUSR)
            (llvm_lib / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")).write_bytes(b"l")
            reuse_bc = root / "reuse.bc"
            reuse_bc.write_bytes(sob.BITCODE_MAGIC)

            ann_kwargs: list[dict[str, object]] = []
            cool_calls: list[tuple[pathlib.Path, pathlib.Path]] = []
            llc_inputs: list[str] = []

            def fake_annotate(_in, out_bc, *_a, **kwargs):
                ann_kwargs.append(dict(kwargs))
                out_bc.write_bytes(sob.BITCODE_MAGIC)
                return {
                    "module_triple": "aarch64-apple-macosx15.0.0",
                    "total_defined": 10,
                    "hot": 2,
                    "std_neutral": 3,
                    "cold": 5,
                    "cold_noinline": 0,
                    "cold_frame_guarded": 4 if kwargs["cold_frame_guard"] else 0,
                    "already_cold": 0,
                    "skipped": 0,
                }

            def fake_cool(in_bc, out_bc, *_a, **_k):
                cool_calls.append((in_bc, out_bc))
                out_bc.write_bytes(sob.BITCODE_MAGIC + b"cooled")
                return {"candidates": 3, "cooled_std_neutral": 2, "pinned_std_neutral": 1}

            def fake_run(cmd, *, timeout_s, cwd=None, env=None, **_kwargs):
                if pathlib.Path(cmd[0]).name == "llc":
                    llc_inputs.append(cmd[-3])
                pathlib.Path(cmd[-1]).write_bytes(b"out")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            work_on = root / "on"
            args_on = sob.parse_args(
                [
                    "--work-dir", str(work_on),
                    "--reuse-bc", str(reuse_bc),
                    "--llvm-bin", str(llvm_bin),
                    "--skip-link",
                    "--no-outliner-suffix",
                    "--no-data-size-passes",
                    "--cold-frame-max-alloca", "768",
                    "--cold-frame-max-insns", "99",
                ]
            )
            with (
                mock.patch.object(sob, "annotate_bitcode", side_effect=fake_annotate),
                mock.patch.object(sob, "cool_cold_only_std_neutral", side_effect=fake_cool),
                mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                redirect_stdout(io.StringIO()),
            ):
                summary_on = sob.run_build(args_on, repo_root=REPO_ROOT)

            self.assertEqual(1, len(cool_calls))
            self.assertEqual(work_on / "fx.opt.bc", cool_calls[0][0])
            self.assertEqual(work_on / "fx.cooled.bc", cool_calls[0][1])
            self.assertEqual([str(work_on / "fx.cooled.bc")], llc_inputs)
            self.assertTrue(ann_kwargs[0]["cold_frame_guard"])
            self.assertEqual(768, ann_kwargs[0]["cold_frame_max_alloca"])
            self.assertEqual(99, ann_kwargs[0]["cold_frame_max_insns"])
            self.assertTrue(summary_on["cold_frame_guard"])
            self.assertEqual(4, summary_on["cold_frame_guarded"])
            self.assertEqual(4, summary_on["annotation"]["cold_frame_guarded"])
            self.assertTrue(summary_on["cool_cold_std"])
            self.assertEqual(2, summary_on["cooled_std_neutral"])
            self.assertEqual(1, summary_on["pinned_std_neutral"])
            self.assertEqual(str(work_on / "fx.cooled.bc"), summary_on["outputs"]["cooled_bc"])
            self.assertEqual(str(work_on / "fx.cooled.bc"), summary_on["outputs"]["codegen_bc"])
            self.assertIn("cool_cold_std", summary_on["timings_s"])
            self.assertIn("cooled_bc", summary_on["sizes_bytes"])

            work_off = root / "off"
            args_off = sob.parse_args(
                [
                    "--work-dir", str(work_off),
                    "--reuse-bc", str(reuse_bc),
                    "--llvm-bin", str(llvm_bin),
                    "--skip-link",
                    "--no-outliner-suffix",
                    "--no-data-size-passes",
                    "--no-cold-frame-guard",
                    "--no-cool-cold-std",
                ]
            )
            with (
                mock.patch.object(sob, "annotate_bitcode", side_effect=fake_annotate),
                mock.patch.object(sob, "cool_cold_only_std_neutral", side_effect=fake_cool),
                mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                redirect_stdout(io.StringIO()),
            ):
                summary_off = sob.run_build(args_off, repo_root=REPO_ROOT)

            self.assertEqual(1, len(cool_calls))  # not called again
            self.assertFalse(ann_kwargs[1]["cold_frame_guard"])
            self.assertFalse(summary_off["cold_frame_guard"])
            self.assertEqual(0, summary_off["cold_frame_guarded"])
            self.assertFalse(summary_off["cool_cold_std"])
            self.assertEqual(0, summary_off["cooled_std_neutral"])
            self.assertEqual(0, summary_off["pinned_std_neutral"])
            self.assertIsNone(summary_off["outputs"]["cooled_bc"])
            self.assertEqual(str(work_off / "fx.opt.bc"), summary_off["outputs"]["codegen_bc"])
            self.assertNotIn("cool_cold_std", summary_off["timings_s"])


class OutlinerSuffixTests(unittest.TestCase):
    @staticmethod
    def _make_fake_llvm(root: pathlib.Path, tools: tuple[str, ...]) -> pathlib.Path:
        llvm_bin = root / "llvm" / "bin"
        llvm_lib = root / "llvm" / "lib"
        llvm_bin.mkdir(parents=True)
        llvm_lib.mkdir(parents=True)
        for tool in tools:
            path = llvm_bin / tool
            path.write_text("#!/bin/sh\n", encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IXUSR)
        lib_name = "libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so"
        (llvm_lib / lib_name).write_bytes(b"lib")
        return llvm_bin

    @staticmethod
    def _fake_annotate(module_triple: str):
        def _inner(_in, out_bc, *_a, **_k):
            out_bc.write_bytes(sob.BITCODE_MAGIC)
            return {
                "module_triple": module_triple,
                "total_defined": 4,
                "hot": 1,
                "std_neutral": 1,
                "cold": 2,
                "cold_noinline": 0,
                "cold_frame_guarded": 0,
                "already_cold": 0,
                "skipped": 0,
            }

        return _inner

    def test_run_build_outliner_suffix_macos_and_linux(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-osfx-") as tmp:
            root = pathlib.Path(tmp)
            llvm_bin = self._make_fake_llvm(root, ("opt", "llc", "llvm-dis", "llvm-mc"))
            reuse_bc = root / "reuse.bc"
            reuse_bc.write_bytes(sob.BITCODE_MAGIC)

            for target, mod_triple, exp_triple, exp_cpu, exp_macos in (
                (
                    "aarch64-macos",
                    "aarch64-apple-macosx15.0.0-unknown",
                    "aarch64-apple-macosx15.0.0",
                    "apple-m1",
                    True,
                ),
                (
                    "aarch64-linux",
                    "aarch64-unknown-linux-musl",
                    "aarch64-unknown-linux-musl",
                    "generic",
                    False,
                ),
            ):
                with self.subTest(target=target):
                    work = root / f"work-{target}"
                    args = sob.parse_args(
                        [
                            "--target", target,
                            "--work-dir", str(work),
                            "--reuse-bc", str(reuse_bc),
                            "--llvm-bin", str(llvm_bin),
                            "--skip-link",
                            "--no-cool-cold-std",
                            "--no-data-size-passes",
                        ]
                    )
                    seen_cmds: list[list[str]] = []
                    seen_envs: list[dict[str, str] | None] = []
                    events: list[str] = []
                    raw_summary: dict[str, object] = {
                        "applied": True,
                        "fallback": False,
                        "fallback_reason": None,
                        "rewritten_helpers": 2,
                        "jt_helpers": 1,
                        "prolog_helpers": 0,
                        "saved_text_bytes_estimate": 64,
                        "cold_func_descs": 1 if exp_macos else 0,
                        "expected_cold_symbols": ["_cold_fn"] if exp_macos else [],
                    }

                    def fake_run(cmd, *, timeout_s, cwd=None, env=None, **_kwargs):
                        seen_cmds.append(list(cmd))
                        seen_envs.append(env)
                        events.append(pathlib.Path(cmd[0]).name)
                        pathlib.Path(cmd[-1]).write_bytes(b"payload")
                        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

                    rewrite_calls: list[tuple[pathlib.Path, pathlib.Path, bool, pathlib.Path | None]] = []

                    def fake_rewrite(in_asm, out_asm, *, is_macos, ir_path=None):
                        events.append("rewrite_assembly")
                        rewrite_calls.append((in_asm, out_asm, is_macos, ir_path))
                        out_asm.write_bytes(b"\t.text\n")
                        return raw_summary

                    verify_calls: list[tuple[pathlib.Path, set[str]]] = []

                    def fake_verify(obj_path, *, expected):
                        events.append("verify_macho_cold_symbols")
                        verify_calls.append((obj_path, set(expected)))

                    with (
                        mock.patch.object(sob, "annotate_bitcode", side_effect=self._fake_annotate(mod_triple)),
                        mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                        mock.patch.object(sob.pgso_outliner_suffix, "rewrite_assembly", side_effect=fake_rewrite),
                        mock.patch.object(
                            sob.pgso_outliner_suffix, "verify_macho_cold_symbols", side_effect=fake_verify
                        ),
                        redirect_stdout(io.StringIO()),
                    ):
                        summary = sob.run_build(args, repo_root=REPO_ROOT)

                    expected_events = ["opt"]
                    if not exp_macos:
                        expected_events.append(pathlib.Path(sys.executable).name)
                    expected_events.extend(["llvm-dis", "llc", "rewrite_assembly", "llvm-mc"])
                    if exp_macos:
                        expected_events.append("verify_macho_cold_symbols")
                    self.assertEqual(expected_events, events)

                    scratch = str(work / "scratch")
                    for env in seen_envs:
                        self.assertIsNotNone(env)
                        assert env is not None
                        self.assertEqual(scratch, env["TMPDIR"])
                        self.assertEqual(scratch, env["TEMP"])
                        self.assertEqual(scratch, env["TMP"])

                    self.assertEqual(
                        [(work / "fx.s", work / "fx.opt.s", exp_macos, work / "fx.ll")],
                        rewrite_calls,
                    )
                    if exp_macos:
                        self.assertEqual([(work / "fx.o", {"_cold_fn"})], verify_calls)
                    else:
                        self.assertEqual([], verify_calls)

                    self.assertIn("expected_cold_symbols", raw_summary)

                    written = json.loads((work / "summary.json").read_text(encoding="utf-8"))
                    self.assertEqual(summary, written)
                    self.assertTrue(written["outliner_suffix"])
                    for key in ("llvm_dis", "llc_asm", "outliner_suffix", "llvm_mc"):
                        self.assertIn(key, written["timings_s"])
                    self.assertNotIn("llc", written["timings_s"])
                    self.assertNotIn("llc", written["commands"])
                    expected_codegen_bc = work / ("fx.opt.bc" if exp_macos else "fx.name-functions.bc")
                    self.assertEqual(
                        [str(llvm_bin / "llvm-dis"), str(expected_codegen_bc), "-o", str(work / "fx.ll")],
                        written["commands"]["llvm_dis"],
                    )
                    if exp_macos:
                        self.assertEqual([], written["data_size_passes"])
                    else:
                        self.assertEqual(
                            ["name-functions"],
                            [rec["name"] for rec in written["data_size_passes"]],
                        )
                    self.assertIn("-filetype=asm", written["commands"]["llc_asm"])
                    self.assertIn(f"-mtriple={exp_triple}", written["commands"]["llc_asm"])
                    self.assertIn(f"-mcpu={exp_cpu}", written["commands"]["llc_asm"])
                    self.assertIn("-aarch64-min-jump-table-entries=10", written["commands"]["llc_asm"])
                    self.assertIn("-enable-machine-outliner", written["commands"]["llc_asm"])
                    self.assertEqual(
                        [
                            str(llvm_bin / "llvm-mc"),
                            f"-triple={exp_triple}",
                            f"-mcpu={exp_cpu}",
                            "-filetype=obj",
                            str(work / "fx.opt.s"),
                            "-o",
                            str(work / "fx.o"),
                        ],
                        written["commands"]["llvm_mc"],
                    )
                    if not exp_macos:
                        self.assertIn("-function-sections", written["commands"]["llc_asm"])
                        self.assertIn("-data-sections", written["commands"]["llc_asm"])
                    self.assertEqual(str(work / "fx.ll"), written["outputs"]["codegen_ll"])
                    self.assertEqual(str(work / "fx.s"), written["outputs"]["asm"])
                    self.assertEqual(str(work / "fx.opt.s"), written["outputs"]["opt_asm"])
                    self.assertEqual(2, written["outliner_suffix_summary"]["rewritten_helpers"])
                    self.assertNotIn("expected_cold_symbols", written["outliner_suffix_summary"])
                    for size_key in ("codegen_ll", "asm", "opt_asm", "object"):
                        self.assertIn(size_key, written["sizes_bytes"])

            # Explicit opt-out path records outliner_suffix=False and skips llvm-dis/llvm-mc.
            minimal_root = root / "minimal"
            minimal_llvm = self._make_fake_llvm(minimal_root, ("opt", "llc"))
            work_off = root / "work-off"
            args_off = sob.parse_args(
                [
                    "--work-dir", str(work_off),
                    "--reuse-bc", str(reuse_bc),
                    "--llvm-bin", str(minimal_llvm),
                    "--skip-link",
                    "--no-outliner-suffix",
                    "--no-cool-cold-std",
                    "--no-data-size-passes",
                ]
            )
            with (
                mock.patch.object(
                    sob, "annotate_bitcode", side_effect=self._fake_annotate("aarch64-apple-macosx15.0.0")
                ),
                mock.patch.object(
                    sob.child_process,
                    "run",
                    side_effect=lambda cmd, **_k: (
                        pathlib.Path(cmd[-1]).write_bytes(b"payload"),
                        subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
                    )[1],
                ),
                redirect_stdout(io.StringIO()),
            ):
                off_summary = sob.run_build(args_off, repo_root=REPO_ROOT)

            self.assertFalse(off_summary["outliner_suffix"])
            self.assertIsNone(off_summary["outliner_suffix_summary"])
            self.assertIsNone(off_summary["outputs"]["codegen_ll"])
            self.assertIsNone(off_summary["outputs"]["asm"])
            self.assertIsNone(off_summary["outputs"]["opt_asm"])
            self.assertIn("llc", off_summary["timings_s"])
            for key in ("llvm_dis", "llc_asm", "outliner_suffix", "llvm_mc"):
                self.assertNotIn(key, off_summary["timings_s"])

    def test_run_build_outliner_suffix_error_paths(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-osfx-err-") as tmp:
            root = pathlib.Path(tmp)
            reuse_bc = root / "reuse.bc"
            reuse_bc.write_bytes(sob.BITCODE_MAGIC)

            # Programmatic non-aarch64 args rejected before tool lookup.
            bad_args = sob.parse_args(["--target", "x86_64-linux", "--work-dir", str(root / "bad")])
            bad_args.outliner_suffix = True
            with self.assertRaisesRegex(sob.SplitOptError, "aarch64"):
                sob.run_build(bad_args, repo_root=REPO_ROOT)

            # Missing llvm-dis / llvm-mc rejected when enabled.
            for missing_tool, present in (
                ("llvm-dis", ("opt", "llc", "llvm-mc")),
                ("llvm-mc", ("opt", "llc", "llvm-dis")),
            ):
                with self.subTest(missing_tool=missing_tool):
                    llvm_bin = self._make_fake_llvm(root / f"no-{missing_tool}", present)
                    args = sob.parse_args(
                        [
                            "--work-dir", str(root / f"w-{missing_tool}"),
                            "--reuse-bc", str(reuse_bc),
                            "--llvm-bin", str(llvm_bin),
                            "--skip-link",
                            "--outliner-suffix",
                        ]
                    )
                    with self.assertRaisesRegex(sob.SplitOptError, missing_tool):
                        sob.run_build(args, repo_root=REPO_ROOT)

            llvm_bin = self._make_fake_llvm(root / "full", ("opt", "llc", "llvm-dis", "llvm-mc"))

            def fake_run(cmd, **_k):
                pathlib.Path(cmd[-1]).write_bytes(b"payload")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            # rewrite_assembly failure raises SplitOptError.
            args_rw = sob.parse_args(
                [
                    "--work-dir", str(root / "w-rw"),
                    "--reuse-bc", str(reuse_bc),
                    "--llvm-bin", str(llvm_bin),
                    "--skip-link",
                    "--no-cool-cold-std",
                    "--no-data-size-passes",
                    "--outliner-suffix",
                ]
            )
            with (
                mock.patch.object(
                    sob, "annotate_bitcode", side_effect=self._fake_annotate("aarch64-apple-macosx15.0.0")
                ),
                mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                mock.patch.object(
                    sob.pgso_outliner_suffix,
                    "rewrite_assembly",
                    side_effect=sob.pgso_outliner_suffix.OutlinerSuffixError("boom"),
                ),
                redirect_stdout(io.StringIO()),
                self.assertRaisesRegex(sob.SplitOptError, "boom"),
            ):
                sob.run_build(args_rw, repo_root=REPO_ROOT)

            # verify_macho_cold_symbols failure raises SplitOptError and removes bad object.
            work_ver = root / "w-ver"
            args_ver = sob.parse_args(
                [
                    "--work-dir", str(work_ver),
                    "--reuse-bc", str(reuse_bc),
                    "--llvm-bin", str(llvm_bin),
                    "--skip-link",
                    "--no-cool-cold-std",
                    "--no-data-size-passes",
                    "--outliner-suffix",
                ]
            )

            def write_asm(_in, out_asm, **_k):
                out_asm.write_bytes(b"\t.text\n")
                return {"applied": True, "expected_cold_symbols": ["_cold"]}

            with (
                mock.patch.object(
                    sob, "annotate_bitcode", side_effect=self._fake_annotate("aarch64-apple-macosx15.0.0")
                ),
                mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                mock.patch.object(sob.pgso_outliner_suffix, "rewrite_assembly", side_effect=write_asm),
                mock.patch.object(
                    sob.pgso_outliner_suffix,
                    "verify_macho_cold_symbols",
                    side_effect=sob.pgso_outliner_suffix.OutlinerSuffixError("mismatch"),
                ),
                redirect_stdout(io.StringIO()),
                self.assertRaisesRegex(sob.SplitOptError, "mismatch"),
            ):
                sob.run_build(args_ver, repo_root=REPO_ROOT)
            self.assertFalse((work_ver / "fx.o").exists())


class EnforceArtifactHookTests(unittest.TestCase):
    def test_enforce_artifact_defaults_and_overrides(self) -> None:
        self.assertTrue(sob.parse_args(["--artifact", "fx", "--target", "aarch64-macos"]).enforce_artifact)
        self.assertFalse(
            sob.parse_args(
                ["--artifact", "fx", "--target", "aarch64-macos", "--no-enforce-artifact"]
            ).enforce_artifact
        )
        self.assertFalse(
            sob.parse_args(["--artifact", "fx", "--target", "aarch64-macos", "--skip-link"]).enforce_artifact
        )
        self.assertFalse(
            sob.parse_args(["--artifact", "grep", "--target", "aarch64-macos"]).enforce_artifact
        )
        self.assertTrue(
            sob.parse_args(["--artifact", "fx", "--target", "x86_64-linux"]).enforce_artifact
        )
        self.assertTrue(
            sob.parse_args(["--artifact", "fx", "--target", "aarch64-linux"]).enforce_artifact
        )
        self.assertFalse(
            sob.parse_args(["--artifact", "fx", "--target", "x86_64-macos"]).enforce_artifact
        )
        self.assertTrue(
            sob.parse_args(
                ["--artifact", "fx", "--target", "x86_64-macos", "--enforce-artifact"]
            ).enforce_artifact
        )
        stderr = io.StringIO()
        with redirect_stderr(stderr), self.assertRaises(SystemExit) as ctx:
            sob.parse_args(["--artifact", "fx", "--skip-link", "--enforce-artifact"])
        self.assertEqual(2, ctx.exception.code)
        self.assertIn("--enforce-artifact", stderr.getvalue())

        self.assertFalse(sob.parse_args(["--artifact", "fx"]).keep_pre_strip)
        self.assertTrue(sob.parse_args(["--artifact", "fx", "--keep-pre-strip"]).keep_pre_strip)
        stderr = io.StringIO()
        with redirect_stderr(stderr), self.assertRaises(SystemExit) as ctx:
            sob.parse_args(["--artifact", "fx", "--skip-link", "--keep-pre-strip"])
        self.assertEqual(2, ctx.exception.code)
        self.assertIn("--keep-pre-strip", stderr.getvalue())

    def test_run_build_enforces_artifact_and_cleans_pre_strip(self) -> None:
        from scripts import check_split_opt_artifact as csa

        with tempfile.TemporaryDirectory(prefix="fx-split-opt-enforce-") as tmp:
            root = pathlib.Path(tmp)
            llvm_bin = OutlinerSuffixTests._make_fake_llvm(root, ("opt", "llc"))
            zig_bin = root / "zig"
            zig_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            zig_bin.chmod(zig_bin.stat().st_mode | stat.S_IXUSR)
            reuse_bc = root / "reuse.bc"
            reuse_bc.write_bytes(sob.BITCODE_MAGIC)

            for outcome in ("pass", "violation", "disabled"):
                with self.subTest(outcome=outcome):
                    work = root / f"work-{outcome}"
                    out_bin = root / f"fx-{outcome}"
                    argv = [
                        "--artifact", "fx",
                        "--target", "aarch64-macos",
                        "--work-dir", str(work),
                        "--output", str(out_bin),
                        "--reuse-bc", str(reuse_bc),
                        "--llvm-bin", str(llvm_bin),
                        "--zig", str(zig_bin),
                        "--no-outliner-suffix",
                        "--no-cool-cold-std",
                        "--no-data-size-passes",
                    ]
                    if outcome == "disabled":
                        argv.append("--no-enforce-artifact")
                    args = sob.parse_args(argv)

                    def fake_run(cmd, **_k):
                        pathlib.Path(cmd[-1]).write_bytes(b"obj")
                        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

                    def fake_link_macos(
                        _zig,
                        *,
                        output_path,
                        work_dir,
                        keep_pre_strip=None,
                        **_k,
                    ):
                        lmap = work_dir / "fx.link.map"
                        lmap.write_text("# Object files:\n", encoding="utf-8")
                        if keep_pre_strip is not None:
                            keep_pre_strip.write_bytes(b"unstripped")
                        output_path.write_bytes(b"stripped")
                        return (
                            {"ld": 0.01, "strip": 0.01, "codesign": 0.01},
                            {"ld": ["ld"], "strip": ["strip"], "codesign": ["codesign"]},
                            {"pre_strip_binary": 10},
                            lmap,
                        )

                    seen_calls: list[dict[str, object]] = []

                    def fake_check(**kwargs):
                        unstripped = kwargs.get("unstripped_binary")
                        seen_calls.append(
                            {
                                **kwargs,
                                "summary_exists": kwargs["summary_path"].is_file(),
                                "unstripped_exists": (
                                    unstripped.is_file() if unstripped is not None else False
                                ),
                            }
                        )
                        violations = (
                            ()
                            if outcome == "pass"
                            else (csa.Violation("binary_size", "binary size 999 > max 100"),)
                        )
                        return csa.CheckReport(
                            target="aarch64-macos",
                            mode="split-opt",
                            violations=violations,
                            measured=None,  # type: ignore[arg-type]
                        )

                    with (
                        mock.patch.object(
                            sob,
                            "annotate_bitcode",
                            side_effect=OutlinerSuffixTests._fake_annotate(
                                "aarch64-apple-macosx15.0.0"
                            ),
                        ),
                        mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                        mock.patch.object(sob, "_link_macos", side_effect=fake_link_macos),
                        mock.patch.object(sob.check_split_opt_artifact, "check", side_effect=fake_check),
                        redirect_stdout(io.StringIO()),
                    ):
                        if outcome == "violation":
                            with self.assertRaisesRegex(sob.SplitOptError, "binary size 999"):
                                sob.run_build(args, repo_root=REPO_ROOT)
                        else:
                            sob.run_build(args, repo_root=REPO_ROOT)

                    pre_strip = work / "fx.pre-strip"
                    self.assertFalse(pre_strip.exists())
                    if outcome == "disabled":
                        self.assertEqual([], seen_calls)
                    else:
                        self.assertEqual(1, len(seen_calls))
                        call = seen_calls[0]
                        self.assertTrue(call["summary_exists"])
                        self.assertTrue(call["unstripped_exists"])
                        self.assertEqual(out_bin.resolve(), call["binary"])
                        self.assertEqual(work.resolve() / "fx.o", call["object_path"])
                        self.assertEqual(work.resolve() / "fx.link.map", call["link_map"])

    def test_linux_link_keep_pre_strip_and_strip_fallback(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-split-opt-linux-link-") as tmp:
            root = pathlib.Path(tmp)
            obj = root / "fx.o"
            obj.write_bytes(b"obj")
            zig = root / "zig"
            zig.write_bytes(b"zig")
            llvm_bin = root / "llvm" / "bin"
            llvm_bin.mkdir(parents=True)
            llvm_strip = llvm_bin / "llvm-strip"
            llvm_strip.write_text("#!/bin/sh\n", encoding="utf-8")
            llvm_strip.chmod(llvm_strip.stat().st_mode | stat.S_IXUSR)

            argv_stripped = sob.build_linux_zig_cc_argv(
                zig,
                target="x86_64-linux",
                obj_path=obj,
                output_path=root / "fx",
                link_flags=("-Wl,--gc-sections",),
                strip=True,
            )
            self.assertIn("-s", argv_stripped)
            argv_unstripped = sob.build_linux_zig_cc_argv(
                zig,
                target="x86_64-linux",
                obj_path=obj,
                output_path=root / "fx.pre-strip",
                link_flags=("-Wl,--gc-sections",),
                strip=False,
            )
            self.assertNotIn("-s", argv_unstripped)
            self.assertIn("-Wl,--gc-sections", argv_unstripped)

            for has_strip in (True, False):
                with self.subTest(has_strip=has_strip):
                    work = root / f"work-{has_strip}"
                    work.mkdir()
                    out_bin = work / "fx"
                    pre_strip = work / "fx.pre-strip"
                    seen_cmds: list[list[str]] = []

                    def fake_run(cmd, **_k):
                        seen_cmds.append(list(cmd))
                        if cmd[0] == str(zig):
                            out_idx = cmd.index("-o") + 1
                            pathlib.Path(cmd[out_idx]).write_bytes(b"unstripped-elf-bytes")
                        else:
                            pathlib.Path(cmd[-1]).write_bytes(b"stripped")
                        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

                    def fake_which(name: str) -> str | None:
                        if has_strip and name == "strip":
                            return "/usr/bin/strip"
                        return None

                    with (
                        mock.patch.object(sob.sys, "platform", "linux"),
                        mock.patch.object(sob.shutil, "which", side_effect=fake_which),
                        mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                        redirect_stdout(io.StringIO()),
                    ):
                        timings, cmds, sizes = sob._link_linux(
                            zig,
                            target="x86_64-linux",
                            obj_path=obj,
                            output_path=out_bin,
                            work_dir=work,
                            llvm_bin=llvm_bin,
                            keep_pre_strip=pre_strip,
                        )
                    self.assertEqual(2, len(seen_cmds))
                    self.assertNotIn("-s", seen_cmds[0])
                    self.assertEqual(str(pre_strip), seen_cmds[0][seen_cmds[0].index("-o") + 1])
                    expected_strip = "/usr/bin/strip" if has_strip else str(llvm_strip)
                    self.assertEqual([expected_strip, "--strip-all", str(out_bin)], seen_cmds[1])
                    self.assertEqual(b"unstripped-elf-bytes", pre_strip.read_bytes())
                    self.assertEqual(b"stripped", out_bin.read_bytes())
                    self.assertIn("link", timings)
                    self.assertIn("strip", timings)
                    self.assertIn("link", cmds)
                    self.assertIn("strip", cmds)
                    self.assertEqual(len(b"unstripped-elf-bytes"), sizes["pre_strip_binary"])

    def test_run_build_linux_name_functions_enforce_and_keep_pre_strip(self) -> None:
        from scripts import check_split_opt_artifact as csa

        with tempfile.TemporaryDirectory(prefix="fx-split-opt-linux-enforce-") as tmp:
            root = pathlib.Path(tmp)
            llvm_bin = OutlinerSuffixTests._make_fake_llvm(root, ("opt", "llc"))
            zig_bin = root / "zig"
            zig_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            zig_bin.chmod(zig_bin.stat().st_mode | stat.S_IXUSR)
            reuse_bc = root / "reuse.bc"
            reuse_bc.write_bytes(sob.BITCODE_MAGIC)

            for keep_flag in (False, True):
                with self.subTest(keep_flag=keep_flag):
                    work = root / f"work-{keep_flag}"
                    out_bin = root / f"fx-{keep_flag}"
                    argv = [
                        "--artifact", "fx",
                        "--target", "x86_64-linux",
                        "--work-dir", str(work),
                        "--output", str(out_bin),
                        "--reuse-bc", str(reuse_bc),
                        "--llvm-bin", str(llvm_bin),
                        "--zig", str(zig_bin),
                        "--no-cool-cold-std",
                        "--no-data-size-passes",
                        "--enforce-artifact",
                    ]
                    if keep_flag:
                        argv.append("--keep-pre-strip")
                    args = sob.parse_args(argv)
                    seen_cmds: list[list[str]] = []

                    def fake_run(cmd, **_k):
                        seen_cmds.append(list(cmd))
                        pathlib.Path(cmd[-1]).write_bytes(b"payload")
                        stdout = '{"pass": "name-functions", "named_functions": 12}' if "name-functions" in cmd else ""
                        return subprocess.CompletedProcess(cmd, 0, stdout=stdout, stderr="")

                    def fake_link_linux(_zig, *, output_path, keep_pre_strip=None, **_k):
                        if keep_pre_strip is not None:
                            keep_pre_strip.write_bytes(b"unstripped")
                        output_path.write_bytes(b"stripped")
                        return ({"link": 0.01, "strip": 0.01}, {}, {"pre_strip_binary": 10})

                    seen_checks: list[dict[str, object]] = []

                    def fake_check(**kwargs):
                        seen_checks.append(dict(kwargs))
                        return csa.CheckReport(
                            target="x86_64-linux",
                            mode="split-opt",
                            violations=(),
                            measured=None,  # type: ignore[arg-type]
                        )

                    with (
                        mock.patch.object(
                            sob,
                            "annotate_bitcode",
                            side_effect=OutlinerSuffixTests._fake_annotate("x86_64-unknown-linux-musl"),
                        ),
                        mock.patch.object(sob.child_process, "run", side_effect=fake_run),
                        mock.patch.object(sob, "_link_linux", side_effect=fake_link_linux),
                        mock.patch.object(sob.check_split_opt_artifact, "check", side_effect=fake_check),
                        redirect_stdout(io.StringIO()),
                    ):
                        summary = sob.run_build(args, repo_root=REPO_ROOT)

                    # name-functions runs after opt and before llc.
                    self.assertEqual(3, len(seen_cmds))
                    self.assertIn("name-functions", seen_cmds[1])
                    self.assertEqual(str(work.resolve() / "fx.opt.bc"), seen_cmds[1][-2])
                    self.assertEqual(str(work.resolve() / "fx.name-functions.bc"), seen_cmds[1][-1])
                    self.assertIn(str(work.resolve() / "fx.name-functions.bc"), seen_cmds[2])
                    self.assertEqual(12, summary["data_size_passes"][-1]["summary"]["named_functions"])

                    # Linux enforcement passes unstripped_binary instead of raw ET_REL object.
                    self.assertEqual(1, len(seen_checks))
                    self.assertIsNone(seen_checks[0]["object_path"])
                    self.assertEqual(work.resolve() / "fx.pre-strip", seen_checks[0]["unstripped_binary"])

                    pre_strip = work / "fx.pre-strip"
                    if keep_flag:
                        self.assertTrue(pre_strip.is_file())
                        self.assertEqual(str(pre_strip.resolve()), summary["outputs"]["pre_strip_binary"])
                    else:
                        self.assertFalse(pre_strip.exists())
                        self.assertIsNone(summary["outputs"]["pre_strip_binary"])


if __name__ == "__main__":
    unittest.main()
