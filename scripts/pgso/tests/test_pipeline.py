from __future__ import annotations

import contextlib
import dataclasses
import io
import json
import os
import pathlib
import subprocess
import tempfile
import types
import time
import unittest
from unittest import mock

from scripts.pgso import macos, runner
from scripts.pgso.model import PgsoError, sha256_file
from scripts.pgso.macos import (
    CandidateMetadata,
    MacosLinkContract,
    PROFILE_SECTION_ALIGNMENTS,
    apple_ld_system_stub,
    candidate_link_argv,
    candidate_runtime_probe_argv,
    instrumented_link_argv,
    map_temporal_symbols,
    order_outlined_ir_helpers,
    parse_macos_link_contract,
    temporal_candidate_link_argv,
    validate_candidate_metadata,
    validate_profile_section_alignment,
    validate_temporal_link_map,
)
from scripts.pgso.pipeline import (
    BENCHMARK_USE_FLAGS,
    FX_AARCH64_CODEGEN_FLAGS,
    FX_CODEGEN_FLAGS,
    GENERATION_FLAGS,
    IR_OUTLINER_FLAGS,
    IR_OUTLINER_ROUNDS,
    OUTLINE_CLEANUP_FLAGS,
    PROFILE_PREPARATION_PASSES,
    SPARSE_CLEANUP_FLAGS,
    TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
    USE_FLAGS,
    ArtifactSpec,
    PipelinePaths,
    _outline_excluding_dropped_outputs,
    _outline_without_folded_constants,
    apply_profile,
    build_control_and_bitcode,
    cleanup_outlined_ir_argv,
    candidate_object_argv,
    emit_bitcode,
    executed_functions,
    exempt_cold_startup_functions,
    instrumentation_argv,
    instrumented_run_argv,
    link_candidate,
    keep_startup_profile,
    merge_profile_batch,
    parse_compiler_runtime,
    outline_ir_argv,
    profile_use_argv,
    reject_profile_outputs,
    remove_profile_records,
    unoptimized_bitcode_argv,
    validate_archive_unchanged,
    validate_bitcode_hash,
    validate_candidate_size,
    verify_release_safe_ir,
    zig_build_argv,
    zig_build_env,
)
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display


class PgsoPipelineTests(unittest.TestCase):
    def test_temporal_order_binds_real_text_symbols_and_accounts_for_unmapped_names(self) -> None:
        ordered, evidence = map_temporal_symbols(
            "# Ordered 4 functions\n# fx\nalpha\nbeta\nalias\nmissing\n",
            "_alpha T 0 0\nl_beta t 8 0\nl_alias t 8 0\n_missing d 20 0\n",
        )
        self.assertEqual(("_alpha", "l_beta"), ordered)
        self.assertEqual(4, evidence["profile_functions"])
        self.assertEqual(3, len(evidence["bindings"]))
        self.assertEqual(["missing"], evidence["unmapped_symbols"])

    def test_temporal_order_preserves_symbol_names_with_spaces(self) -> None:
        ordered, _ = map_temporal_symbols("# Ordered 1 functions\nname with spaces\n", "l_name with spaces t 0 0\n")
        self.assertEqual(("l_name with spaces",), ordered)

    def test_temporal_order_leaves_out_names_the_linker_cannot_match(self) -> None:
        # The v0.0.19 release run ordered a cold_blob symbol whose name holds
        # raw blob bytes; Apple ld placed it last and the order check failed.
        blob = 'LazyPack("browser_callback","\u008dV[o\u00db6")'
        ordered, evidence = map_temporal_symbols(
            f"# Ordered 3 functions\nalpha\n{blob}\nbeta\n",
            f"_alpha T 0 0\nl_{blob} t 8 0\nl_beta t 10 0\n",
        )
        self.assertEqual(("_alpha", "l_beta"), ordered)
        self.assertEqual([f"l_{blob}"], evidence["unorderable_symbols"])

    def test_outlined_helpers_follow_profile_rank_in_one_dense_cluster(self) -> None:
        ir = self.root / "outlined.ll"
        ir.write_text(
            "define private void @hot() {\n"
            "  call void @outlined_ir_func_2()\n"
            "  ret void\n"
            "}\n"
            "define internal void @\"cold path\"() {\n"
            "  call void @outlined_ir_func_1()\n"
            "  ret void\n"
            "}\n"
            "define internal void @outlined_ir_func_2() {\n"
            "  call void @outlined_ir_func_0()\n"
            "  ret void\n"
            "}\n"
            "define internal void @outlined_ir_func_0() { ret void }\n"
            "define internal void @outlined_ir_func_1() { ret void }\n"
            "define internal void @outlined_ir_func_3() { ret void }\n"
        )
        symbols = (
            "_hot T 10 0\n"
            "l_cold path t 20 0\n"
            "_outlined_ir_func_0 t 30 0\n"
            "_outlined_ir_func_1 t 40 0\n"
            "_outlined_ir_func_2 t 50 0\n"
            "_outlined_ir_func_3 t 60 0\n"
            "_ordinary t 70 0\n"
        )

        ordered, evidence = order_outlined_ir_helpers(
            ("_hot", "l_cold path"),
            symbols,
            ir,
        )

        self.assertEqual(
            (
                "_hot",
                "l_cold path",
                "_outlined_ir_func_0",
                "_outlined_ir_func_2",
                "_outlined_ir_func_1",
                "_outlined_ir_func_3",
            ),
            ordered,
        )
        self.assertEqual(
            {
                "outlined_helpers": 4,
                "profile_ranked_outlined_helpers": 3,
            },
            evidence,
        )

    def test_llvm_function_name_decodes_backslashes_quotes_and_high_bytes(self) -> None:
        from scripts.pgso.pipeline import parse_llvm_function_name

        # Includes a literal backslash followed by hex digits (`\\8d`), a quote
        # escape (`\22`), a Zig-style `\x8d` escape (`\\x8d`), and UTF-8 bytes >= 0x80.
        expected = r'core.shared.cold_blob.LazyBlob("blob"[0..4],"\x8d\8d' + "\u0347\u00e9" + '")'
        ir_line = (
            'define internal fastcc void @"'
            r'core.shared.cold_blob.LazyBlob(\22blob\22[0..4],\22\\x8d\\8d\CD\87\C3\A9\22)'
            '"() unnamed_addr #12 {\n'
        )
        self.assertEqual(expected, parse_llvm_function_name(ir_line))
        self.assertEqual("plain.name_1$2", parse_llvm_function_name("define void @plain.name_1$2() {\n"))
        self.assertEqual("dash-name", parse_llvm_function_name("define void @dash-name() {\n"))
        self.assertEqual(
            "actual_target",
            parse_llvm_function_name(
                'define internal %"core.Wrap(@import(\\22std\\22))" @actual_target() #0 {\n'
            ),
        )
        self.assertEqual(
            "actual_target",
            parse_llvm_function_name(
                'define internal %"trailing\\\\" @actual_target() #0 {\n'
            ),
        )

        ir = self.root / "escaped-profile-use.ll"
        ir.write_text(
            ir_line
            + "  call void @outlined_ir_func_0()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @outlined_ir_func_0() { ret void }\n",
            encoding="utf-8",
        )
        symbols = (
            f"l_{expected} t 10 0\n"
            "_outlined_ir_func_0 t 20 0\n"
        )
        ordered, evidence = order_outlined_ir_helpers((f"l_{expected}",), symbols, ir)
        self.assertEqual((f"l_{expected}", "_outlined_ir_func_0"), ordered)
        self.assertEqual({"outlined_helpers": 1, "profile_ranked_outlined_helpers": 1}, evidence)

        for bad_line in (
            "define void @() {\n",
            'define void @"bad\\ZZ"() {\n',
            'define void @"bad\\ZZ"() section "@fake(" #0 {\n',
            'define void () section "@fake(" #0 {\n',
            'define void @"dangling\\"() {\n',
            'define void @"bad_utf8_\\8D\\FF"() {\n',
        ):
            with self.subTest(bad_line=bad_line), self.assertRaises(PgsoError):
                parse_llvm_function_name(bad_line)

    def test_llvm_function_name_round_trips_through_real_llvm_dis(self) -> None:
        from scripts.pgso.pipeline import parse_llvm_function_name

        llvm_bin = pathlib.Path(os.environ.get("FX_PGSO_LLVM_BIN", "/opt/homebrew/opt/llvm@22/bin"))
        llvm_as = llvm_bin / "llvm-as"
        llvm_dis = llvm_bin / "llvm-dis"
        if not llvm_as.is_file() or not llvm_dis.is_file():
            self.skipTest("pinned LLVM 22 llvm-as/llvm-dis not installed")

        original = r'cold_blob.LazyBlob("pack",\x8d\8d\22' + "\u0347\u00e9)"
        encoded = "".join(
            "\\\\"
            if byte == 0x5C
            else (chr(byte) if 0x20 <= byte <= 0x7E and byte != 0x22 else f"\\{byte:02X}")
            for byte in original.encode("utf-8")
        )
        src_ll = self.root / "roundtrip.ll"
        bc = self.root / "roundtrip.bc"
        src_ll.write_text(
            '%"core.Wrap(@import(\\22std\\22))" = type { i8 }\n'
            f'define internal %"core.Wrap(@import(\\22std\\22))" @"{encoded}"() {{\n'
            '  ret %"core.Wrap(@import(\\22std\\22))" zeroinitializer\n'
            "}\n",
            encoding="utf-8",
        )
        subprocess.run([str(llvm_as), str(src_ll), "-o", str(bc)], check=True)
        disassembled = subprocess.run(
            [str(llvm_dis), str(bc), "-o", "-"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        define_lines = [line for line in disassembled.splitlines() if line.startswith("define ")]
        self.assertEqual(1, len(define_lines), disassembled)
        self.assertIn("\\\\", define_lines[0])
        self.assertIn("\\22", define_lines[0])
        self.assertEqual(original, parse_llvm_function_name(define_lines[0]))

    def test_temporal_order_prepends_startup_order_and_allows_exempted_profile_gaps(self) -> None:
        ordered, evidence = map_temporal_symbols(
            "# Ordered 4 functions\n# fx\nbeta\ngamma\n",
            "_startup_first T 0 0\nl_beta t 8 0\nl_gamma t 10 0\n",
            startup_order_text="startup_first\nbeta\n",
        )
        self.assertEqual(("_startup_first", "l_beta", "l_gamma"), ordered)
        self.assertEqual(3, evidence["profile_functions"])
        self.assertEqual([], evidence["unmapped_symbols"])
        for order_text, startup_text in (
            ("# Ordered 1 functions\nbeta\ngamma\n", "startup_first\n"),
            ("# Ordered 10 functions\nbeta\ngamma\n", ""),
            ("# Ordered 10 functions\nbeta\ngamma\n", "# comment only\n\n"),
            ("# Ordered 10 functions\nbeta\ngamma\n", "startup_first\nstartup_first\n"),
            ("# Ordered 100 functions\n", "startup_first\n"),
        ):
            with self.subTest(order_text=order_text, startup_text=startup_text), self.assertRaises(PgsoError):
                map_temporal_symbols(
                    order_text,
                    "_startup_first T 0 0\nl_beta t 8 0\nl_gamma t 10 0\n",
                    startup_order_text=startup_text,
                )

    def test_macos_optional_startup_order_requires_nonempty_regular_file_when_present(self) -> None:
        from scripts.pgso import macos

        self.assertIsNone(macos._read_optional_startup_order(self.paths))
        self.paths.startup_order.write_text("startup_first\n", encoding="utf-8")
        self.assertEqual("startup_first\n", macos._read_optional_startup_order(self.paths))
        for kind in ("empty", "dir", "symlink"):
            sub_paths = PipelinePaths.create(self.root / f"mac-startup-{kind}")
            if kind == "empty":
                sub_paths.startup_order.write_text("", encoding="utf-8")
            elif kind == "dir":
                sub_paths.startup_order.mkdir()
            else:
                sub_paths.startup_order.symlink_to(sub_paths.logs / "missing.txt")
            with self.subTest(kind=kind), self.assertRaises(PgsoError):
                macos._read_optional_startup_order(sub_paths)

    def test_temporal_order_rejects_ambiguous_empty_or_malformed_input(self) -> None:
        for order, symbols in (
            ("# Ordered 1 functions\nalpha\n", "_alpha T 0 0\nl_alpha t 8 0\n"),
            ("# Ordered 1 functions\nalpha\n", "_alpha T 0 0\n_alpha T 8 0\n"),
            ("# Ordered 1 functions\nmissing\n", "_alpha T 0 0\n"),
            ("# Ordered 2 functions\nalpha\n", "_alpha T 0 0\n"),
            ("# Ordered 2 functions\nalpha\nalpha\n", "_alpha T 0 0\n"),
            ("# Ordered 0 functions\n", "_alpha T 0 0\n"),
            ("# Ordered 1 functions\nalpha\n", "[truncated output]\n"),
        ):
            with self.subTest(order=order, symbols=symbols), self.assertRaises(PgsoError):
                map_temporal_symbols(order, symbols)

    def test_link_map_proves_applied_order_in_the_original_object(self) -> None:
        link_map = (
            f"# Object files:\n[ 1] {self.paths.profile_use_object}\n[ 2] /runtime.o\n"
            "# Sections:\n0x1000 0x18 __TEXT __text\n0x2000 0x10 __TEXT __const\n"
            "# Symbols:\n0x1000 0x8 [ 1] _alpha\n0x1000 0x0 [ 1] l_alias\n"
            "0x1008 0x10 [ 1] l_beta\n0x10 0x100 [ 2] l_beta\n"
            "0x2000 0x8 [ 1] 8-byte-literal\n0x2008 0x8 [ 1] 8-byte-literal\n"
            "# Dead Stripped Symbols:\n<<dead>> 0x8 [ 1] l_removed\n"
        )
        self.assertEqual(
            {"ordered_sections": 2, "ordered_bytes": 24, "linker_removed_symbols": ["l_removed"]},
            validate_temporal_link_map(link_map, self.paths.profile_use_object, ("l_alias", "l_beta", "l_removed")),
        )
        for names in (("l_beta", "_alpha"), ("unknown",), ("l_alias", "_alpha")):
            with self.subTest(names=names), self.assertRaises(PgsoError):
                validate_temporal_link_map(link_map, self.paths.profile_use_object, names)
        with self.assertRaises(PgsoError):
            validate_temporal_link_map(link_map, self.root / "other.o", ("_alpha",))

    def test_link_map_accepts_apple_ld_deduplicated_ordered_symbols(self) -> None:
        obj = self.paths.profile_use_object
        # Local folded symbol (l_dup_b at rank 1) promotes surviving atom (l_dup_a at rank 3)
        # ahead of l_mid (rank 2); Apple ld emits a 0-byte [0] alias and marks [1] <<dead>>.
        promoted_map = (
            f"# Object files:\n[  0] linker synthesized\n[  1] {obj}\n"
            "# Sections:\n0x1000 0x48 __TEXT __text\n"
            "# Symbols:\n"
            "0x1000 0x20 [  1] _main\n"
            "0x1020 0x18 [  1] l_dup_a\n"
            "0x1020 0x00 [  0] l_dup_b\n"
            "0x1038 0x10 [  1] l_mid\n"
            "# Dead Stripped Symbols:\n"
            "<<dead>> 0x18 [  1] l_dup_b\n"
        )
        self.assertEqual(
            {"ordered_sections": 3, "ordered_bytes": 0x48, "linker_removed_symbols": ["l_dup_b"]},
            validate_temporal_link_map(promoted_map, obj, ("_main", "l_dup_b", "l_mid", "l_dup_a")),
        )
        # Folded ordered symbol merged into an unordered surviving atom stays removed.
        self.assertEqual(
            {"ordered_sections": 2, "ordered_bytes": 0x30, "linker_removed_symbols": ["l_dup_b"]},
            validate_temporal_link_map(promoted_map, obj, ("_main", "l_dup_b", "l_mid")),
        )
        # Folded earlier global symbol whose surviving later symbol stayed at its own rank.
        unpromoted_map = (
            f"# Object files:\n[  0] linker synthesized\n[  1] {obj}\n"
            "# Sections:\n0x1000 0x48 __TEXT __text\n"
            "# Symbols:\n"
            "0x1000 0x20 [  1] _main\n"
            "0x1020 0x10 [  1] _mid\n"
            "0x1030 0x18 [  1] _dup_a\n"
            "0x1030 0x00 [  0] _dup_b\n"
            "# Dead Stripped Symbols:\n"
            "<<dead>> 0x18 [  1] _dup_b\n"
        )
        self.assertEqual(
            {"ordered_sections": 3, "ordered_bytes": 0x48, "linker_removed_symbols": ["_dup_b"]},
            validate_temporal_link_map(unpromoted_map, obj, ("_main", "_dup_b", "_mid", "_dup_a")),
        )
        # Genuine misordering of non-folded symbols is still rejected.
        with self.assertRaises(PgsoError):
            validate_temporal_link_map(promoted_map, obj, ("_main", "l_mid", "l_dup_a"))
        # A [0] alias without a matching [1] <<dead>> record is not accepted as folded.
        stray_alias_map = promoted_map.split("# Dead Stripped Symbols:\n", 1)[0]
        with self.assertRaises(PgsoError):
            validate_temporal_link_map(stray_alias_map, obj, ("_main", "l_dup_b", "l_mid", "l_dup_a"))

    def test_link_map_and_minos_fields_stay_on_their_line(self) -> None:
        obj = self.paths.profile_use_object
        good = (
            f"# Object files:\n[ 1] {obj}\n# Sections:\n0x1000 0x8 __TEXT __text\n"
            "# Symbols:\n0x1000 0x8 [ 1] _alpha\n"
        )
        self.assertEqual(1, validate_temporal_link_map(good, obj, ("_alpha",))["ordered_sections"])
        for invalid in (
            good.replace("0x1000 0x8 __TEXT __text\n", "0x1000\n0x8\n__TEXT\n__text\n"),
            good.replace(f"[ 1] {obj}\n", f"[\n 1] {obj}\n"),
        ):
            with self.subTest(invalid=invalid), self.assertRaises(PgsoError):
                validate_temporal_link_map(invalid, obj, ("_alpha",))
        self.assertEqual("26.0", macos._parse_minos("      minos 26.0\n"))
        # minos and its version fill one whole line, so a path or a longer
        # value that holds them does not count.
        self.assertEqual("15.0", macos._parse_minos("  name /tmp/minos 1.2/libfoo.dylib (offset 24)\n      minos 15.0\n"))
        for invalid in ("      minos 13.0_bad\n", "      minos 13.0 x\n", "  name /tmp/minos 1.2/lib.dylib\n"):
            with self.subTest(invalid=invalid), self.assertRaises(PgsoError):
                macos._parse_minos(invalid)
        with self.assertRaises(PgsoError):
            macos._parse_minos("      minos\n 26.0\n")

    def test_apple_ld_system_stub_drops_only_arm64e_x1_targets(self) -> None:
        stub = (
            "--- !tapi-tbd\n"
            "targets:         [ x86_64-macos, arm64e-macos, \n"
            "                   arm64e.x1-macos, arm64e.x1-maccatalyst ]\n"
            "install-name:    '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n"
            "  - targets:         [ arm64e.x1-macos, arm64e-macos ]\n"
            "    symbols:         [ _a, _b ]\n"
        )
        self.assertEqual(
            "--- !tapi-tbd\n"
            "targets:         [ x86_64-macos, arm64e-macos ]\n"
            "install-name:    '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n"
            "  - targets:         [ arm64e-macos ]\n"
            "    symbols:         [ _a, _b ]\n",
            apple_ld_system_stub(stub),
        )
        older = "targets:         [ x86_64-macos, arm64e-macos ]\n"
        self.assertEqual(older, apple_ld_system_stub(older))
        for invalid in (
            "  - targets:         [ arm64e.x1-macos, arm64e.x1-maccatalyst ]\n",
            "    symbols:         [ _arm64e.x1 ]\n",
        ):
            with self.subTest(invalid=invalid), self.assertRaises(PgsoError):
                apple_ld_system_stub(invalid)

    def test_temporal_link_preserves_the_control_platform_and_original_object(self) -> None:
        runtime = self.root / "libcompiler_rt_zcu.o"
        contract = MacosLinkContract(1, "13.3", "26.4", 16 * 1024 * 1024, ())
        toolchain = self.replace_toolchain(sdk_version="15.5")
        stub = self.root / "linked" / "libSystem.tbd"
        command = temporal_candidate_link_argv(toolchain, self.paths, runtime, contract, stub)
        self.assertEqual(str(self.toolchain.tools.apple_ld), command[0])
        platform = command.index("-platform_version")
        self.assertEqual(("macos", "13.3", "26.4"), command[platform + 1:platform + 4])
        self.assertIn(str(self.paths.profile_use_object), command)
        self.assertIn(str(runtime), command)
        self.assertNotIn(str(self.paths.instrumented_object), command)
        self.assertNotIn(str(self.toolchain.profile_runtime), command)
        self.assertEqual("1000000", command[command.index("-stack_size") + 1])
        self.assertIn(str(stub), command)
        self.assertNotIn(str(toolchain.tools.zig_darwin_sdk / "libSystem.tbd"), command)
        self.assertIn(str(self.paths.logs / "candidate-order.txt"), command)
        for flag in (
            "-order_file",
            "-deduplicate",
            "-no_function_starts",
            "-no_compact_unwind",
            "-map",
        ):
            self.assertIn(flag, command)
        self.assertNotIn("-no_deduplicate", command)
        probe_paths = dataclasses.replace(
            self.paths, profile_use_object=self.paths.candidate / "runtime-probe.o"
        )
        expected_probe_base = candidate_link_argv(self.toolchain, probe_paths)
        probe = candidate_runtime_probe_argv(self.toolchain, self.paths)
        self.assertEqual(expected_probe_base, tuple(arg for arg in probe if arg != "-###"))
        self.assertNotIn(str(self.paths.profile_use_object), probe)
        self.assertEqual(1, probe.count("-###"))
        self.assertIn("-O2", probe)
        self.assertIn("-s", probe)

    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(
            prefix="fx-pgso-pipeline-"
        )
        self.root = pathlib.Path(self.temporary_directory.name)
        self.paths = PipelinePaths.create(self.root / "run")
        self.toolchain = self.make_toolchain()
        self.spec = ArtifactSpec(repo_root=self.root / "repo")

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    # Path.glob gives no profiles for a profile folder it cannot list. In
    # verify_candidate that would let reject_profile_outputs pass without
    # seeing a profile the candidate wrote.

    def profile_run(self, folder: pathlib.Path, name: str, *, write: bool, lock_after: bool = False):
        """A fake run_checked: the `help` run, or any run but `--version`,
        writes `folder/name` when `write`, and then sets `folder` to mode 000
        when `lock_after`."""

        def run(argv, **_kwargs):
            if argv[-1] != "--version" and write:
                (folder / name).write_bytes(b"profile")
                if lock_after:
                    folder.chmod(0)
            stdout = "0.1\n" if argv[-1] == "--version" else "Usage: fx\n"
            return runner.CommandResult(argv=tuple(argv), returncode=0, stdout=stdout, stderr="", elapsed_seconds=0.1)

        return run

    def test_a_candidate_profile_folder_that_cannot_be_listed_is_named(self) -> None:
        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import mode_holds, unlistable_folder

        folder = self.paths.candidate_profiles
        self.paths.candidate_binary.write_bytes(b"candidate")
        toolchain = mock.Mock()
        toolchain.platform.SIZE_CEILING_MIB = 100.0
        profile = folder / "candidate-1.profraw"
        message = f"could not read candidate profile folder: {folder}: Permission denied"

        def verify(run):
            with mock.patch.object(pipeline, "run_checked", run):
                return pipeline.verify_candidate(toolchain, self.paths, {})

        for case, when in (("before the run", lambda: True), ("after the candidate wrote a profile", profile.exists)):
            with self.subTest(case=case):
                with unlistable_folder(folder, when), self.assertRaises(PgsoError) as raised:
                    verify(self.profile_run(folder, profile.name, write=True))
                self.assertEqual(message, str(raised.exception))
            profile.unlink(missing_ok=True)
        probe = self.root / "probe"
        probe.mkdir()
        probe.chmod(0)
        holds = mode_holds(lambda: os.listdir(probe))
        probe.chmod(0o755)
        if holds:
            with self.subTest(case="a real mode 000 folder after the candidate wrote a profile"):
                try:
                    with self.assertRaises(PgsoError) as raised:
                        verify(self.profile_run(folder, profile.name, write=True, lock_after=True))
                finally:
                    folder.chmod(0o755)
                self.assertEqual(message, str(raised.exception))
            profile.unlink(missing_ok=True)
        with self.subTest(case="a profile the candidate wrote"):
            with self.assertRaises(PgsoError) as raised:
                verify(self.profile_run(folder, profile.name, write=True))
            self.assertEqual(f"candidate created profile output: {profile}", str(raised.exception))
        profile.unlink()
        self.assertEqual("0.1", verify(self.profile_run(folder, profile.name, write=False)).version_output)

    def test_an_instrumented_profile_folder_that_cannot_be_listed_is_named(self) -> None:
        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import unlistable_folder

        folder = self.paths.raw_profiles
        self.paths.instrumented_binary.write_bytes(b"instrumented")
        profile = folder / "smoke-1.profraw"

        def collect(run):
            with mock.patch.object(pipeline, "run_checked", run):
                return pipeline.collect_instrumented_profile(self.toolchain, self.paths, training_argv=("help",), training_name="smoke")

        message = f"could not read raw profile folder: {folder}: Permission denied"
        for case, when in (("before the run", lambda: True), ("after the run wrote a profile", profile.exists)):
            with self.subTest(case=case):
                with unlistable_folder(folder, when), self.assertRaises(PgsoError) as raised:
                    collect(self.profile_run(folder, profile.name, write=True))
                self.assertEqual(message, str(raised.exception))
            profile.unlink(missing_ok=True)
        self.assertEqual((profile,), collect(self.profile_run(folder, profile.name, write=True)))
        profile.unlink()
        with self.assertRaises(PgsoError) as raised:
            collect(self.profile_run(folder, profile.name, write=False))
        self.assertEqual("instrumented smoke must create one raw profile; found 0", str(raised.exception))

    def test_open_reconstructs_an_existing_artifact_layout(self) -> None:
        marker = self.paths.bitcode
        marker.write_bytes(b"bitcode")

        reopened = PipelinePaths.open(self.paths.root)

        self.assertEqual(self.paths, reopened)
        self.assertEqual(b"bitcode", reopened.bitcode.read_bytes())

    def make_toolchain(self, **changes: pathlib.Path) -> Toolchain:
        tool_root = self.root / "tools"
        tool_root.mkdir(exist_ok=True)
        defaults = {
            "zig": tool_root / "zig",
            "llvm_bin": tool_root,
            "opt": tool_root / "opt",
            "llc": tool_root / "llc",
            "llvm_profdata": tool_root / "llvm-profdata",
            "llvm_ar": tool_root / "llvm-ar",
            "llvm_nm": tool_root / "llvm-nm",
            "llvm_link": tool_root / "llvm-link",
            "llvm_split": tool_root / "llvm-split",
            "clang": tool_root / "clang",
            "libllvm": self.root / "libLLVM.dylib",
            "ir_size": tool_root / "ir_size.py",
            "platform": macos,
            "tools": macos.Tools(
                apple_ld=tool_root / "ld",
                apple_ld_version="1167.5",
                strip=tool_root / "strip",
                codesign=tool_root / "codesign",
                otool=tool_root / "otool",
                xcrun=tool_root / "xcrun",
                sdk=self.root / "MacOSX.sdk",
                sdk_version="26.4",
                zig_darwin_sdk=self.root / "ZigDarwin.sdk",
                zig_sdk_version="26.4",
            ),
            "profile_runtime": self.root / "libclang_rt.profile_osx.a",
            "zig_version": "0.17.0",
            "llvm_version": "22.1.8",
            "target": "aarch64-macos",
            "host_arch": "arm64",
        }
        defaults.update(changes)
        return Toolchain(**defaults)

    def replace_toolchain(self, **changes: object) -> Toolchain:
        """`self.toolchain` with `changes`; macOS tool fields go to its tools."""
        tool_fields = {field.name for field in dataclasses.fields(macos.Tools)}
        tools = {name: value for name, value in changes.items() if name in tool_fields}
        shared = {name: value for name, value in changes.items() if name not in tool_fields}
        return dataclasses.replace(
            self.toolchain,
            tools=dataclasses.replace(self.toolchain.tools, **tools),
            **shared,
        )

    def write_executable(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text(f"#!/usr/bin/python3\n{body}\n")
        path.chmod(0o755)
        return path

    def write_ir_size(self, actions: pathlib.Path, *, output: bytes = b"BC\xc0\xdestaged") -> pathlib.Path:
        return self.write_executable(
            "fake-ir-size",
            f"""import json,pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('ir_size ' + ' '.join(sys.argv[1:]) + '\\n')
if 'dropped-outputs' in sys.argv:
    print('{{"callers": [], "instances": [], "outlined_functions": 0}}')
    sys.exit(0)
if 'check-outlined' not in sys.argv:
    pathlib.Path(sys.argv[-1]).write_bytes({output!r})
if 'run-passes' in sys.argv:
    passes = [sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i] == '--pass']
    print(json.dumps({{"pass": "run-passes", "passes": {{name: {{"pass": name}} for name in passes}}}}))
else:
    print('{{}}')""",
        )

    def write_bitcode_zig(
        self,
        actions: pathlib.Path,
        *,
        rerun_output: bytes = b"BC\xc0\xdezig",
        stdout_before: str = "",
        stderr_before: str = "",
    ) -> pathlib.Path:
        """`zig build pgso-ir --verbose` checks the no-emit twin, writes its
        cache manifest, and prints `stdout_before` and `stderr_before`, then
        its compile; that compile run again writes `rerun_output` to its
        `--verbose-llvm-bc` path."""
        return self.write_executable(
            "bitcode-zig",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('zig ' + ' '.join(sys.argv[1:]) + '\\n')
if sys.argv[1] == 'build':
    cache = pathlib.Path(sys.argv[sys.argv.index('--cache-dir') + 1])
    (cache / 'h').mkdir(parents=True, exist_ok=True)
    (cache / 'h' / 'manifest').write_bytes(b'manifest-v1')
    sys.stdout.write({stdout_before!r})
    sys.stderr.write({stderr_before!r})
    sys.stderr.write('info(verbose): ' + sys.argv[0] + ' build-exe -Osafe -Mroot=src/main.zig -fno-emit-bin --name fx --listen=-\\n')
else:
    out = [a for a in sys.argv if a.startswith('--verbose-llvm-bc=')][0].split('=', 1)[1]
    pathlib.Path(out).write_bytes({rerun_output!r})""",
        )

    def test_emitted_bitcode_outlines_helpers_before_identity_is_recorded(self) -> None:
        actions = self.root / "emit-actions"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_bitcode_zig(actions),
            ir_size=self.write_ir_size(actions),
        )
        self.spec.repo_root.mkdir(parents=True)

        digest = emit_bitcode(toolchain, self.spec, self.paths)

        self.assertEqual(b"BC\xc0\xdestaged", self.paths.bitcode.read_bytes())
        self.assertEqual(sha256_file(self.paths.bitcode), digest)
        lines = actions.read_text().splitlines()
        self.assertEqual(3, len(lines))
        self.assertTrue(lines[0].startswith("zig build pgso-ir "))
        self.assertTrue(lines[0].endswith(" --verbose"))
        self.assertEqual(
            f"zig build-exe -Osafe -Mroot=src/main.zig --name fx -fno-emit-bin --verbose-llvm-bc={self.paths.bitcode}",
            lines[1],
        )
        self.assertEqual(
            f"ir_size --libllvm {toolchain.libllvm} outline-helpers "
            f"{self.paths.bitcode} {self.paths.bitcode}.staged",
            lines[2],
        )
        self.assertFalse(self.paths.bitcode.with_name("fx.bc.staged").exists())
        emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest)

    def test_build_control_and_bitcode_emits_both_in_one_compile_pass(self) -> None:
        actions = self.root / "combined-actions"
        zig = self.write_executable(
            "combined-zig",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('zig ' + ' '.join(sys.argv[1:]) + '\\n')
if sys.argv[1] == 'build':
    cache = pathlib.Path(sys.argv[sys.argv.index('--cache-dir') + 1])
    (cache / 'h').mkdir(parents=True, exist_ok=True)
    (cache / 'h' / 'manifest').write_bytes(b'hash-v1')
    sys.stderr.write(
        'info(verbose): ' + sys.argv[0]
        + ' build-exe -Osafe -Mroot=src/main.zig -fno-emit-bin'
        + ' --cache-dir ' + str(cache) + ' --name fx --listen=-\\n'
    )
else:
    bin_out = [a for a in sys.argv if a.startswith('-femit-bin=')][0].split('=', 1)[1]
    bc_out = [a for a in sys.argv if a.startswith('--verbose-llvm-bc=')][0].split('=', 1)[1]
    pathlib.Path(bin_out).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(bin_out).write_bytes(b'control-bin')
    pathlib.Path(bc_out).write_bytes(b'BC\\xc0\\xdeunoptimized')""",
        )
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=zig,
            ir_size=self.write_ir_size(actions),
        )
        self.spec.repo_root.mkdir(parents=True)

        control, digest = build_control_and_bitcode(toolchain, self.spec, self.paths)

        self.assertEqual(self.paths.control_binary, control)
        self.assertEqual(b"control-bin", control.read_bytes())
        self.assertEqual(b"BC\xc0\xdestaged", self.paths.bitcode.read_bytes())
        self.assertEqual(sha256_file(self.paths.bitcode), digest)
        lines = actions.read_text().splitlines()
        self.assertEqual(3, len(lines))
        self.assertTrue(lines[0].startswith("zig build pgso-ir "))
        self.assertIn(f"-femit-bin={self.paths.control_binary}", lines[1])
        self.assertIn(f"--verbose-llvm-bc={self.paths.bitcode}", lines[1])
        self.assertIn(f"--cache-dir {self.paths.control_cache}", lines[1])
        self.assertNotIn("-fno-emit-bin", lines[1])
        # Second emit_bitcode reuses the cached unoptimized bitcode without running zig build-exe again.
        self.assertEqual(digest, emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest))
        compiles = [line for line in actions.read_text().splitlines() if line.startswith("zig build-exe ")]
        self.assertEqual(1, len(compiles))

    @staticmethod
    def interrupted_move(moved):
        """pipeline.move_file raises KeyboardInterrupt for each move whose
        source `moved(source)` picks, as Ctrl+C right after the step that
        wrote the staged file."""
        from scripts.pgso import pipeline

        real_move = pipeline.move_file

        def move(source: pathlib.Path, destination: pathlib.Path, what: str) -> None:
            if moved(source):
                raise KeyboardInterrupt
            real_move(source, destination, what)

        return mock.patch.object(pipeline, "move_file", move)

    def test_emitted_bitcode_leaves_no_staged_file_after_an_interrupt(self) -> None:
        # kept.staged and bitcode.staged do not stay after an error or Ctrl+C
        # between the write and the move.
        actions = self.root / "emit-interrupt"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_bitcode_zig(actions),
            ir_size=self.write_ir_size(actions),
        )
        self.spec.repo_root.mkdir(parents=True)
        cache = self.paths.ir_cache / "pgso-unoptimized"

        def staged() -> list[pathlib.Path]:
            folders = (cache, self.paths.bitcode.parent)
            return sorted(path for folder in folders if folder.is_dir() for path in folder.iterdir() if path.name.endswith(".staged"))

        for case, moved in (
            ("the kept copy", lambda source: source.parent == cache),
            ("the outlined bitcode", lambda source: source == self.paths.bitcode.with_name(self.paths.bitcode.name + ".staged")),
        ):
            with self.subTest(case=case):
                with self.interrupted_move(moved), self.assertRaises(KeyboardInterrupt):
                    emit_bitcode(toolchain, self.spec, self.paths)
                self.assertEqual([], staged())

    def test_emitted_bitcode_reports_a_left_kept_copy_once(self) -> None:
        # copy_file already ends its error with "; the partial copy ... could
        # not be removed", so remove_left_file adds no second note for the
        # same file.
        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import full_disk

        actions = self.root / "emit-once"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_bitcode_zig(actions),
            ir_size=self.write_ir_size(actions),
        )
        self.spec.repo_root.mkdir(parents=True)
        cache = self.paths.ir_cache / "pgso-unoptimized"

        def is_staged(path: pathlib.Path) -> bool:
            return path.parent == cache and path.name.endswith(".staged")

        real_unlink = pathlib.Path.unlink

        def refused_unlink(path, *args, **kwargs):
            if is_staged(path):
                raise PermissionError(13, "Permission denied", str(path))
            return real_unlink(path, *args, **kwargs)

        def staged() -> list[pathlib.Path]:
            return sorted(path for path in cache.iterdir() if is_staged(path)) if cache.is_dir() else []

        def clear() -> None:
            for path in staged():
                real_unlink(path)

        refusing = mock.patch.object(pathlib.Path, "unlink", refused_unlink)
        with self.subTest(case="a partial copy that cannot be removed"):
            with full_disk(is_staged), refusing, self.assertRaises(PgsoError) as raised:
                emit_bitcode(toolchain, self.spec, self.paths)
            [left] = staged()
            self.assertEqual(
                f"could not write kept unoptimized bitcode: {left}: No space left on device; the partial copy {left} could not be removed",
                str(raised.exception),
            )
            self.assertEqual([], getattr(raised.exception, "__notes__", []))
            clear()
        with self.subTest(case="a partial copy that is removed"):
            with full_disk(is_staged), self.assertRaises(PgsoError) as raised:
                emit_bitcode(toolchain, self.spec, self.paths)
            self.assertEqual([], getattr(raised.exception, "__notes__", []))
            self.assertEqual([], staged())
        failed_move = mock.patch.object(pipeline, "move_file", side_effect=PgsoError("could not write kept unoptimized bitcode: moved"))
        with self.subTest(case="a whole copy whose move failed and that cannot be removed"):
            with failed_move, refusing, self.assertRaises(PgsoError) as raised:
                emit_bitcode(toolchain, self.spec, self.paths)
            [left] = staged()
            self.assertEqual([f"the temporary staged unoptimized bitcode {left} could not be removed"], raised.exception.__notes__)
            clear()
        with self.subTest(case="a whole copy whose move failed"):
            failed_again = mock.patch.object(pipeline, "move_file", side_effect=PgsoError("could not write kept unoptimized bitcode: moved"))
            with failed_again, self.assertRaises(PgsoError) as raised:
                emit_bitcode(toolchain, self.spec, self.paths)
            self.assertEqual([], getattr(raised.exception, "__notes__", []))
            self.assertEqual([], staged())

    def test_apply_profile_leaves_no_no_outline_bitcode_after_an_interrupt(self) -> None:
        toolchain = self.profile_use_toolchain(self.root / "no-outline-interrupt.log")
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        self.paths.startup_order.write_text("startup.cold\nstartup.shared\n")
        marked = self.paths.profile_use_base_bitcode.with_name(self.paths.profile_use_base_bitcode.name + ".no-outline.bc")
        with self.interrupted_move(lambda source: source == marked), self.assertRaises(KeyboardInterrupt):
            apply_profile(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
                no_outline_functions=self.paths.startup_order,
            )
        self.assertFalse(marked.exists())

    def test_emitted_bitcode_accepts_the_darwin_bitcode_wrapper(self) -> None:
        actions = self.root / "emit-wrapper"
        wrapped = b"\xde\xc0\x17\x0bwrapped"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_bitcode_zig(actions),
            ir_size=self.write_ir_size(actions, output=wrapped),
        )
        self.spec.repo_root.mkdir(parents=True)

        digest = emit_bitcode(toolchain, self.spec, self.paths)

        self.assertEqual(wrapped, self.paths.bitcode.read_bytes())
        self.assertEqual(sha256_file(self.paths.bitcode), digest)

    def test_emitted_bitcode_is_the_module_zig_generated_not_the_optimized_one(self) -> None:
        # Zig 0.17.1's -femit-llvm-bc is optimized, and LLVM's writer wraps
        # Darwin bitcode, which Zig's own writer never does.
        actions = self.root / "emit-optimized"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_bitcode_zig(actions, rerun_output=b"\xde\xc0\x17\x0boptimized"),
            ir_size=self.write_ir_size(actions),
        )
        self.spec.repo_root.mkdir(parents=True)

        with self.assertRaisesRegex(PgsoError, "was not written by Zig"):
            emit_bitcode(toolchain, self.spec, self.paths)

    def test_emitted_bitcode_never_keeps_the_installed_optimized_module(self) -> None:
        actions = self.root / "emit-missing"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_executable(
                "no-rerun-zig",
                f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('zig ' + ' '.join(sys.argv[1:]) + '\\n')
if sys.argv[1] == 'build':
    cache = pathlib.Path(sys.argv[sys.argv.index('--cache-dir') + 1])
    (cache / 'h').mkdir(parents=True, exist_ok=True)
    (cache / 'h' / 'manifest').write_bytes(b'manifest-v1')
    prefix = pathlib.Path(sys.argv[sys.argv.index('--prefix') + 1])
    (prefix / 'pgso').mkdir(parents=True, exist_ok=True)
    (prefix / 'pgso' / 'fx.bc').write_bytes(b'BC\\xc0\\xdeoptimized')
    sys.stderr.write('info(verbose): ' + sys.argv[0] + ' build-exe -fno-emit-bin --listen=-\\n')""",
            ),
            ir_size=self.write_ir_size(actions),
        )
        self.spec.repo_root.mkdir(parents=True)

        with self.assertRaisesRegex(PgsoError, "ReleaseSafe LLVM bitcode"):
            emit_bitcode(toolchain, self.spec, self.paths)
        self.assertFalse(self.paths.bitcode.exists())

    def test_emitted_bitcode_rejects_pgso_ir_output_it_only_saw_the_end_of(self) -> None:
        # pgso-ir must print exactly one compile that emits bitcode. When the
        # capture keeps only the tail of either stream, an earlier one can be
        # cut off, and the one left would pass that check.
        earlier_compile = "info(verbose): zig build-exe -Mroot=src/other.zig -femit-llvm-bc --listen=-\n"
        self.spec.repo_root.mkdir(parents=True)
        for stream in ("stdout", "stderr"):
            with self.subTest(stream=stream):
                actions = self.root / f"emit-truncated-{stream}"
                cut_off = {f"{stream}_before": earlier_compile + "x" * 2048 + "\n"}
                toolchain = dataclasses.replace(
                    self.toolchain,
                    zig=self.write_bitcode_zig(actions, **cut_off),
                    ir_size=self.write_ir_size(actions),
                )

                with self.assertRaisesRegex(PgsoError, "found 2"):
                    emit_bitcode(toolchain, self.spec, self.paths)
                actions.unlink()
                with mock.patch.object(runner, "MAX_CAPTURED_OUTPUT_CHARS", 1024):
                    with self.assertRaisesRegex(PgsoError, "pgso-ir output was truncated"):
                        emit_bitcode(toolchain, self.spec, self.paths)

                lines = actions.read_text().splitlines()
                self.assertEqual(1, len(lines))
                self.assertTrue(lines[0].startswith("zig build pgso-ir "))

    def write_unreproducible_zig(self, actions: pathlib.Path, *, new_result_each_build: bool = False) -> pathlib.Path:
        """Like Zig 0.17.1: the printed compile writes different bytes on every
        run. `pgso-ir` keeps the same cache manifest each time, as on a cache
        hit, unless `new_result_each_build` is set."""
        counter = self.root / "build-counter"
        return self.write_executable(
            "unreproducible-zig",
            f"""import os,pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('zig ' + ' '.join(sys.argv[1:]) + '\\n')
if sys.argv[1] == 'build':
    count = pathlib.Path({str(counter)!r})
    n = int(count.read_text()) + 1 if count.exists() else 1
    count.write_text(str(n))
    cache = pathlib.Path(sys.argv[sys.argv.index('--cache-dir') + 1])
    (cache / 'h').mkdir(parents=True, exist_ok=True)
    result = str(n) if {new_result_each_build!r} else 'cached'
    (cache / 'h' / 'manifest').write_bytes(b'manifest-' + result.encode())
    sys.stderr.write('info(verbose): ' + sys.argv[0] + ' build-exe -Mroot=src/main.zig -fno-emit-bin --listen=-\\n')
else:
    out = [a for a in sys.argv if a.startswith('--verbose-llvm-bc=')][0].split('=', 1)[1]
    pathlib.Path(out).write_bytes(b'BC\\xc0\\xde' + os.urandom(16))""",
        )

    def write_passthrough_ir_size(self) -> pathlib.Path:
        return self.write_executable(
            "passthrough-ir-size",
            """import pathlib,sys
pathlib.Path(sys.argv[-1]).write_bytes(pathlib.Path(sys.argv[-2]).read_bytes())
print('{}')""",
        )

    def test_a_later_emit_of_the_same_pgso_ir_result_matches_the_first(self) -> None:
        # The distributed and benchmark flows emit twice in one run and
        # require the same hash; Zig 0.17.1's compile is not reproducible.
        actions = self.root / "emit-twice"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_unreproducible_zig(actions),
            ir_size=self.write_passthrough_ir_size(),
        )
        self.spec.repo_root.mkdir(parents=True)

        digest = emit_bitcode(toolchain, self.spec, self.paths)
        self.assertEqual(digest, emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest))

        compiles = [line for line in actions.read_text().splitlines() if line.startswith("zig build-exe ")]
        self.assertEqual(1, len(compiles))

    def test_a_new_pgso_ir_result_compiles_the_module_again(self) -> None:
        actions = self.root / "emit-new-result"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_unreproducible_zig(actions, new_result_each_build=True),
            ir_size=self.write_passthrough_ir_size(),
        )
        self.spec.repo_root.mkdir(parents=True)

        digest = emit_bitcode(toolchain, self.spec, self.paths)
        with self.assertRaisesRegex(PgsoError, "bitcode identity mismatch"):
            emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest)

        compiles = [line for line in actions.read_text().splitlines() if line.startswith("zig build-exe ")]
        self.assertEqual(2, len(compiles))

    def test_the_kept_unoptimized_bitcode_copies_name_their_side(self) -> None:
        # A failed copy of the kept module names its side, not a raw
        # shutil.copyfile error.
        import re

        from scripts.pgso.tests.test_unreadable_paths import full_disk, mode_holds, refused_open

        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_unreproducible_zig(self.root / "emit-kept"),
            ir_size=self.write_passthrough_ir_size(),
        )
        self.spec.repo_root.mkdir(parents=True)
        kept_folder = self.paths.ir_cache / "pgso-unoptimized"

        def staged_kept(path: pathlib.Path) -> bool:
            return path.parent == kept_folder and path.name.endswith(".bc.staged")

        with self.subTest(case="keep the module"):
            with full_disk(staged_kept), self.assertRaises(PgsoError) as raised:
                emit_bitcode(toolchain, self.spec, self.paths)
            self.assertRegex(
                str(raised.exception),
                rf"^could not write kept unoptimized bitcode: {re.escape(str(kept_folder))}/[0-9a-f]{{64}}\.bc\.staged: No space left on device$",
            )
            self.assertEqual([], list(kept_folder.iterdir()))
        digest = emit_bitcode(toolchain, self.spec, self.paths)
        (kept,) = kept_folder.iterdir()
        message = f"could not read kept unoptimized bitcode: {kept}: Permission denied"
        with self.subTest(case="use the kept module"):
            with refused_open(kept), self.assertRaises(PgsoError) as raised:
                emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest)
            self.assertEqual(message, str(raised.exception))
        kept.chmod(0)
        try:
            if mode_holds(lambda: kept.open("rb").close()):
                with self.subTest(case="a real mode 000 kept module"):
                    with self.assertRaises(PgsoError) as raised:
                        emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest)
                    self.assertEqual(message, str(raised.exception))
        finally:
            kept.chmod(0o644)
        self.assertEqual(digest, emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest))

    def test_a_kept_unoptimized_bitcode_that_cannot_be_checked_is_not_skipped(self) -> None:
        # A bare kept.is_file() raises a raw PermissionError on Python 3.12
        # and 3.13, and on 3.14 it is False, so the module would compile
        # again with no word.
        import os

        from scripts.pgso.tests.test_unreadable_paths import denied, mode_holds, unsearchable_on_3_14

        actions = self.root / "emit-kept-check"
        toolchain = dataclasses.replace(
            self.toolchain,
            zig=self.write_unreproducible_zig(actions),
            ir_size=self.write_passthrough_ir_size(),
        )
        self.spec.repo_root.mkdir(parents=True)
        kept_folder = self.paths.ir_cache / "pgso-unoptimized"
        digest = emit_bitcode(toolchain, self.spec, self.paths)
        (kept,) = kept_folder.iterdir()
        message = f"could not read kept unoptimized bitcode: {kept}: Permission denied"

        def compiles() -> int:
            return sum(line.startswith("zig build-exe ") for line in actions.read_text().splitlines())

        for name, patch in (("is_file", lambda: denied("is_file", kept)), ("3.14", lambda: unsearchable_on_3_14(kept))):
            with self.subTest(case=name):
                with patch(), self.assertRaises(PgsoError) as raised:
                    emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest)
                self.assertEqual(message, str(raised.exception))
                self.assertEqual(1, compiles())
        kept_folder.chmod(0)
        try:
            if mode_holds(lambda: os.stat(kept)):
                with self.subTest(case="a real mode 000 kept folder"):
                    with self.assertRaises(PgsoError) as raised:
                        emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest)
                    self.assertEqual(message, str(raised.exception))
                    self.assertEqual(1, compiles())
        finally:
            kept_folder.chmod(0o755)
        self.assertEqual(digest, emit_bitcode(toolchain, self.spec, self.paths, expected_sha256=digest))
        self.assertEqual(1, compiles())

    def test_unoptimized_bitcode_argv_reruns_the_one_printed_compile(self) -> None:
        bitcode = pathlib.Path("/tmp/out/fx.bc")
        output = (
            "info(verbose): /z/zig build-exe --name configurer -Mroot=configurer.zig --listen=-\n"
            "info(verbose): /z/zig build-exe -Osafe -Mroot=src/main.zig -femit-llvm-bc -femit-bin=x --cache-dir /c --listen=-\n"
        )
        self.assertEqual(
            ("/z/zig", "build-exe", "-Osafe", "-Mroot=src/main.zig", "--cache-dir", "/c", "-fno-emit-bin", f"--verbose-llvm-bc={bitcode}"),
            unoptimized_bitcode_argv(output, bitcode),
        )
        test_output = "info(verbose): /z/zig test -Osafe -Mroot=src/main.zig -femit-llvm-bc --listen=-\n"
        self.assertEqual(
            ("/z/zig", "test", "-Osafe", "-Mroot=src/main.zig", "--test-no-exec", "-fno-emit-bin", f"--verbose-llvm-bc={bitcode}"),
            unoptimized_bitcode_argv(test_output, bitcode),
        )

    def test_unoptimized_bitcode_argv_reads_a_colored_compile_line(self) -> None:
        # Under CLICOLOR_FORCE=1, Zig 0.17.1 colors `info` and `(verbose): `
        # even into a pipe.
        colored_prefix = "\x1b[32m\x1b[1minfo\x1b[0m\x1b[2m\x1b[1m(verbose): \x1b[0m"
        bitcode = pathlib.Path("/tmp/out/fx.bc")
        output = colored_prefix + "/z/zig build-exe -Osafe -Mroot=src/main.zig -femit-llvm-bc --cache-dir /c --listen=-\n"
        self.assertEqual(
            ("/z/zig", "build-exe", "-Osafe", "-Mroot=src/main.zig", "--cache-dir", "/c", "-fno-emit-bin", f"--verbose-llvm-bc={bitcode}"),
            unoptimized_bitcode_argv(output, bitcode),
        )

    def test_unoptimized_bitcode_argv_rejects_output_it_cannot_trust(self) -> None:
        bitcode = pathlib.Path("/tmp/out/fx.bc")
        line = "info(verbose): /z/zig build-exe -femit-llvm-bc --listen=-"
        for output, message in (
            ("", "found 0"),
            ("info(verbose): /z/zig build-exe -Mroot=a.zig --listen=-", "found 0"),
            (line + "\n" + line, "found 2"),
            ("info(verbose): /z/zig build-exe -femit-llvm-bc", "unexpected pgso-ir compile"),
            ("info(verbose): /z/zig build-exe -femit-llvm-bc=a.bc --listen=-", "unexpected pgso-ir compile"),
        ):
            with self.subTest(output=output), self.assertRaisesRegex(PgsoError, message):
                unoptimized_bitcode_argv(output, bitcode)

    def test_emitted_bitcode_rejects_a_failed_or_invalid_helper_pass(self) -> None:
        actions = self.root / "emit-failures"
        self.spec.repo_root.mkdir(parents=True)
        failing = self.write_executable(
            "failing-ir-size",
            "import sys\nsys.stderr.write('ir_size: no out-of-line helper matched')\nsys.exit(1)",
        )
        for ir_size, message in (
            (failing, "failed with exit code 1"),
            (self.write_ir_size(actions, output=b"not bitcode"), "invalid LLVM bitcode header"),
        ):
            with self.subTest(message=message):
                toolchain = dataclasses.replace(
                    self.toolchain,
                    zig=self.write_bitcode_zig(actions),
                    ir_size=ir_size,
                )
                with self.assertRaisesRegex(PgsoError, message):
                    emit_bitcode(toolchain, self.spec, self.paths)

    def test_benchmark_profile_use_rewrites_sparse_constants(self) -> None:
        actions = self.root / "benchmark-actions"
        opt = self.write_executable(
            "benchmark-opt",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('opt ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'bitcode')""",
        )
        paths = PipelinePaths.create(self.root / "run-bench", selector="ui_activity")
        toolchain = dataclasses.replace(
            self.toolchain,
            opt=opt,
            ir_size=self.write_ir_size(actions),
        )
        paths.bitcode.write_bytes(b"same bitcode")
        paths.merged_profile.write_bytes(b"profile")

        result = apply_profile(toolchain, paths, sha256_file(paths.bitcode))

        self.assertEqual(paths.profile_use_bitcode, result)
        lines = actions.read_text().splitlines()
        self.assertEqual(9, len(lines))
        self.assertIn(f"-passes={PROFILE_PREPARATION_PASSES},default<O2>,mergefunc ", lines[0])
        self.assertTrue(lines[0].endswith(f"-o {paths.profile_use_base_bitcode}"))
        base = paths.profile_use_base_bitcode
        expanded = base.with_name(base.name + ".expanded.bc")
        swapped = base.with_name(base.name + ".swapped.bc")
        widened = base.with_name(base.name + ".widened.bc")
        self.assertIn(f"expand-constant-exprs {base} {expanded}", lines[1])
        self.assertIn(f"swap-compares {expanded} {swapped}", lines[2])
        self.assertIn(f"widen-constants {swapped} {widened}", lines[3])
        self.assertIn(f"-passes=iroutliner {widened} -o {paths.profile_use_bitcode}", lines[4])
        self.assertTrue(lines[5].endswith(f"dropped-outputs {paths.profile_use_bitcode}"))
        self.assertTrue(lines[6].endswith(f"check-outlined {paths.profile_use_bitcode}"))
        pre_merge = paths.profile_use_bitcode.with_name(paths.profile_use_bitcode.name + ".size-pre-merge")
        self.assertIn(
            f"--pass sparse-constants --pass overlay-constants --pass zero-fill-globals --pass compact-error-names run-passes {paths.profile_use_bitcode} {pre_merge}",
            lines[7],
        )
        self.assertIn(f"-passes=globaldce {pre_merge} -o {paths.profile_use_bitcode}", lines[8])

    def test_profile_use_stops_when_the_outliner_folds_a_nested_constant(self) -> None:
        actions = self.root / "folded-actions"
        opt = self.write_executable(
            "folded-opt",
            """import pathlib,sys
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'bitcode')""",
        )
        ir_size = self.write_executable(
            "folded-ir-size",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('ir_size ' + ' '.join(sys.argv[1:]) + '\\n')
if 'dropped-outputs' in sys.argv:
    print('{{"callers": [], "instances": [], "outlined_functions": 0}}')
    sys.exit(0)
if 'check-outlined' in sys.argv:
    sys.stderr.write('ir_size: IR outliner miscompiled an outlined function: outlined_ir_func_3: constant expression with a parameter operand')
    sys.exit(1)
pathlib.Path(sys.argv[-1]).write_bytes(b'BC\\xc0\\xdestaged')
print('{{}}')""",
        )
        paths = PipelinePaths.create(self.root / "run-folded", selector="ui_activity")
        toolchain = dataclasses.replace(self.toolchain, opt=opt, ir_size=ir_size)
        paths.bitcode.write_bytes(b"same bitcode")
        paths.merged_profile.write_bytes(b"profile")

        with self.assertRaisesRegex(PgsoError, "failed with exit code 1"):
            apply_profile(toolchain, paths, sha256_file(paths.bitcode))
        self.assertNotIn("sparse-constants", actions.read_text())

    def outline_with_drops(self, drops: list[list[str]]) -> tuple[list[str], pathlib.Path]:
        """Run the outlining path with a fake outliner whose nth result drops
        the outputs of a function called from `drops[n]`."""
        actions = self.root / "drop-actions"
        state = self.root / "drop-state"
        opt = self.write_executable(
            "drop-opt",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('opt ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'BC\\xc0\\xdeoutlined')""",
        )
        ir_size = self.write_executable(
            "drop-ir-size",
            f"""import json,pathlib,sys
args = sys.argv[3:]
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('ir_size ' + ' '.join(args) + '\\n')
    if 'no-outline' in args:
        stream.write('excluded ' + pathlib.Path(args[args.index('--functions') + 1]).read_text().replace('\\n', ' ') + '\\n')
state = pathlib.Path({str(state)!r})
seen = int(state.read_text()) if state.exists() else 0
drops = {drops!r}
if 'dropped-outputs' in args:
    callers = drops[seen] if seen < len(drops) else []
    state.write_text(str(seen + 1))
    instances = [{{'function': 'outlined_ir_func_7', 'blocks': ['output_block_1_0'], 'stores_to_parameter': True, 'callers': callers}}] if callers else []
    print(json.dumps({{'callers': callers, 'instances': instances, 'outlined_functions': 3}}))
    sys.exit(0)
if 'check-outlined' in args:
    if drops[seen - 1] if seen <= len(drops) else []:
        sys.stderr.write('ir_size: IR outliner miscompiled an outlined function: outlined_ir_func_7')
        sys.exit(1)
    print('{{}}')
    sys.exit(0)
pathlib.Path(args[-1]).write_bytes(b'BC\\xc0\\xdestaged')
print('{{}}')""",
        )
        toolchain = dataclasses.replace(self.toolchain, opt=opt, ir_size=ir_size)
        source = self.paths.profile_use_base_bitcode
        source.write_bytes(b"BC\xc0\xdebase")
        try:
            _outline_without_folded_constants(toolchain, self.paths, source, self.paths.outlined_bitcode, "drops")
        finally:
            lines = actions.read_text().splitlines()
        return lines, source.with_name(source.name + ".widened.bc")

    def test_outlining_excludes_callers_of_dropped_outputs_and_outlines_again(self) -> None:
        lines, widened = self.outline_with_drops([["caller.b", "caller.a"], []])

        outlines = [line for line in lines if line.startswith("opt ")]
        self.assertEqual(2, len(outlines))
        self.assertIn(f"-passes=iroutliner {widened} -o ", outlines[0])
        excluded = widened.with_name(widened.name + ".excluded.bc")
        self.assertIn(f"-passes=iroutliner {excluded} -o ", outlines[1])
        self.assertIn("excluded caller.b caller.a ", lines)
        no_outline = next(line for line in lines if " no-outline " in line)
        self.assertTrue(no_outline.endswith(f"no-outline {widened} {excluded}"))
        self.assertTrue(lines[-1].endswith(f"check-outlined {self.paths.outlined_bitcode}"))
        rounds = json.loads((self.paths.logs / "outline-rounds-drops.json").read_text())
        self.assertEqual(["caller.b", "caller.a"], rounds["excluded"])
        self.assertEqual([1, 2], [entry["round"] for entry in rounds["rounds"]])
        self.assertEqual(["caller.b", "caller.a"], rounds["rounds"][0]["excluded"])
        self.assertEqual("outlined_ir_func_7", rounds["rounds"][0]["dropped_outputs"][0]["function"])
        self.assertEqual([], rounds["rounds"][1]["dropped_outputs"])
        for log in ("outline-drops-round-2", "dropped-outputs-drops-round-2", "no-outline-drops-round-1"):
            self.assertTrue((self.paths.logs / f"{log}.json").is_file(), log)

    def test_outlining_stops_immediately_when_first_round_is_clean(self) -> None:
        lines, _widened = self.outline_with_drops([[]])

        self.assertEqual(1, sum(line.startswith("opt ") for line in lines))
        self.assertEqual(0, sum(" no-outline " in line for line in lines))
        self.assertTrue(lines[-1].endswith(f"check-outlined {self.paths.outlined_bitcode}"))
        rounds = json.loads((self.paths.logs / "outline-rounds-drops.json").read_text())
        self.assertEqual([], rounds["excluded"])
        self.assertEqual([1], [entry["round"] for entry in rounds["rounds"]])

    def test_outlining_converges_in_five_rounds_and_stops_at_once(self) -> None:
        drops = [[f"caller.{number}"] for number in range(4)] + [[]]
        lines, _widened = self.outline_with_drops(drops)

        self.assertEqual(5, sum(line.startswith("opt ") for line in lines))
        self.assertEqual(4, sum(" no-outline " in line for line in lines))
        self.assertTrue(lines[-1].endswith(f"check-outlined {self.paths.outlined_bitcode}"))
        rounds = json.loads((self.paths.logs / "outline-rounds-drops.json").read_text())
        self.assertEqual(["caller.0", "caller.1", "caller.2", "caller.3"], rounds["excluded"])
        self.assertEqual([1, 2, 3, 4, 5], [entry["round"] for entry in rounds["rounds"]])
        self.assertEqual([], rounds["rounds"][-1]["dropped_outputs"])

    def test_outlining_fails_closed_when_outputs_are_still_dropped_after_the_last_round(self) -> None:
        self.assertEqual(8, IR_OUTLINER_ROUNDS)
        drops = [[f"caller.{number}"] for number in range(9)]

        with self.assertRaisesRegex(PgsoError, "failed with exit code 1"):
            self.outline_with_drops(drops)

        lines = (self.root / "drop-actions").read_text().splitlines()
        self.assertEqual(IR_OUTLINER_ROUNDS, sum(line.startswith("opt ") for line in lines))
        self.assertEqual(IR_OUTLINER_ROUNDS - 1, sum(" no-outline " in line for line in lines))
        self.assertTrue(lines[-1].endswith(f"check-outlined {self.paths.outlined_bitcode}"))
        rounds = json.loads((self.paths.logs / "outline-rounds-drops.json").read_text())
        self.assertEqual([f"caller.{number}" for number in range(IR_OUTLINER_ROUNDS - 1)], rounds["excluded"])
        self.assertEqual([], rounds["rounds"][-1]["excluded"])
        self.assertEqual([f"caller.{IR_OUTLINER_ROUNDS - 1}"], rounds["rounds"][-1]["dropped_outputs"][0]["callers"])

    def test_outlining_rejects_a_dropped_outputs_result_it_cannot_read(self) -> None:
        opt = self.write_executable(
            "unread-opt",
            """import pathlib,sys
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'BC\\\\xc0\\\\xdeoutlined')""",
        )
        source = self.paths.profile_use_base_bitcode
        source.write_bytes(b"BC\xc0\xdebase")
        for name, printed in (
            ("list", "[1, 2]"),
            ("text", "not json"),
            ("caller", '{"callers": [7], "instances": [], "outlined_functions": 1}'),
        ):
            with self.subTest(name):
                ir_size = self.write_executable(
                    f"unread-ir-size-{name}",
                    f"""import sys
if 'dropped-outputs' in sys.argv:
    print({printed!r})
    sys.exit(0)
print('{{}}')""",
                )
                toolchain = dataclasses.replace(self.toolchain, opt=opt, ir_size=ir_size)
                with self.assertRaisesRegex(PgsoError, "dropped-outputs printed no"):
                    _outline_excluding_dropped_outputs(toolchain, self.paths, source, self.paths.outlined_bitcode, name)

    def test_profile_pipelines_use_the_exact_accepted_flags(self) -> None:
        self.assertEqual(
            (
                "--disable-vp",
                "--runtime-counter-relocation",
                "--pgo-temporal-instrumentation",
                "-pgo-kind=pgo-instr-gen-pipeline",
                "-passes=function(sroa,instcombine<no-verify-fixpoint>,loop-unroll-full,instcombine<no-verify-fixpoint>,simplifycfg),default<O2>",
            ),
            GENERATION_FLAGS,
        )
        self.assertEqual(
            (
                "--disable-vp",
                "-pgo-kind=pgo-instr-use-pipeline",
                "-pgo-cold-func-opt=minsize",
                "-profile-summary-cutoff-cold=600000",
                "-passes=function(sroa,instcombine<no-verify-fixpoint>,loop-unroll-full,instcombine<no-verify-fixpoint>,simplifycfg),default<O2>,mergefunc",
            ),
            USE_FLAGS,
        )
        self.assertEqual(("-passes=iroutliner",), IR_OUTLINER_FLAGS)
        self.assertEqual(
            (
                "-passes=internalize,globalopt,ipsccp,deadargelim,constmerge,globaldce,mergefunc",
            ),
            OUTLINE_CLEANUP_FLAGS,
        )
        self.assertEqual(("-passes=globaldce",), SPARSE_CLEANUP_FLAGS)
        self.assertEqual(
            ("-internalize-public-api-list=main,_mh_execute_header,__pgso_inflate_once,__pgso_inflate_once_ro,__pgso_patch_ptrs",),
            macos.public_api_flags(self.toolchain, self.paths),
        )
        self.assertEqual(
            (
                "--disable-vp",
                "-pgo-kind=pgo-instr-use-pipeline",
                "-pgo-cold-func-opt=minsize",
                "-profile-summary-cutoff-cold=990000",
                "-passes=function(sroa,instcombine<no-verify-fixpoint>,loop-unroll-full,instcombine<no-verify-fixpoint>,simplifycfg),default<O2>,mergefunc",
            ),
            BENCHMARK_USE_FLAGS,
        )
        self.assertEqual(
            (
                "-machine-outliner-reruns=1",
                "-homogeneous-prolog-epilog",
            ),
            FX_CODEGEN_FLAGS,
        )
        self.assertEqual(
            (
                str(self.toolchain.opt),
                *GENERATION_FLAGS,
                f"-profile-file={self.paths.raw_profile_pattern}",
                str(self.paths.bitcode),
                "-o",
                str(self.paths.instrumented_bitcode),
            ),
            instrumentation_argv(self.toolchain, self.paths),
        )
        self.assertEqual(
            (
                str(self.toolchain.opt),
                *USE_FLAGS,
                f"-profile-file={self.paths.merged_profile}",
                str(self.paths.bitcode),
                "-o",
                str(self.paths.profile_use_base_bitcode),
            ),
            profile_use_argv(self.toolchain, self.paths),
        )
        benchmark_paths = PipelinePaths.create(
            self.root / "benchmark-run",
            selector="ui_activity",
        )
        self.assertEqual(
            (
                str(self.toolchain.opt),
                *BENCHMARK_USE_FLAGS,
                f"-profile-file={benchmark_paths.merged_profile}",
                str(benchmark_paths.bitcode),
                "-o",
                str(benchmark_paths.profile_use_base_bitcode),
            ),
            profile_use_argv(self.toolchain, benchmark_paths),
        )
        self.assertEqual(
            (
                str(self.toolchain.opt),
                *USE_FLAGS,
                f"-profile-file={benchmark_paths.merged_profile}",
                str(benchmark_paths.bitcode),
                "-o",
                str(benchmark_paths.profile_use_base_bitcode),
            ),
            profile_use_argv(
                self.toolchain,
                benchmark_paths,
                production_flags=True,
            ),
        )
        mapped_profile = self.paths.profiles / "production.profdata"
        self.assertEqual(
            f"-profile-file={mapped_profile}",
            profile_use_argv(
                self.toolchain,
                self.paths,
                mapped_profile,
            )[len(USE_FLAGS) + 1],
        )
        source = self.paths.profile_use_base_bitcode
        self.assertEqual(
            (
                str(self.toolchain.opt),
                *IR_OUTLINER_FLAGS,
                str(source),
                "-o",
                str(self.paths.outlined_bitcode),
            ),
            outline_ir_argv(self.toolchain, source, self.paths.outlined_bitcode),
        )
        self.assertEqual(
            (
                str(self.toolchain.opt),
                "-passes=internalize,globalopt,ipsccp,deadargelim,constmerge,globaldce,mergefunc",
                "-internalize-public-api-list=main,_mh_execute_header,__pgso_inflate_once,__pgso_inflate_once_ro,__pgso_patch_ptrs",
                str(self.paths.outlined_bitcode),
                "-o",
                str(self.paths.profile_use_bitcode),
            ),
            cleanup_outlined_ir_argv(self.toolchain, self.paths),
        )
        self.assertEqual(
            (str(self.paths.instrumented_binary), "help"),
            instrumented_run_argv(self.paths, ("help",)),
        )
        self.assertEqual(
            (str(self.paths.instrumented_binary),),
            instrumented_run_argv(self.paths, ()),
        )

    def test_zig_build_arguments_pin_release_safe_target_and_caches(self) -> None:
        control = zig_build_argv(
            self.toolchain,
            self.spec,
            self.paths,
            emit_ir=False,
        )
        ir = zig_build_argv(
            self.toolchain,
            self.spec,
            self.paths,
            emit_ir=True,
        )

        self.assertEqual((str(self.toolchain.zig), "build"), control[:2])
        self.assertNotIn("pgso-ir", control)
        self.assertIn("-Dtarget=aarch64-macos", control)
        self.assertIn("-Doptimize=ReleaseSafe", control)
        self.assertIn("-Dupdate-channel=stable", control)
        self.assertIn("pgso-ir", ir)
        self.assertIn("-Dpgso-artifact=fx", ir)
        self.assertNotEqual(
            control[control.index("--cache-dir") + 1],
            ir[ir.index("--cache-dir") + 1],
        )
        self.assertNotIn("--global-cache-dir", control)
        self.assertEqual(
            str(self.paths.global_cache),
            zig_build_env(self.paths)["ZIG_GLOBAL_CACHE_DIR"],
        )

    def test_build_instrumented_splits_bitcode_and_compiles_shards_in_parallel(self) -> None:
        from scripts.pgso.pipeline import build_instrumented

        opt = self.write_executable(
            "split-inst-opt",
            """import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
out.write_bytes(b'BC\\xc0\\xdeinst')""",
        )
        llvm_split = self.write_executable(
            "split-inst-split",
            """import pathlib, sys
n = int([a for a in sys.argv if a.startswith('-j=')][0].split('=', 1)[1])
prefix = sys.argv[sys.argv.index('-o') + 1]
for i in range(n):
    pathlib.Path(f'{prefix}{i}').write_bytes(f'shard-{i}'.encode())""",
        )
        llc = self.write_executable(
            "split-inst-llc",
            """import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
out.write_bytes(b'obj:' + pathlib.Path(sys.argv[-3]).read_bytes())""",
        )
        linked_objects: list[tuple[pathlib.Path, ...]] = []

        def fake_link(_tc, paths, _control, *, objects=None):
            linked_objects.append(tuple(objects or ()))
            paths.instrumented_binary.write_bytes(b"inst-bin")

        platform = types.SimpleNamespace(link_instrumented=fake_link)
        toolchain = dataclasses.replace(
            self.toolchain,
            opt=opt,
            llc=llc,
            llvm_split=llvm_split,
            platform=platform,
        )
        self.paths.bitcode.write_bytes(b"BC\xc0\xdeseed")
        raw = self.paths.raw_profiles / "help-1.profraw"
        raw.write_bytes(b"raw")

        with mock.patch("scripts.pgso.pipeline.collect_instrumented_profile", return_value=(raw,)):
            generated = build_instrumented(toolchain, self.paths, {}, llc_shards=4)

        self.assertEqual((raw,), generated)
        self.assertEqual(1, len(linked_objects))
        self.assertEqual(4, len(linked_objects[0]))
        self.assertEqual(
            [f"fx.{i}.o" for i in range(4)],
            [obj.name for obj in linked_objects[0]],
        )
        self.assertTrue(all(obj.read_bytes() == f"obj:shard-{i}".encode() for i, obj in enumerate(linked_objects[0])))
        # NO_COLOR wins over CLICOLOR_FORCE, so the commands `emit_bitcode`
        # reads come without color.
        with mock.patch.dict(os.environ, {"CLICOLOR_FORCE": "1"}):
            self.assertEqual("1", zig_build_env(self.paths)["NO_COLOR"])

    def test_pipeline_paths_can_share_external_zig_global_cache(self) -> None:
        shared_global = self.root / "shared-global-cache"
        bench_paths = PipelinePaths.create(
            self.root / "bench-shared",
            selector="file_index",
            global_cache=shared_global,
        )
        self.assertEqual(shared_global.resolve(), bench_paths.global_cache)
        self.assertTrue(bench_paths.global_cache.is_dir())
        self.assertEqual(
            str(shared_global.resolve()),
            zig_build_env(bench_paths)["ZIG_GLOBAL_CACHE_DIR"],
        )
        reopened = PipelinePaths.open(
            bench_paths.root,
            selector="file_index",
            global_cache=shared_global,
        )
        self.assertEqual(shared_global.resolve(), reopened.global_cache)

    def test_pipeline_paths_bad_external_global_cache_leaves_output_retryable(self) -> None:
        bad_cache = self.root / "not-a-directory"
        bad_cache.write_text("file", encoding="utf-8")
        good_cache = self.root / "good-global-cache"

        # Case 1: output directory does not exist yet.
        fresh_out = self.root / "retry-fresh"
        with self.assertRaises(PgsoError):
            PipelinePaths.create(fresh_out, selector="file_index", global_cache=bad_cache)
        self.assertFalse(fresh_out.exists())
        created = PipelinePaths.create(fresh_out, selector="file_index", global_cache=good_cache)
        self.assertEqual(good_cache.resolve(), created.global_cache)

        # Case 2: output directory already exists and is empty.
        empty_out = self.root / "retry-empty"
        empty_out.mkdir()
        with self.assertRaises(PgsoError):
            PipelinePaths.create(empty_out, selector="file_index", global_cache=bad_cache / "child")
        self.assertEqual([], list(empty_out.iterdir()))
        created_empty = PipelinePaths.create(empty_out, selector="file_index", global_cache=good_cache)
        self.assertEqual(good_cache.resolve(), created_empty.global_cache)

    def test_benchmark_artifacts_use_their_existing_build_owners_and_names(self) -> None:
        cases = (
            ("file_index", "bench-file-index", "file-index-bench", "file-index.bc"),
            (
                "ui_activity",
                "bench-ui-activity",
                "ui-activity-progress-bench",
                "ui-activity.bc",
            ),
            (
                "approval_review",
                "bench-approval-review",
                "approval-review-bench",
                "approval-review.bc",
            ),
            ("unit_tests", "install-test", "fx-test", "unit-tests.bc"),
        )
        for selector, build_step, binary_name, bitcode_name in cases:
            with self.subTest(selector=selector):
                spec = ArtifactSpec(repo_root=self.root / "repo", selector=selector)
                paths = PipelinePaths.create(
                    self.root / f"run-{selector}",
                    selector=selector,
                )
                control = zig_build_argv(
                    self.toolchain,
                    spec,
                    paths,
                    emit_ir=False,
                )
                ir = zig_build_argv(
                    self.toolchain,
                    spec,
                    paths,
                    emit_ir=True,
                )

                self.assertIn(build_step, control)
                self.assertIn(f"-Dpgso-artifact={selector}", ir)
                self.assertEqual(binary_name, paths.control_binary.name)
                self.assertEqual(bitcode_name, paths.bitcode.name)
                self.assertEqual(binary_name, paths.candidate_binary.name)

    def test_link_arguments_preserve_alignment_and_candidate_contract(self) -> None:
        compiler_runtime_object = self.root / "libcompiler_rt_zcu.o"
        instrumented = instrumented_link_argv(
            self.toolchain,
            self.paths,
            compiler_runtime_object,
            "13.0",
        )
        candidate = candidate_link_argv(self.toolchain, self.paths)
        candidate_object = candidate_object_argv(self.toolchain, self.paths)
        benchmark_paths = PipelinePaths.create(
            self.root / "benchmark-run",
            selector="file_index",
        )
        benchmark_object = candidate_object_argv(self.toolchain, benchmark_paths)
        measured_benchmark_object = candidate_object_argv(
            self.toolchain,
            benchmark_paths,
            production_flags=True,
        )

        for alignment in PROFILE_SECTION_ALIGNMENTS:
            self.assertIn(alignment, instrumented)
        self.assertIn(f"-Wl,-map,{self.paths.logs / 'instrumented-link.map'}", instrumented)
        self.assertIn("-mmacosx-version-min=13.0", instrumented)
        self.assertIn(str(self.toolchain.tools.sdk), instrumented)
        self.assertIn(str(self.toolchain.profile_runtime), instrumented)
        self.assertEqual(
            (
                str(self.toolchain.zig),
                "cc",
                "-target",
                "aarch64-macos",
                "-O2",
                "-fno-unwind-tables",
                "-Wl,-dead_strip",
                "-s",
                str(self.paths.profile_use_object),
                "-o",
                str(self.paths.candidate_binary),
                "-lc",
            ),
            candidate,
        )
        for flag in (*FX_CODEGEN_FLAGS, *FX_AARCH64_CODEGEN_FLAGS):
            self.assertIn(flag, candidate_object)
            self.assertNotIn(flag, benchmark_object)
            self.assertIn(flag, measured_benchmark_object)

    def test_candidate_object_flags_are_target_specific(self) -> None:
        from scripts.pgso import linux

        self.assertEqual(("-aarch64-min-jump-table-entries=10",), FX_AARCH64_CODEGEN_FLAGS)
        bench_paths = PipelinePaths.create(self.root / "target-bench", selector="file_index")
        for target, plat in (("aarch64-macos", macos), ("aarch64-linux", linux.ARM64)):
            with self.subTest(target=target):
                tc = self.replace_toolchain(target=target, platform=plat)
                self.assertIn("-aarch64-min-jump-table-entries=10", candidate_object_argv(tc, self.paths))
                self.assertNotIn("-aarch64-min-jump-table-entries=10", candidate_object_argv(tc, bench_paths))
                self.assertIn(
                    "-aarch64-min-jump-table-entries=10",
                    candidate_object_argv(tc, bench_paths, production_flags=True),
                )

        x86_tc = self.replace_toolchain(target="x86_64-linux", platform=linux.X86_64)
        for argv in (
            candidate_object_argv(x86_tc, self.paths),
            candidate_object_argv(x86_tc, bench_paths),
            candidate_object_argv(x86_tc, bench_paths, production_flags=True),
        ):
            self.assertNotIn("-aarch64-min-jump-table-entries=10", argv)

    def test_emit_candidate_object_forwards_jump_table_flag_to_outliner_suffix_asm(self) -> None:
        from scripts.pgso import linux
        from scripts.pgso.pipeline import emit_candidate_object

        for target, plat, triple in (
            ("aarch64-macos", macos, "aarch64-apple-macosx15.0.0"),
            ("aarch64-linux", linux.ARM64, "aarch64-unknown-linux-musl"),
        ):
            with self.subTest(target=target):
                run_paths = PipelinePaths.create(self.root / f"osfx-jt-{target}")
                run_paths.profile_use_bitcode.write_bytes(b"bc")
                run_paths.profile_use_ir.write_text(f'target triple = "{triple}"\n', encoding="utf-8")
                tc = self.replace_toolchain(
                    target=target,
                    platform=plat,
                    llvm_mc=self.root / "fake-llvm-mc",
                )
                seen_asm_argv: list[tuple[str, ...]] = []
                rewrite_calls: list[tuple[pathlib.Path, pathlib.Path]] = []

                def fake_run(argv, **kwargs):
                    out_path = pathlib.Path(argv[-1])
                    if "-filetype=asm" in argv:
                        seen_asm_argv.append(tuple(argv))
                        out_path.write_text(".text\n", encoding="utf-8")
                    else:
                        out_path.write_bytes(b"obj")
                    return types.SimpleNamespace(stdout="", stderr="")

                def fake_rewrite(raw_asm, rewritten_asm, **kwargs):
                    rewrite_calls.append((raw_asm, rewritten_asm))
                    rewritten_asm.write_text(".text\n", encoding="utf-8")
                    return {"rewritten_helpers": 1, "expected_cold_symbols": []}

                with (
                    mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_run),
                    mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=fake_rewrite),
                    mock.patch("scripts.pgso.outliner_suffix.verify_macho_cold_symbols"),
                ):
                    emit_candidate_object(tc, run_paths, enable_outliner_suffix=True)

                self.assertEqual(1, len(seen_asm_argv))
                self.assertIn("-filetype=asm", seen_asm_argv[0])
                self.assertIn("-aarch64-min-jump-table-entries=10", seen_asm_argv[0])
                self.assertEqual(1, len(rewrite_calls))
                self.assertTrue(run_paths.profile_use_object.exists())

    def candidate_tools(self):
        actions = self.root / "candidate-actions.txt"
        runtime = self.root / "libcompiler_rt.a"
        runtime.write_bytes(b"compiler runtime")
        self.toolchain.tools.zig_darwin_sdk.mkdir()
        (self.toolchain.tools.zig_darwin_sdk / "libSystem.tbd").write_bytes(b"system stub")
        (self.paths.compiler_runtime / "instrumented.o").write_bytes(b"instrumented runtime")
        self.paths.merged_profile.write_bytes(b"temporal profile")
        self.paths.control_binary.parent.mkdir(parents=True)
        self.paths.control_binary.write_bytes(b"control")
        artifact_tool = self.write_executable(
            "artifact-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('artifact ' + ' '.join(sys.argv[1:]) + '\\n')
output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
output.parent.mkdir(parents=True, exist_ok=True)
output.write_bytes(b'artifact')""",
        )
        strip = self.write_executable(
            "strip-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('strip ' + ' '.join(sys.argv[1:]) + '\\n')""",
        )
        codesign = self.write_executable(
            "codesign-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('codesign ' + ' '.join(sys.argv[1:]) + '\\n')""",
        )
        zig = self.write_executable(
            "zig-probe",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write(('probe-stub ' if '-c' in sys.argv else 'probe ') + ' '.join(sys.argv[1:]) + '\\n')
if '-c' in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'stub-obj')
else:
    assert '-###' in sys.argv and '-O2' in sys.argv and '-s' in sys.argv
    print('zig ld -platform_version macos 13.0.0 26.4 {runtime}')""",
        )
        otool = self.write_executable("otool", f"print({self.good_candidate_metadata().load_commands!r})")
        ar = self.write_executable(
            "ar-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('ar ' + ' '.join(sys.argv[1:]) + '\\n')
if sys.argv[1] == 't': print('libcompiler_rt_zcu.o')
elif sys.argv[1] == 'x': pathlib.Path('libcompiler_rt_zcu.o').write_bytes(b'optimized runtime object')
else: sys.exit(2)""",
        )
        profiler = self.write_executable(
            "profile-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('order ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text('# Ordered 1 functions\\n# fx\\nalpha\\n')""",
        )
        nm = self.write_executable(
            "nm-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('symbols ' + ' '.join(sys.argv[1:]) + '\\n')
print('_alpha T 0 0')""",
        )
        link_map = f"# Object files:\n[ 1] {self.paths.profile_use_object}\n# Sections:\n0x1000 0x8 __TEXT __text\n# Symbols:\n0x1000 0x8 [ 1] _alpha\n"
        linker = self.write_executable(
            "ld-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('link ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'artifact')
pathlib.Path(sys.argv[sys.argv.index('-map') + 1]).write_bytes({link_map!r}.encode() + b'\\x89 literal data\\n')""",
        )
        toolchain = self.replace_toolchain(
            zig=zig,
            otool=otool,
            apple_ld=linker,
            llvm_ar=ar,
            llvm_profdata=profiler,
            llvm_nm=nm,
            sdk_version="15.5",
            opt=artifact_tool,
            llc=artifact_tool,
            strip=strip,
            codesign=codesign,
        )
        self.paths.profile_use_bitcode.write_bytes(b'profile-use bitcode')
        return toolchain, actions, runtime

    def test_candidate_object_and_signing_contract(self) -> None:
        toolchain, actions, runtime = self.candidate_tools()
        link_candidate(
            toolchain,
            self.paths,
            require_release_safe_evidence=False,
        )

        self.assertEqual(
            [
                "artifact -S "
                f"{self.paths.profile_use_bitcode} -o "
                f"{self.paths.profile_use_ir}",
                "artifact -filetype=obj -O=2 "
                "-machine-outliner-reruns=1 -homogeneous-prolog-epilog "
                "-aarch64-min-jump-table-entries=10 "
                f"{self.paths.profile_use_bitcode} -o "
                f"{self.paths.profile_use_object}",
                "probe-stub cc -c -target aarch64-macos -O2 "
                f"{self.paths.candidate / 'runtime-probe.c'} -o "
                f"{self.paths.candidate / 'runtime-probe.o'}",
                "probe cc -### -target aarch64-macos -O2 -fno-unwind-tables -Wl,-dead_strip -s "
                f"{self.paths.candidate / 'runtime-probe.o'} -o "
                f"{self.paths.candidate_binary} -lc",
                f"ar t {runtime}",
                f"ar x {runtime}",
                f"order order {self.paths.merged_profile} -o {self.paths.logs / 'candidate-profile.order'}",
                f"symbols --defined-only --format=posix --radix=x {self.paths.profile_use_object}",
                "link " + " ".join(temporal_candidate_link_argv(
                    toolchain, self.paths,
                    self.paths.candidate_binary.parent / "compiler-runtime" / "libcompiler_rt_zcu.o",
                    self.good_link_contract(),
                    self.paths.candidate_binary.parent / "system-stub" / "libSystem.tbd",
                )[1:]),
                f"strip -S -x {self.paths.candidate_binary}",
                "codesign --force --sign - --options linker-signed "
                f"--pagesize 16384 {self.paths.candidate_binary}",
            ],
            actions.read_text().splitlines(),
        )
        self.assertEqual(b"compiler runtime", runtime.read_bytes())
        self.assertEqual(b"instrumented runtime", (self.paths.compiler_runtime / "instrumented.o").read_bytes())
        layout = json.loads((self.paths.logs / "candidate-layout.json").read_text())
        self.assertEqual("26.4", layout["sdk_version"])
        self.assertEqual("15.5", layout["sysroot_sdk_version"])
        self.assertEqual(
            sha256_file(self.paths.candidate_binary.parent / "system-stub" / "libSystem.tbd"),
            layout["linked_system_stub_sha256"],
        )
        self.assertEqual(16777216, layout["main_stack_size"])
        self.assertEqual(8, layout["ordered_bytes"])
        self.assertIn(
            sha256_file(runtime),
            (self.paths.logs / "candidate-layout.json").read_text(),
        )

    def test_temporal_link_retries_only_misordering_and_checks_the_second_map(self) -> None:
        toolchain, actions, _ = self.candidate_tools()
        self.paths.profile_use_object.write_bytes(b"object")
        self.paths.profile_use_ir.write_text("")
        obj = self.paths.profile_use_object
        header = f"# Object files:\n[ 1] {obj}\n# Sections:\n0x1000 0x10 __TEXT __text\n# Symbols:\n"
        correct = header + "0x1000 0x8 [ 1] _alpha\n0x1008 0x8 [ 1] _beta\n"
        reversed_order = header + "0x1000 0x8 [ 1] _beta\n0x1008 0x8 [ 1] _alpha\n"
        link_map = self.paths.logs / "candidate-link.map"
        first, second = reversed_order, correct

        def run(argv, **kwargs):
            result = runner.run_checked(argv, **kwargs)
            if argv[0] == str(toolchain.tools.apple_ld):
                link_map.write_text(first if "-deduplicate" in argv else second)
            return result

        with mock.patch.object(macos, "run_checked", side_effect=run), mock.patch.object(
            macos, "order_outlined_ir_helpers", return_value=(("_alpha", "_beta"), {}),
        ):
            macos._link_temporal_candidate(toolchain, self.paths)
            links = [s for s in actions.read_text().splitlines() if s.startswith("link ")]
            self.assertEqual(2, len(links))
            self.assertIn(" -deduplicate ", links[0])
            self.assertEqual(links[0].replace(" -deduplicate ", " -no_deduplicate "), links[1])
            layout = json.loads((self.paths.logs / "candidate-layout.json").read_text())
            self.assertFalse(layout["deduplicate"])
            self.assertIn("temporal function order", layout["deduplication_fallback"])
            self.assertEqual(sha256_file(link_map), layout["link_map_sha256"])
            self.assertEqual(16, layout["ordered_bytes"])
            self.assertEqual(reversed_order, (self.paths.logs / "candidate-link-deduplicated.map").read_text())

            second = reversed_order
            with self.assertRaisesRegex(PgsoError, "temporal function order"):
                macos._link_temporal_candidate(toolchain, self.paths)
            first, second = "broken map", correct
            with self.assertRaisesRegex(PgsoError, "incomplete candidate linker map"):
                macos._link_temporal_candidate(toolchain, self.paths)
            self.assertEqual(5, sum(line.startswith("link ") for line in actions.read_text().splitlines()))

    def zeroext_link(self, paths, target="aarch64-macos", *, production=False, fail="", timeouts=None):
        from scripts.pgso import pipeline

        original = b"BC\xc0\xdeoriginal"
        changed = b"BC\xc0\xdechanged"
        paths.profile_use_bitcode.write_bytes(original)
        calls = []
        timeouts = [] if timeouts is None else timeouts
        platform = types.SimpleNamespace(
            prepare_candidate_bitcode=lambda *_: calls.append("prepare"),
            candidate_object_flags=lambda _: (),
            candidate_link_accepts_branch_addends=lambda _paths: True,
            link_candidate_binary=lambda *_: calls.append("link"),
        )
        toolchain = self.replace_toolchain(platform=platform, target=target)

        def run(argv, **kwargs):
            if "zeroext-i16" in argv:
                calls.append("zeroext")
                timeouts.append(("zeroext", kwargs["timeout_s"]))
                self.assertEqual(original, pathlib.Path(argv[-2]).read_bytes())
                pathlib.Path(argv[-1]).write_bytes(changed)
                if fail == "transform":
                    raise PgsoError("transform failed")
                if fail == "cancel":
                    raise runner.PipelineCancelled("cancelled")
                return types.SimpleNamespace(stdout=json.dumps({"pass": "zeroext-i16", "functions": 1, "calls": 2}))
            if "-passes=verify" in argv:
                calls.append("verify")
                timeouts.append(("verify", kwargs["timeout_s"]))
                if fail == "verify":
                    raise PgsoError("verify failed")
                return
            output = pathlib.Path(argv[argv.index("-o") + 1])
            data = pathlib.Path(argv[argv.index("-o") - 1]).read_bytes()
            if "-filetype=obj" in argv:
                calls.append(data)
                if fail == "both" or (fail == "codegen" and data == changed):
                    raise PgsoError("codegen failed")
            output.write_bytes(data)

        with mock.patch.object(pipeline, "run_checked", run):
            link_candidate(toolchain, paths, production_flags=production, require_release_safe_evidence=False)
        return calls

    def test_zeroext_only_runs_on_arm64_production_codegen(self) -> None:
        for target, selector, production, expected in (
            ("aarch64-macos", "fx", False, True),
            ("aarch64-linux", "fx", False, True),
            ("x86_64-linux", "fx", False, False),
            ("aarch64-linux", "file_index", False, False),
            ("aarch64-linux", "file_index", True, True),
        ):
            with self.subTest(target=target, selector=selector, production=production):
                paths = PipelinePaths.create(self.root / f"{target}-{selector}-{production}", selector=selector)
                calls = self.zeroext_link(paths, target, production=production)
                expected_calls = ["zeroext", "verify", b"BC\xc0\xdechanged"] if expected else [b"BC\xc0\xdeoriginal"]
                self.assertEqual(["prepare", *expected_calls, "link"], calls)
                self.assertEqual(expected, (paths.logs / "zeroext-i16.json").is_file())

    def test_zeroext_pass_and_verify_share_the_named_time_limit(self) -> None:
        from scripts.pgso import pipeline

        timeouts = []
        with mock.patch.object(pipeline, "ZEROEXT_I16_TIMEOUT_S", 7):
            self.zeroext_link(self.paths, timeouts=timeouts)
        self.assertEqual([("zeroext", 7), ("verify", 7)], timeouts)

    def test_zeroext_failure_preserves_the_input_and_records_the_reason(self) -> None:
        from scripts.pgso import pipeline

        for fail in ("transform", "verify", "codegen"):
            with self.subTest(fail=fail):
                calls = self.zeroext_link(self.paths, fail=fail)
                self.assertIn("zeroext", calls)
                self.assertEqual([b"BC\xc0\xdeoriginal", "link"], calls[-2:])
                self.assertEqual(b"BC\xc0\xdeoriginal", self.paths.profile_use_bitcode.read_bytes())
                self.assertEqual(b"BC\xc0\xdeoriginal", self.paths.profile_use_ir.read_bytes())
                log = json.loads((self.paths.logs / "zeroext-i16.json").read_text())
                self.assertFalse(log["applied"])
                self.assertTrue(log["fallback"])
                self.assertIn(f"{fail} failed", log["fallback_reason"])
                self.assertEqual(log, pipeline.zeroext_i16_evidence(self.paths)["fx"])
                self.assertEqual([], list(self.paths.candidate.glob("*.zeroext-*.bc")))

    def test_zeroext_benchmark_fallback_is_visible_alongside_a_successful_fx_pass(self) -> None:
        from scripts.pgso import pipeline

        bench = PipelinePaths.create(self.paths.root / "heavy" / "approval_review", selector="approval_review")
        self.zeroext_link(self.paths)
        self.zeroext_link(bench, production=True, fail="verify")
        evidence = pipeline.zeroext_i16_evidence(self.paths)
        self.assertTrue(evidence["fx"]["applied"])
        self.assertEqual(2, evidence["fx"]["calls"])
        self.assertEqual(["approval_review"], evidence["fallbacks"])
        self.assertIn("verify failed", evidence["benchmarks"]["approval_review"]["fallback_reason"])

    def test_zeroext_fallback_survives_an_unwritable_summary_and_does_not_stick(self) -> None:
        from scripts.pgso import pipeline

        bench = PipelinePaths.create(self.paths.root / "heavy" / "file_index", selector="file_index")
        summary = bench.logs / "zeroext-i16.json"
        summary.mkdir()
        self.zeroext_link(bench, production=True)
        self.assertEqual(b"BC\xc0\xdeoriginal", bench.profile_use_bitcode.read_bytes())
        evidence = pipeline.zeroext_i16_evidence(self.paths)
        self.assertEqual(["file_index"], evidence["fallbacks"])
        reason = evidence["benchmarks"]["file_index"]["fallback_reason"]
        self.assertIn("could not write zeroext-i16 summary", reason)
        self.assertIn(str(summary), reason)

        summary.rmdir()
        self.zeroext_link(bench, production=True)
        evidence = pipeline.zeroext_i16_evidence(self.paths)
        self.assertFalse(evidence["any_fallback"])
        self.assertTrue(evidence["benchmarks"]["file_index"]["applied"])

    def test_zeroext_fallback_supersedes_a_read_only_success(self) -> None:
        from scripts.pgso import pipeline

        self.zeroext_link(self.paths)
        summary = self.paths.logs / "zeroext-i16.json"
        with mock.patch.object(pipeline, "write_text", side_effect=PgsoError("summary is read-only")):
            for fail in ("", "verify"):
                with self.subTest(fail=fail):
                    self.zeroext_link(self.paths, fail=fail)
                    self.assertTrue(json.loads(summary.read_text())["applied"])
                    evidence = pipeline.zeroext_i16_evidence(self.paths)
                    self.assertEqual(["fx"], evidence["fallbacks"])
                    self.assertFalse(evidence["fx"]["applied"])
                    reason = "verify failed" if fail else "summary is read-only"
                    self.assertIn(reason, evidence["fx"]["fallback_reason"])

    def test_malformed_zeroext_log_does_not_break_the_manifest(self) -> None:
        from scripts.pgso import pipeline

        log = self.paths.logs / "zeroext-i16.json"
        for text in ("not JSON", "[]", '{"applied":true}', '{"fallback":"no"}'):
            with self.subTest(text=text):
                log.write_text(text)
                evidence = pipeline.zeroext_i16_evidence(self.paths)
                self.assertTrue(evidence["any_fallback"])
                self.assertIn("fx", evidence["fallbacks"])
                self.assertTrue(evidence["fx"]["fallback_reason"])

    def test_zeroext_propagates_cancellation_and_failure_of_the_unchanged_build(self) -> None:
        with self.assertRaisesRegex(runner.PipelineCancelled, "cancelled"):
            self.zeroext_link(self.paths, fail="cancel")
        self.assertEqual([], list(self.paths.candidate.glob("*.zeroext-*.bc")))
        with self.assertRaisesRegex(PgsoError, "codegen failed"):
            self.zeroext_link(self.paths, fail="both")

    def test_the_platform_prepares_the_bitcode_before_code_generation(self) -> None:
        actions = self.root / "prepare-actions.txt"
        tool = self.write_executable(
            "prepare-tool",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('tool ' + ('-S' if '-S' in sys.argv else '-filetype=obj') + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'artifact')""",
        )

        def record(step: str):
            def hook(_toolchain, _paths) -> None:
                with actions.open("a") as stream:
                    stream.write(step + "\n")
            return hook

        platform = types.SimpleNamespace(
            prepare_candidate_bitcode=record("prepare"),
            candidate_object_flags=lambda _paths: (),
            candidate_link_accepts_branch_addends=lambda _paths: True,
            link_candidate_binary=record("link"),
        )
        toolchain = self.replace_toolchain(opt=tool, llc=tool, platform=platform)
        self.paths.profile_use_bitcode.write_bytes(b"bitcode")

        link_candidate(toolchain, self.paths, require_release_safe_evidence=False)

        self.assertEqual(["prepare", "tool -S", "tool -filetype=obj", "link"], actions.read_text().splitlines())

    def test_benchmark_candidate_keeps_the_zig_linker(self) -> None:
        paths = PipelinePaths.create(self.root / "benchmark-link", selector="ui_activity")
        artifact = self.write_executable(
            "benchmark-tool",
            """import pathlib,sys
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'artifact')""",
        )
        noop = self.write_executable("noop", "pass")
        toolchain = self.replace_toolchain(
            zig=artifact, opt=artifact, llc=artifact,
            strip=noop, codesign=noop,
        )
        paths.profile_use_bitcode.write_bytes(b'bitcode')
        self.assertEqual(paths.candidate_binary, link_candidate(
            toolchain, paths, require_release_safe_evidence=False,
        ))
        self.assertFalse((paths.logs / "candidate-runtime-probe.json").exists())
        self.assertFalse((paths.logs / "candidate-layout.json").exists())

    def test_measured_benchmark_candidate_builds_with_the_production_flags(self) -> None:
        from scripts.pgso.pipeline import USE_POST_PREP_FLAGS

        for production_flags, use_flags, codegen_flags in (
            (False, BENCHMARK_USE_FLAGS, ()),
            (True, USE_POST_PREP_FLAGS, (*FX_CODEGEN_FLAGS, *FX_AARCH64_CODEGEN_FLAGS)),
        ):
            with self.subTest(production_flags=production_flags):
                actions = self.root / f"measured-actions-{production_flags}"
                artifact = self.write_executable(
                    f"measured-tool-{production_flags}",
                    f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write(' '.join(sys.argv[1:]) + '\\n')
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
out.write_bytes(b'BC\\xc0\\xde' if ('after-prep.bc' in out.name or 'profile-prep.bc' in out.name) else b'artifact')""",
                )
                noop = self.write_executable("noop", "pass")
                nm = self.write_executable(
                    f"measured-nm-{production_flags}",
                    "print('_main T ---------------- 0')",
                )
                ir_cold = self.write_executable(
                    f"measured-ir-cold-{production_flags}",
                    """import json, pathlib, sys
payload = {"hot": [], "optsize": [], "minsize": [], "cold": [], "all_defined": [], "callees": {}, "insns": {}}
if "--output" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload), encoding="utf-8")
print(json.dumps({"defined": 0, "hot": 0, "optsize": 0, "minsize": 0}))""",
                )
                toolchain = self.replace_toolchain(
                    zig=artifact, opt=artifact, llc=artifact,
                    llvm_nm=nm,
                    strip=noop, codesign=noop,
                    ir_size=self.write_ir_size(actions),
                    ir_cold_pre_minsize=ir_cold,
                )
                paths = PipelinePaths.create(
                    self.root / f"measured-{production_flags}",
                    selector="file_index",
                )
                paths.bitcode.write_bytes(b"same bitcode")
                paths.merged_profile.write_bytes(b"profile")

                apply_profile(
                    toolchain,
                    paths,
                    sha256_file(paths.bitcode),
                    production_flags=production_flags,
                )
                link_candidate(
                    toolchain,
                    paths,
                    require_release_safe_evidence=False,
                    production_flags=production_flags,
                )

                lines = actions.read_text().splitlines()
                expected_input = (
                    paths.candidate / f"{paths.binary_name}.profile-prep.bc"
                    if production_flags
                    else paths.bitcode
                )
                use_line = lines[1] if production_flags else lines[0]
                if production_flags:
                    self.assertEqual(
                        f"-passes={PROFILE_PREPARATION_PASSES} {paths.bitcode} -o {expected_input}",
                        lines[0],
                    )
                self.assertEqual(
                    " ".join((
                        *use_flags,
                        f"-profile-file={paths.merged_profile}",
                        str(expected_input),
                        "-o",
                        str(paths.profile_use_base_bitcode),
                    )),
                    use_line,
                )
                self.assertIn(
                    " ".join((
                        "-filetype=obj",
                        "-O=2",
                        *codegen_flags,
                        str(paths.profile_use_bitcode),
                        "-o",
                        str(paths.profile_use_object),
                    )),
                    lines,
                )

    def test_bitcode_hash_must_match_the_original(self) -> None:
        bitcode = self.root / "fx.bc"
        bitcode.write_bytes(b"release-safe bitcode")

        validate_bitcode_hash(bitcode, sha256_file(bitcode))
        with self.assertRaisesRegex(PgsoError, "bitcode identity mismatch"):
            validate_bitcode_hash(bitcode, "0" * 64)

    def test_merge_rejects_an_empty_raw_profile_batch(self) -> None:
        with self.assertRaisesRegex(PgsoError, "raw profile batch is empty"):
            merge_profile_batch(
                self.toolchain,
                (),
                self.paths.merged_profile,
                self.paths.logs / "merge.json",
            )

    def test_merge_is_atomic_and_rejects_profdata_warnings(self) -> None:
        profdata = self.write_executable(
            "warning-profdata",
            """import pathlib,sys
output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
output.write_bytes(b'new profile')
sys.stderr.write('profile warning')""",
        )
        toolchain = dataclasses.replace(self.toolchain, llvm_profdata=profdata)
        raw = self.paths.raw_profiles / "one.profraw"
        raw.write_bytes(b"raw")
        self.paths.merged_profile.write_bytes(b"previous profile")

        with self.assertRaisesRegex(PgsoError, "wrote unexpected stderr"):
            merge_profile_batch(
                toolchain,
                (raw,),
                self.paths.merged_profile,
                self.paths.logs / "merge-warning.json",
            )

        self.assertEqual(b"previous profile", self.paths.merged_profile.read_bytes())
        self.assertTrue(raw.exists())

    def test_merge_replaces_the_accumulator_then_deletes_merged_raw_files(self) -> None:
        profdata = self.write_executable(
            "clean-profdata",
            """import pathlib,sys
output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
output.write_bytes(b'merged profile')""",
        )
        toolchain = dataclasses.replace(self.toolchain, llvm_profdata=profdata)
        raw_profiles = (
            self.paths.raw_profiles / "one.profraw",
            self.paths.raw_profiles / "two.profraw",
        )
        for raw in raw_profiles:
            raw.write_bytes(b"raw")

        count = merge_profile_batch(
            toolchain,
            raw_profiles,
            self.paths.merged_profile,
            self.paths.logs / "merge-clean.json",
        )

        self.assertEqual(2, count)
        self.assertEqual(b"merged profile", self.paths.merged_profile.read_bytes())
        self.assertFalse(any(raw.exists() for raw in raw_profiles))
        merge_log = json.loads((self.paths.logs / "merge-clean.json").read_text())
        self.assertIn("--num-threads=1", merge_log["argv"])
        self.assertIn(TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG, merge_log["argv"])

    def test_startup_profile_keeps_the_raw_profiles_for_the_shared_merge(self) -> None:
        profdata = self.write_executable(
            "startup-profdata",
            """import pathlib,sys
output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
output.write_bytes(b'startup profile')""",
        )
        toolchain = dataclasses.replace(self.toolchain, llvm_profdata=profdata)
        raw = self.paths.raw_profiles / "direct-help.profraw"
        raw.write_bytes(b"raw")
        output = self.paths.startup_profiles / "direct-help.profdata"

        keep_startup_profile(toolchain, (raw,), output, self.paths.logs / "startup.json")

        self.assertEqual(b"startup profile", output.read_bytes())
        self.assertTrue(raw.exists())
        with self.assertRaisesRegex(PgsoError, "startup profile already exists"):
            keep_startup_profile(toolchain, (raw,), output, self.paths.logs / "again.json")

    def test_executed_functions_are_those_with_a_nonzero_count(self) -> None:
        shown = (
            "Counters:\n"
            "  fx;core.app.help:\n"
            "    Hash: 0x01\n"
            "    Counters: 2\n"
            "    Block counts: [0, 3]\n"
            "  fx;core.app.never:\n"
            "    Hash: 0x02\n"
            "    Counters: 1\n"
            "    Block counts: [0]\n"
            "  main:\n"
            "    Hash: 0x03\n"
            "    Counters: 1\n"
            "    Block counts: [1]\n"
            "Instrumentation level: IR  entry_first = 0\n"
            "Functions shown: 3\n"
        )

        self.assertEqual({"core.app.help", "main"}, executed_functions(shown))

    def test_removing_profile_records_keeps_headers_traces_and_other_records(self) -> None:
        text = (
            "# IR level Instrumentation Flag\n"
            ":ir\n"
            ":temporal_prof_traces\n"
            "# Num Temporal Profile Traces:\n"
            "1\n"
            "# Temporal Profile Trace Stream Size:\n"
            "2\n"
            "# Weight:\n"
            "1\n"
            "fx;core.cold,fx;core.hot\n"
            "\n"
            "fx;core.cold\n"
            "# Func Hash:\n"
            "10\n"
            "# Num Counters:\n"
            "1\n"
            "# Counter Values:\n"
            "1\n"
            "\n"
            "fx;core.hot\n"
            "# Func Hash:\n"
            "11\n"
            "# Num Counters:\n"
            "1\n"
            "# Counter Values:\n"
            "900\n"
            "\n"
        )

        filtered, removed = remove_profile_records(text, {"core.cold", "core.absent"})

        self.assertEqual({"core.cold"}, removed)
        self.assertNotIn("fx;core.cold\n# Func Hash", filtered)
        self.assertIn("fx;core.hot\n# Func Hash:\n11\n", filtered)
        self.assertIn(":temporal_prof_traces\n", filtered)
        self.assertIn("fx;core.cold,fx;core.hot\n", filtered)

    def test_startup_exemption_removes_only_the_cold_startup_functions(self) -> None:
        actions = self.root / "actions.log"
        text_profile = (
            ":ir\n\n"
            "fx;startup.cold\n# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n1\n\n"
            "fx;startup.hot\n# Func Hash:\n2\n# Num Counters:\n1\n# Counter Values:\n900\n\n"
            "fx;startup.shared\n# Func Hash:\n4\n# Num Counters:\n1\n# Counter Values:\n3\n\n"
            "fx;other.cold\n# Func Hash:\n3\n# Num Counters:\n1\n# Counter Values:\n0\n\n"
        )

        def show(module: str, counts: tuple[tuple[str, int], ...]) -> str:
            return "".join(
                f"  {module};{name}:\n    Hash: 0x1\n    Counters: 1\n    Block counts: [{count}]\n"
                for name, count in counts
            )

        shown = show("fx", (("startup.cold", 1), ("startup.hot", 5), ("startup.inlined", 2), ("startup.shared", 3), ("other.cold", 0)))
        # A heavy benchmark runs startup.shared, so it keeps its record.
        benchmark_shown = show("bench", (("startup.shared", 7000), ("startup.cold", 0)))
        profdata = self.write_executable(
            "exemption-profdata",
            f"""import pathlib,sys
args = sys.argv[1:]
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('profdata ' + ' '.join(args) + '\\n')
output = pathlib.Path(args[args.index('-o') + 1])
if args[0] == 'show':
    output.write_text({shown!r} if args[3].endswith('startup.profdata') else {benchmark_shown!r})
elif args[0] == 'order':
    output.write_text('# Ordered 1 functions\\nstartup.cold\\n')
elif '--text' in args:
    output.write_text({text_profile!r})
else:
    inputs = [pathlib.Path(arg) for arg in args if arg not in ('merge', '-o', str(output)) and not arg.startswith('--')]
    output.write_bytes(b'merged:' + b'|'.join(path.read_bytes() for path in inputs))""",
        )
        opt = self.write_executable(
            "exemption-opt",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('opt ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'BC\\xc0\\xdeprobe')""",
        )
        ir_size = self.write_executable(
            "exemption-ir-size",
            f"""import json,pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('ir_size ' + ' '.join(sys.argv[3:]) + '\\n')
pathlib.Path(sys.argv[-1]).write_text(json.dumps({{
    'defined': ['other.cold', 'startup.cold', 'startup.hot', 'startup.shared'],
    'minsize': ['other.cold', 'startup.cold', 'startup.shared'],
}}))
print('{{}}')""",
        )
        toolchain = dataclasses.replace(self.toolchain, llvm_profdata=profdata, opt=opt, ir_size=ir_size)
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"production profile")
        self.paths.startup_profiles.mkdir(parents=True)
        for name in ("direct-help", "direct-version"):
            (self.paths.startup_profiles / f"{name}.profdata").write_bytes(name.encode())
        benchmark_profile = self.root / "bench" / "merged.profdata"
        benchmark_profile.parent.mkdir()
        benchmark_profile.write_bytes(b"benchmark profile")

        evidence = exempt_cold_startup_functions(
            toolchain,
            self.paths,
            sha256_file(self.paths.bitcode),
            ("direct-help", "direct-version"),
            benchmark_profiles=(benchmark_profile,),
        )

        self.assertEqual(4, evidence["startup_functions"])
        self.assertEqual(1, evidence["exempt_functions"])
        self.assertEqual(1, evidence["kept_for_benchmarks"])
        self.assertEqual(1, evidence["kept_hot_functions"])
        self.assertEqual(1, evidence["not_defined_functions"])
        self.assertEqual(1, evidence["records_removed"])
        exempt_text = (self.paths.logs / "production-startup-exempt.proftext").read_text()
        self.assertNotIn("fx;startup.cold\n", exempt_text)
        self.assertIn("fx;startup.hot\n", exempt_text)
        self.assertIn("fx;startup.shared\n", exempt_text)
        self.assertIn("fx;other.cold\n", exempt_text)
        self.assertEqual(b"merged:" + exempt_text.encode(), self.paths.merged_profile.read_bytes())
        self.assertEqual(
            b"production profile",
            (self.paths.profiles / "merged-before-startup-exemption.profdata").read_bytes(),
        )
        self.assertEqual("startup.cold\nstartup.hot\nstartup.inlined\nstartup.shared\n", self.paths.startup_order.read_text())
        self.assertEqual("startup.cold\n", self.paths.startup_exempt.read_text())
        self.assertEqual(sha256_file(self.paths.startup_exempt), evidence["startup_exempt_sha256"])
        probe = self.paths.candidate / f"{self.paths.binary_name}.startup-probe.bc"
        opt_lines = [line for line in actions.read_text().splitlines() if line.startswith("opt ")]
        merge_lines = [line for line in actions.read_text().splitlines() if line.startswith("profdata merge ")]
        self.assertEqual(3, len(merge_lines), merge_lines)
        for merge_line in merge_lines:
            self.assertIn(TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG, merge_line.split())
        self.assertEqual(2, len(opt_lines))
        self.assertIn(f"-passes={PROFILE_PREPARATION_PASSES}", opt_lines[0])
        opt_line = opt_lines[1]
        self.assertIn(f"-profile-file={self.paths.merged_profile}", opt_line.split())
        self.assertEqual(str(probe), opt_line.split()[-1])
        self.assertFalse(self.paths.profile_use_base_bitcode.exists())
        # The copy of the profile before the exemption does not raise a raw
        # shutil.copy2 error. A copy that fails names its side and leaves the
        # merged profile as it was.
        from scripts.pgso.tests.test_unreadable_paths import full_disk

        original = self.paths.profiles / "merged-before-startup-exemption.profdata"
        merged = self.paths.merged_profile.read_bytes()
        with full_disk(original), self.assertRaises(PgsoError) as raised:
            exempt_cold_startup_functions(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
                ("direct-help", "direct-version"),
                benchmark_profiles=(benchmark_profile,),
            )
        self.assertEqual(f"could not write profile before startup exemption: {original}: No space left on device", str(raised.exception))
        self.assertFalse(original.exists())
        self.assertEqual(merged, self.paths.merged_profile.read_bytes())

    def test_apply_profile_marks_exempt_startup_functions_optsize_and_leaves_macos_unchanged(self) -> None:
        actions = self.root / "optsize-actions.log"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        self.paths.startup_exempt.write_text("startup.cold\n")
        self.paths.startup_order.write_text("startup.cold\nstartup.shared\n")

        apply_profile(
            toolchain,
            self.paths,
            sha256_file(self.paths.bitcode),
            opt_size_functions=self.paths.startup_exempt,
            no_outline_functions=self.paths.startup_order,
        )

        lines = actions.read_text().splitlines()
        self.assertTrue(lines[0].startswith("opt "))
        self.assertIn(str(self.paths.bitcode), lines[0].split())
        opt_size_lines = [line for line in lines if "opt-size" in line.split()]
        self.assertEqual(1, len(opt_size_lines))
        self.assertIn(str(self.paths.startup_exempt), opt_size_lines[0].split())
        self.assertIn(str(self.paths.profile_use_base_bitcode), opt_size_lines[0].split())
        staged = self.paths.candidate / f"{self.paths.binary_name}.opt-size.bc"
        self.assertIn(str(staged), opt_size_lines[0].split())
        self.assertFalse(staged.exists())
        self.assertEqual(b"BC\xc0\xdesame bitcode", self.paths.bitcode.read_bytes())
        no_outline_lines = [line for line in lines if "no-outline" in line.split()]
        self.assertEqual(1, len(no_outline_lines))
        self.assertIn(str(self.paths.startup_order), no_outline_lines[0].split())

        # macOS shares Linux's CLI STARTUP_SCENARIOS, passing both opt_size_functions and no_outline_functions.
        mac_actions = self.root / "mac-actions.log"
        mac_paths = PipelinePaths.create(self.root / "mac-run")
        mac_toolchain = self.profile_use_toolchain(mac_actions)
        mac_paths.bitcode.write_bytes(b"BC\xc0\xdemac bitcode")
        mac_paths.merged_profile.write_bytes(b"profile")
        mac_paths.startup_exempt.write_text("startup.cold\n")
        mac_paths.startup_order.write_text("startup.shared\n")
        self.assertEqual(
            ("direct-help", "direct-version", "direct-status", "direct-sessions"),
            macos.STARTUP_SCENARIOS,
        )

        apply_profile(
            mac_toolchain,
            mac_paths,
            sha256_file(mac_paths.bitcode),
            opt_size_functions=mac_paths.startup_exempt if macos.STARTUP_SCENARIOS else None,
            no_outline_functions=mac_paths.startup_order if macos.STARTUP_SCENARIOS else None,
        )

        mac_lines = mac_actions.read_text().splitlines()
        self.assertTrue(mac_lines[0].startswith("opt "))
        self.assertIn(str(mac_paths.bitcode), mac_lines[0].split())
        mac_opt_size = [line for line in mac_lines if "opt-size" in line.split()]
        self.assertEqual(1, len(mac_opt_size))
        self.assertIn(str(mac_paths.startup_exempt), mac_opt_size[0].split())
        mac_no_outline = [line for line in mac_lines if "no-outline" in line.split()]
        self.assertEqual(1, len(mac_no_outline))
        self.assertIn(str(mac_paths.startup_order), mac_no_outline[0].split())

    def test_apply_profile_keeps_profile_use_input_unmodified_and_marks_opt_size_after_profile_use(self) -> None:
        from scripts.pgso import pipeline

        actions = self.root / "optsize-order-actions.log"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        self.paths.startup_exempt.write_text("startup.cold\n")
        self.paths.startup_order.write_text("startup.shared\n")
        recorded_no_outline: list[str] = []
        real_run = pipeline.run_checked

        def capture_no_outline(argv, **kwargs):
            if "no-outline" in argv:
                fn_list = pathlib.Path(argv[argv.index("--functions") + 1])
                recorded_no_outline.extend(fn_list.read_text(encoding="utf-8").splitlines())
            return real_run(argv, **kwargs)

        with (
            mock.patch.object(
                pipeline,
                "_refine_cold_pre_minsize",
                return_value=("hot.fn", "startup.cold"),
            ) as refine,
            mock.patch.object(pipeline, "run_checked", side_effect=capture_no_outline),
        ):
            apply_profile(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
                opt_size_functions=self.paths.startup_exempt,
                no_outline_functions=self.paths.startup_order,
            )

        lines = actions.read_text().splitlines()
        self.assertTrue(lines[0].startswith("opt "), f"expected profile-use first, got: {lines[:3]}")
        self.assertIn(str(self.paths.bitcode), lines[0].split())
        self.assertEqual(self.paths.bitcode, refine.call_args.kwargs["seed_input"])
        opt_size_idx = next(i for i, line in enumerate(lines) if "opt-size" in line.split())
        no_outline_idx = next(i for i, line in enumerate(lines) if "no-outline" in line.split())
        self.assertGreater(opt_size_idx, 0)
        self.assertLess(opt_size_idx, no_outline_idx)
        self.assertIn(str(self.paths.profile_use_base_bitcode), lines[opt_size_idx].split())
        self.assertEqual(["hot.fn", "startup.shared"], recorded_no_outline)

    def test_apply_profile_names_a_staged_opt_size_module_it_cannot_remove(self) -> None:
        # staged_opt_size.exists() is False on Python 3.14 for a path it cannot
        # check, so the module would be left with no word. When moving the
        # staged opt-size module onto profile_use_base_bitcode fails, a refused
        # cleanup is noted on the move error rather than replacing it.
        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import denied

        toolchain = self.profile_use_toolchain(self.root / "optsize-remove-actions.log")
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        self.paths.startup_exempt.write_text("startup.cold\n")
        staged = self.paths.candidate / f"{self.paths.binary_name}.opt-size.bc"

        def apply() -> None:
            apply_profile(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
                opt_size_functions=self.paths.startup_exempt,
            )

        with self.subTest(case="a failed move and a refused removal"):
            failed_move = mock.patch.object(pipeline, "move_file", side_effect=PgsoError("move failed"))
            with failed_move, denied("unlink", staged), self.assertRaises(PgsoError) as raised:
                apply()
            self.assertEqual("move failed", str(raised.exception))
            self.assertEqual([f"the staged opt-size bitcode {staged} could not be removed"], raised.exception.__notes__)
            self.assertTrue(staged.exists())
        staged.unlink(missing_ok=True)
        with self.subTest(case="a failed move"):
            failed_move = mock.patch.object(pipeline, "move_file", side_effect=PgsoError("move failed"))
            with failed_move, self.assertRaises(PgsoError) as raised:
                apply()
            self.assertEqual("move failed", str(raised.exception))
            self.assertFalse(hasattr(raised.exception, "__notes__"))
            self.assertFalse(staged.exists())
        with self.subTest(case="a failed profile use does not create staged opt-size"):
            failed_use = mock.patch.object(pipeline, "check_profile_use_stderr", side_effect=PgsoError("profile use failed"))
            with failed_use, self.assertRaises(PgsoError) as raised:
                apply()
            self.assertEqual("profile use failed", str(raised.exception))
            self.assertFalse(hasattr(raised.exception, "__notes__"))
            self.assertFalse(staged.exists())

    def test_apply_profile_leaves_no_staged_opt_size_module_after_its_own_run_fails(self) -> None:
        # A failed opt-size run, a bad header or Ctrl+C there leaves no staged
        # module.
        import os

        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import denied, mode_holds

        toolchain = self.profile_use_toolchain(self.root / "optsize-own-actions.log")
        how = self.root / "optsize-how"
        # The stand-in ir_size reads what its opt-size run does from `how`;
        # every other pass writes good bitcode, as write_ir_size does.
        toolchain = dataclasses.replace(toolchain, ir_size=self.write_executable(
            "optsize-ir-size",
            f"""import os,pathlib,sys
out = pathlib.Path(sys.argv[-1])
if 'opt-size' in sys.argv:
    how = pathlib.Path({str(how)!r}).read_text()
    if how == 'none':
        sys.exit(1)
    out.write_bytes(b'not bitcode' if how == 'bad' else b'BC\\xc0\\xdestaged')
    if how == 'lock':
        os.chmod(out.parent, 0)
    sys.exit(1 if how == 'fail' else 0)
if 'dropped-outputs' in sys.argv:
    print('{{"callers": [], "instances": [], "outlined_functions": 0}}')
    sys.exit(0)
if 'check-outlined' not in sys.argv:
    out.write_bytes(b'BC\\xc0\\xdestaged')
print('{{}}')""",
        ))
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        self.paths.startup_exempt.write_text("startup.cold\n")
        staged = self.paths.candidate / f"{self.paths.binary_name}.opt-size.bc"
        note = f"the staged opt-size bitcode {staged} could not be removed"
        real_run = pipeline.run_checked

        def interrupted(argv, **kwargs):
            result = real_run(argv, **kwargs)
            if kwargs.get("log_path") is not None and kwargs["log_path"].name == "opt-size.json":
                raise KeyboardInterrupt
            return result

        def apply() -> None:
            apply_profile(toolchain, self.paths, sha256_file(self.paths.bitcode), opt_size_functions=self.paths.startup_exempt)

        for case, run_does, raised_kind, refused, notes in (
            ("a failed run", "fail", PgsoError, False, []),
            ("a bad header", "bad", PgsoError, False, []),
            ("Ctrl+C right after the run", "good", KeyboardInterrupt, False, []),
            ("a bad header and a refused removal", "bad", PgsoError, True, [note]),
            ("a failed run and a refused removal", "fail", PgsoError, True, [note]),
            ("a run that made nothing and a refused removal", "none", PgsoError, True, []),
        ):
            staged.unlink(missing_ok=True)
            with self.subTest(case=case):
                how.write_text(run_does)
                stops = mock.patch.object(pipeline, "run_checked", interrupted) if run_does == "good" else contextlib.nullcontext()
                refuses = denied("unlink", staged) if refused else contextlib.nullcontext()
                with stops, refuses, self.assertRaises(raised_kind) as raised:
                    apply()
                self.assertEqual(notes, getattr(raised.exception, "__notes__", []))
                self.assertEqual(refused and run_does != "none", staged.exists())
        staged.unlink(missing_ok=True)
        with self.subTest(case="a module made just before its folder lost search"):
            # ir_size ended well, so the module is there, though neither the
            # removal nor lexists can reach it.
            probe = self.root / "optsize-probe"
            probe.mkdir()
            (probe / "file").write_bytes(b"")
            probe.chmod(0)
            try:
                locks = mode_holds(lambda: os.stat(probe / "file"))
            finally:
                probe.chmod(0o755)
            if not locks:
                self.skipTest("this user can search a folder at mode 000")
            how.write_text("lock")
            try:
                with self.assertRaises(PgsoError) as raised:
                    apply()
            finally:
                os.chmod(staged.parent, 0o755)
            self.assertEqual(f"could not read LLVM bitcode: {staged}: Permission denied", str(raised.exception))
            self.assertEqual([note], raised.exception.__notes__)
            self.assertTrue(staged.exists())
            staged.unlink()

    def test_apply_profile_refuses_an_opt_size_list_that_is_not_utf_8(self) -> None:
        # A list that is not UTF-8 must not end the run in a traceback.
        actions = self.root / "optsize-bad-actions.log"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        self.paths.startup_exempt.write_bytes(b"startup.cold\n\xff\n")

        with self.assertRaisesRegex(PgsoError, "opt-size function list is not UTF-8: "):
            apply_profile(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
                opt_size_functions=self.paths.startup_exempt,
            )
        self.assertFalse(actions.exists() and actions.read_text().strip())

    def test_apply_profile_reports_an_opt_size_list_it_cannot_read(self) -> None:
        # A list without read permission must not end the run in a traceback.
        actions = self.root / "optsize-unreadable-actions.log"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        listed = self.root / "unreadable\n[pgso] fake.txt"
        listed.write_text("startup.cold\n", encoding="utf-8")
        denied = PermissionError(13, "Permission denied", str(listed))

        with mock.patch.object(pathlib.Path, "read_text", side_effect=denied):
            with self.assertRaises(PgsoError) as caught:
                apply_profile(
                    toolchain,
                    self.paths,
                    sha256_file(self.paths.bitcode),
                    opt_size_functions=listed,
                )
        message = str(caught.exception)
        self.assertEqual(
            "could not read opt-size function list: " + display(str(listed)) + ": Permission denied",
            message,
        )
        self.assertNotIn("\n", message)
        self.assertFalse(actions.exists() and actions.read_text().strip())

    def test_apply_profile_reports_an_opt_size_list_in_a_folder_it_cannot_search(self) -> None:
        # Before Python 3.14, is_file() raises PermissionError for a file in a
        # folder without search permission, so the check before the read must
        # not end the run in a traceback.
        actions = self.root / "optsize-unsearchable-actions.log"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        listed = self.root / "unsearchable\n[pgso] fake.txt"
        listed.write_text("startup.cold\n", encoding="utf-8")
        real_is_file = pathlib.Path.is_file

        def is_file(path, *args, **kwargs):
            if path == listed:
                raise PermissionError(13, "Permission denied", str(listed))
            return real_is_file(path, *args, **kwargs)

        with mock.patch.object(pathlib.Path, "is_file", is_file):
            with self.assertRaises(PgsoError) as caught:
                apply_profile(
                    toolchain,
                    self.paths,
                    sha256_file(self.paths.bitcode),
                    opt_size_functions=listed,
                )
        self.assertEqual(
            "could not read opt-size function list: " + display(str(listed)) + ": Permission denied",
            str(caught.exception),
        )
        self.assertFalse(actions.exists() and actions.read_text().strip())

    def test_apply_profile_names_a_bad_opt_size_list_on_one_line(self) -> None:
        # A line feed in the list's path must not print a second stderr line,
        # though display_text keeps line feeds.
        actions = self.root / "optsize-path-actions.log"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        listed = self.root / "bad\n[pgso] fake\x1b[2J\u202e.txt"
        listed.write_bytes(b"startup.cold\n\xff\n")
        missing = self.root / "gone\n[pgso] fake.txt"

        for path, reason in ((listed, "is not UTF-8"), (missing, "is missing")):
            with self.subTest(reason=reason):
                with self.assertRaises(PgsoError) as caught:
                    apply_profile(
                        toolchain,
                        self.paths,
                        sha256_file(self.paths.bitcode),
                        opt_size_functions=path,
                    )
                message = str(caught.exception)
                self.assertIn(f"opt-size function list {reason}: ", message)
                self.assertIn("\\x0a[pgso] fake", message)
                for raw in ("\n", "\x1b", "\u202e"):
                    self.assertNotIn(raw, message)
        self.assertFalse(actions.exists() and actions.read_text().strip())

    def test_startup_exemption_rejects_non_object_attributes_json(self) -> None:
        profdata = self.write_executable(
            "bad-attr-profdata",
            """import pathlib,sys
args = sys.argv[1:]
output = pathlib.Path(args[args.index('-o') + 1])
if args[0] == 'show':
    output.write_text('  fx;startup.cold:\\n    Hash: 0x1\\n    Counters: 1\\n    Block counts: [1]\\n')
else:
    output.write_bytes(b'merged')""",
        )
        opt = self.write_executable(
            "bad-attr-opt",
            """import pathlib,sys
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'BC\\xc0\\xdeprobe')""",
        )
        for payload in ("null", "[]", "42"):
            with self.subTest(payload=payload):
                ir_size = self.write_executable(
                    f"bad-attr-ir-size-{payload.strip('[]') or 'list'}",
                    f"""import pathlib,sys
pathlib.Path(sys.argv[-1]).write_text({payload!r})
print('{{}}')""",
                )
                paths = PipelinePaths.create(self.root / f"run-bad-attr-{payload.strip('[]') or 'list'}")
                toolchain = dataclasses.replace(self.toolchain, llvm_profdata=profdata, opt=opt, ir_size=ir_size)
                paths.bitcode.write_bytes(b"same bitcode")
                paths.merged_profile.write_bytes(b"production profile")
                paths.startup_profiles.mkdir(parents=True)
                (paths.startup_profiles / "direct-help.profdata").write_bytes(b"startup")
                with self.assertRaisesRegex(PgsoError, "non-object JSON"):
                    exempt_cold_startup_functions(
                        toolchain,
                        paths,
                        sha256_file(paths.bitcode),
                        ("direct-help",),
                    )

    def test_startup_exemption_fails_when_a_startup_profile_is_missing(self) -> None:
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"production profile")

        with self.assertRaisesRegex(PgsoError, "startup profile"):
            exempt_cold_startup_functions(
                self.toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
                ("direct-help",),
            )

    def test_profile_use_rejects_hash_drift_before_running_opt(self) -> None:
        self.paths.bitcode.write_bytes(b"changed bitcode")
        self.paths.merged_profile.write_bytes(b"profile")

        with self.assertRaisesRegex(PgsoError, "bitcode identity mismatch"):
            apply_profile(
                self.toolchain,
                self.paths,
                "0" * 64,
            )

    def profile_use_toolchain(self, actions: pathlib.Path) -> Toolchain:
        """`self.toolchain` with fake profile-use tools that log to `actions`."""
        opt = self.write_executable(
            "profile-opt",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('opt ' + ' '.join(sys.argv[1:]) + '\\n')
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
out.write_bytes(b'BC\\xc0\\xde' if ('after-prep.bc' in out.name or 'profile-prep.bc' in out.name) else b'bitcode')""",
        )
        nm = self.write_executable(
            "public-nm",
            f"""import pathlib
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('nm\\n')
print('__mh_execute_header W ---------------- 0')
print('_main T ---------------- 0')""",
        )
        ir_size = self.write_ir_size(actions)
        ir_merge_similar = self.write_executable(
            "fake-ir-merge-similar",
            f"""import pathlib,sys
with pathlib.Path({str(actions)!r}).open('a') as stream:
    stream.write('merge-similar-cold ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[-1]).write_bytes(b'BC\\xc0\\xde' + b'merged')
print('{{"pass": "merge-similar-cold"}}')""",
        )
        ir_cold_pre_minsize = self.write_executable(
            "fake-ir-cold-pre-minsize",
            """import json, pathlib, sys
payload = {"hot": [], "optsize": [], "minsize": [], "cold": [], "all_defined": [], "callees": {}, "insns": {}}
if "--output" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload), encoding="utf-8")
print(json.dumps({"defined": 0, "hot": 0, "optsize": 0, "minsize": 0}))""",
        )
        return dataclasses.replace(
            self.toolchain,
            opt=opt,
            llvm_nm=nm,
            ir_size=ir_size,
            ir_merge_similar=ir_merge_similar,
            ir_cold_pre_minsize=ir_cold_pre_minsize,
        )

    def test_listed_functions_are_marked_nooutline_before_outlining(self) -> None:
        actions = self.root / "profile-actions"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"profile")
        functions = self.paths.startup_order
        functions.write_text("core.app.help\nmain.main\n")

        apply_profile(
            toolchain,
            self.paths,
            sha256_file(self.paths.bitcode),
            no_outline_functions=functions,
        )

        lines = actions.read_text().splitlines()
        self.assertEqual(18, len(lines))
        self.assertIn(f"-passes={PROFILE_PREPARATION_PASSES}", lines[0])
        self.assertTrue(lines[1].startswith("opt "))
        self.assertEqual("nm", lines[2])
        marked = self.paths.profile_use_base_bitcode.with_name(
            self.paths.profile_use_base_bitcode.name + ".no-outline.bc"
        )
        self.assertTrue(
            lines[3].endswith(
                f"--functions {functions} no-outline {self.paths.profile_use_base_bitcode} {marked}"
            )
        )
        self.assertIn(f"expand-constant-exprs {self.paths.profile_use_base_bitcode} ", lines[5])
        self.assertFalse(marked.exists())
        self.assertTrue(self.paths.profile_use_base_bitcode.read_bytes().startswith(b"BC\xc0\xde"))

    def test_fx_profile_use_outlines_the_whole_program_once(self) -> None:
        actions = self.root / "profile-actions"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"profile")

        result = apply_profile(
            toolchain,
            self.paths,
            sha256_file(self.paths.bitcode),
        )

        self.assertEqual(self.paths.profile_use_bitcode, result)
        self.assertEqual(b"bitcode", result.read_bytes())
        lines = actions.read_text().splitlines()
        self.assertEqual(17, len(lines))
        self.assertIn(f"-passes={PROFILE_PREPARATION_PASSES}", lines[0])
        self.assertIn("-passes=default<O2>,mergefunc", lines[1])
        self.assertNotIn("iroutliner", lines[1])
        self.assertEqual("nm", lines[2])
        self.assertEqual("nm", lines[3])
        source = self.paths.profile_use_base_bitcode
        outlined = self.paths.outlined_bitcode
        expanded = source.with_name(source.name + ".expanded.bc")
        swapped = source.with_name(source.name + ".swapped.bc")
        widened = source.with_name(source.name + ".widened.bc")
        self.assertIn(f"expand-constant-exprs {source} {expanded}", lines[4])
        self.assertIn(f"swap-compares {expanded} {swapped}", lines[5])
        self.assertIn(f"widen-constants {swapped} {widened}", lines[6])
        self.assertIn(f"-passes=iroutliner {widened} -o {outlined}", lines[7])
        self.assertTrue(lines[8].endswith(f"dropped-outputs {outlined}"))
        self.assertTrue(lines[9].endswith(f"check-outlined {outlined}"))
        self.assertTrue((self.paths.logs / "swap-compares-profile-use.json").is_file())
        self.assertTrue((self.paths.logs / "widen-constants-profile-use.json").is_file())
        self.assertTrue((self.paths.logs / "check-outlined-profile-use.json").is_file())
        rounds = json.loads((self.paths.logs / "outline-rounds-profile-use.json").read_text())
        self.assertEqual({"excluded": [], "rounds": [{"dropped_outputs": [], "excluded": [], "outlined_functions": 0, "round": 1}]}, rounds)
        self.assertIn(
            "-passes=internalize,globalopt,ipsccp,deadargelim,constmerge,globaldce,mergefunc",
            lines[10],
        )
        self.assertIn(f"{outlined} -o {self.paths.profile_use_bitcode}", lines[10])
        self.assertTrue(lines[11].startswith("ir_size --libllvm "))
        self.assertIn(
            f"--pass sparse-constants --pass overlay-constants --pass zero-fill-globals --pass compact-error-names --pass tail-merge-strings --pass cold-memops run-passes {self.paths.profile_use_bitcode} ",
            lines[11],
        )
        self.assertTrue(lines[12].startswith("merge-similar-cold --libllvm "))
        self.assertIn(
            "--pass compress-cold-rodata --pass overlay-pointer-constants run-passes ",
            lines[13],
        )
        self.assertIn("cold-frame-pointer ", lines[14])
        self.assertIn("--mode non-leaf", lines[14])
        self.assertIn("-passes=globaldce ", lines[15])
        self.assertTrue(lines[15].endswith(f"-o {self.paths.profile_use_bitcode}"))
        self.assertEqual("nm", lines[16])
        for suffix in (".size-pre-merge", ".merged-similar", ".size-post-merge", ".cold-fp"):
            self.assertFalse(
                self.paths.profile_use_bitcode.with_name(
                    self.paths.profile_use_bitcode.name + suffix
                ).exists()
            )
        self.assertTrue((self.paths.logs / "public-symbols-before.json").is_file())
        self.assertTrue((self.paths.logs / "public-symbols-after.json").is_file())

    def test_compress_cold_rodata_runs_before_overlay_pointer_constants(self) -> None:
        from scripts.pgso import linux
        from scripts.pgso.pipeline import rewrite_sparse_constants

        for target, plat in (("aarch64-linux", linux.ARM64), ("aarch64-macos", macos)):
            for selector in ("fx", "unit_tests"):
                with self.subTest(target=target, selector=selector):
                    actions = self.root / f"order-actions-{target}-{selector}"
                    paths = PipelinePaths.create(self.root / f"order-{target}-{selector}", selector=selector)
                    paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
                    toolchain = dataclasses.replace(
                        self.profile_use_toolchain(actions),
                        target=target,
                        platform=plat,
                    )
                    rewrite_sparse_constants(toolchain, paths)
                    lines = actions.read_text().splitlines()
                    post_idx = next(i for i, line in enumerate(lines) if "compress-cold-rodata " in line)
                    fp_idx = next(i for i, line in enumerate(lines) if "cold-frame-pointer " in line)
                    verify_idx = next(i for i, line in enumerate(lines) if "-passes=globaldce " in line)
                    post_line = lines[post_idx]
                    self.assertLess(
                        post_line.index("--pass compress-cold-rodata"),
                        post_line.index("--pass overlay-pointer-constants"),
                        lines,
                    )
                    self.assertLess(post_idx, fp_idx, lines)
                    self.assertLess(fp_idx, verify_idx, lines)
                    if target == "aarch64-linux":
                        self.assertLess(
                            post_line.index("--pass overlay-pointer-constants"),
                            post_line.index("--pass cold-arm64-scheduling"),
                            lines,
                        )
                    for suffix in (".size-pre-merge", ".merged-similar", ".size-post-merge", ".cold-fp"):
                        self.assertFalse(
                            paths.profile_use_bitcode.with_name(
                                paths.profile_use_bitcode.name + suffix
                            ).exists()
                        )

    def test_cold_memops_fixed_helpers_enabled_only_for_linux_x86_64_fx_and_unit_tests(self) -> None:
        from scripts.pgso import linux
        from scripts.pgso.pipeline import rewrite_sparse_constants

        cases = (
            ("x86_64-linux", linux.X86_64, "fx", True),
            ("x86_64-linux", linux.X86_64, "unit_tests", True),
            ("x86_64-linux", linux.X86_64, "ui_activity", False),
            ("aarch64-linux", linux.ARM64, "fx", False),
            ("aarch64-macos", macos, "fx", False),
        )
        for target, plat, selector, expected in cases:
            with self.subTest(target=target, selector=selector):
                actions = self.root / f"memops-fixed-actions-{target}-{selector}"
                paths = PipelinePaths.create(self.root / f"memops-fixed-{target}-{selector}", selector=selector)
                paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
                toolchain = dataclasses.replace(
                    self.profile_use_toolchain(actions),
                    target=target,
                    platform=plat,
                )
                rewrite_sparse_constants(toolchain, paths)
                lines = actions.read_text().splitlines()
                memops_lines = [line for line in lines if "cold-memops " in line]
                if selector in ("fx", "unit_tests"):
                    self.assertEqual(1, len(memops_lines), lines)
                    self.assertEqual(expected, "--fixed-helpers" in memops_lines[0], memops_lines[0])
                else:
                    self.assertEqual([], memops_lines, lines)

    def test_cold_arm64_scheduling_runs_only_for_linux_arm64_fx_and_unit_tests(self) -> None:
        from scripts.pgso import linux
        from scripts.pgso.pipeline import rewrite_sparse_constants

        cases = (
            ("aarch64-linux", linux.ARM64, "fx", True),
            ("aarch64-linux", linux.ARM64, "unit_tests", True),
            ("aarch64-linux", linux.ARM64, "ui_activity", False),
            ("x86_64-linux", linux.X86_64, "fx", False),
            ("aarch64-macos", macos, "fx", False),
        )
        for target, plat, selector, expected in cases:
            with self.subTest(target=target, selector=selector):
                actions = self.root / f"sched-actions-{target}-{selector}"
                paths = PipelinePaths.create(self.root / f"sched-{target}-{selector}", selector=selector)
                paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
                toolchain = dataclasses.replace(
                    self.profile_use_toolchain(actions),
                    target=target,
                    platform=plat,
                )
                rewrite_sparse_constants(toolchain, paths)
                lines = actions.read_text().splitlines()
                ran = any("cold-arm64-scheduling " in line for line in lines)
                self.assertEqual(expected, ran, lines)
                self.assertEqual(expected, (paths.logs / "cold-arm64-scheduling.json").is_file())
                self.assertFalse(
                    paths.profile_use_bitcode.with_name(
                        paths.profile_use_bitcode.name + ".cold-sched"
                    ).exists()
                )

    def test_cold_frame_pointer_runs_on_all_targets_for_fx_and_unit_tests(self) -> None:
        from scripts.pgso import linux
        from scripts.pgso.pipeline import rewrite_sparse_constants

        cases = (
            ("x86_64-linux", linux.X86_64, "fx", True),
            ("x86_64-linux", linux.X86_64, "unit_tests", True),
            ("aarch64-linux", linux.ARM64, "fx", True),
            ("aarch64-macos", macos, "fx", True),
            ("aarch64-macos", macos, "unit_tests", True),
            ("x86_64-linux", linux.X86_64, "ui_activity", False),
        )
        for target, plat, selector, expected in cases:
            with self.subTest(target=target, selector=selector):
                actions = self.root / f"fp-actions-{target}-{selector}"
                paths = PipelinePaths.create(self.root / f"fp-{target}-{selector}", selector=selector)
                paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
                toolchain = dataclasses.replace(
                    self.profile_use_toolchain(actions),
                    target=target,
                    platform=plat,
                )
                rewrite_sparse_constants(toolchain, paths)
                lines = actions.read_text().splitlines()
                fp_lines = [line for line in lines if "cold-frame-pointer " in line]
                self.assertEqual(1 if expected else 0, len(fp_lines), lines)
                self.assertEqual(expected, (paths.logs / "cold-frame-pointer.json").is_file())
                if expected:
                    self.assertIn("--mode non-leaf", fp_lines[0])
                self.assertFalse(
                    paths.profile_use_bitcode.with_name(
                        paths.profile_use_bitcode.name + ".cold-fp"
                    ).exists()
                )

    def test_apply_profile_passes_startup_order_to_cold_arm64_scheduling(self) -> None:
        from scripts.pgso import linux
        from scripts.pgso.pipeline import rewrite_sparse_constants

        actions = self.root / "sched-startup-actions.log"
        paths = PipelinePaths.create(self.root / "sched-startup-fx", selector="fx")
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
        paths.merged_profile.write_bytes(b"profile")
        startup_order = paths.startup_order
        startup_order.write_text("main\nstartup.shared\n", encoding="utf-8")
        toolchain = dataclasses.replace(
            self.profile_use_toolchain(actions),
            target="aarch64-linux",
            platform=linux.ARM64,
        )
        apply_profile(
            toolchain,
            paths,
            sha256_file(paths.bitcode),
            no_outline_functions=startup_order,
        )
        sched_lines = [line for line in actions.read_text().splitlines() if "cold-arm64-scheduling " in line]
        self.assertEqual(1, len(sched_lines), sched_lines)
        self.assertIn(f"--cold-sched-exclude-functions {startup_order}", sched_lines[0])

        # Without a startup-order list (for example unit_tests), no exclude list is passed.
        ut_actions = self.root / "sched-startup-ut-actions.log"
        ut_paths = PipelinePaths.create(self.root / "sched-startup-ut", selector="unit_tests")
        ut_paths.bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
        ut_paths.merged_profile.write_bytes(b"profile")
        ut_toolchain = dataclasses.replace(
            self.profile_use_toolchain(ut_actions),
            target="aarch64-linux",
            platform=linux.ARM64,
        )
        apply_profile(ut_toolchain, ut_paths, sha256_file(ut_paths.bitcode))
        ut_sched_lines = [line for line in ut_actions.read_text().splitlines() if "cold-arm64-scheduling " in line]
        self.assertEqual(1, len(ut_sched_lines), ut_sched_lines)
        self.assertNotIn("--exclude-functions", ut_sched_lines[0])

        # Missing exclude list fails cleanly.
        missing_paths = PipelinePaths.create(self.root / "sched-missing-excl", selector="fx")
        missing_paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde" + b"bitcode")
        missing_list = self.root / "missing-startup-order.txt"
        with self.assertRaises(PgsoError) as raised:
            rewrite_sparse_constants(
                toolchain,
                missing_paths,
                exclude_cold_scheduling_functions=missing_list,
            )
        self.assertIn("cold-arm64-scheduling exclude function list is missing or empty", str(raised.exception))

    def test_no_merge_functions_collects_benchmark_and_startup_profiles_and_forwards_flag(self) -> None:
        from scripts.pgso.pipeline import collect_no_merge_functions

        bench_profile = self.paths.profiles / "bench.profdata"
        bench_profile.write_bytes(b"bench")
        self.paths.startup_profiles.mkdir(parents=True, exist_ok=True)
        startup_profile = self.paths.startup_profiles / "direct-help.profdata"
        startup_profile.write_bytes(b"startup")

        llvm_profdata = self.write_executable(
            "fake-profdata",
            """import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
src = sys.argv[sys.argv.index('--counts') + 1]
if src.endswith('bench.profdata'):
    out.write_text(
        'Counters:\\n'
        '  approval-review-bench;bench.executed:\\n'
        '    Hash: 0x1\\n'
        '    Counters: 1\\n'
        '    Block counts: [42]\\n'
        '  approval-review-bench;bench.unexecuted:\\n'
        '    Hash: 0x2\\n'
        '    Counters: 1\\n'
        '    Block counts: [0]\\n',
        encoding='utf-8',
    )
else:
    out.write_text(
        'Counters:\\n'
        '  fx;startup.executed:\\n'
        '    Hash: 0x3\\n'
        '    Counters: 1\\n'
        '    Block counts: [3]\\n',
        encoding='utf-8',
    )""",
        )
        actions = self.root / "no-merge-actions.log"
        opt = self.write_executable(
            "fake-opt",
            f"""import pathlib, sys
with open({str(actions)!r}, 'a') as stream:
    stream.write('opt ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'BC\\xc0\\xde')""",
        )
        ir_size = self.write_executable(
            "fake-ir-size",
            f"""import pathlib, sys
with open({str(actions)!r}, 'a') as stream:
    stream.write('ir_size ' + ' '.join(sys.argv[1:]) + '\\n')
args = sys.argv[1:]
if 'dropped-outputs' in args:
    print('{{"pass": "dropped-outputs", "instances": [], "callers": []}}')
elif 'check-outlined' in args:
    print('{{"pass": "check-outlined", "outlined_functions": 0}}')
elif 'run-passes' in args:
    import json
    pathlib.Path(args[-1]).write_bytes(b'BC\\xc0\\xde')
    passes = [args[i + 1] for i in range(len(args) - 1) if args[i] == '--pass']
    print(json.dumps({{"pass": "run-passes", "passes": {{p: {{"pass": p}} for p in passes}}}}))
else:
    pathlib.Path(args[-1]).write_bytes(b'BC\\xc0\\xde')
    print('{{"pass": "ok"}}')""",
        )
        ir_merge_similar = self.write_executable(
            "fake-ir-merge-similar",
            f"""import pathlib, sys
with open({str(actions)!r}, 'a') as stream:
    stream.write('merge-similar-cold ' + ' '.join(sys.argv[1:]) + '\\n')
pathlib.Path(sys.argv[-1]).write_bytes(b'BC\\xc0\\xde')
print('{{"pass": "merge-similar-cold"}}')""",
        )
        llvm_nm = self.write_executable("fake-nm", "print('main T 0 1')")
        ir_cold_pre_minsize = self.write_executable(
            "fake-ir-cold-pre-minsize",
            """import json, pathlib, sys
payload = {"hot": [], "optsize": [], "minsize": [], "cold": [], "all_defined": [], "callees": {}, "insns": {}}
if "--output" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload), encoding="utf-8")
print(json.dumps({"defined": 0, "hot": 0, "optsize": 0, "minsize": 0}))""",
        )
        toolchain = self.make_toolchain(
            opt=opt,
            llvm_nm=llvm_nm,
            llvm_profdata=llvm_profdata,
            ir_size=ir_size,
            ir_merge_similar=ir_merge_similar,
            ir_cold_pre_minsize=ir_cold_pre_minsize,
        )
        self.paths.bitcode.write_bytes(b"BC\xc0\xde")
        self.paths.merged_profile.write_bytes(b"profile")

        no_merge_path = collect_no_merge_functions(
            toolchain,
            self.paths,
            benchmark_profiles=(bench_profile,),
            startup_scenarios=("direct-help",),
        )
        self.assertEqual(self.paths.no_merge_functions, no_merge_path)
        self.assertEqual(
            "bench.executed\nstartup.executed\n",
            self.paths.no_merge_functions.read_text(encoding="utf-8"),
        )

        apply_profile(
            toolchain,
            self.paths,
            sha256_file(self.paths.bitcode),
            no_merge_functions=no_merge_path,
        )
        merge_lines = [
            line
            for line in actions.read_text(encoding="utf-8").splitlines()
            if line.startswith("merge-similar-cold ")
        ]
        self.assertEqual(1, len(merge_lines))
        self.assertIn(f"--exclude-functions {no_merge_path}", merge_lines[0])
        cold_lines = [
            line
            for line in actions.read_text(encoding="utf-8").splitlines()
            if line.startswith("ir_size ") and "compress-cold-rodata" in line
        ]
        self.assertEqual(1, len(cold_lines))
        self.assertIn(f"--cold-rodata-exclude-functions {no_merge_path}", cold_lines[0])

    def test_cold_rodata_exclude_collects_cli_and_tui_probes_and_macos_startup_exclude(self) -> None:
        from scripts.pgso import macos as macos_platform
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        # macOS enables the 4 direct CLI startup scenarios in both STARTUP_SCENARIOS
        # and STARTUP_EXCLUDE_SCENARIOS, matching Linux.
        self.assertEqual(
            ("direct-help", "direct-version", "direct-status", "direct-sessions"),
            macos_platform.STARTUP_SCENARIOS,
        )
        self.assertEqual(
            ("direct-help", "direct-version", "direct-status", "direct-sessions"),
            macos_platform.STARTUP_EXCLUDE_SCENARIOS,
        )

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        populated_checks_log = self.root / "populated-checks.txt"
        google_checks_log = self.root / "google-checks.txt"
        error_checks_log = self.root / "error-checks.txt"
        ask_checks_log = self.root / "ask-checks.txt"
        session_fixture_args_log = self.root / "session-fixture-args.txt"
        fake_bin = self.root / "fake-instrumented-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, pathlib, stat, sys\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "rc = 0\n"
            "if 'status-google-populated-' in pat:\n"
            "    assert os.environ.get('FX_DISABLE_KEYCHAIN') == '1', os.environ\n"
            "    assert os.environ.get('FX_PROVIDER') == 'google', os.environ\n"
            "    assert os.environ.get('HTTP_PROXY') == 'http://127.0.0.1:9', os.environ\n"
            "    assert os.environ.get('HTTPS_PROXY') == 'http://127.0.0.1:9', os.environ\n"
            "    assert os.environ.get('NO_PROXY') == '127.0.0.1,localhost', os.environ\n"
            "    fx_home = pathlib.Path(os.environ['FX_HOME'])\n"
            "    assert stat.S_IMODE(fx_home.stat().st_mode) == 0o700, oct(fx_home.stat().st_mode)\n"
            "    gpath = fx_home / 'google-auth.json'\n"
            "    assert gpath.is_file(), gpath\n"
            "    assert stat.S_IMODE(gpath.stat().st_mode) == 0o600, oct(gpath.stat().st_mode)\n"
            "    gdata = json.loads(gpath.read_text(encoding='utf-8'))\n"
            "    sub = gdata.get('active_account_sub')\n"
            "    assert gdata.get('schema_version') == 1 and sub in gdata.get('accounts', {}), gdata\n"
            "    assert len(gdata['accounts'][sub]['dpop_private_key']) == 43, gdata\n"
            f"    with pathlib.Path({str(google_checks_log)!r}).open('a', encoding='utf-8') as f:\n"
            "        f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "elif 'unknown-flag-' in pat:\n"
            "    rc = 2\n"
            f"    with pathlib.Path({str(error_checks_log)!r}).open('a', encoding='utf-8') as f:\n"
            "        f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "elif 'resume-missing-' in pat:\n"
            "    rc = 1\n"
            f"    with pathlib.Path({str(error_checks_log)!r}).open('a', encoding='utf-8') as f:\n"
            "        f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "elif 'ask-' in pat:\n"
            "    assert os.environ.get('FX_GATEWAY_BASE_URL', '').startswith('http://127.0.0.1:'), os.environ\n"
            "    assert os.environ.get('FX_GATEWAY_CHAT_URL', '').endswith('/v4/ai/language-model'), os.environ\n"
            "    assert os.environ.get('AI_GATEWAY_API_KEY'), os.environ\n"
            "    assert os.environ.get('HTTP_PROXY') == 'http://127.0.0.1:9', os.environ\n"
            "    assert os.environ.get('HTTPS_PROXY') == 'http://127.0.0.1:9', os.environ\n"
            "    assert os.environ.get('NO_PROXY') == '127.0.0.1,localhost', os.environ\n"
            f"    with pathlib.Path({str(ask_checks_log)!r}).open('a', encoding='utf-8') as f:\n"
            "        f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "elif '-populated-' in pat:\n"
            "    assert os.environ.get('HTTP_PROXY') == 'http://127.0.0.1:9', os.environ\n"
            "    assert os.environ.get('HTTPS_PROXY') == 'http://127.0.0.1:9', os.environ\n"
            "    assert os.environ.get('NO_PROXY') == '127.0.0.1,localhost', os.environ\n"
            "    fx_home = pathlib.Path(os.environ['FX_HOME'])\n"
            "    assert (fx_home / 'sessions' / 'benchmark-session-00' / 'session.json').is_file(), fx_home\n"
            "    settings = json.loads((fx_home / 'settings.json').read_text(encoding='utf-8'))\n"
            "    assert settings.get('model'), settings\n"
            "    assert settings.get('workspaces'), settings\n"
            "    mcp = json.loads((fx_home / 'mcp.json').read_text(encoding='utf-8'))\n"
            "    assert 'sample-stdio' in mcp.get('mcpServers', {}), mcp\n"
            "    assert mcp['mcpServers'].get('sample-http', {}).get('type') == 'http', mcp\n"
            "    project_cfg = json.loads((pathlib.Path.cwd() / '.fx.json').read_text(encoding='utf-8'))\n"
            "    assert 'mcpServers' in project_cfg, project_cfg\n"
            f"    with pathlib.Path({str(populated_checks_log)!r}).open('a', encoding='utf-8') as f:\n"
            "        f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n"
            "sys.exit(rc)\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)

        tui_invocations_log = self.root / "tui-invocations.txt"
        fake_repo = self.root / "fake-repo"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import json, os, pathlib, sys\n"
            f"with pathlib.Path({str(tui_invocations_log)!r}).open('a', encoding='utf-8') as f:\n"
            "    f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "envs = {}\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv):\n"
            "        k, _, v = sys.argv[i + 1].partition('=')\n"
            "        envs[k] = v\n"
            "pat = envs.get('LLVM_PROFILE_FILE', '')\n"
            "if 'tui-populated-mcp-' in pat:\n"
            "    assert '--isolated-home' not in sys.argv, sys.argv\n"
            "    cwd = pathlib.Path(sys.argv[sys.argv.index('--cwd') + 1])\n"
            "    project_cfg = json.loads((cwd / '.fx.json').read_text(encoding='utf-8'))\n"
            "    assert 'mcpServers' in project_cfg, project_cfg\n"
            "    fx_home = pathlib.Path(envs['FX_HOME'])\n"
            "    assert pathlib.Path(envs['HOME']) == fx_home.parent, envs\n"
            "    mcp = json.loads((fx_home / 'mcp.json').read_text(encoding='utf-8'))\n"
            "    assert 'sample-stdio' in mcp.get('mcpServers', {}), mcp\n"
            "    assert mcp['mcpServers'].get('sample-http', {}).get('type') == 'http', mcp\n"
            "    assert (fx_home / 'sessions' / 'benchmark-session-00' / 'session.json').is_file(), fx_home\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            f"pathlib.Path({str(session_fixture_args_log)!r}).write_text(' '.join(sys.argv[1:]) + '\\n', encoding='utf-8')\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "s = home / '.fx' / 'sessions' / 'benchmark-session-00'\n"
            "s.mkdir(parents=True, exist_ok=True)\n"
            "(s / 'session.json').write_text('{}', encoding='utf-8')\n",
            encoding="utf-8",
        )

        merged_inputs_log = self.root / "merged-inputs.txt"
        llvm_profdata = self.root / "fake-profdata"
        llvm_profdata.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "if sys.argv[1] == 'merge':\n"
            "    out_idx = sys.argv.index('-output')\n"
            "    out = pathlib.Path(sys.argv[out_idx + 1])\n"
            f"    pathlib.Path({str(merged_inputs_log)!r}).write_text('\\n'.join(sys.argv[out_idx + 2:]) + '\\n')\n"
            "    out.write_bytes(b'merged')\n"
            "elif sys.argv[1] == 'show':\n"
            "    out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])\n"
            "    out.write_text(\n"
            "        'Counters:\\n'\n"
            "        '  fx;tui.first_frame:\\n'\n"
            "        '    Hash: 0x1\\n'\n"
            "        '    Counters: 1\\n'\n"
            "        '    Block counts: [1]\\n'\n"
            "        '  fx;cli.completion_zsh:\\n'\n"
            "        '    Hash: 0x2\\n'\n"
            "        '    Counters: 1\\n'\n"
            "        '    Block counts: [1]\\n'\n"
            "        '  fx;record_tape.configureWithOptions:\\n'\n"
            "        '    Hash: 0x4\\n'\n"
            "        '    Counters: 1\\n'\n"
            "        '    Block counts: [1]\\n'\n"
            "        '  fx;session_store.CandidateIterator.nextId:\\n'\n"
            "        '    Hash: 0x5\\n'\n"
            "        '    Counters: 1\\n'\n"
            "        '    Block counts: [1]\\n'\n"
            "        '  fx;cold.never_ran:\\n'\n"
            "        '    Hash: 0x3\\n'\n"
            "        '    Counters: 1\\n'\n"
            "        '    Block counts: [0]\\n'\n"
            "    )\n",
            encoding="utf-8",
        )
        llvm_profdata.chmod(0o755)
        toolchain = self.make_toolchain(llvm_profdata=llvm_profdata)

        out_path = collect_cold_rodata_exclude_functions(
            toolchain,
            self.paths,
            no_merge_functions=self.paths.no_merge_functions,
            instrumented_binary=fake_bin,
            repo_root=fake_repo,
        )
        self.assertEqual(self.paths.logs / "cold-rodata-exclude.txt", out_path)
        self.assertEqual(
            "bench.executed\ncli.completion_zsh\nrecord_tape.configureWithOptions\nsession_store.CandidateIterator.nextId\ntui.first_frame\n",
            out_path.read_text(encoding="utf-8"),
        )
        merged_inputs = merged_inputs_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(20, len(merged_inputs), merged_inputs)
        for tag in (
            "completion-zsh-",
            "mcp-help-",
            "config-help-",
            "sessions-populated-json-",
            "sessions-populated-paginated-",
            "sessions-populated-text-",
            "status-populated-json-",
            "status-populated-text-",
            "config-populated-json-",
            "mcp-list-populated-json-",
            "mcp-list-populated-text-",
            "status-google-populated-json-",
            "status-google-populated-text-",
            "tui-first-frame-",
            "tui-debug-record-",
            "tui-populated-mcp-",
            "unknown-flag-",
            "resume-missing-",
            "ask-file-tools-",
            "ask-streaming-shell-",
        ):
            self.assertTrue(any(tag in item for item in merged_inputs), (tag, merged_inputs))
        self.assertIn("--sessions 40", session_fixture_args_log.read_text(encoding="utf-8"))
        populated_ran = populated_checks_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            [
                "sessions --json",
                "sessions --json --limit 20",
                "sessions",
                "status --json",
                "status",
                "config --json",
                "mcp list --json",
                "mcp list",
            ],
            populated_ran,
        )
        google_ran = google_checks_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(["status --json", "status"], google_ran)
        error_ran = error_checks_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(["--definitely-unknown-flag", "--resume nonexistent-id-xyz"], error_ran)
        ask_ran = ask_checks_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(2, len(ask_ran), ask_ran)
        self.assertTrue(all(line.startswith("ask ") for line in ask_ran), ask_ran)
        tui_invocations = tui_invocations_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(3, len(tui_invocations), tui_invocations)
        for line in tui_invocations:
            self.assertIn("--env FX_GATEWAY_BASE_URL=http://127.0.0.1:9", line)
            self.assertIn("--env FX_TEST_GATEWAY_MODELS_URL=http://127.0.0.1:9/coding-agent/v1/models", line)
            self.assertIn("--env HTTP_PROXY=http://127.0.0.1:9", line)
            self.assertIn("--env HTTPS_PROXY=http://127.0.0.1:9", line)
            self.assertIn("--env NO_PROXY=127.0.0.1,localhost", line)
        self.assertIn("--isolated-home", tui_invocations[0])
        self.assertNotIn("FX_DEBUG_RECORD=1", tui_invocations[0])
        self.assertIn("--isolated-home", tui_invocations[1])
        self.assertIn("--env FX_DEBUG_RECORD=1", tui_invocations[1])
        self.assertNotIn("--isolated-home", tui_invocations[2])
        self.assertIn("--cwd ", tui_invocations[2])
        self.assertIn("--runs 2", tui_invocations[2])
        self.assertIn("tui-populated-mcp-", tui_invocations[2])
        summary = json.loads((self.paths.logs / "cold-rodata-probes-summary.json").read_text(encoding="utf-8"))
        self.assertEqual(20, summary["raw_profiles"])

    def test_cold_rodata_exclude_fails_closed_when_error_probe_exits_zero(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-zero-error-probe-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-zero-error-probe"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(PgsoError, "exit code 0"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )
        self.assertTrue((self.paths.logs / "cold-rodata-probe-unknown-flag.json").is_file())

    def test_cold_rodata_exclude_fails_closed_when_ask_probe_writes_no_profile(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-silent-ask-probe-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if 'ask-file-tools-' in pat:\n"
            "    sys.exit(0)\n"
            "rc = 2 if 'unknown-flag-' in pat else (1 if 'resume-missing-' in pat else 0)\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n"
            "sys.exit(rc)\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-silent-ask-probe"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(PgsoError, "ask-file-tools.*raw profile"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_extract_tool_result_handle_matches_xml_and_json_formats(self) -> None:
        from scripts.pgso.pipeline import _extract_tool_result_handle

        xml_body = b'{"prompt":[{"role":"tool","content":[{"type":"tool-result","output":"<tool_result_handle>fx-xml-1</tool_result_handle>"}]}]}'
        self.assertEqual("fx-xml-1", _extract_tool_result_handle(xml_body))

        json_raw = b'{"full_output_handle":"fx-command-replay-raw-2"}'
        self.assertEqual("fx-command-replay-raw-2", _extract_tool_result_handle(json_raw))

        nested_shell = json.dumps(
            {
                "prompt": [
                    {
                        "role": "tool",
                        "content": [
                            {
                                "type": "tool-result",
                                "output": {
                                    "type": "text",
                                    "value": json.dumps(
                                        {
                                            "state": "completed",
                                            "output_truncated": True,
                                            "full_output_handle": "fx-command-replay-nested-3.bin",
                                        }
                                    ),
                                },
                            }
                        ],
                    }
                ]
            }
        ).encode("utf-8")
        self.assertEqual("fx-command-replay-nested-3.bin", _extract_tool_result_handle(nested_shell))
        self.assertIsNone(_extract_tool_result_handle(b'{"prompt":[{"role":"tool","content":[{"type":"tool-result","output":"no handle"}]}]}'))

    def test_cold_rodata_exclude_fails_closed_when_streaming_shell_emits_no_handle(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-no-handle-ask-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, pathlib, sys, urllib.request\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if 'ask-streaming-shell-' in pat:\n"
            "    url = os.environ['FX_GATEWAY_CHAT_URL']\n"
            "    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))\n"
            "    req0 = urllib.request.Request(url, data=json.dumps({'prompt': [{'role': 'user', 'content': 'go'}]}).encode(), method='POST')\n"
            "    opener.open(req0, timeout=5).read()\n"
            "    turn1 = {'prompt': [{'role': 'tool', 'content': [{'type': 'tool-result', 'output': 'short output without handle'}]}]}\n"
            "    req1 = urllib.request.Request(url, data=json.dumps(turn1).encode(), method='POST')\n"
            "    opener.open(req1, timeout=5).read()\n"
            "rc = 2 if 'unknown-flag-' in pat else (1 if 'resume-missing-' in pat else 0)\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n"
            "sys.exit(rc)\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-no-handle-ask"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(PgsoError, "ask-streaming-shell.*read_tool_result"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_streaming_shell_triggers_read_tool_result(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        sse_log = self.root / "streaming-shell-turn1-sse.txt"
        fake_bin = self.root / "fake-handle-ask-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, pathlib, sys, urllib.request\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if 'ask-streaming-shell-' in pat:\n"
            "    url = os.environ['FX_GATEWAY_CHAT_URL']\n"
            "    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))\n"
            "    req0 = urllib.request.Request(url, data=json.dumps({'prompt': [{'role': 'user', 'content': 'go'}]}).encode(), method='POST')\n"
            "    opener.open(req0, timeout=5).read()\n"
            "    shell_out = json.dumps({'output_truncated': True, 'full_output_handle': 'fx-command-replay-probe-99.bin'})\n"
            "    turn1 = {'prompt': [{'role': 'tool', 'content': [{'type': 'tool-result', 'output': {'type': 'text', 'value': shell_out}}]}]}\n"
            "    req1 = urllib.request.Request(url, data=json.dumps(turn1).encode(), method='POST')\n"
            "    body1 = opener.open(req1, timeout=5).read().decode('utf-8')\n"
            f"    pathlib.Path({str(sse_log)!r}).write_text(body1, encoding='utf-8')\n"
            "rc = 2 if 'unknown-flag-' in pat else (1 if 'resume-missing-' in pat else 0)\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n"
            "sys.exit(rc)\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-handle-ask"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )
        llvm_profdata = self.root / "fake-profdata-handle"
        llvm_profdata.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "if sys.argv[1] == 'merge':\n"
            "    pathlib.Path(sys.argv[sys.argv.index('-output') + 1]).write_bytes(b'merged')\n"
            "elif sys.argv[1] == 'show':\n"
            "    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text('Counters:\\n  fx;probe.ok:\\n    Hash: 0x1\\n    Counters: 1\\n    Block counts: [1]\\n')\n",
            encoding="utf-8",
        )
        llvm_profdata.chmod(0o755)
        collect_cold_rodata_exclude_functions(
            self.make_toolchain(llvm_profdata=llvm_profdata),
            self.paths,
            no_merge_functions=self.paths.no_merge_functions,
            instrumented_binary=fake_bin,
            repo_root=fake_repo,
        )
        turn1_sse = sse_log.read_text(encoding="utf-8")
        self.assertIn('"toolName":"read_tool_result"', turn1_sse)
        self.assertIn('"handle":"fx-command-replay-probe-99.bin"', turn1_sse)

    def test_cold_rodata_exclude_fails_closed_when_populated_tui_probe_writes_no_profile(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-ok-cli-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-silent-pop-tui"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if 'tui-populated-mcp-' in pat:\n"
            "            sys.exit(0)\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(PgsoError, "tui-populated-mcp"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_fails_closed_when_google_status_probe_writes_no_profile(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-silent-google-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if 'status-google-populated-json-' in pat:\n"
            "    sys.exit(0)\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-silent-google"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text("pass\n", encoding="utf-8")

        with self.assertRaisesRegex(PgsoError, "status-google-populated-json"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_fails_closed_when_populated_probe_writes_no_profile(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-silent-populated-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "if sys.argv[1:] == ['sessions', '--json']:\n"
            "    sys.exit(0)\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-silent-populated"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "first_frame.py").write_text("pass\n", encoding="utf-8")
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(PgsoError, "sessions-populated-json.*raw profile"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_fails_closed_when_debug_record_probe_writes_no_profile(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-ok-cli-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-silent-debug-record"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "if 'FX_DEBUG_RECORD=1' in sys.argv:\n"
            "    sys.exit(0)\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(PgsoError, "tui-debug-record.*raw profile"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_fails_closed_when_probe_writes_no_profile(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-silent-probe-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "if sys.argv[1:] == ['mcp', '--help']:\n"
            "    sys.exit(0)\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-silent"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "first_frame.py").write_text("pass\n", encoding="utf-8")
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text("pass\n", encoding="utf-8")

        with self.assertRaisesRegex(PgsoError, "mcp-help.*raw profile"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_fails_closed_when_probes_add_no_new_function(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        fake_bin = self.root / "fake-redundant-probe-fx"
        fake_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "pat = os.environ.get('LLVM_PROFILE_FILE', '')\n"
            "rc = 2 if 'unknown-flag-' in pat else (1 if 'resume-missing-' in pat else 0)\n"
            "if '%m-%p-%c.profraw' in pat:\n"
            "    out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "    out.write_bytes(b'raw')\n"
            "sys.exit(rc)\n",
            encoding="utf-8",
        )
        fake_bin.chmod(0o755)
        fake_repo = self.root / "fake-repo-redundant"
        (fake_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (fake_repo / "benchmarks" / "session_list_fixture.py").write_text(
            "import pathlib, sys\n"
            "home = pathlib.Path(sys.argv[sys.argv.index('--home') + 1])\n"
            "(home / '.fx' / 'sessions').mkdir(parents=True, exist_ok=True)\n",
            encoding="utf-8",
        )
        (fake_repo / "benchmarks" / "first_frame.py").write_text(
            "import os, pathlib, sys\n"
            "for i, a in enumerate(sys.argv):\n"
            "    if a == '--env' and i + 1 < len(sys.argv) and sys.argv[i+1].startswith('LLVM_PROFILE_FILE='):\n"
            "        pat = sys.argv[i+1].split('=', 1)[1]\n"
            "        if '%m-%p-%c.profraw' in pat:\n"
            "            out = pathlib.Path(pat.replace('%m', 'mod').replace('%p', str(os.getpid())).replace('%c', ''))\n"
            "            out.write_bytes(b'tui-raw')\n",
            encoding="utf-8",
        )
        llvm_profdata = self.root / "fake-profdata-redundant"
        llvm_profdata.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "if sys.argv[1] == 'merge':\n"
            "    pathlib.Path(sys.argv[sys.argv.index('-output') + 1]).write_bytes(b'merged')\n"
            "elif sys.argv[1] == 'show':\n"
            "    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text(\n"
            "        'Counters:\\n'\n"
            "        '  fx;bench.executed:\\n'\n"
            "        '    Hash: 0x1\\n'\n"
            "        '    Counters: 1\\n'\n"
            "        '    Block counts: [1]\\n'\n"
            "    )\n",
            encoding="utf-8",
        )
        llvm_profdata.chmod(0o755)
        toolchain = self.make_toolchain(llvm_profdata=llvm_profdata)

        with self.assertRaisesRegex(PgsoError, "added no new functions"):
            collect_cold_rodata_exclude_functions(
                toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=fake_repo,
            )

    def test_cold_rodata_exclude_fails_closed_without_instrumented_binary_or_first_frame_script(self) -> None:
        from scripts.pgso.pipeline import collect_cold_rodata_exclude_functions

        self.paths.no_merge_functions.parent.mkdir(parents=True, exist_ok=True)
        self.paths.no_merge_functions.write_text("bench.executed\n", encoding="utf-8")

        with self.assertRaisesRegex(PgsoError, "instrumented binary"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=None,
            )

        fake_bin = self.root / "fake-fx-no-script"
        fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_bin.chmod(0o755)
        empty_repo = self.root / "empty-repo"
        empty_repo.mkdir(parents=True, exist_ok=True)
        with self.assertRaisesRegex(PgsoError, "first_frame\\.py"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=empty_repo,
            )

        (empty_repo / "benchmarks").mkdir(parents=True, exist_ok=True)
        (empty_repo / "benchmarks" / "first_frame.py").write_text("pass\n", encoding="utf-8")
        with self.assertRaisesRegex(PgsoError, "session_list_fixture\\.py"):
            collect_cold_rodata_exclude_functions(
                self.toolchain,
                self.paths,
                no_merge_functions=self.paths.no_merge_functions,
                instrumented_binary=fake_bin,
                repo_root=empty_repo,
            )

    def cold_rodata_locks(self, target: pathlib.Path):
        """The ways `target` cannot be checked, each as a name and a context:
        what Python 3.14 shows in a folder that cannot be searched, mocked on
        every Python, then, where the mode holds for this user, its real
        folder at 000."""
        import os

        from scripts.pgso.tests.test_unreadable_paths import mode_holds, unsearchable_on_3_14

        yield "3.14 view", lambda: unsearchable_on_3_14(target)
        folder = target.parent
        folder.chmod(0)
        try:
            holds = mode_holds(lambda: os.stat(target))
        finally:
            folder.chmod(0o755)
        if holds:

            @contextlib.contextmanager
            def locked():
                folder.chmod(0)
                try:
                    yield
                finally:
                    folder.chmod(0o755)

            yield "folder at 000", locked

    def test_cold_rodata_inputs_in_a_folder_that_cannot_be_searched_are_named(self) -> None:
        # A bare is_file() says False on 3.14 for a file in a folder that
        # cannot be searched, so each input would be "missing" (or the probe
        # "wrote no" profile); on 3.12 and 3.13 some raise raw.
        from scripts.pgso import pipeline

        locked = self.root / "locked\x1b[2J\n::error::x"
        locked.mkdir()
        listed = locked / "exclude.txt"
        listed.write_text("bench.executed\n", encoding="utf-8")
        binary = locked / "instrumented-fx"
        binary.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        binary.chmod(0o755)
        repo = self.root / "repo"
        script = repo / "benchmarks" / "first_frame.py"
        script.parent.mkdir(parents=True)
        script.write_text("", encoding="utf-8")
        fixture_repo = self.root / "fixture-repo"
        (fixture_repo / "benchmarks").mkdir(parents=True)
        (fixture_repo / "benchmarks" / "first_frame.py").write_text("", encoding="utf-8")
        fixture_script = fixture_repo / "benchmarks" / "session_list_fixture.py"
        fixture_script.write_text("", encoding="utf-8")
        good = self.root / "good-no-merge.txt"
        good.write_text("bench.executed\n", encoding="utf-8")
        fake_bin = self.root / "fake-fx"
        fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_bin.chmod(0o755)
        self.paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde")

        def outputs(argv, **_kwargs):
            for argument in argv:
                path = pathlib.Path(argument)
                if str(path).startswith(str(self.paths.root)) and not path.exists():
                    path.write_bytes(b"BC\xc0\xde")
            if "run-passes" in argv:
                passes = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--pass"]
                return mock.Mock(
                    stdout=json.dumps({"pass": "run-passes", "passes": {p: {"pass": p} for p in passes}}),
                    stderr="",
                )
            return mock.Mock(stdout='{"pass": "ok"}', stderr="")

        def rewrite():
            with mock.patch.object(pipeline, "run_checked", side_effect=outputs):
                pipeline.rewrite_sparse_constants(self.toolchain, self.paths, cold_rodata_exclude_functions=listed)

        cases = (
            ("cold-rodata exclude list", listed, rewrite),
            ("no-merge function list", listed, lambda: pipeline.collect_cold_rodata_exclude_functions(self.toolchain, self.paths, no_merge_functions=listed)),
            ("instrumented binary", binary, lambda: pipeline.collect_cold_rodata_exclude_functions(self.toolchain, self.paths, no_merge_functions=good, instrumented_binary=binary)),
            ("cold-rodata TUI probe script", script, lambda: pipeline.collect_cold_rodata_exclude_functions(self.toolchain, self.paths, no_merge_functions=good, instrumented_binary=fake_bin, repo_root=repo)),
        )
        for what, target, run in cases:
            for how, lock in self.cold_rodata_locks(target):
                with self.subTest(what=what, case=how):
                    with lock(), self.assertRaises(PgsoError) as raised:
                        run()
                    message = str(raised.exception)
                    self.assertEqual(f"could not read {what}: {display(str(target))}: Permission denied", message)
                    self.assertNotIn("\n", message)
                    self.assertNotIn("\x1b", message)
        with self.subTest(what="cold-rodata session fixture script", case="3.14 view"):
            from scripts.pgso.tests.test_unreadable_paths import unsearchable_on_3_14

            with unsearchable_on_3_14(fixture_script), self.assertRaises(PgsoError) as raised:
                pipeline.collect_cold_rodata_exclude_functions(
                    self.toolchain,
                    self.paths,
                    no_merge_functions=good,
                    instrumented_binary=fake_bin,
                    repo_root=fixture_repo,
                )
            self.assertEqual(
                f"could not read cold-rodata session fixture script: {display(str(fixture_script))}: Permission denied",
                str(raised.exception),
            )
        with self.subTest(what="a list that is really missing keeps its message"):
            gone = self.root / "gone.txt"
            with self.assertRaises(PgsoError) as raised:
                pipeline.collect_cold_rodata_exclude_functions(self.toolchain, self.paths, no_merge_functions=gone)
            self.assertEqual(f"no-merge function list is missing: {display(str(gone))}", str(raised.exception))

    def test_a_cold_rodata_probe_profile_that_cannot_be_checked_is_named(self) -> None:
        # The probe's profiles are not listed with glob and checked with a bare
        # is_file(): on 3.14 a profile in a folder that cannot be searched would
        # make the probe look as if it wrote nothing.
        import os

        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import mode_holds, unsearchable_on_3_14

        good = self.root / "good-no-merge.txt"
        good.write_text("bench.executed\n", encoding="utf-8")
        fake_bin = self.root / "fake-fx"
        fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_bin.chmod(0o755)
        probe_dir = self.paths.profiles / "cold-rodata-probes"
        written: list[pathlib.Path] = []

        def probe(lock):
            def run_checked(argv, **kwargs):
                pattern = kwargs["env"]["LLVM_PROFILE_FILE"]
                profile = pathlib.Path(pattern.replace("%m", "mod").replace("%p", "1").replace("%c", ""))
                profile.write_bytes(b"raw")
                written.append(profile)
                lock(profile)
                return mock.Mock(stdout="", stderr="")
            return run_checked

        def run(lock):
            with mock.patch.object(pipeline, "run_checked", side_effect=probe(lock)), self.assertRaises(PgsoError) as raised:
                pipeline.collect_cold_rodata_exclude_functions(self.toolchain, self.paths, no_merge_functions=good, instrumented_binary=fake_bin)
            return str(raised.exception)

        with self.subTest(case="3.14 view"):
            views = contextlib.ExitStack()
            message = run(lambda profile: views.enter_context(unsearchable_on_3_14(profile)))
            views.close()
            self.assertEqual(f"could not read cold-rodata probe profile: {written[-1]}: Permission denied", message)
        for leftover in written:
            leftover.unlink(missing_ok=True)
        probe_dir.mkdir(parents=True, exist_ok=True)
        (probe_dir / "probe").write_bytes(b"")
        probe_dir.chmod(0o444)
        try:
            holds = mode_holds(lambda: os.stat(probe_dir / "probe"))
        finally:
            probe_dir.chmod(0o755)
        (probe_dir / "probe").unlink()
        if holds:
            for mode, wanted in ((0o444, lambda: f"could not read cold-rodata probe profile: {written[-1]}: Permission denied"), (0o000, lambda: f"could not read cold-rodata probe profile folder: {probe_dir}: Permission denied")):
                with self.subTest(case=f"folder at {mode:o}"):
                    try:
                        message = run(lambda _profile, mode=mode: probe_dir.chmod(mode))
                    finally:
                        probe_dir.chmod(0o755)
                    self.assertEqual(wanted(), message)
                for leftover in written:
                    leftover.unlink(missing_ok=True)

    def test_a_probe_folder_that_cannot_be_listed_fails_before_the_probe_runs(self) -> None:
        # The stale-profile cleanup does not list the folder with glob, which
        # gives no names for a folder it cannot list: the old profiles would
        # stay and the probe would run (30 to 60 s) before its profiles could
        # not be read.
        import os

        from scripts.pgso import pipeline
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        good = self.root / "good-no-merge.txt"
        good.write_text("bench.executed\n", encoding="utf-8")
        fake_bin = self.root / "fake-fx"
        fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_bin.chmod(0o755)
        probe_dir = self.paths.profiles / "cold-rodata-probes"
        probe_dir.mkdir(parents=True, exist_ok=True)
        # The fake probe stops the run after the first one, a CLI probe, and
        # notes whether that probe's stale profile was still there.
        first_tag = pipeline._COLD_RODATA_CLI_PROBES[0][0]
        stale = probe_dir / f"{first_tag}-old-1-.profraw"
        started: list[tuple[str, bool]] = []

        def run_checked(argv, **kwargs):
            pattern = kwargs["env"]["LLVM_PROFILE_FILE"]
            started.append((pathlib.Path(pattern).name.split("-%m")[0], stale.exists()))
            pathlib.Path(pattern.replace("%m", "mod").replace("%p", "1").replace("%c", "")).write_bytes(b"raw")
            raise PgsoError("stop after the first probe")

        def run() -> str:
            with mock.patch.object(pipeline, "run_checked", side_effect=run_checked), self.assertRaises(PgsoError) as raised:
                pipeline.collect_cold_rodata_exclude_functions(self.toolchain, self.paths, no_merge_functions=good, instrumented_binary=fake_bin)
            return str(raised.exception)

        def clean() -> None:
            for entry in probe_dir.iterdir():
                entry.unlink()
            stale.write_bytes(b"old")
            started.clear()

        wanted = f"could not read cold-rodata probe profile folder: {probe_dir}: Permission denied"
        with self.subTest(case="a folder that can be listed"):
            clean()
            self.assertEqual("stop after the first probe", run())
            self.assertEqual([(first_tag, False)], started)
            self.assertFalse(stale.exists())
        real_names = pipeline.matching_names

        def refused(folder, pattern):
            if folder == probe_dir:
                raise PermissionError(13, "Permission denied", str(folder))
            return real_names(folder, pattern)

        with self.subTest(case="a listing refused"):
            clean()
            with mock.patch.object(pipeline, "matching_names", side_effect=refused):
                self.assertEqual(wanted, run())
            self.assertEqual([], started)
        clean()
        probe_dir.chmod(0o333)
        try:
            holds = mode_holds(lambda: os.listdir(probe_dir))
        finally:
            probe_dir.chmod(0o755)
        if holds:
            for mode in (0o333, 0o000):
                with self.subTest(case=f"folder at {mode:o}"):
                    clean()
                    probe_dir.chmod(mode)
                    try:
                        message = run()
                    finally:
                        probe_dir.chmod(0o755)
                    self.assertEqual(wanted, message)
                    self.assertEqual([], started)
                    self.assertTrue(stale.exists())

    def test_rewrite_sparse_constants_reports_a_no_merge_list_it_cannot_read(self) -> None:
        # A no-merge list without read permission must not end the run in a
        # traceback.
        from scripts.pgso import pipeline

        listed = self.root / "unreadable\n[pgso] no-merge.txt"
        listed.write_text("bench.executed\n", encoding="utf-8")
        self.paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde")
        started: list[tuple[str, ...]] = []

        def run_checked(argv, **_kwargs):
            started.append(tuple(argv))
            for argument in argv:
                path = pathlib.Path(argument)
                if str(path).startswith(str(self.paths.root)) and not path.exists():
                    path.write_bytes(b"BC\xc0\xde")
            if "run-passes" in argv:
                passes = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--pass"]
                return mock.Mock(
                    stdout=json.dumps({"pass": "run-passes", "passes": {p: {"pass": p} for p in passes}}),
                    stderr="",
                )
            return mock.Mock(stdout='{"pass": "ok"}', stderr="")

        # Both the read and, before Python 3.14, is_file() in a folder
        # without search permission raise PermissionError.
        for method in ("read_text", "is_file"):
            with self.subTest(method=method):
                started.clear()
                real = getattr(pathlib.Path, method)

                def denied(path, *args, _real=real, **kwargs):
                    if path == listed:
                        raise PermissionError(13, "Permission denied", str(listed))
                    return _real(path, *args, **kwargs)

                with (
                    mock.patch.object(pipeline, "run_checked", side_effect=run_checked),
                    mock.patch.object(pathlib.Path, method, denied),
                    self.assertRaises(PgsoError) as caught,
                ):
                    pipeline.rewrite_sparse_constants(self.toolchain, self.paths, no_merge_functions=listed)
                message = str(caught.exception)
                self.assertEqual(
                    "could not read no-merge function list: " + display(str(listed)) + ": Permission denied",
                    message,
                )
                self.assertNotIn("\n", message)
                self.assertTrue(any("sparse-constants" in argv for argv in started))
                self.assertFalse(any("merge-similar-cold" in " ".join(argv) or "ir_merge_similar" in " ".join(argv) for argv in started))

    def test_rewrite_sparse_constants_escapes_a_missing_no_merge_list(self) -> None:
        # The "is missing" message of this list is escaped with display(), as
        # the opt-size messages are.
        from scripts.pgso import pipeline

        missing = self.root / "gone\n[pgso] fake\x1b[2J\u202e.txt"
        self.paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde")
        started: list[tuple[str, ...]] = []

        def run_checked(argv, **_kwargs):
            started.append(tuple(argv))
            for argument in argv:
                path = pathlib.Path(argument)
                if str(path).startswith(str(self.paths.root)) and not path.exists():
                    path.write_bytes(b"BC\xc0\xde")
            if "run-passes" in argv:
                passes = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--pass"]
                return mock.Mock(
                    stdout=json.dumps({"pass": "run-passes", "passes": {p: {"pass": p} for p in passes}}),
                    stderr="",
                )
            return mock.Mock(stdout='{"pass": "ok"}', stderr="")

        with mock.patch.object(pipeline, "run_checked", side_effect=run_checked), self.assertRaises(PgsoError) as caught:
            pipeline.rewrite_sparse_constants(self.toolchain, self.paths, no_merge_functions=missing)
        message = str(caught.exception)
        self.assertEqual("no-merge function list is missing: " + display(str(missing)), message)
        for raw in ("\n", "\x1b", "\u202e"):
            self.assertNotIn(raw, message)
        self.assertTrue(any("sparse-constants" in argv for argv in started))
        self.assertFalse(any("merge-similar-cold" in " ".join(argv) or "ir_merge_similar" in " ".join(argv) for argv in started))

    def test_no_merge_functions_fails_closed_for_fx_when_profiles_execute_nothing(self) -> None:
        from scripts.pgso.pipeline import collect_no_merge_functions

        bench_profile = self.paths.profiles / "empty-bench.profdata"
        bench_profile.write_bytes(b"bench")
        llvm_profdata = self.write_executable(
            "fake-empty-profdata",
            """import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
out.write_text(
    'Counters:\\n'
    '  approval-review-bench;bench.unexecuted:\\n'
    '    Hash: 0x1\\n'
    '    Counters: 1\\n'
    '    Block counts: [0]\\n',
    encoding='utf-8',
)""",
        )
        toolchain = self.make_toolchain(llvm_profdata=llvm_profdata)
        with self.assertRaisesRegex(PgsoError, "executed no functions"):
            collect_no_merge_functions(
                toolchain,
                self.paths,
                benchmark_profiles=(bench_profile,),
            )

    def test_profile_use_rejects_optimizer_warnings(self) -> None:
        opt = self.write_executable(
            "warning-opt",
            """import pathlib,sys
output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
output.write_bytes(b'profile-use bitcode')
sys.stderr.write('optimizer warning')""",
        )
        toolchain = dataclasses.replace(self.toolchain, opt=opt)
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"profile")

        with self.assertRaisesRegex(PgsoError, "wrote unexpected stderr"):
            apply_profile(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
            )

    def test_profile_use_allows_only_llvm_return_path_warnings(self) -> None:
        # LLVM drops part of one function's profile when the function has no
        # return path; the v0.0.19 release stopped on this warning alone.
        warning = (
            "warning: /home/runner/work/_temp/fx-pgso-candidate/ir/pgso/fx.bc: "
            "Profile in core.cli.cli_surface.runNonInteractiveWithDeps partially ignored, "
            "possibly due to the lack of a return path.\n"
        )
        for stderr, allowed in ((warning, True), (warning * 2, True), (warning + "optimizer warning\n", False)):
            with self.subTest(allowed=allowed, lines=stderr.count("\n")):
                opt = self.write_executable(
                    f"return-path-opt-{allowed}-{stderr.count(chr(10))}",
                    f"""import pathlib,sys
output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
if 'profile-prep.bc' in output.name:
    output.write_bytes(b'BC\\xc0\\xdeprep')
    sys.exit(0)
output.write_bytes(b'profile-use bitcode')
sys.stderr.write({stderr!r})""",
                )
                toolchain = dataclasses.replace(self.toolchain, opt=opt)
                self.paths.bitcode.write_bytes(b"same bitcode")
                self.paths.merged_profile.write_bytes(b"profile")
                if allowed:
                    # Later steps need tools this test does not fake; profile use
                    # itself must pass and write its bitcode.
                    try:
                        apply_profile(toolchain, self.paths, sha256_file(self.paths.bitcode))
                    except PgsoError as error:
                        self.assertNotIn("unexpected stderr", str(error))
                    self.assertEqual(b"profile-use bitcode", self.paths.profile_use_base_bitcode.read_bytes())
                else:
                    with self.assertRaisesRegex(PgsoError, "profile use wrote unexpected stderr: optimizer warning"):
                        apply_profile(toolchain, self.paths, sha256_file(self.paths.bitcode))

    def test_profile_use_return_path_warnings_have_a_limit(self) -> None:
        # Many functions losing their profile would quietly weaken the build.
        from scripts.pgso.pipeline import MAX_RETURN_PATH_WARNINGS, check_profile_use_stderr

        line = "warning: fx.bc: Profile in fn.{} partially ignored, possibly due to the lack of a return path.\n"
        check_profile_use_stderr("".join(line.format(i) for i in range(MAX_RETURN_PATH_WARNINGS)))
        # Zig generic names and bitcode paths can contain spaces.
        spaced = (
            "warning: dir with space/fx.bc: Profile in "
            "array_list.Aligned([]const u8,null).appendSlice "
            "partially ignored, possibly due to the lack of a return path.\n"
        )
        check_profile_use_stderr(spaced)
        with self.assertRaisesRegex(PgsoError, "lost part of their profile"):
            check_profile_use_stderr("".join(line.format(i) for i in range(MAX_RETURN_PATH_WARNINGS + 1)))

    def test_profile_use_fails_when_compact_error_names_skips_unexpectedly(self) -> None:
        actions = self.root / "skip-actions"
        ir_size = self.write_executable(
            "skip-ir-size",
            """import json,pathlib,sys
if 'dropped-outputs' in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if 'check-outlined' in sys.argv:
    print('{}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b'BC\\xc0\\xdestaged')
skip = {
    "pass": "compact-error-names",
    "skipped": "error name table used other than by indexing it",
    "function": "demo.fn",
    "user_kind": "constant_expr(gep)",
}
if 'run-passes' in sys.argv:
    passes = [sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i] == '--pass']
    print(json.dumps({"pass": "run-passes", "passes": {p: (skip if p == "compact-error-names" else {"pass": p}) for p in passes}}))
elif 'compact-error-names' in sys.argv:
    print(json.dumps(skip))
else:
    print('{}')""",
        )
        toolchain = dataclasses.replace(self.profile_use_toolchain(actions), ir_size=ir_size)
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"profile")

        with self.assertRaisesRegex(
            PgsoError,
            r"compact-error-names skipped: error name table used other than by indexing it \(in demo\.fn, user=constant_expr\(gep\)\)",
        ):
            apply_profile(
                toolchain,
                self.paths,
                sha256_file(self.paths.bitcode),
            )

    def test_profile_use_warns_and_continues_when_non_fx_size_pass_skips(self) -> None:
        actions = self.root / "non-fx-skip-actions"
        ir_size = self.write_executable(
            "non-fx-skip-ir-size",
            """import json,pathlib,sys
if 'dropped-outputs' in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if 'check-outlined' in sys.argv:
    print('{}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b'BC\\xc0\\xdestaged')
skip = {
    "pass": "compact-error-names",
    "skipped": "error name table used other than by indexing it",
    "function": "demo.test_fn",
    "user_kind": "constant_expr(gep)",
}
if 'run-passes' in sys.argv:
    passes = [sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i] == '--pass']
    print(json.dumps({"pass": "run-passes", "passes": {p: (skip if p == "compact-error-names" else {"pass": p}) for p in passes}}))
elif 'compact-error-names' in sys.argv:
    print(json.dumps(skip))
else:
    print('{}')""",
        )
        paths = PipelinePaths.create(self.root / "run-unit-tests", selector="unit_tests")
        toolchain = dataclasses.replace(self.profile_use_toolchain(actions), ir_size=ir_size)
        paths.bitcode.write_bytes(b"same bitcode")
        paths.merged_profile.write_bytes(b"profile")

        captured = io.StringIO()
        with contextlib.redirect_stdout(captured):
            result = apply_profile(
                toolchain,
                paths,
                sha256_file(paths.bitcode),
            )

        self.assertEqual(paths.profile_use_bitcode, result)
        output = captured.getvalue()
        self.assertIn(
            "[pgso] warning: unit_tests: compact-error-names skipped: "
            "error name table used other than by indexing it (in demo.test_fn, user=constant_expr(gep))",
            output,
        )
        logged = json.loads((paths.logs / "compact-error-names.json").read_text())
        self.assertIn("error name table used other than by indexing it", logged["stdout"])

    def test_check_size_pass_not_skipped_rejects_non_object_json(self) -> None:
        from scripts.pgso.pipeline import _check_size_pass_not_skipped

        for payload in ("null", "[]", "42", '"ok"'):
            with self.subTest(payload=payload):
                with self.assertRaisesRegex(PgsoError, "non-object JSON summary"):
                    _check_size_pass_not_skipped("compact-error-names", payload, selector="fx")

    def test_profile_use_allows_compact_error_names_skip_when_no_table(self) -> None:
        actions = self.root / "notable-actions"
        ir_size = self.write_executable(
            "notable-ir-size",
            """import json,pathlib,sys
if 'dropped-outputs' in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if 'check-outlined' in sys.argv:
    print('{}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b'BC\\xc0\\xdestaged')
skip = {"pass": "compact-error-names", "skipped": "no error name table"}
if 'run-passes' in sys.argv:
    passes = [sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i] == '--pass']
    print(json.dumps({"pass": "run-passes", "passes": {p: (skip if p == "compact-error-names" else {"pass": p}) for p in passes}}))
elif 'compact-error-names' in sys.argv:
    print(json.dumps(skip))
else:
    print('{}')""",
        )
        toolchain = dataclasses.replace(self.profile_use_toolchain(actions), ir_size=ir_size)
        self.paths.bitcode.write_bytes(b"same bitcode")
        self.paths.merged_profile.write_bytes(b"profile")

        apply_profile(
            toolchain,
            self.paths,
            sha256_file(self.paths.bitcode),
        )

    def test_discover_compiler_runtime_uses_pipeline_global_cache(self) -> None:
        from scripts.pgso.pipeline import _discover_compiler_runtime

        archive = self.root / "libcompiler_rt.a"
        archive.write_bytes(b"archive")
        captured: dict[str, object] = {}

        def fake_run(argv, **kwargs):
            captured["argv"] = argv
            captured["env"] = kwargs["env"]
            return types.SimpleNamespace(stdout=f"zig ld {archive}\n", stderr="")

        with mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_run):
            found = _discover_compiler_runtime(self.toolchain, self.paths)
        self.assertEqual(archive, found)
        self.assertEqual(str(self.paths.global_cache), captured["env"]["ZIG_GLOBAL_CACHE_DIR"])

    def test_discover_compiler_runtime_resolves_relative_cache_path(self) -> None:
        from scripts.pgso.pipeline import _discover_compiler_runtime

        archive = self.paths.global_cache / "o" / "abc123" / "libcompiler_rt.a"
        archive.parent.mkdir(parents=True, exist_ok=True)
        archive.write_bytes(b"archive")
        relative = archive.relative_to(self.paths.root)

        def fake_run(argv, **kwargs):
            self.assertEqual(self.paths.root, kwargs["cwd"])
            return types.SimpleNamespace(
                stdout=f"zig ar cache/global/o/abc123/compiler_rt_zcu.o\nzig ld {relative}\n",
                stderr="",
            )

        with mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_run):
            found = _discover_compiler_runtime(self.toolchain, self.paths)
        self.assertEqual(archive.resolve(), found)
        self.assertTrue(found.is_absolute())

    def test_compiler_runtime_probe_resolves_relative_path_against_cwd(self) -> None:
        archive = self.paths.global_cache / "o" / "deadbeef" / "libcompiler_rt.a"
        relative = "cache/global/o/deadbeef/libcompiler_rt.a"

        self.assertEqual(
            archive.resolve(),
            parse_compiler_runtime(f"zig ld {relative}", cwd=self.paths.root),
        )
        self.assertEqual(
            archive.resolve(),
            parse_compiler_runtime(f"zig ld '{relative}'", cwd=self.paths.root),
        )
        self.assertEqual(
            archive.resolve(),
            parse_compiler_runtime(
                f"zig ld {relative} {archive.resolve()}",
                cwd=self.paths.root,
            ),
        )
        for output in (
            "zig ld without a runtime",
            f"zig ld {relative} /other/libcompiler_rt.a",
            "zig ld cache/global/not-libcompiler_rt.a",
        ):
            with self.subTest(output=output):
                with self.assertRaisesRegex(PgsoError, "exactly one absolute"):
                    parse_compiler_runtime(output, cwd=self.paths.root)

    def test_compiler_runtime_probe_requires_one_absolute_archive(self) -> None:
        archive = self.root / "libcompiler_rt.a"

        self.assertEqual(
            archive,
            parse_compiler_runtime(f"zig ld {archive}"),
        )
        for output in (
            "zig ld without a runtime",
            f"zig ld {archive} /other/libcompiler_rt.a",
            "zig ld relative/libcompiler_rt.a",
        ):
            with self.subTest(output=output):
                with self.assertRaisesRegex(PgsoError, "exactly one absolute"):
                    parse_compiler_runtime(output)

    def test_compiler_runtime_probe_allows_cold_cache_archive_commands(self) -> None:
        archive = self.root / "libcompiler_rt.a"

        self.assertEqual(
            archive,
            parse_compiler_runtime(
                "zig ar /tmp/libubsan_rt_zcu.o\n"
                f"zig ld /tmp/input.o {archive}"
            ),
        )

    def test_compiler_runtime_probe_rejects_mixed_warning_output(self) -> None:
        archive = self.root / "libcompiler_rt.a"

        with self.assertRaisesRegex(
            PgsoError,
            "unexpected compiler runtime probe output",
        ):
            parse_compiler_runtime(
                f"warning: mixed toolchain output\nzig ld {archive}"
            )

    def test_compiler_runtime_archive_must_not_change_during_extraction(self) -> None:
        archive = self.root / "libcompiler_rt.a"
        archive.write_bytes(b"original")
        original_hash = sha256_file(archive)

        validate_archive_unchanged(archive, original_hash)
        archive.write_bytes(b"mutated")
        with self.assertRaisesRegex(PgsoError, "compiler runtime archive changed"):
            validate_archive_unchanged(archive, original_hash)

    def test_release_safe_ir_requires_overflow_and_all_panic_evidence(self) -> None:
        markers = (
            "@llvm.uadd.with.overflow.i64",
            "integer overflow",
            "index out of bounds: index ",
            "attempt to unwrap error: ",
            "attempt to use null value",
            "reached unreachable code",
        )
        ir = self.root / "candidate.ll"
        ir.write_text("\n".join(markers))
        verify_release_safe_ir(ir)

        for missing in markers:
            with self.subTest(missing=missing):
                ir.write_text("\n".join(marker for marker in markers if marker != missing))
                with self.assertRaisesRegex(PgsoError, "ReleaseSafe evidence missing"):
                    verify_release_safe_ir(ir)

    def test_release_safe_ir_accepts_static_panic_messages(self) -> None:
        markers = [
            "@llvm.uadd.with.overflow.i64",
            "integer overflow",
            '@0 = private constant [20 x i8] c"index out of bounds\\00"',
            '@1 = private constant [24 x i8] c"attempt to unwrap error\\00"',
            "attempt to use null value",
            "reached unreachable code",
        ]
        ir = self.root / "candidate.ll"
        ir.write_text("\n".join(markers))
        verify_release_safe_ir(ir)

        # A longer message that only starts with the same words is not the panic.
        markers[2] = '@0 = private constant [26 x i8] c"index out of bounds today\\00"'
        ir.write_text("\n".join(markers))
        with self.assertRaisesRegex(PgsoError, "ReleaseSafe evidence missing: bounds panic"):
            verify_release_safe_ir(ir)

    def test_instrumented_profile_sections_require_16_kib_alignment(self) -> None:
        good = "\n".join(
            f"sectname {name}\nsegname __DATA\nalign 2^14 (16384)"
            for name in ("__llvm_prf_cnts", "__llvm_prf_data", "__llvm_prf_bits")
        )
        validate_profile_section_alignment(good)

        with self.assertRaisesRegex(PgsoError, "profile section alignment"):
            validate_profile_section_alignment(good.replace("2^14", "2^3", 1))
        # otool -l indents each field under its "Section" line.
        validate_profile_section_alignment("\n".join(
            f"Section\n  sectname {name}\n   segname __DATA\n     align 2^14 (16384)\n    reloff 0"
            for name in ("__llvm_prf_cnts", "__llvm_prf_data", "__llvm_prf_bits")
        ))
        # A field and its value stay on one line, and a name matches whole.
        for invalid in (
            good.replace("sectname __llvm_prf_cnts", "sectname\n__llvm_prf_cnts"),
            good.replace("align 2^14 (16384)", "align\n2^14 (16384)", 1),
            good.replace("align 2^14 (16384)", "align 2^14\n(16384)", 1),
            good.replace("sectname __llvm_prf_cnts", "sectname __llvm_prf_cnts_x"),
        ):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(PgsoError, "profile section alignment"):
                validate_profile_section_alignment(invalid)

    def good_candidate_metadata(self) -> CandidateMetadata:
        return CandidateMetadata(
            signature_valid=True,
            architecture="arm64",
            min_macos="13.0",
            load_commands=(
                "Load command 0\ncmd LC_BUILD_VERSION\nplatform 1\nminos 13.0\nsdk 26.4\n"
                "Load command 1\ncmd LC_MAIN\nentryoff 1736\nstacksize 16777216\n"
                "Load command 2\ncmd LC_LOAD_DYLIB\nname /usr/lib/libSystem.B.dylib (offset 24)\n"
                "current version 1356.0.0\ncompatibility version 1.0.0\n"
            ),
            dependencies="fx:\n/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1356.0.0)",
        )

    def good_link_contract(self) -> MacosLinkContract:
        return parse_macos_link_contract(self.good_candidate_metadata().load_commands)

    def test_candidate_metadata_accepts_the_complete_control_contract(self) -> None:
        validate_candidate_metadata(self.good_candidate_metadata(), expected_minos="13.0", expected_contract=self.good_link_contract())

    def test_link_contract_rejects_missing_or_duplicate_commands(self) -> None:
        commands = self.good_candidate_metadata().load_commands
        for invalid in (
            commands.replace("sdk 26.4\n", ""),
            commands.replace("platform 1", "platform 2"),
            commands.replace("stacksize 16777216", "stacksize -1"),
            commands.replace("stacksize 16777216", f"stacksize {1 << 64}"),
            commands + "Load command 3\ncmd LC_MAIN\nentryoff 1736\nstacksize 16777216\n",
        ):
            with self.subTest(invalid=invalid), self.assertRaises(PgsoError):
                parse_macos_link_contract(invalid)

    def test_link_contract_fields_stay_on_their_line(self) -> None:
        commands = self.good_candidate_metadata().load_commands
        for invalid in (
            commands.replace("platform 1", "platform\n1"),
            commands.replace("sdk 26.4\n", "sdk\n26.4\n"),
            commands.replace("stacksize 16777216", "stacksize\n 16777216"),
        ):
            with self.subTest(invalid=invalid), self.assertRaises(PgsoError):
                parse_macos_link_contract(invalid)

    def test_link_contract_reading_is_linear_on_blank_lines(self) -> None:
        # An indent that may cross lines retries every later blank line from
        # each line start, which is quadratic: seconds at this size.
        commands = self.good_candidate_metadata().load_commands + " \n" * 40_000
        start = time.perf_counter()
        self.assertEqual(self.good_link_contract(), parse_macos_link_contract(commands))
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")

    def zig_env_sdk(self, output: str) -> tuple[pathlib.Path, str]:
        with mock.patch.object(macos, "_capture", return_value=output):
            return macos._zig_darwin_sdk(pathlib.Path("zig"))

    def zig_lib_dir(self) -> pathlib.Path:
        lib_dir = self.root / "zig-lib"
        sdk = lib_dir / "libc" / "darwin"
        sdk.mkdir(parents=True)
        (sdk / "libSystem.tbd").write_text("stub\n", encoding="utf-8")
        (sdk / "SDKSettings.json").write_text('{"Version": "15.5"}', encoding="utf-8")
        return lib_dir

    def test_zig_lib_dir_is_read_from_its_own_line(self) -> None:
        lib_dir = self.zig_lib_dir()
        line = f"    .lib_dir = {json.dumps(str(lib_dir))},\n"
        self.assertEqual((lib_dir.resolve() / "libc" / "darwin", "15.5"), self.zig_env_sdk(".{\n" + line + "}\n"))
        start = time.perf_counter()
        self.assertEqual("15.5", self.zig_env_sdk(" \n" * 40_000 + "}\n" + line)[1])
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")
        # A quoted path never runs past its line.
        with self.assertRaisesRegex(PgsoError, "one lib_dir"):
            self.zig_env_sdk('    .lib_dir = "/a\n/b",\n')

    def test_candidate_metadata_rejects_library_version_drift(self) -> None:
        metadata = self.good_candidate_metadata()
        with self.assertRaisesRegex(PgsoError, "library dependencies"):
            validate_candidate_metadata(
                dataclasses.replace(metadata, load_commands=metadata.load_commands.replace("1356.0.0", "1351.0.0")),
                expected_minos="13.0", expected_contract=self.good_link_contract(),
            )

    def test_candidate_metadata_rejects_sdk_compatibility_drift(self) -> None:
        metadata = self.good_candidate_metadata()
        with self.assertRaisesRegex(PgsoError, "SDK"):
            validate_candidate_metadata(
                dataclasses.replace(metadata, load_commands=metadata.load_commands.replace("sdk 26.4", "sdk 15.5")),
                expected_minos="13.0",
                expected_contract=self.good_link_contract(),
            )

    def test_candidate_metadata_rejects_lost_main_stack_request(self) -> None:
        metadata = self.good_candidate_metadata()
        with self.assertRaisesRegex(PgsoError, "stack"):
            validate_candidate_metadata(
                dataclasses.replace(metadata, load_commands=metadata.load_commands.replace("stacksize 16777216", "stacksize 0")),
                expected_minos="13.0",
                expected_contract=self.good_link_contract(),
            )

    def test_candidate_metadata_rejects_missing_signature(self) -> None:
        with self.assertRaisesRegex(PgsoError, "code signature"):
            validate_candidate_metadata(
                dataclasses.replace(
                    self.good_candidate_metadata(),
                    signature_valid=False,
                ),
                expected_minos="13.0",
                expected_contract=self.good_link_contract(),
            )

    def test_architecture_is_read_from_the_mach_header_row(self) -> None:
        def header(path: str, cputype: str) -> str:
            return (
                f"{path}:\nMach header\n"
                "      magic  cputype cpusubtype  caps    filetype ncmds sizeofcmds      flags\n"
                f"MH_MAGIC_64   {cputype}        ALL  0x00     EXECUTE    15        728   NOUNDEFS DYLDLINK TWOLEVEL PIE\n"
            )
        self.assertEqual("arm64", macos._parse_architecture(header("/tmp/fx", "ARM64")))
        # The binary's own path on the first line does not count.
        self.assertEqual("x86_64", macos._parse_architecture(header("/tmp/macos-arm64/candidate", "X86_64")))
        for invalid in (
            header("/tmp/fx", "ARM64_32"),
            # The candidate is 64-bit, so a 32-bit header row does not count.
            header("/tmp/fx", "ARM64").replace("MH_MAGIC_64", "MH_MAGIC   "),
            "/tmp/arm64/fx:\nMach header\n",
            # A universal binary has a header row for each architecture.
            header("/tmp/fx (architecture x86_64)", "X86_64") + header("/tmp/fx (architecture arm64)", "ARM64"),
        ):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(PgsoError, "architecture"):
                macos._parse_architecture(invalid)

    def test_a_profile_section_is_found_by_its_sectname_line(self) -> None:
        metadata = self.good_candidate_metadata()
        # A path that holds __llvm_prf_ is not a section.
        validate_candidate_metadata(
            dataclasses.replace(metadata, load_commands=metadata.load_commands + "Load command 3\ncmd LC_RPATH\npath /tmp/__llvm_prf_x (offset 12)\n"),
            expected_minos="13.0", expected_contract=self.good_link_contract(),
        )
        for name in ("__llvm_prf_cnts", "__llvm_prf_data", "__llvm_prf_names", "__llvm_prf_bits"):
            section = f"Load command 3\ncmd LC_SEGMENT_64\nsegname __DATA\nSection\n  sectname {name}\n   segname __DATA\n"
            with self.subTest(name=name), self.assertRaisesRegex(PgsoError, "retains an LLVM profile section"):
                validate_candidate_metadata(
                    dataclasses.replace(metadata, load_commands=metadata.load_commands + section),
                    expected_minos="13.0", expected_contract=self.good_link_contract(),
                )

    def test_a_profile_runtime_is_found_by_its_dependency_row(self) -> None:
        metadata = self.good_candidate_metadata()
        # The binary's own path on the first line is no dependency.
        rows = metadata.dependencies.split("\n", 1)[1]
        validate_candidate_metadata(
            dataclasses.replace(metadata, dependencies="/tmp/libclang_rt.profile_dir/fx:\n" + rows),
            expected_minos="13.0", expected_contract=self.good_link_contract(),
        )
        with self.assertRaisesRegex(PgsoError, "profile runtime dependency"):
            validate_candidate_metadata(
                dataclasses.replace(
                    metadata,
                    dependencies=metadata.dependencies + "\n\t/usr/local/lib/libclang_rt.profile_osx.dylib (compatibility version 1.0.0, current version 1.0.0)",
                ),
                expected_minos="13.0", expected_contract=self.good_link_contract(),
            )
        # Only a library's file name counts, not a folder above it.
        validate_candidate_metadata(
            dataclasses.replace(
                metadata,
                dependencies=metadata.dependencies + "\n\t/opt/libclang_rt.profile_dir/libfoo.dylib (compatibility version 1.0.0, current version 1.0.0)",
            ),
            expected_minos="13.0", expected_contract=self.good_link_contract(),
        )

    def test_candidate_metadata_rejects_wrong_architecture_or_minos(self) -> None:
        cases = (
            ("architecture", "x86_64", "architecture"),
            ("min_macos", "14.0", "minimum macOS version"),
        )
        for field, value, message in cases:
            with self.subTest(field=field):
                with self.assertRaisesRegex(PgsoError, message):
                    validate_candidate_metadata(
                        dataclasses.replace(
                            self.good_candidate_metadata(),
                            **{field: value},
                        ),
                        expected_minos="13.0",
                        expected_contract=self.good_link_contract(),
                    )

    def test_candidate_metadata_rejects_profile_runtime_or_sections(self) -> None:
        cases = (
            (
                "dependencies",
                "fx:\n\t@rpath/libclang_rt.profile_osx.dylib (compatibility version 1.0.0, current version 1.0.0)\n",
                "profile runtime dependency",
            ),
            (
                "load_commands",
                "sectname __llvm_prf_cnts",
                "profile section",
            ),
        )
        for field, value, message in cases:
            with self.subTest(field=field):
                with self.assertRaisesRegex(PgsoError, message):
                    validate_candidate_metadata(
                        dataclasses.replace(
                            self.good_candidate_metadata(),
                            **{field: value},
                        ),
                        expected_minos="13.0",
                        expected_contract=self.good_link_contract(),
                    )

    def test_candidate_size_rejects_more_than_the_platform_ceiling(self) -> None:
        candidate = self.root / "candidate"
        candidate.write_bytes(b"")
        with candidate.open("r+b") as stream:
            stream.truncate(7_340_033)

        with self.assertRaisesRegex(PgsoError, "exceeds 7.000 MiB"):
            validate_candidate_size(candidate, 7.000)
        self.assertEqual(8.000, validate_candidate_size(candidate, 8.000).ceiling_mib)

    def test_candidate_must_not_create_an_adversarial_profile_file(self) -> None:
        before: set[pathlib.Path] = set()
        generated = self.root / "candidate-123.profraw"

        reject_profile_outputs(before, before)
        with self.assertRaisesRegex(PgsoError, "candidate created profile output"):
            reject_profile_outputs(before, {generated})

    def test_no_merge_functions_collects_deterministically_with_concurrent_workers(self) -> None:
        from scripts.pgso.pipeline import collect_no_merge_functions

        bench_a = self.paths.profiles / "bench-a.profdata"
        bench_b = self.paths.profiles / "bench-b.profdata"
        bench_a.write_bytes(b"a")
        bench_b.write_bytes(b"b")
        self.paths.startup_profiles.mkdir(parents=True, exist_ok=True)
        startup = self.paths.startup_profiles / "direct-help.profdata"
        startup.write_bytes(b"s")

        llvm_profdata = self.write_executable(
            "fake-profdata-conc",
            """import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
src = sys.argv[sys.argv.index('--counts') + 1]
if src.endswith('bench-a.profdata'):
    name = 'z_func'
elif src.endswith('bench-b.profdata'):
    name = 'a_func'
else:
    name = 'm_func'
out.write_text(f'Counters:\\n  fx;{name}:\\n    Hash: 0x1\\n    Counters: 1\\n    Block counts: [1]\\n', encoding='utf-8')""",
        )
        toolchain = self.make_toolchain(llvm_profdata=llvm_profdata)
        with mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "3"}):
            result = collect_no_merge_functions(
                toolchain,
                self.paths,
                benchmark_profiles=(bench_a, bench_b),
                startup_scenarios=("direct-help",),
            )
        self.assertEqual(self.paths.no_merge_functions, result)
        self.assertEqual(
            "a_func\nm_func\nz_func\n",
            self.paths.no_merge_functions.read_text(encoding="utf-8"),
        )

    def test_collect_no_merge_functions_filters_with_allowed_functions(self) -> None:
        from scripts.pgso.pipeline import collect_no_merge_functions

        bench = self.paths.profiles / "bench.profdata"
        bench.write_bytes(b"b")
        llvm_profdata = self.write_executable(
            "fake-profdata-allow",
            """import pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
out.write_text(
    'Counters:\\n'
    '  fx;shared_fn:\\n    Hash: 0x1\\n    Counters: 1\\n    Block counts: [5]\\n'
    '  bench;bench_only_fn:\\n    Hash: 0x2\\n    Counters: 1\\n    Block counts: [9]\\n',
    encoding='utf-8',
)""",
        )
        toolchain = self.make_toolchain(llvm_profdata=llvm_profdata)

        kept = collect_no_merge_functions(
            toolchain,
            self.paths,
            benchmark_profiles=(bench,),
            allowed_functions={"shared_fn", "unexecuted_fn"},
        )
        self.assertEqual(self.paths.no_merge_functions, kept)
        self.assertEqual("shared_fn\n", self.paths.no_merge_functions.read_text(encoding="utf-8"))

        with self.assertRaisesRegex(PgsoError, "no allowed functions"):
            collect_no_merge_functions(
                toolchain,
                self.paths,
                benchmark_profiles=(bench,),
                allowed_functions={"absent_fn"},
            )

        bench_paths = PipelinePaths.create(self.root / "bench-filter", selector="ui_activity")
        bench_file = bench_paths.profiles / "bench.profdata"
        bench_file.write_bytes(b"b")
        self.assertIsNone(
            collect_no_merge_functions(
                toolchain,
                bench_paths,
                benchmark_profiles=(bench_file,),
                allowed_functions={"absent_fn"},
            )
        )

    def test_refine_cold_pre_minsize_respects_stderr_policy(self) -> None:
        from scripts.pgso import pipeline

        seen: list[str] = []
        warning_line = "warning: fx.bc: no profile data available for function stale.fn Hash = 1\n"

        def allow_stale(stderr: str) -> None:
            seen.append(stderr)
            if "forbidden" in stderr:
                raise PgsoError("rejected by custom checker")

        stage_dir = self.root / "cpm-stage"
        stage_dir.mkdir()
        ctx = pipeline._ColdPreMinsizeContext(
            base_hot={"hot.fn"},
            base_opt=set(),
            protected=set(),
            k_roots=set(),
            cold_mark={"cold.fn"},
            baseline_symbols=(),
            after_prep=stage_dir / "after-prep.bc",
            prep_callees={},
            prep_callers_of={},
            prep_insns={},
            orig_proftext=stage_dir / "merged.proftext",
            orig_summary="",
            profiled_names=set(),
            baseline_return_path_warnings=set(),
        )

        def fake_full_use(_tc, _paths, _prof, _inp, _attempt, cand_bc):
            cand_bc.write_bytes(b"BC\xc0\xdecand")
            return current_stderr[0]

        def fake_inspect(_tc, _paths, _bc, _out, _log):
            return {"hot": ["hot.fn"], "optsize": [], "minsize": ["cold.fn"], "cold": ["cold.fn"], "all_defined": ["hot.fn", "cold.fn"], "callees": {}, "insns": {}}

        current_stderr = [warning_line]
        with (
            mock.patch.object(pipeline, "_prepare_cold_pre_minsize_round_inputs", return_value=(stage_dir / "r.prof", stage_dir / "m.bc")),
            mock.patch.object(pipeline, "_run_cold_pre_minsize_warning_probe", return_value=""),
            mock.patch.object(pipeline, "_run_cold_pre_minsize_full_use", side_effect=fake_full_use),
            mock.patch.object(pipeline, "_inspect_bitcode_functions", side_effect=fake_inspect),
        ):
            pipeline._converge_cold_pre_minsize(
                self.toolchain, self.paths, stage_dir, ctx, [0], check_stderr=allow_stale
            )
            self.assertEqual([warning_line], seen)

            current_stderr[0] = "warning: fx.bc: forbidden\n"
            with self.assertRaisesRegex(PgsoError, "rejected by custom checker"):
                pipeline._converge_cold_pre_minsize(
                    self.toolchain, self.paths, stage_dir, ctx, [0], check_stderr=allow_stale
                )

        # Verify apply_profile forwards its stderr check argument to _refine_cold_pre_minsize.
        actions = self.root / "forward-stderr-actions"
        toolchain = self.profile_use_toolchain(actions)
        self.paths.bitcode.write_bytes(b"BC\xc0\xdesame")
        self.paths.merged_profile.write_bytes(b"profile")
        extra_opt = {"stderr_check": allow_stale}
        with mock.patch.object(pipeline, "_refine_cold_pre_minsize", return_value=()) as refine:
            apply_profile(toolchain, self.paths, sha256_file(self.paths.bitcode), **extra_opt)
        self.assertIs(allow_stale, refine.call_args.kwargs["check_stderr"])

    def test_fused_ir_size_unwritable_pass_log_raises_pgso_error(self) -> None:
        from scripts.pgso import pipeline

        source = self.paths.profile_use_bitcode
        source.write_bytes(b"BC\xc0\xdeinput")
        output = self.paths.candidate / "out.bc"
        fake_ir = self.write_executable(
            "fake-ir-size-unwritable",
            """import json, pathlib, sys
args = sys.argv[1:]
passes = [args[i + 1] for i in range(len(args) - 1) if args[i] == "--pass"]
pathlib.Path(args[-1]).write_bytes(pathlib.Path(args[-2]).read_bytes())
print(json.dumps({"pass": "run-passes", "passes": {name: {"pass": name} for name in passes}}))
""",
        )
        toolchain = dataclasses.replace(self.toolchain, ir_size=fake_ir)
        blocked_log = self.paths.logs / "sparse-constants.json"
        blocked_log.mkdir()
        with self.assertRaisesRegex(PgsoError, "could not write command log"):
            pipeline._run_fused_ir_size_passes(
                toolchain,
                self.paths,
                ("sparse-constants", "overlay-constants"),
                source,
                output,
                log_path=self.paths.logs / "size-pre-merge.json",
            )

    def test_fused_ir_size_missing_pass_summary_raises_pgso_error(self) -> None:
        from scripts.pgso import pipeline

        source = self.paths.profile_use_bitcode
        source.write_bytes(b"BC\xc0\xdeinput")
        output = self.paths.candidate / "out-missing.bc"
        cases = (
            ("missing-passes-key", '{"pass": "run-passes"}', "passes"),
            (
                "missing-one-pass",
                '{"pass": "run-passes", "passes": {"sparse-constants": {"pass": "sparse-constants"}}}',
                "overlay-constants",
            ),
        )
        for label, payload, expected in cases:
            with self.subTest(case=label):
                fake_ir = self.write_executable(
                    f"fake-ir-size-{label}",
                    f"""import pathlib, sys
args = sys.argv[1:]
pathlib.Path(args[-1]).write_bytes(pathlib.Path(args[-2]).read_bytes())
print({payload!r})
""",
                )
                toolchain = dataclasses.replace(self.toolchain, ir_size=fake_ir)
                with self.assertRaisesRegex(PgsoError, expected):
                    pipeline._run_fused_ir_size_passes(
                        toolchain,
                        self.paths,
                        ("sparse-constants", "overlay-constants"),
                        source,
                        output,
                        log_path=self.paths.logs / f"{label}.json",
                    )

    def test_fused_ir_size_per_pass_log_keeps_full_command_log_schema(self) -> None:
        from scripts.pgso import pipeline

        source = self.paths.profile_use_bitcode
        source.write_bytes(b"BC\xc0\xdeinput")
        output = self.paths.candidate / "out-schema.bc"
        fake_ir = self.write_executable(
            "fake-ir-size-schema",
            """import json, pathlib, sys
args = sys.argv[1:]
passes = [args[i + 1] for i in range(len(args) - 1) if args[i] == "--pass"]
pathlib.Path(args[-1]).write_bytes(pathlib.Path(args[-2]).read_bytes())
print(json.dumps({"pass": "run-passes", "passes": {name: {"pass": name, "changed": 1} for name in passes}}))
""",
        )
        toolchain = dataclasses.replace(self.toolchain, ir_size=fake_ir)
        fused_log = self.paths.logs / "size-schema.json"
        pipeline._run_fused_ir_size_passes(
            toolchain,
            self.paths,
            ("sparse-constants", "overlay-constants"),
            source,
            output,
            log_path=fused_log,
        )
        expected_keys = set(json.loads(fused_log.read_text(encoding="utf-8")).keys())
        self.assertEqual(
            {
                "argv",
                "command_class",
                "elapsed_seconds",
                "returncode",
                "status",
                "stderr",
                "stderr_total_chars",
                "stderr_truncated",
                "stdout",
                "stdout_total_chars",
                "stdout_truncated",
            },
            expected_keys,
        )
        for name in ("sparse-constants", "overlay-constants"):
            entry = json.loads((self.paths.logs / f"{name}.json").read_text(encoding="utf-8"))
            self.assertEqual(expected_keys, set(entry.keys()))
            self.assertEqual("passed", entry["status"])
            self.assertEqual(len(entry["stdout"]), entry["stdout_total_chars"])
            self.assertFalse(entry["stdout_truncated"])
            self.assertEqual(0, entry["stderr_total_chars"])
            self.assertFalse(entry["stderr_truncated"])
            self.assertEqual(1, json.loads(entry["stdout"])["changed"])


if __name__ == "__main__":
    unittest.main()
