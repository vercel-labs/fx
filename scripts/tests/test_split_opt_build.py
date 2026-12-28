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
        self.assertNotIn("crypto.tls.Client.handshake", hot.prefix_excludes)
        self.assertNotIn("crypto.tls.Client.handshake", hot.exact_excludes)
        self.assertNotIn(
            "!crypto.tls.Client.handshake",
            sob.DEFAULT_HOT_PREFIXES.read_text(encoding="utf-8"),
        )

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
        self.assertIsNotNone(sob.match_rules("ui.transcript.tool_group_projection.project", hot))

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
        ):
            with self.subTest(rodata_sym=sym):
                self.assertIsNotNone(sob.match_rules(sym, rodata))
        self.assertIsNone(sob.match_rules("core.app.crash_panic.unwrap", rodata))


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


class _FakeFunction:
    def __init__(self, name: str, *, is_decl: bool = False, attrs: set[str] | None = None) -> None:
        self.name = name
        self.is_decl = is_decl
        self.attrs: set[str] = set(attrs or ())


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

    def LLVMGetEnumAttributeKindForName(self, name: bytes, _length: int) -> int:
        return self.kind_by_name.get(name.decode("ascii"), 0)

    def LLVMCreateEnumAttribute(self, _ctx: object, kind: int, _val: int) -> str:
        return self.name_by_kind[kind]

    def LLVMCreateStringAttribute(
        self, _ctx: object, key: bytes, _klen: int, _val: bytes, _vlen: int
    ) -> str:
        return key.decode("ascii")

    def LLVMGetFirstFunction(self, _mod: object) -> int:
        return 1 if self.functions else 0

    def LLVMGetNextFunction(self, fn: int) -> int:
        return fn + 1 if fn < len(self.functions) else 0

    def LLVMIsDeclaration(self, fn: int) -> int:
        return 1 if self.functions[fn - 1].is_decl else 0

    def LLVMGetEnumAttributeAtIndex(self, fn: int, _idx: int, kind: int) -> int:
        return 1 if self.name_by_kind[kind] in self.functions[fn - 1].attrs else 0

    def LLVMAddAttributeAtIndex(self, fn: int, _idx: int, attr: str) -> None:
        self.functions[fn - 1].attrs.add(attr)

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


if __name__ == "__main__":
    unittest.main()
