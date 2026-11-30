"""Fail CI when any Zig test declared under src/ is missing from the test binaries.

Reads every `test "..."` block in `.zig` files under `src/` and compares them
against the test metadata reported over `--listen=-` by the compiled test
executables (`exe_tests`, `session_manager_hook_tests`, `fuzz_seed_tests`,
and `flight_recorder_lab_tests`).

Run through Zig: `zig build check-tests-reached`
Run directly: `python3 -m scripts.check_reached_tests --binary src=zig-out/bin/fx-test ...`
"""

from __future__ import annotations

import argparse
import pathlib
import re
import struct
import subprocess
import sys
from dataclasses import dataclass

_TEST_HEADER_RE = re.compile(r'^[ \t]*test[ \t]+"((?:[^"\\]|\\.)*)"[ \t]*\{', re.MULTILINE)
_TAG_EXIT = 0
_TAG_QUERY_TEST_METADATA = 4
_EXPECTED_METADATA_TAG = 3


@dataclass(frozen=True)
class BinarySpec:
    subroot: pathlib.Path
    binary: pathlib.Path


@dataclass(frozen=True)
class MissingTest:
    file: str
    name: str


def _unescape_zig_string(raw: str) -> str:
    out: list[str] = []
    i = 0
    while i < len(raw):
        if raw[i] == "\\" and i + 1 < len(raw):
            esc = raw[i + 1]
            if esc == "n":
                out.append("\n")
                i += 2
            elif esc == "r":
                out.append("\r")
                i += 2
            elif esc == "t":
                out.append("\t")
                i += 2
            elif esc == "\\":
                out.append("\\")
                i += 2
            elif esc == '"':
                out.append('"')
                i += 2
            elif esc == "'":
                out.append("'")
                i += 2
            elif esc == "x" and i + 3 < len(raw):
                out.append(chr(int(raw[i + 2 : i + 4], 16)))
                i += 4
            elif esc == "u" and i + 2 < len(raw) and raw[i + 2] == "{":
                end = raw.index("}", i + 3)
                out.append(chr(int(raw[i + 3 : end], 16)))
                i = end + 1
            else:
                out.append(raw[i : i + 2])
                i += 2
        else:
            out.append(raw[i])
            i += 1
    return "".join(out)


def _strip_comments_and_multiline_strings(source: str) -> str:
    lines: list[str] = []
    for line in source.splitlines():
        stripped = line.lstrip()
        if stripped.startswith("//") or stripped.startswith("\\\\"):
            lines.append("")
        else:
            lines.append(line)
    return "\n".join(lines)


def extract_declared_tests(source: str) -> list[str]:
    """Return every named `test "..." {` declared in a Zig source file."""
    cleaned = _strip_comments_and_multiline_strings(source)
    return [_unescape_zig_string(match.group(1)) for match in _TEST_HEADER_RE.finditer(cleaned)]


def scan_declared_tests(src_root: pathlib.Path, repo_root: pathlib.Path) -> dict[str, list[str]]:
    """Map repo-relative `.zig` paths under `src_root` to their declared test names."""
    declared: dict[str, list[str]] = {}
    for path in sorted(src_root.rglob("*.zig")):
        names = extract_declared_tests(path.read_text(encoding="utf-8", errors="replace"))
        if names:
            declared[path.resolve().relative_to(repo_root.resolve()).as_posix()] = names
    return declared


def _read_exact(stream, count: int) -> bytes:
    buf = bytearray()
    while len(buf) < count:
        chunk = stream.read(count - len(buf))
        if not chunk:
            break
        buf.extend(chunk)
    return bytes(buf)


def _read_message(stream) -> tuple[int, bytes] | None:
    header = _read_exact(stream, 8)
    if len(header) < 8:
        return None
    tag, length = struct.unpack("<II", header)
    return tag, _read_exact(stream, length)


def read_runner_test_names(binary: pathlib.Path) -> list[str]:
    """Query a Zig test executable over `--listen=-` and return all registered test names."""
    proc = subprocess.Popen(
        [str(binary), "--listen=-"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc.stdin is not None and proc.stdout is not None
    try:
        hello = _read_message(proc.stdout)
        if hello is None:
            _, stderr = proc.communicate(timeout=10)
            raise RuntimeError(f"{binary} closed stdout before hello: {stderr.decode(errors='replace')}")
        proc.stdin.write(struct.pack("<II", _TAG_QUERY_TEST_METADATA, 0))
        proc.stdin.flush()
        meta = _read_message(proc.stdout)
        if meta is None or meta[0] != _EXPECTED_METADATA_TAG:
            raise RuntimeError(f"{binary} returned unexpected metadata message: {meta}")
        payload = meta[1]
        proc.stdin.write(struct.pack("<II", _TAG_EXIT, 0))
        proc.stdin.flush()
    finally:
        _, stderr = proc.communicate(timeout=15)
    if proc.returncode != 0:
        raise RuntimeError(f"{binary} --listen=- exited {proc.returncode}: {stderr.decode(errors='replace')}")

    str_bytes_len, tests_len = struct.unpack("<II", payload[:8])
    strings_raw = payload[-str_bytes_len:] if str_bytes_len else b""
    offsets = struct.unpack(f"<{tests_len}I", payload[8 : 8 + 4 * tests_len])
    names: list[str] = []
    for off in offsets:
        end = strings_raw.find(b"\x00", off)
        names.append(strings_raw[off:end].decode("utf-8", errors="replace"))
    return names


def map_runner_names(
    subroot: pathlib.Path,
    repo_root: pathlib.Path,
    runner_names: list[str],
) -> dict[str, set[str]]:
    """Map runner test names back to repo-relative `.zig` file paths under `subroot`."""
    by_file: dict[str, set[str]] = {}
    resolved_root = subroot.resolve()
    resolved_repo = repo_root.resolve()
    for full in runner_names:
        if ".test." in full:
            module_prefix, test_name = full.split(".test.", 1)
        elif ".decltest." in full:
            module_prefix, test_name = full.split(".decltest.", 1)
        else:
            continue
        parts = module_prefix.split(".")
        for k in range(len(parts), 0, -1):
            candidate = resolved_root.joinpath(*parts[:k]).with_suffix(".zig")
            if candidate.is_file():
                rel = candidate.relative_to(resolved_repo).as_posix()
                by_file.setdefault(rel, set()).add(test_name)
                break
    return by_file


def find_unreached_tests(
    declared_by_file: dict[str, list[str]],
    reached_by_file: dict[str, set[str]],
) -> list[MissingTest]:
    """Return every `(file, name)` declared in source that never appears in `reached_by_file`."""
    missing: list[MissingTest] = []
    for file_path, names in sorted(declared_by_file.items()):
        reached = reached_by_file.get(file_path, set())
        for name in names:
            if name not in reached:
                missing.append(MissingTest(file=file_path, name=name))
    return missing


def _parse_binary_spec(raw: str, repo_root: pathlib.Path) -> BinarySpec:
    if "=" in raw:
        subroot_str, binary_str = raw.split("=", 1)
        subroot = pathlib.Path(subroot_str)
    else:
        subroot = pathlib.Path("src")
        binary_str = raw
    if not subroot.is_absolute():
        subroot = repo_root / subroot
    binary = pathlib.Path(binary_str)
    if not binary.is_absolute():
        binary = repo_root / binary
    return BinarySpec(subroot=subroot, binary=binary)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify every declared Zig test under src/ is reached.")
    parser.add_argument("--repo-root", default=".", help="Repository root containing src/ (default: .)")
    parser.add_argument("--src-root", default="src", help="Source tree root relative to repo-root (default: src)")
    parser.add_argument(
        "--binary",
        action="append",
        required=True,
        help="Test binary as [subroot=]path (may be given multiple times)",
    )
    args = parser.parse_args(argv)

    repo_root = pathlib.Path(args.repo_root).resolve()
    src_root = pathlib.Path(args.src_root)
    if not src_root.is_absolute():
        src_root = repo_root / src_root

    declared = scan_declared_tests(src_root, repo_root)
    reached: dict[str, set[str]] = {}
    for raw in args.binary:
        spec = _parse_binary_spec(raw, repo_root)
        runner_names = read_runner_test_names(spec.binary)
        for file_path, names in map_runner_names(spec.subroot, repo_root, runner_names).items():
            reached.setdefault(file_path, set()).update(names)

    missing = find_unreached_tests(declared, reached)
    total_declared = sum(len(names) for names in declared.values())
    if missing:
        by_file: dict[str, list[str]] = {}
        for item in missing:
            by_file.setdefault(item.file, []).append(item.name)
        print(
            f"error: {len(missing)} declared tests across {len(by_file)} files were not reached by any test binary:",
            file=sys.stderr,
        )
        for file_path, names in sorted(by_file.items()):
            print(f"  {file_path} ({len(names)} missing):", file=sys.stderr)
            for name in names:
                print(f"    - {name}", file=sys.stderr)
        return 1

    print(f"ok: all {total_declared} declared tests across {len(declared)} files are reached.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
