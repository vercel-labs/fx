from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

LLVM_BIN = pathlib.Path(os.environ.get("FX_PGSO_LLVM_BIN", "/opt/homebrew/opt/llvm@22/bin"))
LIBLLVM = (LLVM_BIN.parent / "lib" / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")).resolve()
REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
AVAILABLE = (
    (LLVM_BIN / "llvm-as").is_file()
    and (LLVM_BIN / "llvm-dis").is_file()
    and (LLVM_BIN / "opt").is_file()
    and (LLVM_BIN / "llc").is_file()
    and LIBLLVM.is_file()
)

TARGET = (
    'target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"\n'
    'target triple = "aarch64-apple-macosx15.0.0-unknown"\n'
)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class InsertLifetimeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="fx-pgso-ir-lifetime-")
        self.root = pathlib.Path(self.temporary_directory.name)

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def assemble(self, ir: str, name: str = "input") -> pathlib.Path:
        ll = self.root / f"{name}.ll"
        bc = self.root / f"{name}.bc"
        ll.write_text(TARGET + ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll), "-o", str(bc)], check=True)
        return bc

    def run_cli(
        self,
        source: pathlib.Path,
        extra_args: tuple[str, ...] = (),
        output_name: str = "output.bc",
        libllvm: pathlib.Path = LIBLLVM,
    ) -> tuple[subprocess.CompletedProcess[str], pathlib.Path]:
        output = self.root / output_name
        result = subprocess.run(
            [
                sys.executable,
                "-m",
                "scripts.pgso.ir_lifetime",
                "--libllvm",
                str(libllvm),
                *extra_args,
                str(source),
                str(output),
            ],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        return result, output

    def transform(
        self,
        ir: str,
        extra_args: tuple[str, ...] = (),
        name: str = "input",
    ) -> tuple[dict, str, pathlib.Path, pathlib.Path]:
        source = self.assemble(ir, name=name)
        result, output = self.run_cli(source, extra_args=extra_args, output_name=f"{name}.out.bc")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(output)], check=True)
        dis = subprocess.check_output([str(LLVM_BIN / "llvm-dis"), str(output), "-o", "-"], text=True)
        return summary, dis, source, output

    # --- Positive cases ---

    def test_two_allocas_different_blocks(self) -> None:
        summary, dis, _, _ = self.transform(
            """
            declare void @use(ptr captures(none))
            define void @f(i1 %c) minsize {
            entry:
              %a = alloca [128 x i8], align 16
              %b = alloca [128 x i8], align 16
              br i1 %c, label %bb1, label %bb2
            bb1:
              call void @use(ptr %a)
              br label %exit
            bb2:
              call void @use(ptr %b)
              br label %exit
            exit:
              ret void
            }
            """
        )
        self.assertEqual(
            {
                "pass": "insert-lifetime",
                "functions_updated": 1,
                "allocas_annotated": 2,
                "bytes_annotated": 256,
            },
            summary,
        )
        self.assertIn("declare void @llvm.lifetime.start.p0(ptr captures(none))", dis)
        self.assertIn("declare void @llvm.lifetime.end.p0(ptr captures(none))", dis)
        self.assertRegex(
            dis,
            r"bb1:[^\n]*\n"
            r"  call void @llvm\.lifetime\.start\.p0\(ptr %a\)\n"
            r"  call void @use\(ptr %a\)\n"
            r"  call void @llvm\.lifetime\.end\.p0\(ptr %a\)\n",
        )
        self.assertRegex(
            dis,
            r"bb2:[^\n]*\n"
            r"  call void @llvm\.lifetime\.start\.p0\(ptr %b\)\n"
            r"  call void @use\(ptr %b\)\n"
            r"  call void @llvm\.lifetime\.end\.p0\(ptr %b\)\n",
        )

    def test_two_sequential_allocas_same_block_forward_and_reverse_decl_order(self) -> None:
        for decls, name in (
            ("%a = alloca [128 x i8], align 16\n  %b = alloca [128 x i8], align 16", "fwd"),
            ("%b = alloca [128 x i8], align 16\n  %a = alloca [128 x i8], align 16", "rev"),
        ):
            with self.subTest(name=name):
                summary, dis, _, _ = self.transform(
                    f"""
                    declare void @use(ptr captures(none))
                    define void @f() minsize {{
                    entry:
                      {decls}
                      br label %body
                    body:
                      call void @use(ptr %a)
                      call void @use(ptr %b)
                      ret void
                    }}
                    """,
                    name=name,
                )
                self.assertEqual(2, summary["allocas_annotated"])
                self.assertEqual(256, summary["bytes_annotated"])
                end_a = dis.index("call void @llvm.lifetime.end.p0(ptr %a)")
                start_b = dis.index("call void @llvm.lifetime.start.p0(ptr %b)")
                self.assertLess(end_a, start_b, dis)

    def test_overlapping_allocas_in_same_instruction(self) -> None:
        summary, dis, _, _ = self.transform(
            """
            declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
            define void @f() minsize {
            entry:
              %a = alloca [128 x i8], align 16
              %b = alloca [128 x i8], align 16
              br label %body
            body:
              call void @llvm.memcpy.p0.p0.i64(ptr %b, ptr %a, i64 128, i1 false)
              ret void
            }
            """
        )
        self.assertEqual(2, summary["allocas_annotated"])
        start_a = dis.index("call void @llvm.lifetime.start.p0(ptr %a)")
        start_b = dis.index("call void @llvm.lifetime.start.p0(ptr %b)")
        cpy = dis.index("call void @llvm.memcpy.p0.p0.i64")
        end_a = dis.index("call void @llvm.lifetime.end.p0(ptr %a)")
        end_b = dis.index("call void @llvm.lifetime.end.p0(ptr %b)")
        self.assertLess(max(start_a, start_b), cpy)
        self.assertLess(cpy, min(end_a, end_b))

    def test_memcpy_memmove_memset_and_inline_variants(self) -> None:
        summary, dis, _, _ = self.transform(
            """
            declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
            declare void @llvm.memcpy.inline.p0.p0.i32(ptr, ptr, i32, i1)
            declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)
            declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
            declare void @llvm.memset.inline.p0.i64(ptr, i8, i64, i1)
            define void @f(ptr %ext) minsize {
            entry:
              %a = alloca [64 x i8], align 1
              %b = alloca [64 x i8], align 1
              %c = alloca [64 x i8], align 1
              %d = alloca [64 x i8], align 1
              %e = alloca [64 x i8], align 1
              call void @llvm.memset.p0.i64(ptr %a, i8 0, i64 64, i1 false)
              call void @llvm.memcpy.p0.p0.i64(ptr %b, ptr %ext, i64 64, i1 false)
              call void @llvm.memmove.p0.p0.i64(ptr %c, ptr %ext, i64 64, i1 false)
              call void @llvm.memset.inline.p0.i64(ptr %d, i8 1, i64 64, i1 false)
              call void @llvm.memcpy.inline.p0.p0.i32(ptr %e, ptr %ext, i32 64, i1 false)
              ret void
            }
            """
        )
        self.assertEqual(5, summary["allocas_annotated"])
        self.assertEqual(320, summary["bytes_annotated"])
        self.assertEqual(5, dis.count("call void @llvm.lifetime.start.p0"))
        self.assertEqual(5, dis.count("call void @llvm.lifetime.end.p0"))

    def test_entry_block_places_start_after_all_allocas(self) -> None:
        summary, dis, _, _ = self.transform(
            """
            declare void @use(ptr captures(none))
            define void @f() minsize {
            entry:
              %a = alloca [128 x i8], align 16
              %small = alloca i32, align 4
              %b = alloca [64 x i8], align 16
              store i32 42, ptr %small
              call void @use(ptr %a)
              call void @use(ptr %b)
              ret void
            }
            """
        )
        self.assertEqual(2, summary["allocas_annotated"])
        self.assertEqual(192, summary["bytes_annotated"])
        last_alloca = dis.index("%b = alloca")
        first_start = dis.index("call void @llvm.lifetime.start.p0")
        self.assertGreater(first_start, last_alloca, dis)
        self.assertLess(
            dis.index("call void @llvm.lifetime.end.p0(ptr %a)"),
            dis.index("call void @llvm.lifetime.start.p0(ptr %b)"),
        )

    def test_derived_gep_in_dominating_block_and_chain_and_addrspacecast(self) -> None:
        summary, dis, _, _ = self.transform(
            """
            define i8 @f(i1 %c, i8 %v) minsize {
            entry:
              %a = alloca [128 x i8], align 16
              %p = getelementptr inbounds i8, ptr %a, i64 16
              br i1 %c, label %bb1, label %bb2
            bb1:
              %q = getelementptr inbounds i8, ptr %p, i64 4
              %as1 = addrspacecast ptr %q to ptr addrspace(1)
              store i8 %v, ptr addrspace(1) %as1
              %r = load i8, ptr %p
              ret i8 %r
            bb2:
              ret i8 0
            }
            """
        )
        self.assertEqual(1, summary["allocas_annotated"])
        self.assertEqual(128, summary["bytes_annotated"])
        self.assertIn(
            "  call void @llvm.lifetime.start.p0(ptr %a)\n"
            "  store i8 %v, ptr addrspace(1) %as1, align 1\n"
            "  %r = load i8, ptr %p, align 1\n"
            "  call void @llvm.lifetime.end.p0(ptr %a)\n",
            dis,
        )

    def test_array_alloca_constant_count_and_min_bytes_boundary(self) -> None:
        summary, _, _, _ = self.transform(
            """
            declare void @use(ptr captures(none))
            define void @f() minsize {
            entry:
              %ok_arr = alloca i64, i32 8, align 8
              %ok_64 = alloca [64 x i8], align 1
              %skip_63 = alloca [63 x i8], align 1
              %skip_32 = alloca [32 x i8], align 1
              call void @use(ptr %ok_arr)
              call void @use(ptr %ok_64)
              call void @use(ptr %skip_63)
              call void @use(ptr %skip_32)
              ret void
            }
            """
        )
        self.assertEqual(2, summary["allocas_annotated"])
        self.assertEqual(128, summary["bytes_annotated"])

        summary32, _, _, _ = self.transform(
            """
            declare void @use(ptr captures(none))
            define void @f() minsize {
            entry:
              %ok_32 = alloca [32 x i8], align 1
              %skip_31 = alloca [31 x i8], align 1
              call void @use(ptr %ok_32)
              call void @use(ptr %skip_31)
              ret void
            }
            """,
            extra_args=("--min-bytes", "32"),
            name="min32",
        )
        self.assertEqual(1, summary32["allocas_annotated"])
        self.assertEqual(32, summary32["bytes_annotated"])

    def test_captures_none_callee_callsite_legacy_nocapture_and_indirect(self) -> None:
        summary, _, _, _ = self.transform(
            """
            declare void @callee_none(ptr captures(none))
            declare void @callee_legacy(ptr nocapture)
            declare void @callee_plain(ptr)
            define void @f(ptr %fp) minsize {
            entry:
              %a = alloca [64 x i8], align 8
              %b = alloca [64 x i8], align 8
              %c = alloca [64 x i8], align 8
              %d = alloca [64 x i8], align 8
              call void @callee_none(ptr %a)
              call void @callee_legacy(ptr %b)
              call void @callee_plain(ptr captures(none) %c)
              call void %fp(ptr captures(none) %d)
              ret void
            }
            """
        )
        self.assertEqual(4, summary["allocas_annotated"])
        self.assertEqual(256, summary["bytes_annotated"])

    def test_loops_with_full_overwrite_are_annotated(self) -> None:
        summary, _, _, _ = self.transform(
            """
            declare void @use(ptr captures(none))
            declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
            declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
            define void @f(i32 %n, ptr %src) minsize {
            entry:
              %a = alloca [128 x i8], align 16
              %b = alloca [128 x i8], align 16
              %c = alloca [128 x i8], align 16
              %d = alloca [128 x i8], align 16
              br label %loop
            loop:
              %i = phi i32 [ 0, %entry ], [ %next, %latch ]
              ; zero-offset GEP + ReleaseSafe 0xAA poison memset
              %a0 = getelementptr inbounds i8, ptr %a, i64 0
              call void @llvm.memset.p0.i64(ptr %a0, i8 -86, i64 128, i1 false)
              call void @use(ptr %a)
              ; full memset 0
              call void @llvm.memset.p0.i64(ptr %b, i8 0, i64 128, i1 false)
              call void @use(ptr %b)
              ; full memcpy from external src
              call void @llvm.memcpy.p0.p0.i64(ptr %c, ptr %src, i64 128, i1 false)
              call void @use(ptr %c)
              ; full padding-free array store
              store [128 x i8] zeroinitializer, ptr %d, align 16
              call void @use(ptr %d)
              br label %latch
            latch:
              %next = add i32 %i, 1
              %done = icmp eq i32 %next, %n
              br i1 %done, label %exit, label %loop
            exit:
              ret void
            }
            """
        )
        self.assertEqual(4, summary["allocas_annotated"])
        self.assertEqual(512, summary["bytes_annotated"])

    def test_self_loop_with_full_overwrite(self) -> None:
        summary, _, _, _ = self.transform(
            """
            declare void @use(ptr captures(none))
            declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
            define void @f(i32 %n) minsize {
            entry:
              %a = alloca [64 x i8], align 8
              br label %self
            self:
              %i = phi i32 [ 0, %entry ], [ %next, %self ]
              call void @llvm.memset.p0.i64(ptr %a, i8 0, i64 64, i1 false)
              call void @use(ptr %a)
              %next = add i32 %i, 1
              %done = icmp eq i32 %next, %n
              br i1 %done, label %exit, label %self
            exit:
              ret void
            }
            """
        )
        self.assertEqual(1, summary["allocas_annotated"])
        self.assertEqual(64, summary["bytes_annotated"])

    def test_minsize_default_vs_all_functions_and_idempotency(self) -> None:
        ir = """
        declare void @use(ptr captures(none))
        define void @hot() {
        entry:
          %a = alloca [128 x i8], align 16
          call void @use(ptr %a)
          ret void
        }
        define void @cold() minsize {
        entry:
          %b = alloca [128 x i8], align 16
          call void @use(ptr %b)
          ret void
        }
        """
        s_def, dis_def, _, out_bc = self.transform(ir, name="def")
        self.assertEqual(1, s_def["functions_updated"])
        self.assertEqual(1, s_def["allocas_annotated"])
        self.assertEqual(128, s_def["bytes_annotated"])
        self.assertEqual(1, dis_def.count("call void @llvm.lifetime.start.p0"))

        # Second run is a byte-identical no-op.
        r2, out2 = self.run_cli(out_bc, output_name="def.second.bc")
        self.assertEqual(0, r2.returncode, r2.stderr)
        self.assertEqual(0, json.loads(r2.stdout)["allocas_annotated"])
        self.assertEqual(out_bc.read_bytes(), out2.read_bytes())

        # --all-functions picks up @hot as well.
        s_all, _, _, _ = self.transform(ir, extra_args=("--all-functions",), name="all")
        self.assertEqual(2, s_all["functions_updated"])
        self.assertEqual(2, s_all["allocas_annotated"])
        self.assertEqual(256, s_all["bytes_annotated"])

    def test_unchanged_module_adds_no_intrinsic_declarations(self) -> None:
        summary, dis, src, out = self.transform(
            """
            declare void @use(ptr captures(none))
            define void @f() minsize {
            entry:
              %small = alloca [16 x i8], align 1
              call void @use(ptr %small)
              ret void
            }
            """
        )
        self.assertEqual(0, summary["allocas_annotated"])
        self.assertNotIn("llvm.lifetime", dis)
        self.assertEqual(src.read_bytes(), out.read_bytes())

    def test_stack_slot_coloring_shrinks_frame_in_llc(self) -> None:
        ir = """
        declare void @use(ptr captures(none))
        define void @disjoint_blocks(i1 %c) minsize {
        entry:
          %a = alloca [256 x i8], align 16
          %b = alloca [256 x i8], align 16
          br i1 %c, label %bb1, label %bb2
        bb1:
          call void @use(ptr %a)
          br label %exit
        bb2:
          call void @use(ptr %b)
          br label %exit
        exit:
          ret void
        }
        define void @sequential_same_block() minsize {
        entry:
          %a = alloca [256 x i8], align 16
          %b = alloca [256 x i8], align 16
          call void @use(ptr %a)
          call void @use(ptr %b)
          ret void
        }
        """
        summary, _, src_bc, out_bc = self.transform(ir, name="ssc")
        self.assertEqual(2, summary["functions_updated"])
        self.assertEqual(4, summary["allocas_annotated"])
        self.assertEqual(1024, summary["bytes_annotated"])

        def frame_bytes(bc: pathlib.Path) -> dict[str, int]:
            asm = subprocess.check_output(
                [str(LLVM_BIN / "llc"), "-O=2", "-filetype=asm", str(bc), "-o", "-"],
                text=True,
            )
            frames: dict[str, int] = {}
            cur: str | None = None
            for line in asm.splitlines():
                if line.startswith(("_disjoint_blocks:", "_sequential_same_block:")):
                    cur = line.split(":", 1)[0]
                elif cur and cur not in frames:
                    m = re.search(r"\bsub\s+sp,\s*sp,\s*#(\d+)", line)
                    if m:
                        frames[cur] = int(m.group(1))
            return frames

        before = frame_bytes(src_bc)
        after = frame_bytes(out_bc)
        self.assertIn("_disjoint_blocks", before)
        self.assertIn("_disjoint_blocks", after)
        self.assertLess(after["_disjoint_blocks"], before["_disjoint_blocks"])
        self.assertIn("_sequential_same_block", before)
        self.assertIn("_sequential_same_block", after)
        self.assertLess(after["_sequential_same_block"], before["_sequential_same_block"])

    # --- Negative cases ---

    def _assert_not_annotated(self, ir: str, name: str, extra_args: tuple[str, ...] = ()) -> None:
        summary, _, _, _ = self.transform(ir, extra_args=extra_args, name=name)
        self.assertEqual(0, summary["allocas_annotated"], f"{name}: unexpectedly annotated {summary}")
        self.assertEqual(0, summary["functions_updated"], f"{name}: unexpectedly updated {summary}")

    def test_rejects_escapes(self) -> None:
        cases = {
            "store_value": """
                define void @f(ptr %out) minsize {
                  %a = alloca [128 x i8], align 8
                  store ptr %a, ptr %out
                  ret void
                }
            """,
            "store_self": """
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  store ptr %a, ptr %a
                  ret void
                }
            """,
            "store_derived_into_alloca": """
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %p = getelementptr inbounds i8, ptr %a, i64 8
                  store ptr %p, ptr %a
                  ret void
                }
            """,
            "phi": """
                declare void @use(ptr captures(none))
                define void @f(i1 %c, ptr %other) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br i1 %c, label %bb1, label %bb2
                bb1:
                  br label %merge
                bb2:
                  br label %merge
                merge:
                  %p = phi ptr [ %a, %bb1 ], [ %other, %bb2 ]
                  call void @use(ptr %p)
                  ret void
                }
            """,
            "select": """
                declare void @use(ptr captures(none))
                define void @f(i1 %c, ptr %other) minsize {
                  %a = alloca [128 x i8], align 8
                  %p = select i1 %c, ptr %a, ptr %other
                  call void @use(ptr %p)
                  ret void
                }
            """,
            "ptrtoint": """
                define i64 @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %x = ptrtoint ptr %a to i64
                  ret i64 %x
                }
            """,
            "ptrtoaddr": """
                define i64 @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %x = ptrtoaddr ptr %a to i64
                  ret i64 %x
                }
            """,
            "icmp": """
                define i1 @f(ptr %other) minsize {
                  %a = alloca [128 x i8], align 8
                  %c = icmp eq ptr %a, %other
                  ret i1 %c
                }
            """,
            "ret": """
                define ptr @f() minsize {
                  %a = alloca [128 x i8], align 8
                  ret ptr %a
                }
            """,
            "insertvalue": """
                define { ptr } @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %s = insertvalue { ptr } poison, ptr %a, 0
                  ret { ptr } %s
                }
            """,
            "insertelement": """
                define <2 x ptr> @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %v = insertelement <2 x ptr> poison, ptr %a, i32 0
                  ret <2 x ptr> %v
                }
            """,
            "cmpxchg": """
                define { i64, i1 } @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %r = cmpxchg ptr %a, i64 0, i64 1 seq_cst seq_cst
                  ret { i64, i1 } %r
                }
            """,
            "atomicrmw_ptr": """
                define i64 @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %r = atomicrmw add ptr %a, i64 1 seq_cst
                  ret i64 %r
                }
            """,
            "atomicrmw_val": """
                define ptr @f(ptr %slot) minsize {
                  %a = alloca [128 x i8], align 8
                  %r = atomicrmw xchg ptr %slot, ptr %a seq_cst
                  ret ptr %r
                }
            """,
            "inlineasm": """
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void asm sideeffect "", "r"(ptr %a)
                  ret void
                }
            """,
            "invoke": """
                declare i32 @__gxx_personality_v0(...)
                declare void @may_throw(ptr captures(none))
                define void @f() minsize personality ptr @__gxx_personality_v0 {
                entry:
                  %a = alloca [128 x i8], align 8
                  invoke void @may_throw(ptr %a) to label %ok unwind label %lp
                ok:
                  ret void
                lp:
                  %pad = landingpad { ptr, i32 } cleanup
                  resume { ptr, i32 } %pad
                }
            """,
            "freeze": """
                define i8 @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %fr = freeze ptr %a
                  %v = load i8, ptr %fr
                  ret i8 %v
                }
            """,
        }
        for name, ir in cases.items():
            with self.subTest(case=name):
                self._assert_not_annotated(ir, name)

    def test_rejects_capturing_calls_and_bundles_and_interposable(self) -> None:
        cases = {
            "unknown_call": """
                declare void @unknown(ptr)
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @unknown(ptr %a)
                  ret void
                }
            """,
            "captures_address": """
                declare void @g(ptr captures(address))
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @g(ptr %a)
                  ret void
                }
            """,
            "captures_address_is_null": """
                declare void @g(ptr captures(address_is_null))
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @g(ptr %a)
                  ret void
                }
            """,
            "captures_read_provenance": """
                declare void @g(ptr captures(read_provenance))
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @g(ptr %a)
                  ret void
                }
            """,
            "captures_ret_address": """
                declare void @g(ptr captures(ret: address))
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @g(ptr %a)
                  ret void
                }
            """,
            "indirect_no_attr": """
                define void @f(ptr %fp) minsize {
                  %a = alloca [128 x i8], align 8
                  call void %fp(ptr %a)
                  ret void
                }
            """,
            "second_arg_captures": """
                declare void @g(ptr captures(none), ptr)
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  %p = getelementptr inbounds i8, ptr %a, i64 4
                  call void @g(ptr %a, ptr %p)
                  ret void
                }
            """,
            "operand_bundle": """
                declare void @g(ptr captures(none))
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @g(ptr %a) [ "deopt"(ptr %a) ]
                  ret void
                }
            """,
            "weak_callee": """
                define weak void @w(ptr captures(none) %p) {
                  ret void
                }
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @w(ptr %a)
                  ret void
                }
            """,
            "linkonce_callee": """
                define linkonce void @lo(ptr captures(none) %p) {
                  ret void
                }
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  store i8 11, ptr %a, align 1
                  call void @lo(ptr %a)
                  ret void
                }
            """,
            "extern_weak_decl": """
                declare extern_weak void @ew(ptr captures(none) %p)
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void @ew(ptr %a)
                  ret void
                }
            """,
            "varargs_no_attr": """
                declare void @va(i32, ...)
                define void @f() minsize {
                  %a = alloca [128 x i8], align 8
                  call void (i32, ...) @va(i32 1, ptr %a)
                  ret void
                }
            """,
        }
        for name, ir in cases.items():
            with self.subTest(case=name):
                self._assert_not_annotated(ir, name)

    def test_rejects_multi_block_and_non_dominating_derived(self) -> None:
        self._assert_not_annotated(
            """
            define i8 @f(i8 %v) minsize {
            entry:
              %a = alloca [128 x i8], align 8
              br label %bb1
            bb1:
              store i8 %v, ptr %a
              br label %bb2
            bb2:
              %r = load i8, ptr %a
              ret i8 %r
            }
            """,
            "multi_block",
        )
        self._assert_not_annotated(
            """
            define void @f(i1 %c) minsize {
            entry:
              %a = alloca [128 x i8], align 8
              br i1 %c, label %bb1, label %bb2
            bb1:
              store i8 1, ptr %a
              ret void
            bb2:
              %dead_gep = getelementptr inbounds i8, ptr %a, i64 16
              ret void
            }
            """,
            "non_dominating_dead_gep",
        )

    def test_rejects_loops_without_full_overwrite(self) -> None:
        cases = {
            "self_loop_read_first": (
                """
                define i8 @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  %v = load i8, ptr %a
                  %v2 = add i8 %v, 1
                  store i8 %v2, ptr %a
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret i8 %v2
                }
                """,
                (),
            ),
            "cycle_partial_memset": (
                """
                declare void @use(ptr captures(none))
                declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
                define void @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  call void @llvm.memset.p0.i64(ptr %a, i8 0, i64 64, i1 false)
                  call void @use(ptr %a)
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret void
                }
                """,
                (),
            ),
            "cycle_nonzero_offset_memset": (
                """
                declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
                define void @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  %p = getelementptr i8, ptr %a, i64 8
                  call void @llvm.memset.p0.i64(ptr %p, i8 0, i64 128, i1 false)
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret void
                }
                """,
                (),
            ),
            "cycle_memcpy_from_self": (
                """
                declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
                define void @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  call void @llvm.memcpy.p0.p0.i64(ptr %a, ptr %a, i64 128, i1 false)
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret void
                }
                """,
                (),
            ),
            "cycle_padded_struct_store": (
                """
                define void @f(i32 %n, { i8, i64 } %s) minsize {
                entry:
                  %a = alloca { i8, i64 }, align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  store { i8, i64 } %s, ptr %a, align 8
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret void
                }
                """,
                ("--min-bytes", "16"),
            ),
            "cycle_call_first": (
                """
                declare void @init(ptr captures(none))
                define void @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  call void @init(ptr %a)
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret void
                }
                """,
                (),
            ),
            "cycle_volatile_memset": (
                """
                declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
                define void @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %self
                self:
                  %i = phi i32 [ 0, %entry ], [ %next, %self ]
                  call void @llvm.memset.p0.i64(ptr %a, i8 0, i64 128, i1 true)
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %self
                exit:
                  ret void
                }
                """,
                (),
            ),
            "two_block_cycle_read_first": (
                """
                define i8 @f(i32 %n) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  br label %hdr
                hdr:
                  %i = phi i32 [ 0, %entry ], [ %next, %latch ]
                  %v = load i8, ptr %a
                  br label %latch
                latch:
                  %next = add i32 %i, 1
                  %done = icmp eq i32 %next, %n
                  br i1 %done, label %exit, label %hdr
                exit:
                  ret i8 %v
                }
                """,
                (),
            ),
        }
        for name, (ir, extra) in cases.items():
            with self.subTest(case=name):
                self._assert_not_annotated(ir, name, extra_args=extra)

    def test_rejects_existing_lifetime_and_invariant(self) -> None:
        self._assert_not_annotated(
            """
            declare void @use(ptr captures(none))
            declare void @llvm.lifetime.start.p0(ptr captures(none))
            declare void @llvm.lifetime.end.p0(ptr captures(none))
            define void @f() minsize {
            entry:
              %a = alloca [128 x i8], align 8
              call void @llvm.lifetime.start.p0(ptr %a)
              call void @use(ptr %a)
              call void @llvm.lifetime.end.p0(ptr %a)
              ret void
            }
            """,
            "existing_lifetime",
        )
        self._assert_not_annotated(
            """
            declare void @use(ptr captures(none))
            declare ptr @llvm.invariant.start.p0(i64 immarg, ptr captures(none))
            define void @f() minsize {
            entry:
              %a = alloca [128 x i8], align 8
              %tok = call ptr @llvm.invariant.start.p0(i64 128, ptr %a)
              call void @use(ptr %a)
              ret void
            }
            """,
            "existing_invariant",
        )

    def test_rejects_dynamic_zero_non_entry_inalloca_and_interleaved_alloca(self) -> None:
        cases = {
            "dynamic_count": (
                """
                declare void @use(ptr captures(none))
                define void @f(i32 %n) minsize {
                  %a = alloca i8, i32 %n, align 8
                  call void @use(ptr %a)
                  ret void
                }
                """,
                (),
            ),
            "zero_size": (
                """
                declare void @use(ptr captures(none))
                define void @f() minsize {
                  %a = alloca [0 x i8], align 8
                  call void @use(ptr %a)
                  ret void
                }
                """,
                ("--min-bytes", "0"),
            ),
            "non_entry_alloca": (
                """
                declare void @use(ptr captures(none))
                define void @f(i1 %c) minsize {
                entry:
                  br i1 %c, label %bb1, label %bb2
                bb1:
                  %a = alloca [128 x i8], align 8
                  call void @use(ptr %a)
                  ret void
                bb2:
                  ret void
                }
                """,
                (),
            ),
            "inalloca": (
                """
                declare void @use(ptr captures(none))
                define void @f() minsize {
                  %a = alloca inalloca [128 x i8], align 8
                  call void @use(ptr %a)
                  ret void
                }
                """,
                (),
            ),
            "interleaved_entry_alloca_before_later_alloca": (
                """
                declare void @use(ptr captures(none))
                define void @f() minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  call void @use(ptr %a)
                  %b = alloca i32, align 4
                  store i32 1, ptr %b
                  ret void
                }
                """,
                (),
            ),
        }
        for name, (ir, extra) in cases.items():
            with self.subTest(case=name):
                self._assert_not_annotated(ir, name, extra_args=extra)

    def test_rejects_naked_returns_twice_unreachable_and_unused(self) -> None:
        cases = {
            "returns_twice": """
                declare i32 @setjmp(ptr) returns_twice
                declare void @use(ptr captures(none))
                define void @f(ptr %jb) minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  %r = call i32 @setjmp(ptr %jb)
                  call void @use(ptr %a)
                  ret void
                }
            """,
            "unreachable_block": """
                declare void @use(ptr captures(none))
                define void @f() minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  ret void
                dead:
                  call void @use(ptr %a)
                  ret void
                }
            """,
            "unused_alloca": """
                define void @f() minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  %p = getelementptr inbounds i8, ptr %a, i64 4
                  ret void
                }
            """,
            "nonzero_addrspace_alloca": """
                define void @f() minsize {
                entry:
                  %a = alloca [128 x i8], align 8, addrspace(5)
                  store i8 1, ptr addrspace(5) %a
                  ret void
                }
            """,
            "naked_fn": """
                define void @f() naked minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  store i8 1, ptr %a
                  ret void
                }
            """,
            "presplitcoroutine_fn": """
                define void @f() presplitcoroutine minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  store i8 1, ptr %a
                  ret void
                }
            """,
            "invoke_returns_twice_callee": """
                declare i32 @__gxx_personality_v0(...)
                declare i32 @my_setjmp(ptr) returns_twice
                declare void @use(ptr captures(none))
                define void @f(ptr %jb) minsize personality ptr @__gxx_personality_v0 {
                entry:
                  %a = alloca [128 x i8], align 8
                  %r = invoke i32 @my_setjmp(ptr %jb)
                          to label %cont unwind label %lpad
                cont:
                  call void @use(ptr %a)
                  ret void
                lpad:
                  %lp = landingpad { ptr, i32 } cleanup
                  resume { ptr, i32 } %lp
                }
            """,
            "invoke_returns_twice_callsite": """
                declare i32 @__gxx_personality_v0(...)
                declare i32 @my_setjmp(ptr)
                declare void @use(ptr captures(none))
                define void @f(ptr %jb) minsize personality ptr @__gxx_personality_v0 {
                entry:
                  %a = alloca [128 x i8], align 8
                  %r = invoke i32 @my_setjmp(ptr %jb) #0
                          to label %cont unwind label %lpad
                cont:
                  call void @use(ptr %a)
                  ret void
                lpad:
                  %lp = landingpad { ptr, i32 } cleanup
                  resume { ptr, i32 } %lp
                }
                attributes #0 = { returns_twice }
            """,
            "callbr_returns_twice_callsite": """
                declare void @use(ptr captures(none))
                define void @f() minsize {
                entry:
                  %a = alloca [128 x i8], align 8
                  callbr void asm "", "!i"() #0
                          to label %cont [label %alt]
                cont:
                  call void @use(ptr %a)
                  ret void
                alt:
                  ret void
                }
                attributes #0 = { returns_twice }
            """,
        }
        for name, ir in cases.items():
            with self.subTest(case=name):
                self._assert_not_annotated(ir, name)

    def test_interposable_linkages_and_odr_and_large_cfg(self) -> None:
        from scripts.pgso import ir_lifetime

        self.assertEqual(ir_lifetime.INTERPOSABLE_LINKAGES, frozenset((2, 5, 12, 14, 16)))

        odr_ir = """
            define linkonce_odr void @lo_odr(ptr captures(none) %p) {
              ret void
            }
            define weak_odr void @w_odr(ptr captures(none) %p) {
              ret void
            }
            define void @f() minsize {
            entry:
              %a = alloca [128 x i8], align 8
              %b = alloca [128 x i8], align 8
              call void @lo_odr(ptr %a)
              call void @w_odr(ptr %b)
              ret void
            }
        """
        summary, out_ir, _, _ = self.transform(odr_ir, name="odr_allowed")
        self.assertEqual(summary["allocas_annotated"], 2)
        self.assertIn("llvm.lifetime.start.p0", out_ir)

        # Two-alloca repro from review: %a passed to linkonce callee must never
        # receive lifetime markers, while independent %b may.
        repro_ir = """
            define linkonce void @sink(ptr captures(none) %p) {
              ret void
            }
            declare void @use(ptr captures(none))
            define void @f() minsize {
            entry:
              %a = alloca [128 x i8], align 8
              %b = alloca [128 x i8], align 8
              store i8 11, ptr %a, align 1
              call void @sink(ptr %a)
              store i8 99, ptr %b, align 1
              call void @use(ptr %b)
              ret void
            }
        """
        summary, out_ir, _, _ = self.transform(repro_ir, name="linkonce_two_alloca")
        self.assertEqual(summary["allocas_annotated"], 1)
        self.assertNotIn("lifetime.start.p0(ptr %a)", out_ir)
        self.assertNotIn("lifetime.end.p0(ptr %a)", out_ir)

        # Build a 400-diamond CFG to verify immediate dominators handle deep graphs fast.
        blocks = ["entry:", "  %a = alloca [128 x i8], align 8", "  br i1 %c, label %l0, label %r0"]
        for i in range(200):
            nxt = "done" if i == 199 else f"m{i}"
            blocks.append(f"l{i}:")
            blocks.append(f"  br label %{nxt}")
            blocks.append(f"r{i}:")
            blocks.append(f"  br label %{nxt}")
            if i == 100:
                blocks.append(f"m{i}:")
                blocks.append("  %p = getelementptr inbounds i8, ptr %a, i64 8")
                blocks.append(f"  br i1 %c, label %l{i + 1}, label %r{i + 1}")
            elif i < 199:
                blocks.append(f"m{i}:")
                blocks.append(f"  br i1 %c, label %l{i + 1}, label %r{i + 1}")
        blocks.extend([
            "done:",
            "  store i8 7, ptr %p, align 1",
            "  ret void",
        ])
        big_ir = "define void @big(i1 %c) minsize {\n" + "\n".join(blocks) + "\n}\n"
        summary, _, _, _ = self.transform(big_ir, name="big_diamond")
        self.assertEqual(summary["allocas_annotated"], 1)

    def test_cli_errors(self) -> None:
        src = self.assemble("define void @f() minsize { ret void }\n", name="ok")
        bad_min, _ = self.run_cli(src, extra_args=("--min-bytes", "-1"), output_name="bad_min.bc")
        self.assertEqual(1, bad_min.returncode)
        self.assertIn("--min-bytes must be non-negative", bad_min.stderr)

        missing, _ = self.run_cli(self.root / "nope.bc", output_name="missing.bc")
        self.assertEqual(1, missing.returncode)
        self.assertIn("ir_lifetime:", missing.stderr)

        garbage = self.root / "garbage.bc"
        garbage.write_bytes(b"not bitcode at all")
        bad_bc, _ = self.run_cli(garbage, output_name="bad_bc.bc")
        self.assertEqual(1, bad_bc.returncode)
        self.assertIn("could not parse bitcode", bad_bc.stderr)

        bad_lib, _ = self.run_cli(src, libllvm=self.root / "no-such-lib.dylib", output_name="bad_lib.bc")
        self.assertEqual(1, bad_lib.returncode)
        self.assertIn("could not load libLLVM", bad_lib.stderr)


if __name__ == "__main__":
    unittest.main()
