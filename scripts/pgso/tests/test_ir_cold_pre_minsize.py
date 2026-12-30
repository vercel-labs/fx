from __future__ import annotations

import contextlib
import dataclasses
import io
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import zig_text
from scripts.pgso import pipeline
from scripts.pgso.model import PgsoError, sha256_file
from scripts.pgso.pipeline import (
    PROFILE_PREPARATION_PASSES,
    PipelinePaths,
    apply_profile,
)
from scripts.pgso.toolchain import Toolchain


def _zig_function_exists(symbol: str, src: pathlib.Path | None = None) -> bool:
    """Whether `symbol`, such as `ui.full_transcript_screen.CommandByteReader.peekRun`,
    names a function in a Zig file under `src/`: the longest dotted prefix that
    is a file, then the containers in it, then the function.
    """
    src = src or pathlib.Path(__file__).resolve().parents[3] / "src"
    parts = symbol.split(".")
    for end in range(len(parts) - 1, 0, -1):
        path = src.joinpath(*parts[:end]).with_suffix(".zig")
        if path.is_file():
            text = zig_text.read(path)
            *containers, fn = parts[end:]
            indent = ""
            for name in containers:
                start = re.search(rf"^{indent}(?:pub )?const {re.escape(name)} = struct \{{$", text, re.M)
                if start is None:
                    return False
                close = text.find(f"\n{indent}}};", start.end())
                text = text[start.end() : close if close != -1 else len(text)]
                indent += "    "
            return re.search(rf"^{indent}(?:pub )?(?:noinline |inline )?fn {re.escape(fn)}\(", text, re.M) is not None
    return False


class ZigFunctionExistsTests(unittest.TestCase):
    def test_finds_a_function_only_at_the_scope_its_name_gives(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "ui").mkdir()
            (src / "ui" / "screen.zig").write_text(
                "const Reader = struct {\n"
                "    pub fn peekRun(self: *Reader) void {}\n"
                "    noinline fn openInto(out: *Reader) void {}\n"
                "    const Inner = struct {\n"
                "        fn deep() void {}\n"
                "    };\n"
                "};\n"
                "\n"
                "pub inline fn top() void {}\n",
                encoding="utf-8",
            )
            found = {
                symbol: _zig_function_exists(symbol, src)
                for symbol in [
                    "ui.screen.Reader.peekRun",
                    "ui.screen.peekRun",
                    "ui.screen.Reader.openInto",
                    "ui.screen.top",
                    "ui.screen.Reader.deep",
                    "ui.screen.Reader.Inner.deep",
                    "ui.screen.Inner.deep",
                ]
            }
        self.assertEqual(
            found,
            {
                "ui.screen.Reader.peekRun": True,
                "ui.screen.peekRun": False,
                "ui.screen.Reader.openInto": True,
                "ui.screen.top": True,
                "ui.screen.Reader.deep": False,
                "ui.screen.Reader.Inner.deep": True,
                "ui.screen.Inner.deep": False,
            },
        )


def _find_llvm_tools() -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, pathlib.Path] | None:
    """Locate LLVM 22 `opt`, `llvm-as`, `llvm-profdata`, and `libLLVM` if installed.

    It looks only in the folder `FX_PGSO_TEST_LLVM_BIN` names, the Homebrew
    installs, and `PATH`, and runs `opt --version` on what it finds there.
    A shared temp folder such as /tmp is never searched, since another
    account on the host could put an `opt` there.
    """
    candidates: list[pathlib.Path] = []
    if env_bin := os.environ.get("FX_PGSO_TEST_LLVM_BIN"):
        candidates.append(pathlib.Path(env_bin))
    candidates.extend(
        [
            pathlib.Path("/opt/homebrew/opt/llvm@22/bin"),
            pathlib.Path("/usr/local/opt/llvm@22/bin"),
        ]
    )
    if found_opt := shutil.which("opt"):
        candidates.append(pathlib.Path(found_opt).parent)
    for bin_dir in candidates:
        opt = bin_dir / "opt"
        llvm_as = bin_dir / "llvm-as"
        profdata = bin_dir / "llvm-profdata"
        if not (opt.is_file() and llvm_as.is_file() and profdata.is_file()):
            continue
        ver = subprocess.run([str(opt), "--version"], capture_output=True, text=True)
        if ver.returncode != 0 or "version 22." not in ver.stdout:
            continue
        lib_dir = bin_dir.parent / "lib"
        for lib_name in ("libLLVM.so", "libLLVM.dylib"):
            lib = lib_dir / lib_name
            if lib.exists():
                return opt, llvm_as, profdata, lib
    return None


class LlvmToolDiscoveryTests(unittest.TestCase):
    """Discovery runs `opt --version` on what it finds, so it must look only
    where the developer chose or a trusted install put LLVM, never in a
    folder that another account on the host can write."""

    def _programs_discovery_runs(self, environ: dict[str, str]) -> list[str]:
        ran: list[str] = []

        def fake_run(argv, **_kwargs):
            ran.append(str(argv[0]))
            return subprocess.CompletedProcess(argv, 1, "", "")

        with (
            mock.patch.dict(os.environ, environ, clear=True),
            mock.patch.object(pathlib.Path, "is_file", return_value=True),
            mock.patch.object(shutil, "which", return_value=None),
            mock.patch.object(subprocess, "run", side_effect=fake_run),
        ):
            self.assertIsNone(_find_llvm_tools())
        return ran

    def test_discovery_never_runs_a_tool_from_a_shared_temp_folder(self) -> None:
        ran = self._programs_discovery_runs({})
        shared = {pathlib.Path("/tmp"), pathlib.Path("/var/tmp"), pathlib.Path(tempfile.gettempdir())}
        for program in ran:
            parents = set(pathlib.Path(program).parents)
            self.assertFalse(parents & shared, f"discovery ran {program} from a shared temp folder")

    def test_discovery_tries_the_configured_folder_first(self) -> None:
        ran = self._programs_discovery_runs({"FX_PGSO_TEST_LLVM_BIN": "/opt/example-llvm/bin"})
        self.assertEqual("/opt/example-llvm/bin/opt", ran[0])


class ColdPreMinsizeUnitTests(unittest.TestCase):
    def test_rename_profile_text_keeps_counters_and_renames_only_dropped_cold(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        proftext = (
            ":ir\n"
            "\n"
            "fx;hot_fn\n"
            "# Func Hash:\n"
            "111\n"
            "# Num Counters:\n"
            "2\n"
            "# Counter Values:\n"
            "1000\n"
            "500\n"
            "\n"
            "fx;cold_fn\n"
            "# Func Hash:\n"
            "222\n"
            "# Num Counters:\n"
            "2\n"
            "# Counter Values:\n"
            "0\n"
            "0\n"
            "\n"
            "cold_bare\n"
            "# Func Hash:\n"
            "333\n"
            "# Num Counters:\n"
            "1\n"
            "# Counter Values:\n"
            "1\n"
            "\n"
        )
        renamed_text, stats = mod.rename_profile_text(proftext, {"cold_fn", "cold_bare"})
        self.assertEqual({"kept": 1, "renamed": 2}, stats)
        self.assertIn("fx;hot_fn\n", renamed_text)
        self.assertNotIn("fx;cold_fn\n", renamed_text)
        self.assertNotIn("cold_bare\n", renamed_text)
        self.assertIn("__pgso_cold_pad_1\n# Func Hash:\n222\n# Num Counters:\n2\n# Counter Values:\n0\n0\n", renamed_text)
        self.assertIn("__pgso_cold_pad_2\n# Func Hash:\n333\n# Num Counters:\n1\n# Counter Values:\n1\n", renamed_text)

    def test_rename_profile_text_handles_colon_file_prefix_and_zig_sentinel_colons(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        sentinel = "array_list.Aligned([:0]const u8,null).append"
        proftext = (
            ":ir\n\n"
            "path/file.zig:cold_legacy\n"
            "# Func Hash:\n10\n# Num Counters:\n1\n# Counter Values:\n0\n\n"
            f"{sentinel}\n"
            "# Func Hash:\n20\n# Num Counters:\n1\n# Counter Values:\n5\n\n"
        )
        renamed_text, stats = mod.rename_profile_text(proftext, {"cold_legacy", sentinel})
        self.assertEqual({"kept": 0, "renamed": 2}, stats)
        self.assertNotIn("cold_legacy", renamed_text)
        self.assertNotIn(sentinel, renamed_text)

    def test_compute_keep_cone_never_marks_k_or_small_transitive_callees(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        callees = {
            "hot_root": ["small_hop1", "large_cold"],
            "small_hop1": ["small_hop2"],
            "small_hop2": ["cold_leaf_too_big"],
            "large_cold": ["tiny_cold_only"],
            "cold_leaf_too_big": [],
            "tiny_cold_only": [],
            "unrelated_cold": [],
        }
        insns = {
            "hot_root": 400,
            "small_hop1": 40,
            "small_hop2": 150,
            "large_cold": 151,
            "cold_leaf_too_big": 200,
            "tiny_cold_only": 10,
            "unrelated_cold": 25,
        }
        cone = mod.compute_keep_cone({"hot_root"}, callees, insns, max_small_insns=150)
        self.assertEqual({"hot_root", "small_hop1", "small_hop2"}, cone)
        cold_mark = set(callees) - cone
        self.assertEqual({"large_cold", "cold_leaf_too_big", "tiny_cold_only", "unrelated_cold"}, cold_mark)
        self.assertTrue(cone.isdisjoint(cold_mark))

    def test_profile_hot_function_names_uses_cold_cutoff_and_ignores_synthetic_pads(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        proftext = (
            "# IR level Instrumentation Flag\n"
            ":ir\n"
            ":temporal_prof_traces\n"
            "1\n"
            "100\n"
            "fx;hot_a\n\n"
            "fx;__fx_profile_summary.1.99\n"
            "# Func Hash:\n10\n# Num Counters:\n1\n# Counter Values:\n400\n\n"
            "ui-activity-progress-bench;hot_a\n"
            "# Func Hash:\n11\n# Num Counters:\n2\n# Counter Values:\n300\n5\n\n"
            "path/file.zig:hot_b\n"
            "# Func Hash:\n12\n# Num Counters:\n1\n# Counter Values:\n250\n\n"
            "fx;cold_c\n"
            "# Func Hash:\n13\n# Num Counters:\n1\n# Counter Values:\n50\n\n"
            "__pgso_cold_pad_1\n"
            "# Func Hash:\n14\n# Num Counters:\n1\n# Counter Values:\n0\n\n"
        )
        # Total = 400 + 300 + 5 + 250 + 50 = 1005. 60% target = ceil(603) = 603.
        # Sorted counters: 400 (acc=400), 300 (acc=700 >= 603) -> cutoff = 300.
        self.assertEqual({"hot_a"}, mod.profile_hot_function_names(proftext))
        # At 90% target = ceil(904.5) = 905: 400 + 300 + 250 = 950 -> cutoff = 250.
        self.assertEqual({"hot_a", "hot_b"}, mod.profile_hot_function_names(proftext, cutoff=900_000))
        # Zero-count profile returns empty set.
        zero_text = ":ir\n\nfx;zero_fn\n# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n0\n\n"
        self.assertEqual(set(), mod.profile_hot_function_names(zero_text))

    def test_profile_names_keep_zig_sentinel_slice_colons(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        sentinel = "array_list.Aligned([:0]const u8,null).append"
        pointer = "mem.span__anon_1([*:0]const u8)"
        bracket_first = "Sentinel[:0].get"
        string_argument = 'Named("key:value").get'
        proftext = (
            ":ir\n"
            f"fx;{sentinel}\n"
            "# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n900\n\n"
            f"{pointer}\n"
            "# Func Hash:\n2\n# Num Counters:\n1\n# Counter Values:\n800\n\n"
            "path/file.zig:hot_b\n"
            "# Func Hash:\n3\n# Num Counters:\n1\n# Counter Values:\n700\n\n"
            f"{bracket_first}\n"
            "# Func Hash:\n4\n# Num Counters:\n1\n# Counter Values:\n600\n\n"
            f"{string_argument}\n"
            "# Func Hash:\n5\n# Num Counters:\n1\n# Counter Values:\n500\n\n"
            "fx;cold_c\n"
            "# Func Hash:\n6\n# Num Counters:\n1\n# Counter Values:\n1\n\n"
        )
        everything = {sentinel, pointer, "hot_b", bracket_first, string_argument, "cold_c"}
        self.assertEqual(everything, mod.profiled_function_names(proftext))
        self.assertEqual(everything - {"cold_c"}, mod.profile_hot_function_names(proftext, cutoff=990_000))

    def test_check_profile_summary_aborts_on_any_field_change(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        baseline = (
            "Instrumentation level: IR  entry_first = 0\n"
            "Total functions: 100\n"
            "Maximum function count: 50000\n"
            "Maximum internal block count: 25000\n"
            "Total number of blocks: 400\n"
            "Total count: 123456\n"
            "Detailed summary:\n"
            "Total number of blocks: 400\n"
            "Total count: 123456\n"
            "200 blocks with count >= 100 account for 90 percentage of the total counts.\n"
        )
        # Identical passes cleanly
        mod.check_profile_summary_equal(baseline, baseline)

        # Any mutated field must fail closed
        for label, mutated in (
            ("total_count", baseline.replace("Total count: 123456", "Total count: 123455")),
            ("max_fn", baseline.replace("Maximum function count: 50000", "Maximum function count: 49999")),
            ("total_fns", baseline.replace("Total functions: 100", "Total functions: 99")),
            ("cutoff_line", baseline.replace("count >= 100", "count >= 101")),
            ("extra_line", baseline + "1 blocks with count >= 50000 account for 10 percentage of the total counts.\n"),
        ):
            with self.subTest(case=label):
                with self.assertRaisesRegex(PgsoError, "ProfileSummary"):
                    mod.check_profile_summary_equal(baseline, mutated)

    def test_extract_and_reject_hash_warnings(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        stderr = (
            "warning: fx.bc: Function control flow change detected (hash mismatch) main.mainC Hash = 12345 up to 4 count discarded\n"
            "warning: fx.bc: Function control flow change detected (hash mismatch) core.foo.bar Hash = 999\n"
        )
        self.assertEqual({"main.mainC", "core.foo.bar"}, mod.extract_hash_mismatch_functions(stderr))
        with self.assertRaisesRegex(PgsoError, "hash mismatch"):
            mod.require_zero_hash_warnings(stderr)
        mod.require_zero_hash_warnings("")

    def test_extract_return_path_warning_functions_keeps_names_with_spaces(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        spaced = "array_hash_map.Custom([]const u8,false).ensureTotalCapacityContext"
        stderr = (
            "warning: fx.bc: Profile in plain_fn partially ignored, possibly due to the lack of a return path.\n"
            f"warning: fx.bc: Profile in {spaced} partially ignored, possibly due to the lack of a return path.\n"
            "warning: fx.bc: Profile in    partially ignored, possibly due to the lack of a return path.\n"
        )
        self.assertEqual({"plain_fn", spaced}, mod.extract_return_path_warning_functions(stderr))

    def test_compute_cold_reachable_excludes_hot_only_helpers(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        callees = {
            "hot_bench": ["hot_only_large"],
            "hot_only_large": ["hot_only_leaf"],
            "cold_root": ["cold_mid"],
            "cold_mid": ["cold_leaf"],
            "cold_leaf": [],
            "hot_only_leaf": [],
        }
        reached = mod.compute_cold_reachable({"cold_root"}, callees)
        self.assertEqual({"cold_root", "cold_mid", "cold_leaf"}, reached)
        self.assertNotIn("hot_only_large", reached)
        self.assertNotIn("hot_only_leaf", reached)

    def test_nearest_cold_callers_picks_shallowest_depth(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        callers = {
            "leaf": ["mid1"],
            "mid1": ["mid2"],
            "mid2": ["cold_near"],
            "cold_near": ["cold_far"],
            "cold_far": [],
        }
        cold_mark = {"cold_near", "cold_far"}
        self.assertEqual({"cold_near"}, mod.nearest_cold_callers("leaf", callers, cold_mark, max_hops=6))
        self.assertEqual(set(), mod.nearest_cold_callers("leaf", callers, cold_mark, max_hops=2))

    def test_cli_error_escapes_control_chars_without_traceback(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        with tempfile.TemporaryDirectory() as tmp:
            bad_path = pathlib.Path(tmp) / "missing-\x1b[31mred.proftext"
            drop_path = pathlib.Path(tmp) / "drop.txt"
            drop_path.write_text("cold_fn\n", encoding="utf-8")
            out_path = pathlib.Path(tmp) / "out.proftext"
            res = subprocess.run(
                [
                    "python3",
                    str(mod.__file__),
                    "rename-profile",
                    "--drop-functions",
                    str(drop_path),
                    str(bad_path),
                    str(out_path),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(1, res.returncode)
            self.assertNotIn("Traceback", res.stderr)
            self.assertNotIn("\x1b", res.stderr)
            self.assertIn("ir_cold_pre_minsize:", res.stderr)


class ColdPreMinsizeLlvmEndToEndTests(unittest.TestCase):
    def setUp(self) -> None:
        tools = _find_llvm_tools()
        if tools is None:
            self.skipTest("LLVM 22 with libLLVM is not available")
        self.opt, self.llvm_as, self.profdata, self.libllvm = tools
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run(self, argv: list[str]) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        compat = self.libllvm.parent.parent / "compat-lib"
        if compat.is_dir():
            env["LD_LIBRARY_PATH"] = f"{self.libllvm.parent}:{compat}:{env.get('LD_LIBRARY_PATH', '')}"
        else:
            env["LD_LIBRARY_PATH"] = f"{self.libllvm.parent}:{env.get('LD_LIBRARY_PATH', '')}"
        return subprocess.run(argv, capture_output=True, text=True, env=env)

    def test_llvm_rename_preserves_summary_and_cold_gets_minsize_cold_before_preinliner(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        # Construct a single-module IR program with:
        # - hot_fn (hot caller) -> hot_helper (small callee, stays in K cone, inlined cleanly)
        # - startup_fn (optsize startup function) -> keeps optsize
        # - cold_caller (cold) -> cold_small_callee (cold, ~12 insns: PreInliner WOULD inline
        #   it without pre-minsize, but MUST NOT inline it once marked minsize+cold!)
        ir_text = """
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128"
target triple = "aarch64-unknown-linux-gnu"

@sink = global i32 0, align 4
declare void @ext_sink(i32)

define internal i32 @hot_helper(i32 %x) {
entry:
  %a = add i32 %x, 3
  %b = mul i32 %a, 5
  ret i32 %b
}

define i32 @hot_fn(i32 %n) {
entry:
  %c = icmp sgt i32 %n, 0
  br i1 %c, label %pos, label %neg
pos:
  %v = call i32 @hot_helper(i32 %n)
  ret i32 %v
neg:
  ret i32 0
}

define i32 @startup_fn(i32 %x) #0 {
entry:
  %c = icmp eq i32 %x, 0
  br i1 %c, label %z, label %nz
z:
  ret i32 1
nz:
  %r = add i32 %x, 7
  ret i32 %r
}

define internal i32 @cold_small_callee(i32 %x, i32 %y) {
entry:
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %next, %loop ]
  %acc = phi i32 [ %x, %entry ], [ %acc3, %loop ]
  %acc1 = mul i32 %acc, 31
  %acc2 = xor i32 %acc1, %i
  call void @ext_sink(i32 %acc2)
  %acc3 = add i32 %acc2, 17
  call void @ext_sink(i32 %acc3)
  %next = add i32 %i, 1
  %done = icmp sge i32 %next, %y
  br i1 %done, label %exit, label %loop
exit:
  ret i32 %acc3
}

define i32 @cold_caller(i32 %a, i32 %b) {
entry:
  %c = icmp sgt i32 %a, 10
  br i1 %c, label %hi, label %lo
hi:
  %r1 = call i32 @cold_small_callee(i32 %a, i32 %b)
  %r2 = call i32 @cold_small_callee(i32 %b, i32 %a)
  %sum = add i32 %r1, %r2
  ret i32 %sum
lo:
  %r3 = call i32 @cold_small_callee(i32 %a, i32 %b)
  ret i32 %r3
}

define i32 @cold_caller_b(i32 %a, i32 %b) {
entry:
  %r1 = call i32 @cold_small_callee(i32 %b, i32 %a)
  %r2 = call i32 @cold_small_callee(i32 %a, i32 %r1)
  ret i32 %r2
}

attributes #0 = { optsize }
"""
        ll_path = self.root / "mod.ll"
        seed_bc = self.root / "seed.bc"
        ll_path.write_text(ir_text)
        res = self._run([str(self.llvm_as), str(ll_path), "-o", str(seed_bc)])
        self.assertEqual(0, res.returncode, res.stderr)

        # Generate real instrumentation bitcode to obtain LLVM's exact CFG hashes
        gen_bc = self.root / "gen.bc"
        res = self._run(
            [
                str(self.opt),
                "--disable-vp",
                "-pgo-kind=pgo-instr-gen-pipeline",
                f"-passes={PROFILE_PREPARATION_PASSES},default<O2>",
                str(seed_bc),
                "-o",
                str(gen_bc),
            ]
        )
        self.assertEqual(0, res.returncode, res.stderr)

        # Extract exact __profd_ hashes via llvm-dis
        llvm_dis = self.opt.parent / "llvm-dis"
        dis = self._run([str(llvm_dis), str(gen_bc), "-o", "-"])
        self.assertEqual(0, dis.returncode, dis.stderr)
        import re

        hashes: dict[str, tuple[int, int]] = {}
        for line in dis.stdout.splitlines():
            m_name = re.match(r'^@__profd_([A-Za-z0-9_.]+)\s*=\s*', line)
            if not m_name:
                continue
            i64s = re.findall(r'i64\s+(-?\d+)', line)
            i32s = re.findall(r'i32\s+(\d+)', line)
            if len(i64s) >= 2 and i32s:
                hashes[m_name.group(1)] = (int(i64s[1]) & ((1 << 64) - 1), int(i32s[0]))
        self.assertIn("hot_fn", hashes)
        self.assertIn("startup_fn", hashes)
        self.assertIn("cold_caller", hashes)

        # Build a real binary .profdata: hot_fn is hot (100000), startup_fn & cold_caller are cold (0)
        counts_map = {"hot_fn": 100000, "startup_fn": 0, "cold_caller": 0, "cold_small_callee": 0}
        pt_lines = [":ir", ""]
        for fn, (h, nc) in sorted(hashes.items()):
            cval = counts_map.get(fn, 0)
            pt_lines.extend([fn, "# Func Hash:", str(h), "# Num Counters:", str(nc), "# Counter Values:"])
            pt_lines.extend([str(cval)] * nc)
            pt_lines.append("")
        orig_pt = self.root / "orig.proftext"
        orig_prof = self.root / "orig.profdata"
        orig_pt.write_text("\n".join(pt_lines) + "\n")
        res = self._run([str(self.profdata), "merge", "--binary", str(orig_pt), "-o", str(orig_prof)])
        self.assertEqual(0, res.returncode, res.stderr)

        # Baseline profile-use run
        base_bc = self.root / "base.bc"
        res = self._run(
            [
                str(self.opt),
                "--disable-vp",
                "-pgo-kind=pgo-instr-use-pipeline",
                "-pgo-cold-func-opt=minsize",
                "-profile-summary-cutoff-cold=600000",
                f"-passes={PROFILE_PREPARATION_PASSES},default<O2>,mergefunc",
                f"-profile-file={orig_prof}",
                str(seed_bc),
                "-o",
                str(base_bc),
            ]
        )
        self.assertEqual(0, res.returncode, res.stderr)
        self.assertEqual(set(), mod.extract_hash_mismatch_functions(res.stderr))

        # Inspect baseline & after_prep via ir_cold_pre_minsize CLI
        after_prep = self.root / "after_prep.bc"
        res = self._run([str(self.opt), f"-passes={PROFILE_PREPARATION_PASSES}", str(seed_bc), "-o", str(after_prep)])
        self.assertEqual(0, res.returncode, res.stderr)

        base_info = json.loads(
            self._run(["python3", str(mod.__file__), "--libllvm", str(self.libllvm), "inspect", str(base_bc)]).stdout
        )
        prep_info = json.loads(
            self._run(["python3", str(mod.__file__), "--libllvm", str(self.libllvm), "inspect", str(after_prep)]).stdout
        )
        self.assertEqual(["hot_fn"], base_info["hot"])
        self.assertEqual(["startup_fn"], base_info["optsize"])
        self.assertIn("cold_caller", base_info["minsize"])

        k_roots = set(base_info["hot"]) | set(base_info["optsize"])
        keep_cone = mod.compute_keep_cone(k_roots, prep_info["callees"], prep_info["insns"])
        self.assertIn("hot_fn", keep_cone)
        self.assertIn("hot_helper", keep_cone)
        self.assertIn("startup_fn", keep_cone)
        self.assertNotIn("cold_caller", keep_cone)
        self.assertNotIn("cold_small_callee", keep_cone)

        cold_mark = set(prep_info["all_defined"]) - keep_cone
        mark_file = self.root / "cold_mark.txt"
        mark_file.write_text("\n".join(sorted(cold_mark)) + "\n")
        marked_bc = self.root / "marked.bc"
        res = self._run(
            [
                "python3",
                str(mod.__file__),
                "--libllvm",
                str(self.libllvm),
                "mark-cold",
                "--functions",
                str(mark_file),
                str(after_prep),
                str(marked_bc),
            ]
        )
        self.assertEqual(0, res.returncode, res.stderr)

        # Verify cold functions got minsize + cold, while K functions got neither
        marked_dis = self._run([str(llvm_dis), str(marked_bc), "-o", "-"]).stdout
        marked_info = json.loads(
            self._run(["python3", str(mod.__file__), "--libllvm", str(self.libllvm), "inspect", str(marked_bc)]).stdout
        )
        self.assertEqual({"cold_caller", "cold_caller_b", "cold_small_callee"}, set(marked_info["minsize"]))
        self.assertEqual({"cold_caller", "cold_caller_b", "cold_small_callee"}, set(marked_info["cold"]))
        self.assertIn("hot_fn", marked_info["hot"])
        self.assertIn("hot_helper", marked_info["hot"])
        self.assertEqual(["startup_fn"], marked_info["optsize"])
        self.assertNotIn("cold_fn", marked_info["hot"])
        self.assertIn("define internal i32 @cold_small_callee", marked_dis)

        # Rename dropped cold profile records and prove ProfileSummary is bit-for-bit identical!
        ren_pt = self.root / "ren.proftext"
        ren_prof = self.root / "ren.profdata"
        res = self._run(
            [
                "python3",
                str(mod.__file__),
                "rename-profile",
                "--drop-functions",
                str(mark_file),
                str(orig_pt),
                str(ren_pt),
            ]
        )
        self.assertEqual(0, res.returncode, res.stderr)
        res = self._run([str(self.profdata), "merge", "--binary", str(ren_pt), "-o", str(ren_prof)])
        self.assertEqual(0, res.returncode, res.stderr)
        orig_sum = self._run([str(self.profdata), "show", "--detailed-summary", str(orig_prof)]).stdout
        ren_sum = self._run([str(self.profdata), "show", "--detailed-summary", str(ren_prof)]).stdout
        mod.check_profile_summary_equal(orig_sum, ren_sum)
        self.assertEqual(orig_sum, ren_sum)

        # Run single-module profile-use opt on marked.bc + ren.profdata
        cand_bc = self.root / "cand.bc"
        res = self._run(
            [
                str(self.opt),
                "--disable-vp",
                "-pgo-kind=pgo-instr-use-pipeline",
                "-pgo-cold-func-opt=minsize",
                "-profile-summary-cutoff-cold=600000",
                "-passes=default<O2>,mergefunc",
                f"-profile-file={ren_prof}",
                str(marked_bc),
                "-o",
                str(cand_bc),
            ]
        )
        self.assertEqual(0, res.returncode, res.stderr)
        mod.require_zero_hash_warnings(res.stderr)

        cand_info = json.loads(
            self._run(["python3", str(mod.__file__), "--libllvm", str(self.libllvm), "inspect", str(cand_bc)]).stdout
        )
        self.assertEqual(base_info["hot"], cand_info["hot"])
        self.assertEqual(base_info["optsize"], cand_info["optsize"])
        # Because cold_caller was minsize+cold before PreInliner, cold_small_callee stayed out-of-line
        self.assertIn("cold_small_callee", cand_info["minsize"])
        self.assertNotIn("cold_small_callee", base_info["all_defined"])
        self.assertLess(cand_info["insns"]["cold_caller"], base_info["insns"]["cold_caller"])


class PipelineColdPreMinsizeFailClosedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.paths = PipelinePaths.create(self.root / "run")
        self.paths.bitcode.write_bytes(b"BC\xc0\xdeseed")
        self.paths.merged_profile.write_bytes(b"prof")
        from scripts.pgso import ir_cold_pre_minsize as mod

        patcher = mock.patch.object(mod, "RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES", ())
        patcher.start()
        self.addCleanup(patcher.stop)
        enable_patcher = mock.patch.object(pipeline, "cold_pre_minsize_enabled", return_value=True)
        enable_patcher.start()
        self.addCleanup(enable_patcher.stop)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _write_exec(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text("#!/usr/bin/env python3\n" + body)
        path.chmod(0o755)
        return path

    def _fake_toolchain(
        self,
        *,
        hash_warning: bool = False,
        mutate_summary: bool = False,
        cand_hot: list[str] | None = None,
        cand_opt: list[str] | None = None,
        cand_callees: dict[str, list[str]] | None = None,
        mutate_public_symbols: bool = False,
        actions: pathlib.Path | None = None,
    ) -> Toolchain:
        from scripts.pgso import platforms

        cand_hot_list = ["hot_a"] if cand_hot is None else cand_hot
        cand_opt_list = ["start_a"] if cand_opt is None else cand_opt
        cand_callees_map = {"hot_a": [], "start_a": [], "cold_a": []} if cand_callees is None else cand_callees
        actions_repr = repr(str(actions)) if actions is not None else "None"

        opt = self._write_exec(
            "fake-opt",
            f"""import pathlib, sys
actions_path = {actions_repr}
if actions_path:
    with pathlib.Path(actions_path).open("a") as f:
        f.write("opt " + " ".join(sys.argv[1:]) + "\\n")
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if {hash_warning!r} and any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    sys.stderr.write("warning: mod.bc: Function control flow change detected (hash mismatch) hot_a Hash = 42\\n")
""",
        )
        profdata = self._write_exec(
            "fake-profdata",
            f"""import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\ncold_a\\n# Func Hash:\\n2\\n# Num Counters:\\n1\\n# Counter Values:\\n0\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    target = sys.argv[-1]
    if {mutate_summary!r} and "cold-pre-minsize" in target:
        print("Total functions: 1\\nTotal count: 999")
    else:
        print("Total functions: 2\\nTotal count: 1000")
""",
        )
        nm = self._write_exec(
            "fake-nm",
            f"""import pathlib, sys
target = sys.argv[-1]
if {mutate_public_symbols!r} and "cold-pre-minsize" in target:
    print("_main T ---------------- 0")
    print("_leaked_symbol T ---------------- 0")
else:
    print("__mh_execute_header W ---------------- 0")
    print("_main T ---------------- 0")
""",
        )
        ir_size = self._write_exec(
            "fake-ir-size",
            f"""import pathlib, sys
actions_path = {actions_repr}
if actions_path:
    with pathlib.Path(actions_path).open("a") as f:
        f.write("ir_size " + " ".join(sys.argv[1:]) + "\\n")
if "dropped-outputs" in sys.argv:
    print('{{"callers": [], "instances": [], "outlined_functions": 0}}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{{"checked": 0}}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{{}}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold",
            f"""import json, pathlib, sys
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and "candidate" in bc:
        payload = {{
            "hot": {cand_hot_list!r},
            "optsize": {cand_opt_list!r},
            "minsize": ["cold_a"],
            "cold": ["cold_a"],
            "all_defined": sorted(set({cand_hot_list!r}) | set({cand_opt_list!r}) | {{"cold_a"}}),
            "callees": {cand_callees_map!r},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_a": 50}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_a"],
            "cold": ["cold_a"],
            "all_defined": ["cold_a", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "start_a": [], "cold_a": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_a": 50}},
        }}
    if "--output" in sys.argv:
        out_json = pathlib.Path(sys.argv[sys.argv.index("--output") + 1])
        out_json.write_text(json.dumps(payload), encoding="utf-8")
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
elif cmd == "mark-cold":
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": 1}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
""",
        )
        dummy = self._write_exec("dummy", "import sys; sys.exit(0)\n")
        return Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )

    def _assert_falls_back(self, tc: Toolchain, expected_reason: str) -> None:
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertTrue(summary["fallback"])
        self.assertFalse(summary["applied"])
        self.assertIn(expected_reason, str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", buf.getvalue())

    def test_falls_back_on_hash_warning(self) -> None:
        self._assert_falls_back(self._fake_toolchain(hash_warning=True), "hash mismatch")

    def test_falls_back_on_profile_summary_change(self) -> None:
        self._assert_falls_back(self._fake_toolchain(mutate_summary=True), "ProfileSummary")

    def test_falls_back_on_missing_hot_function(self) -> None:
        self._assert_falls_back(self._fake_toolchain(cand_hot=[]), "hot -O2")

    def test_falls_back_on_changed_startup_optsize_set(self) -> None:
        self._assert_falls_back(
            self._fake_toolchain(cand_opt=["start_a", "unexpected_opt"]),
            "startup optsize",
        )

    def test_falls_back_on_extra_hot_called_by_hot_or_startup(self) -> None:
        self._assert_falls_back(
            self._fake_toolchain(
                cand_hot=["hot_a", "leaked_helper"],
                cand_callees={"hot_a": ["leaked_helper"], "start_a": [], "cold_a": [], "leaked_helper": []},
            ),
            "hot -O2",
        )

    def test_falls_back_on_public_symbol_change(self) -> None:
        self._assert_falls_back(self._fake_toolchain(mutate_public_symbols=True), "public symbol")

    def test_hot_o2_functions_are_marked_nooutline_even_without_startup_order(self) -> None:
        actions = self.root / "actions.log"
        tc = self._fake_toolchain(actions=actions)
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        log_lines = actions.read_text().splitlines()
        noout_lines = [line for line in log_lines if " no-outline " in line]
        self.assertEqual(1, len(noout_lines))
        # Verify the generated no-outline list contained hot_a
        self.assertTrue((self.paths.logs / "cold-pre-minsize.json").is_file())
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(["hot_a"], summary["hot_functions"])
        self.assertEqual(["start_a"], summary["optsize_functions"])
        self.assertEqual(0, summary["hash_warnings"])

    def test_hot_o2_functions_stay_marked_nooutline_on_fallback_and_when_disabled(self) -> None:
        actions = self.root / "fallback-noout.log"
        tc = self._fake_toolchain(mutate_summary=True, actions=actions)
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertTrue(summary["fallback"])
        noout_lines = [line for line in actions.read_text().splitlines() if " no-outline " in line]
        self.assertEqual(1, len(noout_lines))

        disabled_paths = PipelinePaths.create(self.root / "disabled-run", selector="ui_activity")
        disabled_paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        disabled_paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        disabled_paths.merged_profile.write_bytes(b"prof")
        disabled_actions = self.root / "disabled-noout.log"
        disabled_tc = self._fake_toolchain(actions=disabled_actions)
        apply_profile(
            disabled_tc,
            disabled_paths,
            sha256_file(disabled_paths.bitcode),
            production_flags=True,
            enable_cold_pre_minsize=False,
        )
        disabled_noout = [
            line for line in disabled_actions.read_text().splitlines() if " no-outline " in line
        ]
        self.assertEqual(1, len(disabled_noout))

    def test_early_fallback_and_failed_hot_inspection_try_fallback_and_warn(self) -> None:
        # E2: if cold pre-minsize fails before base_info completes, apply_profile still
        # recovers hot_no_outline through _inspect_hot_functions.
        early_paths = PipelinePaths.create(self.root / "early-fb", selector="ui_activity")
        early_paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        early_paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        early_paths.merged_profile.write_bytes(b"prof")
        early_actions = self.root / "early-fb.log"
        early_tc = self._fake_toolchain(actions=early_actions)
        orig_inspect = pipeline._inspect_bitcode_functions
        calls = [0]

        def fail_first_inspect(*args, **kwargs):
            calls[0] += 1
            if calls[0] == 1:
                raise PgsoError("transient base inspect failure")
            return orig_inspect(*args, **kwargs)

        buf = io.StringIO()
        with (
            contextlib.redirect_stdout(buf),
            mock.patch.object(pipeline, "_inspect_bitcode_functions", side_effect=fail_first_inspect),
        ):
            apply_profile(
                early_tc,
                early_paths,
                sha256_file(early_paths.bitcode),
                production_flags=True,
            )
        self.assertEqual(2, calls[0])
        early_noout = [line for line in early_actions.read_text().splitlines() if " no-outline " in line]
        self.assertEqual(1, len(early_noout))
        self.assertIn("cold pre-minsize fallback (ui_activity): transient base inspect failure", buf.getvalue())

        # E3: when _inspect_hot_functions fails on the disabled path, it emits a warning instead of staying silent.
        warn_paths = PipelinePaths.create(self.root / "warn-fb", selector="ui_activity")
        warn_paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        warn_paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        warn_paths.merged_profile.write_bytes(b"prof")
        warn_tc = self._fake_toolchain()
        warn_buf = io.StringIO()
        with (
            contextlib.redirect_stdout(warn_buf),
            mock.patch.object(
                pipeline,
                "_inspect_bitcode_functions",
                side_effect=PgsoError("inspect tool missing"),
            ),
        ):
            apply_profile(
                warn_tc,
                warn_paths,
                sha256_file(warn_paths.bitcode),
                production_flags=True,
                enable_cold_pre_minsize=False,
            )
        self.assertIn(
            "warning: hot no-outline inspection failed (ui_activity): inspect tool missing",
            warn_buf.getvalue(),
        )

    def test_cancelled_hot_inspection_propagates_and_removes_its_json(self) -> None:
        from scripts.pgso.runner import PipelineCancelled

        def cancel_after_partial_write(_toolchain, _paths, _bitcode, json_path, _log_name):
            json_path.write_text("{")
            raise PipelineCancelled("pipeline cancelled by SIGTERM")

        early_calls = [0]

        def fail_base_then_cancel(*args):
            early_calls[0] += 1
            if early_calls[0] == 1:
                raise PgsoError("base inspect failure")
            cancel_after_partial_write(*args)

        def cancelling_unlink(original):
            def unlink(path, *args, **kwargs):
                if path.name.endswith(".hot-inspect.json"):
                    original(path, *args, **kwargs)
                    raise PipelineCancelled("pipeline cancelled by SIGINT")
                return original(path, *args, **kwargs)

            return unlink

        cases = {
            "disabled": (dict(enable_cold_pre_minsize=False), cancel_after_partial_write, None, "SIGTERM"),
            "early-fallback": ({}, fail_base_then_cancel, None, "SIGTERM"),
            "cancel-during-warning-cleanup": (
                dict(enable_cold_pre_minsize=False),
                PgsoError("inspect tool missing"),
                cancelling_unlink,
                "SIGINT",
            ),
        }
        for name, (kwargs, inspect_effect, unlink_wrapper, signal_name) in cases.items():
            with self.subTest(name):
                paths = PipelinePaths.create(self.root / f"cancel-{name}", selector="ui_activity")
                paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
                paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
                paths.merged_profile.write_bytes(b"prof")
                actions = self.root / f"cancel-{name}.log"
                inspect_json = paths.candidate / f"{paths.binary_name}.hot-inspect.json"
                buf = io.StringIO()
                with contextlib.ExitStack() as stack:
                    stack.enter_context(contextlib.redirect_stdout(buf))
                    stack.enter_context(
                        mock.patch.object(pipeline, "_inspect_bitcode_functions", side_effect=inspect_effect)
                    )
                    if unlink_wrapper is not None:
                        inspect_json.parent.mkdir(parents=True, exist_ok=True)
                        inspect_json.write_text("{")
                        stack.enter_context(
                            mock.patch.object(
                                pathlib.Path,
                                "unlink",
                                autospec=True,
                                side_effect=unlink_wrapper(pathlib.Path.unlink),
                            )
                        )
                    with self.assertRaisesRegex(PipelineCancelled, signal_name):
                        apply_profile(
                            self._fake_toolchain(actions=actions),
                            paths,
                            sha256_file(paths.bitcode),
                            production_flags=True,
                            **kwargs,
                        )
                self.assertFalse(os.path.lexists(inspect_json))
                self.assertNotIn(" no-outline ", actions.read_text() if actions.exists() else "")

    def test_profile_hot_inlined_callee_is_excluded_from_initial_cold_mark(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "profhot-state.json"
        opt = self._write_exec(
            "fake-opt-profhot",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-profhot",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(
        "# IR level Instrumentation Flag\\n:ir\\n\\n"
        "ui-activity-progress-bench;hot_caller\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n300000\\n\\n"
        "ui-activity-progress-bench;hot_leaf\\n# Func Hash:\\n2\\n# Num Counters:\\n1\\n# Counter Values:\\n260000\\n\\n"
        "ui-activity-progress-bench;cold_entry\\n# Func Hash:\\n3\\n# Num Counters:\\n1\\n# Counter Values:\\n10\\n\\n"
        "ui-activity-progress-bench;__fx_profile_summary.1.99\\n# Func Hash:\\n4\\n# Num Counters:\\n1\\n# Counter Values:\\n100000\\n\\n"
    )
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 4\\nTotal count: 660010")
""",
        )
        nm = self._write_exec("fake-nm-profhot", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-profhot",
            """import json, pathlib, sys
cmd = None
for token in ("no-outline", "expand-constant-exprs", "swap-compares", "widen-constants", "dropped-outputs", "check-outlined", "sparse-constants", "overlay-constants", "zero-fill-globals", "compact-error-names"):
    if token in sys.argv:
        cmd = token
        break
if cmd in ("dropped-outputs", "check-outlined"):
    print(json.dumps({"pass": cmd, "outlined_functions": 0, "instances": [], "callers": []}))
else:
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + (cmd or "ok").encode())
    print(json.dumps({"pass": cmd or "ok"}))
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-profhot",
            """import json, pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print(json.dumps({"pass": "merge-similar-cold"}))
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-profhot",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = None
for token in ("inspect", "mark-cold", "rename-profile"):
    if token in sys.argv:
        cmd = token
        break
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    history = json.loads(state_path.read_text()) if state_path.exists() else []
    history.append(marked)
    state_path.write_text(json.dumps(history))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    src = sys.argv[-1]
    if "after-prep.bc" in src:
        payload = {{
            "hot": ["hot_caller", "large_helper", "hot_leaf", "cold_entry"],
            "optsize": [],
            "minsize": [],
            "cold": [],
            "all_defined": ["hot_caller", "large_helper", "hot_leaf", "cold_entry"],
            "callees": {{
                "cold_entry": ["hot_caller"],
                "hot_caller": ["large_helper"],
                "large_helper": ["hot_leaf"],
                "hot_leaf": [],
            }},
            "insns": {{"cold_entry": 40, "hot_caller": 550, "large_helper": 290, "hot_leaf": 35}},
        }}
    elif "candidate.bc" in src:
        history = json.loads(state_path.read_text()) if state_path.exists() else []
        last_marked = set(history[-1]) if history else set()
        # If large_helper is marked cold and hot_leaf is NOT, hot_leaf survives out-of-line as hot.
        if "large_helper" in last_marked and "hot_leaf" not in last_marked:
            payload = {{
                "hot": ["hot_caller", "hot_leaf"],
                "optsize": [],
                "minsize": ["cold_entry", "large_helper"],
                "cold": ["cold_entry", "large_helper"],
                "all_defined": ["hot_caller", "hot_leaf", "cold_entry", "large_helper"],
                "callees": {{"cold_entry": ["hot_caller"], "hot_caller": ["large_helper"], "large_helper": ["hot_leaf"], "hot_leaf": []}},
                "insns": {{"cold_entry": 40, "hot_caller": 400, "large_helper": 290, "hot_leaf": 35}},
            }}
        elif "large_helper" in last_marked and "hot_leaf" in last_marked:
            # The bug: both large_helper and hot_leaf silently end up minsize!
            payload = {{
                "hot": ["hot_caller"],
                "optsize": [],
                "minsize": ["cold_entry", "large_helper", "hot_leaf"],
                "cold": ["cold_entry", "large_helper", "hot_leaf"],
                "all_defined": ["hot_caller", "cold_entry", "large_helper", "hot_leaf"],
                "callees": {{"cold_entry": ["hot_caller"], "hot_caller": ["large_helper"], "large_helper": ["hot_leaf"], "hot_leaf": []}},
                "insns": {{"cold_entry": 40, "hot_caller": 400, "large_helper": 290, "hot_leaf": 35}},
            }}
        else:
            # Converged: large_helper unmarked -> both large_helper and hot_leaf inline into hot_caller!
            payload = {{
                "hot": ["hot_caller"],
                "optsize": [],
                "minsize": ["cold_entry"],
                "cold": ["cold_entry"],
                "all_defined": ["hot_caller", "cold_entry"],
                "callees": {{"cold_entry": ["hot_caller"], "hot_caller": []}},
                "insns": {{"cold_entry": 40, "hot_caller": 700}},
            }}
    else:
        payload = {{
            "hot": ["hot_caller"],
            "optsize": [],
            "minsize": ["cold_entry"],
            "cold": ["cold_entry"],
            "all_defined": ["hot_caller", "cold_entry"],
            "callees": {{"cold_entry": ["hot_caller"], "hot_caller": []}},
            "insns": {{"cold_entry": 40, "hot_caller": 700}},
        }}
    out_json = pathlib.Path(sys.argv[sys.argv.index("--output") + 1])
    out_json.write_text(json.dumps(payload), encoding="utf-8")
    print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
""",
        )
        dummy = self._write_exec("dummy-profhot", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy, llvm_bin=self.root, opt=opt, llc=dummy, llvm_profdata=profdata,
            llvm_ar=dummy, llvm_nm=nm, llvm_link=dummy, llvm_split=dummy, clang=dummy,
            libllvm=self.root / "libLLVM.so", ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"), tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1", llvm_version="22.1.8", target="aarch64-macos",
            host_arch="arm64", ir_merge_similar=ir_merge, ir_cold_pre_minsize=ir_cold,
        )
        bench_paths = PipelinePaths.create(self.root / "profhot-bench", selector="ui_activity")
        bench_paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        bench_paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        bench_paths.merged_profile.write_bytes(b"prof")
        apply_profile(tc, bench_paths, sha256_file(bench_paths.bitcode), production_flags=True)
        history = json.loads(state_file.read_text())
        # hot_leaf (count 260000 >= 60% cutoff 260000) must NEVER be marked cold,
        # and convergence must unmark large_helper in round 2.
        self.assertNotIn("hot_leaf", history[0])
        self.assertGreaterEqual(len(history), 2)
        self.assertNotIn("large_helper", history[-1])
        summary = json.loads((bench_paths.logs / "cold-pre-minsize.json").read_text())
        self.assertTrue(summary["applied"])
        self.assertFalse(summary["fallback"])

    def test_non_utf8_no_merge_or_no_outline_list_raises_pgso_error(self) -> None:
        bad_list = self.root / "bad-utf8.txt"
        bad_list.write_bytes(b"\xff\xfeinvalid\n")
        tc = self._fake_toolchain()
        with self.assertRaisesRegex(PgsoError, "no-merge function list is not UTF-8"):
            apply_profile(
                tc,
                self.paths,
                sha256_file(self.paths.bitcode),
                no_merge_functions=bad_list,
            )

    def test_failed_no_outline_removal_preserves_original_interrupt(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import denied

        actions = self.root / "interrupt-actions.log"
        tc = self._fake_toolchain(actions=actions)
        staged_list = self.paths.candidate / f"{self.paths.binary_name}.no-outline-functions.txt"
        orig_run = pipeline.run_checked

        def interrupt_no_outline(argv, **kwargs):
            if "no-outline" in argv:
                raise KeyboardInterrupt("user cancelled")
            return orig_run(argv, **kwargs)

        with (
            mock.patch.object(pipeline, "run_checked", side_effect=interrupt_no_outline),
            denied("unlink", staged_list),
            self.assertRaises(KeyboardInterrupt) as raised,
        ):
            apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        self.assertTrue(
            any("staged no-outline function list" in note for note in getattr(raised.exception, "__notes__", ())),
            f"expected cleanup note on KeyboardInterrupt, got {getattr(raised.exception, '__notes__', ())}",
        )

    def test_hot_called_extra_unmarks_cold_caller_and_converges(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state.json"
        opt = self._write_exec(
            "fake-opt-hot-extra",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-hot-extra",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\ncold_widen\\n# Func Hash:\\n2\\n# Num Counters:\\n1\\n# Counter Values:\\n0\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 2\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-hot-extra", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-hot-extra",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-hot-extra",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-hot-extra",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        if "cold_widen" in marked:
            payload = {{
                "hot": ["hot_a", "shared_hot_helper"],
                "optsize": ["start_a"],
                "minsize": ["cold_widen", "cold_other"],
                "cold": ["cold_widen", "cold_other"],
                "all_defined": ["cold_other", "cold_widen", "hot_a", "shared_hot_helper", "start_a"],
                "callees": {{
                    "hot_a": ["shared_hot_helper"],
                    "cold_widen": ["shared_hot_helper"],
                    "shared_hot_helper": [],
                    "start_a": [],
                    "cold_other": [],
                }},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_other": 200, "shared_hot_helper": 40}},
            }}
        else:
            payload = {{
                "hot": ["hot_a"],
                "optsize": ["start_a"],
                "minsize": ["cold_widen", "cold_other"],
                "cold": ["cold_widen", "cold_other"],
                "all_defined": ["cold_other", "cold_widen", "hot_a", "start_a"],
                "callees": {{"hot_a": [], "cold_widen": [], "start_a": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_other", "cold_widen", "hot_a", "shared_hot_helper", "start_a"],
            "callees": {{
                "hot_a": ["shared_hot_helper"],
                "cold_widen": ["shared_hot_helper"],
                "shared_hot_helper": [],
                "start_a": [],
                "cold_other": [],
            }},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_other": 200, "shared_hot_helper": 40}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_widen", "cold_other"],
            "cold": ["cold_widen", "cold_other"],
            "all_defined": ["cold_other", "cold_widen", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "cold_widen": [], "start_a": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-hot-extra", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(["hot_a"], summary["hot_functions"])
        self.assertEqual(2, summary["attempts"])
        self.assertEqual(["cold_other"], json.loads(state_file.read_text())["marked"])

    def test_pinned_unmarked_caller_does_not_oscillate_on_hash_warning(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-osc.json"
        opt = self._write_exec(
            "fake-opt-osc",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    marked = set(json.loads(state_path.read_text())["marked"])
    # After cold_widen is unmarked, if its 2-hop large callee cold_h2 is still marked,
    # cold_widen emits a hash warning; unmarking must expand its cone instead of re-marking cold_widen.
    if "cold_widen" not in marked and "cold_h2" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) cold_widen Hash = 7\\n")
""",
        )
        profdata = self._write_exec(
            "fake-profdata-osc",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-osc", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-osc",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-osc",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-osc",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        if "cold_widen" in marked:
            payload = {{
                "hot": ["hot_a", "shared_hot_helper"],
                "optsize": ["start_a"],
                "minsize": ["cold_widen", "cold_h1", "cold_h2", "cold_deep", "cold_other"],
                "cold": ["cold_widen", "cold_h1", "cold_h2", "cold_deep", "cold_other"],
                "all_defined": ["cold_deep", "cold_h1", "cold_h2", "cold_other", "cold_widen", "hot_a", "shared_hot_helper", "start_a"],
                "callees": {{
                    "hot_a": ["shared_hot_helper"],
                    "cold_widen": ["shared_hot_helper", "cold_h1"],
                    "cold_h1": ["cold_h2"],
                    "cold_h2": ["cold_deep"],
                    "cold_deep": [],
                    "shared_hot_helper": [],
                    "start_a": [],
                    "cold_other": [],
                }},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_h1": 250, "cold_h2": 250, "cold_deep": 250, "cold_other": 200, "shared_hot_helper": 40}},
            }}
        else:
            payload = {{
                "hot": ["hot_a"],
                "optsize": ["start_a"],
                "minsize": ["cold_widen", "cold_other"],
                "cold": ["cold_widen", "cold_other"],
                "all_defined": ["cold_other", "cold_widen", "hot_a", "start_a"],
                "callees": {{"hot_a": [], "cold_widen": [], "start_a": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_deep", "cold_h1", "cold_h2", "cold_other", "cold_widen", "hot_a", "shared_hot_helper", "start_a"],
            "callees": {{
                "hot_a": ["shared_hot_helper"],
                "cold_widen": ["shared_hot_helper", "cold_h1"],
                "cold_h1": ["cold_h2"],
                "cold_h2": ["cold_deep"],
                "cold_deep": [],
                "shared_hot_helper": [],
                "start_a": [],
                "cold_other": [],
            }},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_h1": 250, "cold_h2": 250, "cold_deep": 250, "cold_other": 200, "shared_hot_helper": 40}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_widen", "cold_other"],
            "cold": ["cold_widen", "cold_other"],
            "all_defined": ["cold_other", "cold_widen", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "cold_widen": [], "start_a": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_widen": 200, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-osc", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(["hot_a"], summary["hot_functions"])
        self.assertEqual(3, summary["attempts"])
        self.assertEqual(["cold_deep", "cold_other"], json.loads(state_file.read_text())["marked"])

    def test_missing_hot_unmarks_cold_callee_and_converges(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-missing.json"
        opt = self._write_exec(
            "fake-opt-missing",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-missing",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-missing", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-missing",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-missing",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-missing",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        # While large 2-hop callee cold_leaf is marked, hot_wrapper shrinks and disappears from cand_hot.
        if "cold_leaf" in marked:
            payload = {{
                "hot": ["hot_a"],
                "optsize": ["start_a"],
                "minsize": ["cold_leaf", "cold_other"],
                "cold": ["cold_leaf", "cold_other"],
                "all_defined": ["cold_leaf", "cold_other", "hot_a", "start_a"],
                "callees": {{"hot_a": [], "start_a": [], "cold_leaf": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_leaf": 250, "cold_other": 200}},
            }}
        else:
            payload = {{
                "hot": ["hot_a", "hot_wrapper"],
                "optsize": ["start_a"],
                "minsize": ["cold_leaf", "cold_other"],
                "cold": ["cold_leaf", "cold_other"],
                "all_defined": ["cold_leaf", "cold_other", "hot_a", "hot_wrapper", "start_a"],
                "callees": {{"hot_a": ["hot_wrapper"], "hot_wrapper": [], "start_a": [], "cold_leaf": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "hot_wrapper": 80, "start_a": 50, "cold_leaf": 250, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a", "hot_wrapper"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_leaf", "cold_other", "hot_a", "hot_mid", "hot_wrapper", "start_a"],
            "callees": {{
                "hot_a": ["hot_wrapper"],
                "hot_wrapper": ["hot_mid"],
                "hot_mid": ["cold_leaf"],
                "cold_leaf": [],
                "start_a": [],
                "cold_other": [],
            }},
            "insns": {{"hot_a": 50, "hot_wrapper": 10, "hot_mid": 10, "cold_leaf": 250, "start_a": 50, "cold_other": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_a", "hot_wrapper"],
            "optsize": ["start_a"],
            "minsize": ["cold_leaf", "cold_other"],
            "cold": ["cold_leaf", "cold_other"],
            "all_defined": ["cold_leaf", "cold_other", "hot_a", "hot_wrapper", "start_a"],
            "callees": {{"hot_a": ["hot_wrapper"], "hot_wrapper": [], "start_a": [], "cold_leaf": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "hot_wrapper": 80, "start_a": 50, "cold_leaf": 250, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-missing", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(["hot_a", "hot_wrapper"], summary["hot_functions"])
        self.assertEqual(2, summary["attempts"])
        self.assertEqual(["cold_other"], json.loads(state_file.read_text())["marked"])

    def test_startup_cold_subcommand_and_its_callees_are_marked_cold(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-startup-cold.json"
        opt = self._write_exec(
            "fake-opt-startup-cold",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-startup-cold",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-startup-cold", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-startup-cold",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-startup-cold",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-startup-cold",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_a", "startup_cold_sub", "startup_cold_leaf"],
            "cold": ["cold_a", "startup_cold_sub", "startup_cold_leaf"],
            "all_defined": ["cold_a", "hot_a", "start_a", "startup_cold_leaf", "startup_cold_sub"],
            "callees": {{"hot_a": [], "start_a": ["startup_cold_sub"], "startup_cold_sub": ["startup_cold_leaf"], "startup_cold_leaf": [], "cold_a": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "startup_cold_sub": 300, "startup_cold_leaf": 20, "cold_a": 200}},
        }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_a", "hot_a", "hot_only_large", "start_a", "startup_cold_leaf", "startup_cold_sub"],
            "callees": {{
                "hot_a": ["hot_only_large"],
                "hot_only_large": [],
                "start_a": ["startup_cold_sub"],
                "startup_cold_sub": ["startup_cold_leaf"],
                "startup_cold_leaf": [],
                "cold_a": [],
            }},
            "insns": {{"hot_a": 50, "hot_only_large": 300, "start_a": 50, "startup_cold_sub": 300, "startup_cold_leaf": 20, "cold_a": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_a"],
            "cold": ["cold_a"],
            "all_defined": ["cold_a", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "start_a": [], "cold_a": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_a": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-startup-cold", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        marked = json.loads(state_file.read_text())["marked"]
        self.assertEqual(["cold_a", "startup_cold_leaf", "startup_cold_sub"], marked)
        self.assertNotIn("hot_only_large", marked)

    def test_pinned_cold_caller_that_keeps_warning_returns_to_cold_mark(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-fc.json"
        opt = self._write_exec(
            "fake-opt-fc",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    marked = set(json.loads(state_path.read_text())["marked"])
    # Unmarking cold_warn always produces a hash mismatch even when it has no marked callees.
    if "cold_warn" not in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) cold_warn Hash = 99\\n")
""",
        )
        profdata = self._write_exec(
            "fake-profdata-fc",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-fc", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-fc",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-fc",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-fc",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        if "cold_real_fix" in marked:
            payload = {{
                "hot": ["hot_a", "shared_helper"],
                "optsize": ["start_a"],
                "minsize": ["cold_warn", "cold_real_fix", "cold_other"],
                "cold": ["cold_warn", "cold_real_fix", "cold_other"],
                "all_defined": ["cold_other", "cold_real_fix", "cold_warn", "hot_a", "shared_helper", "start_a"],
                "callees": {{
                    "hot_a": ["shared_helper"],
                    "cold_warn": ["shared_helper"],
                    "cold_real_fix": ["mid_caller"],
                    "mid_caller": ["shared_helper"],
                    "shared_helper": [],
                    "start_a": [],
                    "cold_other": [],
                }},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_warn": 200, "cold_real_fix": 200, "mid_caller": 20, "cold_other": 200, "shared_helper": 40}},
            }}
        else:
            payload = {{
                "hot": ["hot_a"],
                "optsize": ["start_a"],
                "minsize": ["cold_warn", "cold_real_fix", "cold_other"],
                "cold": ["cold_warn", "cold_real_fix", "cold_other"],
                "all_defined": ["cold_other", "cold_real_fix", "cold_warn", "hot_a", "start_a"],
                "callees": {{"hot_a": [], "start_a": [], "cold_warn": [], "cold_real_fix": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_warn": 200, "cold_real_fix": 200, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_other", "cold_real_fix", "cold_warn", "hot_a", "mid_caller", "shared_helper", "start_a"],
            "callees": {{
                "hot_a": ["shared_helper"],
                "cold_warn": ["shared_helper"],
                "cold_real_fix": ["mid_caller"],
                "mid_caller": ["shared_helper"],
                "shared_helper": [],
                "start_a": [],
                "cold_other": [],
            }},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_warn": 200, "cold_real_fix": 200, "mid_caller": 20, "cold_other": 200, "shared_helper": 40}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_warn", "cold_real_fix", "cold_other"],
            "cold": ["cold_warn", "cold_real_fix", "cold_other"],
            "all_defined": ["cold_other", "cold_real_fix", "cold_warn", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "start_a": [], "cold_warn": [], "cold_real_fix": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_warn": 200, "cold_real_fix": 200, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-fc", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(["hot_a"], summary["hot_functions"])
        self.assertEqual(0, summary["hash_warnings"])
        self.assertEqual(["cold_other", "cold_warn"], json.loads(state_file.read_text())["marked"])

    def test_hot_or_startup_unmarks_two_hop_chain_past_force_cold_warned(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-2hop.json"
        opt = self._write_exec(
            "fake-opt-2hop",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    marked = set(json.loads(state_path.read_text())["marked"])
    # Round 1: cold_mid & cold_leaf marked -> start_a warns -> unmarks cold_mid (hops=1).
    # Round 2: cold_mid unmarked, cold_leaf still marked -> cold_mid warns -> else adds cold_mid to force_cold_warned.
    # Round 3: cold_mid marked again -> start_a warns -> must still unmark cold_mid & cold_leaf (hops=3)!
    if "cold_mid" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) start_a Hash = 11\\n")
    elif "cold_leaf" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) cold_mid Hash = 12\\n")
""",
        )
        profdata = self._write_exec(
            "fake-profdata-2hop",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-2hop", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-2hop",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-2hop",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-2hop",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_mid", "cold_leaf", "cold_other"],
            "cold": ["cold_mid", "cold_leaf", "cold_other"],
            "all_defined": ["cold_leaf", "cold_mid", "cold_other", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "start_a": ["cold_mid"], "cold_mid": ["cold_leaf"], "cold_leaf": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_mid": 250, "cold_leaf": 250, "cold_other": 200}},
        }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_leaf", "cold_mid", "cold_other", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "start_a": ["cold_mid"], "cold_mid": ["cold_leaf"], "cold_leaf": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_mid": 250, "cold_leaf": 250, "cold_other": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_mid", "cold_leaf", "cold_other"],
            "cold": ["cold_mid", "cold_leaf", "cold_other"],
            "all_defined": ["cold_leaf", "cold_mid", "cold_other", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "start_a": ["cold_mid"], "cold_mid": ["cold_leaf"], "cold_leaf": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_mid": 250, "cold_leaf": 250, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-2hop", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(0, summary["hash_warnings"])
        self.assertEqual(["cold_other"], json.loads(state_file.read_text())["marked"])

    def test_converge_targets_order_independent_for_shared_marked_callee(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-shared.json"
        opt = self._write_exec(
            "fake-opt-shared",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    marked = set(json.loads(state_path.read_text())["marked"])
    # After round 1 unmarks cold_p (putting it in pinned_unmarked), both aaa_hot (sorts BEFORE cold_p!)
    # and cold_p warn in round 2 due to their shared 2-hop marked callee shared_leaf.
    # Because round_cold_mark is snapshotted before iterating, cold_p must NOT revert to force_cold_warned!
    if "cold_p" not in marked and "shared_leaf" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) aaa_hot Hash = 21\\n")
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) cold_p Hash = 22\\n")
""",
        )
        profdata = self._write_exec(
            "fake-profdata-shared",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\naaa_hot\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-shared", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-shared",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-shared",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-shared",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        if "cold_p" in marked:
            payload = {{
                "hot": ["aaa_hot", "shared_helper"],
                "optsize": ["start_a"],
                "minsize": ["cold_p", "mid_a", "mid_b", "shared_leaf", "cold_other"],
                "cold": ["cold_p", "mid_a", "mid_b", "shared_leaf", "cold_other"],
                "all_defined": ["aaa_hot", "cold_other", "cold_p", "mid_a", "mid_b", "shared_helper", "shared_leaf", "start_a"],
                "callees": {{
                    "aaa_hot": ["shared_helper", "mid_a"],
                    "cold_p": ["shared_helper", "mid_b"],
                    "mid_a": ["shared_leaf"],
                    "mid_b": ["shared_leaf"],
                    "shared_leaf": [],
                    "shared_helper": [],
                    "start_a": [],
                    "cold_other": [],
                }},
                "insns": {{"aaa_hot": 50, "start_a": 50, "cold_p": 250, "mid_a": 20, "mid_b": 20, "shared_leaf": 250, "shared_helper": 40, "cold_other": 200}},
            }}
        else:
            payload = {{
                "hot": ["aaa_hot"],
                "optsize": ["start_a"],
                "minsize": ["cold_p", "cold_other"],
                "cold": ["cold_p", "cold_other"],
                "all_defined": ["aaa_hot", "cold_other", "cold_p", "start_a"],
                "callees": {{"aaa_hot": [], "cold_p": [], "start_a": [], "cold_other": []}},
                "insns": {{"aaa_hot": 50, "start_a": 50, "cold_p": 250, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["aaa_hot"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["aaa_hot", "cold_other", "cold_p", "mid_a", "mid_b", "shared_helper", "shared_leaf", "start_a"],
            "callees": {{
                "aaa_hot": ["shared_helper", "mid_a"],
                "cold_p": ["shared_helper", "mid_b"],
                "mid_a": ["shared_leaf"],
                "mid_b": ["shared_leaf"],
                "shared_leaf": [],
                "shared_helper": [],
                "start_a": [],
                "cold_other": [],
            }},
            "insns": {{"aaa_hot": 50, "start_a": 50, "cold_p": 250, "mid_a": 20, "mid_b": 20, "shared_leaf": 250, "shared_helper": 40, "cold_other": 200}},
        }}
    else:
        payload = {{
            "hot": ["aaa_hot"],
            "optsize": ["start_a"],
            "minsize": ["cold_p", "mid_a", "mid_b", "shared_leaf", "cold_other"],
            "cold": ["cold_p", "mid_a", "mid_b", "shared_leaf", "cold_other"],
            "all_defined": ["aaa_hot", "cold_other", "cold_p", "mid_a", "mid_b", "shared_leaf", "start_a"],
            "callees": {{"aaa_hot": [], "cold_p": [], "mid_a": [], "mid_b": [], "shared_leaf": [], "start_a": [], "cold_other": []}},
            "insns": {{"aaa_hot": 50, "start_a": 50, "cold_p": 250, "mid_a": 20, "mid_b": 20, "shared_leaf": 250, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-shared", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(0, summary["hash_warnings"])
        self.assertEqual(["aaa_hot"], summary["hot_functions"])
        self.assertNotIn("cold_p", json.loads(state_file.read_text())["marked"])

    def test_hot_called_extra_unmarks_sibling_callees_of_caller_when_direct_empty(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-sib.json"
        opt = self._write_exec(
            "fake-opt-sib",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-sib",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_paint\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-sib", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-sib",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-sib",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-sib",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        if "cold_sibling" in marked:
            payload = {{
                "hot": ["hot_paint", "hint_helper"],
                "optsize": ["start_a"],
                "minsize": ["cold_sibling", "cold_other"],
                "cold": ["cold_sibling", "cold_other"],
                "all_defined": ["cold_other", "cold_sibling", "hint_helper", "hot_paint", "start_a"],
                "callees": {{"hot_paint": ["hint_helper", "cold_sibling"], "hint_helper": [], "cold_sibling": [], "start_a": [], "cold_other": []}},
                "insns": {{"hot_paint": 50, "hint_helper": 50, "cold_sibling": 250, "start_a": 50, "cold_other": 200}},
            }}
        else:
            payload = {{
                "hot": ["hot_paint"],
                "optsize": ["start_a"],
                "minsize": ["cold_sibling", "cold_other"],
                "cold": ["cold_sibling", "cold_other"],
                "all_defined": ["cold_other", "cold_sibling", "hot_paint", "start_a"],
                "callees": {{"hot_paint": [], "cold_sibling": [], "start_a": [], "cold_other": []}},
                "insns": {{"hot_paint": 50, "cold_sibling": 250, "start_a": 50, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_paint"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_other", "cold_sibling", "hint_helper", "hot_paint", "paint_mid", "start_a"],
            "callees": {{
                "hot_paint": ["paint_mid"],
                "paint_mid": ["hint_helper", "cold_sibling"],
                "hint_helper": [],
                "cold_sibling": [],
                "start_a": [],
                "cold_other": [],
            }},
            "insns": {{"hot_paint": 50, "paint_mid": 40, "hint_helper": 50, "cold_sibling": 250, "start_a": 50, "cold_other": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_paint"],
            "optsize": ["start_a"],
            "minsize": ["cold_sibling", "cold_other"],
            "cold": ["cold_sibling", "cold_other"],
            "all_defined": ["cold_other", "cold_sibling", "hot_paint", "start_a"],
            "callees": {{"hot_paint": [], "cold_sibling": [], "start_a": [], "cold_other": []}},
            "insns": {{"hot_paint": 50, "cold_sibling": 250, "start_a": 50, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-sib", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(["hot_paint"], summary["hot_functions"])
        self.assertEqual(2, summary["attempts"])
        self.assertEqual(["cold_other"], json.loads(state_file.read_text())["marked"])

    def test_protected_extra_hot_is_never_marked_cold_survivor(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-prot.json"
        no_merge_file = self.root / "no-merge.txt"
        no_merge_file.write_text("prot_helper\n", encoding="utf-8")
        opt = self._write_exec(
            "fake-opt-prot",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-prot",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-prot", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-prot",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-prot",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-prot",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    prev = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": []}}
    prev["runs"].append(marked)
    prev["marked"] = marked
    state_path.write_text(json.dumps(prev))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        # While cold_caller is marked, protected helper prot_helper survives in cand_hot called only by cold_caller.
        # It must NEVER be marked cold in cold-survivors.txt; instead cold_caller must be unmarked so prot_helper inlines.
        if "cold_caller" in marked:
            payload = {{
                "hot": ["hot_a", "prot_helper"],
                "optsize": ["start_a"],
                "minsize": ["cold_caller", "cold_other"],
                "cold": ["cold_caller", "cold_other"],
                "all_defined": ["cold_caller", "cold_other", "hot_a", "prot_helper", "start_a"],
                "callees": {{"hot_a": [], "cold_caller": ["prot_helper"], "prot_helper": [], "start_a": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_caller": 250, "prot_helper": 40, "cold_other": 200}},
            }}
        else:
            payload = {{
                "hot": ["hot_a"],
                "optsize": ["start_a"],
                "minsize": ["cold_caller", "cold_other"],
                "cold": ["cold_caller", "cold_other"],
                "all_defined": ["cold_caller", "cold_other", "hot_a", "start_a"],
                "callees": {{"hot_a": [], "cold_caller": [], "start_a": [], "cold_other": []}},
                "insns": {{"hot_a": 50, "start_a": 50, "cold_caller": 250, "cold_other": 200}},
            }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": [],
            "cold": [],
            "all_defined": ["cold_caller", "cold_other", "hot_a", "prot_helper", "start_a"],
            "callees": {{"hot_a": [], "cold_caller": ["prot_helper"], "prot_helper": [], "start_a": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_caller": 250, "prot_helper": 40, "cold_other": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_caller", "cold_other"],
            "cold": ["cold_caller", "cold_other"],
            "all_defined": ["cold_caller", "cold_other", "hot_a", "start_a"],
            "callees": {{"hot_a": [], "cold_caller": [], "start_a": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "cold_caller": 250, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-prot", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(
            tc,
            self.paths,
            sha256_file(self.paths.bitcode),
            no_merge_functions=no_merge_file,
        )
        state = json.loads(state_file.read_text())
        for run in state["runs"]:
            self.assertNotIn("prot_helper", run)
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(2, summary["attempts"])
        self.assertEqual(0, summary["cold_only_survivors"])

    def test_missing_hot_unmarks_ancestor_sibling_callees(self) -> None:
        from scripts.pgso import platforms

        state_file = self.root / "mark-state-anc.json"
        opt = self._write_exec(
            "fake-opt-anc",
            """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "fake-profdata-anc",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_root\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("fake-nm-anc", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size-anc",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-anc",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-anc",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        marked = set(json.loads(state_path.read_text())["marked"])
        # While hop-2 ancestor's sibling cold_sibling stays marked, hot_leaf is inlined away (missing from cand_hot).
        hot_list = ["hot_root", "hot_leaf"] if "cold_sibling" not in marked else ["hot_root"]
        payload = {{
            "hot": hot_list,
            "optsize": [],
            "minsize": ["cold_root", "cold_other"],
            "cold": ["cold_root", "cold_other"],
            "all_defined": sorted(set(hot_list) | {{"cold_root", "cold_other"}}),
            "callees": {{"hot_root": hot_list[1:], "cold_root": [], "cold_other": []}},
            "insns": {{"hot_root": 180, "hot_leaf": 14, "cold_root": 300, "cold_other": 200}},
        }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        # hot_root -> open_wrap (small, keep_cone) -> mid_scan (unmarked in round 1) -> hot_leaf (missing)
        # open_wrap also calls cold_sibling (large, cold_reachable via cold_root).
        payload = {{
            "hot": ["hot_root"],
            "optsize": [],
            "minsize": [],
            "cold": [],
            "all_defined": ["hot_root", "open_wrap", "mid_scan", "hot_leaf", "cold_sibling", "cold_root", "cold_other"],
            "callees": {{
                "hot_root": ["open_wrap"],
                "open_wrap": ["mid_scan", "cold_sibling"],
                "mid_scan": ["hot_leaf"],
                "hot_leaf": [],
                "cold_sibling": [],
                "cold_root": ["open_wrap"],
                "cold_other": ["cold_sibling"],
            }},
            "insns": {{
                "hot_root": 180,
                "open_wrap": 9,
                "mid_scan": 500,
                "hot_leaf": 14,
                "cold_sibling": 500,
                "cold_root": 300,
                "cold_other": 200,
            }},
        }}
    else:
        payload = {{
            "hot": ["hot_root", "hot_leaf"],
            "optsize": [],
            "minsize": ["cold_root", "cold_other"],
            "cold": ["cold_root", "cold_other"],
            "all_defined": ["hot_root", "hot_leaf", "cold_root", "cold_other"],
            "callees": {{"hot_root": ["hot_leaf"], "hot_leaf": [], "cold_root": [], "cold_other": []}},
            "insns": {{"hot_root": 180, "hot_leaf": 14, "cold_root": 300, "cold_other": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
        )
        dummy = self._write_exec("dummy-anc", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertEqual(4, summary["attempts"])
        self.assertNotIn("cold_sibling", json.loads(state_file.read_text())["marked"])

    def test_unprofiled_bench_inlined_hot_allowed_only_off_fx(self) -> None:
        from scripts.pgso import platforms

        def run_case(selector: str, *, in_profile: bool = False, demoted: bool = False) -> dict[str, object]:
            root = self.root / f"case-{selector}-{in_profile}-{demoted}"
            paths = PipelinePaths.create(root, selector=selector)
            paths.bitcode.parent.mkdir(parents=True, exist_ok=True)
            paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
            paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
            paths.merged_profile.write_bytes(b"prof")
            prof_body = ":ir\n\nhot_prof\n# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n1000\n\n"
            if in_profile:
                prof_body += "unprof_wrap\n# Func Hash:\n2\n# Num Counters:\n1\n# Counter Values:\n500\n\n"
            opt = self._write_exec(
                f"fake-opt-{selector}-{in_profile}-{demoted}",
                """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
            )
            profdata = self._write_exec(
                f"fake-prof-{selector}-{in_profile}-{demoted}",
                f"""import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text({prof_body!r})
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
            )
            nm = self._write_exec(f"fake-nm-{selector}-{in_profile}-{demoted}", "print('_main T ---------------- 0')\n")
            ir_size = self._write_exec(
                f"fake-ir-size-{selector}-{in_profile}-{demoted}",
                """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
            )
            ir_merge = self._write_exec(
                f"fake-ir-merge-{selector}-{in_profile}-{demoted}",
                """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
            )
            cand_payload = (
                {
                    "hot": ["hot_prof", "unprof_caller"],
                    "optsize": [],
                    "minsize": ["unprof_wrap", "cold_a"],
                    "cold": ["unprof_wrap", "cold_a"],
                    "all_defined": ["hot_prof", "unprof_caller", "unprof_wrap", "cold_a"],
                    "callees": {"hot_prof": [], "unprof_caller": ["unprof_wrap"], "unprof_wrap": [], "cold_a": []},
                    "insns": {"hot_prof": 50, "unprof_caller": 180, "unprof_wrap": 14, "cold_a": 200},
                }
                if demoted
                else {
                    "hot": ["hot_prof", "unprof_caller", "unprof_body"],
                    "optsize": [],
                    "minsize": ["cold_a"],
                    "cold": ["cold_a"],
                    "all_defined": ["hot_prof", "unprof_caller", "unprof_body", "cold_a"],
                    "callees": {"hot_prof": [], "unprof_caller": ["unprof_body"], "unprof_body": [], "cold_a": []},
                    "insns": {"hot_prof": 50, "unprof_caller": 180, "unprof_body": 21, "cold_a": 200},
                }
            )
            ir_cold = self._write_exec(
                f"fake-ir-cold-{selector}-{in_profile}-{demoted}",
                f"""import json, pathlib, sys
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text({prof_body!r})
    print(json.dumps({{"kept": 1, "renamed": 0}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        payload = {cand_payload!r}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_prof"],
            "optsize": [],
            "minsize": [],
            "cold": [],
            "all_defined": ["hot_prof", "unprof_caller", "unprof_wrap", "unprof_body", "cold_a"],
            "callees": {{
                "hot_prof": [],
                "unprof_caller": ["unprof_wrap"],
                "unprof_wrap": ["unprof_body"],
                "unprof_body": [],
                "cold_a": [],
            }},
            "insns": {{"hot_prof": 50, "unprof_caller": 180, "unprof_wrap": 14, "unprof_body": 21, "cold_a": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_prof", "unprof_caller", "unprof_wrap"],
            "optsize": [],
            "minsize": ["cold_a"],
            "cold": ["cold_a"],
            "all_defined": ["hot_prof", "unprof_caller", "unprof_wrap", "cold_a"],
            "callees": {{"hot_prof": [], "unprof_caller": ["unprof_wrap"], "unprof_wrap": [], "cold_a": []}},
            "insns": {{"hot_prof": 50, "unprof_caller": 180, "unprof_wrap": 14, "cold_a": 200}},
        }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
""",
            )
            dummy = self._write_exec(f"dummy-{selector}-{in_profile}-{demoted}", "import sys; sys.exit(0)\n")
            tc = Toolchain(
                zig=dummy,
                llvm_bin=self.root,
                opt=opt,
                llc=dummy,
                llvm_profdata=profdata,
                llvm_ar=dummy,
                llvm_nm=nm,
                llvm_link=dummy,
                llvm_split=dummy,
                clang=dummy,
                libllvm=self.root / "libLLVM.so",
                ir_size=ir_size,
                platform=platforms.for_target("aarch64-macos"),
                tools=None,
                profile_runtime=self.root / "libclang_rt.profile_osx.a",
                zig_version="0.17.1",
                llvm_version="22.1.8",
                target="aarch64-macos",
                host_arch="arm64",
                ir_merge_similar=ir_merge,
                ir_cold_pre_minsize=ir_cold,
            )
            apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)
            return json.loads((paths.logs / "cold-pre-minsize.json").read_text())

        # Shipped fx ALWAYS rejects (falls back), even for an unprofiled inlined wrapper.
        fx_summary = run_case("fx")
        self.assertTrue(fx_summary["fallback"])
        self.assertIn("lost 1 hot -O2", str(fx_summary["fallback_reason"]))
        # Benchmark harness rejects (falls back) if the missing function IS profiled.
        prof_summary = run_case("file_index", in_profile=True)
        self.assertTrue(prof_summary["fallback"])
        self.assertIn("lost 1 hot -O2", str(prof_summary["fallback_reason"]))
        # Benchmark harness rejects (falls back) if the missing function was demoted to minsize.
        demoted_summary = run_case("file_index", demoted=True)
        self.assertTrue(demoted_summary["fallback"])
        self.assertIn("lost 1 hot -O2", str(demoted_summary["fallback_reason"]))
        # Benchmark harness allows unprofiled wrapper inlined at -O2 (callee stays -O2) and records it.
        summary = run_case("file_index")
        self.assertFalse(summary["fallback"])
        self.assertEqual(["unprof_wrap"], summary["inlined_unprofiled_bench_hot"])
        self.assertEqual(["unprof_body"], summary["kept_unprofiled_bench_hot"])


class ColdPreMinsizeFallbackAndSummaryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        enable_patcher = mock.patch.object(pipeline, "cold_pre_minsize_enabled", return_value=True)
        enable_patcher.start()
        self.addCleanup(enable_patcher.stop)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _write_exec(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
        path.chmod(0o755)
        return path

    def _run_pair(
        self,
        case: str,
        *,
        selector: str = "fx",
        omit_keep_prefix: str | None = None,
        opt_stderr: str = "",
        summary_changes: bool = False,
        cand_hot: list[str] | None = None,
        cand_optsize: list[str] | None = None,
        public_after: str | None = None,
        never_converges: bool = False,
        extra_proftext: str = "",
    ) -> tuple[bytes, bytes, dict[str, object], str]:
        from scripts.pgso import ir_cold_pre_minsize as mod, platforms

        keep_stubs = (
            [
                f"{prefix}stub"
                for prefix in mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES
                if prefix != omit_keep_prefix
            ]
            if selector == "fx"
            else []
        )

        def build_one(subdir: str, *, skip_refine: bool) -> tuple[bytes, pathlib.Path, str]:
            run_root = self.root / f"{case}-{subdir}"
            paths = PipelinePaths.create(run_root, selector=selector)
            paths.bitcode.parent.mkdir(parents=True, exist_ok=True)
            paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed-module-bytes")
            paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
            paths.merged_profile.write_bytes(b"prof-bytes")

            opt_err = opt_stderr
            if never_converges:
                opt_err = (
                    "warning: marked.bc: function control flow change detected "
                    "(hash mismatch) hot_a Hash = 99 up to 1000 count discarded\n"
                )
            opt = self._write_exec(
                f"opt-{case}-{subdir}",
                f"""import pathlib, sys
if "-disable-output" in sys.argv and any(a.startswith("-pgo-test-profile-file=") for a in sys.argv):
    sys.stderr.write({opt_err!r})
    sys.exit(0)
out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
if "cold-pre-minsize" in str(out) and out.name == "candidate.bc":
    out.write_bytes(b"BC\\xc0\\xde" + b"MUTATED-CANDIDATE")
    sys.stderr.write({opt_err!r})
elif out.name == {paths.profile_use_base_bitcode.name!r}:
    out.write_bytes(b"BC\\xc0\\xde" + b"BASE-PROFILE-USE")
elif out.name == {paths.profile_use_bitcode.name!r} or out.name.endswith(".outlined.bc"):
    src = pathlib.Path(sys.argv[-3])
    out.write_bytes(b"BC\\xc0\\xde" + b"CLEAN:" + src.read_bytes())
else:
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
            )
            profdata = self._write_exec(
                f"profdata-{case}-{subdir}",
                f"""import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text(
        ":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n"
        + {extra_proftext!r}
    )
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    if {summary_changes!r} and "renamed-" in sys.argv[-1]:
        print("Total functions: 2\\nTotal count: 999")
    else:
        print("Total functions: 2\\nTotal count: 1000")
""",
            )
            pub_after = public_after or "_main T ---------------- 0\n"
            nm = self._write_exec(
                f"nm-{case}-{subdir}",
                f"""import sys
if "cold-pre-minsize" in sys.argv[-1]:
    sys.stdout.write({pub_after!r})
else:
    sys.stdout.write("_main T ---------------- 0\\n")
""",
            )
            ir_size = self._write_exec(
                f"ir-size-{case}-{subdir}",
                """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
in_bc = pathlib.Path(sys.argv[-2])
out_bc = pathlib.Path(sys.argv[-1])
out_bc.write_bytes(in_bc.read_bytes())
print("{}")
""",
            )
            ir_merge = self._write_exec(
                f"ir-merge-{case}-{subdir}",
                """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(pathlib.Path(sys.argv[-2]).read_bytes())
print('{"pass": "merge-similar-cold"}')
""",
            )
            c_hot = cand_hot if cand_hot is not None else ["hot_a"]
            c_opt = cand_optsize if cand_optsize is not None else []
            extra_min = ["cold_a", *keep_stubs]
            base_callees = {fn: [] for fn in ["hot_a", *extra_min]}
            base_insns = {"hot_a": 50, "cold_a": 300, **{fn: 200 for fn in keep_stubs}}
            ir_cold = self._write_exec(
                f"ir-cold-{case}-{subdir}",
                f"""import json, pathlib, sys
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": 1}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        payload = {{
            "hot": {c_hot!r},
            "optsize": {c_opt!r},
            "minsize": {extra_min!r},
            "cold": {extra_min!r},
            "all_defined": sorted(set({c_hot!r}) | set({c_opt!r}) | set({extra_min!r})),
            "callees": {base_callees!r},
            "insns": {base_insns!r},
        }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": ["hot_a"],
            "optsize": [],
            "minsize": [],
            "cold": [],
            "all_defined": sorted(["hot_a", *{extra_min!r}]),
            "callees": {base_callees!r},
            "insns": {base_insns!r},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": [],
            "minsize": {extra_min!r},
            "cold": {extra_min!r},
            "all_defined": sorted(["hot_a", *{extra_min!r}]),
            "callees": {base_callees!r},
            "insns": {base_insns!r},
        }}
    pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
    print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
""",
            )
            dummy = self._write_exec(f"dummy-{case}-{subdir}", "import sys; sys.exit(0)\n")
            tc = Toolchain(
                zig=dummy,
                llvm_bin=self.root,
                opt=opt,
                llc=dummy,
                llvm_profdata=profdata,
                llvm_ar=dummy,
                llvm_nm=nm,
                llvm_link=dummy,
                llvm_split=dummy,
                clang=dummy,
                libllvm=self.root / "libLLVM.so",
                ir_size=ir_size,
                platform=platforms.for_target("aarch64-macos"),
                tools=None,
                profile_runtime=self.root / "libclang_rt.profile_osx.a",
                zig_version="0.17.1",
                llvm_version="22.1.8",
                target="aarch64-macos",
                host_arch="arm64",
                ir_merge_similar=ir_merge,
                ir_cold_pre_minsize=ir_cold,
            )
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                if skip_refine:
                    with mock.patch("scripts.pgso.pipeline._refine_cold_pre_minsize", return_value=()):
                        out_bc = apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)
                else:
                    out_bc = apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)
            return out_bc.read_bytes(), paths.logs / "cold-pre-minsize.json", buf.getvalue()

        base_bytes, _, _ = build_one("base", skip_refine=True)
        cand_bytes, summary_path, stdout_text = build_one("cand", skip_refine=False)
        summary = json.loads(summary_path.read_text(encoding="utf-8"))
        return base_bytes, cand_bytes, summary, stdout_text

    def test_non_converging_falls_back_to_byte_identical_base_bitcode(self) -> None:
        base_b, cand_b, summary, out = self._run_pair("nonconv", never_converges=True)
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertEqual(4, summary["attempts"])
        self.assertIn("hash mismatch", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", out)

    def test_warning_loop_stops_immediately_when_round_leaves_cold_mark_unchanged(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize, platforms

        state_file = self.root / "fixed-point-state.json"
        run_root = self.root / "fixed-point-stop"
        paths = PipelinePaths.create(run_root, selector="fx")
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        paths.merged_profile.write_bytes(b"prof")
        keep_stubs = [f"{prefix}stub" for prefix in ir_cold_pre_minsize.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES]
        callees = {
            "hot_a": ["cold_1"],
            "cold_1": ["cold_2"],
            "cold_2": [],
            **{fn: [] for fn in keep_stubs},
        }
        insns = {"hot_a": 50, "cold_1": 300, "cold_2": 300, **{fn: 200 for fn in keep_stubs}}
        opt = self._write_exec(
            "opt-fixed-point",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-disable-output" in sys.argv and any(a.startswith("-pgo-test-profile-file=") for a in sys.argv):
    data = json.loads(state_path.read_text()) if state_path.exists() else {{"probes": 0}}
    data["probes"] = data.get("probes", 0) + 1
    state_path.write_text(json.dumps(data))
    sys.stderr.write("warning: marked.bc: function control flow change detected (hash mismatch) hot_a Hash = 99\\n")
    sys.exit(0)
out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            "profdata-fixed-point",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec("nm-fixed-point", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "ir-size-fixed-point",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(pathlib.Path(sys.argv[-2]).read_bytes())
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "ir-merge-fixed-point",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(pathlib.Path(sys.argv[-2]).read_bytes())
print('{"pass": "merge-similar-cold"}')
""",
        )
        cold_all = ["cold_1", "cold_2", *keep_stubs]
        ir_cold = self._write_exec(
            "ir-cold-fixed-point",
            f"""import json, pathlib, sys
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [line.strip() for line in fn_file.read_text().splitlines() if line.strip()]
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    min_list = [] if "after-prep" in bc else {cold_all!r}
    payload = {{
        "hot": ["hot_a"],
        "optsize": [],
        "minsize": min_list,
        "cold": min_list,
        "all_defined": sorted(["hot_a", *{cold_all!r}]),
        "callees": {callees!r},
        "insns": {insns!r},
    }}
    pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
    print(json.dumps({{"defined": len(payload["all_defined"]), "hot": 1}}))
""",
        )
        dummy = self._write_exec("dummy-fixed-point", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)
        summary = json.loads((paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))
        # Round 1 unmarks cold_1, round 2 unmarks cold_2, round 3 is still below hop
        # saturation (hops=min(attempt, 4)), round 4 leaves all 4 sets unchanged at
        # hop saturation -> stop at 4 instead of running rounds 5..10.
        self.assertTrue(summary["fallback"])
        self.assertEqual(4, summary["attempts"])
        self.assertEqual(4, json.loads(state_file.read_text(encoding="utf-8"))["probes"])

    def _run_synthetic_convergence(
        self,
        name: str,
        *,
        callees: dict[str, list[str]],
        insns: dict[str, int],
        hot: list[str],
        initial_cold: list[str],
        warning_fn_expr: str,
        optsize: list[str] | None = None,
    ) -> dict[str, object]:
        from scripts.pgso import ir_cold_pre_minsize, platforms

        run_root = self.root / name
        paths = PipelinePaths.create(run_root, selector="fx")
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        paths.merged_profile.write_bytes(b"prof")
        keep_stubs = [f"{prefix}stub" for prefix in ir_cold_pre_minsize.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES]
        full_callees = {**callees, **{fn: [] for fn in keep_stubs}}
        full_insns = {**insns, **{fn: 200 for fn in keep_stubs}}
        cold_all = [*initial_cold, *keep_stubs]
        optsize_list = list(optsize or [])
        all_defined = sorted(set(full_callees) | set(hot) | set(cold_all) | set(optsize_list))
        state_file = self.root / f"{name}-marked.json"
        opt = self._write_exec(
            f"opt-{name}",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-disable-output" in sys.argv and any(a.startswith("-pgo-test-profile-file=") for a in sys.argv):
    marked = set(json.loads(state_path.read_text())) if state_path.exists() else set()
    targets = {warning_fn_expr}
    for fn in targets:
        sys.stderr.write(f"warning: marked.bc: function control flow change detected (hash mismatch) {{fn}} Hash = 99\\n")
    sys.exit(0)
out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
        )
        profdata = self._write_exec(
            f"profdata-{name}",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
        )
        nm = self._write_exec(f"nm-{name}", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            f"ir-size-{name}",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(pathlib.Path(sys.argv[-2]).read_bytes())
print("{}")
""",
        )
        ir_merge = self._write_exec(
            f"ir-merge-{name}",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(pathlib.Path(sys.argv[-2]).read_bytes())
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec(
            f"ir-cold-{name}",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [line.strip() for line in fn_file.read_text().splitlines() if line.strip()]
    state_path.write_text(json.dumps(marked))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    min_list = [] if "after-prep" in bc else {cold_all!r}
    payload = {{
        "hot": {hot!r},
        "optsize": {optsize_list!r},
        "minsize": min_list,
        "cold": min_list,
        "all_defined": {all_defined!r},
        "callees": {full_callees!r},
        "insns": {full_insns!r},
    }}
    pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
    print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
""",
        )
        dummy = self._write_exec(f"dummy-{name}", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)
        return json.loads((paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))

    def test_warning_loop_continues_before_hop_saturation_when_cold_mark_unchanged(self) -> None:
        # hot_a -> hot_b -> cold_c (hot_b is already unmarked and >160 insns so hop 1 leaves
        # cold_mark unchanged, while hop 2 on attempt 2 unmarks cold_c and converges on attempt 3).
        summary = self._run_synthetic_convergence(
            "hop-unsat",
            callees={"hot_a": ["hot_b"], "hot_b": ["cold_c"], "cold_c": []},
            insns={"hot_a": 50, "hot_b": 300, "cold_c": 300},
            hot=["hot_a", "hot_b"],
            initial_cold=["cold_c"],
            warning_fn_expr='["hot_a"] if "cold_c" in marked else []',
        )
        self.assertTrue(summary["applied"], summary)
        self.assertFalse(summary["fallback"], summary)
        self.assertEqual(2, summary["attempts"], summary)

    def test_warning_loop_continues_at_hop_saturation_when_hot_cone_pinned_mutates(self) -> None:
        # Rounds 1..3 unmark u1..u3 (so cold_mark changes on every round before hop saturation).
        # At attempt == 4 (hops == 4 saturated), hot_a and mid_b warn: hot_a's 4-hop cone reaches
        # mid_b (canceling mid_b's else-branch addition to cold_mark), leaving cold_mark unchanged
        # while adding mid_b to hot_cone_pinned. Round 5 then expands from mid_b to unmark cold_z,
        # and round 6 converges cleanly.
        summary = self._run_synthetic_convergence(
            "hot-cone-mut",
            callees={
                "hot_a": ["u1", "b1"],
                "u1": ["u2"],
                "u2": ["u3"],
                "u3": [],
                "b1": ["b2"],
                "b2": ["b3"],
                "b3": ["mid_b"],
                "mid_b": ["cold_z"],
                "cold_z": [],
            },
            insns={
                "hot_a": 50,
                "u1": 300,
                "u2": 300,
                "u3": 300,
                "b1": 300,
                "b2": 300,
                "b3": 300,
                "mid_b": 300,
                "cold_z": 300,
            },
            hot=["hot_a"],
            initial_cold=["u1", "u2", "u3", "cold_z"],
            warning_fn_expr=(
                '(["hot_a", "mid_b"] if ("u3" not in marked and "cold_z" in marked) '
                'else (["hot_a"] if "cold_z" in marked else []))'
            ),
        )
        self.assertTrue(summary["applied"], summary)
        self.assertFalse(summary["fallback"], summary)
        self.assertEqual(5, summary["attempts"], summary)

    def test_cancellation_propagates_instead_of_falling_back(self) -> None:
        from scripts.pgso.runner import PipelineCancelled

        with mock.patch.object(
            pipeline,
            "_converge_cold_pre_minsize",
            side_effect=PipelineCancelled("pipeline cancelled by SIGTERM"),
        ):
            with self.assertRaisesRegex(PipelineCancelled, "SIGTERM"):
                self._run_pair("cancel")

    def test_summary_helpers_escape_markdown_and_reject_malformed_or_unreadable(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod
        from scripts.pgso.tests.test_unreadable_paths import denied

        md = mod.format_cold_pre_minsize_summary_markdown(
            {
                "fx": {
                    "fallback": True,
                    "fallback_reason": "line1\nfoo | bar",
                    "attempts": 3,
                    "marked_cold": 0,
                },
                "benchmarks": {},
            }
        )
        table_rows = [l for l in md.splitlines() if l.startswith("| `fx`")]
        self.assertEqual(1, len(table_rows))
        self.assertIn("line1 foo \\| bar", table_rows[0])

        bad_logs = self.root / "bad-logs"
        bad_logs.mkdir()
        (bad_logs / "cold-pre-minsize.json").write_text("{not-json", encoding="utf-8")
        with self.assertRaisesRegex(PgsoError, "invalid cold pre-minsize summary"):
            mod.summarize_cold_pre_minsize_evidence(bad_logs)

        good_logs = self.root / "good-logs"
        good_logs.mkdir()
        heavy = self.root / "unreadable-heavy"
        heavy.mkdir()
        with denied("stat", heavy):
            with self.assertRaisesRegex(PgsoError, "could not inspect cold pre-minsize benchmark logs"):
                mod.summarize_cold_pre_minsize_evidence(good_logs, heavy_root=heavy)

    def test_profile_summary_guard_falls_back_to_byte_identical_base_bitcode(self) -> None:
        base_b, cand_b, summary, out = self._run_pair("summary", summary_changes=True)
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertIn("ProfileSummary", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", out)

    def test_hot_set_guard_falls_back_to_byte_identical_base_bitcode(self) -> None:
        base_b, cand_b, summary, out = self._run_pair("hot", cand_hot=[])
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertIn("lost 1 hot -O2", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", out)

    def test_startup_optsize_guard_falls_back_to_byte_identical_base_bitcode(self) -> None:
        base_b, cand_b, summary, out = self._run_pair("opt", cand_optsize=["unexpected_start"])
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertIn("startup optsize", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", out)

    def test_public_symbol_guard_falls_back_to_byte_identical_base_bitcode(self) -> None:
        base_b, cand_b, summary, out = self._run_pair("pub", public_after="_main T ---------------- 0\n_extra T ---------------- 0\n")
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertIn("public symbol surface", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", out)

    def test_summarize_cold_pre_minsize_evidence_reports_fallbacks(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        logs = self.root / "logs"
        logs.mkdir()
        (logs / "cold-pre-minsize.json").write_text(
            json.dumps({"fallback": False, "attempts": 6, "marked_cold": 46091, "cold_only_survivors": 29, "hash_warnings": 0}),
            encoding="utf-8",
        )
        heavy_logs = self.root / "heavy" / "file_index" / "logs"
        heavy_logs.mkdir(parents=True)
        (heavy_logs / "cold-pre-minsize.json").write_text(
            json.dumps({"fallback": True, "fallback_reason": "hash mismatch", "attempts": 10, "marked_cold": 0, "cold_only_survivors": 0, "hash_warnings": 0}),
            encoding="utf-8",
        )
        evidence = mod.summarize_cold_pre_minsize_evidence(logs, heavy_root=self.root / "heavy")
        self.assertTrue(evidence["any_fallback"])
        self.assertEqual(["file_index"], evidence["fallbacks"])
        self.assertFalse(evidence["fx"]["fallback"])
        self.assertTrue(evidence["benchmarks"]["file_index"]["fallback"])
        self.assertEqual("hash mismatch", evidence["benchmarks"]["file_index"]["fallback_reason"])
        summary_md = mod.format_cold_pre_minsize_summary_markdown(evidence)
        self.assertIn("file_index", summary_md)
        self.assertIn("FALLBACK", summary_md)
        self.assertIn("hash mismatch", summary_md)
        step_summary = self.root / "step-summary.md"
        with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(step_summary)}):
            mod.append_github_step_summary(summary_md)
        written = step_summary.read_text(encoding="utf-8")
        self.assertIn("### Cold pre-minsize summary", written)
        self.assertIn("file_index", written)
        self.assertIn("FALLBACK", written)

    def test_initial_cold_mark_keeps_resume_full_transcript_path_and_small_callees(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        resume_fns = [
            "ui.transcript.full_transcript_worker.Task.run",
            "ui.full_transcript_screen.appendStoredResultContent",
            "ui.full_transcript_screen.CommandByteReader.peekRun",
            "core.session.command_replay_store.Reader.peekRun",
            "ui.render_engine.assistant_wrap.wrapAssistantTextWithBaseGutter",
            "core.shared.text_utils.IncrementalTerminalSafeEncoder.append",
            "core.tooling.command_output_content.CanonicalOutput.append",
        ]
        prep_info = {
            "all_defined": [*resume_fns, "hot_fn", "small_resume_helper", "large_cold_helper", "cold_other"],
            "callees": {
                "hot_fn": [],
                "ui.full_transcript_screen.appendStoredResultContent": [
                    "ui.full_transcript_screen.CommandByteReader.peekRun",
                    "small_resume_helper",
                    "large_cold_helper",
                ],
                "cold_other": [],
            },
            "insns": {
                **{fn: 250 for fn in resume_fns},
                "hot_fn": 40,
                "small_resume_helper": 60,
                "large_cold_helper": 300,
                "cold_other": 80,
            },
        }
        named = {*resume_fns, *prep_info["callees"]["ui.full_transcript_screen.appendStoredResultContent"]}
        missing = sorted(fn for fn in named if "." in fn and not _zig_function_exists(fn))
        self.assertEqual(missing, [], "the fixture names functions that src/ no longer has")
        k_roots, cold_mark = mod.initial_cold_mark(
            {"hot_fn"},
            set(),
            set(resume_fns) | {"small_resume_helper", "large_cold_helper", "cold_other"},
            set(),
            prep_info,
        )
        for fn in resume_fns:
            self.assertIn(fn, k_roots)
            self.assertNotIn(fn, cold_mark)
        self.assertNotIn("small_resume_helper", cold_mark)
        self.assertIn("large_cold_helper", cold_mark)
        self.assertIn("cold_other", cold_mark)

    def test_missing_keep_prefix_falls_back_with_prefix_named_in_reason(self) -> None:
        base_b, cand_b, summary, out = self._run_pair(
            "missing_prefix", omit_keep_prefix="ui.full_transcript_screen."
        )
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertFalse(summary["applied"])
        self.assertEqual(0, summary["attempts"])
        self.assertIn("ui.full_transcript_screen.", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", out)

    def test_all_keep_prefixes_present_passes_prefix_guard_and_applies(self) -> None:
        base_b, cand_b, summary, out = self._run_pair("all_prefixes_ok")
        self.assertNotEqual(base_b, cand_b)
        self.assertFalse(summary["fallback"])
        self.assertTrue(summary["applied"])
        self.assertIsNone(summary["fallback_reason"])
        self.assertEqual(1, summary["marked_cold"])
        self.assertNotIn("cold pre-minsize fallback", out)

    def test_non_fx_selector_does_not_require_fx_keep_prefixes(self) -> None:
        base_b, cand_b, summary, out = self._run_pair(
            "non_fx_ok", selector="file_index"
        )
        self.assertNotEqual(base_b, cand_b)
        self.assertFalse(summary["fallback"])
        self.assertTrue(summary["applied"])
        self.assertIsNone(summary["fallback_reason"])
        self.assertNotIn("cold pre-minsize fallback", out)

    def test_profiled_extra_hot_is_never_marked_cold_survivor(self) -> None:
        # Reproduce a supplemented hot function (in merged.proftext, inlined in base)
        # surviving out-of-line on a benchmark selector without no-merge-functions.txt:
        # it must never be marked minsize+cold as a cold-only survivor.
        base_b, cand_b, summary, out = self._run_pair(
            "prof_extra_hot",
            selector="approval_review",
            cand_hot=["hot_a", "ui.render_engine.transcript_blocks.TranscriptEntry.id"],
            extra_proftext=(
                "approval-review-bench;ui.render_engine.transcript_blocks.TranscriptEntry.id\n"
                "# Func Hash:\n2\n# Num Counters:\n1\n# Counter Values:\n500000\n\n"
            ),
        )
        self.assertEqual(base_b, cand_b)
        self.assertTrue(summary["fallback"])
        self.assertIn("TranscriptEntry.id", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (approval_review):", out)

    def _run_relink_downstream_case(
        self,
        case: str,
        *,
        fail_base_too: bool = False,
        cancel_on_verify: bool = False,
    ) -> tuple[dict[str, object], dict[str, list[bool]], str]:
        from scripts.pgso import qualify
        from scripts.pgso.profile_supplement import MappedProfile, ProfileSupplement
        from scripts.pgso.runner import PipelineCancelled

        run_root = self.root / case
        paths = PipelinePaths.create(run_root, selector="fx")
        paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        paths.merged_profile.write_bytes(b"merged-prof")

        linked: dict[str, qualify.ProfileLinkedBenchmark] = {}
        for plan in qualify.BENCHMARK_PLANS:
            pair_paths = PipelinePaths.create(run_root / "heavy" / plan.selector, selector=plan.selector)
            pair_paths.bitcode.parent.mkdir(parents=True, exist_ok=True)
            pair_paths.bitcode.write_bytes(b"BC\xc0\xde" + plan.selector.encode())
            pair_paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
            pair_paths.control_binary.write_bytes(b"ctrl")
            pair_paths.candidate_binary.parent.mkdir(parents=True, exist_ok=True)
            pair_paths.candidate_binary.write_bytes(b"cand")
            pair_paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
            pair_paths.merged_profile.write_bytes(b"bench-prof")
            supp_path = run_root / "profiles" / f"{plan.selector}.proftext"
            supp_path.parent.mkdir(parents=True, exist_ok=True)
            supp_path.write_text(":ir\n", encoding="utf-8")
            fn_name = (
                "fx;ui.render_engine.transcript_blocks.TranscriptEntry.id"
                if plan.selector == "approval_review"
                else "fx;core.output.diff.compute"
            )
            linked[plan.selector] = qualify.ProfileLinkedBenchmark(
                pair=qualify.BenchmarkPair(
                    selector=plan.selector,
                    control_binary=pair_paths.control_binary,
                    candidate_binary=pair_paths.candidate_binary,
                    bitcode_sha256="deadbeef",
                    merged_profile=pair_paths.merged_profile,
                    merged_raw_profiles=1,
                ),
                supplement_path=supp_path,
                supplement=ProfileSupplement(
                    text=":ir\n",
                    function_names=(fn_name,),
                    total_counter_value=100,
                ),
            )

        calls: dict[str, list[bool]] = {p.selector: [] for p in qualify.BENCHMARK_PLANS}

        def fake_map(_toolchain, **kwargs):
            kwargs["output_text"].write_text(":ir\n", encoding="utf-8")
            kwargs["output_profile"].write_bytes(b"mapped")
            selector = kwargs["log_dir"].parents[1].name
            fn = (
                "ui.render_engine.transcript_blocks.TranscriptEntry.id"
                if selector == "approval_review"
                else "core.output.diff.compute"
            )
            return MappedProfile(text=":ir\n", compatible_function_names=(fn,), total_counter_value=100)

        def fake_apply(_toolchain, pair_paths, _sha, **kwargs):
            enabled = kwargs.get("enable_cold_pre_minsize", True)
            calls[pair_paths.selector].append(enabled)
            if enabled:
                (pair_paths.logs / "cold-pre-minsize.json").write_text(
                    json.dumps(
                        {
                            "applied": True,
                            "fallback": False,
                            "fallback_reason": None,
                            "attempts": 7,
                            "marked_cold": 1500,
                            "cold_only_survivors": 2,
                            "hash_warnings": 0,
                        }
                    ),
                    encoding="utf-8",
                )
            if pair_paths.selector == "approval_review" and (enabled or fail_base_too):
                ir = (
                    'define void @"ui.render_engine.transcript_blocks.TranscriptEntry.id"() #0 {\n'
                    "  ret void\n}\n"
                    "attributes #0 = { cold minsize nounwind }\n"
                )
            else:
                ir = (
                    'define void @"ui.render_engine.transcript_blocks.TranscriptEntry.id"() #0 {\n'
                    "  ret void\n}\n"
                    'define void @"core.output.diff.compute"() #0 {\n'
                    "  ret void\n}\n"
                    "attributes #0 = { nounwind }\n"
                )
            pair_paths.profile_use_ir.parent.mkdir(parents=True, exist_ok=True)
            pair_paths.profile_use_ir.write_text(ir, encoding="utf-8")
            return pair_paths.profile_use_bitcode

        def fake_link(_toolchain, pair_paths, **_kwargs):
            if cancel_on_verify and pair_paths.selector == "approval_review":
                raise PipelineCancelled("pipeline cancelled by SIGTERM")
            return pair_paths.candidate_binary

        buf = io.StringIO()
        with (
            contextlib.redirect_stdout(buf),
            mock.patch("scripts.pgso.qualify.create_mapped_benchmark_profile", side_effect=fake_map),
            mock.patch("scripts.pgso.qualify.apply_profile", side_effect=fake_apply),
            mock.patch("scripts.pgso.qualify.link_candidate", side_effect=fake_link),
        ):
            relinked = qualify.relink_profile_linked_benchmarks(object(), paths, linked)
        return relinked, calls, buf.getvalue()

    def test_downstream_supplement_failure_rebuilds_without_cold_pre_minsize_and_records_fallback(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        relinked, calls, out = self._run_relink_downstream_case("downstream_fb")
        self.assertEqual([True], calls["file_index"])
        self.assertEqual([True], calls["ui_activity"])
        self.assertEqual([True, False], calls["approval_review"])
        summary_path = self.root / "downstream_fb" / "heavy" / "approval_review" / "logs" / "cold-pre-minsize.json"
        summary = json.loads(summary_path.read_text(encoding="utf-8"))
        self.assertTrue(summary["fallback"])
        self.assertFalse(summary["applied"])
        self.assertEqual(7, summary["attempts"])
        self.assertIn(
            "supplement function remained size-shaped: ui.render_engine.transcript_blocks.TranscriptEntry.id",
            str(summary["fallback_reason"]),
        )
        self.assertIn("cold pre-minsize fallback (approval_review):", out)
        evidence = mod.summarize_cold_pre_minsize_evidence(
            self.root / "downstream_fb" / "logs",
            heavy_root=self.root / "downstream_fb" / "heavy",
        )
        self.assertTrue(evidence["any_fallback"])
        self.assertEqual(["approval_review"], evidence["fallbacks"])
        self.assertIn("approval_review", relinked)

    def test_downstream_failure_that_also_fails_without_cold_pre_minsize_still_raises(self) -> None:
        with self.assertRaisesRegex(PgsoError, "supplement function remained size-shaped"):
            self._run_relink_downstream_case("downstream_base_fail", fail_base_too=True)

    def test_downstream_fallback_propagates_pipeline_cancelled_without_rebuilding(self) -> None:
        from scripts.pgso.runner import PipelineCancelled

        with self.assertRaisesRegex(PipelineCancelled, "SIGTERM"):
            self._run_relink_downstream_case("downstream_cancel", cancel_on_verify=True)

    def test_fx_downstream_fallback_helper_rebuilds_once_and_propagates_base_failure(self) -> None:
        from scripts.pgso.pipeline import run_with_cold_pre_minsize_fallback

        paths = PipelinePaths.create(self.root / "fx_downstream_ok", selector="fx")
        seen: list[bool] = []

        def build_recover(enable_cold_pre_minsize: bool) -> str:
            seen.append(enable_cold_pre_minsize)
            if enable_cold_pre_minsize:
                (paths.logs / "cold-pre-minsize.json").write_text(
                    json.dumps({"applied": True, "fallback": False, "attempts": 4}),
                    encoding="utf-8",
                )
                raise PgsoError("candidate smoke check failed")
            return "base-ok"

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            result = run_with_cold_pre_minsize_fallback(paths, build_recover)
        self.assertEqual("base-ok", result)
        self.assertEqual([True, False], seen)
        summary = json.loads((paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))
        self.assertTrue(summary["fallback"])
        self.assertFalse(summary["applied"])
        self.assertEqual(4, summary["attempts"])
        self.assertIn("candidate smoke check failed", str(summary["fallback_reason"]))
        self.assertIn("cold pre-minsize fallback (fx):", buf.getvalue())

        paths_fail = PipelinePaths.create(self.root / "fx_downstream_fail", selector="fx")
        seen_fail: list[bool] = []

        def build_both_fail(enable_cold_pre_minsize: bool) -> str:
            seen_fail.append(enable_cold_pre_minsize)
            if enable_cold_pre_minsize:
                (paths_fail.logs / "cold-pre-minsize.json").write_text(
                    json.dumps({"applied": True, "fallback": False, "attempts": 2}),
                    encoding="utf-8",
                )
                raise PgsoError("candidate smoke check failed")
            raise PgsoError("base smoke check also failed")

        with self.assertRaisesRegex(PgsoError, "base smoke check also failed"):
            run_with_cold_pre_minsize_fallback(paths_fail, build_both_fail)
        self.assertEqual([True, False], seen_fail)


class ColdPreMinsizeFastWarningProbeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)

    def _write_exec(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
        path.chmod(0o755)
        return path

    def test_extract_pgo_use_pipeline_prefix_and_mismatch_detection(self) -> None:
        from scripts.pgso.pipeline import (
            COLD_PRE_MINSIZE_WARNING_PROBE_PASSES,
            extract_pgo_use_pipeline_prefix,
        )

        printed = COLD_PRE_MINSIZE_WARNING_PROBE_PASSES + ",require<profile-summary>,pgo-icall-prom,mergefunc"
        self.assertEqual(COLD_PRE_MINSIZE_WARNING_PROBE_PASSES, extract_pgo_use_pipeline_prefix(printed))
        with self.assertRaisesRegex(PgsoError, "pgo-instr-use"):
            extract_pgo_use_pipeline_prefix("globaldce,mergefunc")

    def test_pinned_warning_probe_prefix_matches_real_llvm_default_o2(self) -> None:
        from scripts.pgso import platforms
        from scripts.pgso.pipeline import (
            COLD_PRE_MINSIZE_WARNING_PROBE_PASSES,
            verify_warning_probe_pipeline_prefix,
        )
        from scripts.pgso.toolchain import Toolchain

        tools = _find_llvm_tools()
        if tools is None:
            self.skipTest("LLVM 22 with libLLVM is not available")
        opt, _llvm_as, profdata, libllvm = tools
        dummy = self._write_exec("dummy-prefix", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=opt.parent,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=dummy,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=libllvm,
            ir_size=dummy,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "rt.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
        )
        verify_warning_probe_pipeline_prefix(tc, self.root / "prefix-check")

        # Verify a drifted pinned constant fails loudly.
        with mock.patch(
            "scripts.pgso.pipeline.COLD_PRE_MINSIZE_WARNING_PROBE_PASSES",
            COLD_PRE_MINSIZE_WARNING_PROBE_PASSES + ",drifted-pass",
        ):
            with self.assertRaisesRegex(PgsoError, "drifted|mismatch"):
                verify_warning_probe_pipeline_prefix(tc, self.root / "prefix-drift")

    def _build_probe_test_toolchain(
        self,
        *,
        probe_warns_round_1: bool = False,
        full_opt_missed_warning: str | None = None,
    ) -> tuple[Any, pathlib.Path, pathlib.Path]:
        from scripts.pgso import platforms
        from scripts.pgso.toolchain import Toolchain

        opt_calls = self.root / "opt-calls.jsonl"
        mark_state = self.root / "mark-state.json"
        opt = self._write_exec(
            "fake-opt-probe",
            f"""import json, pathlib, sys
calls_path = pathlib.Path({str(opt_calls)!r})
state_path = pathlib.Path({str(mark_state)!r})
argv = sys.argv[1:]
is_probe = "-disable-output" in argv and any(a.startswith("-pgo-test-profile-file=") for a in argv)
is_full_round = any(a.startswith("-profile-file=") and "cold-pre-minsize" in a for a in argv)
with calls_path.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps({{"is_probe": is_probe, "is_full_round": is_full_round, "argv": argv}}) + "\\n")
if "-o" in argv:
    out = pathlib.Path(argv[argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if is_probe and {probe_warns_round_1!r}:
    marked = set(json.loads(state_path.read_text())["marked"])
    if "cold_a" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) hot_a Hash = 42\\n")
if is_full_round and {full_opt_missed_warning!r}:
    sys.stderr.write({full_opt_missed_warning!r} + "\\n")
""",
        )
        profdata = self._write_exec(
            "fake-profdata-probe",
            """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text(
        ":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n"
        "cold_a\\n# Func Hash:\\n2\\n# Num Counters:\\n1\\n# Counter Values:\\n0\\n\\n"
    )
elif sys.argv[1] == "merge":
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    if "--all-functions" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text(
            "  fx;start_a:\\n    Hash: 0x1\\n    Counters: 1\\n    Block counts: [1]\\n"
        )
    else:
        print("Total functions: 2\\nTotal count: 1000")
elif sys.argv[1] == "order":
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text("start_a\\n")
""",
        )
        nm = self._write_exec("fake-nm-probe", 'print("_main T ---------------- 0")\n')
        ir_size = self._write_exec(
            "fake-ir-size-probe",
            """import json, pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
if "minsize-functions" in sys.argv:
    pathlib.Path(sys.argv[-1]).write_text(json.dumps({"defined": ["hot_a", "start_a", "cold_a"], "minsize": ["cold_a"]}))
    print('{"pass": "minsize-functions"}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge-probe",
            'import pathlib, sys\npathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")\nprint(\'{"pass": "merge-similar-cold"}\')\n',
        )
        ir_cold = self._write_exec(
            "fake-ir-cold-probe",
            f"""import json, pathlib, sys
state_path = pathlib.Path({str(mark_state)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "inspect":
    payload = {{
        "hot": ["hot_a"],
        "optsize": [],
        "minsize": ["cold_a", "cold_b"],
        "cold": ["cold_a", "cold_b"],
        "all_defined": ["cold_a", "cold_b", "hot_a"],
        "callees": {{"hot_a": ["cold_a"], "cold_a": [], "cold_b": []}},
        "insns": {{"hot_a": 500, "cold_a": 500, "cold_b": 500}},
    }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
    print(json.dumps({{"defined": 3, "hot": 1}}))
elif cmd == "mark-cold":
    fn_list = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1]).read_text().splitlines()
    state_path.write_text(json.dumps({{"marked": [x for x in fn_list if x.strip()]}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(fn_list)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
""",
        )
        dummy = self._write_exec("dummy-p", "import sys; sys.exit(0)\n")
        tc = Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-linux"),
            tools=None,
            profile_runtime=self.root / "rt.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-linux",
            host_arch="aarch64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )
        return tc, opt_calls, mark_state

    def test_warning_rounds_use_fast_probe_and_skip_full_opt_until_clear(self) -> None:
        from scripts.pgso.pipeline import COLD_PRE_MINSIZE_WARNING_PROBE_PASSES, apply_profile

        tc, opt_calls, mark_state = self._build_probe_test_toolchain(probe_warns_round_1=True)
        paths = PipelinePaths.create(self.root / "fast-probe", selector="file_index")
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        paths.merged_profile.write_bytes(b"prof")

        apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)

        calls = [json.loads(line) for line in opt_calls.read_text().splitlines()]
        probe_calls = [c for c in calls if c["is_probe"]]
        full_round_calls = [c for c in calls if c["is_full_round"]]
        # Round 1 warned via fast probe only; round 2 cleared via fast probe then ran 1 full default<O2> round.
        self.assertEqual(2, len(probe_calls))
        self.assertEqual(1, len(full_round_calls))
        self.assertTrue(any(f"-passes={COLD_PRE_MINSIZE_WARNING_PROBE_PASSES}" in a for a in probe_calls[0]["argv"]))
        summary = json.loads((paths.logs / "cold-pre-minsize.json").read_text())
        self.assertTrue(summary["applied"])
        self.assertEqual(2, summary["attempts"])
        self.assertEqual(["cold_b"], json.loads(mark_state.read_text())["marked"])

    def test_planted_missed_warning_in_full_opt_fails_loudly_never_passes_silently(self) -> None:
        from scripts.pgso.pipeline import apply_profile

        for label, warning in (
            ("hash_mismatch", "warning: mod.bc: function control flow change detected (hash mismatch) hot_a Hash = 99"),
            ("return_path", "warning: mod.bc: Profile in hot_a partially ignored, possibly due to the lack of a return path."),
        ):
            with self.subTest(case=label):
                case_root = self.root / f"missed-{label}"
                case_root.mkdir()
                tc, _opt_calls, _mark_state = self._build_probe_test_toolchain(
                    probe_warns_round_1=False,
                    full_opt_missed_warning=warning,
                )
                paths = PipelinePaths.create(case_root / "run", selector="file_index")
                paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
                paths.merged_profile.write_bytes(b"prof")

                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)

                out = buf.getvalue()
                summary = json.loads((paths.logs / "cold-pre-minsize.json").read_text())
                self.assertTrue(summary["fallback"])
                self.assertFalse(summary["applied"])
                self.assertIn("fast warning probe missed", str(summary["fallback_reason"]))
                self.assertIn("fast warning probe missed", out)
                self.assertIn("cold pre-minsize fallback", out)

    def test_profile_prep_bitcode_is_reused_across_startup_probe_base_use_and_cold_pre_minsize(self) -> None:
        from scripts.pgso.pipeline import (
            PROFILE_PREPARATION_PASSES,
            apply_profile,
            exempt_cold_startup_functions,
        )

        tc, opt_calls, _ = self._build_probe_test_toolchain(probe_warns_round_1=False)
        paths = PipelinePaths.create(self.root / "prep-reuse", selector="file_index")
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed-v1")
        paths.merged_profile.write_bytes(b"prof")
        paths.startup_profiles.mkdir(parents=True, exist_ok=True)
        (paths.startup_profiles / "direct-help.profdata").write_bytes(b"sp")
        seed_sha = sha256_file(paths.bitcode)

        exempt_cold_startup_functions(tc, paths, seed_sha, ("direct-help",), ())
        apply_profile(tc, paths, seed_sha, production_flags=True)

        calls = [json.loads(line) for line in opt_calls.read_text().splitlines()]
        prep_calls = [
            c for c in calls
            if any(PROFILE_PREPARATION_PASSES in a for a in c["argv"])
        ]
        # PROFILE_PREPARATION_PASSES must run ONLY ONCE across startup-probe + base profile-use + cold-pre-minsize.
        self.assertEqual(1, len(prep_calls), f"expected 1 prep call, got {len(prep_calls)}: {prep_calls}")

        # Changing seed bitcode invalidates the cached prep bitcode and re-runs prep once.
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed-v2")
        apply_profile(tc, paths, sha256_file(paths.bitcode), production_flags=True)
        calls_after = [json.loads(line) for line in opt_calls.read_text().splitlines()]
        prep_calls_after = [
            c for c in calls_after
            if any(PROFILE_PREPARATION_PASSES in a for a in c["argv"])
        ]
        self.assertEqual(2, len(prep_calls_after))

    def test_profile_prep_cache_regenerates_on_truncated_or_tampered_valid_header_bitcode(self) -> None:
        from scripts.pgso.pipeline import PROFILE_PREPARATION_PASSES, _ensure_profile_prep_bitcode

        tc, opt_calls, _ = self._build_probe_test_toolchain(probe_warns_round_1=False)
        paths = PipelinePaths.create(self.root / "prep-tamper", selector="file_index")
        paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed-v1")
        seed_sha = sha256_file(paths.bitcode)

        def prep_call_count() -> int:
            calls = [json.loads(line) for line in opt_calls.read_text().splitlines()]
            return sum(1 for c in calls if any(PROFILE_PREPARATION_PASSES in a for a in c["argv"]))

        prep_bc = _ensure_profile_prep_bitcode(tc, paths, paths.bitcode, seed_sha)
        original_bytes = prep_bc.read_bytes()
        self.assertEqual(1, prep_call_count())

        # Unmodified cache with matching seed + prep digests is reused.
        self.assertEqual(prep_bc, _ensure_profile_prep_bitcode(tc, paths, paths.bitcode, seed_sha))
        self.assertEqual(1, prep_call_count())

        # Truncated file that still starts with valid BC\xc0\xde magic must regenerate.
        prep_bc.write_bytes(b"BC\xc0\xde")
        self.assertEqual(prep_bc, _ensure_profile_prep_bitcode(tc, paths, paths.bitcode, seed_sha))
        self.assertEqual(2, prep_call_count())
        self.assertEqual(original_bytes, prep_bc.read_bytes())

        # Overwriting with a different valid-header bitcode must also regenerate.
        prep_bc.write_bytes(b"BC\xc0\xde" + b"different-valid-bitcode")
        self.assertEqual(prep_bc, _ensure_profile_prep_bitcode(tc, paths, paths.bitcode, seed_sha))
        self.assertEqual(3, prep_call_count())
        self.assertEqual(original_bytes, prep_bc.read_bytes())

    def test_warning_probe_captures_stderr_past_default_limit_without_truncating(self) -> None:
        import dataclasses
        from scripts.pgso import runner
        from scripts.pgso.pipeline import _run_cold_pre_minsize_warning_probe

        tc, _, _ = self._build_probe_test_toolchain(probe_warns_round_1=False)
        paths = PipelinePaths.create(self.root / "probe-large-stderr", selector="file_index")
        marked_input = paths.logs / "marked-1.bc"
        marked_input.write_bytes(b"BC\xc0\xde" + b"marked")
        renamed_profdata = paths.logs / "renamed-1.profdata"
        renamed_profdata.write_bytes(b"prof")

        warning_count = (runner.MAX_CAPTURED_OUTPUT_CHARS // 90) + 128
        opt = self._write_exec(
            "opt-large-stderr",
            f"""import sys
for i in range({warning_count}):
    sys.stderr.write(
        f"warning: marked.bc: no profile data available for function "
        f"core.probe.long_function_name_padding_{{i:05d}}__func_{{i}}\\n"
    )
""",
        )
        tc = dataclasses.replace(tc, opt=opt)

        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            stderr = _run_cold_pre_minsize_warning_probe(tc, paths, renamed_profdata, marked_input, attempt=1)
        log = json.loads((paths.logs / "cold-pre-minsize-probe-1.json").read_text(encoding="utf-8"))
        self.assertGreater(log["stderr_total_chars"], runner.MAX_CAPTURED_OUTPUT_CHARS)
        self.assertFalse(log["stderr_truncated"])
        self.assertIn("core.probe.long_function_name_padding_00000__func_0", stderr)
        self.assertIn(
            f"core.probe.long_function_name_padding_{warning_count - 1:05d}__func_{warning_count - 1}",
            stderr,
        )

    def test_warning_probe_raises_when_stderr_is_truncated(self) -> None:
        from scripts.pgso import pipeline as pipe, runner

        tc, _, _ = self._build_probe_test_toolchain(probe_warns_round_1=False)
        paths = PipelinePaths.create(self.root / "probe-truncated-stderr", selector="file_index")
        marked_input = paths.logs / "marked-1.bc"
        marked_input.write_bytes(b"BC\xc0\xde" + b"marked")
        renamed_profdata = paths.logs / "renamed-1.profdata"
        renamed_profdata.write_bytes(b"prof")

        captured_kwargs: dict[str, object] = {}

        def fake_run_checked(argv, **kwargs):
            captured_kwargs.update(kwargs)
            return runner.CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="",
                stderr="truncated",
                elapsed_seconds=0.1,
                stdout_total_chars=0,
                stderr_total_chars=runner.LARGE_OUTPUT_CHARS + 42,
                stdout_truncated=False,
                stderr_truncated=True,
            )

        with mock.patch.object(pipe, "run_checked", side_effect=fake_run_checked):
            with self.assertRaises(PgsoError) as caught:
                pipe._run_cold_pre_minsize_warning_probe(tc, paths, renamed_profdata, marked_input, attempt=1)
        self.assertEqual(runner.LARGE_OUTPUT_CHARS, captured_kwargs.get("max_capture_chars"))
        self.assertIn(str(runner.LARGE_OUTPUT_CHARS), str(caught.exception))
        self.assertIn(str(runner.LARGE_OUTPUT_CHARS + 42), str(caught.exception))



class ColdPreMinsizeKRootsProtectionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-kroots-")
        self.root = pathlib.Path(self.tmp.name)
        self.paths = PipelinePaths.create(self.root / "run")
        self.paths.bitcode.write_bytes(b"BC\xc0\xde" + b"seed")
        self.paths.merged_profile.write_bytes(b"prof")
        enable_patcher = mock.patch.object(pipeline, "cold_pre_minsize_enabled", return_value=True)
        enable_patcher.start()
        self.addCleanup(enable_patcher.stop)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _write_exec(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
        path.chmod(0o755)
        return path

    def _make_toolchain(
        self,
        *,
        opt_body: str,
        profdata_body: str,
        ir_cold_body: str,
    ) -> Toolchain:
        from scripts.pgso import platforms

        opt = self._write_exec("fake-opt", opt_body)
        profdata = self._write_exec("fake-profdata", profdata_body)
        nm = self._write_exec("fake-nm", "print('_main T ---------------- 0')\n")
        ir_size = self._write_exec(
            "fake-ir-size",
            """import pathlib, sys
if "dropped-outputs" in sys.argv:
    print('{"callers": [], "instances": [], "outlined_functions": 0}')
    sys.exit(0)
if "check-outlined" in sys.argv:
    print('{"checked": 0}')
    sys.exit(0)
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"staged")
print("{}")
""",
        )
        ir_merge = self._write_exec(
            "fake-ir-merge",
            """import pathlib, sys
pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"merged")
print('{"pass": "merge-similar-cold"}')
""",
        )
        ir_cold = self._write_exec("fake-ir-cold", ir_cold_body)
        dummy = self._write_exec("dummy", "import sys; sys.exit(0)\n")
        return Toolchain(
            zig=dummy,
            llvm_bin=self.root,
            opt=opt,
            llc=dummy,
            llvm_profdata=profdata,
            llvm_ar=dummy,
            llvm_nm=nm,
            llvm_link=dummy,
            llvm_split=dummy,
            clang=dummy,
            libllvm=self.root / "libLLVM.so",
            ir_size=ir_size,
            platform=platforms.for_target("aarch64-macos"),
            tools=None,
            profile_runtime=self.root / "libclang_rt.profile_osx.a",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            target="aarch64-macos",
            host_arch="arm64",
            ir_merge_similar=ir_merge,
            ir_cold_pre_minsize=ir_cold,
        )

    def test_apply_warning_round_update_keeps_k_roots_protected_after_round_two(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        prep_callees = {
            "parseLaunchFlags": ["cold_cli_mid"],
            "cold_cli_mid": ["cold_cli_leaf"],
            "cold_cli_leaf": [],
            "renderEntryToBlockForPresentationInterruptible": ["cold_hot_leaf"],
            "cold_hot_leaf": [],
            "ui.transcript.full_transcript_worker.run": ["cold_resume_leaf"],
            "cold_resume_leaf": [],
            "unrelated_cold": [],
            "cold_keep_marked": [],
        }
        prep_insns = {name: 250 for name in prep_callees}
        k_roots = {
            "hot_a",
            "parseLaunchFlags",
            "renderEntryToBlockForPresentationInterruptible",
            "ui.transcript.full_transcript_worker.run",
        }
        for attempt in (3, 4, 7):
            with self.subTest(attempt=attempt):
                cold_mark = {
                    "cold_cli_mid",
                    "cold_cli_leaf",
                    "cold_hot_leaf",
                    "cold_resume_leaf",
                    "cold_keep_marked",
                }
                force_cold_warned = {"cold_cli_mid"}
                pinned_unmarked: set[str] = set()
                mod.apply_warning_round_update(
                    {
                        "parseLaunchFlags",
                        "renderEntryToBlockForPresentationInterruptible",
                        "ui.transcript.full_transcript_worker.run",
                        "unrelated_cold",
                    },
                    attempt=attempt,
                    cold_mark=cold_mark,
                    pinned_unmarked=pinned_unmarked,
                    force_cold_warned=force_cold_warned,
                    hot_or_startup={"hot_a"},
                    k_roots=k_roots,
                    prep_callees=prep_callees,
                    prep_insns=prep_insns,
                )
                for protected_fn in (
                    "parseLaunchFlags",
                    "renderEntryToBlockForPresentationInterruptible",
                    "ui.transcript.full_transcript_worker.run",
                ):
                    self.assertNotIn(protected_fn, cold_mark)
                    self.assertNotIn(protected_fn, force_cold_warned)
                for unmarked_callee in (
                    "cold_cli_mid",
                    "cold_cli_leaf",
                    "cold_hot_leaf",
                    "cold_resume_leaf",
                ):
                    self.assertNotIn(unmarked_callee, cold_mark)
                    self.assertNotIn(unmarked_callee, force_cold_warned)
                self.assertIn("unrelated_cold", cold_mark)
                self.assertIn("unrelated_cold", force_cold_warned)
                self.assertIn("cold_keep_marked", cold_mark)

    def test_protected_k_roots_stay_unmarked_when_warning_at_round_three_or_later(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        state_file = self.root / "kroots-round3.json"
        no_merge_file = self.root / "no-merge-functions.txt"
        no_merge_file.write_text("parseLaunchFlags\n", encoding="utf-8")
        resume_fn = mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES[0] + "run"
        other_prefix_fns = [prefix + "keep" for prefix in mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES[1:]]

        opt_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    state = json.loads(state_path.read_text())
    marked = set(state["runs"][-1])
    round_num = len(state["runs"])
    # Rounds 1-2 advance global attempt past 2 via start_a -> cold_s1 -> cold_s2.
    if "cold_s1" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) start_a Hash = 1\\n")
    elif "cold_s2" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) cold_s1 Hash = 2\\n")
    # At round 3+, protected k_roots warn for the first time (parseLaunchFlags) or on a callee.
    if round_num >= 3:
        if "parseLaunchFlags" not in marked and "cold_cli" in marked:
            sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) parseLaunchFlags Hash = 3\\n")
        if "renderEntry" not in marked and "cold_render" in marked:
            sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) renderEntry Hash = 4\\n")
        if {resume_fn!r} not in marked and "cold_resume" in marked:
            sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) {resume_fn} Hash = 5\\n")
"""
        profdata_body = """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(
        ":ir\\n\\n"
        "hot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n5000000\\n\\n"
        "renderEntry\\n# Func Hash:\\n2\\n# Num Counters:\\n1\\n# Counter Values:\\n6270000\\n\\n"
        "warm_other\\n# Func Hash:\\n3\\n# Num Counters:\\n1\\n# Counter Values:\\n5000000\\n\\n"
        "cold_other\\n# Func Hash:\\n4\\n# Num Counters:\\n1\\n# Counter Values:\\n1\\n\\n"
    )
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 4\\nTotal count: 16270001")
"""
        all_defined = sorted([
            "hot_a",
            "start_a",
            "parseLaunchFlags",
            "renderEntry",
            resume_fn,
            *other_prefix_fns,
            "cold_s1",
            "cold_s2",
            "cold_cli",
            "cold_render",
            "cold_resume",
            "cold_other",
        ])
        callees = {
            "hot_a": [],
            "start_a": ["cold_s1"],
            "cold_s1": ["cold_s2"],
            "cold_s2": [],
            "parseLaunchFlags": ["cold_cli"],
            "cold_cli": [],
            "renderEntry": ["cold_render"],
            "cold_render": [],
            resume_fn: ["cold_resume"],
            "cold_resume": [],
            "cold_other": [],
            **{fn: [] for fn in other_prefix_fns},
        }
        insns = {fn: 250 for fn in all_defined}
        insns["hot_a"] = 50
        insns["start_a"] = 50
        ir_cold_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    prev = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": [], "dropped": []}}
    prev["runs"].append(marked)
    state_path.write_text(json.dumps(prev))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    drop_file = pathlib.Path(sys.argv[sys.argv.index("--drop-functions") + 1])
    dropped = [l.strip() for l in drop_file.read_text().splitlines() if l.strip()]
    prev = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": [], "dropped": []}}
    prev["dropped"].append(dropped)
    state_path.write_text(json.dumps(prev))
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 2, "renamed": len(dropped)}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    base_min = ["cold_s1", "cold_s2", "cold_cli", "cold_render", "cold_resume", "cold_other"]
    payload = {{
        "hot": ["hot_a"],
        "optsize": ["start_a"],
        "minsize": [] if "after-prep" in bc else base_min,
        "cold": [] if "after-prep" in bc else base_min,
        "all_defined": {all_defined!r},
        "callees": {callees!r},
        "insns": {insns!r},
    }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
"""
        tc = self._make_toolchain(opt_body=opt_body, profdata_body=profdata_body, ir_cold_body=ir_cold_body)
        apply_profile(
            tc,
            self.paths,
            sha256_file(self.paths.bitcode),
            no_merge_functions=no_merge_file,
        )
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))
        self.assertTrue(summary["applied"])
        self.assertFalse(summary["fallback"])
        state = json.loads(state_file.read_text(encoding="utf-8"))
        for protected_fn in ("parseLaunchFlags", "renderEntry", resume_fn):
            for run in state["runs"]:
                self.assertNotIn(protected_fn, run)
            for drop in state["dropped"]:
                self.assertNotIn(protected_fn, drop)
        self.assertEqual(["cold_other"], state["runs"][-1])

    def test_unresolvable_k_root_warning_at_round_three_falls_back_instead_of_marking_cold(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        state_file = self.root / "kroots-unresolvable.json"
        no_merge_file = self.root / "no-merge-unresolvable.txt"
        no_merge_file.write_text("parseLaunchFlags\n", encoding="utf-8")
        prefix_fns = [prefix + "keep" for prefix in mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES]

        opt_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    state = json.loads(state_path.read_text())
    marked = set(state["runs"][-1])
    # parseLaunchFlags keeps warning unless force-marked cold (which must never happen).
    if "parseLaunchFlags" not in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) parseLaunchFlags Hash = 77\\n")
"""
        profdata_body = """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
"""
        all_defined = sorted(["hot_a", "parseLaunchFlags", "cold_other", *prefix_fns])
        callees = {fn: [] for fn in all_defined}
        insns = {fn: 250 for fn in all_defined}
        insns["hot_a"] = 50
        ir_cold_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    prev = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": []}}
    prev["runs"].append(marked)
    state_path.write_text(json.dumps(prev))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    base_min = ["cold_other"]
    payload = {{
        "hot": ["hot_a"],
        "optsize": [],
        "minsize": [] if "after-prep" in bc else base_min,
        "cold": [] if "after-prep" in bc else base_min,
        "all_defined": {all_defined!r},
        "callees": {callees!r},
        "insns": {insns!r},
    }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
"""
        tc = self._make_toolchain(opt_body=opt_body, profdata_body=profdata_body, ir_cold_body=ir_cold_body)
        apply_profile(
            tc,
            self.paths,
            sha256_file(self.paths.bitcode),
            no_merge_functions=no_merge_file,
        )
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))
        self.assertTrue(summary["fallback"])
        self.assertIn("parseLaunchFlags", str(summary["fallback_reason"]))
        state = json.loads(state_file.read_text(encoding="utf-8"))
        for run in state["runs"]:
            self.assertNotIn("parseLaunchFlags", run)

    def test_resume_full_transcript_k_root_is_never_marked_cold_as_cold_only_survivor(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        state_file = self.root / "kroots-survivor.json"
        resume_fn = mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES[0] + "step"
        other_prefix_fns = [prefix + "keep" for prefix in mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES[1:]]

        opt_body = """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
"""
        profdata_body = """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
"""
        all_defined = sorted(["hot_a", resume_fn, "cold_caller", "cold_other", *other_prefix_fns])
        callees = {
            "hot_a": [],
            "cold_caller": [resume_fn],
            resume_fn: [],
            "cold_other": [],
            **{fn: [] for fn in other_prefix_fns},
        }
        insns = {fn: 250 for fn in all_defined}
        insns["hot_a"] = 50
        ir_cold_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    prev = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": []}}
    prev["runs"].append(marked)
    state_path.write_text(json.dumps(prev))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    state = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": []}}
    marked = set(state["runs"][-1]) if state["runs"] else set()
    base_min = ["cold_caller", "cold_other"]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        # While cold_caller is marked cold, unprofiled resume_fn stays out-of-line as extra_hot.
        hot_list = ["hot_a", {resume_fn!r}] if "cold_caller" in marked else ["hot_a"]
    else:
        hot_list = ["hot_a"]
    payload = {{
        "hot": hot_list,
        "optsize": [],
        "minsize": [] if "after-prep" in bc else base_min,
        "cold": [] if "after-prep" in bc else base_min,
        "all_defined": {all_defined!r},
        "callees": {callees!r},
        "insns": {insns!r},
    }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
"""
        tc = self._make_toolchain(opt_body=opt_body, profdata_body=profdata_body, ir_cold_body=ir_cold_body)
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))
        self.assertTrue(summary["applied"])
        self.assertFalse(summary["fallback"])
        self.assertEqual(0, summary["cold_only_survivors"])
        state = json.loads(state_file.read_text(encoding="utf-8"))
        for run in state["runs"]:
            self.assertNotIn(resume_fn, run)

    def test_k_root_cone_unmarked_callee_converges_without_oscillation(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        state_file = self.root / "kroots-cycle.json"
        append_detail = mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES[0] + "appendDetail"
        other_prefix_fns = [prefix + "keep" for prefix in mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES[1:]]

        # 4-hop chain from appendDetail -> hop1 -> hop2 -> hop3 -> parse_int,
        # and hop 5 parse_int -> parse_leaf (outside appendDetail's 4-hop cone).
        # While parse_int is cold, appendDetail warns; once appendDetail unmarks
        # parse_int, parse_int warns while parse_leaf is still cold. Without
        # pinning callees unmarked by a k_root cone, parse_int gets re-marked
        # cold and appendDetail warns again in an infinite ping-pong cycle.
        opt_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
if any(a.startswith(("-profile-file=", "-pgo-test-profile-file=")) and "cold-pre-minsize" in a for a in sys.argv):
    state = json.loads(state_path.read_text())
    marked = set(state["runs"][-1])
    if "parse_int" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) {append_detail} Hash = 91\\n")
    elif "parse_leaf" in marked:
        sys.stderr.write("warning: mod.bc: function control flow change detected (hash mismatch) parse_int Hash = 92\\n")
"""
        profdata_body = """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
"""
        all_defined = sorted(
            [
                "hot_a",
                append_detail,
                "hop1",
                "hop2",
                "hop3",
                "parse_int",
                "parse_leaf",
                "cold_keep",
                *other_prefix_fns,
            ]
        )
        callees = {
            "hot_a": [],
            append_detail: ["hop1"],
            "hop1": ["hop2"],
            "hop2": ["hop3"],
            "hop3": ["parse_int"],
            "parse_int": ["parse_leaf"],
            "parse_leaf": [],
            "cold_keep": [],
            **{fn: [] for fn in other_prefix_fns},
        }
        insns = {fn: 250 for fn in all_defined}
        insns["hot_a"] = 50
        ir_cold_body = f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    prev = json.loads(state_path.read_text()) if state_path.exists() else {{"runs": []}}
    prev["runs"].append(marked)
    state_path.write_text(json.dumps(prev))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    base_min = ["hop1", "hop2", "hop3", "parse_int", "parse_leaf", "cold_keep"]
    payload = {{
        "hot": ["hot_a"],
        "optsize": [],
        "minsize": [] if "after-prep" in bc else base_min,
        "cold": [] if "after-prep" in bc else base_min,
        "all_defined": {all_defined!r},
        "callees": {callees!r},
        "insns": {insns!r},
    }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
"""
        tc = self._make_toolchain(opt_body=opt_body, profdata_body=profdata_body, ir_cold_body=ir_cold_body)
        apply_profile(tc, self.paths, sha256_file(self.paths.bitcode))
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text(encoding="utf-8"))
        self.assertTrue(summary["applied"], summary)
        self.assertFalse(summary["fallback"], summary)
        self.assertLess(summary["attempts"], 10, summary)
        state = json.loads(state_file.read_text(encoding="utf-8"))
        final_marked = set(state["runs"][-1])
        self.assertNotIn(append_detail, final_marked)
        self.assertNotIn("parse_int", final_marked)
        self.assertNotIn("parse_leaf", final_marked)
        self.assertIn("cold_keep", final_marked)

    def test_protected_k_root_marked_cold_fails_build_instead_of_falling_back(self) -> None:
        from unittest import mock

        from scripts.pgso import ir_cold_pre_minsize as mod
        from scripts.pgso import pipeline as pipe
        from scripts.pgso.model import PgsoError

        no_merge_file = self.root / "no-merge-functions.txt"
        no_merge_file.write_text("parseLaunchFlags\n", encoding="utf-8")
        prefix_fns = [prefix + "keep" for prefix in mod.RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES]
        opt_body = """import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
"""
        profdata_body = """import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
"""
        all_defined = sorted(["hot_a", "parseLaunchFlags", "cold_other", *prefix_fns])
        callees = {fn: [] for fn in all_defined}
        insns = {fn: 250 for fn in all_defined}
        insns["hot_a"] = 50
        ir_cold_body = f"""import json, pathlib, sys
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": 1}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    base_min = ["cold_other"]
    payload = {{
        "hot": ["hot_a"],
        "optsize": [],
        "minsize": [] if "after-prep" in bc else base_min,
        "cold": [] if "after-prep" in bc else base_min,
        "all_defined": {all_defined!r},
        "callees": {callees!r},
        "insns": {insns!r},
    }}
    if "--output" in sys.argv:
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(payload))
        print(json.dumps({{"defined": len(payload["all_defined"]), "hot": len(payload["hot"])}}))
    else:
        print(json.dumps(payload))
"""
        tc = self._make_toolchain(opt_body=opt_body, profdata_body=profdata_body, ir_cold_body=ir_cold_body)
        real_converge = pipe._converge_cold_pre_minsize

        def leaked_converge(toolchain, paths, stage_dir, ctx, attempts_counter):
            cand_bc, cand_info, cold_mark, attempts_used = real_converge(
                toolchain, paths, stage_dir, ctx, attempts_counter
            )
            cold_mark.add("parseLaunchFlags")
            return cand_bc, cand_info, cold_mark, attempts_used

        with mock.patch.object(pipe, "_converge_cold_pre_minsize", side_effect=leaked_converge):
            with self.assertRaises(PgsoError) as caught:
                apply_profile(
                    tc,
                    self.paths,
                    sha256_file(self.paths.bitcode),
                    no_merge_functions=no_merge_file,
                )
        self.assertIn("protected k_root function(s) cold", str(caught.exception))
        self.assertIn("parseLaunchFlags", str(caught.exception))
        self.assertFalse((self.paths.logs / "cold-pre-minsize.json").exists())

    def test_apply_warning_round_update_expands_past_four_hops_to_clear_deep_cold_callee(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        prep_callees = {
            "writeGroupBlock": ["h1"],
            "h1": ["h2"],
            "h2": ["h3"],
            "h3": ["h4"],
            "h4": ["h5_cold"],
            "h5_cold": ["h6_cold"],
            "h6_cold": [],
            "unrelated_cold": [],
        }
        prep_insns = {name: 250 for name in prep_callees}
        k_roots = {"hot_a", "writeGroupBlock"}

        # Round 5 with h1..h4 already unmarked must unmark h5_cold (hop 5) without stalling.
        cold_mark = {"h5_cold", "h6_cold", "unrelated_cold"}
        hot_cone_pinned = {"writeGroupBlock", "h1", "h2", "h3", "h4"}
        force_cold_warned: set[str] = set()
        mod.apply_warning_round_update(
            {"writeGroupBlock"},
            attempt=5,
            cold_mark=cold_mark,
            pinned_unmarked=set(),
            force_cold_warned=force_cold_warned,
            hot_or_startup={"hot_a"},
            k_roots=k_roots,
            prep_callees=prep_callees,
            prep_insns=prep_insns,
            hot_cone_pinned=hot_cone_pinned,
        )
        self.assertNotIn("h5_cold", cold_mark)
        self.assertIn("h5_cold", hot_cone_pinned)
        self.assertIn("h6_cold", cold_mark)
        self.assertIn("unrelated_cold", cold_mark)
        self.assertNotIn("writeGroupBlock", cold_mark)

        # If hop 5 is already unmarked too, advancing skips the empty hop and unmarks h6_cold.
        mod.apply_warning_round_update(
            {"writeGroupBlock"},
            attempt=5,
            cold_mark=cold_mark,
            pinned_unmarked=set(),
            force_cold_warned=force_cold_warned,
            hot_or_startup={"hot_a"},
            k_roots=k_roots,
            prep_callees=prep_callees,
            prep_insns=prep_insns,
            hot_cone_pinned=hot_cone_pinned,
        )
        self.assertNotIn("h6_cold", cold_mark)
        self.assertIn("h6_cold", hot_cone_pinned)
        self.assertIn("unrelated_cold", cold_mark)

    def test_classify_unprofiled_bench_inlined_allows_unprofiled_extra_called_only_by_unprofiled_bench_code(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        ci_last = "fs.path.ComponentIterator(.posix,u8).last"
        cand_info = {
            "minsize": ["debug.FullPanic"],
            "all_defined": ["debug.printSourceAtAddress", ci_last, "hot_bench_fn", "hot_extra", "debug.FullPanic"],
            "callees": {
                "debug.printSourceAtAddress": [ci_last],
                "hot_bench_fn": ["hot_extra"],
                ci_last: ["debug.FullPanic"],
                "hot_extra": [],
                "debug.FullPanic": [],
            },
        }
        prep_callees = {
            "debug.printSourceAtAddress": ["fs.path.basenameInner"],
            "fs.path.basenameInner": [ci_last],
            ci_last: ["debug.FullPanic"],
            "hot_bench_fn": ["hot_extra"],
        }
        profiled = {"hot_bench_fn"}
        protected = {"hot_bench_fn"}

        # Non-fx benchmark allows unprofiled extra called solely by unprofiled unprotected code,
        # while still rejecting any extra called by a profiled/protected function.
        allowed_missing, allowed_extra = mod.classify_unprofiled_bench_inlined(
            "file_index",
            set(),
            {ci_last, "hot_extra"},
            cand_info,
            prep_callees,
            profiled,
            protected,
        )
        self.assertEqual(allowed_missing, set())
        self.assertEqual(allowed_extra, {ci_last})

        # Shipped fx still allows zero exceptions.
        fx_missing, fx_extra = mod.classify_unprofiled_bench_inlined(
            "fx",
            set(),
            {ci_last},
            cand_info,
            prep_callees,
            profiled,
            protected,
        )
        self.assertEqual(fx_missing, set())
        self.assertEqual(fx_extra, set())

    def test_extract_return_path_warning_functions_handles_spaced_zig_names(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod
        from scripts.pgso import pipeline as pipe

        stderr = (
            "warning: marked-5.bc: Profile in ui.transcript.tool_group_projection.writeGroupBlock "
            "partially ignored, possibly due to the lack of a return path.\n"
            "warning: marked-5.bc: Profile in debug.FullPanic((function 'defaultPanic')).outOfBounds "
            "partially ignored, possibly due to the lack of a return path.\n"
        )
        self.assertEqual(
            mod.extract_return_path_warning_functions(stderr),
            {
                "ui.transcript.tool_group_projection.writeGroupBlock",
                "debug.FullPanic((function 'defaultPanic')).outOfBounds",
            },
        )
        pipe.check_profile_use_stderr(stderr)
        # Reject whitespace-only names and two concatenated warnings on one line.
        bad_blank = (
            "warning: marked-5.bc: Profile in    partially ignored, possibly due to the lack of a return path.\n"
        )
        self.assertEqual(mod.extract_return_path_warning_functions(bad_blank), set())
        with self.assertRaises(PgsoError):
            pipe.check_profile_use_stderr(bad_blank)
        bad_concat = (
            "warning: a.bc: Profile in fn_a partially ignored, possibly due to the lack of a return path. "
            "warning: a.bc: Profile in fn_b partially ignored, possibly due to the lack of a return path.\n"
        )
        with self.assertRaises(PgsoError):
            pipe.check_profile_use_stderr(bad_concat)

    def test_find_newly_exposed_excluded_callees_detects_deinlined_edges(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        # In base `-O2`, `hot_sessions` inlined `listActionableCatalog` (which inlined `leafHelper`)
        # and already called `already_cold_error` out-of-line.
        cand_info = {
            "callees": {
                "hot_sessions": ["listActionableCatalog", "already_cold_error"],
                "listActionableCatalog": ["leafHelper"],
                "leafHelper": [],
                "already_cold_error": ["deep_cold"],
                "cold_caller": ["unrelated_cold"],
            },
        }
        base_callees = {
            "hot_sessions": ["already_cold_error"],
            "already_cold_error": ["deep_cold"],
            "cold_caller": ["unrelated_cold"],
        }
        excluded = {"hot_sessions"}

        self.assertEqual(
            mod.find_newly_exposed_excluded_callees(cand_info, base_callees, excluded),
            ["leafHelper", "listActionableCatalog"],
        )

    def test_deinlined_hot_callee_recorded_for_cold_rodata_exclude(self) -> None:
        state_file = self.root / "mark-state-deinline.json"
        keep_fixture_fns = [
            "ui.transcript.full_transcript_worker.f",
            "ui.full_transcript_screen.f",
            "core.session.command_replay_store.f",
            "ui.render_engine.assistant_wrap.f",
            "core.shared.text_utils.IncrementalTerminalSafeEncoder.f",
            "core.tooling.command_output_content.CanonicalOutput.f",
        ]
        tc = self._make_toolchain(
            opt_body="""import pathlib, sys
if "-o" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_bytes(b"BC\\xc0\\xde" + out.name.encode())
""",
            profdata_body="""import pathlib, sys
if sys.argv[1] == "merge" and "--text" in sys.argv:
    out = pathlib.Path(sys.argv[sys.argv.index("-o") + 1])
    out.write_text(":ir\\n\\nhot_a\\n# Func Hash:\\n1\\n# Num Counters:\\n1\\n# Counter Values:\\n1000\\n\\n")
elif sys.argv[1] == "merge" and "--binary" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"prof-renamed")
elif sys.argv[1] == "show":
    print("Total functions: 1\\nTotal count: 1000")
""",
            ir_cold_body=f"""import json, pathlib, sys
state_path = pathlib.Path({str(state_file)!r})
keep_fns = {keep_fixture_fns!r}
cmd = next(a for a in sys.argv[1:] if a in ("inspect", "mark-cold", "rename-profile"))
if cmd == "mark-cold":
    fn_file = pathlib.Path(sys.argv[sys.argv.index("--functions") + 1])
    marked = [l.strip() for l in fn_file.read_text().splitlines() if l.strip()]
    state_path.write_text(json.dumps({{"marked": marked}}))
    pathlib.Path(sys.argv[-1]).write_bytes(b"BC\\xc0\\xde" + b"marked")
    print(json.dumps({{"marked": len(marked)}}))
elif cmd == "rename-profile":
    pathlib.Path(sys.argv[-1]).write_text(":ir\\n")
    print(json.dumps({{"kept": 1, "renamed": 1}}))
elif cmd == "inspect":
    bc = sys.argv[-1]
    if "cold-pre-minsize" in bc and pathlib.Path(bc).name.startswith("candidate"):
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["listActionableCatalog", "cold_other"],
            "cold": ["listActionableCatalog", "cold_other"],
            "all_defined": ["hot_a", "start_a", "ff_excluded_caller", "listActionableCatalog", "cold_other"] + keep_fns,
            "callees": {{
                "hot_a": [],
                "start_a": [],
                "ff_excluded_caller": ["listActionableCatalog"],
                "listActionableCatalog": [],
                "cold_other": [],
            }},
            "insns": {{"hot_a": 50, "start_a": 50, "ff_excluded_caller": 120, "listActionableCatalog": 200, "cold_other": 200}},
        }}
    elif "cold-pre-minsize" in bc and "after-prep" in bc:
        payload = {{
            "hot": [],
            "optsize": [],
            "minsize": [],
            "cold": [],
            "all_defined": ["hot_a", "start_a", "ff_excluded_caller", "listActionableCatalog", "cold_other"] + keep_fns,
            "callees": {{
                "hot_a": [],
                "start_a": [],
                "ff_excluded_caller": ["listActionableCatalog"],
                "listActionableCatalog": [],
                "cold_other": ["listActionableCatalog"],
            }},
            "insns": {{"hot_a": 50, "start_a": 50, "ff_excluded_caller": 120, "listActionableCatalog": 200, "cold_other": 200}},
        }}
    else:
        payload = {{
            "hot": ["hot_a"],
            "optsize": ["start_a"],
            "minsize": ["cold_other"],
            "cold": ["cold_other"],
            "all_defined": ["hot_a", "start_a", "ff_excluded_caller", "cold_other"] + keep_fns,
            "callees": {{"hot_a": [], "start_a": [], "ff_excluded_caller": [], "cold_other": []}},
            "insns": {{"hot_a": 50, "start_a": 50, "ff_excluded_caller": 120, "cold_other": 200}},
        }}
    out = pathlib.Path(sys.argv[sys.argv.index("--output") + 1])
    out.write_text(json.dumps(payload))
    print(json.dumps({{"hot": len(payload["hot"])}}))
""",
        )
        self.paths.profile_use_base_bitcode.write_bytes(b"BC\xc0\xdebase")
        seed = self.paths.bitcode
        seed.parent.mkdir(parents=True, exist_ok=True)
        seed.write_bytes(b"BC\xc0\xdeseed")
        prof = self.paths.merged_profile
        prof.parent.mkdir(parents=True, exist_ok=True)
        prof.write_bytes(b"prof")
        cold_exclude = self.root / "cold-rodata-exclude.txt"
        cold_exclude.write_text("ff_excluded_caller\n")

        hot = pipeline._refine_cold_pre_minsize(
            tc,
            self.paths,
            seed_input=seed,
            profile=prof,
            opt_size_functions=None,
            no_outline_functions=None,
            no_merge_functions=None,
            cold_rodata_exclude_functions=cold_exclude,
        )
        self.assertEqual(("hot_a",), hot)
        summary = json.loads((self.paths.logs / "cold-pre-minsize.json").read_text())
        self.assertTrue(summary["applied"])
        self.assertFalse(summary["fallback"])
        self.assertEqual(["listActionableCatalog"], summary["newly_exposed_rodata_excluded"])

    def test_probe_hot_function_names_filters_by_peak_count(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        listing = "\n".join(
            [
                "Counters:",
                "  fx;ui.render_engine.terminal_diff.flushFrame:",
                "    Hash: 0x1",
                "    Counters: 2",
                "    Function count: 120",
                "    Block counts: [67200, 10]",
                "  fx;main.App.loopCollectFacts:",
                "    Hash: 0x2",
                "    Counters: 2",
                "    Function count: 800",
                "    Block counts: [800, 0]",
                "  fx;core.workspace.file_index.findWorstSlot:",
                "    Hash: 0x3",
                "    Counters: 1",
                "    Function count: 0",
                "    Block counts: [0]",
            ]
        )
        self.assertEqual(
            mod.probe_hot_function_names(listing, min_count=1000),
            {"ui.render_engine.terminal_diff.flushFrame"},
        )

    def test_apply_warning_round_update_caps_soft_pinned_at_two_hops_while_pinned_expands(
        self,
    ) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        callees = {
            "soft_root": ["h1"],
            "h1": ["h2"],
            "h2": ["h3"],
            "h3": ["h4_cold"],
            "h4_cold": [],
            "pin_root": ["p1"],
            "p1": ["p2"],
            "p2": ["p3"],
            "p3": ["p4_cold"],
            "p4_cold": [],
        }
        insns = {name: 200 for name in callees}
        cold_mark = {"h4_cold", "p4_cold"}
        pinned = {"pin_root"}
        soft = {"soft_root"}
        force_cold: set[str] = set()

        mod.apply_warning_round_update(
            {"soft_root", "pin_root"},
            attempt=4,
            cold_mark=cold_mark,
            pinned_unmarked=pinned,
            force_cold_warned=force_cold,
            hot_or_startup=set(),
            k_roots=set(),
            prep_callees=callees,
            prep_insns=insns,
            soft_pinned=soft,
        )
        # soft_pinned stops at 2 hops (cannot reach h4_cold) and falls back to force-cold
        self.assertNotIn("soft_root", soft)
        self.assertIn("soft_root", force_cold)
        self.assertIn("h4_cold", cold_mark)
        # pinned_unmarked expands past 2 hops to clear p4_cold
        self.assertIn("pin_root", pinned)
        self.assertNotIn("p4_cold", cold_mark)

    def test_select_hot_diff_ancestor_prefers_prep_caller_and_skips_large_unrelated_siblings(
        self,
    ) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        # Two hot_called_extra functions: `direct_fn` has a direct cold callee, while
        # `anc_fn` has no direct cold callers/callees and must use the ancestor fallback.
        # In prep, `anc_fn` is called by `helper` (which has small cold sibling `small_cold`
        # and huge cold sibling `huge_cold`); in cand, `helper` was inlined into `main_root`
        # (which calls unrelated `huge_launcher`). The ancestor fallback must run per-fn
        # (not skipped because of `direct_fn`), prefer `prep_callers_of` (`helper`), and
        # pick only `small_cold` rather than dragging in `huge_cold` or `huge_launcher`.
        prep_callees = {
            "main_root": ["helper", "huge_launcher"],
            "helper": ["anc_fn", "small_cold", "huge_cold"],
            "anc_fn": [],
            "small_cold": [],
            "huge_cold": ["deep_cold"],
            "huge_launcher": ["launcher_child"],
            "deep_cold": [],
            "launcher_child": [],
            "direct_fn": ["direct_cold"],
            "direct_cold": [],
        }
        prep_insns = {
            "main_root": 500,
            "helper": 300,
            "anc_fn": 10,
            "small_cold": 80,
            "huge_cold": 2200,
            "huge_launcher": 2187,
            "deep_cold": 50,
            "launcher_child": 50,
            "direct_fn": 30,
            "direct_cold": 40,
        }
        unmarkable = {
            "small_cold",
            "huge_cold",
            "huge_launcher",
            "deep_cold",
            "launcher_child",
            "direct_cold",
        }
        targets = mod.select_hot_diff_unmark_targets(
            missing_hot=[],
            extra_hot=["direct_fn", "anc_fn"],
            hot_or_startup={"main_root"},
            protected=set(),
            cand_callers_of={"direct_fn": {"main_root"}, "anc_fn": {"main_root"}},
            prep_callers_of=mod.invert_call_graph(prep_callees),
            prep_callees=prep_callees,
            prep_insns=prep_insns,
            unmarkable_cold=unmarkable,
            callee_hops=2,
        )
        self.assertEqual(targets, {"direct_cold", "small_cold"})

    def test_large_hot_diff_target_stays_unpinned_and_snaps_cold_on_warning(
        self,
    ) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        # A huge cold function (> MAX_HOT_DIFF_PIN_INSNS) unmarked during a hot-set
        # diff is kept out of both pinned_unmarked and soft_pinned so that if it
        # triggers a hash warning on the next round, it snaps straight back to
        # force_cold_warned instead of unwinding its cold subtree across rounds.
        callees = {
            "huge_gateway": ["h1"],
            "h1": ["h2"],
            "h2": ["h3"],
            "h3": ["h4_cert"],
            "h4_cert": [],
        }
        insns = {"huge_gateway": mod.MAX_HOT_DIFF_PIN_INSNS + 500, "h1": 300, "h2": 300, "h3": 300, "h4_cert": 10}
        cold_mark = {"h1", "h2", "h3", "h4_cert"}
        pinned: set[str] = set()
        soft: set[str] = set()
        force_cold: set[str] = set()
        mod.apply_warning_round_update(
            {"huge_gateway"},
            attempt=5,
            cold_mark=cold_mark,
            pinned_unmarked=pinned,
            force_cold_warned=force_cold,
            hot_or_startup=set(),
            k_roots=set(),
            prep_callees=callees,
            prep_insns=insns,
            soft_pinned=soft,
        )
        self.assertIn("huge_gateway", force_cold)
        self.assertIn("huge_gateway", cold_mark)
        self.assertEqual(cold_mark, {"huge_gateway", "h1", "h2", "h3", "h4_cert"})

    def test_return_path_warning_fast_reject_stays_linear_on_adversarial_line(self) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod
        from scripts.pgso.pipeline import check_profile_use_stderr

        adversarial = "warning: fx.bc: " + ("Profile in foo " * 4000) + "\n"
        self.assertEqual(mod.extract_return_path_warning_functions(adversarial), set())
        with self.assertRaisesRegex(PgsoError, "unexpected stderr"):
            check_profile_use_stderr(adversarial)

    def test_select_force_cold_reclaim_targets_reclaims_locked_callees_and_promotes_monotonically(
        self,
    ) -> None:
        from scripts.pgso import ir_cold_pre_minsize as mod

        callees = {
            "cold_caller": ["hot_secret_scan"],
            "hot_secret_scan": ["locked_match_1", "mid_helper"],
            "mid_helper": ["locked_match_2"],
            "locked_match_1": ["tiny_leaf"],
            "locked_match_2": [],
            "tiny_leaf": [],
            "unrelated_locked": [],
        }
        insns = {k: 100 for k in callees}
        cold_mark = {"cold_caller", "locked_match_1", "locked_match_2", "tiny_leaf", "unrelated_locked"}
        force_cold = {"locked_match_1", "locked_match_2", "unrelated_locked"}
        hot_cone: set[str] = set()

        reclaimed, covered = mod.select_force_cold_reclaim_targets(
            ["hot_secret_scan"],
            prep_callees=callees,
            prep_insns=insns,
            cold_mark=cold_mark,
            force_cold_warned=force_cold,
            callee_hops=3,
        )
        self.assertEqual(reclaimed, {"locked_match_1", "locked_match_2"})
        self.assertEqual(covered, {"hot_secret_scan"})
        self.assertNotIn("cold_caller", reclaimed)
        self.assertNotIn("unrelated_locked", reclaimed)

        # Promote reclaimed callees monotonically out of force_cold into hot_cone_pinned.
        force_cold -= reclaimed
        hot_cone |= reclaimed
        cold_mark -= reclaimed

        # If a reclaimed callee warns on the next round, it expands to its own callee
        # instead of snapping back into force_cold_warned.
        mod.apply_warning_round_update(
            {"locked_match_1"},
            attempt=6,
            cold_mark=cold_mark,
            pinned_unmarked=set(),
            force_cold_warned=force_cold,
            hot_or_startup={"hot_secret_scan"},
            k_roots={"hot_secret_scan"},
            prep_callees=callees,
            prep_insns=insns,
            hot_cone_pinned=hot_cone,
            soft_pinned=set(),
        )
        self.assertNotIn("locked_match_1", force_cold)
        self.assertNotIn("locked_match_1", cold_mark)
        self.assertNotIn("tiny_leaf", cold_mark)


if __name__ == "__main__":
    unittest.main()
