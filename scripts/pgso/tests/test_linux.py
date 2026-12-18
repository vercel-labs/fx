from __future__ import annotations

import json
import os
import pathlib
import shlex
import tempfile
import types
import time
import unittest
from unittest import mock

from scripts.pgso import linux, macos, platforms
from scripts.pgso.model import PgsoError, sha256_file, size_gate
from scripts.pgso.pipeline import PipelinePaths
from scripts.pgso.runner import CommandResult
from scripts.zig_imports import display

# `llvm-readelf --file-header --program-headers --wide` of a static musl fx
# control, trimmed to the lines the layout reads.
CONTROL_HEADERS = """ELF Header:
  Class:                             ELF64
  OS/ABI:                            UNIX - System V
  Type:                              EXEC (Executable file)
  Machine:                           AArch64

Program Headers:
  Type           Offset   VirtAddr           PhysAddr           FileSiz  MemSiz   Flg Align
  PHDR           0x000040 0x0000000001000040 0x0000000001000040 0x0001c0 0x0001c0 R   0x8
  LOAD           0x000000 0x0000000001000000 0x0000000001000000 0x0ee670 0x0ee670 R   0x10000
  LOAD           0x0ee670 0x00000000010fe670 0x00000000010fe670 0x94a918 0x94a918 R E 0x10000
  LOAD           0xa38f88 0x0000000001a58f88 0x0000000001a58f88 0x000038 0x000078 RW  0x10000
  LOAD           0xa38fc0 0x0000000001a68fc0 0x0000000001a68fc0 0x006aa0 0x077f3f RW  0x10000
  TLS            0xa38f88 0x0000000001a48f88 0x0000000001a48f88 0x000000 0x04001c R   0x8
  GNU_RELRO      0xa38f88 0x0000000001a58f88 0x0000000001a58f88 0x000038 0x000078 R   0x1
  GNU_STACK      0x000000 0x0000000000000000 0x0000000000000000 0x000000 0x1000000 RW  0x0
"""
CONTROL_SECTIONS = "  [ 1] .rodata PROGBITS\n  [ 2] .text PROGBITS\n"


class LinuxPlatformTests(unittest.TestCase):
    def setUp(self) -> None:
        # Zig's --verbose-link prints link paths without quotes, so a link input
        # under a path with whitespace cannot be read back; keep the root free of it.
        parent = "/tmp" if any(c.isspace() for c in tempfile.gettempdir()) else None
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="fx-pgso-linux-", dir=parent)
        self.root = pathlib.Path(self.temporary_directory.name)
        self.paths = PipelinePaths.create(self.root / "run")

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def toolchain(self) -> types.SimpleNamespace:
        return types.SimpleNamespace(
            zig=self.root / "zig",
            llvm_profdata=self.root / "llvm-profdata",
            profile_runtime=self.root / "libclang_rt.profile.a",
            tools=linux.Tools(ld_lld=self.root / "llvm" / "ld.lld", readelf=self.root / "llvm" / "llvm-readelf"),
            platform=linux.ARM64,
            target=linux.ARM64.TARGET,
        )

    def write_control_link(self, *, inputs: tuple[pathlib.Path, ...]) -> list[str]:
        for item in inputs:
            item.write_bytes(item.name.encode())
        argv = [
            "ld.lld", "--entry", "_start", "-z", "stack-size=16777216", "--gc-sections", "-s", "-static",
            str(inputs[0]), "/cache/fx_zcu.o", *map(str, inputs[1:]), "-o", "/cache/fx",
        ]
        result = CommandResult(
            argv=("zig", "build"),
            returncode=0,
            stdout="",
            stderr="ld.lld -r /cache/partial.o -o /cache/partial\n" + " ".join(argv) + "\n",
            elapsed_seconds=1.0,
        )
        with mock.patch.object(linux, "sha256_file", side_effect=lambda path: sha256_file(path) if path.exists() else "missing"):
            linux.record_control_build(self.toolchain(), result, self.paths)
        return argv

    def test_an_os_release_that_is_not_utf_8_is_a_pgso_error(self) -> None:
        # The deep review of #4661: UnicodeDecodeError was not caught, so a
        # bad /etc/os-release ended the run in a traceback.
        def undecodable(*_args: object, **_kwargs: object) -> str:
            return b"PRETTY_NAME=\xff".decode("utf-8")

        with mock.patch.object(linux.pathlib.Path, "read_text", undecodable):
            with self.assertRaises(PgsoError) as raised:
                linux.os_versions(None)
        self.assertEqual("could not read /etc/os-release", str(raised.exception))

    def test_the_registry_selects_each_linux_architecture(self) -> None:
        self.assertIs(linux.ARM64, platforms.for_target("aarch64-linux"))
        self.assertIs(linux.X86_64, platforms.for_target("x86_64-linux"))
        self.assertEqual("Linux x86_64", linux.X86_64.DISPLAY_NAME)

    def test_each_platform_has_its_own_size_ceiling(self) -> None:
        self.assertEqual(8.750, macos.SIZE_CEILING_MIB)
        self.assertEqual(9.000, linux.ARM64.SIZE_CEILING_MIB)
        self.assertEqual(11.500, linux.X86_64.SIZE_CEILING_MIB)

    def test_each_ceiling_leaves_the_preferred_headroom_over_main_s_measured_candidate(self) -> None:
        # main's candidates at d3f305044d, from the validate-only release run 46585558237.
        for name, size_bytes, ceiling_mib in (
            ("macOS arm64", 8_677_904, macos.SIZE_CEILING_MIB),
            ("Linux arm64", 8_984_864, linux.ARM64.SIZE_CEILING_MIB),
            ("Linux x86_64", 11_545_272, linux.X86_64.SIZE_CEILING_MIB),
        ):
            with self.subTest(platform=name):
                evidence = size_gate(size_bytes, ceiling_mib)
                self.assertTrue(
                    evidence.preferred_headroom_met,
                    f"{name}: {evidence.headroom_mib:.3f} MiB under the {ceiling_mib:.3f} MiB ceiling",
                )

    def test_each_linux_ceiling_leaves_the_preferred_headroom_over_the_hooks_candidate(self) -> None:
        # vercel-labs/fx#2146's candidates at 46bdc05012, the change that adds user hooks.
        for name, size_bytes, ceiling_mib in (
            ("Linux arm64", 8_282_912, linux.ARM64.SIZE_CEILING_MIB),
            ("Linux x86_64", 10_622_344, linux.X86_64.SIZE_CEILING_MIB),
        ):
            with self.subTest(platform=name):
                evidence = size_gate(size_bytes, ceiling_mib)
                self.assertTrue(
                    evidence.preferred_headroom_met,
                    f"{name}: {evidence.headroom_mib:.3f} MiB under the {ceiling_mib:.3f} MiB ceiling",
                )

    def test_every_platform_provides_what_the_pipeline_reads(self) -> None:
        names = (
            "TARGET", "DISPLAY_NAME", "HOST_ARCH", "LIBLLVM_NAME", "SIZE_CEILING_MIB", "CONTROL_BUILD_FLAGS",
            "STARTUP_SCENARIOS", "STARTUP_EXCLUDE_SCENARIOS", "ZIG_CC_LINK_FLAGS", "check_host", "discover_tools",
            "os_versions", "record_control_build", "external_control_strip_argv",
            "read_control_identity", "control_identity_from_evidence", "link_instrumented",
            "public_api_flags", "prepare_candidate_bitcode", "candidate_object_flags", "link_candidate_binary",
            "inspect_candidate", "candidate_evidence",
        )
        for platform in (macos, linux.ARM64, linux.X86_64):
            for name in names:
                with self.subTest(platform=platform.TARGET, name=name):
                    self.assertTrue(hasattr(platform, name))

    def test_zig_cc_links_for_the_toolchain_target(self) -> None:
        toolchain = self.toolchain()
        toolchain.target = linux.X86_64.TARGET
        argv = linux._zig_cc_argv(toolchain, (self.root / "a.o",), self.root / "out")
        self.assertEqual("x86_64-linux", argv[argv.index("-target") + 1])

    def test_elf_layout_fields_stay_on_their_line(self) -> None:
        headers = CONTROL_HEADERS.replace("  Type:                              EXEC (Executable file)\n", "  Type:\n")
        self.assertIsNone(linux.parse_elf_layout(headers, "", CONTROL_SECTIONS)["type"])

    def test_elf_layout_reading_is_linear_on_blank_lines(self) -> None:
        # An indent that may cross lines retries every later blank line from
        # each line start, which is quadratic: seconds at this size.
        start = time.perf_counter()
        layout = linux.parse_elf_layout(" \n" * 40_000 + CONTROL_HEADERS, "", CONTROL_SECTIONS)
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")
        self.assertEqual("AArch64", layout["machine"])

    def test_elf_layout_reads_the_static_control_contract(self) -> None:
        layout = linux.parse_elf_layout(CONTROL_HEADERS, "", CONTROL_SECTIONS)

        self.assertEqual("ELF64", layout["class"])
        self.assertEqual("EXEC (Executable file)", layout["type"])
        self.assertEqual("AArch64", layout["machine"])
        self.assertEqual(
            ["PHDR", "LOAD", "LOAD", "LOAD", "LOAD", "TLS", "GNU_RELRO", "GNU_STACK"],
            layout["segment_types"],
        )
        self.assertEqual("0x0000000001000000", layout["first_load_vaddr"])
        self.assertEqual({"memsz": "0x1000000", "flags": "RW"}, layout["gnu_stack"])
        self.assertFalse(layout["has_interp"])
        self.assertFalse(layout["has_dynamic"])
        self.assertTrue(layout["has_tls"])
        self.assertFalse(layout["has_notes"])
        self.assertEqual([], layout["profile_sections"])

    def link_instrumented_with_sections(self, sections: str) -> None:
        paths = types.SimpleNamespace(
            selector="seed", root=pathlib.Path("/tmp"), logs=pathlib.Path("/tmp"),
            instrumented_object=pathlib.Path("/tmp/fx.o"), instrumented_binary=pathlib.Path("/tmp/fx"),
        )
        toolchain = types.SimpleNamespace(profile_runtime=pathlib.Path("/tmp/rt.a"))
        with mock.patch.object(linux, "_zig_cc_argv", return_value=("cc",)), \
                mock.patch.object(linux, "run_checked"), \
                mock.patch.object(linux, "_require_nonempty_file"), \
                mock.patch.object(linux, "_readelf", return_value=sections):
            linux.link_instrumented(toolchain, paths, {})

    def test_instrumented_profile_sections_match_whole_names(self) -> None:
        table = (
            "Section Headers:\n"
            "  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al\n"
            "  [ 0]                   NULL            0000000000000000 000000 000000 00      0   0  0\n"
            "  [ 1] .text             PROGBITS        0000000000001000 001000 000100 00  AX  0   0 16\n"
            "  [ 2] {cnts}   PROGBITS        0000000000002000 002000 000010 00  WA  0   0  8\n"
            "  [ 3] {data}   PROGBITS        0000000000002010 002010 000010 00  WA  0   0  8\n"
        )
        self.link_instrumented_with_sections(table.format(cnts="__llvm_prf_cnts", data="__llvm_prf_data"))
        for cnts, data in (
            ("__llvm_prf_cnts_x", "__llvm_prf_data_x"),
            ("__llvm_prf_cnts", ".rodata.__llvm_prf_data"),
        ):
            with self.subTest(cnts=cnts, data=data), self.assertRaisesRegex(PgsoError, "lacks profile sections"):
                self.link_instrumented_with_sections(table.format(cnts=cnts, data=data))
        # A row with no name gives its type, which is no profile section.
        with self.assertRaisesRegex(PgsoError, "lacks profile sections"):
            self.link_instrumented_with_sections(table.format(cnts="               ", data="__llvm_prf_data"))
        # A name that only mentions a section, outside the table, does not count.
        with self.assertRaisesRegex(PgsoError, "lacks profile sections"):
            self.link_instrumented_with_sections(
                table.format(cnts=".text.1", data=".text.2") + "Key: __llvm_prf_cnts __llvm_prf_data\n"
            )
        # The layout lists the profile sections by their whole names.
        layout = linux.parse_elf_layout(CONTROL_HEADERS, "", table.format(cnts="__llvm_prf_cnts_x", data=".data"))
        self.assertEqual(["__llvm_prf_cnts_x"], layout["profile_sections"])

    def test_candidate_must_match_the_control_layout_without_profile_sections(self) -> None:
        control = {"elf_layout": linux.parse_elf_layout(CONTROL_HEADERS, "", CONTROL_SECTIONS)}
        same = dict(control["elf_layout"])
        with mock.patch.object(linux, "read_elf_layout", return_value=same):
            metadata = linux.inspect_candidate(self.toolchain(), self.paths, control)
        self.assertEqual({"elf_layout": same}, linux.candidate_evidence(metadata))

        for change, message in (
            ({"has_notes": True}, "differs from the control"),
            ({"gnu_stack": {"memsz": "0x20000", "flags": "RW"}}, "differs from the control"),
            ({"profile_sections": ["__llvm_prf_cnts"]}, "retains an LLVM profile section"),
        ):
            with self.subTest(change=change), mock.patch.object(
                linux, "read_elf_layout", return_value={**same, **change}
            ), self.assertRaisesRegex(PgsoError, message):
                linux.inspect_candidate(self.toolchain(), self.paths, control)

    def test_control_identity_round_trips_through_evidence(self) -> None:
        layout = linux.parse_elf_layout(CONTROL_HEADERS, "", CONTROL_SECTIONS)
        self.assertEqual({"elf_layout": layout}, linux.control_identity_from_evidence({"elf_layout": layout, "sha256": "x"}))
        with self.assertRaisesRegex(PgsoError, "ELF layout is invalid"):
            linux.control_identity_from_evidence({"minimum_macos": "15.0"})

    def test_control_build_records_its_final_link_and_input_hashes(self) -> None:
        crt1, libc = self.root / "crt1.o", self.root / "libc.a"
        argv = self.write_control_link(inputs=(crt1, libc))

        record = json.loads((self.paths.logs / "control-link.json").read_text())
        self.assertEqual(argv, record["argv"])
        self.assertEqual("/cache/fx_zcu.o", record["zig_object"])
        self.assertEqual({str(crt1): sha256_file(crt1), str(libc): sha256_file(libc)}, record["inputs"])

        for stderr, message in (
            ("ld.lld -r /cache/partial.o -o /cache/partial\n", "one final ld.lld link, found 0"),
            ("ld.lld /cache/fx_zcu.o -o a\nld.lld /cache/fx_zcu.o -o b\n", "found 2"),
            ("ld.lld /cache/x.o -o /cache/fx\n", "one Zig object"),
        ):
            with self.subTest(message=message), self.assertRaisesRegex(PgsoError, message):
                linux.record_control_build(
                    self.toolchain(),
                    CommandResult(("zig",), 0, "", stderr, 1.0),
                    self.paths,
                )

    def test_control_link_is_first_when_the_other_build_cached_the_runtime(self) -> None:
        libc = self.root / "libc.a"
        libc.write_bytes(b"runtime")
        argv = ["ld.lld", "-static", "-o", "/cache/fx", "/cache/fx_zcu.o", str(libc)]
        link = " ".join(argv)
        stderr = "   +- compile exe fx safe x86_64-linux failure\nerror: " + link + "\n"
        linux.record_control_build(self.toolchain(), CommandResult(("zig", "build"), 0, "", stderr, 1.0), self.paths)
        record = json.loads((self.paths.logs / "control-link.json").read_text())
        self.assertEqual(argv, record["argv"])
        self.assertEqual({str(libc): sha256_file(libc)}, record["inputs"])

        for text, count in (
            (stderr + link, 2),
            ("error: ld.lld -r /cache/part.o -o /cache/partial", 0),
            ("error: failed to run " + link, 0),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(PgsoError, f"found {count}"):
                linux.record_control_build(self.toolchain(), CommandResult(("zig", "build"), 0, "", text, 1.0), self.paths)

    def test_control_link_ignores_mid_line_mentions_in_verbose_build_logs(self) -> None:
        archive = "error: ar rcs /cache/libc.a " + "/cache/input.o " * 10000
        command = "ld.lld -static /cache/fx_zcu.o -o /cache/fx"
        text = f"{archive}\r\nerror: failed to run {command}\nerror: ld.lld -r x.o -o y.o\r\n\terror: {command}"
        self.assertEqual(shlex.split(command), linux._final_link(text))
        for separator in ("\n", "\r", "\r\n", "\u2028"):
            with self.subTest(separator=separator), self.assertRaisesRegex(PgsoError, "found 2"):
                linux._final_link(text + separator + command)

    def test_relink_swaps_only_the_zig_object_and_output(self) -> None:
        crt1, libc = self.root / "crt1.o", self.root / "libc.a"
        self.write_control_link(inputs=(crt1, libc))
        runtime = self.root / "libclang_rt.profile.a"

        argv = linux.relink_argv(
            self.toolchain(),
            self.paths,
            self.root / "instrumented.o",
            self.root / "instrumented",
            flags=("-u", "__llvm_profile_runtime"),
            inputs=(runtime,),
        )

        self.assertEqual(
            [
                str(self.root / "llvm" / "ld.lld"), "--entry", "_start", "-z", "stack-size=16777216",
                "--gc-sections", "-s", "-static", str(crt1), str(self.root / "instrumented.o"), str(runtime),
                str(libc), "-u", "__llvm_profile_runtime", "-o", str(self.root / "instrumented"),
            ],
            argv,
        )
        libc.write_bytes(b"rebuilt")
        with self.assertRaisesRegex(PgsoError, "control link input changed"):
            linux.relink_argv(self.toolchain(), self.paths, self.root / "o", self.root / "b")

    def test_a_control_link_input_that_cannot_be_checked_is_a_pgso_error(self) -> None:
        # The deep review of #4791: _control_link checked each input with
        # is_file() and its hash outside any OSError handler, so an input in a
        # folder without search permission ended the run in a traceback.
        crt1 = self.root / "crt1.o"
        libc = self.root / "libc\x1b[2J\u202e.a"
        self.write_control_link(inputs=(crt1, libc))
        for method in ("is_file", "open"):
            with self.subTest(method=method):
                real = getattr(pathlib.Path, method)

                def denied(path, *args, _real=real, **kwargs):
                    if path == libc:
                        raise PermissionError(13, "Permission denied", str(libc))
                    return _real(path, *args, **kwargs)

                with mock.patch.object(pathlib.Path, method, denied), self.assertRaises(PgsoError) as caught:
                    linux.relink_argv(self.toolchain(), self.paths, self.root / "o", self.root / "b")
                message = str(caught.exception)
                self.assertEqual("could not read control link input: " + display(str(libc)) + ": Permission denied", message)
                for raw in ("\x1b", "\u202e"):
                    self.assertNotIn(raw, message)
        argv = linux.relink_argv(self.toolchain(), self.paths, self.root / "o", self.root / "b")
        self.assertIn(str(libc), argv)

    # The deep review of #4825: the missing-record and changed-input messages
    # printed their paths raw, beside a line that escapes them.
    ODD_NAME = "\n\x1b[2J\u202e"

    def test_a_missing_control_link_record_is_named_escaped(self) -> None:
        unrecorded = PipelinePaths.create(self.root / f"run{self.ODD_NAME}")
        with self.assertRaises(PgsoError) as caught:
            linux.relink_argv(self.toolchain(), unrecorded, self.root / "o", self.root / "b")
        record = unrecorded.logs / "control-link.json"
        self.assertEqual("missing or invalid control link record: " + display(str(record)), str(caught.exception))
        for raw in ("\n", "\x1b", "\u202e"):
            self.assertNotIn(raw, str(caught.exception))

    def test_a_changed_control_link_input_is_named_escaped(self) -> None:
        libc = self.root / f"libc{self.ODD_NAME}.a"
        libc.write_bytes(b"libc")
        (self.paths.logs / "control-link.json").write_text(
            json.dumps({"argv": ["ld.lld", str(libc), "/cache/fx_zcu.o"], "zig_object": "/cache/fx_zcu.o", "inputs": {str(libc): "0" * 64}}),
            encoding="utf-8",
        )
        with self.assertRaises(PgsoError) as caught:
            linux.relink_argv(self.toolchain(), self.paths, self.root / "o", self.root / "b")
        self.assertEqual("control link input changed: " + display(str(libc)), str(caught.exception))
        for raw in ("\n", "\x1b", "\u202e"):
            self.assertNotIn(raw, str(caught.exception))

    def test_function_symbols_keep_names_with_spaces_and_skip_undefined(self) -> None:
        text = (
            "Symbol table '.symtab' contains 5 entries:\n"
            "   Num:    Value          Size Type    Bind   Vis       Ndx Name\n"
            "     1: 0000000000000000    16 FUNC    GLOBAL DEFAULT     4 main\n"
            "     2: 0000000000000010    32 FUNC    LOCAL  DEFAULT     5 array_list.Aligned(u8, null).append\n"
            "     3: 0000000000000000     0 FUNC    GLOBAL DEFAULT   UND write\n"
            "     4: 0000000000000040     8 OBJECT  LOCAL  DEFAULT     6 table\n"
        )
        self.assertEqual(
            {"main": ("4", 0, 16), "array_list.Aligned(u8, null).append": ("5", 16, 32)},
            linux.parse_function_symbols(text),
        )
        clash = text + "     5: 0000000000000020    16 FUNC    GLOBAL DEFAULT     7 main\n"
        with self.assertRaisesRegex(PgsoError, "ambiguous candidate text symbol: main"):
            linux.parse_function_symbols(clash)

    def test_profile_order_keeps_one_name_per_function_body(self) -> None:
        functions = {"main": ("4", 0, 16), "alias": ("4", 0, 16), "helper": ("5", 0, 8)}

        ordered, mapping, seen = linux.order_symbols("# order\nmain\nalias\nmissing\nhelper\n", functions)

        self.assertEqual(["main", "helper"], ordered)
        self.assertEqual({"profile_functions": 4, "unmapped_profile_functions": 1}, mapping)
        self.assertEqual({("4", 0), ("5", 0)}, seen)

    def test_startup_functions_lead_the_link_order(self) -> None:
        functions = {"help": ("4", 0, 16), "main": ("4", 16, 8), "loop": ("5", 0, 8)}
        self.paths.startup_order.write_text("help\nmain\n", encoding="utf-8")
        profile_order = self.root / "profile.order"
        profile_order.write_text("# Ordered 2 functions\nloop\nmain\n", encoding="utf-8")

        ordered, _, _ = linux.order_symbols(linux.link_order_text(self.paths, profile_order), functions)

        self.assertEqual(["help", "main", "loop"], ordered)

    def test_the_link_order_requires_the_startup_order(self) -> None:
        profile_order = self.root / "profile.order"
        profile_order.write_text("loop\n", encoding="utf-8")

        with self.assertRaisesRegex(PgsoError, "startup function order"):
            linux.link_order_text(self.paths, profile_order)

    def test_outlined_helpers_follow_their_earliest_caller(self) -> None:
        ir = self.root / "profile-use.ll"
        ir.write_text(
            "define void @main() {\n  call void @outlined_ir_func_2()\n  ret void\n}\n"
            "define void @late() {\n  call void @outlined_ir_func_1()\n  call void @outlined_ir_func_2()\n  ret void\n}\n",
            encoding="utf-8",
        )
        functions = {
            "main": ("4", 0, 8), "late": ("5", 0, 8),
            "outlined_ir_func_1": ("6", 0, 4), "outlined_ir_func_2": ("7", 0, 4), "outlined_ir_func_9": ("8", 0, 4),
        }
        seen = {("4", 0), ("5", 0)}

        ordered, counts = linux.append_outlined_helpers(["main", "late"], functions, ir, seen)

        self.assertEqual(["main", "late", "outlined_ir_func_2", "outlined_ir_func_1", "outlined_ir_func_9"], ordered)
        self.assertEqual({"outlined_helpers": 3, "ranked_helpers": 2}, counts)

    def test_outlined_helpers_decodes_escaped_names_and_rejects_invalid_definitions(self) -> None:
        escaped_name = r'core.shared.cold_blob.LazyBlob("x","\x8d\8d' + "\u0347" + '")'
        ir = self.root / "escaped-profile-use.ll"
        ir.write_text(
            'define internal void @"core.shared.cold_blob.LazyBlob(\\22x\\22,\\22\\\\x8d\\\\8d\\CD\\87\\22)"() {\n'
            "  call void @outlined_ir_func_0()\n"
            "  ret void\n"
            "}\n",
            encoding="utf-8",
        )
        functions = {
            escaped_name: ("4", 0, 8),
            "outlined_ir_func_0": ("5", 0, 4),
        }
        seen = {("4", 0)}

        ordered, counts = linux.append_outlined_helpers([escaped_name], functions, ir, seen)

        self.assertEqual([escaped_name, "outlined_ir_func_0"], ordered)
        self.assertEqual({"outlined_helpers": 1, "ranked_helpers": 1}, counts)

        bad_ir = self.root / "malformed-profile-use.ll"
        bad_ir.write_text('define internal void @"broken\\ZZ"() {\n  ret void\n}\n', encoding="utf-8")
        with self.assertRaisesRegex(PgsoError, "invalid LLVM function definition"):
            linux.append_outlined_helpers([escaped_name], functions, bad_ir, {("4", 0)})

    def test_the_link_must_apply_the_order_or_explain_each_missing_symbol(self) -> None:
        obj = self.root / "fx.o"
        removed = linux.removed_sections(
            f"removing unused section {obj}:(.text.dead)\nremoving unused section /other.a:(.text.main)\n",
            obj,
        )
        self.assertEqual({".text.dead"}, removed)
        with self.assertRaisesRegex(PgsoError, "unexpected linker output"):
            linux.removed_sections("ld.lld: warning: something\n", obj)

        link_map = (
            "             VMA              LMA     Size Align Out     In      Symbol\n"
            "         10fe670          10fe670       10     4                 main\n"
            "         10fe680          10fe680       20     4                 fx.foo bar\n"
        )
        found = linux.map_addresses(link_map, ["main", "fx.foo bar", "dead"])
        self.assertEqual({"main": 0x10FE670, "fx.foo bar": 0x10FE680}, found)

        self.assertEqual(["dead"], linux.check_applied_order(["main", "dead", "fx.foo bar"], found, removed))
        folded = {**found, "fx.folded": 0x10FE670}
        self.assertEqual(
            ["dead"],
            linux.check_applied_order(["main", "dead", "fx.foo bar", "fx.folded"], folded, removed),
        )
        with self.assertRaisesRegex(PgsoError, "did not apply the profile function order"):
            linux.check_applied_order(["fx.foo bar", "main", "fx.folded"], folded, removed)
        with self.assertRaisesRegex(PgsoError, "not removed"):
            linux.check_applied_order(["main", "gone"], found, removed)
        with self.assertRaisesRegex(PgsoError, "did not apply the profile function order"):
            linux.check_applied_order(["fx.foo bar", "main"], found, removed)

    def test_candidate_link_stderr_allows_only_crt1_addrsig_warning(self) -> None:
        linux.check_candidate_link_stderr("")
        linux.check_candidate_link_stderr(
            "ld.lld: warning: /cache/crt1.o: --icf=safe conservatively ignores "
            "SHT_LLVM_ADDRSIG [index 6] with sh_link=0 (likely created using objcopy or ld -r)\n"
        )
        with self.assertRaisesRegex(PgsoError, "unexpected candidate linker stderr"):
            linux.check_candidate_link_stderr("ld.lld: warning: other.o: something else\n")

    def test_public_api_keeps_every_symbol_the_seed_defines(self) -> None:
        with mock.patch.object(
            linux,
            "_defined_external_symbols",
            return_value=(("main", "T"), ("memcpy", "W"), ("strlen", "W")),
        ):
            flags = linux.public_api_flags(self.toolchain(), self.paths)

        api = self.paths.logs / "public-api.txt"
        self.assertEqual((f"-internalize-public-api-file={api}",), flags)
        self.assertEqual("main\nmemcpy\nstrlen\n", api.read_text())

    def test_only_fx_bitcode_names_its_private_functions(self) -> None:
        toolchain = self.toolchain()
        toolchain.ir_size = self.root / "ir_size.py"
        toolchain.libllvm = self.root / "libLLVM.so"
        self.paths.profile_use_bitcode.parent.mkdir(parents=True, exist_ok=True)
        self.paths.profile_use_bitcode.write_bytes(b"private functions")
        benchmark = PipelinePaths.create(self.root / "bench", selector="ui_activity")
        calls = []

        def run(argv, **_):
            calls.append(tuple(argv))
            pathlib.Path(argv[-1]).write_bytes(b"internal functions")
            return CommandResult(argv=tuple(argv), returncode=0, stdout="", stderr="", elapsed_seconds=0.1)

        with mock.patch.object(linux, "run_checked", side_effect=run):
            linux.X86_64.prepare_candidate_bitcode(toolchain, self.paths)
            linux.ARM64.prepare_candidate_bitcode(toolchain, benchmark)

        self.assertEqual(1, len(calls))
        self.assertEqual(("name-functions", str(self.paths.profile_use_bitcode)), calls[0][-3:-1])
        self.assertEqual(b"internal functions", self.paths.profile_use_bitcode.read_bytes())
        self.assertFalse(pathlib.Path(calls[0][-1]).exists())

    def test_the_link_finds_candidate_function_sections_without_a_symbol(self) -> None:
        obj = self.paths.profile_use_object
        link_map = "\n".join((
            f"  1000  1000  20  16         {obj}:(.text.main)",
            "  1000  1000  20   1                 main",
            f"  1020  1020  10  16         {obj}:(.text..Lcore.app.run)",
            f"  1030  1030  10  16         {obj}:(.text.hot..Lc.string.strchrnul)",
            f"  1040  1040  10  16         {obj}:(.text.unlikely..Lcore.cli.parse)",
            f"  1050  1050  10   1         {obj}:(.text.OUTLINED_FUNCTION_0)",
            f"  1060  1060  10  16         {obj}:(.rodata..Lconstant)",
            "  1070  1070  10  16         /cache/libc.a(memcpy.o):(.text..Lhelper)",
        ))

        self.assertEqual(
            [".text..Lcore.app.run", ".text.hot..Lc.string.strchrnul", ".text.unlikely..Lcore.cli.parse"],
            linux.unnamed_function_sections(link_map, obj),
        )
        self.assertEqual([], linux.unnamed_function_sections(link_map.replace("..L", "."), obj))

    def test_removed_sections_unescapes_quoted_section_names_for_order_check(self) -> None:
        obj = self.paths.profile_use_object
        sym = '__zig_tag_name_@typeInfo(WorkerEvent).@"union".tag_type.?'
        escaped_sec = '.text.unlikely.__zig_tag_name_@typeInfo(WorkerEvent).@\\"union\\".tag_type.?'
        gc_stdout = f"removing unused section {obj}:({escaped_sec})\n"
        removed = linux.removed_sections(gc_stdout, obj)
        self.assertIn(f".text.unlikely.{sym}", removed)
        missing = linux.check_applied_order(["fx.main", sym], {"fx.main": 0x1000}, removed)
        self.assertEqual([sym], missing)

    def test_the_ordered_link_fails_when_a_candidate_function_has_no_symbol(self) -> None:
        self.write_control_link(inputs=(self.root / "start.o",))
        obj = self.paths.profile_use_object
        self.paths.startup_order.write_text("fx.main\n")
        self.paths.profile_use_ir.write_text("define internal void @fx.main() {\n  ret void\n}\n")
        named = f"    1000  1000  10  16         {obj}:(.text.fx.main)\n    1000  1000  10   1                 fx.main\n"
        unnamed = named + f"    1010  1010  10  16         {obj}:(.text.hot..Lfx.helper)\n"

        def link(link_map: str) -> None:
            def run(argv, **_):
                argv = list(argv)
                stdout = ""
                if "order" in argv:
                    pathlib.Path(argv[argv.index("-o") + 1]).write_text("fx.main\n")
                elif "--symbols" in argv:
                    stdout = "     1: 0000000000000000    16 FUNC    LOCAL  DEFAULT    3 fx.main\n"
                else:
                    self.assertIn("--icf=safe", argv)
                    map_path = next(item for item in argv if item.startswith("-Map="))
                    pathlib.Path(map_path.removeprefix("-Map=")).write_text(link_map)
                    pathlib.Path(argv[argv.index("-o") + 1]).write_bytes(b"candidate")
                return CommandResult(argv=tuple(argv), returncode=0, stdout=stdout, stderr="", elapsed_seconds=0.1)

            with mock.patch.object(linux, "run_checked", side_effect=run):
                linux.link_candidate_binary(self.toolchain(), self.paths)

        link(named)
        layout = json.loads((self.paths.logs / "candidate-layout.json").read_text())
        self.assertEqual((1, 0), (layout["ordered_in_map"], layout["unmapped_profile_functions"]))
        with self.assertRaisesRegex(PgsoError, r"1 candidate function sections have no symbol.*\.text\.hot\.\.Lfx\.helper"):
            link(unnamed)

    def test_only_fx_objects_get_function_sections(self) -> None:
        self.assertEqual(("-function-sections", "-data-sections", "--addrsig"), linux.candidate_object_flags(self.paths))
        benchmark = PipelinePaths.create(self.root / "bench", selector="ui_activity")
        self.assertEqual((), linux.candidate_object_flags(benchmark))

    def test_only_x86_64_asks_for_the_cold_code_machine_outliner(self) -> None:
        # AArch64 runs the machine outliner by default; x86_64 has to ask.
        outliner = "-enable-machine-outliner=conservative-pgo"
        fx_flags = ("-function-sections", "-data-sections", "--addrsig")
        benchmark = PipelinePaths.create(self.root / "bench", selector="ui_activity")
        self.assertEqual(
            (outliner, *fx_flags), linux.X86_64.candidate_object_flags(self.paths)
        )
        self.assertEqual((outliner,), linux.X86_64.candidate_object_flags(benchmark))
        self.assertEqual(fx_flags, linux.ARM64.candidate_object_flags(self.paths))
        self.assertEqual((), linux.ARM64.candidate_object_flags(benchmark))

    def test_discover_tools_reads_lld_readelf_and_the_profile_runtime_from_one_root(self) -> None:
        # Tool discovery reads clang's own output, so spaces in the LLVM folder must survive.
        llvm = self.root / "llvm  22 release"
        root = llvm / "bin"
        root.mkdir(parents=True)
        resource = llvm / "lib" / "clang" / "22"
        runtime = resource / "lib" / linux.ARM64.PROFILE_RUNTIME_TRIPLE / "libclang_rt.profile.a"
        runtime.parent.mkdir(parents=True)
        runtime.write_bytes(b"archive")
        # As in the LLVM release, ld.lld is a link to lld.
        (root / "lld").write_text("#!/bin/sh\n")
        (root / "lld").chmod(0o755)
        (root / "ld.lld").symlink_to("lld")
        (root / "llvm-readelf").write_text("#!/bin/sh\n")
        (root / "llvm-readelf").chmod(0o755)
        clang = root / "clang"
        clang.write_text(f"#!/bin/sh\nprintf '%s\\n' {shlex.quote(str(resource))}\n")
        clang.chmod(0o755)

        tools, found = linux.ARM64.discover_tools(self.root / "zig", clang)

        resolved_root = root.resolve()
        self.assertEqual(
            linux.Tools(ld_lld=resolved_root / "ld.lld", readelf=resolved_root / "llvm-readelf"),
            tools,
        )
        self.assertEqual("ld.lld", tools.ld_lld.name)
        self.assertEqual(runtime.resolve(), found)
        # Each architecture reads only its own runtime.
        with self.assertRaisesRegex(PgsoError, "x86_64-unknown-linux-gnu"):
            linux.X86_64.discover_tools(self.root / "zig", clang)
        x86_runtime = resource / "lib" / linux.X86_64.PROFILE_RUNTIME_TRIPLE / "libclang_rt.profile.a"
        x86_runtime.parent.mkdir(parents=True)
        x86_runtime.write_bytes(b"archive")
        self.assertEqual(x86_runtime.resolve(), linux.X86_64.discover_tools(self.root / "zig", clang)[1])
        (root / "llvm-readelf").unlink()
        with self.assertRaisesRegex(PgsoError, "missing executable: llvm-readelf"):
            linux.ARM64.discover_tools(self.root / "zig", clang)

    def test_host_must_be_native_linux_of_the_same_architecture(self) -> None:
        for platform, other in ((linux.ARM64, "x86_64"), (linux.X86_64, "aarch64")):
            with self.subTest(target=platform.TARGET):
                with mock.patch("platform.system", return_value="Linux"), mock.patch(
                    "platform.machine", return_value=platform.HOST_ARCH
                ):
                    self.assertEqual(platform.HOST_ARCH, platform.check_host())
                with mock.patch("platform.system", return_value="Darwin"), self.assertRaisesRegex(
                    PgsoError, "requires a Linux host"
                ):
                    platform.check_host()
                with mock.patch("platform.system", return_value="Linux"), mock.patch(
                    "platform.machine", return_value=other
                ), self.assertRaisesRegex(PgsoError, f"requires an {platform.HOST_ARCH} host, not {other}"):
                    platform.check_host()


if __name__ == "__main__":
    unittest.main()
