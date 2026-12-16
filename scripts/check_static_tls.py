"""Fails when a Linux fx binary's static thread-local storage outgrows its budget.

Every thread fx starts holds the executable's whole static thread-local
storage, and the C library writes all of it when the thread starts, so each
byte is resident once per thread. Zig keeps each thread's alternate signal
stack there (`std_options.signal_stack_size` in src/main.zig), which is most
of it.

    python3 -m scripts.check_static_tls zig-out/bin/fx
"""

from __future__ import annotations

import argparse
import struct
import sys
from pathlib import Path

from scripts.zig_imports import display, show_error

# A stripped build's 64 KiB signal stack, and room for fx's other
# thread-local variables.
MAX_STATIC_TLS_BYTES = 64 * 1024 + 4 * 1024
PT_TLS = 7
ELF64_HEADER_BYTES = 64
ELF64_PROGRAM_HEADER_BYTES = 56


def static_tls_bytes(data: bytes) -> int | None:
    """The memory size of a 64-bit little-endian ELF file's TLS segment, or None without one.

    Raises ValueError for any file that is not a whole 64-bit little-endian ELF header and program header table."""
    if data[:4] != b"\x7fELF":
        raise ValueError("not an ELF file")
    if len(data) < ELF64_HEADER_BYTES:
        raise ValueError("truncated ELF header")
    if data[4:6] != b"\x02\x01":
        raise ValueError("not a 64-bit little-endian ELF file")
    (program_headers,) = struct.unpack_from("<Q", data, 0x20)
    entry_size, entry_count = struct.unpack_from("<HH", data, 0x36)
    if entry_count > 0 and entry_size < ELF64_PROGRAM_HEADER_BYTES:
        raise ValueError(f"program header entries of {entry_size} bytes, fewer than {ELF64_PROGRAM_HEADER_BYTES}")
    if program_headers + entry_count * entry_size > len(data):
        raise ValueError("program header table past the end of the file")
    for index in range(entry_count):
        offset = program_headers + index * entry_size
        (kind,) = struct.unpack_from("<I", data, offset)
        if kind == PT_TLS:
            (memory_size,) = struct.unpack_from("<Q", data, offset + 0x28)
            return memory_size
    return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("binary", type=Path)
    parser.add_argument("--max-bytes", type=int, default=MAX_STATIC_TLS_BYTES)
    args = parser.parse_args(argv)
    try:
        size = static_tls_bytes(args.binary.read_bytes())
    except OSError as error:
        show_error("check_static_tls", error)
        return 1
    except ValueError as error:
        show_error("check_static_tls", f"{args.binary}: {error}")
        return 1
    name = display(str(args.binary))
    if size is None:
        print(f"{name}: no static thread-local storage")
        return 0
    if size > args.max_bytes:
        print(
            f"::error title=Static thread-local storage::{name} holds {size:d} bytes of static "
            f"thread-local storage, more than {args.max_bytes:d}. Every thread keeps all of it resident "
            "(scripts/check_static_tls.py).",
            file=sys.stderr,
        )
        return 1
    print(f"{name}: {size} bytes of static thread-local storage, at most {args.max_bytes}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
