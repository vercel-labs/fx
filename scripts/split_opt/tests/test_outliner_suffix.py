from __future__ import annotations

import os
import pathlib
import platform
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts.split_opt import outliner_suffix


def _find_llvm_bin() -> pathlib.Path | None:
    """Locate LLVM 22 `llvm-mc` only in `FX_PGSO_TEST_LLVM_BIN`, Homebrew, or `PATH`.

    Never searches shared temp folders such as `/tmp`.
    """
    candidates: list[pathlib.Path] = []
    if env := os.environ.get("FX_PGSO_TEST_LLVM_BIN"):
        candidates.append(pathlib.Path(env))
    candidates.extend((
        pathlib.Path("/opt/homebrew/opt/llvm@22/bin"),
        pathlib.Path("/usr/local/opt/llvm@22/bin"),
    ))
    if found := shutil.which("llvm-mc"):
        candidates.append(pathlib.Path(found).parent)
    for root in candidates:
        if (root / "llvm-mc").is_file():
            return root
    return None


LLVM_BIN = _find_llvm_bin()


class OutlinerSuffixUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_rejects_interior_label_cond_branch_literal_load_unknown_op_cfi_prolog_and_loh(self) -> None:
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_11
\tbl _OUTLINED_FUNCTION_21
\tbl _OUTLINED_FUNCTION_31
\tbl _OUTLINED_FUNCTION_41
\tbl _OUTLINED_FUNCTION_51
\tbl _OUTLINED_FUNCTION_61
\tbl _OUTLINED_FUNCTION_71
\tbl _OUTLINED_FUNCTION_81
\tbl _OUTLINED_FUNCTION_91
\tbl _OUTLINED_FUNCTION_PROLOG_x19x20
\tadrp x8, _OUTLINED_FUNCTION_81@PAGE
\tret
_OUTLINED_FUNCTION_10:
\tmov x0, #1
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_11:
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_20:
\tmov x0, #9
LBB0_1:
\tadd x3, x3, #4
\tmov w4, #5
\tret
_OUTLINED_FUNCTION_21:
\tadd x3, x3, #4
\tmov w4, #5
\tret
_OUTLINED_FUNCTION_30:
\tcbz x0, LBB1_1
\tadd x5, x5, #6
\tmov w6, #7
\tret
LBB1_1:
\tret
_OUTLINED_FUNCTION_31:
\tadd x5, x5, #6
\tmov w6, #7
\tret
_OUTLINED_FUNCTION_40:
\tmov x0, #11
\tldr x7, LCPI0_0
\tret
_OUTLINED_FUNCTION_41:
\tldr x7, LCPI0_0
\tret
_OUTLINED_FUNCTION_50:
\tmov x0, #12
\tunknown_fake_op x1, x2
\tmov w2, #9
\tret
_OUTLINED_FUNCTION_51:
\tunknown_fake_op x1, x2
\tmov w2, #9
\tret
_OUTLINED_FUNCTION_60:
\t.cfi_startproc
\tstp x29, x30, [sp, #-16]!
\t.cfi_def_cfa_offset 16
\tadd x8, x8, #8
\tmov w9, #10
\tret
\t.cfi_endproc
_OUTLINED_FUNCTION_61:
\tadd x8, x8, #8
\tmov w9, #10
\tret
_OUTLINED_FUNCTION_70:
\tmov x0, #13
Lloh0:
\tadrp x10, _g_sym@PAGE
Lloh1:
\tadd x10, x10, _g_sym@PAGEOFF
\tret
_OUTLINED_FUNCTION_71:
\tadrp x10, _g_sym@PAGE
\tadd x10, x10, _g_sym@PAGEOFF
\tret
_OUTLINED_FUNCTION_81:
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_91:
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_PROLOG_x19x20:
\tadd x1, x1, #2
\tmov w2, #3
\tret
\t.loh AdrpAdd Lloh0, Lloh1
.subsections_via_symbols
"""
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(
            in_asm,
            out_asm,
            is_macos=True,
            order_symbols={"_OUTLINED_FUNCTION_91"},
        )
        rewritten = out_asm.read_text(encoding="utf-8")
        self.assertEqual(1, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_10+4\n", rewritten)
        for blocked in (
            "_OUTLINED_FUNCTION_21",
            "_OUTLINED_FUNCTION_31",
            "_OUTLINED_FUNCTION_41",
            "_OUTLINED_FUNCTION_51",
            "_OUTLINED_FUNCTION_61",
            "_OUTLINED_FUNCTION_71",
            "_OUTLINED_FUNCTION_81",
            "_OUTLINED_FUNCTION_91",
            "_OUTLINED_FUNCTION_PROLOG_x19x20",
        ):
            self.assertIn(f"\tbl {blocked}\n", rewritten, f"{blocked} must not be redirected")

    def test_chained_suffixes_resolve_to_one_hop_and_forbid_cycles(self) -> None:
        asm = """\
\t.section .text.caller,"ax",@progbits
caller:
\tbl OUTLINED_FUNCTION_1
\tbl OUTLINED_FUNCTION_2
\tbl OUTLINED_FUNCTION_3
\tret
\t.section .text.OUTLINED_FUNCTION_3,"ax",@progbits
OUTLINED_FUNCTION_3:
\tmov x0, #1
\tmov x1, #2
\tmov x2, #3
\tret
.Lfunc_end_3:
\t.size OUTLINED_FUNCTION_3, .Lfunc_end_3-OUTLINED_FUNCTION_3
\t.section .text.OUTLINED_FUNCTION_2,"ax",@progbits
OUTLINED_FUNCTION_2:
\tmov x1, #2
\tmov x2, #3
\tret
.Lfunc_end_2:
\t.size OUTLINED_FUNCTION_2, .Lfunc_end_2-OUTLINED_FUNCTION_2
\t.section .text.OUTLINED_FUNCTION_1,"ax",@progbits
OUTLINED_FUNCTION_1:
\tmov x2, #3
\tret
.Lfunc_end_1:
\t.size OUTLINED_FUNCTION_1, .Lfunc_end_1-OUTLINED_FUNCTION_1
"""
        in_asm = self.root / "chain.s"
        out_asm = self.root / "chain_out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=False)
        out_text = out_asm.read_text(encoding="utf-8")
        self.assertEqual(2, summary["rewritten_helpers"])
        self.assertIn("\tbl OUTLINED_FUNCTION_3+8\n", out_text)
        self.assertIn("\tbl OUTLINED_FUNCTION_3+4\n", out_text)
        self.assertNotIn("OUTLINED_FUNCTION_2+", out_text)

    @unittest.skipUnless(LLVM_BIN is not None, "llvm-mc not installed")
    def test_macos_cold_func_with_quoted_hex_escaped_name_gets_n_desc_0x400(self) -> None:
        ir = """\
target triple = "aarch64-apple-macosx15.0.0-unknown"
define private void @"mod.Tag.@\\22union\\22.slash\\5Cend"() #0 {
  ret void
}
define internal void @cold_internal() #0 {
  ret void
}
define void @warm_fn() #1 {
  ret void
}
attributes #0 = { cold minsize "target-cpu"="apple-m1" }
attributes #1 = { "target-cpu"="apple-m1" }
"""
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
"l_mod.Tag.@\\"union\\".slash\\\\end":
\tret
_cold_internal:
\tret
_warm_fn:
\tret
\t.globl _cold_alias
_cold_alias = _cold_internal
.subsections_via_symbols
"""
        ir_path = self.root / "mod.ll"
        in_asm = self.root / "mod.s"
        out_asm = self.root / "mod_out.s"
        out_obj = self.root / "mod_out.o"
        ir_path.write_text(ir, encoding="utf-8")
        in_asm.write_text(asm, encoding="utf-8")

        summary = outliner_suffix.rewrite_assembly(
            in_asm,
            out_asm,
            is_macos=True,
            ir_path=ir_path,
        )
        self.assertEqual(2, summary["cold_func_descs"])
        expected_cold = set(summary["expected_cold_symbols"])
        self.assertEqual(
            {'l_mod.Tag.@"union".slash\\end', "_cold_internal", "_cold_alias"},
            expected_cold,
        )
        subprocess.run(
            [
                str(LLVM_BIN / "llvm-mc"),
                "-triple=aarch64-apple-macosx15.0.0-unknown",
                "-mcpu=apple-m1",
                "-filetype=obj",
                str(out_asm),
                "-o",
                str(out_obj),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        cold_syms = outliner_suffix.read_macho_cold_symbols(out_obj)
        self.assertEqual(expected_cold, cold_syms)
        outliner_suffix.verify_macho_cold_symbols(out_obj, expected=expected_cold)
        with self.assertRaises(outliner_suffix.OutlinerSuffixError):
            outliner_suffix.verify_macho_cold_symbols(out_obj, expected={"_cold_internal"})

    def test_discovery_never_uses_shared_temp_folder(self) -> None:
        shared = {pathlib.Path("/tmp"), pathlib.Path("/var/tmp"), pathlib.Path(tempfile.gettempdir())}
        with (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(pathlib.Path, "is_file", return_value=True),
            mock.patch.object(shutil, "which", return_value=None),
        ):
            found = _find_llvm_bin()
        if found is not None:
            self.assertFalse(set(found.parents) & shared, f"discovery picked {found} inside shared temp folder")
        with (
            mock.patch.dict(os.environ, {"FX_PGSO_TEST_LLVM_BIN": "/opt/example-llvm/bin"}, clear=True),
            mock.patch.object(pathlib.Path, "is_file", return_value=True),
            mock.patch.object(shutil, "which", return_value=None),
        ):
            self.assertEqual(pathlib.Path("/opt/example-llvm/bin"), _find_llvm_bin())

    def test_rejects_interior_alignment_and_elf_semicolon_separators(self) -> None:
        asm = """\
\t.section .text.caller,"ax",@progbits
caller:
\tbl OUTLINED_FUNCTION_11
\tbl OUTLINED_FUNCTION_21
\tbl OUTLINED_FUNCTION_31
\tmov x9, #0 ; adrp x0, OUTLINED_FUNCTION_31
\tret
\t.section .text.OUTLINED_FUNCTION_10,"ax",@progbits
OUTLINED_FUNCTION_10:
\tadd x0, x0, #1
\t.p2align 4
\tadd x0, x0, #999
\tmov x1, #5
\tret
\t.size OUTLINED_FUNCTION_10, .-OUTLINED_FUNCTION_10
\t.section .text.OUTLINED_FUNCTION_11,"ax",@progbits
OUTLINED_FUNCTION_11:
\tmov x1, #5
\tret
\t.size OUTLINED_FUNCTION_11, .-OUTLINED_FUNCTION_11
\t.section .text.OUTLINED_FUNCTION_20,"ax",@progbits
OUTLINED_FUNCTION_20:
\tadd x0, x0, #1 ; add x0, x0, #777
\tmov x2, #6
\tret
\t.size OUTLINED_FUNCTION_20, .-OUTLINED_FUNCTION_20
\t.section .text.OUTLINED_FUNCTION_21,"ax",@progbits
OUTLINED_FUNCTION_21:
\tmov x2, #6
\tret
\t.size OUTLINED_FUNCTION_21, .-OUTLINED_FUNCTION_21
\t.section .text.OUTLINED_FUNCTION_30,"ax",@progbits
OUTLINED_FUNCTION_30:
\tmov x3, #1
\tmov x4, #7
\tret
\t.size OUTLINED_FUNCTION_30, .-OUTLINED_FUNCTION_30
\t.section .text.OUTLINED_FUNCTION_31,"ax",@progbits
OUTLINED_FUNCTION_31:
\tmov x4, #7
\tret
\t.size OUTLINED_FUNCTION_31, .-OUTLINED_FUNCTION_31
"""
        in_asm = self.root / "elf_edge.s"
        out_asm = self.root / "elf_edge_out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=False)
        self.assertEqual(0, summary["rewritten_helpers"])
        out_text = out_asm.read_text(encoding="utf-8")
        for blocked in ("OUTLINED_FUNCTION_11", "OUTLINED_FUNCTION_21", "OUTLINED_FUNCTION_31"):
            self.assertIn(f"\tbl {blocked}\n", out_text)

    def test_skips_available_externally_cold_ir_definitions(self) -> None:
        ir_path = self.root / "avail.ll"
        ir_path.write_text(
            'define available_externally void @avail_cold() #0 {\n  ret void\n}\n'
            'define internal void @real_cold() #0 {\n  ret void\n}\n'
            'attributes #0 = { cold }\n',
            encoding="utf-8",
        )
        self.assertEqual({"_real_cold"}, outliner_suffix.parse_ir_cold_symbols(ir_path))

    def test_byte_safe_io_preserves_non_utf8_bytes_verbatim(self) -> None:
        raw_lines = [
            b'\t.section .text.caller,"ax",@progbits\n',
            b'caller:\n',
            b'\tbl OUTLINED_FUNCTION_1\n',
            b'\tret\n',
            b'\t.section .text.OUTLINED_FUNCTION_0,"ax",@progbits\n',
            b'OUTLINED_FUNCTION_0:\n',
            b'\tadd x0, x0, #1\n',
            b'\tmov x1, #5\n',
            b'\tret\n',
            b'\t.size OUTLINED_FUNCTION_0, .-OUTLINED_FUNCTION_0\n',
            b'\t.section .text.OUTLINED_FUNCTION_1,"ax",@progbits\n',
            b'OUTLINED_FUNCTION_1:\n',
            b'\tmov x1, #5\n',
            b'\tret\n',
            b'\t.size OUTLINED_FUNCTION_1, .-OUTLINED_FUNCTION_1\n',
            b'\t.section .rodata.raw,"a",@progbits\n',
            b'"sym_\xee_raw":\n',
            b'\t.asciz "raw_\xee\xaa\xff_bytes"\r\n',
            b'\t.asciz "nel_\x85\tbl OUTLINED_FUNCTION_2\x85.subsections_via_symbols\x0b\x0c\x1c\x1d\x1e"\n',
            b'\t.byte\t238                             // \xee\n',
            b'\t.byte\t170                             // \xaa\n',
        ]
        in_asm = self.root / "non_utf8.s"
        out_asm = self.root / "non_utf8_out.s"
        in_asm.write_bytes(b"".join(raw_lines))
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=False)
        self.assertEqual(1, summary["rewritten_helpers"])
        self.assertEqual(1, summary["rewritten_call_sites"])
        expected_lines = list(raw_lines)
        expected_lines[2] = b"\tbl OUTLINED_FUNCTION_0+4\n"
        self.assertEqual(b"".join(expected_lines), out_asm.read_bytes())

        # Mentioning an outlined name inside a 0x85-containing .asciz refuses it instead of corrupting the string.
        refuse_in = self.root / "nel_refuse.s"
        refuse_out = self.root / "nel_refuse_out.s"
        refuse_bytes = b"".join(raw_lines).replace(b"OUTLINED_FUNCTION_2", b"OUTLINED_FUNCTION_1")
        refuse_in.write_bytes(refuse_bytes)
        refuse_summary = outliner_suffix.rewrite_assembly(refuse_in, refuse_out, is_macos=False)
        self.assertEqual(0, refuse_summary["rewritten_helpers"])
        self.assertEqual(refuse_bytes, refuse_out.read_bytes())

        # Byte 0x85 inside UTF-8 (Å = \C3\85, ★ = \E2\98\85) or raw symbols must not split lines.
        ir_path = self.root / "nel_cold.ll"
        ir_path.write_bytes(
            b'define internal void @"\\C3\\85ngstr\\C3\\B6m_cold"() #0 {\n  ret void\n}\n'
            b'define internal void @"\\E2\\98\\85_cold"() #0 {\n  ret void\n}\n'
            b'define internal void @"raw_\\85_cold"() #0 {\n  ret void\n}\n'
            b'attributes #0 = { cold }\n'
        )
        mac_in = self.root / "nel_mac.s"
        mac_out = self.root / "nel_mac_out.s"
        mac_in.write_bytes(
            b'\t.section __TEXT,__text,regular,pure_instructions\n'
            b'"_\xc3\x85ngstr\xc3\xb6m_cold":\n\tret\n'
            b'"_\xe2\x98\x85_cold":\n\tret\n'
            b'"_raw_\x85_cold":\n\tret\n'
            b'\t.asciz "a\x85.subsections_via_symbols\x85b"\n'
            b'.subsections_via_symbols\n'
        )
        mac_summary = outliner_suffix.rewrite_assembly(
            mac_in, mac_out, is_macos=True, ir_path=ir_path, apply_rewrites=False,
        )
        self.assertEqual(3, mac_summary["cold_func_descs"])
        mac_bytes = mac_out.read_bytes()
        self.assertIn(b'\t.asciz "a\x85.subsections_via_symbols\x85b"\n', mac_bytes)
        self.assertTrue(mac_bytes.endswith(b".subsections_via_symbols\n"))


def _macho_object(symbols: list[tuple[str, int, int]]) -> bytes:
    """A 64-bit arm64 `MH_OBJECT` with one `LC_SYMTAB` that lists
    `(name, n_type, n_desc)` for each symbol."""
    strtab = b"\x00"
    entries = b""
    for name, n_type, n_desc in symbols:
        entries += struct.pack("<IBBHQ", len(strtab), n_type, 1, n_desc, 0)
        strtab += name.encode("latin-1") + b"\x00"
    header_size, symtab_size = 32, 24
    symoff = header_size + symtab_size
    stroff = symoff + len(entries)
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 1, 1, symtab_size, 0, 0)
    symtab = struct.pack("<IIIIII", 2, symtab_size, symoff, len(symbols), stroff, len(strtab))
    return header + symtab + entries + strtab


class OutlinerSuffixParserFollowUpTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-parse-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def rewrite(self, asm: str, *, is_macos: bool, **kwargs: object) -> tuple[dict[str, object], str]:
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=is_macos, **kwargs)
        return summary, out_asm.read_text(encoding="utf-8")

    def test_cold_ir_names_follow_the_parameter_list_not_the_last_paren(self) -> None:
        ir_path = self.root / "cold.ll"
        ir_path.write_text(
            'define internal %"core.Wrap(@import(\\22std\\22))" @actual_target() #0 {\n'
            "define internal void @cold_comdat() #0 comdat($foo) {\n"
            "define internal void @cold_mem() cold memory(none) {\n"
            'define internal void @"weird(name"(ptr byval(%T) align 8 %0, ptr "x)y" %1) #0 section "a)b" {\n'
            "define internal void @warm_mem() #1 memory(none) {\n"
            'define internal void @warm_section() #1 section "cold" {\n'
            "attributes #0 = { cold }\n"
            "attributes #1 = { nounwind }\n",
            encoding="utf-8",
        )
        self.assertEqual(
            {"_actual_target", "_cold_comdat", "_cold_mem", "_weird(name"},
            outliner_suffix.parse_ir_cold_symbols(ir_path),
        )

    def test_an_unparseable_ir_define_fails_closed(self) -> None:
        for line in (
            "define internal void garbage\n",
            "define internal void @open_params(i32 %0 #0 {\n",
            'define internal void @"unterminated() #0 {\n',
        ):
            with self.subTest(line=line):
                ir_path = self.root / "bad.ll"
                ir_path.write_text(line + "attributes #0 = { cold }\n", encoding="utf-8")
                with self.assertRaises(outliner_suffix.OutlinerSuffixError):
                    outliner_suffix.parse_ir_cold_symbols(ir_path)

    def test_macho_cold_symbols_skip_debugging_stab_entries(self) -> None:
        obj = self.root / "stab.o"
        n_sect_ext, n_fun_stab = 0x0F, 0x24
        obj.write_bytes(_macho_object([
            ("_cold", n_sect_ext, 0x0400),
            ("_stab_with_cold_bit", n_fun_stab, 0x0400),
            ("_warm", n_sect_ext, 0),
        ]))
        self.assertEqual({"_cold"}, outliner_suffix.read_macho_cold_symbols(obj))

        bad_strx = bytearray(_macho_object([("_cold", n_sect_ext, 0x0400), ("_stab", n_fun_stab, 0x0400)]))
        struct.pack_into("<I", bad_strx, 32 + 24 + 16, 0xFFFF)
        obj.write_bytes(bytes(bad_strx))
        self.assertEqual({"_cold"}, outliner_suffix.read_macho_cold_symbols(obj))

    def test_malformed_macho_objects_fail_closed(self) -> None:
        good = _macho_object([("_cold", 0x0F, 0x0400)])

        def patched(offset: int, fmt: str, value: int) -> bytes:
            data = bytearray(good)
            struct.pack_into(fmt, data, offset, value)
            return bytes(data)

        cases = {
            "empty": b"",
            "short header": good[:31],
            "wrong magic": patched(0, "<I", 0xFEEDFACE),
            "big-endian magic": patched(0, "<I", 0xCFFAEDFE),
            "load command size under 8": patched(36, "<I", 4),
            "load command past the end": patched(36, "<I", 4096),
            "short LC_SYMTAB": patched(36, "<I", 16),
            "symbols past the end": patched(44, "<I", 1000),
            "strings past the end": patched(52, "<I", 4096),
            "string offset past the table": patched(56, "<I", 4096),
            "unterminated string": good[:-1] + b"X",
            "no LC_SYMTAB": patched(32, "<I", 0x19),
        }
        for label, data in cases.items():
            with self.subTest(label=label):
                obj = self.root / "bad.o"
                obj.write_bytes(data)
                with self.assertRaises(outliner_suffix.OutlinerSuffixError):
                    outliner_suffix.read_macho_cold_symbols(obj)

    def test_mutated_macho_objects_only_ever_fail_closed(self) -> None:
        good = _macho_object([("_cold", 0x0F, 0x0400), ("_warm", 0x0F, 0), ("_stab", 0x24, 0x0400)])
        generator = random.Random(6401)
        obj = self.root / "mutated.o"
        for _ in range(2000):
            data = bytearray(good)
            for _ in range(generator.randint(1, 4)):
                data[generator.randrange(len(data))] = generator.randrange(256)
            obj.write_bytes(bytes(data[: generator.randint(0, len(data))]))
            try:
                outliner_suffix.read_macho_cold_symbols(obj)
            except outliner_suffix.OutlinerSuffixError:
                pass

    def test_macos_assembler_local_labels_stay_inside_the_helper(self) -> None:
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tret
_OUTLINED_FUNCTION_0:
\tmov x0, #1
\tadd x1, x1, #2
\tret
LBB0_1:
\t.p2align 4
\tunknown_bad_op
\t; -- End function
_OUTLINED_FUNCTION_1:
\tadd x1, x1, #2
\tret
\t; -- End function
_OUTLINED_FUNCTION_2:
Lloh0:
\tadrp x10, _g@PAGE
Lloh1:
\tadd x10, x10, _g@PAGEOFF
\tmov x2, #3
\tret
\t; -- End function
_OUTLINED_FUNCTION_3:
\tmov x2, #3
\tret
\t; -- End function
\t.loh AdrpAdd Lloh0, Lloh1
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(2, summary["eligible_helpers"])
        self.assertEqual(0, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_1\n", rewritten)
        self.assertIn("\tbl _OUTLINED_FUNCTION_3\n", rewritten)

    def test_macos_local_labels_end_no_helper_but_lfunc_end_stays_allowed(self) -> None:
        asm = """\
_caller:
\tbl _OUTLINED_FUNCTION_1
\tret
_OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tret
Lfunc_end0:
\t; -- End function
_OUTLINED_FUNCTION_1:
\tmov x1, #5
\tret
\t; -- End function
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(1, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_0+4\n", rewritten)

    def test_numeric_local_labels_and_branches_never_share_a_suffix(self) -> None:
        asm = """\
\t.section .text.caller,"ax",@progbits
caller:
\tbl OUTLINED_FUNCTION_1
\tbl OUTLINED_FUNCTION_3
\tret
\t.section .text.OUTLINED_FUNCTION_0,"ax",@progbits
OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tb 1f
\t.size OUTLINED_FUNCTION_0, .-OUTLINED_FUNCTION_0
\t.section .text.OUTLINED_FUNCTION_1,"ax",@progbits
OUTLINED_FUNCTION_1:
\tmov x1, #5
\tb 1f
\t.size OUTLINED_FUNCTION_1, .-OUTLINED_FUNCTION_1
\t.section .text.OUTLINED_FUNCTION_2,"ax",@progbits
OUTLINED_FUNCTION_2:
\tmov x0, #1
\tret
1:
\tunknown_bad_op
\tadd x3, x3, #4
\tret
\t.size OUTLINED_FUNCTION_2, .-OUTLINED_FUNCTION_2
\t.section .text.OUTLINED_FUNCTION_3,"ax",@progbits
OUTLINED_FUNCTION_3:
\tadd x3, x3, #4
\tret
\t.size OUTLINED_FUNCTION_3, .-OUTLINED_FUNCTION_3
"""
        summary, rewritten = self.rewrite(asm, is_macos=False)
        self.assertEqual(0, summary["rewritten_helpers"])
        self.assertIn("\tbl OUTLINED_FUNCTION_1\n", rewritten)
        self.assertIn("\tbl OUTLINED_FUNCTION_3\n", rewritten)

    def test_set_aliases_with_commas_inside_quoted_names_stay_cold(self) -> None:
        ir_path = self.root / "alias.ll"
        ir_path.write_text(
            'define private void @"mod.Pair(u8,u32)"() #0 {\n  ret void\n}\nattributes #0 = { cold }\n',
            encoding="utf-8",
        )
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
"l_mod.Pair(u8,u32)":
\tret
.set "l_mod.Alias(u8,u32)", "l_mod.Pair(u8,u32)"
"_eq = alias" = "l_mod.Pair(u8,u32)"
.subsections_via_symbols
"""
        summary, _ = self.rewrite(asm, is_macos=True, ir_path=ir_path, apply_rewrites=False)
        self.assertEqual(
            ["_eq = alias", "l_mod.Alias(u8,u32)", "l_mod.Pair(u8,u32)"],
            summary["expected_cold_symbols"],
        )


class OutlinerSuffixQuotedSymbolTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-quote-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def rewrite(self, asm: str, *, is_macos: bool, **kwargs: object) -> tuple[dict[str, object], str]:
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=is_macos, **kwargs)
        return summary, out_asm.read_text(encoding="utf-8")

    def test_quoted_symbols_with_slashes_semicolons_or_spaces_never_collide(self) -> None:
        for is_macos in (True, False):
            prefix = "_" if is_macos else ""
            page = "@PAGE" if is_macos else ""
            pageoff = "@PAGEOFF" if is_macos else ":lo12:"
            end_marker = "\t; -- End function" if is_macos else "\t// -- End function"
            section = (
                "\t.section __TEXT,__text,regular,pure_instructions"
                if is_macos
                else '\t.section .text,"ax",@progbits'
            )
            asm = f"""\
{section}
{prefix}caller:
\tbl {prefix}OUTLINED_FUNCTION_1
\tbl {prefix}OUTLINED_FUNCTION_3
\tbl {prefix}OUTLINED_FUNCTION_5
\tret
{prefix}OUTLINED_FUNCTION_0:
\tadd x1, x1, #1
\tadrp x0, "l_mod.LazyBlob(//themes.state)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(//themes.state)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_1:
\tadrp x0, "l_mod.LazyBlob(//themes.storage)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(//themes.storage)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_2:
\tadd x1, x1, #2
\tadrp x0, "l_mod.LazyBlob(review;state)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(review;state)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_3:
\tadrp x0, "l_mod.LazyBlob(review;storage)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(review;storage)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_4:
\tadd x1, x1, #3
\tadrp x0, "l_mod.LazyBlob(a  b)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(a  b)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_5:
\tadrp x0, "l_mod.LazyBlob(a b)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(a b)"
\tret
{end_marker}
"""
            with self.subTest(is_macos=is_macos):
                summary, rewritten = self.rewrite(asm, is_macos=is_macos)
                self.assertEqual(0, summary["rewritten_helpers"])
                for idx in (1, 3, 5):
                    self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_{idx}\n", rewritten)

    def test_identical_quoted_symbols_with_comment_chars_and_escapes_still_share(self) -> None:
        for is_macos in (True, False):
            prefix = "_" if is_macos else ""
            comment_char = ";" if is_macos else "//"
            asm = f"""\
{prefix}caller:
\tbl {prefix}OUTLINED_FUNCTION_1
\tbl {prefix}OUTLINED_FUNCTION_3
\tbl {prefix}OUTLINED_FUNCTION_5
\tret
{prefix}OUTLINED_FUNCTION_0:
\tadd x1, x1, #1
\tadrp x0, "l_mod.LazyBlob(//a;b)"@PAGE {comment_char} host comment
\tadd x0, x0, "l_mod.LazyBlob(//a;b)"@PAGEOFF // another comment
\tret
{prefix}OUTLINED_FUNCTION_1:
\tadrp x0, "l_mod.LazyBlob(//a;b)"@PAGE {comment_char} small comment
\tadd x0, x0, "l_mod.LazyBlob(//a;b)"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_2:
\tadd x1, x1, #2
\tadrp x0, "l_mod.\\\\"@PAGE // ends after escaped backslash
\tadd x0, x0, "l_mod.\\\\"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_3:
\tadrp x0, "l_mod.\\\\"@PAGE
\tadd x0, x0, "l_mod.\\\\"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_4:
\tadd x1, x1, #3
\tadrp x0, "l_mod.\\"//\\".state"@PAGE
\tadd x0, x0, "l_mod.\\"//\\".state"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_5:
\tadrp x0, "l_mod.\\"//\\".storage"@PAGE
\tadd x0, x0, "l_mod.\\"//\\".storage"@PAGEOFF
\tret
"""
            with self.subTest(is_macos=is_macos):
                summary, rewritten = self.rewrite(asm, is_macos=is_macos)
                self.assertEqual(2, summary["rewritten_helpers"])
                self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_0+4\n", rewritten)
                self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_2+4\n", rewritten)
                self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_5\n", rewritten)

    def test_quoted_aliases_and_references_with_comment_chars_are_not_truncated(self) -> None:
        ir_path = self.root / "alias_comment.ll"
        ir_path.write_text(
            'define private void @"mod.Target(//c;d)"() #0 {\n  ret void\n}\nattributes #0 = { cold }\n',
            encoding="utf-8",
        )
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
"l_mod.Target(//c;d)":
\tret
.set "l_mod.Alias(//a;b)", "l_mod.Target(//c;d)" ; trailing comment
"l_mod.Eq(//a;b)" = "l_mod.Target(//c;d)" // trailing comment
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tret
_OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tret
_OUTLINED_FUNCTION_1:
\tmov x1, #5
\tret
_OUTLINED_FUNCTION_2:
\tadd x0, x0, #2
\tmov x1, #6
\tret
_OUTLINED_FUNCTION_3:
\tmov x1, #6
\tret
.set "l_mod.Ref(//x)", _OUTLINED_FUNCTION_1
.set "l_mod.Ref(x;y)", _OUTLINED_FUNCTION_3
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True, ir_path=ir_path)
        self.assertEqual(
            ["l_mod.Alias(//a;b)", "l_mod.Eq(//a;b)", "l_mod.Target(//c;d)"],
            summary["expected_cold_symbols"],
        )
        self.assertEqual(0, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_1\n", rewritten)
        self.assertIn("\tbl _OUTLINED_FUNCTION_3\n", rewritten)

    def test_quoted_end_marker_literal_bracket_and_unclosed_quote_fail_closed(self) -> None:
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tbl _OUTLINED_FUNCTION_5
\tret
_OUTLINED_FUNCTION_0:
\tadrp x0, "l_mod.Tag(-- End function)"@PAGE
\tmov x1, #7
\tret
\tunknown_bad_op
\t; -- End function
_OUTLINED_FUNCTION_1:
\tmov x1, #7
\tret
\t; -- End function
_OUTLINED_FUNCTION_2:
\tadd x1, x1, #1
\tldr x0, "l_mod.Literal[0]"
\tret
\t; -- End function
_OUTLINED_FUNCTION_3:
\tldr x0, "l_mod.Literal[0]"
\tret
\t; -- End function
_OUTLINED_FUNCTION_4:
\tadd x1, x1, #2
\tmov x2, #9
\tret
\t; -- End function
_OUTLINED_FUNCTION_5:
\tmov x2, #9
\tret
\t; -- End function
\t.quad "unclosed _OUTLINED_FUNCTION_5
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(0, summary["rewritten_helpers"])
        for idx in (1, 3, 5):
            self.assertIn(f"\tbl _OUTLINED_FUNCTION_{idx}\n", rewritten)

    @unittest.skipUnless(
        LLVM_BIN is not None and sys.platform == "darwin" and platform.machine() == "arm64",
        "arm64 macOS with LLVM 22 llvm-mc is required",
    )
    def test_macos_quoted_slash_and_semicolon_symbols_execute_correct_target(self) -> None:
        cc = shutil.which("cc")
        if cc is None:
            self.skipTest("cc linker not installed")
        for label, bad_sym, good_sym in (
            ("slash", "l_mod.LazyBlob(//themes.state)", "l_mod.LazyBlob(//themes.storage)"),
            ("semicolon", "l_mod.LazyBlob(review;state)", "l_mod.LazyBlob(review;storage)"),
        ):
            with self.subTest(label=label):
                ir = (
                    'target triple = "aarch64-apple-macosx15.0.0-unknown"\n'
                    'define internal void @cold_helper() #0 {\n  ret void\n}\n'
                    'attributes #0 = { cold minsize "target-cpu"="apple-m1" }\n'
                )
                asm = f"""\
\t.section __TEXT,__text,regular,pure_instructions
\t.globl _main
_main:
\tstp x29, x30, [sp, #-16]!
\tbl _OUTLINED_FUNCTION_1
\tldp x29, x30, [sp], #16
\tret
_cold_helper:
\tret
_OUTLINED_FUNCTION_0:
\tadd x1, x1, #1
\tadrp x0, "{bad_sym}"@PAGE
\tadd x0, x0, "{bad_sym}"@PAGEOFF
\tldr w0, [x0]
\tret
\t; -- End function
_OUTLINED_FUNCTION_1:
\tadrp x0, "{good_sym}"@PAGE
\tadd x0, x0, "{good_sym}"@PAGEOFF
\tldr w0, [x0]
\tret
\t; -- End function
\t.section __DATA,__data
\t.p2align 2
"{bad_sym}":
\t.long 99
"{good_sym}":
\t.long 11
.subsections_via_symbols
"""
                ir_path = self.root / f"{label}.ll"
                in_asm = self.root / f"{label}_in.s"
                out_asm = self.root / f"{label}_out.s"
                out_obj = self.root / f"{label}.o"
                out_bin = self.root / f"{label}_bin"
                ir_path.write_text(ir, encoding="utf-8")
                in_asm.write_text(asm, encoding="utf-8")

                summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=True, ir_path=ir_path)
                subprocess.run(
                    [
                        str(LLVM_BIN / "llvm-mc"),
                        "-triple=aarch64-apple-macosx15.0.0",
                        "-mcpu=apple-m1",
                        "-filetype=obj",
                        str(out_asm),
                        "-o",
                        str(out_obj),
                    ],
                    check=True,
                    capture_output=True,
                )
                outliner_suffix.verify_macho_cold_symbols(out_obj, expected=set(summary["expected_cold_symbols"]))
                subprocess.run([cc, "-arch", "arm64", str(out_obj), "-o", str(out_bin)], check=True, capture_output=True)
                result = subprocess.run([str(out_bin)], capture_output=True)
                self.assertEqual(11, result.returncode)
                self.assertEqual(0, summary["rewritten_helpers"])

    def test_quote_free_fast_paths_match_quoted_scanner_edge_cases(self) -> None:
        self.assertEqual(
            outliner_suffix._split_comment("  add x0, x0, #1 // c1 ; c2", is_macos=True),
            ("add x0, x0, #1", "// c1 ; c2", False),
        )
        self.assertEqual(
            outliner_suffix._split_comment("  add x0, x0, #1 ; c1 // c2", is_macos=True),
            ("add x0, x0, #1", "; c1 // c2", False),
        )
        self.assertEqual(
            outliner_suffix._split_comment("  add x0, x0, #1 ; ret // c", is_macos=False),
            ("add x0, x0, #1 ; ret", "// c", False),
        )
        self.assertEqual(
            outliner_suffix._split_comment("  mov x0, #0\n", is_macos=True),
            ("mov x0, #0", "", False),
        )
        self.assertTrue(outliner_suffix._contains_outside_quotes("ldr x0, [x1]", "["))
        self.assertFalse(outliner_suffix._contains_outside_quotes("add x0, x1, #1", "["))
        self.assertEqual(outliner_suffix._split_outside_quotes("  a , b  ", ","), ("a", "b"))
        self.assertIsNone(outliner_suffix._split_outside_quotes("no separator", ","))
        self.assertEqual(outliner_suffix._normalize_ws_outside_quotes("x0,\t  x1,   #4"), "x0, x1, #4")
        self.assertIsNone(outliner_suffix._parse_alias("\tadd\tx0, x0, #1\n"))
        self.assertEqual(outliner_suffix._parse_alias("\t.set\t_a, _b ; comment\n"), ("_a", "_b"))
        self.assertEqual(outliner_suffix._parse_alias("_a = _b // comment\n"), ("_a", "_b"))


class OutlinerSuffixAArch64WinTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-a64-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def rewrite(self, asm: str, *, is_macos: bool, **kwargs: object) -> tuple[dict[str, object], str]:
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=is_macos, **kwargs)
        return summary, out_asm.read_text(encoding="utf-8")

    def test_suffix_merging_supports_br_quoted_b_and_cmhi_2d(self) -> None:
        for is_macos in (True, False):
            p = "_" if is_macos else ""
            sec = (
                "\t.section\t__TEXT,__text,regular,pure_instructions"
                if is_macos
                else '\t.section\t.text,"ax",@progbits'
            )
            asm = f"""\
{sec}
{p}caller:
\tbl {p}OUTLINED_FUNCTION_1
\tbl {p}OUTLINED_FUNCTION_2
\tbl {p}OUTLINED_FUNCTION_4
\tbl {p}OUTLINED_FUNCTION_6
\tbl {p}OUTLINED_FUNCTION_8
\tbl {p}OUTLINED_FUNCTION_10
\tbl {p}OUTLINED_FUNCTION_12
\tbl {p}OUTLINED_FUNCTION_14
\tbl {p}OUTLINED_FUNCTION_16
\tbl {p}OUTLINED_FUNCTION_18
\tbl {p}OUTLINED_FUNCTION_20
\tret
{p}OUTLINED_FUNCTION_0:
\tmov x0, #1
\tmov x1, #2
\tmov w2, #3
\tbr x8
{p}OUTLINED_FUNCTION_1:
\tmov x1, #2
\tmov w2, #3
\tbr x8
{p}OUTLINED_FUNCTION_2:
\tmov w2, #3
\tbr x8
{p}OUTLINED_FUNCTION_3:
\tmov x0, #1
\tmov w2, #9
\tb "l_array_list.Aligned(u8,null).append"
{p}OUTLINED_FUNCTION_4:
\tmov w2, #9
\tb "l_array_list.Aligned(u8,null).append"
{p}OUTLINED_FUNCTION_5:
\tmov x0, #1
\tmov w2, #4
\tb "l_fn(a  b)"
{p}OUTLINED_FUNCTION_6:
\tmov w2, #4
\tb "l_fn(a b)"
{p}OUTLINED_FUNCTION_7:
\tdup.2d v1, x8
\tcmhi.2d v2, v1, v0
\tbif.16b v0, v1, v2
\tret
{p}OUTLINED_FUNCTION_8:
\tcmhi.2d v2, v1, v0
\tbif.16b v0, v1, v2
\tret
{p}OUTLINED_FUNCTION_9:
\tmov x0, #1
\tmov w2, #5
\tbr sp
{p}OUTLINED_FUNCTION_10:
\tmov w2, #5
\tbr sp
{p}OUTLINED_FUNCTION_11:
\tmov x0, #1
\tmov w2, #6
\tbr x8
\tnop
{p}OUTLINED_FUNCTION_12:
\tmov w2, #6
\tbr x8
{p}OUTLINED_FUNCTION_13:
\tmov x0, #1
\tmov w2, #7
\tb .Llocal_target
{p}OUTLINED_FUNCTION_14:
\tmov w2, #7
\tb .Llocal_target
{p}OUTLINED_FUNCTION_15:
\tmov x0, #1
\tmov w2, #8
\tb ".Lquoted_local"
{p}OUTLINED_FUNCTION_16:
\tmov w2, #8
\tb ".Lquoted_local"
{p}OUTLINED_FUNCTION_17:
\tmov x0, #1
\tmov w2, #10
\tb .
{p}OUTLINED_FUNCTION_18:
\tmov w2, #10
\tb .
{p}OUTLINED_FUNCTION_19:
\tmov x0, #1
\tmov w2, #11
\tb l_private_target
{p}OUTLINED_FUNCTION_20:
\tmov w2, #11
\tb l_private_target
"""
            with self.subTest(is_macos=is_macos):
                summary, rewritten = self.rewrite(
                    asm,
                    is_macos=is_macos,
                    order_symbols={f"{p}OUTLINED_FUNCTION_2"},
                )
                self.assertEqual(4, summary["rewritten_helpers"])
                self.assertIn(f"\tbl {p}OUTLINED_FUNCTION_0+4\n", rewritten)
                self.assertIn(f"\tbl {p}OUTLINED_FUNCTION_3+4\n", rewritten)
                self.assertIn(f"\tbl {p}OUTLINED_FUNCTION_7+4\n", rewritten)
                self.assertIn(f"\tbl {p}OUTLINED_FUNCTION_19+4\n", rewritten)
                for blocked in (2, 6, 10, 12, 14, 16, 18):
                    self.assertIn(f"\tbl {p}OUTLINED_FUNCTION_{blocked}\n", rewritten)

    def test_suffix_merging_rejects_macos_local_b_and_invalid_br_regs(self) -> None:
        asm = """\
\t.section\t__TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tbl _OUTLINED_FUNCTION_5
\tbl _OUTLINED_FUNCTION_7
\tret
_OUTLINED_FUNCTION_0:
\tmov x0, #1
\tmov w2, #2
\tb Lmac_local
_OUTLINED_FUNCTION_1:
\tmov w2, #2
\tb Lmac_local
_OUTLINED_FUNCTION_2:
\tmov x0, #1
\tmov w2, #3
\tb "Lmac_quoted_local"
_OUTLINED_FUNCTION_3:
\tmov w2, #3
\tb "Lmac_quoted_local"
_OUTLINED_FUNCTION_4:
\tmov x0, #1
\tmov w2, #4
\tbr x31
_OUTLINED_FUNCTION_5:
\tmov w2, #4
\tbr x31
_OUTLINED_FUNCTION_6:
\tmov x0, #1
\tmov w2, #5
\tb "a" "b"
_OUTLINED_FUNCTION_7:
\tmov w2, #5
\tb "a" "b"
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(0, summary["rewritten_helpers"])
        for idx in (1, 3, 5, 7):
            self.assertIn(f"\tbl _OUTLINED_FUNCTION_{idx}\n", rewritten)

    def test_jump_table_outlining_macos_cold_only_and_safety_guards(self) -> None:
        ir = """\
target triple = "aarch64-apple-macosx15.0.0"
define internal void @c1() #0 { ret void }
define internal void @c2() #0 { ret void }
define internal void @c3() #0 { ret void }
define internal void @hot1() #1 { ret void }
define internal void @hot2() #1 { ret void }
define internal void @noout() #2 { ret void }
define internal void @hot_alias() #1 { ret void }
define internal void @cold_stacked() #0 { ret void }
define internal void @pinned() #0 { ret void }
attributes #0 = { cold minsize }
attributes #1 = { }
attributes #2 = { cold minsize "nooutline" }
"""
        ir_path = self.root / "jt.ll"
        ir_path.write_text(ir, encoding="utf-8")
        asm = """\
\t.section\t__TEXT,__text,regular,pure_instructions
_pgso_osfx_jt_0:
\tret
_c1:
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
LBB0_1:
\tldrh\tw12, [x13, x14, lsl #1]
\tadd\tx15, x15, x12, lsl #2
\tbr\tx15
\tldrb\tw1, [x2, x3]
\tadd\tx4, x4, x1, lsl #2
\tbr\tx4
\tret
\t.section\t__TEXT,__const
\t.byte\t0
\t.section\t__TEXT,__text,regular,pure_instructions
_c2:
\tldrb\tw0, [x1, x2]
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\tldrh\tw12, [x13, x14, lsl #0x1]
\tadd\tx15, x15, x12, lsl #0x2
\tbr\tx15
\tldrb\tw11, [x9, x8]
LBB1_mid:
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\tldrb\tw11, [x9, x8]
\t.p2align 2
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x12, lsl #2
\tbr\tx10
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx9
Lloh0:
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\t.loh AdrpLdr Lloh0, Lloh0
\tret
_c3:
\tldrh\tw12, [x13, x14, lsl #1]
\tadd\tx15, x15, x12, lsl #2
\tbr\tx15
\tldrb\tw5, [x6, x7]
\tadd\tx1, x1, x5, lsl #2
\tbr\tx1
\tret
_hot1:
\tldrb\tw5, [x6, x7]
\tadd\tx1, x1, x5, lsl #2
\tbr\tx1
\tldrb\tw2, [x3, x4]
\tadd\tx5, x5, x2, lsl #2
\tbr\tx5
_hot2:
\tldrb\tw2, [x3, x4]
\tadd\tx5, x5, x2, lsl #2
\tbr\tx5
_noout:
\tldrb\tw1, [x2, x3]
\tadd\tx4, x4, x1, lsl #2
\tbr\tx4
_hot_alias:
_cold_stacked:
\tldrb\tw1, [x2, x3]
\tadd\tx4, x4, x1, lsl #2
\tbr\tx4
_pinned:
\tldrb\tw1, [x2, x3]
\tadd\tx4, x4, x1, lsl #2
\tbr\tx4
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(
            asm, is_macos=True, ir_path=ir_path, order_symbols={"_pinned"},
        )
        self.assertTrue(summary["applied"])
        self.assertEqual(2, summary["jt_helpers"])
        self.assertEqual(5, summary["jt_rewritten_sites"])
        # ldrh tuple: 3 sites -> (6 - 3) * 4 = 12 B; ldrb tuple: 2 sites -> (4 - 3) * 4 = 4 B.
        self.assertEqual(16, summary["jt_saved_bytes_estimate"])
        self.assertEqual(16, summary["saved_text_bytes_estimate"])
        # Pre-existing _pgso_osfx_jt_0 forces _pgso_osfx_jt_1 and _pgso_osfx_jt_2.
        self.assertIn("_pgso_osfx_jt_1:\n\tldrh\tw12, [x13, x14, lsl #1]\n", rewritten)
        self.assertIn("_pgso_osfx_jt_2:\n\tldrb\tw11, [x9, x8]\n", rewritten)
        self.assertEqual(3, rewritten.count("\tb\t_pgso_osfx_jt_1\n"))
        self.assertEqual(2, rewritten.count("\tb\t_pgso_osfx_jt_2\n"))
        self.assertTrue(rewritten.endswith(".subsections_via_symbols\n"))
        # Synthesized helpers must not receive N_COLD_FUNC .desc entries.
        self.assertNotIn("_pgso_osfx_jt_1", summary["expected_cold_symbols"])
        self.assertNotIn("_pgso_osfx_jt_2", summary["expected_cold_symbols"])
        # Hot, nooutline, stacked, pinned, and single-site cold remain inline.
        self.assertIn("_hot1:\n\tldrb\tw5, [x6, x7]\n", rewritten)
        self.assertIn("_noout:\n\tldrb\tw1, [x2, x3]\n", rewritten)
        self.assertIn("_cold_stacked:\n\tldrb\tw1, [x2, x3]\n", rewritten)
        self.assertIn("_pinned:\n\tldrb\tw1, [x2, x3]\n", rewritten)

        # Without ir_path on macOS, jump-table outlining fails closed.
        summary_no_ir, rewritten_no_ir = self.rewrite(asm, is_macos=True)
        self.assertEqual(0, summary_no_ir["jt_helpers"])
        self.assertEqual(asm, rewritten_no_ir)

    def test_jump_table_outlining_elf_unlikely_only(self) -> None:
        asm = """\
\t.section\t.text.unlikely.c1,"ax",@progbits
c1:
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\t.size\tc1, .-c1
\t.section\t".text.unlikely.Mod(a,b)","ax",@progbits
"Mod(a,b)":
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\tldrb\tw11, [x9, x8]
.Lmid:
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\tldrb\tw11, [x9, x8] ; nop
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\t.size\t"Mod(a,b)", .-"Mod(a,b)"
\t.section\t.text.hot.h1,"ax",@progbits
h1:
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\t.section\t.text.w1,"ax",@progbits
w1:
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\t.section\t.text.unlikely.comdat,"axG",@progbits,grp,comdat
cg:
\tldrb\tw11, [x9, x8]
\tadd\tx10, x10, x11, lsl #2
\tbr\tx10
\t.section\t.rodata.unlikely.d,"a",@progbits
d:
\t.byte\t0
\t.section\t".note.GNU-stack","",@progbits
\t.addrsig
"""
        summary, rewritten = self.rewrite(asm, is_macos=False)
        self.assertEqual(1, summary["jt_helpers"])
        self.assertEqual(2, summary["jt_rewritten_sites"])
        self.assertEqual(4, summary["jt_saved_bytes_estimate"])
        self.assertEqual(2, rewritten.count("\tb\tpgso_osfx_jt_0\n"))
        helper_pos = rewritten.index('.section\t.text.unlikely.pgso_osfx_jt_0,"ax",@progbits\n')
        note_pos = rewritten.index('.section\t".note.GNU-stack","",@progbits\n')
        self.assertLess(helper_pos, note_pos)
        self.assertIn("\t.type\tpgso_osfx_jt_0,@function\n", rewritten)
        self.assertIn("\t.size\tpgso_osfx_jt_0, .-pgso_osfx_jt_0\n", rewritten)
        self.assertIn("h1:\n\tldrb\tw11, [x9, x8]\n", rewritten)
        self.assertIn("w1:\n\tldrb\tw11, [x9, x8]\n", rewritten)
        self.assertIn("cg:\n\tldrb\tw11, [x9, x8]\n", rewritten)

    def test_prolog_fusion_macos_and_negative_cases(self) -> None:
        cold_defs = "\n".join(
            f"define internal void @c{i}() #0 {{ ret void }}" for i in range(18)
        )
        ir = f"""\
target triple = "aarch64-apple-macosx15.0.0"
{cold_defs}
define internal void @hot0() #1 {{ ret void }}
define internal void @cfi_fn() #0 {{ ret void }}
define internal void @x30_fn() #0 {{ ret void }}
define internal void @nonentry_fn() #0 {{ ret void }}
define internal void @midlabel_fn() #0 {{ ret void }}
define internal void @unsafe_prolog_fn() #0 {{ ret void }}
define internal void @noout_fn() #2 {{ ret void }}
attributes #0 = {{ cold minsize }}
attributes #1 = {{ }}
attributes #2 = {{ cold minsize "nooutline" }}
"""
        ir_path = self.root / "prolog.ll"
        ir_path.write_text(ir, encoding="utf-8")
        parts = ["\t.section\t__TEXT,__text,regular,pure_instructions\n"]
        # 5 sites for (P1, #32) mixing decimal and hex, plus a #0x30 stack offset (not x30).
        for i in range(5):
            imm = "#0x20" if i == 4 else "#32"
            parts.append(
                f"_c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
                f"\tsub\tsp, sp, {imm}\n"
                "\tldr\tx8, [sp, #0x30]\n"
                "\tadd\tsp, sp, #32\n"
                "\tb\t_epilog\n"
            )
        # 6 sites for (P1, #2, lsl #12) with a second sub sp that must stay intact.
        for i in range(5, 11):
            parts.append(
                f"_c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
                "\tsub\tsp, sp, #2, lsl #12 ; =8192\n"
                "\tsub\tsp, sp, #64\n"
                "\tb\t_epilog\n"
            )
        # 4 sites for (P1, #48): break-even, must NOT be fused.
        for i in range(11, 15):
            parts.append(
                f"_c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
                "\tsub\tsp, sp, #48\n"
                "\tb\t_epilog\n"
            )
        # 3 more sites for (P_UNSAFE, #16): plus 3 copies below still blocked by x16 in P_UNSAFE.
        for i in range(15, 18):
            parts.append(
                f"_c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20_bad\n"
                "\tsub\tsp, sp, #16\n"
                "\tb\t_epilog\n"
            )
        parts.append(
            "_hot0:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #48\n"
            "\tb\t_epilog\n"
            "_cfi_fn:\n"
            "\t.cfi_startproc\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #48\n"
            "\t.cfi_def_cfa_offset 96\n"
            "\tb\t_epilog\n"
            "\t.cfi_endproc\n"
            "_x30_fn:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #48\n"
            "\tstr\tx30, [sp, #8]\n"
            "\tb\t_epilog\n"
            "_nonentry_fn:\n"
            "\tcbz\tx0, Ldone\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #48\n"
            "Ldone:\n"
            "\tb\t_epilog\n"
            "_midlabel_fn:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "Lmid:\n"
            "\tsub\tsp, sp, #48\n"
            "\tb\t_epilog\n"
            "_unsafe_prolog_fn:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20_bad\n"
            "\tsub\tsp, sp, #16\n"
            "\tb\t_epilog\n"
            "_noout_fn:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #48\n"
            "\tb\t_epilog\n"
            "_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22:\n"
            "\tstp\tx22, x21, [sp, #-32]!\n"
            "\tstp\tx20, x19, [sp, #16]\n"
            "\tret\n"
            "_OUTLINED_FUNCTION_PROLOG_x30x29x19x20_bad:\n"
            "\tmov\tx16, x0\n"
            "\tstp\tx20, x19, [sp, #-16]!\n"
            "\tret\n"
            ".subsections_via_symbols\n"
        )
        summary, rewritten = self.rewrite("".join(parts), is_macos=True, ir_path=ir_path)
        self.assertEqual(2, summary["prolog_helpers"])
        self.assertEqual(11, summary["prolog_rewritten_sites"])
        # (6 - 4) * 4 + (5 - 4) * 4 = 12 B.
        self.assertEqual(12, summary["prolog_saved_bytes_estimate"])
        self.assertEqual(6, rewritten.count("\tbl\t_pgso_osfx_prolog_0\n"))
        self.assertEqual(5, rewritten.count("\tbl\t_pgso_osfx_prolog_1\n"))
        self.assertIn(
            "_pgso_osfx_prolog_0:\n"
            "\tmov\tx16, x30\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #2, lsl #12\n"
            "\tret\tx16\n",
            rewritten,
        )
        self.assertIn(
            "_pgso_osfx_prolog_1:\n"
            "\tmov\tx16, x30\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #32\n"
            "\tret\tx16\n",
            rewritten,
        )
        # Second sub sp in _c5 stays intact.
        self.assertIn("_c5:\n\tstp\tx29, x30, [sp, #-16]!\n\tbl\t_pgso_osfx_prolog_0\n\tsub\tsp, sp, #64\n", rewritten)
        # Break-even #48 (4 eligible + blocked negative cases) stays intact.
        self.assertIn("_c11:\n\tstp\tx29, x30, [sp, #-16]!\n\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n\tsub\tsp, sp, #48\n", rewritten)
        self.assertNotIn("_pgso_osfx_prolog_0", summary["expected_cold_symbols"])

    def test_prolog_fusion_elf_large_preindex_stp(self) -> None:
        parts = []
        for i in range(5):
            parts.append(
                f'\t.section\t.text.unlikely.c{i},"ax",@progbits\n'
                f"c{i}:\n"
                "\tstp\tx29, x30, [sp, #-48]!\n"
                "\tbl\tOUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29\n"
                "\tsub\tsp, sp, #64\n"
                "\tb\tepilog\n"
                f"\t.size\tc{i}, .-c{i}\n"
            )
        # Hot section must be ignored.
        parts.append(
            '\t.section\t.text.hot.h0,"ax",@progbits\n'
            "h0:\n"
            "\tstp\tx29, x30, [sp, #-48]!\n"
            "\tbl\tOUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29\n"
            "\tsub\tsp, sp, #64\n"
            "\tb\tepilog\n"
            '\t.section\t.text.OUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29,"ax",@progbits\n'
            "OUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29:\n"
            "\tstp\tx22, x21, [sp, #16]\n"
            "\tstp\tx20, x19, [sp, #32]\n"
            "\tret\n"
            '\t.section\t".note.GNU-stack","",@progbits\n'
            "\t.addrsig\n"
        )
        summary, rewritten = self.rewrite("".join(parts), is_macos=False)
        self.assertEqual(1, summary["prolog_helpers"])
        self.assertEqual(5, summary["prolog_rewritten_sites"])
        self.assertEqual(4, summary["prolog_saved_bytes_estimate"])
        self.assertEqual(5, rewritten.count("\tbl\tpgso_osfx_prolog_0\n"))
        self.assertIn("h0:\n\tstp\tx29, x30, [sp, #-48]!\n\tbl\tOUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29\n", rewritten)

    def test_non_aarch64_assembly_is_strictly_noop(self) -> None:
        x86_att = (
            '\t.section\t.text.unlikely.f,"ax",@progbits\n'
            "f:\n\tpushq\t%rbp\n\tmovq\t%rsp, %rbp\n\tpopq\t%rbp\n\tretq\n"
        )
        x86_intel = (
            "\t.intel_syntax noprefix\n"
            "OUTLINED_FUNCTION_0:\n\tmov eax, 1\n\tmov ebx, 2\n\tret\n"
            "OUTLINED_FUNCTION_1:\n\tmov ebx, 2\n\tret\n"
        )
        for label, text in (("att", x86_att), ("intel", x86_intel)):
            with self.subTest(label=label):
                summary, rewritten = self.rewrite(text, is_macos=False)
                self.assertFalse(summary["applied"])
                self.assertEqual(0, summary["saved_text_bytes_estimate"])
                self.assertEqual(text, rewritten)

        ir_path = self.root / "x86.ll"
        ir_path.write_text(
            'target triple = "x86_64-apple-macosx15.0.0"\n'
            "define internal void @f() #0 { ret void }\n"
            "attributes #0 = { cold }\n",
            encoding="utf-8",
        )
        mac_asm = "\t.section\t__TEXT,__text,regular,pure_instructions\n_f:\n\tret\n.subsections_via_symbols\n"
        summary, rewritten = self.rewrite(mac_asm, is_macos=True, ir_path=ir_path)
        self.assertFalse(summary["applied"])
        self.assertEqual(0, summary["cold_func_descs"])
        self.assertEqual(mac_asm, rewritten)

    @unittest.skipUnless(LLVM_BIN is not None, "llvm-mc not installed")
    def test_emitted_assembly_assembles_with_llvm_mc_on_macos_and_elf(self) -> None:
        ir = (
            'target triple = "aarch64-apple-macosx15.0.0"\n'
            + "".join(f"define internal void @f{i}() #0 {{ ret void }}\n" for i in range(5))
            + "attributes #0 = { cold minsize }\n"
        )
        ir_path = self.root / "mc.ll"
        ir_path.write_text(ir, encoding="utf-8")
        mac_fns = "".join(
            f"_f{i}:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #32\n"
            f"\tstr\tx0, [sp, #16]\n"
            f"\tldr\tx8, [sp, #16]\n"
            f"\tadrp\tx9, LJTI_{i}@PAGE\n"
            f"\tadd\tx9, x9, LJTI_{i}@PAGEOFF\n"
            f"\tadr\tx10, LBB_{i}_0\n"
            "\tldrb\tw11, [x9, x8]\n"
            "\tadd\tx10, x10, x11, lsl #2\n"
            "\tbr\tx10\n"
            f"LBB_{i}_0:\n"
            "\tmov\tw0, #10\n"
            f"\tb\tLBB_{i}_end\n"
            f"LBB_{i}_1:\n"
            "\tmov\tw0, #25\n"
            f"LBB_{i}_end:\n"
            "\tadd\tsp, sp, #32\n"
            "\tb\t_OUTLINED_FUNCTION_EPILOG_TAIL_x30x29x19x20x21x22\n"
            for i in range(5)
        )
        mac_jts = "".join(
            f"LJTI_{i}:\n\t.byte\t(LBB_{i}_0-LBB_{i}_0)>>2\n\t.byte\t(LBB_{i}_1-LBB_{i}_0)>>2\n"
            for i in range(5)
        )
        mac_asm = f"""\
\t.section\t__TEXT,__text,regular,pure_instructions
\t.globl\t_main
_main:
\tstp\tx20, x19, [sp, #-32]!
\tstp\tx29, x30, [sp, #16]
\tmov\tw0, #1
\tbl\t_f0
\tmov\tw19, w0
\tadrp\tx8, _add_seven@PAGE
\tadd\tx8, x8, _add_seven@PAGEOFF
\tbl\t_OUTLINED_FUNCTION_1
\tadd\tw0, w0, w19
\tldp\tx29, x30, [sp, #16]
\tldp\tx20, x19, [sp], #32
\tret
_add_seven:
\tadd\tw0, w0, w2
\tret
{mac_fns}_OUTLINED_FUNCTION_0:
\tmov\tw1, #1
\tmov\tw2, #7
\tbr\tx8
_OUTLINED_FUNCTION_1:
\tmov\tw2, #7
\tbr\tx8
_OUTLINED_FUNCTION_PROLOG_x30x29x19x20x21x22:
\tstp\tx22, x21, [sp, #-32]!
\tstp\tx20, x19, [sp, #16]
\tret
_OUTLINED_FUNCTION_EPILOG_TAIL_x30x29x19x20x21x22:
\tldp\tx29, x30, [sp, #32]
\tldp\tx20, x19, [sp, #16]
\tldp\tx22, x21, [sp], #48
\tret
\t.section\t__TEXT,__const
{mac_jts}.subsections_via_symbols
"""
        mac_in = self.root / "mac_mc.s"
        mac_out = self.root / "mac_mc_out.s"
        mac_obj = self.root / "mac_mc.o"
        mac_in.write_text(mac_asm, encoding="utf-8")
        mac_summary = outliner_suffix.rewrite_assembly(mac_in, mac_out, is_macos=True, ir_path=ir_path)
        self.assertEqual(1, mac_summary["rewritten_helpers"])
        self.assertEqual(1, mac_summary["jt_helpers"])
        self.assertEqual(1, mac_summary["prolog_helpers"])
        subprocess.run(
            [
                str(LLVM_BIN / "llvm-mc"),
                "-triple=arm64-apple-macosx15.0.0",
                "-mcpu=apple-m1",
                "-filetype=obj",
                str(mac_out),
                "-o",
                str(mac_obj),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        outliner_suffix.verify_macho_cold_symbols(mac_obj, expected=set(mac_summary["expected_cold_symbols"]))

        cc = shutil.which("cc")
        if sys.platform == "darwin" and platform.machine() == "arm64" and cc is not None:
            mac_bin = self.root / "mac_mc_bin"
            subprocess.run([cc, "-arch", "arm64", str(mac_obj), "-o", str(mac_bin)], check=True, capture_output=True)
            res = subprocess.run([str(mac_bin)], capture_output=True)
            # _f0(1) = 25; _add_seven(25, 7) = 32; 32 + 25 = 57.
            self.assertEqual(57, res.returncode)

        elf_fns = "".join(
            f'\t.section\t.text.unlikely.f{i},"ax",@progbits\n'
            f"\t.p2align\t2\n"
            f"\t.type\tf{i},@function\n"
            f"f{i}:\n"
            "\tstp\tx29, x30, [sp, #-48]!\n"
            "\tbl\tOUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29\n"
            "\tsub\tsp, sp, #32\n"
            f"\tadrp\tx9, .LJTI_{i}\n"
            f"\tadd\tx9, x9, :lo12:.LJTI_{i}\n"
            f"\tadr\tx10, .LBB_{i}_0\n"
            "\tldrh\tw11, [x9, x0, lsl #1]\n"
            "\tadd\tx10, x10, x11, lsl #2\n"
            "\tbr\tx10\n"
            f".LBB_{i}_0:\n"
            "\tmov\tw0, #1\n"
            f"\tb\t.LBB_{i}_end\n"
            f".LBB_{i}_1:\n"
            "\tmov\tw0, #2\n"
            f".LBB_{i}_end:\n"
            "\tadd\tsp, sp, #32\n"
            "\tb\tOUTLINED_FUNCTION_EPILOG_TAIL_x19x20x21x22x30x29\n"
            f".Lfunc_end_{i}:\n"
            f"\t.size\tf{i}, .Lfunc_end_{i}-f{i}\n"
            f'\t.section\t.rodata.unlikely.f{i},"a",@progbits\n'
            f".LJTI_{i}:\n\t.hword\t(.LBB_{i}_0-.LBB_{i}_0)>>2\n\t.hword\t(.LBB_{i}_1-.LBB_{i}_0)>>2\n"
            for i in range(5)
        )
        elf_asm = f"""\
{elf_fns}\t.section\t.text.caller,"ax",@progbits
caller:
\tbl\tOUTLINED_FUNCTION_1
\tret
\t.section\t.text.OUTLINED_FUNCTION_0,"ax",@progbits
OUTLINED_FUNCTION_0:
\tmov\tw1, #1
\tmov\tw2, #7
\tbr\tx8
\t.size\tOUTLINED_FUNCTION_0, .-OUTLINED_FUNCTION_0
\t.section\t.text.OUTLINED_FUNCTION_1,"ax",@progbits
OUTLINED_FUNCTION_1:
\tmov\tw2, #7
\tbr\tx8
\t.size\tOUTLINED_FUNCTION_1, .-OUTLINED_FUNCTION_1
\t.section\t.text.OUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29,"ax",@progbits
OUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29:
\tstp\tx22, x21, [sp, #16]
\tstp\tx20, x19, [sp, #32]
\tret
\t.size\tOUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29, .-OUTLINED_FUNCTION_PROLOG_x19x20x21x22x30x29
\t.section\t.text.OUTLINED_FUNCTION_EPILOG_TAIL_x19x20x21x22x30x29,"ax",@progbits
OUTLINED_FUNCTION_EPILOG_TAIL_x19x20x21x22x30x29:
\tldp\tx20, x19, [sp, #32]
\tldp\tx22, x21, [sp, #16]
\tldp\tx29, x30, [sp], #48
\tret
\t.size\tOUTLINED_FUNCTION_EPILOG_TAIL_x19x20x21x22x30x29, .-OUTLINED_FUNCTION_EPILOG_TAIL_x19x20x21x22x30x29
\t.section\t".note.GNU-stack","",@progbits
\t.addrsig
"""
        elf_in = self.root / "elf_mc.s"
        elf_out = self.root / "elf_mc_out.s"
        elf_in.write_text(elf_asm, encoding="utf-8")
        elf_summary = outliner_suffix.rewrite_assembly(elf_in, elf_out, is_macos=False)
        self.assertEqual(1, elf_summary["rewritten_helpers"])
        self.assertEqual(1, elf_summary["jt_helpers"])
        self.assertEqual(1, elf_summary["prolog_helpers"])
        subprocess.run(
            [
                str(LLVM_BIN / "llvm-mc"),
                "-triple=aarch64-linux-musl",
                "-filetype=obj",
                str(elf_out),
                "-o",
                os.devnull,
            ],
            check=True,
            capture_output=True,
            text=True,
        )

    def _run_prolog_case(self, body: str, *, prolog_body: str | None = None, is_macos: bool = False) -> dict[str, object]:
        pbody = prolog_body or "\tstp\tx20, x19, [sp, #16]\n\tret\n"
        funcs = []
        for i in range(6):
            funcs.append(
                f"c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\tOUTLINED_FUNCTION_PROLOG_safe\n"
                "\tsub\tsp, sp, #32\n"
                f"{body}"
                "\tadd\tsp, sp, #32\n"
                "\tb\tepilog\n"
                f"\t.size\tc{i}, .-c{i}\n"
            )
        asm = (
            "\t.section\t.text.unlikely,\"ax\",@progbits\n"
            + "".join(funcs)
            + "OUTLINED_FUNCTION_PROLOG_safe:\n"
            + pbody
            + "\t.size\tOUTLINED_FUNCTION_PROLOG_safe, .-OUTLINED_FUNCTION_PROLOG_safe\n"
        )
        in_asm = self.root / "case.s"
        out_asm = self.root / "case.out.s"
        in_asm.write_text(asm, encoding="utf-8")
        return outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=is_macos)

    def test_x16_outlining_disabled_above_64_mib_text_limit(self) -> None:
        self.assertEqual(64 * 1024 * 1024, outliner_suffix.MAX_X16_OUTLINING_TEXT_BYTES)

        def build_asm(extra_text: str, extra_rodata: str = "") -> pathlib.Path:
            jt = "".join(
                f"j{i}:\n"
                "\tldrb\tw8, [x16, x17]\n"
                "\tadd\tx10, x10, x8, lsl #2\n"
                "\tbr\tx10\n"
                f"\t.size\tj{i}, .-j{i}\n"
                for i in range(4)
            )
            prologs = "".join(
                f"p{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\tOUTLINED_FUNCTION_PROLOG_safe\n"
                "\tsub\tsp, sp, #32\n"
                "\tb\tepilog\n"
                f"\t.size\tp{i}, .-p{i}\n"
                for i in range(6)
            )
            asm = (
                "\t.section\t.text.unlikely,\"ax\",@progbits\n"
                + jt
                + prologs
                + "OUTLINED_FUNCTION_PROLOG_safe:\n"
                "\tstp\tx20, x19, [sp, #16]\n"
                "\tret\n"
                "\t.text\n"
                "pad:\n"
                + extra_text
                + "\t.rodata\n"
                + extra_rodata
            )
            p = self.root / "range.s"
            p.write_text(asm, encoding="utf-8")
            return p

        out = self.root / "range.out.s"
        # Under 64 MiB (even with >64 MiB in non-executable .rodata): enabled.
        ok_summary = outliner_suffix.rewrite_assembly(
            build_asm("\t.space\t67000000\n", "\t.space\t80000000\n"),
            out,
            is_macos=False,
        )
        self.assertEqual(1, ok_summary["jt_helpers"])
        self.assertEqual(1, ok_summary["prolog_helpers"])

        # Over 64 MiB, non-constant .space, or .org in .text: fail closed.
        for label, directive in (
            ("over_64m_space", "\t.space\t67108864\n"),
            ("over_64m_zero", "\t.zero\t67108868\n"),
            ("over_64m_fill", "\t.fill\t16777216, 4, 0\n"),
            ("over_64m_p2align", "\t.p2align\t27\n"),
            ("over_64m_p2alignw", "\t.p2alignw\t27\n"),
            ("over_64m_p2alignl", "\t.p2alignl\t27\n"),
            ("nonconst_space", "\t.space\t.Lend - .Lstart\n"),
            ("org_directive", "\t.org\t0x100\n"),
            ("rept_directive", "\t.rept\t35000000\n\tnop\n\t.endr\n"),
            ("irp_directive", "\t.irp\tx, 1, 2\n\tnop\n\t.endr\n"),
            ("irpc_directive", "\t.irpc\tc, 0123\n\tnop\n\t.endr\n"),
            ("macro_directive", "\t.macro\tbigpad\n\tnop\n\t.endm\n"),
            ("upper_rept_directive", "\t.REPT\t4\n\tnop\n\t.endr\n"),
        ):
            with self.subTest(case=label):
                blocked = outliner_suffix.rewrite_assembly(build_asm(directive), out, is_macos=False)
                self.assertEqual(0, blocked["jt_helpers"], label)
                self.assertEqual(0, blocked["prolog_helpers"], label)

        # .macro defined in a non-executable section can still be invoked in .text: fail closed.
        macro_ro = outliner_suffix.rewrite_assembly(
            build_asm("", "\t.macro\tbigpad\n\tnop\n\t.endm\n"),
            out,
            is_macos=False,
        )
        self.assertEqual(0, macro_ro["jt_helpers"])
        self.assertEqual(0, macro_ro["prolog_helpers"])

        # .int (4 B) and .octa (16 B) count toward the 64 MiB executable limit.
        self.assertEqual(4, outliner_suffix._estimate_directive_bytes(".int", "0"))
        self.assertEqual(12, outliner_suffix._estimate_directive_bytes(".INT", "1, 2, 3"))
        self.assertEqual(16, outliner_suffix._estimate_directive_bytes(".octa", "0"))
        self.assertEqual(32, outliner_suffix._estimate_directive_bytes(".OCTA", "0, 1"))
        int_pad = "\t.space\t67108000\n" + "\t.int\t" + ", ".join(["0"] * 256) + "\n"
        octa_pad = "\t.space\t67108000\n" + "\t.octa\t" + ", ".join(["0"] * 64) + "\n"
        for label, extra in (("over_64m_int", int_pad), ("over_64m_octa", octa_pad)):
            with self.subTest(case=label):
                blocked = outliner_suffix.rewrite_assembly(build_asm(extra), out, is_macos=False)
                self.assertEqual(0, blocked["jt_helpers"], label)
                self.assertEqual(0, blocked["prolog_helpers"], label)

    def test_prolog_fusion_rejects_lr_uppercase_x30_bare_ret_pac_and_unsafe_helpers(self) -> None:
        # Baseline clean helper + body must fuse.
        self.assertEqual(1, self._run_prolog_case("\tadd\tx0, x0, #1\n")["prolog_helpers"])

        for label, body in (
            ("lr_read", "\tstr\tlr, [sp, #8]\n"),
            ("LR_read", "\tstr\tLR, [sp, #8]\n"),
            ("X30_read", "\tstr\tX30, [sp, #8]\n"),
            ("W30_read", "\tmov\tw0, W30\n"),
            ("bare_ret", "\tret\n"),
            ("upper_RET", "\tRET\n"),
            ("autiasp", "\tautiasp\n"),
            ("autib1716", "\tautib1716\n"),
            ("paciasp", "\tpaciasp\n"),
            ("retaa", "\tretaa\n"),
            ("retab", "\tretab\n"),
            ("braaz", "\tbraaz\tx8\n"),
            ("xpaci", "\txpaci\tx0\n"),
            ("hint_autiasp", "\thint\t#29\n"),
            ("hint_paciasp_hex", "\thint\t#0x19\n"),
        ):
            with self.subTest(body=label):
                self.assertEqual(0, self._run_prolog_case(body)["prolog_helpers"], label)

        for label, pbody in (
            ("helper_x30", "\tstp\tx29, x30, [sp, #16]\n\tret\n"),
            ("helper_X30", "\tstp\tx29, X30, [sp, #16]\n\tret\n"),
            ("helper_lr", "\tstp\tx29, lr, [sp, #16]\n\tret\n"),
            ("helper_LR", "\tstp\tx29, LR, [sp, #16]\n\tret\n"),
            ("helper_X16", "\tstp\tX16, x19, [sp, #16]\n\tret\n"),
            ("helper_W16", "\tstr\tW16, [sp, #16]\n\tret\n"),
            ("helper_paciasp", "\tpaciasp\n\tstp\tx20, x19, [sp, #16]\n\tret\n"),
        ):
            with self.subTest(helper=label):
                self.assertEqual(
                    0,
                    self._run_prolog_case("\tnop\n", prolog_body=pbody)["prolog_helpers"],
                    label,
                )

    def test_prolog_fusion_rejects_x16_read_before_write_and_allows_write_first(self) -> None:
        for label, body in (
            ("mov_from_x16", "\tmov\tx0, x16\n"),
            ("mov_from_X16", "\tmov\tx0, X16\n"),
            ("mov_from_w16", "\tmov\tw0, w16\n"),
            ("mov_from_W16", "\tmov\tw0, W16\n"),
            ("str_x16", "\tstr\tx16, [sp, #8]\n"),
            ("add_x16_rmw", "\tadd\tx16, x16, #1\n"),
            ("mov_x16_self", "\tmov\tx16, x16\n"),
            ("movk_x16", "\tmovk\tx16, #1, lsl #16\n"),
            ("ldr_from_x16_base", "\tldr\tx0, [x16]\n"),
            ("ldr_x16_from_x16_base", "\tldr\tx16, [x16, #8]\n"),
            ("ldp_x16_base", "\tldp\tx16, x0, [x16]\n"),
            ("cbz_x16", "\tcbz\tx16, .Lskip\n.Lskip:\n"),
            ("branch_bypass_def", "\tcbz\tx0, .Lread\n\tmov\tx16, #1\n.Lread:\n\tmov\tx0, x16\n"),
        ):
            with self.subTest(reject=label):
                self.assertEqual(0, self._run_prolog_case(body)["prolog_helpers"], label)

        for label, body in (
            ("adrp_then_add", "\tadrp\tx16, g\n\tadd\tx16, x16, :lo12:g\n"),
            ("mov_w16_then_read", "\tmov\tw16, #5\n\tmov\tw0, w16\n"),
            ("entry_def_across_label", "\tMOV\tX16, x0\n\tcbz\tx0, .Luse\n.Luse:\n\tmov\tx0, x16\n"),
            ("ldp_def_then_read", "\tldp\tx0, x16, [sp]\n\tmov\tx0, x16\n"),
        ):
            with self.subTest(allow=label):
                self.assertEqual(1, self._run_prolog_case(body)["prolog_helpers"], label)

    def test_prolog_fusion_rejects_svc_hvc_smc_and_mid_function_nonlocal_labels(self) -> None:
        for label, body in (
            ("svc", "\tsvc\t#0\n"),
            ("SVC_upper", "\tSVC\t#0x80\n"),
            ("hvc", "\thvc\t#0\n"),
            ("smc", "\tsmc\t#0\n"),
        ):
            with self.subTest(body=label):
                self.assertEqual(0, self._run_prolog_case(body)["prolog_helpers"], label)
            with self.subTest(helper=label):
                self.assertEqual(
                    0,
                    self._run_prolog_case("\tnop\n", prolog_body=f"{body}\tret\n")["prolog_helpers"],
                    label,
                )

        # Mid-function non-local label on ELF before `.size`: must not flush
        # `prolog_candidate` early before scanning the remainder of the function.
        elf_mid = (
            "\tadd\tx0, x0, #1\n"
            "mid_inline_label:\n"
            "\tstr\tx30, [sp, #8]\n"
        )
        elf_funcs = []
        for i in range(6):
            elf_funcs.append(
                f"c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\tOUTLINED_FUNCTION_PROLOG_safe\n"
                "\tsub\tsp, sp, #32\n"
                f"{elf_mid.replace('mid_inline_label', f'mid_inline_label_{i}')}"
                "\tadd\tsp, sp, #32\n"
                "\tb\tepilog\n"
                f"\t.size\tc{i}, .-c{i}\n"
            )
        elf_asm = (
            '\t.section\t.text.unlikely,"ax",@progbits\n'
            + "".join(elf_funcs)
            + "OUTLINED_FUNCTION_PROLOG_safe:\n\tstp\tx20, x19, [sp, #16]\n\tret\n"
            + "\t.size\tOUTLINED_FUNCTION_PROLOG_safe, .-OUTLINED_FUNCTION_PROLOG_safe\n"
        )
        in_elf = self.root / "mid_elf.s"
        out_elf = self.root / "mid_elf.out.s"
        in_elf.write_text(elf_asm, encoding="utf-8")
        self.assertEqual(
            0,
            outliner_suffix.rewrite_assembly(in_elf, out_elf, is_macos=False)["prolog_helpers"],
        )

        # Mid-function non-local label on Mach-O (fallthrough before next symbol):
        # must also reject prolog fusion fail-closed.
        mac_ir = self.root / "mid_mac.ll"
        mac_ir.write_text(
            'target triple = "arm64-apple-macosx15.0.0"\n'
            + "".join(f"define internal void @c{i}() #0 {{ ret void }}\n" for i in range(6))
            + "attributes #0 = { cold minsize }\n",
            encoding="utf-8",
        )
        mac_funcs = []
        for i in range(6):
            mac_funcs.append(
                f"_c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\t_OUTLINED_FUNCTION_PROLOG_safe\n"
                "\tsub\tsp, sp, #32\n"
                "\tadd\tx0, x0, #1\n"
                f"_mid_inline_label_{i}:\n"
                "\tstr\tx30, [sp, #8]\n"
                "\tadd\tsp, sp, #32\n"
                "\tb\t_epilog\n"
            )
        mac_asm = (
            "\t.section\t__TEXT,__text,regular,pure_instructions\n"
            + "".join(mac_funcs)
            + "_OUTLINED_FUNCTION_PROLOG_safe:\n\tstp\tx20, x19, [sp, #16]\n\tret\n"
            + ".subsections_via_symbols\n"
        )
        in_mac = self.root / "mid_mac.s"
        out_mac = self.root / "mid_mac.out.s"
        in_mac.write_text(mac_asm, encoding="utf-8")
        self.assertEqual(
            0,
            outliner_suffix.rewrite_assembly(
                in_mac, out_mac, is_macos=True, ir_path=mac_ir
            )["prolog_helpers"],
        )

        # Mach-O mid-function non-local label preceded by conditional `b.<cond>`
        # or unconditional terminators (`b`, `br`, `brk`, `udf`) inside the same
        # function before `; -- End function` must fail closed.
        for label, before_label in (
            ("b.eq", "\tcmp\tx0, #0\n\tb.eq\t_mid_inline_label_{i}\n"),
            ("b.ne", "\tcmp\tx0, #0\n\tb.ne\t_mid_inline_label_{i}\n"),
            ("b", "\tcmp\tx0, #0\n\tb.eq\t_mid_inline_label_{i}\n\tadd\tsp, sp, #32\n\tb\t_epilog\n"),
            ("br", "\tcmp\tx0, #0\n\tb.eq\t_mid_inline_label_{i}\n\tbr\tx8\n"),
            ("brk", "\tcmp\tx0, #0\n\tb.eq\t_mid_inline_label_{i}\n\tbrk\t#1\n"),
            ("udf", "\tcmp\tx0, #0\n\tb.eq\t_mid_inline_label_{i}\n\tudf\t#0\n"),
        ):
            with self.subTest(macos_mid_label=label):
                case_funcs = []
                for i in range(6):
                    case_funcs.append(
                        f"_c{i}:\n"
                        "\tstp\tx29, x30, [sp, #-16]!\n"
                        "\tbl\t_OUTLINED_FUNCTION_PROLOG_safe\n"
                        "\tsub\tsp, sp, #32\n"
                        + before_label.format(i=i)
                        + f"_mid_inline_label_{i}:\n"
                        "\tstr\tx30, [sp, #8]\n"
                        "\tadd\tsp, sp, #32\n"
                        "\tb\t_epilog\n"
                        "\t; -- End function\n"
                    )
                case_asm = (
                    "\t.section\t__TEXT,__text,regular,pure_instructions\n"
                    + "".join(case_funcs)
                    + "_OUTLINED_FUNCTION_PROLOG_safe:\n\tstp\tx20, x19, [sp, #16]\n\tret\n"
                    + "\t; -- End function\n"
                    + ".subsections_via_symbols\n"
                )
                in_case = self.root / f"mid_mac_{label.replace('.', '_')}.s"
                out_case = self.root / f"mid_mac_{label.replace('.', '_')}.out.s"
                in_case.write_text(case_asm, encoding="utf-8")
                summary = outliner_suffix.rewrite_assembly(
                    in_case, out_case, is_macos=True, ir_path=mac_ir
                )
                self.assertEqual(0, summary["prolog_helpers"], label)
                self.assertEqual(0, summary["prolog_rewritten_sites"], label)

        # Conditional `b.eq` directly before a known IR function symbol without
        # `; -- End function` falls through into the next symbol and must fail closed.
        fallthrough_funcs = []
        for i in range(6):
            fallthrough_funcs.append(
                f"_c{i}:\n"
                "\tstp\tx29, x30, [sp, #-16]!\n"
                "\tbl\t_OUTLINED_FUNCTION_PROLOG_safe\n"
                "\tsub\tsp, sp, #32\n"
                "\tcmp\tx0, #0\n"
                "\tb.eq\t_epilog\n"
            )
        fallthrough_asm = (
            "\t.section\t__TEXT,__text,regular,pure_instructions\n"
            + "".join(fallthrough_funcs)
            + "_OUTLINED_FUNCTION_PROLOG_safe:\n\tstp\tx20, x19, [sp, #16]\n\tret\n"
            + ".subsections_via_symbols\n"
        )
        in_ft = self.root / "mid_mac_beq_fallthrough.s"
        out_ft = self.root / "mid_mac_beq_fallthrough.out.s"
        in_ft.write_text(fallthrough_asm, encoding="utf-8")
        with self.subTest(macos_beq_fallthrough=True):
            self.assertEqual(
                0,
                outliner_suffix.rewrite_assembly(
                    in_ft, out_ft, is_macos=True, ir_path=mac_ir
                )["prolog_helpers"],
            )

        # PAC HINT encodings for pacia1716/pacib1716/autia1716/autib1716 read/write x16/x17.
        for label, insn in (
            ("hint_8", "\thint\t#8\n"),
            ("hint_10", "\thint\t#10\n"),
            ("hint_12", "\thint\t#12\n"),
            ("hint_14", "\thint\t#14\n"),
            ("hint_0x8", "\thint\t#0x8\n"),
            ("hint_0xa", "\thint\t#0xa\n"),
            ("hint_0xc", "\thint\t#0xc\n"),
            ("hint_0xe", "\thint\t#0xe\n"),
            ("hint_0xA", "\thint\t#0xA\n"),
        ):
            with self.subTest(pac_hint_body=label):
                self.assertEqual(0, self._run_prolog_case(insn)["prolog_helpers"], label)
            with self.subTest(pac_hint_helper=label):
                self.assertEqual(
                    0,
                    self._run_prolog_case("\tnop\n", prolog_body=f"{insn}\tret\n")["prolog_helpers"],
                    label,
                )

    def test_prolog_fusion_frame_pointer_setup_macos_elf_and_rejections(self) -> None:
        # ELF: `add x29, sp, #imm` (including hex/zero/max 12-bit and mid-helper
        # scheduling matching LLVM 22 FRAME16/FRAME0) and `mov x29, sp`.
        for label, pbody in (
            ("add_dec", "\tstp\tx20, x19, [sp, #-16]!\n\tadd\tx29, sp, #16\n\tret\n"),
            ("add_zero", "\tstp\tx20, x19, [sp, #16]\n\tadd\tx29, sp, #0\n\tret\n"),
            ("add_hex_zero", "\tstp\tx20, x19, [sp, #16]\n\tadd\tx29, sp, #0x0\n\tret\n"),
            ("add_hex", "\tstp\tx20, x19, [sp, #-80]!\n\tadd\tx29, sp, #0x50\n\tret\n"),
            ("add_hex_upper", "\tstp\tx20, x19, [sp, #-16]!\n\tadd\tx29, sp, #0X10\n\tret\n"),
            ("add_max_12bit", "\tstp\tx20, x19, [sp, #-16]!\n\tadd\tx29, sp, #4095\n\tret\n"),
            ("add_max_hex", "\tstp\tx20, x19, [sp, #-16]!\n\tadd\tx29, sp, #0xfff\n\tret\n"),
            ("add_mid_helper", "\tstp\td9, d8, [sp, #-16]!\n\tstp\tx22, x21, [sp, #32]\n\tadd\tx29, sp, #16\n\tstp\tx20, x19, [sp, #48]\n\tret\n"),
            ("add_comment", "\tstp\tx20, x19, [sp, #-16]!\n\tadd\tx29, sp, #16 // fp\n\tret\n"),
            ("add_spaces", "\tstp\tx20, x19, [sp, #-16]!\n\tadd   x29 , sp , #16\n\tret\n"),
            ("mov_fp_sp", "\tstp\tx20, x19, [sp, #16]\n\tmov\tx29, sp\n\tret\n"),
            ("mov_mid_helper", "\tstp\tx22, x21, [sp, #16]\n\tmov\tx29, sp\n\tstp\tx20, x19, [sp, #32]\n\tret\n"),
            ("mov_comment", "\tstp\tx20, x19, [sp, #16]\n\tmov\tx29, sp // fp\n\tret\n"),
            ("with_cfi_bounds", "\t.cfi_startproc\n\tstp\tx20, x19, [sp, #-16]!\n\tadd\tx29, sp, #16\n\tret\n\t.cfi_endproc\n"),
        ):
            with self.subTest(elf_allow=label):
                summary = self._run_prolog_case("\tnop\n", prolog_body=pbody)
                self.assertEqual(1, summary["prolog_helpers"], label)
                self.assertEqual(6, summary["prolog_rewritten_sites"], label)

        # Unsafe or unsupported `add`/`mov` and CFI forms must fail closed.
        for label, bad_insn in (
            ("adds", "\tadds\tx29, sp, #16\n"),
            ("add_x16_dst", "\tadd\tx16, sp, #16\n"),
            ("add_x30_dst", "\tadd\tx30, sp, #16\n"),
            ("add_x0_dst", "\tadd\tx0, sp, #16\n"),
            ("add_sp_dst", "\tadd\tsp, sp, #16\n"),
            ("add_sp_from_x29", "\tadd\tsp, x29, #16\n"),
            ("add_w29", "\tadd\tw29, sp, #16\n"),
            ("add_wsp", "\tadd\tx29, wsp, #16\n"),
            ("add_x0_src", "\tadd\tx29, x0, #16\n"),
            ("add_xzr_src", "\tadd\tx29, xzr, #16\n"),
            ("add_reg_rhs", "\tadd\tx29, sp, x0\n"),
            ("add_xzr_rhs", "\tadd\tx29, sp, xzr\n"),
            ("add_lsl_12", "\tadd\tx29, sp, #16, lsl #12\n"),
            ("add_lsl_0", "\tadd\tx29, sp, #16, lsl #0\n"),
            ("add_uxtx", "\tadd\tx29, sp, #16, uxtx\n"),
            ("add_neg", "\tadd\tx29, sp, #-16\n"),
            ("add_plus", "\tadd\tx29, sp, #+16\n"),
            ("add_no_hash", "\tadd\tx29, sp, 16\n"),
            ("add_sym", "\tadd\tx29, sp, #sym\n"),
            ("add_reloc", "\tadd\tx29, sp, #:lo12:sym\n"),
            ("add_4096", "\tadd\tx29, sp, #4096\n"),
            ("add_0x1000", "\tadd\tx29, sp, #0x1000\n"),
            ("add_octal", "\tadd\tx29, sp, #010\n"),
            ("add_double_zero", "\tadd\tx29, sp, #00\n"),
            ("add_huge_dec", f"\tadd\tx29, sp, #{'1' * 5000}\n"),
            ("add_semi_elf", "\tadd\tx29, sp, #16; mov x16, #0\n"),
            ("add_block_comment", "\tadd\tx29, sp, #16 /* c */\n"),
            ("add_upper", "\tADD\tX29, SP, #16\n"),
            ("add_fp_alias", "\tadd\tfp, sp, #16\n"),
            ("mov_x16_dst", "\tmov\tx16, sp\n"),
            ("mov_x30_dst", "\tmov\tx30, sp\n"),
            ("mov_x0_dst", "\tmov\tx0, sp\n"),
            ("mov_sp_dst", "\tmov\tsp, x29\n"),
            ("mov_x0_src", "\tmov\tx29, x0\n"),
            ("mov_xzr_src", "\tmov\tx29, xzr\n"),
            ("mov_imm", "\tmov\tx29, #0\n"),
            ("mov_w29_wsp", "\tmov\tw29, wsp\n"),
            ("mov_extra_op", "\tmov\tx29, sp, #0\n"),
            ("mov_semi_elf", "\tmov\tx29, sp; nop\n"),
            ("movs", "\tmovs\tx29, sp\n"),
            ("movk", "\tmovk\tx29, #0\n"),
            ("mov_upper", "\tMOV\tX29, SP\n"),
            ("cfi_def_cfa", "\t.cfi_def_cfa_offset 16\n\tadd\tx29, sp, #16\n"),
        ):
            with self.subTest(reject=label):
                pbody = f"\tstp\tx20, x19, [sp, #-16]!\n{bad_insn}\tret\n"
                self.assertEqual(0, self._run_prolog_case("\tnop\n", prolog_body=pbody)["prolog_helpers"], label)

        # `add x29, sp, #16` after `ret` is still rejected.
        with self.subTest(reject="after_ret"):
            pbody = "\tstp\tx20, x19, [sp, #-16]!\n\tret\n\tadd\tx29, sp, #16\n"
            self.assertEqual(0, self._run_prolog_case("\tnop\n", prolog_body=pbody)["prolog_helpers"])

        # Fixed-seed randomized check of `add` immediates and register pairs.
        rng = random.Random(0x507A1)
        regs = ("x0", "x1", "x16", "x17", "x28", "x29", "x30", "w29", "sp", "wsp", "xzr", "fp", "lr")
        for _ in range(120):
            dst = rng.choice(regs)
            src = rng.choice(regs)
            imm = rng.choice([rng.randint(-64, 8192), 0, 16, 80, 144, 4095, 4096])
            fmt = rng.choice(("dec", "hex", "shift"))
            if fmt == "hex" and imm >= 0:
                rhs = f"#{imm:#x}"
            elif fmt == "shift":
                rhs = f"#{max(imm, 0)}, lsl #12"
            else:
                rhs = f"#{imm}"
            op = rng.choice(("add", "adds", "sub"))
            insn = f"\t{op}\t{dst}, {src}, {rhs}\n"
            expected = 1 if (op == "add" and dst == "x29" and src == "sp" and fmt != "shift" and 0 <= imm <= 0xFFF) else 0
            actual = self._run_prolog_case("\tnop\n", prolog_body=f"\tstp\tx20, x19, [sp, #-16]!\n{insn}\tret\n")["prolog_helpers"]
            self.assertEqual(expected, actual, insn.strip())

        # Mach-O: LLVM 22 FRAME32 helper with `.cfi_startproc`/`.cfi_endproc` and `;` comment.
        ir_path = self.root / "mac_fp.ll"
        ir_path.write_text(
            'target triple = "aarch64-apple-macosx15.0.0"\n'
            + "".join(f"define internal i32 @f{i}(i64 %a) #0 {{ ret i32 0 }}\n" for i in range(5))
            + "attributes #0 = { cold minsize }\n",
            encoding="utf-8",
        )
        mac_fns = "".join(
            f"_f{i}:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_FRAME32_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #32\n"
            "\tldr\tx8, [x29]\n"
            "\tmov\tx9, sp\n"
            "\tsub\tx9, x29, x9\n"
            "\tcmp\tx8, x0\n"
            "\tcsel\tw0, w9, wzr, eq\n"
            "\tadd\tw0, w0, #1\n"
            "\tadd\tsp, sp, #32\n"
            "\tb\t_OUTLINED_FUNCTION_EPILOG_TAIL_x30x29x19x20x21x22\n"
            "\t; -- End function\n"
            for i in range(5)
        )
        mac_asm = (
            "\t.section\t__TEXT,__text,regular,pure_instructions\n"
            "\t.globl\t_main\n"
            "\t.p2align\t2\n"
            "_main:\n"
            "\tstp\tx29, x30, [sp, #-16]!\n"
            "\tmov\tx29, sp\n"
            "\tmov\tx0, x29\n"
            "\tbl\t_f0\n"
            "\tldp\tx29, x30, [sp], #16\n"
            "\tret\n"
            "\t; -- End function\n"
            + mac_fns
            + "\t.globl\t_OUTLINED_FUNCTION_PROLOG_FRAME32_x30x29x19x20x21x22\n"
            "\t.weak_def_can_be_hidden\t_OUTLINED_FUNCTION_PROLOG_FRAME32_x30x29x19x20x21x22\n"
            "\t.p2align\t2\n"
            "_OUTLINED_FUNCTION_PROLOG_FRAME32_x30x29x19x20x21x22: ; @PROLOG\n"
            "\t.cfi_startproc\n"
            "; %bb.0:\n"
            "\tstp\tx22, x21, [sp, #-32]!\n"
            "\tstp\tx20, x19, [sp, #16]\n"
            "\tadd\tx29, sp, #32 ; =0x20\n"
            "\tret\n"
            "\t.cfi_endproc\n"
            "\t; -- End function\n"
            "_OUTLINED_FUNCTION_EPILOG_TAIL_x30x29x19x20x21x22:\n"
            "\tldp\tx29, x30, [sp, #32]\n"
            "\tldp\tx20, x19, [sp, #16]\n"
            "\tldp\tx22, x21, [sp], #48\n"
            "\tret\n"
            "\t; -- End function\n"
            ".subsections_via_symbols\n"
        )
        mac_summary, mac_rewritten = self.rewrite(mac_asm, is_macos=True, ir_path=ir_path)
        self.assertEqual(1, mac_summary["prolog_helpers"])
        self.assertEqual(5, mac_summary["prolog_rewritten_sites"])
        self.assertEqual(4, mac_summary["prolog_saved_bytes_estimate"])
        self.assertIn(
            "_pgso_osfx_prolog_0:\n"
            "\tmov\tx16, x30\n"
            "\tbl\t_OUTLINED_FUNCTION_PROLOG_FRAME32_x30x29x19x20x21x22\n"
            "\tsub\tsp, sp, #32\n"
            "\tret\tx16\n",
            mac_rewritten,
        )
        if LLVM_BIN is not None:
            mac_out = self.root / "mac_fp_out.s"
            mac_obj = self.root / "mac_fp.o"
            mac_out.write_text(mac_rewritten, encoding="utf-8")
            subprocess.run(
                [
                    str(LLVM_BIN / "llvm-mc"),
                    "-triple=arm64-apple-macosx15.0.0",
                    "-mcpu=apple-m1",
                    "-filetype=obj",
                    str(mac_out),
                    "-o",
                    str(mac_obj),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            outliner_suffix.verify_macho_cold_symbols(mac_obj, expected=set(mac_summary["expected_cold_symbols"]))
            cc = shutil.which("cc")
            if sys.platform == "darwin" and platform.machine() == "arm64" and cc is not None:
                mac_bin = self.root / "mac_fp_bin"
                subprocess.run([cc, "-arch", "arm64", str(mac_obj), "-o", str(mac_bin)], check=True, capture_output=True)
                res = subprocess.run([str(mac_bin)], capture_output=True)
                # [x29] == caller x29 and x29 - sp == 64 (32 saved + 32 frame), plus 1 -> 65.
                self.assertEqual(65, res.returncode)
            elf_summary, elf_rewritten = self.rewrite(
                "".join(
                    f'\t.section\t.text.unlikely.e{i},"ax",@progbits\n'
                    f"e{i}:\n\tstp\tx29, x30, [sp, #-48]!\n"
                    "\tbl\tOUTLINED_FUNCTION_PROLOG_FRAME0_x19x20x21x22x30x29\n"
                    "\tsub\tsp, sp, #64\n\tb\tepilog\n"
                    f"\t.size\te{i}, .-e{i}\n"
                    for i in range(5)
                )
                + '\t.section\t.text.OUTLINED_FUNCTION_PROLOG_FRAME0_x19x20x21x22x30x29,"ax",@progbits\n'
                "OUTLINED_FUNCTION_PROLOG_FRAME0_x19x20x21x22x30x29:\n"
                "\t.cfi_startproc\n\tstp\tx22, x21, [sp, #16]\n\tmov\tx29, sp\n\tstp\tx20, x19, [sp, #32]\n\tret\n"
                "\t.cfi_endproc\n"
                '\t.section\t".note.GNU-stack","",@progbits\n',
                is_macos=False,
            )
            self.assertEqual(1, elf_summary["prolog_helpers"])
            elf_out = self.root / "elf_fp_out.s"
            elf_obj = self.root / "elf_fp.o"
            elf_out.write_text(elf_rewritten, encoding="utf-8")
            subprocess.run(
                [
                    str(LLVM_BIN / "llvm-mc"),
                    "-triple=aarch64-unknown-linux-gnu",
                    "-filetype=obj",
                    str(elf_out),
                    "-o",
                    str(elf_obj),
                ],
                check=True,
                capture_output=True,
                text=True,
            )


if __name__ == "__main__":
    unittest.main()
