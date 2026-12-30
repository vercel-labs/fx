"""Unit tests for scripts/check_split_opt_artifact.py."""

from __future__ import annotations

from collections.abc import Sequence
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import stat
import struct
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import check_forbidden_symbols as cfs
from scripts import check_split_opt_artifact as csa

REPO_ROOT = Path(__file__).resolve().parents[2]


def _align(value: int, alignment: int) -> int:
    return (value + alignment - 1) & ~(alignment - 1)


def _build_macho64(
    sections: list[tuple[str, str, int, bytes, int]],
    *,
    symbols: list[tuple[str, int, int]] = (),
) -> bytes:
    """Build a minimal 64-bit LE Mach-O image with one LC_SEGMENT_64 and optional LC_SYMTAB.

    Each section entry is `(segname, secname, vmaddr, payload_or_size_bytes, flags)`.
    Each symbol entry is `(name, n_sect_1based, n_value)`.
    """
    nsects = len(sections)
    seg_cmd_size = 72 + nsects * 80
    has_sym = bool(symbols)
    ncmds = 1 + (1 if has_sym else 0)
    sizeofcmds = seg_cmd_size + (24 if has_sym else 0)
    data_off = _align(32 + sizeofcmds, 16)

    sec_records = bytearray()
    payloads = bytearray()
    cur_off = data_off
    for segname, secname, vmaddr, content, flags in sections:
        is_zf = (flags & 0xFF) in csa.MACHO_ZEROFILL_TYPES
        if is_zf:
            fileoff = 0
        else:
            fileoff = cur_off
            payloads.extend(content)
            cur_off += len(content)
            pad = _align(cur_off, 16) - cur_off
            payloads.extend(b"\x00" * pad)
            cur_off += pad
        sec_records.extend(
            struct.pack(
                "<16s16sQQIIIIIIII",
                secname.encode("latin1")[:16],
                segname.encode("latin1")[:16],
                vmaddr,
                len(content),
                fileoff,
                4,
                0,
                0,
                flags,
                0,
                0,
                0,
            )
        )

    symtab_off = cur_off
    nlist_bytes = bytearray()
    strtab_bytes = bytearray(b"\x00")
    if has_sym:
        for name, n_sect, n_value in symbols:
            strx = len(strtab_bytes)
            strtab_bytes.extend(name.encode("utf-8") + b"\x00")
            nlist_bytes.extend(struct.pack("<IBBHQ", strx, 0x0E, n_sect, 0, n_value))
    strtab_off = symtab_off + len(nlist_bytes)

    header = struct.pack("<IIIIIIII", csa.MACHO_MAGIC_64, 0x0100000C, 0, 2, ncmds, sizeofcmds, 0, 0)
    seg_cmd = struct.pack(
        "<II16sQQQQIIII",
        csa.MACHO_LC_SEGMENT_64,
        seg_cmd_size,
        b"__TEXT",
        0x100000000,
        max(cur_off - data_off, 0x10000),
        data_off,
        len(payloads),
        5,
        5,
        nsects,
        0,
    )
    out = bytearray(header)
    out.extend(seg_cmd)
    out.extend(sec_records)
    if has_sym:
        out.extend(
            struct.pack(
                "<IIIIII",
                csa.MACHO_LC_SYMTAB,
                24,
                symtab_off,
                len(symbols),
                strtab_off,
                len(strtab_bytes),
            )
        )
    out.extend(b"\x00" * (data_off - len(out)))
    out.extend(payloads)
    out.extend(nlist_bytes)
    out.extend(strtab_bytes)
    return bytes(out)


def _build_elf64(
    sections: list[tuple[str, int, int, bytes]],
    symbols: list[tuple[str, int, int, int, int]] = (),
    *,
    e_type: int = 2,
    reloc_sections: Sequence[tuple[str, int, int]] = (),
) -> bytes:
    """Build a minimal 64-bit LE ELF image.

    `sections`: `(name, sh_type, sh_addr, content)`.
    `symbols`: `(name, st_type, st_shndx_1based, st_value, st_size)`.
    `reloc_sections`: `(name, sh_type, target_shndx_1based)` (`sh_info`).
    """
    shstrtab = bytearray(b"\x00")
    strtab = bytearray(b"\x00")

    def add_str(buf: bytearray, text: str) -> int:
        idx = len(buf)
        buf.extend(text.encode("utf-8") + b"\x00")
        return idx

    all_secs: list[tuple[int, int, int, bytes, int, int, int]] = [
        (0, 0, 0, b"", 0, 0, 0),
    ]
    for name, sh_type, sh_addr, content in sections:
        all_secs.append((add_str(shstrtab, name), sh_type, sh_addr, content, 0, 0, 0))
    for name, sh_type, target_shndx in reloc_sections:
        all_secs.append((add_str(shstrtab, name), sh_type, 0, b"\x00" * 24, 0, target_shndx, 24))

    if symbols:
        sym_bytes = bytearray(struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0))
        for name, st_type, shndx, st_value, st_size in symbols:
            sym_bytes.extend(
                struct.pack("<IBBHQQ", add_str(strtab, name), st_type, 0, shndx, st_value, st_size)
            )
        strtab_idx = len(all_secs) + 1
        all_secs.append(
            (add_str(shstrtab, ".symtab"), csa.ELF_SHT_SYMTAB, 0, bytes(sym_bytes), strtab_idx, 0, 24)
        )
        all_secs.append((add_str(shstrtab, ".strtab"), csa.ELF_SHT_STRTAB, 0, bytes(strtab), 0, 0, 0))

    shstr_idx = len(all_secs)
    all_secs.append((add_str(shstrtab, ".shstrtab"), csa.ELF_SHT_STRTAB, 0, bytes(shstrtab), 0, 0, 0))

    body = bytearray()
    cur_off = 64
    shdrs = bytearray()
    for name_off, sh_type, sh_addr, content, sh_link, sh_info, sh_entsize in all_secs:
        if sh_type == 0 or sh_type == csa.ELF_SHT_NOBITS:
            off = 0 if sh_type == 0 else cur_off
            size = len(content)
        else:
            pad = _align(cur_off, 8) - cur_off
            body.extend(b"\x00" * pad)
            cur_off += pad
            off = cur_off
            body.extend(content)
            cur_off += len(content)
            size = len(content)
        shdrs.extend(
            struct.pack(
                "<IIQQQQIIQQ",
                name_off,
                sh_type,
                0,
                sh_addr,
                off,
                size,
                sh_link,
                sh_info,
                8,
                sh_entsize,
            )
        )

    pad = _align(cur_off, 8) - cur_off
    body.extend(b"\x00" * pad)
    shoff = cur_off + pad
    e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
    ehdr = struct.pack(
        "<16sHHIQQQIHHHHHH",
        e_ident,
        e_type,
        183,
        1,
        0,
        0,
        shoff,
        0,
        64,
        0,
        0,
        64,
        len(all_secs),
        shstr_idx,
    )
    return ehdr + bytes(body) + bytes(shdrs)


def _write_fake_tool(directory: Path, name: str, body: str) -> Path:
    path = directory / name
    path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


def _make_clean_nm_output(extra: list[str] | None = None) -> str:
    lines = [
        f"000000000000{0x100 + i * 0x10:04x} t l_{sym}"
        for i, sym in enumerate(csa.PINNED_NOINLINE_SYMBOLS)
    ]
    lines.extend(
        [
            "0000000000002000 T _main",
            "0000000000002040 t l_array_list.Aligned(u8,null).append",
            "0000000000002080 t l_hash_map.Custom(u32,u64,Ctx,80).get",
            "00000000000020c0 t l_array_hash_map.Custom([]const u8,u8,Ctx,true).put",
            "0000000000002100 t l_json.Stringify.write__func_10",
            "0000000000002140 t l_Thread.spawn__func_20",
        ]
    )
    if extra:
        lines.extend(extra)
    return "\n".join(lines) + "\n"


def _make_summary(
    binary_size: int,
    *,
    hot_pct: float = 8.0,
    hot_hits: dict[str, int] | None = None,
    include_ccr: bool = True,
    skipped_sink: int = 0,
    excluded_explicit: int = 133,
    chunks: int = 2,
) -> dict[str, object]:
    passes: list[dict[str, object]] = []
    if include_ccr:
        passes.append(
            {
                "name": "compress-cold-rodata",
                "summary": {
                    "chunks": chunks,
                    "skipped_sink_auto_reachable": skipped_sink,
                    "excluded_explicit": excluded_explicit,
                },
            }
        )
    return {
        "sizes_bytes": {"output_binary": binary_size},
        "annotation": {
            "hot_pct": hot_pct,
            "hot_prefix_hits": (
                hot_hits if hot_hits is not None else {"main.main": 1, "approval_review.": 0}
            ),
        },
        "data_size_passes": passes,
    }


def _panic_payload(count: int) -> bytes:
    return b"\x00".join(csa.SIMPLE_PANIC_MESSAGES[:count]) + b"\x00"


def _make_link_map(
    *,
    obj_files: list[str] | None = None,
    sections: list[tuple[int, int, str, str]],
    symbols: list[tuple[int, int, int, str]],
) -> str:
    objs = obj_files if obj_files is not None else ["linker synthesized", "fx.o", "libcompiler_rt.tbd"]
    lines = ["# Path: fx", "# Arch: arm64", "# Object files:"]
    for i, entry in enumerate(objs):
        lines.append(f"[{i:3d}] {entry}")
    lines.extend(["# Sections:", "# Address\tSize\tSegment\tSection"])
    for addr, size, seg, sec in sections:
        lines.append(f"0x{addr:X}\t0x{size:08X}\t{seg}\t{sec}")
    lines.extend(["# Symbols:", "# Address\tSize\tFile  Name"])
    for addr, size, fidx, name in symbols:
        lines.append(f"0x{addr:X}\t0x{size:08X}\t[{fidx:3d}] {name}")
    return "\n".join(lines) + "\n"


def _run_cli(
    argv: list[str],
    *,
    tool_dir: Path | None = None,
) -> tuple[int, str, str]:
    stdout = io.StringIO()
    stderr = io.StringIO()
    missing_brew = Path("/nonexistent/llvm@22/bin/llvm-nm")
    env_patch = {"PATH": str(tool_dir) if tool_dir is not None else ""}
    with (
        mock.patch.object(cfs, "HOMEBREW_LLVM_NM", missing_brew),
        mock.patch.dict(os.environ, env_patch, clear=False),
        contextlib.redirect_stdout(stdout),
        contextlib.redirect_stderr(stderr),
    ):
        code = csa.main(argv)
    return code, stdout.getvalue(), stderr.getvalue()


class CheckedInBaselineTests(unittest.TestCase):
    def test_checked_in_baseline_schema_and_values(self) -> None:
        data = csa.read_baseline(csa.DEFAULT_BASELINE)
        self.assertIn("aarch64-macos", data)
        self.assertIn("aarch64-linux", data)
        self.assertIn("x86_64-linux", data)
        # Validate structural invariants across all baselined targets without
        # pinning exact measured byte values, so standalone baseline-sync PRs
        # only touch scripts/split_opt_artifact_baseline.json.
        for target in ("aarch64-macos", "aarch64-linux", "x86_64-linux"):
            entry = data[target]
            self.assertGreater(entry["max_binary_bytes"], 0)
            self.assertLessEqual(entry["max_hot_pct"], 10.0)
            self.assertEqual(["approval_review."], entry["allowed_zero_hot_rules"])
            self.assertIs(True, entry["require_compress_cold_rodata"])
            self.assertGreater(entry["max_rodata_excluded_explicit"], 0)
            self.assertGreaterEqual(entry["min_simple_panic"], 20)
            self.assertGreater(entry["max_writable_data_bytes"], 0)
            self.assertEqual(4_096, entry["zero_blob_min_bytes"])
            self.assertEqual(0.85, entry["zero_blob_min_ratio"])
            self.assertEqual(32_768, entry["large_function_threshold_bytes"])
            self.assertEqual(65_536, entry["large_stack_frame_threshold_bytes"])
            for name in entry["large_functions"]:
                self.assertNotIn("__func_", name)
            for name in entry["large_stack_frames"]:
                self.assertNotIn("__func_", name)
        self.assertEqual([], csa.compare_baselines(data, data))


class Arm64StackFrameTests(unittest.TestCase):
    def test_objdump_parser_handles_prolog_helper_lsl12_mov_and_branches(self) -> None:
        sample = "\n".join(
            [
                "0000000000001000 <l_core.big__func_42>:",
                "  1000:      \tstp\tx29, x30, [sp, #-0x10]!",
                "  1004:      \tbl\t0x1004 <l_core.big__func_42+0x4>",
                "  1008:      \tsub\tsp, sp, #0x51, lsl #12  ; =0x51000",
                "  100c:      \tsub\tsp, sp, #0x7f0",
                "  1010:      \tbl\t0x2000 <l_real_call>",
                "  1014:      \tsub\tsp, sp, #0x1000",
                "0000000000002000 <l_core.huge_reg>:",
                "  2000:      \tmov\tx16, #0x20000",
                "  2004:      \tmovk\tx16, #0x10",
                "  2008:      \tsub\tsp, sp, x16",
                "  200c:      \tstr\tx19, [sp, #-0x20]!",
                "  2010:      \tcbz\tx0, 0x2020",
                "  2014:      \tsub\tsp, sp, #0x400",
                "0000000000003000 <l_core.clobbered>:",
                "  3000:      \tmov\tx16, #0x20000",
                "  3004:      \tldr\tx16, [x0]",
                "  3008:      \tsub\tsp, sp, x16",
                "0000000000004000 <l_core.dead_fn>:",
                "  4000:      \tsub\tsp, sp, #0x80, lsl #12",
            ]
        ).splitlines(keepends=True)
        frames = csa.parse_arm64_objdump_frames(
            sample,
            live_stripped_names={"core.big__func_42", "core.huge_reg", "core.clobbered"},
        )
        self.assertEqual(333_824, frames["core.big"])
        self.assertEqual(0x20010 + 0x20, frames["core.huge_reg"])
        self.assertNotIn("core.clobbered", frames)
        self.assertNotIn("core.dead_fn", frames)

    def test_direct_arm64_binary_decoder_matches_expected_frame(self) -> None:
        # stp x29, x30, [sp, #-0x10]! -> 0xA9BF7BFD
        # sub sp, sp, #0x10, lsl #12  -> 0xD14043FF (65536)
        # sub sp, sp, #0x20           -> 0xD10083FF (32)
        # ret                         -> 0xD65F03C0
        # sub sp, sp, #0x100          -> 0xD10403FF (ignored after ret)
        code = struct.pack("<5I", 0xA9BF7BFD, 0xD14043FF, 0xD10083FF, 0xD65F03C0, 0xD10403FF)
        self.assertEqual(16 + 65_536 + 32, csa._decode_arm64_prologue_bytes(code, 0, 5))


class MonomorphizationTests(unittest.TestCase):
    def test_counts_distinct_generic_stems_without_nesting_overlap(self) -> None:
        names = [
            "array_list.Aligned([]const u8,null).append",
            "array_list.Aligned([]const u8,null).ensureTotalCapacity__func_3",
            "array_list.Aligned(u8,null).append.cold",
            "array_list.Aligned(u8,null).deinit",
            "std.array_list.Aligned(u32,null).append",
            "array_list.AlignedManaged(u8,null).init",
            "array_hash_map.Custom(u32,array_list.Aligned(u64,null),array_hash_map.AutoContext(u32),false).get",
            "array_hash_map.IndexHeader.alloc",
            "hash_map.Custom([]const u8,u32,Ctx,80).put",
            "hash_map.hashString",
            "json.Stringify.write__func_1",
            "json.Stringify.write__func_1.cold",
            "json.Stringify.write__func_2",
            "json.Stringify.writeStream",
            "Thread.spawn__func_5",
            "Thread.spawnWithId",
        ]
        counts = csa.count_monomorphizations(names)
        self.assertEqual(
            {
                "Thread.spawn": 1,
                "array_hash_map": 1,
                "array_list": 4,
                "hash_map": 1,
                "json.Stringify.write": 2,
            },
            counts,
        )


class BaselineRatchetTests(unittest.TestCase):
    def _base(self) -> dict[str, dict[str, object]]:
        return {
            "aarch64-macos": {
                "max_binary_bytes": 100_000,
                "max_hot_pct": 8.5,
                "allowed_zero_hot_rules": ["approval_review."],
                "require_compress_cold_rodata": True,
                "max_rodata_excluded_explicit": 150,
                "min_simple_panic": 22,
                "zero_blob_min_bytes": 4_096,
                "zero_blob_min_ratio": 0.85,
                "allowed_zero_blobs": {"pgso.overlaid_constants": 18_480},
                "max_writable_data_bytes": 8_192,
                "large_function_threshold_bytes": 32_768,
                "large_functions": {"foo.bar": 40_000},
                "large_stack_frame_threshold_bytes": 65_536,
                "large_stack_frames": {"foo.big": 70_000},
                "monomorphization_max": {
                    "Thread.spawn": 4,
                    "array_hash_map": 8,
                    "array_list": 100,
                    "hash_map": 20,
                    "json.Stringify.write": 50,
                },
            }
        }

    def test_tightening_and_adding_target_passes(self) -> None:
        old = self._base()
        new = copy.deepcopy(old)
        e = new["aarch64-macos"]
        e["max_binary_bytes"] = 99_000
        e["max_hot_pct"] = 8.0
        e["allowed_zero_hot_rules"] = []
        e["min_simple_panic"] = 23
        e["allowed_zero_blobs"] = {}
        e["large_functions"] = {"foo.bar": 39_000}
        e["large_stack_frames"] = {}
        e["monomorphization_max"]["array_list"] = 95  # type: ignore[index]
        new["aarch64-linux-musl"] = copy.deepcopy(old["aarch64-macos"])
        self.assertEqual([], csa.compare_baselines(old, new))

    def test_every_loosening_is_rejected(self) -> None:
        mutations: list[tuple[str, object]] = [
            ("remove_target", lambda d: d.pop("aarch64-macos")),
            ("max_binary_bytes", lambda d: d["aarch64-macos"].__setitem__("max_binary_bytes", 100_001)),
            ("max_hot_pct", lambda d: d["aarch64-macos"].__setitem__("max_hot_pct", 8.6)),
            ("add_zero_hot", lambda d: d["aarch64-macos"]["allowed_zero_hot_rules"].append("new.")),
            ("disable_ccr", lambda d: d["aarch64-macos"].__setitem__("require_compress_cold_rodata", False)),
            ("max_excluded", lambda d: d["aarch64-macos"].__setitem__("max_rodata_excluded_explicit", 151)),
            ("lower_panic", lambda d: d["aarch64-macos"].__setitem__("min_simple_panic", 21)),
            ("raise_blob_min", lambda d: d["aarch64-macos"].__setitem__("zero_blob_min_bytes", 8_192)),
            ("raise_blob_ratio", lambda d: d["aarch64-macos"].__setitem__("zero_blob_min_ratio", 0.9)),
            ("add_zero_blob", lambda d: d["aarch64-macos"]["allowed_zero_blobs"].__setitem__("new", 4_096)),
            ("raise_zero_blob", lambda d: d["aarch64-macos"]["allowed_zero_blobs"].__setitem__("pgso.overlaid_constants", 18_481)),
            ("max_writable", lambda d: d["aarch64-macos"].__setitem__("max_writable_data_bytes", 8_193)),
            ("raise_fn_thresh", lambda d: d["aarch64-macos"].__setitem__("large_function_threshold_bytes", 40_000)),
            ("add_large_fn", lambda d: d["aarch64-macos"]["large_functions"].__setitem__("x", 33_000)),
            ("raise_large_fn", lambda d: d["aarch64-macos"]["large_functions"].__setitem__("foo.bar", 40_004)),
            ("raise_sf_thresh", lambda d: d["aarch64-macos"].__setitem__("large_stack_frame_threshold_bytes", 70_000)),
            ("add_large_sf", lambda d: d["aarch64-macos"]["large_stack_frames"].__setitem__("y", 66_000)),
            ("raise_large_sf", lambda d: d["aarch64-macos"]["large_stack_frames"].__setitem__("foo.big", 70_016)),
            ("raise_mono", lambda d: d["aarch64-macos"]["monomorphization_max"].__setitem__("array_list", 101)),
            ("drop_mono_key", lambda d: d["aarch64-macos"]["monomorphization_max"].pop("Thread.spawn")),
        ]
        for label, mutate in mutations:
            with self.subTest(mutation=label):
                old = self._base()
                new = copy.deepcopy(old)
                mutate(new)  # type: ignore[operator]
                problems = csa.compare_baselines(old, new)
                self.assertTrue(problems, f"expected regression for {label}")

    def test_non_finite_numbers_rejected_by_is_number_read_baseline_and_compare(self) -> None:
        for bad in (float("nan"), float("inf"), float("-inf"), True, False, "1"):
            with self.subTest(is_number=bad):
                self.assertFalse(csa._is_number(bad))
        for good in (0, 1, -1, 1.5, 10**400):
            with self.subTest(is_number=good):
                self.assertTrue(csa._is_number(good))

        with tempfile.TemporaryDirectory() as td:
            for token in ("NaN", "Infinity", "-Infinity", "1e309", "-1e309"):
                path = Path(td) / f"bad-{token}.json"
                path.write_text(f'{{"aarch64-macos": {{"max_hot_pct": {token}}}}}\n', encoding="utf-8")
                with self.subTest(token=token), self.assertRaisesRegex(csa.ArtifactError, "non-(?:standard JSON constant|finite JSON float)"):
                    csa.read_baseline(path)
            bin_path = Path(td) / "fx"
            bin_path.write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 28)
            for token in ("NaN", "1e309", "-1e309"):
                sum_path = Path(td) / f"summary-{token}.json"
                sum_path.write_text(f'{{"annotation": {{"hot_pct": {token}}}}}\n', encoding="utf-8")
                with self.subTest(summary_token=token), self.assertRaisesRegex(csa.ArtifactError, "non-(?:standard JSON constant|finite JSON float)"):
                    csa.measure(target="aarch64-macos", binary=bin_path, summary_path=sum_path)
        with self.assertRaisesRegex(csa.ArtifactError, "overflows float"):
            csa._extract_summary_fields({"annotation": {"hot_pct": 10**400}})

        map_fields = (
            ("allowed_zero_blobs", "pgso.overlaid_constants"),
            ("large_functions", "foo.bar"),
            ("large_stack_frames", "foo.big"),
            ("monomorphization_max", "array_list"),
        )
        for bad in (float("nan"), float("inf"), float("-inf")):
            for field, key in map_fields:
                with self.subTest(field=field, bad=bad):
                    old = self._base()
                    new = copy.deepcopy(old)
                    new["aarch64-macos"][field][key] = bad  # type: ignore[index]
                    self.assertTrue(csa.compare_baselines(old, new))
                    bad_old = copy.deepcopy(old)
                    bad_old["aarch64-macos"][field][key] = bad  # type: ignore[index]
                    self.assertTrue(csa.compare_baselines(bad_old, old))
            for scalar in ("max_binary_bytes", "max_hot_pct", "min_simple_panic"):
                with self.subTest(scalar=scalar, bad=bad):
                    old = self._base()
                    new = copy.deepcopy(old)
                    new["aarch64-macos"][scalar] = bad  # type: ignore[index]
                    self.assertTrue(csa.compare_baselines(old, new))


class EndToEndMachoAndCliTests(unittest.TestCase):
    def _setup_fixture(
        self,
        root: Path,
        *,
        nm_obj: str | None = None,
        nm_bin: str = "0000000100000000 T __mh_execute_header\n",
        objdump_out: str = "",
        const_bytes: bytes | None = None,
        const_syms: list[tuple[int, int, str]] | None = None,
        data_bytes: bytes = b"\x01" * 256,
        text_syms: list[tuple[int, int, str]] | None = None,
        obj_files: list[str] | None = None,
        panic_count: int = 22,
        extra_binary_marker: bytes = b"",
    ) -> dict[str, Path]:
        tools = root / "bin"
        tools.mkdir(exist_ok=True)
        obj_nm_file = root / "nm_obj.txt"
        bin_nm_file = root / "nm_bin.txt"
        od_file = root / "objdump.txt"
        obj_nm_file.write_text(nm_obj if nm_obj is not None else _make_clean_nm_output(), encoding="utf-8")
        bin_nm_file.write_text(nm_bin, encoding="utf-8")
        od_file.write_text(objdump_out, encoding="utf-8")

        obj_path = root / "fx.o"
        bin_path = root / "fx"
        lmap_path = root / "fx.link.map"
        summary_path = root / "summary.json"
        baseline_path = root / "baseline.json"

        cat = shlex.quote(shutil.which("cat") or "/bin/cat")
        _write_fake_tool(
            tools,
            "llvm-nm",
            f'last=""\nfor a in "$@"; do last="$a"; done\n'
            f'case "$last" in *.o) {cat} {shlex.quote(str(obj_nm_file))} ;; '
            f'*) {cat} {shlex.quote(str(bin_nm_file))} ;; esac',
        )
        _write_fake_tool(tools, "llvm-objdump", f"{cat} {shlex.quote(str(od_file))}")

        const_payload = bytearray(const_bytes if const_bytes is not None else (b"\x41" * 64))
        const_payload.extend(b"\x00")
        const_payload.extend(_panic_payload(panic_count))
        if extra_binary_marker:
            const_payload.extend(extra_binary_marker)
        text_addr = 0x100001000
        text_size = 0x20000
        const_addr = 0x100030000
        data_addr = 0x100050000
        bss_addr = 0x100060000
        macho = _build_macho64(
            [
                ("__TEXT", "__text", text_addr, b"\xc0\x03\x5f\xd6" * 8, 0),
                ("__TEXT", "__const", const_addr, bytes(const_payload), 0),
                ("__DATA", "__data", data_addr, data_bytes, 0),
                ("__DATA", "__bss", bss_addr, b"\x00" * 65_536, 0x01),
            ]
        )
        bin_path.write_bytes(macho)
        obj_path.write_bytes(macho)

        syms: list[tuple[int, int, int, str]] = []
        if text_syms is not None:
            for rel, sz, name in text_syms:
                syms.append((text_addr + rel, sz, 1, name))
        else:
            syms.append((text_addr, 32, 1, "_main"))
        if const_syms is not None:
            for rel, sz, name in const_syms:
                syms.append((const_addr + rel, sz, 1, name))

        lmap_text = _make_link_map(
            obj_files=obj_files,
            sections=[
                (text_addr, text_size, "__TEXT", "__text"),
                (const_addr, len(const_payload), "__TEXT", "__const"),
                (data_addr, len(data_bytes), "__DATA", "__data"),
                (bss_addr, 65_536, "__DATA", "__bss"),
            ],
            symbols=syms,
        )
        lmap_path.write_text(lmap_text, encoding="utf-8")
        summary_path.write_text(json.dumps(_make_summary(len(macho)), indent=2), encoding="utf-8")
        return {
            "tools": tools,
            "obj": obj_path,
            "bin": bin_path,
            "lmap": lmap_path,
            "summary": summary_path,
            "baseline": baseline_path,
        }

    def test_init_check_write_and_regression_refusal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Include one overlaid constant blob (>= 4096, 100% zero), one ignored cold_rodata,
            # and one large function with __func_ suffix.
            const_buf = b"\x00" * 4_096 + b"\x00" * 4_096 + b"\x00" * 4_096
            const_syms = [
                (0, 4_096, "_pgso.overlaid_constants"),
                (4_096, 4_096, "_pgso.cold_rodata.0.z"),
                (8_192, 4_096, "l___anon_99999"),
            ]
            text_syms = [
                (0, 40_000, "l_core.big_fn__func_77"),
                (40_000, 100, "l_core.big_frame__func_88"),
            ]
            od = (
                "0000000100001000 <l_core.big_frame__func_88>:\n"
                "  1000:\tstp\tx29, x30, [sp, #-0x10]!\n"
                "  1004:\tsub\tsp, sp, #0x10, lsl #12\n"
            )
            fx = self._setup_fixture(
                root,
                const_bytes=const_buf,
                const_syms=const_syms,
                text_syms=text_syms,
                objdump_out=od,
            )
            common = [
                "--baseline", str(fx["baseline"]),
                "--target", "aarch64-macos",
                "--summary", str(fx["summary"]),
                "--binary", str(fx["bin"]),
                "--object", str(fx["obj"]),
                "--link-map", str(fx["lmap"]),
            ]

            # --init without --write fails.
            rc, _, err = _run_cli([*common, "--init"], tool_dir=fx["tools"])
            self.assertEqual(1, rc)
            self.assertIn("--write", err)

            # --write on missing baseline without --init fails.
            rc, _, err = _run_cli([*common, "--write"], tool_dir=fx["tools"])
            self.assertEqual(1, rc)
            self.assertIn("--init", err)

            # --init --write succeeds.
            rc, out, err = _run_cli([*common, "--init", "--write"], tool_dir=fx["tools"])
            self.assertEqual(0, rc, err)
            self.assertIn("wrote baseline", out)
            bl = csa.read_baseline(fx["baseline"])
            e = bl["aarch64-macos"]
            self.assertEqual(
                {"__TEXT,__const:__anon": 4_096, "pgso.overlaid_constants": 4_096},
                e["allowed_zero_blobs"],
            )
            self.assertEqual({"core.big_fn": 40_000}, e["large_functions"])
            self.assertEqual({"core.big_frame": 65_552}, e["large_stack_frames"])
            self.assertEqual(150, e["max_rodata_excluded_explicit"])
            self.assertEqual(8_192, e["max_writable_data_bytes"])

            # Check passes with --json.
            rc, out, err = _run_cli([*common, "--json"], tool_dir=fx["tools"])
            self.assertEqual(0, rc, err)
            payload = json.loads(out)
            self.assertTrue(payload["ok"])

            # Renumbering __func_ suffix still passes.
            fx["lmap"].write_text(
                fx["lmap"].read_text(encoding="utf-8").replace("__func_77", "__func_999"),
                encoding="utf-8",
            )
            rc, _, err = _run_cli(common, tool_dir=fx["tools"])
            self.assertEqual(0, rc, err)

            # Growing large function breaks check AND --write without mutating baseline.
            before_text = fx["baseline"].read_text(encoding="utf-8")
            fx["lmap"].write_text(
                fx["lmap"].read_text(encoding="utf-8").replace(f"0x{40_000:08X}", f"0x{40_016:08X}"),
                encoding="utf-8",
            )
            rc, _, err = _run_cli(common, tool_dir=fx["tools"])
            self.assertEqual(1, rc)
            self.assertIn("[large_functions]", err)
            rc, _, err = _run_cli([*common, "--write"], tool_dir=fx["tools"])
            self.assertEqual(1, rc)
            self.assertIn("refusing to update", err)
            self.assertEqual(before_text, fx["baseline"].read_text(encoding="utf-8"))

            # Shrinking large function allows --write to tighten baseline.
            fx["lmap"].write_text(
                fx["lmap"].read_text(encoding="utf-8").replace(f"0x{40_016:08X}", f"0x{36_000:08X}"),
                encoding="utf-8",
            )
            old_copy = root / "old.json"
            old_copy.write_text(before_text, encoding="utf-8")
            rc, _, err = _run_cli([*common, "--write"], tool_dir=fx["tools"])
            self.assertEqual(0, rc, err)
            self.assertEqual({"core.big_fn": 36_000}, csa.read_baseline(fx["baseline"])["aarch64-macos"]["large_functions"])

            # --check-baseline-against passes old -> new and fails new -> old.
            rc, _, err = _run_cli(
                ["--baseline", str(fx["baseline"]), "--check-baseline-against", str(old_copy)]
            )
            self.assertEqual(0, rc, err)
            rc, _, err = _run_cli(
                ["--baseline", str(old_copy), "--check-baseline-against", str(fx["baseline"])]
            )
            self.assertEqual(1, rc)
            self.assertIn("increased from 36000 to 40000", err)

    def test_rejects_each_violation_category(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fx = self._setup_fixture(
                root,
                nm_obj=_make_clean_nm_output(
                    [
                        "0000000000003000 t l_crypto.Sha1.final",
                        "                 U ___divtf3",
                        "0000000000003010 t l_array_list.Aligned(i64,null).append",
                    ]
                ).replace("l_core.shared.io.VerifiedDir.close", "l_core.other.fn"),
                nm_bin="0000000100000000 T __mh_execute_header\n                 U ___addtf3\n",
                const_bytes=b"\x00" * 5_000,
                const_syms=[(0, 5_000, "l_core.huge_zero")],
                data_bytes=b"\x01" * 9_000,
                obj_files=["linker synthesized", "fx.o", "/cache/libcompiler_rt.a(memcpy.o)"],
                panic_count=10,
                extra_binary_marker=b"InjectedCrash",
            )
            baseline = {
                "aarch64-macos": {
                    "max_binary_bytes": 100,
                    "max_hot_pct": 5.0,
                    "allowed_zero_hot_rules": [],
                    "require_compress_cold_rodata": True,
                    "max_rodata_excluded_explicit": 10,
                    "min_simple_panic": 22,
                    "zero_blob_min_bytes": 4_096,
                    "zero_blob_min_ratio": 0.85,
                    "allowed_zero_blobs": {},
                    "max_writable_data_bytes": 8_192,
                    "large_function_threshold_bytes": 32_768,
                    "large_functions": {},
                    "large_stack_frame_threshold_bytes": 65_536,
                    "large_stack_frames": {},
                    "monomorphization_max": {
                        "Thread.spawn": 1,
                        "array_hash_map": 1,
                        "array_list": 1,
                        "hash_map": 1,
                        "json.Stringify.write": 1,
                    },
                }
            }
            fx["baseline"].write_text(json.dumps(baseline), encoding="utf-8")
            fx["summary"].write_text(
                json.dumps(
                    _make_summary(
                        binary_size=123,
                        hot_pct=9.1,
                        hot_hits={"main.main": 1, "dead.rule.": 0},
                        skipped_sink=3,
                        excluded_explicit=25,
                    )
                ),
                encoding="utf-8",
            )
            rc, out, err = _run_cli(
                [
                    "--baseline", str(fx["baseline"]),
                    "--target", "aarch64-macos",
                    "--summary", str(fx["summary"]),
                    "--binary", str(fx["bin"]),
                    "--object", str(fx["obj"]),
                    "--link-map", str(fx["lmap"]),
                    "--json",
                ],
                tool_dir=fx["tools"],
            )
            self.assertEqual(1, rc)
            self.assertEqual("", err)
            payload = json.loads(out)
            checks = {v["check"] for v in payload["violations"]}
            self.assertEqual(
                {
                    "binary_size",
                    "forbidden_symbols",
                    "monomorphization",
                    "pinned_noinline",
                    "simple_panic",
                    "summary",
                    "writable_data",
                    "zero_blobs",
                },
                checks,
            )
            joined = "\n".join(v["message"] for v in payload["violations"])
            self.assertIn("Sha1.", joined)
            self.assertIn("__divtf3", joined)
            self.assertIn("__addtf3", joined)
            self.assertIn("InjectedCrash", joined)
            self.assertIn("libcompiler_rt.a", joined)
            self.assertIn("VerifiedDir.close", joined)
            self.assertIn("dead.rule.", joined)
            self.assertIn("skipped_sink_auto_reachable", joined)
            self.assertIn("excluded_explicit", joined)
            self.assertIn("binary size mismatch", joined)
            self.assertIn("core.huge_zero", joined)

    def test_stripped_binary_alone_rejected_and_plain_mode_skips_split_opt_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fx = self._setup_fixture(root)
            rc, _, _ = _run_cli(
                [
                    "--baseline", str(fx["baseline"]),
                    "--target", "aarch64-macos",
                    "--summary", str(fx["summary"]),
                    "--binary", str(fx["bin"]),
                    "--object", str(fx["obj"]),
                    "--link-map", str(fx["lmap"]),
                    "--init", "--write",
                ],
                tool_dir=fx["tools"],
            )
            self.assertEqual(0, rc)

            # Stripped binary without --object or --unstripped-binary must fail via require_symbols.
            rc, _, err = _run_cli(
                [
                    "--baseline", str(fx["baseline"]),
                    "--target", "aarch64-macos",
                    "--summary", str(fx["summary"]),
                    "--binary", str(fx["bin"]),
                    "--link-map", str(fx["lmap"]),
                ],
                tool_dir=fx["tools"],
            )
            self.assertEqual(1, rc)
            self.assertIn("empty_symtab", err)

            # Plain mode allows missing compress-cold-rodata, high hot_pct, and bigger binary.
            bl = csa.read_baseline(fx["baseline"])
            bl["aarch64-macos"]["max_binary_bytes"] = 1
            fx["baseline"].write_text(json.dumps(bl), encoding="utf-8")
            fx["summary"].write_text(
                json.dumps(
                    _make_summary(
                        binary_size=fx["bin"].stat().st_size,
                        hot_pct=99.0,
                        include_ccr=False,
                    )
                ),
                encoding="utf-8",
            )
            rc, _, err = _run_cli(
                [
                    "--baseline", str(fx["baseline"]),
                    "--target", "aarch64-macos",
                    "--mode", "plain",
                    "--summary", str(fx["summary"]),
                    "--binary", str(fx["bin"]),
                    "--object", str(fx["obj"]),
                    "--link-map", str(fx["lmap"]),
                ],
                tool_dir=fx["tools"],
            )
            self.assertEqual(0, rc, err)

    def test_terminal_escaping_on_stderr(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            evil = Path(tmp) / "bad\x1b[31m.json"
            rc, _, err = _run_cli(["--baseline", str(evil), "--target", "x", "--binary", str(evil)])
            self.assertEqual(1, rc)
            self.assertNotIn("\x1b", err)
            self.assertIn("\\x1b", err)


class ElfSupportTests(unittest.TestCase):
    def test_elf_rodata_zero_blob_writable_data_and_nm_print_size(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "bin"
            tools.mkdir()
            rodata = b"\x00" * 4_096 + _panic_payload(22)
            data_rel_ro = b"\x01" * 16_384
            writable_data = b"\x02" * 512
            bss = b"\x00" * 32_768
            elf_exec = _build_elf64(
                sections=[
                    (".rodata", 1, 0x401000, rodata),
                    (".data.rel.ro", 1, 0x406000, data_rel_ro),
                    (".data", 1, 0x40B000, writable_data),
                    (".bss", csa.ELF_SHT_NOBITS, 0x40C000, bss),
                ],
                symbols=[
                    ("elf.zero_blob", csa.ELF_STT_OBJECT, 1, 0x401000, 4_096),
                ],
                e_type=2,
            )
            # Also confirm ET_REL section-offset addressing works identically.
            elf_rel = _build_elf64(
                sections=[(".rodata.big", 1, 0, b"\x00" * 4_096)],
                symbols=[("rel.zero_blob", csa.ELF_STT_OBJECT, 1, 0, 4_096)],
                e_type=1,
            )
            bin_path = root / "fx"
            obj_path = root / "fx.o"
            bin_path.write_bytes(elf_exec)
            obj_path.write_bytes(elf_rel)

            wd, blobs = csa.inspect_data_sections_elf(
                elf_exec,
                bin_path,
                unstripped_data=None,
                unstripped_path=None,
                object_data=None,
                object_path=None,
                min_bytes=4_096,
                min_ratio=0.85,
            )
            self.assertEqual(512, wd)  # .data.rel.ro and .bss excluded
            self.assertIn("elf.zero_blob", blobs)

            _, rel_blobs = csa.inspect_data_sections_elf(
                _build_elf64(sections=[(".data", 1, 0x4000, b"\x01" * 16)]),
                bin_path,
                unstripped_data=None,
                unstripped_path=None,
                object_data=elf_rel,
                object_path=obj_path,
                min_bytes=4_096,
                min_ratio=0.85,
            )
            self.assertIn("rel.zero_blob", rel_blobs)

            # nm --print-size parsing including spaces and alias deduplication.
            nm_sized = "\n".join(
                [
                    "0000000000401000 000000000000a000 T foo.Big(u8, []const u8)",
                    "0000000000401000 000000000000a000 t foo.Alias",
                    "000000000040c000 0000000000000100 t foo.small",
                    "000000000040d000 0000000000010000 D foo.data_not_func",
                ]
            )
            parsed = csa.parse_nm_size_functions(nm_sized)
            self.assertEqual(0xA000, parsed["foo.Big(u8, []const u8)"])
            self.assertNotIn("foo.Alias", parsed)
            self.assertNotIn("foo.data_not_func", parsed)

            # Full CLI check on x86_64-linux skips ARM64 objdump completely.
            nm_default_file = root / "nm_def.txt"
            nm_sized_file = root / "nm_sz.txt"
            nm_default_file.write_text(_make_clean_nm_output(), encoding="utf-8")
            nm_sized_file.write_text("0000000000401000 0000000000009000 t elf.huge\n", encoding="utf-8")
            cat = shlex.quote(shutil.which("cat") or "/bin/cat")
            _write_fake_tool(
                tools,
                "llvm-nm",
                f'case "$*" in *--print-size*) {cat} {shlex.quote(str(nm_sized_file))} ;; '
                f'*) {cat} {shlex.quote(str(nm_default_file))} ;; esac',
            )
            bl_path = root / "baseline.json"
            bl_path.write_text(
                json.dumps(
                    {
                        "x86_64-linux-musl": {
                            "max_binary_bytes": 1_000_000,
                            "min_simple_panic": 22,
                            "allowed_zero_blobs": {"elf.zero_blob": 4_096},
                            "max_writable_data_bytes": 8_192,
                            "large_function_threshold_bytes": 32_768,
                            "large_functions": {},
                            "monomorphization_max": {
                                "Thread.spawn": 1,
                                "array_hash_map": 1,
                                "array_list": 1,
                                "hash_map": 1,
                                "json.Stringify.write": 1,
                            },
                        }
                    }
                ),
                encoding="utf-8",
            )
            rc, _, err = _run_cli(
                [
                    "--baseline", str(bl_path),
                    "--target", "x86_64-linux-musl",
                    "--binary", str(bin_path),
                    "--object", str(obj_path),
                ],
                tool_dir=tools,
            )
            self.assertEqual(1, rc)
            self.assertIn("elf.huge", err)

    def test_static_musl_target_helper(self) -> None:
        for musl in ("x86_64-linux", "aarch64-linux", "x86_64-linux-musl", "aarch64-linux-musl"):
            self.assertTrue(csa.is_static_musl_target(musl), musl)
        for non_musl in ("x86_64-linux-gnu", "aarch64-linux-gnu", "aarch64-macos", "x86_64-macos"):
            self.assertFalse(csa.is_static_musl_target(non_musl), non_musl)

    def test_elf_prefers_unstripped_binary_and_musl_smp_policy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "bin"
            tools.mkdir()
            stripped_bin = root / "fx"
            stripped_bin.write_bytes(
                _build_elf64(sections=[(".rodata", 1, 0x401000, _panic_payload(23))])
            )
            unstripped_bin = root / "fx.pre-strip"
            unstripped_bin.write_bytes(
                _build_elf64(
                    sections=[
                        (".rodata", 1, 0x401000, b"\x00" * 4_096 + _panic_payload(23)),
                        (".data", 1, 0x406000, b"\x01" * 64),
                    ],
                    symbols=[
                        ("pgso.overlaid_constants", csa.ELF_STT_OBJECT, 1, 0x401000, 4_096),
                    ],
                    e_type=2,
                )
            )
            raw_obj = root / "fx.o"
            raw_obj.write_bytes(
                _build_elf64(
                    sections=[(".rodata.raw", 1, 0, b"\x00" * 8_192)],
                    symbols=[("raw.only_blob", csa.ELF_STT_OBJECT, 1, 0, 8_192)],
                    e_type=1,
                )
            )
            summary_path = root / "summary.json"
            summary_path.write_text(
                json.dumps(_make_summary(stripped_bin.stat().st_size)),
                encoding="utf-8",
            )

            # Raw object has dead f128 U symbol that must NOT be inspected when --unstripped-binary is passed.
            nm_obj_file = root / "nm_obj.txt"
            nm_obj_file.write_text("                 U __addtf3\n", encoding="utf-8")
            nm_unstripped_file = root / "nm_unstripped.txt"
            nm_unstripped_file.write_text(
                "\n".join(
                    [
                        *(
                            f"000000000040{0x100 + i * 0x10:04x} t {sym}"
                            for i, sym in enumerate(csa.PINNED_NOINLINE_SYMBOLS)
                        ),
                        "0000000000402000 T main",
                        "0000000000402040 b .Lheap.SmpAllocator.thread_index",
                        "0000000000402080 t array_list.Aligned(u8,null).append",
                        "00000000004020c0 t hash_map.Custom(u32,u64,Ctx,80).get",
                        "0000000000402100 t array_hash_map.Custom([]const u8,u8,Ctx,true).put",
                        "0000000000402140 t json.Stringify.write__func_10",
                        "0000000000402180 t Thread.spawn__func_20",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            nm_sized_file = root / "nm_sized.txt"
            nm_sized_file.write_text("0000000000403000 0000000000009000 t elf.linked_big\n", encoding="utf-8")
            nm_calls = root / "nm_calls.log"
            cat = shlex.quote(shutil.which("cat") or "/bin/cat")
            _write_fake_tool(
                tools,
                "llvm-nm",
                f'echo "$*" >> {shlex.quote(str(nm_calls))}\n'
                f'case "$*" in '
                f'*--print-size*) {cat} {shlex.quote(str(nm_sized_file))} ;; '
                f'*fx.pre-strip*) {cat} {shlex.quote(str(nm_unstripped_file))} ;; '
                f'*fx.o*) {cat} {shlex.quote(str(nm_obj_file))} ;; '
                f'esac',
            )
            od_file = root / "objdump.txt"
            od_file.write_text(
                "0000000000404000 <core.linked_frame__func_7>:\n"
                "  404000:\tstp\tx29, x30, [sp, #-0x10]!\n"
                "  404004:\tsub\tsp, sp, #0x10, lsl #12\n",
                encoding="utf-8",
            )
            _write_fake_tool(tools, "llvm-objdump", f"{cat} {shlex.quote(str(od_file))}")

            # Static musl allows SmpAllocator and succeeds with --init --write --json even without --object.
            bl_path = root / "baseline.json"
            rc, out, err = _run_cli(
                [
                    "--baseline", str(bl_path),
                    "--target", "aarch64-linux",
                    "--summary", str(summary_path),
                    "--binary", str(stripped_bin),
                    "--object", str(raw_obj),
                    "--unstripped-binary", str(unstripped_bin),
                    "--init", "--write", "--json",
                ],
                tool_dir=tools,
            )
            self.assertEqual(0, rc, out or err)
            self.assertEqual("", err)
            payload = json.loads(out)
            self.assertTrue(payload["ok"])
            self.assertEqual([], payload["violations"])
            self.assertNotIn("fx.o", nm_calls.read_text(encoding="utf-8"))
            entry = csa.read_baseline(bl_path)["aarch64-linux"]
            self.assertEqual({"pgso.overlaid_constants": 4_096}, entry["allowed_zero_blobs"])
            self.assertEqual({"elf.linked_big": 0x9000}, entry["large_functions"])
            self.assertEqual({"core.linked_frame": 65_552}, entry["large_stack_frames"])
            self.assertEqual(1, entry["monomorphization_max"]["array_list"])

            # Without --object, ELF --unstripped-binary alone still initializes baseline.
            bl_only = root / "baseline_only.json"
            rc, out, err = _run_cli(
                [
                    "--baseline", str(bl_only),
                    "--target", "aarch64-linux",
                    "--summary", str(summary_path),
                    "--binary", str(stripped_bin),
                    "--unstripped-binary", str(unstripped_bin),
                    "--init", "--write",
                ],
                tool_dir=tools,
            )
            self.assertEqual(0, rc, err)

            # glibc still rejects heap.SmpAllocator. and emits valid JSON on --init --write --json.
            bl_gnu = root / "baseline_gnu.json"
            rc, out, err = _run_cli(
                [
                    "--baseline", str(bl_gnu),
                    "--target", "x86_64-linux-gnu",
                    "--summary", str(summary_path),
                    "--binary", str(stripped_bin),
                    "--unstripped-binary", str(unstripped_bin),
                    "--init", "--write", "--json",
                ],
                tool_dir=tools,
            )
            self.assertEqual(1, rc)
            self.assertEqual("", err)
            gnu_payload = json.loads(out)
            self.assertFalse(gnu_payload["ok"])
            self.assertTrue(
                any("heap.SmpAllocator." in v["message"] for v in gnu_payload["violations"])
            )
            self.assertIsNotNone(gnu_payload["measured"])
            self.assertFalse(bl_gnu.exists())

    def test_elf_zero_blobs_overlaid_dedup_reloc_skip_and_anon_preserve(self) -> None:
        self.assertEqual(".rodata:__anon", csa.normalize_data_symbol_name("__anon_10512", ".rodata"))
        self.assertEqual(".rodata:__anon", csa.normalize_data_symbol_name(".L__anon_10512", ".rodata"))
        self.assertEqual(".rodata:__anon", csa.normalize_data_symbol_name("___anon_10512", ".rodata"))
        self.assertEqual(".rodata:__anon", csa.normalize_data_symbol_name("l___anon_10512", ".rodata"))
        self.assertEqual("__anon_named", csa.normalize_data_symbol_name("__anon_named", ".rodata"))

        # ET_REL: skip relocated sections (SHT_RELA/SHT_REL) and emit overlaid section once.
        zeros_18k = b"\x00" * 18_000
        zeros_9k = b"\x00" * 9_400
        zeros_4k = b"\x00" * 4_560
        stripped = _build_elf64(sections=[(".data", 1, 0x4000, b"\x01" * 16)])
        elf_rel = _build_elf64(
            sections=[
                (".rodata.pgso.overlaid_constants", 1, 0, zeros_18k),
                (".rodata.pgso.overlaid_ptr_constants", 1, 0, zeros_9k),
                (".rodata.builtins.tools.all", 1, 0, zeros_4k),
                (".rodata.real_rel", 1, 0, zeros_4k),
            ],
            symbols=[
                ("__anon_10512", csa.ELF_STT_OBJECT, 1, 0, 18_000),
                ("__anon_16105", csa.ELF_STT_OBJECT, 1, 64, 18_000),
                ("__anon_zero", csa.ELF_STT_OBJECT, 1, 128, 0),
                ("pgso.overlaid_constants", csa.ELF_STT_OBJECT, 1, 0, 18_000),
                ("__anon_16552", csa.ELF_STT_OBJECT, 2, 0, 9_400),
                ("builtins.tools.all", csa.ELF_STT_OBJECT, 3, 0, 4_560),
                ("real.rel_blob", csa.ELF_STT_OBJECT, 4, 0, 4_560),
            ],
            reloc_sections=[
                (".rela.rodata.pgso.overlaid_ptr_constants", csa.ELF_SHT_RELA, 2),
                (".rel.rodata.builtins.tools.all", csa.ELF_SHT_REL, 3),
            ],
            e_type=1,
        )
        _, rel_blobs = csa.inspect_data_sections_elf(
            stripped,
            Path("fx"),
            unstripped_data=None,
            unstripped_path=None,
            object_data=elf_rel,
            object_path=Path("fx.o"),
            min_bytes=4_096,
            min_ratio=0.85,
        )
        self.assertEqual({"pgso.overlaid_constants", "real.rel_blob"}, set(rel_blobs))
        self.assertEqual(18_000, rel_blobs["pgso.overlaid_constants"][0])

        # ET_EXEC: merged .rodata with canonical overlaid symbol and interior offset aliases.
        elf_exec = _build_elf64(
            sections=[(".rodata", 1, 0x401000, zeros_18k + zeros_4k)],
            symbols=[
                ("__anon_alias0", csa.ELF_STT_OBJECT, 1, 0x401000, 18_000),
                ("__anon_alias1", csa.ELF_STT_OBJECT, 1, 0x401040, 18_000),
                ("pgso.overlaid_constants", csa.ELF_STT_OBJECT, 1, 0x401000, 18_000),
                ("__anon_standalone", csa.ELF_STT_OBJECT, 1, 0x401000 + 18_000, 4_560),
            ],
            e_type=2,
        )
        _, exec_blobs = csa.inspect_data_sections_elf(
            stripped,
            Path("fx"),
            unstripped_data=elf_exec,
            unstripped_path=Path("fx.pre-strip"),
            object_data=None,
            object_path=None,
            min_bytes=4_096,
            min_ratio=0.85,
        )
        self.assertEqual({"pgso.overlaid_constants", "__anon_standalone"}, set(exec_blobs))

    def test_normalize_function_name_strips_elf_section_and_local_prefixes(self) -> None:
        self.assertEqual(
            "core.main.run",
            csa.normalize_function_name(".text.unlikely..Lcore.main.run__func_42"),
        )
        self.assertEqual("core.hot", csa.normalize_function_name(".text.hot.core.hot"))
        self.assertEqual("core.plain", csa.normalize_function_name(".text..Lcore.plain"))
        self.assertEqual("core.local", csa.normalize_function_name(".Lcore.local__func_9"))

        od_lines = [
            "0000000000000000 <.text.unlikely..Lcore.big_elf__func_12>:\n",
            "  0:\tsub\tsp, sp, #0x10, lsl #12\n",
        ]
        frames = csa.parse_arm64_objdump_frames(od_lines)
        self.assertEqual({"core.big_elf": 65_536}, frames)

    def test_json_output_on_artifact_error_and_baseline_regression(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Missing --binary -> ArtifactError emitted as valid JSON.
            rc, out, err = _run_cli(["--target", "x86_64-linux", "--json"])
            self.assertEqual(1, rc)
            self.assertEqual("", err)
            payload = json.loads(out)
            self.assertFalse(payload["ok"])
            self.assertEqual(1, payload["violation_count"])
            self.assertIn("--binary", payload["violations"][0]["message"])

            # --check-baseline-against regression emits JSON with violations and problems.
            old_bl = root / "old.json"
            new_bl = root / "new.json"
            old_bl.write_text(json.dumps({"x86_64-linux": {"max_binary_bytes": 100}}), encoding="utf-8")
            new_bl.write_text(json.dumps({"x86_64-linux": {"max_binary_bytes": 200}}), encoding="utf-8")
            rc, out, err = _run_cli(
                ["--baseline", str(new_bl), "--check-baseline-against", str(old_bl), "--json"]
            )
            self.assertEqual(1, rc)
            self.assertEqual("", err)
            reg_payload = json.loads(out)
            self.assertFalse(reg_payload["ok"])
            self.assertEqual(1, len(reg_payload["violations"]))
            self.assertEqual(1, len(reg_payload["problems"]))


class StartupInflateTests(unittest.TestCase):
    def test_validate_work_dir_rejects_system_temp_and_outside_paths(self) -> None:
        for bad in ("/tmp/fx-x", "/private/tmp/fx-x", "/var/tmp/fx-x", "/var/folders/fx-x", "/"):
            with self.subTest(bad=bad):
                with self.assertRaises(csa.ArtifactError):
                    csa.validate_work_dir(Path(bad), caller_dir=REPO_ROOT)

        with tempfile.TemporaryDirectory(prefix=".tmp-csa-test-", dir=REPO_ROOT) as inside:
            resolved = csa.validate_work_dir(Path(inside) / "sub", caller_dir=Path("/nonexistent"))
            self.assertTrue(resolved.is_relative_to(REPO_ROOT.resolve()))

    def test_parse_lldb_inflate_output(self) -> None:
        syms = ["__pgso_inflate_once", "__pgso_inflate_once_ro", "pgso.ensure_cold_rodata.0"]
        ok_log = (
            "Process 123 exited with status = 0 (0x00000000)\n"
            "(lldb) breakpoint list\n"
            "1: name = '__pgso_inflate_once', locations = 1, resolved = 1, hit count = 0\n"
            "2: name = '__pgso_inflate_once_ro', locations = 1, resolved = 1, hit count = 0\n"
            "3: name = 'pgso.ensure_cold_rodata.0', locations = 1, resolved = 1, hit count = 0\n"
        )
        status, hits, unresolved = csa.parse_lldb_inflate_output(ok_log, syms)
        self.assertEqual(0, status)
        self.assertEqual([], unresolved)
        self.assertEqual({s: 0 for s in syms}, hits)

        bad_log = (
            "Process 456 exited with status = 2 (0x00000002)\n"
            "(lldb) breakpoint list\n"
            "1: name = '__pgso_inflate_once', locations = 1, resolved = 1, hit count = 3\n"
            "2: name = '__pgso_inflate_once_ro', locations = 0 (pending), hit count = 0\n"
        )
        status, hits, unresolved = csa.parse_lldb_inflate_output(bad_log, syms)
        self.assertEqual(2, status)
        self.assertEqual(3, hits["__pgso_inflate_once"])
        self.assertEqual(["__pgso_inflate_once_ro", "pgso.ensure_cold_rodata.0"], unresolved)

    def test_run_startup_inflate_check_requires_work_dir_and_handles_hits(self) -> None:
        with tempfile.TemporaryDirectory(prefix=".tmp-csa-inflate-", dir=REPO_ROOT) as tmp:
            work = Path(tmp) / "work"
            unstripped = Path(tmp) / "fx.pre-strip"
            unstripped.write_bytes(b"bin")
            unstripped.chmod(0o755)
            bin_path = Path(tmp) / "fx"
            bin_path.write_bytes(_build_macho64([("__TEXT", "__text", 0x1000, b"\x00" * 4, 0)]))
            bl = Path(tmp) / "bl.json"
            bl.write_text(json.dumps({"aarch64-macos": {"require_compress_cold_rodata": True}}))

            with self.assertRaisesRegex(csa.ArtifactError, "--work-dir"):
                csa.check(
                    target="aarch64-macos",
                    binary=bin_path,
                    baseline_path=bl,
                    check_startup_inflate=True,
                )
            with self.assertRaisesRegex(csa.ArtifactError, "split-opt"):
                csa.check(
                    target="aarch64-macos",
                    binary=bin_path,
                    baseline_path=bl,
                    mode="plain",
                    check_startup_inflate=True,
                    work_dir=work,
                )

            seen_lldb: list[tuple[list[str], dict[str, str] | None]] = []

            def make_fake_run(hit_on_status: int):
                def fake_run(cmd, *, timeout_s, cwd=None, env=None, **_kwargs):
                    name = Path(cmd[0]).name
                    if name == "codesign" and "-d" in cmd:
                        return subprocess.CompletedProcess(
                            cmd, 0, stdout="", stderr="com.apple.security.get-task-allow"
                        )
                    if name.startswith("python"):
                        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                    if name == "lldb":
                        seen_lldb.append((list(cmd), dict(env) if env is not None else None))
                        run_arg = next(a for a in cmd if a.startswith("run"))
                        cnt = hit_on_status if "status" in run_arg else 0
                        out = (
                            "Process 1 exited with status = 0 (0x00000000)\n"
                            "(lldb) breakpoint list\n"
                            "1: name = '__pgso_inflate_once', locations = 1, resolved = 1, hit count = 0\n"
                            "2: name = '__pgso_inflate_once_ro', locations = 1, resolved = 1, hit count = 0\n"
                            f"3: name = 'pgso.ensure_cold_rodata.0', locations = 1, resolved = 1, hit count = {cnt}\n"
                        )
                        return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

                return fake_run

            with (
                mock.patch.object(csa.sys, "platform", "darwin"),
                mock.patch.object(csa, "find_lldb", return_value="/usr/bin/lldb"),
                mock.patch.object(csa.shutil, "which", return_value="/usr/bin/codesign"),
                mock.patch.object(csa.child_process, "run", side_effect=make_fake_run(0)),
            ):
                results, violations = csa.run_startup_inflate_check(
                    unstripped, work, chunks=1, nm_tool=None, require_ccr=True
                )
            self.assertEqual([], violations)
            self.assertEqual(5, len(results))
            expected_fx_home = work / "inflate-home" / ".fx"
            self.assertTrue(expected_fx_home.is_dir())
            for lldb_cmd, lldb_env in seen_lldb:
                run_arg = next(a for a in lldb_cmd if a.startswith("run"))
                self.assertIsNotNone(lldb_env)
                if lldb_env is None:
                    self.fail("expected lldb env")
                if run_arg == "run status":
                    self.assertEqual(str(expected_fx_home), lldb_env.get("FX_HOME"))
                    self.assertIn(
                        f"settings set target.env-vars FX_HOME={expected_fx_home}",
                        lldb_cmd,
                    )
                else:
                    self.assertNotIn("FX_HOME", lldb_env)

            with (
                mock.patch.object(csa.sys, "platform", "darwin"),
                mock.patch.object(csa, "find_lldb", return_value="/usr/bin/lldb"),
                mock.patch.object(csa.shutil, "which", return_value="/usr/bin/codesign"),
                mock.patch.object(csa.child_process, "run", side_effect=make_fake_run(2)),
            ):
                _, violations = csa.run_startup_inflate_check(
                    unstripped, work, chunks=1, nm_tool=None, require_ccr=True
                )
            self.assertEqual(1, len(violations))
            self.assertIn("pgso.ensure_cold_rodata.0=2", violations[0].message)


class LlvmBinResolutionTests(unittest.TestCase):
    def test_llvm_bin_preferred_over_homebrew_and_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pinned = root / "pinned"
            brew = root / "brew"
            path_dir = root / "path"
            empty = root / "empty"
            for directory in (pinned, brew, path_dir, empty):
                directory.mkdir()

            tools = ("llvm-nm", "llvm-objdump", "llvm-readelf")
            for directory in (pinned, brew, path_dir):
                for name in tools:
                    _write_fake_tool(directory, name, "exit 0")

            with (
                mock.patch.object(cfs, "HOMEBREW_LLVM_NM", brew / "llvm-nm"),
                mock.patch.dict(os.environ, {"PATH": str(path_dir)}, clear=False),
            ):
                self.assertEqual(str(pinned / "llvm-nm"), csa.find_nm_tool(llvm_bin=pinned))
                self.assertEqual(str(pinned / "llvm-objdump"), csa.find_objdump_tool(llvm_bin=pinned))
                self.assertEqual(str(pinned / "llvm-readelf"), csa.find_readelf_tool(llvm_bin=pinned))

                # Falls back cleanly to Homebrew when llvm_bin is None or lacks the tool.
                self.assertEqual(str(brew / "llvm-nm"), csa.find_nm_tool())
                self.assertEqual(str(brew / "llvm-objdump"), csa.find_objdump_tool())
                self.assertEqual(str(brew / "llvm-readelf"), csa.find_readelf_tool())
                self.assertEqual(str(brew / "llvm-nm"), csa.find_nm_tool(llvm_bin=empty))
                self.assertEqual(str(brew / "llvm-objdump"), csa.find_objdump_tool(llvm_bin=empty))
                self.assertEqual(str(brew / "llvm-readelf"), csa.find_readelf_tool(llvm_bin=empty))

                # Non-executable file in llvm_bin is ignored in favor of Homebrew/PATH.
                nonexec = root / "nonexec"
                nonexec.mkdir()
                for name in tools:
                    (nonexec / name).write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                self.assertEqual(str(brew / "llvm-nm"), csa.find_nm_tool(llvm_bin=nonexec))
                self.assertEqual(str(brew / "llvm-objdump"), csa.find_objdump_tool(llvm_bin=nonexec))
                self.assertEqual(str(brew / "llvm-readelf"), csa.find_readelf_tool(llvm_bin=nonexec))

            # Without Homebrew, falls back cleanly to PATH when llvm_bin is None.
            missing_brew = root / "no-brew" / "llvm-nm"
            with (
                mock.patch.object(cfs, "HOMEBREW_LLVM_NM", missing_brew),
                mock.patch.dict(os.environ, {"PATH": str(path_dir)}, clear=False),
            ):
                self.assertEqual(str(path_dir / "llvm-nm"), csa.find_nm_tool())
                self.assertEqual(str(path_dir / "llvm-objdump"), csa.find_objdump_tool())
                self.assertEqual(str(path_dir / "llvm-readelf"), csa.find_readelf_tool())

    def test_check_and_cli_thread_llvm_bin(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fx = EndToEndMachoAndCliTests()._setup_fixture(root)
            pinned = fx["tools"]

            decoy = root / "decoy"
            decoy.mkdir()
            for name in ("llvm-nm", "llvm-objdump", "llvm-readelf"):
                _write_fake_tool(decoy, name, 'echo "wrong tool" >&2; exit 99')

            rc, _, err = _run_cli(
                [
                    "--baseline", str(fx["baseline"]),
                    "--target", "aarch64-macos",
                    "--summary", str(fx["summary"]),
                    "--binary", str(fx["bin"]),
                    "--object", str(fx["obj"]),
                    "--link-map", str(fx["lmap"]),
                    "--llvm-bin", str(pinned),
                    "--init", "--write",
                ],
                tool_dir=decoy,
            )
            self.assertEqual(0, rc, err)

            with (
                mock.patch.object(cfs, "HOMEBREW_LLVM_NM", decoy / "llvm-nm"),
                mock.patch.dict(os.environ, {"PATH": str(decoy)}, clear=False),
            ):
                report = csa.check(
                    target="aarch64-macos",
                    binary=fx["bin"],
                    object_path=fx["obj"],
                    summary_path=fx["summary"],
                    link_map=fx["lmap"],
                    baseline_path=fx["baseline"],
                    llvm_bin=pinned,
                )
            self.assertTrue(report.ok, report.violations)


if __name__ == "__main__":
    unittest.main()

