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

    def test_all_remaining_forbidden_patterns_and_markers_match(self) -> None:
        self.assertEqual(len(cfs.FORBIDDEN_DEFINED_SUBSTRINGS), 16)
        self.assertIn("crypto.aegis.", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertIn("Sha224", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertNotIn("json.static.innerParse", cfs.FORBIDDEN_DEFINED_SUBSTRINGS)
        self.assertEqual(len(cfs.FORBIDDEN_ANY_SYMBOLS), 15)
        self.assertEqual(len(cfs.FORBIDDEN_BINARY_MARKERS), 5)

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

            # Failing nm tool.
            _write_fake_nm(root, "", exit_code=1, stderr="bad object")
            code, _, err = self._run_main(["--object", str(existing)], nm_dir=root)
            self.assertEqual(code, 2)
            self.assertIn("bad object", err)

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
