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

    def run_main(self, data: bytes) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "fx"
            path.write_bytes(data)
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(out):
                code = check_static_tls.main([str(path)])
        return code, out.getvalue()

    def test_fails_past_the_budget_and_passes_at_it(self) -> None:
        # fx before FXC-4423: Zig's 256 KiB signal stack and 40 bytes more.
        code, out = self.run_main(elf((check_static_tls.PT_TLS, 262_184)))
        self.assertEqual(code, 1)
        self.assertIn("262184 bytes", out)
        code, _ = self.run_main(elf((check_static_tls.PT_TLS, check_static_tls.MAX_STATIC_TLS_BYTES)))
        self.assertEqual(code, 0)


if __name__ == "__main__":
    unittest.main()
