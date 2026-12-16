"""Tests for scripts/check_static_tls.py on small ELF files."""

from __future__ import annotations

import io
import pathlib
import struct
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

from scripts import check_static_tls

PT_LOAD = 1


def elf(*segments: tuple[int, int]) -> bytes:
    """A 64-bit little-endian ELF header and program headers of (type, memory size)."""
    header = bytearray(64)
    header[:6] = b"\x7fELF\x02\x01"
    struct.pack_into("<Q", header, 0x20, 64)
    struct.pack_into("<HH", header, 0x36, 56, len(segments))
    table = b"".join(struct.pack("<IIQQQQQQ", kind, 0, 0, 0, 0, 0, size, 8) for kind, size in segments)
    return bytes(header) + table


class StaticTlsTests(unittest.TestCase):
    def test_reads_the_tls_segment_among_others(self) -> None:
        data = elf((PT_LOAD, 1 << 20), (check_static_tls.PT_TLS, 262_184), (PT_LOAD, 4096))
        self.assertEqual(check_static_tls.static_tls_bytes(data), 262_184)

    def test_a_binary_without_a_tls_segment_has_none(self) -> None:
        self.assertIsNone(check_static_tls.static_tls_bytes(elf((PT_LOAD, 4096))))

    def test_refuses_a_file_that_is_not_a_64_bit_little_endian_elf(self) -> None:
        with self.assertRaises(ValueError):
            check_static_tls.static_tls_bytes(b"MZ\x90\x00")
        with self.assertRaises(ValueError):
            check_static_tls.static_tls_bytes(b"\x7fELF\x01\x01" + bytes(58))

    def test_refuses_a_truncated_elf_header(self) -> None:
        for data in (b"\x7fELF", b"\x7fELF\x02\x01", elf()[:63]):
            with self.subTest(size=len(data)), self.assertRaises(ValueError):
                check_static_tls.static_tls_bytes(data)

    def test_refuses_program_headers_shorter_than_an_elf64_entry(self) -> None:
        data = bytearray(elf((check_static_tls.PT_TLS, 4096)))
        struct.pack_into("<H", data, 0x36, 4)
        with self.assertRaises(ValueError):
            check_static_tls.static_tls_bytes(bytes(data))

    def test_refuses_a_program_header_table_past_the_end_of_the_file(self) -> None:
        data = elf((PT_LOAD, 4096), (check_static_tls.PT_TLS, 4096))
        for cut in (len(data) - 1, len(data) - 56, 64):
            with self.subTest(size=cut), self.assertRaises(ValueError):
                check_static_tls.static_tls_bytes(data[:cut])

    def run_main(self, data: bytes, name: str = "fx", *options: str) -> tuple[int, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / name
            path.write_bytes(data)
            return self.run_main_on(str(path), *options)

    def run_main_on(self, path: str, *options: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = check_static_tls.main([path, *options])
        return code, out.getvalue(), err.getvalue()

    def test_a_missing_binary_is_one_safe_line_and_exit_1(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            code, out, err = self.run_main_on(f"{tmp}/missing\x1b[31m")
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertTrue(err.startswith("check_static_tls: "), err)
        self.assertIn("missing\\x1b[31m", err)
        self.assertNotIn("\x1b", err)
        self.assertEqual(err.count("\n"), 1, err)

    def test_a_file_that_is_not_elf_is_one_line_and_exit_1(self) -> None:
        for data in (b"MZ\x90\x00", b"\x7fELF\x02\x01"):
            with self.subTest(data=data):
                code, out, err = self.run_main(data)
                self.assertEqual(code, 1)
                self.assertEqual(out, "")
                self.assertTrue(err.startswith("check_static_tls: "), err)
                self.assertEqual(err.count("\n"), 1, err)

    def test_max_bytes_sets_the_budget(self) -> None:
        data = elf((check_static_tls.PT_TLS, 4096))
        code, _, err = self.run_main(data, "fx", "--max-bytes", "4095")
        self.assertEqual(code, 1)
        self.assertIn("more than 4095", err)
        code, out, _ = self.run_main(data, "fx", "--max-bytes", "4096")
        self.assertEqual(code, 0)
        self.assertIn("4096 bytes of static thread-local storage, at most 4096", out)

    def test_the_binary_path_is_printed_safely(self) -> None:
        code, out, _ = self.run_main(elf((PT_LOAD, 4096)), "fx\x1b[31m\u202e")
        self.assertEqual(code, 0)
        self.assertIn("fx\\x1b[31m\\u202e: no static thread-local storage", out)
        self.assertNotIn("\x1b", out)
        self.assertNotIn("\u202e", out)

    def test_fails_past_the_budget_and_passes_at_it(self) -> None:
        # fx before FXC-4423: Zig's 256 KiB signal stack and 40 bytes more.
        code, _, err = self.run_main(elf((check_static_tls.PT_TLS, 262_184)))
        self.assertEqual(code, 1)
        self.assertIn("262184 bytes", err)
        code, _, _ = self.run_main(elf((check_static_tls.PT_TLS, check_static_tls.MAX_STATIC_TLS_BYTES)))
        self.assertEqual(code, 0)


if __name__ == "__main__":
    unittest.main()
