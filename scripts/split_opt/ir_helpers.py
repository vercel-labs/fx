"""Shared helpers for split-opt LLVM IR and assembly passes.

Kept free of PGSO package imports so both split-opt and PGSO can share them
without circular imports.
"""

from __future__ import annotations

import ctypes as C
import os
import pathlib
import re
import shlex
from collections.abc import Sequence
from typing import Any

from scripts import zig_verbose
from scripts.zig_imports import display


class PgsoError(RuntimeError):
    pass


# A function name in textual LLVM IR, from its `@` to the `(` that opens its
# parameters. LLVM's AsmWriter prints quoted identifiers via printEscapedString:
# `\\` for a literal backslash and `\XX` for `"` (`\22`) and non-printable or
# non-ASCII bytes. Other names are plain identifiers.
LLVM_FUNCTION_NAME = re.compile(
    r'@("(?:[^"\\]|\\\\|\\[0-9a-fA-F]{2})*"|[-A-Za-z$._][-A-Za-z$._0-9]*)\('
)


def skip_llvm_string(line: str, index: int) -> int:
    """The index just past the quoted LLVM string that opens at `line[index]`."""
    index += 1
    while index < len(line) and line[index] != '"':
        index += 2 if line[index] == "\\" else 1
    if index >= len(line):
        raise PgsoError("invalid LLVM function definition")
    return index + 1


def find_llvm_function_at(line: str) -> int:
    """The index of the first `@` outside a quoted string, such as a Zig
    return type `%"core.Wrap(@import(\\22std\\22))"`."""
    index = 0
    while index < len(line):
        if line[index] == '"':
            index = skip_llvm_string(line, index)
        elif line[index] == "@":
            return index
        else:
            index += 1
    raise PgsoError("invalid LLVM function definition")


def decode_llvm_identifier(value: str, *, encoding: str = "utf-8") -> str:
    """`value` without its quotes and escapes. `encoding` is the one the IR
    text was read with: each escape is one byte in that encoding."""
    if not value.startswith('"'):
        return value
    raw = value[1:-1]
    decoded = bytearray()
    index = 0
    while index < len(raw):
        if raw[index] == "\\":
            if index + 1 < len(raw) and raw[index + 1] == "\\":
                decoded.append(0x5C)
                index += 2
            elif index + 2 < len(raw):
                try:
                    decoded.append(int(raw[index + 1 : index + 3], 16))
                except ValueError as error:
                    raise PgsoError("invalid escape in LLVM function name") from error
                index += 3
            else:
                raise PgsoError("invalid escape in LLVM function name")
        else:
            decoded.extend(raw[index].encode(encoding))
            index += 1
    try:
        return decoded.decode(encoding)
    except UnicodeDecodeError as error:
        raise PgsoError(f"invalid {encoding} in LLVM function name") from error


def resolved(path: pathlib.Path, what: str) -> pathlib.Path:
    """`path.resolve()`. Python 3.12 raises RuntimeError for a symlink loop
    (3.13 and later return the path, and the next check raises ELOOP): that
    is PgsoError `could not read <what>: <path>: symlink loop`."""
    try:
        return path.resolve()
    except RuntimeError as error:
        raise PgsoError(f"could not read {what}: {display(str(path))}: symlink loop") from error
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def path_error(path: pathlib.Path, error: OSError) -> str:
    """`path` and why `error` failed, escaped, for "could not read <what>: ".
    When the error names another file or folder, such as a locked folder
    inside `path`, that one is named after `path`."""
    failed = error.filename
    inside = ""
    if failed is not None and pathlib.Path(os.fsdecode(failed)) != path:
        inside = f"{display(os.fsdecode(failed))}: "
    return f"{display(str(path))}: {inside}{error.strerror or error}"


# GitHub Actions also reads the older "##[command]" form of a workflow
# command, and finds it anywhere in a line, not only at its start, so no
# gutter can stop it. The runner looks for these exact three characters.
LEGACY_COMMAND_MARKER = "##["


def display_line(text: str) -> str:
    """`text` made safe to print on one line, as `display` makes it, and safe
    in a CI log too: the "[" of every LEGACY_COMMAND_MARKER is written as
    \\x5b, as display() writes a byte it escapes, so outside text such as a
    path cannot start a "##[add-mask]" or "##[error]" command. The result
    holds no marker, so it stays the same when it is shown again."""
    return display(text).replace(LEGACY_COMMAND_MARKER, "##\\x5b")


class PipelineCancelled(BaseException):
    """SIGINT or SIGTERM ended a `cancellation_guard` block. Like
    `KeyboardInterrupt`, it subclasses `BaseException` rather than `Exception`
    so retry, fallback, and checkpoint-verification handlers never swallow it."""


ATTR_INDEX_FUNCTION = 0xFFFFFFFF

_LLVM_SIGS: tuple[tuple[str, list[Any], Any], ...] = (
    ("LLVMContextCreate", [], C.c_void_p),
    ("LLVMContextDispose", [C.c_void_p], None),
    (
        "LLVMCreateMemoryBufferWithContentsOfFile",
        [C.c_char_p, C.POINTER(C.c_void_p), C.POINTER(C.c_char_p)],
        C.c_int,
    ),
    ("LLVMParseBitcodeInContext2", [C.c_void_p, C.c_void_p, C.POINTER(C.c_void_p)], C.c_int),
    ("LLVMDisposeMemoryBuffer", [C.c_void_p], None),
    ("LLVMDisposeModule", [C.c_void_p], None),
    ("LLVMDisposeMessage", [C.c_void_p], None),
    ("LLVMWriteBitcodeToFile", [C.c_void_p, C.c_char_p], C.c_int),
    ("LLVMGetFirstFunction", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextFunction", [C.c_void_p], C.c_void_p),
    ("LLVMIsDeclaration", [C.c_void_p], C.c_int),
    ("LLVMGetValueName2", [C.c_void_p, C.POINTER(C.c_size_t)], C.c_char_p),
    ("LLVMGetEnumAttributeKindForName", [C.c_char_p, C.c_size_t], C.c_uint),
    ("LLVMGetEnumAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_uint], C.c_void_p),
    ("LLVMCreateEnumAttribute", [C.c_void_p, C.c_uint, C.c_uint64], C.c_void_p),
    ("LLVMAddAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_void_p], None),
    ("LLVMRemoveEnumAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_uint], None),
    ("LLVMGetFirstBasicBlock", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextBasicBlock", [C.c_void_p], C.c_void_p),
    ("LLVMGetFirstInstruction", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextInstruction", [C.c_void_p], C.c_void_p),
    ("LLVMGetNumOperands", [C.c_void_p], C.c_int),
    ("LLVMGetOperand", [C.c_void_p, C.c_uint], C.c_void_p),
    ("LLVMIsAFunction", [C.c_void_p], C.c_void_p),
)


def _load_libllvm(path: str) -> C.CDLL:
    lib = C.CDLL(path)
    for name, argtypes, restype in _LLVM_SIGS:
        sym = getattr(lib, name)
        sym.argtypes = argtypes
        if restype is not None:
            sym.restype = restype
    return lib


def _value_name(lib: C.CDLL, val: C.c_void_p) -> str:
    size = C.c_size_t(0)
    raw = lib.LLVMGetValueName2(val, C.byref(size))
    return raw[: size.value].decode("utf-8", "surrogateescape") if raw else ""


def _load_module(lib: C.CDLL, bc_path: pathlib.Path) -> tuple[C.c_void_p, C.c_void_p]:
    ctx = lib.LLVMContextCreate()
    buf = C.c_void_p()
    err = C.c_char_p()
    if lib.LLVMCreateMemoryBufferWithContentsOfFile(
        str(bc_path).encode("utf-8"), C.byref(buf), C.byref(err)
    ) != 0:
        msg = err.value.decode("utf-8", "replace") if err.value else "unknown error"
        if err.value:
            lib.LLVMDisposeMessage(err)
        lib.LLVMContextDispose(ctx)
        raise RuntimeError(f"could not read bitcode {bc_path}: {msg}")
    mod = C.c_void_p()
    rc = lib.LLVMParseBitcodeInContext2(ctx, buf, C.byref(mod))
    lib.LLVMDisposeMemoryBuffer(buf)
    if rc != 0:
        lib.LLVMContextDispose(ctx)
        raise RuntimeError(f"could not parse bitcode {bc_path}")
    return ctx, mod


# Zig 0.17.1 writes `-femit-llvm-bc` after LLVM has optimized the module, but
# PGSO instruments and optimizes the module Zig generated, which is what 0.17.0
# wrote there. Only `--verbose-llvm-bc=PATH` still writes that module, and
# `zig build` can't pass it to one step, so `pgso-ir` runs a no-emit check
# (`-fno-emit-bin`) with `--verbose` and the compile it printed runs again with
# `--verbose-llvm-bc=PATH` (either `-fno-emit-bin` for bitcode-only builds or
# `-femit-bin=CONTROL` to emit both the ReleaseSafe control binary and
# unoptimized bitcode in one `zig build-exe` pass).
def unoptimized_bitcode_argv(
    build_output: str,
    bitcode: pathlib.Path,
    *,
    control_binary: pathlib.Path | None = None,
    control_cache: pathlib.Path | None = None,
    control_flags: Sequence[str] = (),
) -> tuple[str, ...]:
    """The compile `zig build pgso-ir --verbose` printed, changed to write the
    module Zig generated to `bitcode` (and optionally the ReleaseSafe control
    binary in the same `zig build-exe` pass)."""
    compiles = [
        command
        for command in zig_verbose.commands(build_output)
        if " -fno-emit-bin" in command or " -femit-llvm-bc" in command
    ]
    if len(compiles) != 1:
        raise PgsoError(f"pgso-ir must print one compile that emits LLVM bitcode, found {len(compiles)}")
    argv = shlex.split(compiles[0])
    emit_markers = argv.count("-fno-emit-bin") + argv.count("-femit-llvm-bc")
    if emit_markers != 1 or argv.count("--listen=-") != 1:
        raise PgsoError(f"unexpected pgso-ir compile: {compiles[0]}")
    kept: list[str] = []
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument in ("-femit-llvm-bc", "--listen=-", "-fno-emit-bin") or argument.startswith("-femit-bin"):
            index += 1
            continue
        if control_cache is not None and argument == "--cache-dir" and index + 1 < len(argv):
            kept.extend(("--cache-dir", str(control_cache)))
            index += 2
            continue
        if control_cache is not None and argument.startswith("--cache-dir="):
            kept.append(f"--cache-dir={control_cache}")
            index += 1
            continue
        kept.append(argument)
        index += 1
    # Without `--listen=-`, `zig test` would run the tests it built.
    no_exec = ("--test-no-exec",) if kept[1:2] == ["test"] else ()
    if control_binary is not None:
        return (
            *kept,
            *no_exec,
            f"-femit-bin={control_binary}",
            f"--verbose-llvm-bc={bitcode}",
            *control_flags,
        )
    return (*kept, *no_exec, "-fno-emit-bin", f"--verbose-llvm-bc={bitcode}")


def parse_compiler_runtime(
    output: str,
    *,
    cwd: pathlib.Path | None = None,
) -> pathlib.Path:
    lines = tuple(line.strip() for line in output.splitlines() if line.strip())
    link_lines = tuple(line for line in lines if line.startswith("zig ld "))
    unknown_lines = tuple(
        line
        for line in lines
        if not line.startswith(("zig ar ", "zig ld "))
    )
    if len(link_lines) != 1 or unknown_lines:
        raise PgsoError(
            "unexpected compiler runtime probe output; expected one zig ld line"
        )
    if cwd is None:
        matches = re.findall(
            r"(?<![^\s\"'])(/[^\s\"']*libcompiler_rt\.a)(?![^\s\"'])",
            link_lines[0],
        )
        unique = tuple(dict.fromkeys(matches))
        if len(unique) != 1:
            raise PgsoError(
                "compiler runtime probe must contain exactly one absolute "
                f"libcompiler_rt.a path; found {len(unique)}"
            )
        return pathlib.Path(unique[0])
    # Zig 0.17 prints paths inside ZIG_GLOBAL_CACHE_DIR relative to cwd even
    # when ZIG_GLOBAL_CACHE_DIR itself is absolute (for example
    # cache/global/o/.../libcompiler_rt.a when cwd is paths.root).
    base = resolved(cwd, "compiler runtime probe working directory")
    raw_matches = re.findall(
        r"(?<![^\s\"'])((?:[^\s\"']*/)?libcompiler_rt\.a)(?![^\s\"'])",
        link_lines[0],
    )
    found_paths: list[pathlib.Path] = []
    seen: set[pathlib.Path] = set()
    for raw in raw_matches:
        candidate = pathlib.Path(raw)
        if not candidate.is_absolute():
            candidate = resolved(base / candidate, "Zig compiler runtime archive")
        key = resolved(candidate, "Zig compiler runtime archive")
        if key not in seen:
            seen.add(key)
            found_paths.append(candidate)
    if len(found_paths) != 1:
        raise PgsoError(
            "compiler runtime probe must contain exactly one absolute "
            f"libcompiler_rt.a path; found {len(found_paths)}"
        )
    return found_paths[0]


ZIG_CC_LINK_FLAGS = ("-Wl,--gc-sections",)
