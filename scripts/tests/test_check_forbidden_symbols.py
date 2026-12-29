"""Tests for scripts/check_forbidden_symbols.py."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts import check_forbidden_symbols as cfs

ROOT = Path(__file__).resolve().parents[2]


def _write_fake_nm(directory: Path, output: str, *, exit_code: int = 0, stderr: str = "") -> Path:
    script = directory / "llvm-nm"
    out_file = directory / "nm_stdout.txt"
    err_file = directory / "nm_stderr.txt"
    out_file.write_text(output, encoding="utf-8")
    err_file.write_text(stderr, encoding="utf-8")
    cat = shlex.quote(shutil.which("cat") or "/bin/cat")
    script.write_text(
        f"#!/bin/sh\n{cat} {shlex.quote(str(out_file))}\n{cat} {shlex.quote(str(err_file))} >&2\nexit {exit_code}\n",
        encoding="utf-8",
    )
    script.chmod(script.stat().st_mode | stat.S_IXUSR)
    return script


class ParseNmOutputTests(unittest.TestCase):
    def test_parses_bsd_macho_and_elf_symbols(self) -> None:
        sample = "\n".join(
            [
                "",
                "fx_zcu.o:",
                "0000000000001000 t l_crypto.Sha1.final",
                "0000000000001040 T _main",
                "0000000000001080 t l_array_list.Aligned([]const u8,null).append",
                "                 U ___divtf3",
                "                 U _roundf128",
                "0000000000002000 r __zig_tag_name_Target.Os.Tag",
                "00000000 T a",
                "                 U __addtf3",
            ]
        )
        self.assertEqual(
            cfs.parse_nm_output(sample),
            [
                cfs.SymbolEntry("t", "l_crypto.Sha1.final"),
                cfs.SymbolEntry("T", "_main"),
                cfs.SymbolEntry("t", "l_array_list.Aligned([]const u8,null).append"),
                cfs.SymbolEntry("U", "___divtf3"),
                cfs.SymbolEntry("U", "_roundf128"),
                cfs.SymbolEntry("r", "__zig_tag_name_Target.Os.Tag"),
                cfs.SymbolEntry("T", "a"),
                cfs.SymbolEntry("U", "__addtf3"),
            ],
        )

    def test_parses_posix_format_including_spaces_and_hex_names(self) -> None:
        sample = "\n".join(
            [
                "l_base64.Base64Encoder.encode t 9cc578 0",
                "l_array_hash_map.Custom([]const u8,[]const u8).grow t 23d9f8 40",
                "___multf3 U 0 0",
                "logl U         ",
                "dead T 10 20",
                "cafe U",
                "main T 1000",
            ]
        )
        self.assertEqual(
            cfs.parse_nm_output(sample),
            [
                cfs.SymbolEntry("t", "l_base64.Base64Encoder.encode"),
                cfs.SymbolEntry("t", "l_array_hash_map.Custom([]const u8,[]const u8).grow"),
                cfs.SymbolEntry("U", "___multf3"),
                cfs.SymbolEntry("U", "logl"),
                cfs.SymbolEntry("T", "dead"),
                cfs.SymbolEntry("U", "cafe"),
                cfs.SymbolEntry("T", "main"),
            ],
        )

    def test_strip_symbol_prefix_strips_at_most_one(self) -> None:
        self.assertEqual(cfs.strip_symbol_prefix("l_foo"), "foo")
        self.assertEqual(cfs.strip_symbol_prefix("l_l_foo"), "l_foo")
        self.assertEqual(cfs.strip_symbol_prefix("___divtf3"), "__divtf3")
        self.assertEqual(cfs.strip_symbol_prefix("_logl"), "logl")
        self.assertEqual(cfs.strip_symbol_prefix("logl"), "logl")


class MatchingRulesTests(unittest.TestCase):
    def test_allowed_active_contracts_do_not_false_positive(self) -> None:
        entries = [
            cfs.SymbolEntry("t", "l_base64.Base64Encoder.encode"),
            cfs.SymbolEntry("t", "l_base64.Base64Encoder.calcSize"),
            cfs.SymbolEntry("t", "l_core.shared.base64_decode.decodeCore"),
            cfs.SymbolEntry("t", "l_core.shared.json_decode.innerParseFromValue"),
            cfs.SymbolEntry("t", "l_json.static.parseFromSlice__func_480"),
            cfs.SymbolEntry("t", "l_json.static.innerParse__func_13478"),
            cfs.SymbolEntry("t", "l_schema.parseNoF128__func_8013"),
            cfs.SymbolEntry("t", "l_core.hooks.libfx_hooks.run"),
            cfs.SymbolEntry("t", "l_core.steering.libfx_steering.apply"),
            cfs.SymbolEntry("t", "l_hooks_host.trust.check"),
            cfs.SymbolEntry("t", "l_hooks_host.exit_signals.handle"),
            cfs.SymbolEntry("s", "l_FX_TEST_MODE"),
            # Undefined symbol matching a defined-only substring must be ignored.
            cfs.SymbolEntry("U", "l_crypto.Sha1.final"),
            cfs.SymbolEntry("U", "runtime.journal.Cursor.write"),
        ]
        self.assertEqual(cfs.check_symbols(entries, "clean.o"), [])

        binary = b"FX_TEST_FAKE=1\x00libfx_hooks\x00libfx_steering\x00hooks_host/trust\x00hooks_host/exit_signals"
        self.assertEqual(cfs.check_binary_markers(binary, "fx"), [])

    def test_elf_and_macho_variants_both_match(self) -> None:
        entries = [
            cfs.SymbolEntry("r", "__zig_tag_name_Target.Os.Tag"),
            cfs.SymbolEntry("s", "l___zig_tag_name_c.darwin.E"),
            cfs.SymbolEntry("U", "__divtf3"),
            cfs.SymbolEntry("U", "___divtf3"),
            cfs.SymbolEntry("U", "logl"),
            cfs.SymbolEntry("t", "l___addtf3"),
            cfs.SymbolEntry("T", "_roundf128"),
        ]
        violations = cfs.check_symbols(entries, "mix.o")
        self.assertEqual(
            [(v.category, v.pattern, v.match) for v in violations],
            [
                (cfs.CATEGORY_ANY, "__addtf3", "l___addtf3"),
                (cfs.CATEGORY_ANY, "__divtf3", "___divtf3"),
                (cfs.CATEGORY_ANY, "__divtf3", "__divtf3"),
                (cfs.CATEGORY_ANY, "logl", "logl"),
                (cfs.CATEGORY_ANY, "roundf128", "_roundf128"),
                (cfs.CATEGORY_DEFINED, "__zig_tag_name_Target.Os.Tag", "__zig_tag_name_Target.Os.Tag"),
                (cfs.CATEGORY_DEFINED, "__zig_tag_name_c.darwin.E", "l___zig_tag_name_c.darwin.E"),
            ],
        )

    def test_linux_posix_errno_enum_variants_match(self) -> None:
        entries = [
            cfs.SymbolEntry("r", "__zig_tag_name_os.linux.E"),
            cfs.SymbolEntry("r", "__zig_tag_name_os.linux.E__enum_42"),
            cfs.SymbolEntry("r", "__zig_is_named_enum_value_os.linux.E"),
            cfs.SymbolEntry("t", "__zig_is_named_enum_value_os.linux.E__enum_42"),
            cfs.SymbolEntry("U", "__zig_tag_name_os.linux.E"),
            cfs.SymbolEntry("U", "__zig_is_named_enum_value_os.linux.E__enum_42"),
        ]
        violations = cfs.check_symbols(entries, "linux.o")
        self.assertEqual(
            [(v.category, v.pattern, v.match) for v in violations],
            [
                (
                    cfs.CATEGORY_DEFINED,
                    "__zig_is_named_enum_value_os.linux.E",
                    "__zig_is_named_enum_value_os.linux.E",
                ),
                (
                    cfs.CATEGORY_DEFINED,
                    "__zig_is_named_enum_value_os.linux.E",
                    "__zig_is_named_enum_value_os.linux.E__enum_42",
                ),
                (
                    cfs.CATEGORY_DEFINED,
                    "__zig_tag_name_os.linux.E",
                    "__zig_tag_name_os.linux.E",
                ),
                (
                    cfs.CATEGORY_DEFINED,
                    "__zig_tag_name_os.linux.E",
                    "__zig_tag_name_os.linux.E__enum_42",
                ),
            ],
        )

    def test_check_symbols_handles_single_pass_generator(self) -> None:
        gen = (entry for entry in [cfs.SymbolEntry("t", "l_ok.fn")])
        self.assertEqual(cfs.check_symbols(gen, "gen.o"), [])

    def test_all_remaining_forbidden_patterns_and_markers_match(self) -> None:
        self.assertEqual(len(cfs.FORBIDDEN_DEFINED_SUBSTRINGS), 18)
        self.assertIn("crypto.aegis.", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertIn("Sha224", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertIn("__zig_tag_name_os.linux.E", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertIn("__zig_is_named_enum_value_os.linux.E", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertNotIn("json.static.innerParse", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertEqual(len(cfs.FORBIDDEN_ANY_SYMBOLS), 15)
        self.assertEqual(len(cfs.FORBIDDEN_BINARY_MARKERS), 5)
        self.assertEqual(len(cfs.SIMPLE_PANIC_MESSAGES), 27)
        self.assertEqual(len(set(cfs.SIMPLE_PANIC_MESSAGES)), 27)

        defined_entries = [
            cfs.SymbolEntry("t", f"l_{pat}stub") for pat in cfs.FORBIDDEN_DEFINED_SUBSTRINGS
        ]
        any_entries = [cfs.SymbolEntry("U", f"_{sym}") for sym in cfs.FORBIDDEN_ANY_SYMBOLS]
        violations = cfs.check_symbols(defined_entries + any_entries, "baseline.o")
        matched_defined = {v.pattern for v in violations if v.category == cfs.CATEGORY_DEFINED}
        matched_any = {v.pattern for v in violations if v.category == cfs.CATEGORY_ANY}
        self.assertEqual(matched_defined, set(cfs.FORBIDDEN_DEFINED_SUBSTRINGS))
        self.assertEqual(matched_any, set(cfs.FORBIDDEN_ANY_SYMBOLS))

        blob = b"\x00".join(cfs.FORBIDDEN_BINARY_MARKERS)
        marker_violations = cfs.check_binary_markers(blob, "baseline")
        self.assertEqual(
            {v.pattern.encode("ascii") for v in marker_violations},
            set(cfs.FORBIDDEN_BINARY_MARKERS),
        )


class CliTests(unittest.TestCase):
    def _run_main(
        self,
        argv: list[str],
        *,
        nm_dir: Path | None = None,
    ) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        missing_brew = Path("/nonexistent/llvm@22/bin/llvm-nm")
        env_patch = {"PATH": str(nm_dir) if nm_dir is not None else ""}
        with (
            mock.patch.object(cfs, "HOMEBREW_LLVM_NM", missing_brew),
            mock.patch.dict(os.environ, env_patch, clear=False),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            code = cfs.main(argv)
        return code, stdout.getvalue(), stderr.getvalue()

    def test_clean_object_and_binary_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_fake_nm(root, "0000000000001000 t l_base64.Base64Encoder.encode\n")
            obj = root / "fx_zcu.o"
            obj.write_bytes(b"\x00")
            binary = root / "fx"
            binary.write_bytes(b"FX_TEST_OK\x00hello")

            code, out, err = self._run_main(["--object", str(obj), "--binary", str(binary)], nm_dir=root)
            self.assertEqual(code, 0)
            self.assertEqual(err, "")
            self.assertIn("passed", out)

            code, out, err = self._run_main(
                ["--object", str(obj), "--binary", str(binary), "--json"],
                nm_dir=root,
            )
            self.assertEqual(code, 0)
            self.assertEqual(err, "")
            payload = json.loads(out)
            self.assertEqual(
                payload,
                {"ok": True, "count": 0, "counts_by_category": {}, "violations": []},
            )

    def test_each_category_fails_with_text_and_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            nm_out = "\n".join(
                [
                    "0000000000001000 t l_crypto.Sha1.final",
                    "                 U ___divtf3",
                ]
            )
            _write_fake_nm(root, nm_out)
            obj = root / "fx_zcu.o"
            obj.write_bytes(b"\x00")
            binary = root / "fx"
            binary.write_bytes(b"prefix InjectedCrash suffix")

            cases = [
                (["--object", str(obj)], cfs.CATEGORY_DEFINED, "Sha1."),
                (["--object", str(obj)], cfs.CATEGORY_ANY, "__divtf3"),
                (["--binary", str(binary)], cfs.CATEGORY_BINARY_MARKER, "InjectedCrash"),
            ]
            for argv, expected_cat, expected_pat in cases:
                with self.subTest(category=expected_cat):
                    code, text_out, err = self._run_main(argv, nm_dir=root)
                    self.assertEqual(code, 1)
                    self.assertEqual(err, "")
                    self.assertIn("CATEGORY", text_out)
                    self.assertIn(expected_cat, text_out)
                    self.assertIn(expected_pat, text_out)

                    code, json_out, err = self._run_main([*argv, "--json"], nm_dir=root)
                    self.assertEqual(code, 1)
                    self.assertEqual(err, "")
                    payload = json.loads(json_out)
                    self.assertFalse(payload["ok"])
                    self.assertGreaterEqual(payload["counts_by_category"][expected_cat], 1)
                    self.assertTrue(
                        any(
                            v["category"] == expected_cat and v["pattern"] == expected_pat
                            for v in payload["violations"]
                        )
                    )

    def test_allow_suppresses_specific_patterns(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            nm_out = "\n".join(
                [
                    "0000000000001000 t l_crypto.Sha1.final",
                    "0000000000002000 d l_base64.standard",
                    "                 U ___divtf3",
                ]
            )
            _write_fake_nm(root, nm_out)
            obj = root / "fx_zcu.o"
            obj.write_bytes(b"\x00")
            binary = root / "fx"
            binary.write_bytes(b"CLIENT_HANDSHAKE_TRAFFIC_SECRET")

            code, out, _ = self._run_main(
                [
                    "--object",
                    str(obj),
                    "--binary",
                    str(binary),
                    "--allow",
                    "Sha1.",
                    "--allow",
                    "CLIENT_HANDSHAKE_TRAFFIC_SECRET",
                    "--json",
                ],
                nm_dir=root,
            )
            self.assertEqual(code, 1)
            payload = json.loads(out)
            self.assertEqual([v["pattern"] for v in payload["violations"]], ["__divtf3", "base64.standard"])

            code, _, _ = self._run_main(
                [
                    "--object",
                    str(obj),
                    "--binary",
                    str(binary),
                    "--allow",
                    "Sha1.",
                    "--allow",
                    "base64.standard",
                    "--allow",
                    "__divtf3",
                    "--allow",
                    "CLIENT_HANDSHAKE_TRAFFIC_SECRET",
                ],
                nm_dir=root,
            )
            self.assertEqual(code, 0)

    def test_check_binary_symbols_runs_nm_on_binary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_fake_nm(root, "0000000100dc9800 t ___addtf3\n")
            binary = root / "fx"
            binary.write_bytes(b"clean bytes")

            code, _, _ = self._run_main(["--binary", str(binary)], nm_dir=None)
            self.assertEqual(code, 0)

            code, out, _ = self._run_main(
                ["--binary", str(binary), "--check-binary-symbols", "--json"],
                nm_dir=root,
            )
            self.assertEqual(code, 1)
            payload = json.loads(out)
            self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_ANY: 1})

    def test_usage_and_error_cases_exit_2(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            existing = root / "fx.o"
            existing.write_bytes(b"not an object")

            code, _, err = self._run_main([])
            self.assertEqual(code, 2)
            self.assertIn("at least one", err)

            code, _, err = self._run_main(["--object", str(root / "missing.o")])
            self.assertEqual(code, 2)
            self.assertIn("file not found", err)

            code, _, err = self._run_main(["--binary", str(root)])
            self.assertEqual(code, 2)
            self.assertIn("not a regular file", err)

            # Missing nm tool when inspecting an object.
            code, _, err = self._run_main(["--object", str(existing)], nm_dir=None)
            self.assertEqual(code, 2)
            self.assertIn("llvm-nm", err)

            # Failing nm tool (non-empty-symtab errors must remain exit 2).
            _write_fake_nm(root, "", exit_code=1, stderr="bad object")
            code, _, err = self._run_main(["--object", str(existing)], nm_dir=root)
            self.assertEqual(code, 2)
            self.assertIn("bad object", err)

            # A path containing "no symbols" with a real error must remain exit 2.
            _write_fake_nm(root, "", exit_code=1, stderr="/build/no symbols/fx.o: bad object")
            code, _, err = self._run_main(["--object", str(existing)], nm_dir=root)
            self.assertEqual(code, 2)
            self.assertIn("bad object", err)

            # Non-zero nm that still emitted a defined symbol must remain exit 2.
            _write_fake_nm(
                root,
                "0000000000001000 t l_ok.fn\n",
                exit_code=1,
                stderr="fx.o: no symbols",
            )
            code, _, err = self._run_main(["--object", str(existing)], nm_dir=root)
            self.assertEqual(code, 2)

            # Missing or invalid --link-map.
            code, _, err = self._run_main(["--link-map", str(root / "missing.map")])
            self.assertEqual(code, 2)
            self.assertIn("file not found", err)

            bad_map = root / "bad.map"
            bad_map.write_text("# Path: /build/fx\n# Symbols:\n", encoding="utf-8")
            code, _, err = self._run_main(["--link-map", str(bad_map)])
            self.assertEqual(code, 2)
            self.assertIn("# Object files:", err)

            # Out-of-range --min-simple-panic.
            for bad_count in ("-1", "28"):
                with self.subTest(bad_count=bad_count):
                    code, _, err = self._run_main(
                        ["--binary", str(existing), "--min-simple-panic", bad_count]
                    )
                    self.assertEqual(code, 2)
                    self.assertIn("--min-simple-panic", err)

    def test_require_symbols_rejects_stripped_and_empty_symtabs(self) -> None:
        cases = [
            ("empty stdout exit 0", "", 0, "", "0 defined symbols"),
            (
                "only undefined imports",
                "                 U _malloc\n                 U _free\n",
                0,
                "",
                "0 defined symbols",
            ),
            ("nm exit 0 no symbols stderr", "", 0, "fx: no symbols\n", "0 defined symbols"),
            ("nm exit 1 no symbols stderr", "", 1, "nm: /build/fx: no symbols\n", "0 defined symbols"),
            ("nm exit 1 no name list", "", 1, "nm: no name list.\n", "0 defined symbols"),
            (
                "strip -S -x globals only",
                "\n".join(
                    [
                        "                 U _malloc",
                        "0000000100000000 T __mh_execute_header",
                        "0000000100001000 T _main",
                        "0000000100002000 T ___pgso_inflate_once",
                    ]
                )
                + "\n",
                0,
                "",
                "0 local defined symbols (3 global/linker-only)",
            ),
            (
                "zig macos -fstrip thunks and dyld_private only",
                "\n".join(
                    [
                        "                 U _abort",
                        "0000000100000000 T __mh_execute_header",
                        "0000000100001000 T _main",
                        "0000000100008000 D ___dso_handle",
                        "0000000100008000 d dyld_private",
                        "0000000100001200 t _abort__thunk",
                    ]
                )
                + "\n",
                0,
                "",
                "0 local defined symbols (5 global/linker-only)",
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            artifact = root / "fx"
            artifact.write_bytes(b"clean")
            for label, nm_out, exit_code, nm_err, expected_fragment in cases:
                with self.subTest(case=label):
                    _write_fake_nm(root, nm_out, exit_code=exit_code, stderr=nm_err)
                    for base_argv in (
                        ["--object", str(artifact)],
                        ["--binary", str(artifact), "--check-binary-symbols"],
                        ["--binary", str(artifact), "--check-binary-symbols", "--require-symbols"],
                    ):
                        code, out, err = self._run_main([*base_argv, "--json"], nm_dir=root)
                        self.assertEqual(code, 1, f"{label}: {err}")
                        self.assertEqual(err, "")
                        payload = json.loads(out)
                        self.assertFalse(payload["ok"])
                        self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_EMPTY_SYMTAB: 1})
                        self.assertIn(expected_fragment, payload["violations"][0]["match"])

                    # Opt-out passes cleanly for both --object and --binary --check-binary-symbols.
                    for opt_out_argv in (
                        ["--object", str(artifact), "--no-require-symbols"],
                        ["--binary", str(artifact), "--check-binary-symbols", "--no-require-symbols"],
                    ):
                        code, _, err = self._run_main(opt_out_argv, nm_dir=root)
                        self.assertEqual(code, 0, f"{label}: {err}")

                    # Without --check-binary-symbols, --binary skips nm and passes.
                    code, _, err = self._run_main(["--binary", str(artifact)], nm_dir=None)
                    self.assertEqual(code, 0, f"{label}: {err}")

    def test_require_symbols_rejects_elf_synthetic_only_and_nontext_only(self) -> None:
        synthetic_elf_nm = "\n".join(
            [
                "                 U malloc",
                "0000000000000000 T main",
                "0000000000000100 t OUTLINED_FUNCTION_0",
                "0000000000000120 t _OUTLINED_FUNCTION_1",
                "0000000000000140 t _pgso.merged.0",
                "0000000000000160 t pgso.ensure_cold_rodata.0",
                "0000000000000180 t .Ltmp0",
                "00000000000001a0 t .LBB0_1",
                "00000000000001c0 t .L__anon_42",
                "00000000000001e0 t __anon_99",
                "0000000000000200 r .LCPI0_0",
                "0000000000000220 r .L.str.1",
                "0000000000000240 r .LJTI0_0",
            ]
        ) + "\n"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            artifact = root / "fx.o"
            artifact.write_bytes(b"clean")

            # Synthetic ELF symbols alone must fail with ELF private-linkage hint.
            _write_fake_nm(root, synthetic_elf_nm)
            code, out, err = self._run_main(["--object", str(artifact), "--json"], nm_dir=root)
            self.assertEqual(code, 1, err)
            self.assertEqual(err, "")
            payload = json.loads(out)
            self.assertFalse(payload["ok"])
            self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_EMPTY_SYMTAB: 1})
            msg = payload["violations"][0]["match"]
            self.assertIn("private", msg)
            self.assertIn("ir_size.py name-functions", msg)

            # Synthetic ELF symbols plus non-text local data (still 0 real `t`) must still fail.
            _write_fake_nm(root, synthetic_elf_nm + "0000000000000300 b core.state.global\n")
            code, out, err = self._run_main(["--object", str(artifact), "--json"], nm_dir=root)
            self.assertEqual(code, 1, err)
            payload = json.loads(out)
            self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_EMPTY_SYMTAB: 1})
            self.assertIn("name-functions", payload["violations"][0]["match"])

            # Non-synthetic local data without any `t` symbol must also fail empty_symtab.
            _write_fake_nm(root, "0000000000000000 T main\n0000000000000300 r core.const_tbl\n")
            code, out, err = self._run_main(["--object", str(artifact), "--json"], nm_dir=root)
            self.assertEqual(code, 1, err)
            payload = json.loads(out)
            self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_EMPTY_SYMTAB: 1})
            self.assertIn("0 inspectable local text symbols", payload["violations"][0]["match"])

            # Adding a real local `t` function passes.
            _write_fake_nm(root, synthetic_elf_nm + "0000000000000400 t core.main.run\n")
            code, _, err = self._run_main(["--object", str(artifact)], nm_dir=root)
            self.assertEqual(code, 0, err)

    def test_allow_musl_malloc_smp_flag(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            obj = root / "fx.o"
            obj.write_bytes(b"clean")
            _write_fake_nm(
                root,
                "\n".join(
                    [
                        "0000000000000100 t core.main.run",
                        "0000000000000200 b .Lheap.SmpAllocator.thread_index",
                        "0000000000000300 t heap.SmpAllocator.alloc",
                    ]
                )
                + "\n",
            )

            # Default rejects heap.SmpAllocator.
            code, out, err = self._run_main(["--object", str(obj), "--json"], nm_dir=root)
            self.assertEqual(code, 1, err)
            payload = json.loads(out)
            self.assertEqual(
                {v["pattern"] for v in payload["violations"]},
                {"heap.SmpAllocator."},
            )

            # --allow-musl-malloc-smp allows heap.SmpAllocator.
            code, _, err = self._run_main(
                ["--object", str(obj), "--allow-musl-malloc-smp"], nm_dir=root
            )
            self.assertEqual(code, 0, err)

            # --no-allow-musl-malloc-smp rejects it again.
            code, _, err = self._run_main(
                ["--object", str(obj), "--allow-musl-malloc-smp", "--no-allow-musl-malloc-smp"],
                nm_dir=root,
            )
            self.assertEqual(code, 1, err)

            # Other forbidden symbols stay rejected even with --allow-musl-malloc-smp.
            _write_fake_nm(
                root,
                "\n".join(
                    [
                        "0000000000000100 t core.main.run",
                        "0000000000000200 b .Lheap.SmpAllocator.thread_index",
                        "0000000000000300 t crypto.Sha1.final",
                    ]
                )
                + "\n",
            )
            code, out, err = self._run_main(
                ["--object", str(obj), "--allow-musl-malloc-smp", "--json"], nm_dir=root
            )
            self.assertEqual(code, 1, err)
            payload = json.loads(out)
            self.assertEqual([v["pattern"] for v in payload["violations"]], ["Sha1."])

    def test_require_symbols_still_reports_forbidden_undefined_symbol(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_fake_nm(root, "                 U ___divtf3\n", exit_code=1, stderr="fx: no symbols\n")
            binary = root / "fx"
            binary.write_bytes(b"clean")
            code, out, err = self._run_main(
                ["--binary", str(binary), "--check-binary-symbols", "--json"],
                nm_dir=root,
            )
            self.assertEqual(code, 1, err)
            payload = json.loads(out)
            self.assertEqual(
                payload["counts_by_category"],
                {cfs.CATEGORY_ANY: 1, cfs.CATEGORY_EMPTY_SYMTAB: 1},
            )

    def test_link_map_rejects_static_compiler_rt_archive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clean_map = root / "clean.map"
            clean_map.write_bytes(
                b"# Path: /build/libcompiler_rt.a/fx\n"
                b"# Arch: arm64\n"
                b"# Object files:\n"
                b"[  0] linker synthesized\n"
                b"[  1] /build/fx.o\n"
                b"[  2] /Library/Developer/SDKs/MacOSX.sdk/usr/lib/libSystem.tbd\n"
                b"[  3] /Library/Developer/SDKs/MacOSX.sdk/usr/lib/system/libcompiler_rt.tbd\n"
                b"# Sections:\n"
                b"# Symbols:\n"
                b"0x1000\t0x10\t[  1] l_str_libcompiler_rt.a_\xff\n"
            )
            code, out, err = self._run_main(["--link-map", str(clean_map)], nm_dir=None)
            self.assertEqual(code, 0, err)
            self.assertIn("passed", out)

            bad_map = root / "bad.map"
            bad_map.write_text(
                "\n".join(
                    [
                        "# Path: /build/fx",
                        "# Arch: arm64",
                        "# Object files:",
                        "[  0] linker synthesized",
                        "[  1] /build/fx.o",
                        "[  2] /opt/zig-cache/o/abc/libcompiler_rt.a(compiler_rt_zcu.o)",
                        "[  3] /Library/Developer/SDKs/MacOSX.sdk/usr/lib/libSystem.tbd",
                        "# Sections:",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            code, out, err = self._run_main(["--link-map", str(bad_map), "--json"], nm_dir=None)
            self.assertEqual(code, 1, err)
            self.assertEqual(err, "")
            payload = json.loads(out)
            self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_LINK_MAP: 1})
            self.assertEqual(payload["violations"][0]["pattern"], "libcompiler_rt.a")
            self.assertIn("libcompiler_rt.a(compiler_rt_zcu.o)", payload["violations"][0]["match"])

            code, _, err = self._run_main(
                ["--link-map", str(bad_map), "--allow", "libcompiler_rt.a"],
                nm_dir=None,
            )
            self.assertEqual(code, 0, err)

    def test_min_simple_panic_threshold(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_fake_nm(root, "0000000000001000 t l_ok.fn\n")
            obj = root / "fx.o"
            obj.write_bytes(b"\x00")
            empty_bin = root / "empty"
            empty_bin.write_bytes(b"hello")
            partial_bin = root / "partial"
            partial_bin.write_bytes(b"\x00".join(cfs.SIMPLE_PANIC_MESSAGES[:21]))

            # Omitted flag and minimum 0 allow zero panic strings.
            code, _, err = self._run_main(["--binary", str(empty_bin)], nm_dir=None)
            self.assertEqual(code, 0, err)
            code, _, err = self._run_main(
                ["--binary", str(empty_bin), "--min-simple-panic", "0"], nm_dir=None
            )
            self.assertEqual(code, 0, err)

            # Without --binary, --min-simple-panic is not applied.
            code, _, err = self._run_main(
                ["--object", str(obj), "--min-simple-panic", "21"], nm_dir=root
            )
            self.assertEqual(code, 0, err)

            # Exact threshold passes; threshold + 1 fails with CATEGORY_SAFETY_PANIC.
            code, _, err = self._run_main(
                ["--binary", str(partial_bin), "--min-simple-panic", "21"], nm_dir=None
            )
            self.assertEqual(code, 0, err)

            code, out, err = self._run_main(
                ["--binary", str(partial_bin), "--min-simple-panic", "22", "--json"],
                nm_dir=None,
            )
            self.assertEqual(code, 1, err)
            payload = json.loads(out)
            self.assertEqual(payload["counts_by_category"], {cfs.CATEGORY_SAFETY_PANIC: 1})
            self.assertEqual(payload["violations"][0]["pattern"], "min_simple_panic>=22")
            self.assertIn("21/27", payload["violations"][0]["match"])

    def test_module_cli_subprocess_and_terminal_escaping(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clean = root / "clean"
            clean.write_bytes(b"ok")
            result = subprocess.run(
                [sys.executable, "-B", "-m", "scripts.check_forbidden_symbols", "--binary", str(clean)],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)

            evil_name = "bad\x1b[31m.bin"
            result = subprocess.run(
                [sys.executable, "-B", "-m", "scripts.check_forbidden_symbols", "--binary", str(root / evil_name)],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(result.returncode, 2)
            self.assertNotIn("\x1b", result.stderr)
            self.assertIn("\\x1b", result.stderr)


if __name__ == "__main__":
    unittest.main()
