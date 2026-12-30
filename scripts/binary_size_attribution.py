"""Names the symbols behind a Linux ReleaseSafe size growth. It builds the
head commit and the base commit unstripped, one `zig build -Dstrip=false`
each with the Zig that commit pins, reads each binary's `.symtab` (or
`nm -S --defined-only` text), and writes the top growing namespaces and
functions to the step summary. Binary Size runs it on a growth warning or a
ceiling breach (`.github/workflows/pr.yml` `binary-size`); it is best-effort."""

from __future__ import annotations

import argparse
import contextlib
import json
import math
import os
import pathlib
import re
import signal
import struct
import subprocess
import sys
import tempfile
from collections.abc import Iterator, Mapping, Sequence

from scripts import child_process, clean_git
from scripts.binary_size import KIB, SHA_PATTERN, BinarySizeError, format_kib, format_mib, read_outside_text
from scripts.zig_imports import display


ZIG_BUILD_TIMEOUT_S = 900.0
GIT_WORKTREE_TIMEOUT_S = 120.0
# How much of a failed command's stderr its error shows, from the end.
FAILURE_EXCERPT_CHARS = 2000

NM_LINE_PATTERN = re.compile(r"^([0-9A-Fa-f]+)\s+([0-9A-Fa-f]+)\s+([A-Za-z])\s+(.+)$")
NM_CODE_TYPES = frozenset({"T", "t", "W", "w"})

ELF_MAGIC = b"\x7fELF"
ELF_CLASS_64 = 2
ELF_DATA_LSB = 1
ELF_HEADER_BYTES = 64
ELF_SECTION_HEADER_BYTES = 64
ELF_SYMBOL_BYTES = 24
ELF_SHT_SYMTAB = 2
ELF_SHT_STRTAB = 3
ELF_STT_FUNC = 2
TWO_SEGMENT_NAMESPACE_ROOTS = frozenset({"core", "tools", "acp", "ui"})
UNNAMED_NAMESPACE = "<unnamed>"
TOP_NAMESPACES = 10
TOP_FUNCTIONS = 15


class AttributionCancelled(BinarySizeError):
    """Ctrl-C, SIGTERM, or SIGHUP ended the attribution."""


def _read_c_string(buf: bytes, start: int, end: int, label: str) -> str:
    if start < 0 or start >= end or end > len(buf):
        raise BinarySizeError(f"{label} string offset out of bounds")
    nul = buf.find(b"\x00", start, end)
    if nul == -1:
        raise BinarySizeError(f"{label} string is not NUL-terminated")
    return buf[start:nul].decode("utf-8", "surrogateescape")


def _elf64_sections(buf: bytes, path: pathlib.Path) -> list[tuple[int, ...]]:
    """The section headers of a little-endian ELF64 file."""
    if len(buf) < ELF_HEADER_BYTES or buf[:4] != ELF_MAGIC:
        raise BinarySizeError(f"not an ELF file: {path}")
    if buf[4] != ELF_CLASS_64 or buf[5] != ELF_DATA_LSB:
        raise BinarySizeError(f"expected little-endian ELF64: {path}")
    e_shoff, _, _, _, e_shentsize, e_shnum, _e_shstrndx = struct.unpack_from("<QIIHHHH", buf, 40)
    if e_shoff == 0 or e_shnum == 0 or e_shentsize < ELF_SECTION_HEADER_BYTES:
        raise BinarySizeError(f"ELF file has no section table: {path}")
    if e_shoff + e_shnum * e_shentsize > len(buf):
        raise BinarySizeError(f"ELF section table is truncated: {path}")
    return [struct.unpack_from("<IIQQQQIIQQ", buf, e_shoff + index * e_shentsize) for index in range(e_shnum)]


def _symbol_tables(buf: bytes, path: pathlib.Path) -> tuple[tuple[int, int, int], tuple[int, int]]:
    """`.symtab`'s offset, size, and entry size, and its string table's
    offset and end, each checked to lie inside the file."""
    sections = _elf64_sections(buf, path)
    symtab = next((sec for sec in sections if sec[1] == ELF_SHT_SYMTAB), None)
    if symtab is None:
        raise BinarySizeError(f"ELF file has no .symtab section: {path}")
    sh_off, sh_size, sh_link, sh_entsize = symtab[4], symtab[5], symtab[6], symtab[9]
    if sh_entsize < ELF_SYMBOL_BYTES or sh_off + sh_size > len(buf) or sh_size % sh_entsize != 0:
        raise BinarySizeError(f"ELF .symtab section is malformed: {path}")
    if sh_link >= len(sections):
        raise BinarySizeError(f"ELF .symtab string table index is out of range: {path}")
    strtab = sections[sh_link]
    if strtab[1] != ELF_SHT_STRTAB:
        raise BinarySizeError(f"ELF .symtab string table is not a string table: {path}")
    str_off, str_end = strtab[4], strtab[4] + strtab[5]
    if str_end > len(buf):
        raise BinarySizeError(f"ELF .strtab section is truncated: {path}")
    return (sh_off, sh_size, sh_entsize), (str_off, str_end)


def read_elf64_function_symbols(path: pathlib.Path) -> dict[str, int]:
    """Read sized `STT_FUNC` symbol totals from an unstripped little-endian ELF64
    file's `.symtab`, deduplicating aliases that share `(address, size)`."""
    if not path.is_file():
        raise BinarySizeError(f"ELF binary does not exist: {path}")
    buf = path.read_bytes()
    (sh_off, sh_size, sh_entsize), (str_off, str_end) = _symbol_tables(buf, path)
    totals: dict[str, int] = {}
    seen_address_sizes: set[tuple[int, int]] = set()
    for offset in range(sh_off, sh_off + sh_size, sh_entsize):
        st_name, st_info, _, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", buf, offset)
        if (st_info & 0xF) != ELF_STT_FUNC or st_size == 0 or st_shndx == 0:
            continue
        key = (st_value, st_size)
        if key in seen_address_sizes:
            continue
        seen_address_sizes.add(key)
        name = _read_c_string(buf, str_off + st_name, str_end, str(path)) or UNNAMED_NAMESPACE
        totals[name] = totals.get(name, 0) + st_size
    return totals


def parse_nm_symbols(text: str) -> dict[str, int]:
    """Parse `llvm-nm -S --defined-only` / `nm -S --defined-only` text symbols
    for code symbols (`T`/`t`/`W`/`w`), deduplicating `(address, size)` aliases."""
    totals: dict[str, int] = {}
    seen_address_sizes: set[tuple[int, int]] = set()
    for raw_line in text.splitlines():
        match = NM_LINE_PATTERN.match(raw_line.strip())
        if match is None or match.group(3) not in NM_CODE_TYPES:
            continue
        key = (int(match.group(1), 16), int(match.group(2), 16))
        if key[1] <= 0 or key in seen_address_sizes:
            continue
        seen_address_sizes.add(key)
        name = match.group(4).strip() or UNNAMED_NAMESPACE
        totals[name] = totals.get(name, 0) + key[1]
    return totals


def _split_segments(name: str) -> list[str]:
    segments: list[str] = []
    depth = 0
    start = 0
    for index, char in enumerate(name):
        if char == "(":
            depth += 1
        elif char == ")" and depth > 0:
            depth -= 1
        elif char == "." and depth == 0:
            segments.append(name[start:index])
            start = index + 1
    segments.append(name[start:])
    return segments


def namespace_of(name: str) -> str:
    if not name or name == UNNAMED_NAMESPACE:
        return UNNAMED_NAMESPACE
    segments = _split_segments(name)
    if len(segments) >= 2 and segments[0] in TWO_SEGMENT_NAMESPACE_ROOTS:
        return f"{segments[0]}.{segments[1]}"
    return segments[0]


def _namespace_totals(symbols: Mapping[str, int]) -> dict[str, int]:
    totals: dict[str, int] = {}
    for name, size in symbols.items():
        namespace = namespace_of(name)
        totals[namespace] = totals.get(namespace, 0) + size
    return totals


def _growing(base: Mapping[str, int], head: Mapping[str, int], key: str) -> list[dict[str, object]]:
    """A row for each name that grew, the largest growth first."""
    rows: list[dict[str, object]] = []
    for name in set(base) | set(head):
        b = base.get(name, 0)
        h = head.get(name, 0)
        if h > b:
            rows.append({key: name, "base_bytes": b, "head_bytes": h, "delta_bytes": h - b})
    rows.sort(key=lambda row: (-int(row["delta_bytes"]), str(row[key])))
    return rows


def diff_symbol_sizes(
    base_symbols: Mapping[str, int],
    head_symbols: Mapping[str, int],
    *,
    top_namespaces: int = TOP_NAMESPACES,
    top_functions: int = TOP_FUNCTIONS,
) -> dict[str, object]:
    namespaces = _growing(_namespace_totals(base_symbols), _namespace_totals(head_symbols), "namespace")
    functions = _growing(base_symbols, head_symbols, "name")
    for row in functions:
        row["namespace"] = namespace_of(str(row["name"]))
    return {
        "base_code_bytes": sum(base_symbols.values()),
        "head_code_bytes": sum(head_symbols.values()),
        "total_code_delta_bytes": sum(head_symbols.values()) - sum(base_symbols.values()),
        "top_namespaces": namespaces[:top_namespaces],
        "top_functions": functions[:top_functions],
    }


def _pgso_line(total_delta_bytes: int, pgso_ratio: float | None, pgso_nightly_sha: str | None) -> str:
    if type(pgso_ratio) not in (int, float) or not math.isfinite(pgso_ratio) or pgso_ratio <= 0:
        return "- Estimated PGSO delta: unavailable (no recent nightly ratio)"
    est_pgso = round(total_delta_bytes * pgso_ratio)
    nightly_note = (
        f" (nightly `{display(pgso_nightly_sha[:10])}`, ratio {pgso_ratio:.4f})"
        if pgso_nightly_sha
        else f" (ratio {pgso_ratio:.4f})"
    )
    return (
        f"- Estimated PGSO delta: **{est_pgso:+,} bytes** "
        f"({format_kib(est_pgso, signed=True)}, {format_mib(est_pgso, signed=True)}){nightly_note}"
    )


def _top_tables(diff: Mapping[str, object]) -> list[str]:
    top_ns = diff["top_namespaces"]
    top_fn = diff["top_functions"]
    assert isinstance(top_ns, list)
    assert isinstance(top_fn, list)
    lines = ["", f"### Top {TOP_NAMESPACES} growing namespaces", ""]
    if not top_ns:
        lines.append("No growing namespaces detected.")
    else:
        lines.extend(["| Namespace | Delta (bytes) | Delta (KiB) | Head (KiB) |", "| --- | ---: | ---: | ---: |"])
        for row in top_ns:
            d = int(row["delta_bytes"])
            h = int(row["head_bytes"])
            lines.append(f"| `{display(str(row['namespace']))}` | {d:+,} | {d / KIB:+,.2f} | {h / KIB:,.2f} |")
    lines.extend(["", f"### Top {TOP_FUNCTIONS} growing functions", ""])
    if not top_fn:
        lines.append("No growing functions detected.")
    else:
        lines.extend(["| Function | Namespace | Delta (bytes) | Delta (KiB) |", "| --- | --- | ---: | ---: |"])
        for row in top_fn:
            d = int(row["delta_bytes"])
            lines.append(
                f"| `{display(str(row['name']))}` | `{display(str(row['namespace']))}` | {d:+,} | {d / KIB:+,.2f} |"
            )
    return lines


def format_attribution_markdown(
    *,
    target: str,
    total_delta_bytes: int,
    diff: Mapping[str, object],
    pgso_ratio: float | None = None,
    pgso_nightly_sha: str | None = None,
) -> str:
    code_delta = int(diff["total_code_delta_bytes"])
    lines: list[str] = [
        "",
        f"## Size growth attribution (`{display(target)}`)",
        "",
        (
            f"- Total ReleaseSafe delta: **{total_delta_bytes:+,} bytes** "
            f"({format_kib(total_delta_bytes, signed=True)}, "
            f"{format_mib(total_delta_bytes, signed=True)})"
        ),
        _pgso_line(total_delta_bytes, pgso_ratio, pgso_nightly_sha),
        f"- Unstripped `.symtab` function delta: {code_delta:+,} bytes ({format_kib(code_delta, signed=True)})",
        *_top_tables(diff),
    ]
    return "\n".join(lines) + "\n"


def _excerpt(text: str | bytes | None) -> str:
    """The end of a command's stderr, made safe to print on one line."""
    if isinstance(text, bytes):
        text = text.decode("utf-8", "surrogateescape")
    return display((text or "").strip()[-FAILURE_EXCERPT_CHARS:])


def _run_checked(argv: Sequence[str], *, what: str, timeout_s: float, **options: object) -> None:
    try:
        completed = child_process.run(argv, timeout_s=timeout_s, text=True, **options)
    except subprocess.TimeoutExpired as error:
        raise BinarySizeError(f"{what} timed out after {timeout_s:g} s: {_excerpt(error.stderr)}") from error
    if completed.returncode != 0:
        raise BinarySizeError(f"{what} failed (exit {completed.returncode}): {_excerpt(completed.stderr)}")


@contextlib.contextmanager
def _signals_cancel() -> Iterator[None]:
    """Turns Ctrl-C, SIGTERM, and SIGHUP into AttributionCancelled for the
    block, so its `finally` blocks remove the base worktree and the temporary
    folder. GitHub Actions sends SIGTERM when it cancels a job or the step runs
    out of time. The handler puts the script's handlers back before it raises,
    so a second signal ends the script at once (`child_process.Handlers`)."""

    def cancel(signum: int, _frame: object) -> None:
        handlers.restore()
        raise AttributionCancelled(f"attribution cancelled by {signal.Signals(signum).name}")

    handlers = child_process.Handlers({signum: cancel for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)})
    with handlers:
        yield


def zig_build_argv(*, zig: str, target: str, cache_dir: pathlib.Path, prefix: pathlib.Path) -> tuple[str, ...]:
    """The ReleaseSafe build of a commit that keeps its symbol table and
    installs the binary under `prefix`."""
    return (
        zig, "build",
        f"-Dtarget={target}", "-Doptimize=ReleaseSafe", "-Dstrip=false",
        "--cache-dir", str(cache_dir), "--prefix", str(prefix),
    )


def _build_unstripped(
    *,
    zig: str,
    repo_root: pathlib.Path,
    target: str,
    cache_dir: pathlib.Path,
    global_cache_dir: pathlib.Path,
    prefix: pathlib.Path,
) -> pathlib.Path:
    _run_checked(
        zig_build_argv(zig=zig, target=target, cache_dir=cache_dir, prefix=prefix),
        what=f"zig build -Dstrip=false in {repo_root}",
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        cwd=repo_root,
        env={**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(global_cache_dir)},
    )
    binary = prefix / "bin" / "fx"
    if not binary.is_file():
        raise BinarySizeError(f"zig build in {repo_root} wrote no binary at {binary}")
    return binary


@contextlib.contextmanager
def _base_worktree(repo_root: pathlib.Path, base_sha: str, path: pathlib.Path) -> Iterator[pathlib.Path]:
    """A detached worktree of `base_sha` at `path` for the block. It is
    removed however the block ends, also when the add itself was cut off."""
    git_env = clean_git.clean_git_environment()
    try:
        _run_checked(
            clean_git.git_command(repo_root, "worktree", "add", "--detach", str(path), base_sha),
            what=f"git worktree add for {base_sha}",
            timeout_s=GIT_WORKTREE_TIMEOUT_S,
            env=git_env,
        )
        yield path
    finally:
        if path.exists():
            try:
                _run_checked(
                    clean_git.git_command(repo_root, "worktree", "remove", "--force", str(path)),
                    what=f"git worktree remove {path}",
                    timeout_s=GIT_WORKTREE_TIMEOUT_S,
                    env=git_env,
                )
            except (BinarySizeError, OSError) as error:
                print(f"warning: {display(str(error))}", file=sys.stderr)


def _symbols_from_files(args: argparse.Namespace) -> tuple[dict[str, int], dict[str, int]] | None:
    """Base and head symbols from given nm text or ELF files, or None when
    the command names neither."""
    if args.base_nm is not None or args.head_nm is not None:
        if args.base_nm is None or args.head_nm is None:
            raise BinarySizeError("attribution requires both --base-nm and --head-nm")
        return (
            parse_nm_symbols(read_outside_text(args.base_nm, "nm output")),
            parse_nm_symbols(read_outside_text(args.head_nm, "nm output")),
        )
    if args.base_elf is not None or args.head_elf is not None:
        if args.base_elf is None or args.head_elf is None:
            raise BinarySizeError("attribution requires both --base-elf and --head-elf")
        return read_elf64_function_symbols(args.base_elf), read_elf64_function_symbols(args.head_elf)
    return None


def _symbols_from_builds(args: argparse.Namespace, work: pathlib.Path) -> tuple[dict[str, int], dict[str, int]]:
    """Base and head symbols from one unstripped build of each commit."""
    if not args.base_sha or not SHA_PATTERN.fullmatch(args.base_sha):
        raise BinarySizeError("attribution requires --base-elf/--head-elf, --base-nm/--head-nm, or a 40-hex --base-sha")
    repo_root = args.repo_root.resolve()
    global_cache = args.global_cache_dir or (work / "global-cache")
    head_elf = _build_unstripped(
        zig=args.head_zig,
        repo_root=repo_root,
        target=args.target,
        cache_dir=args.head_cache_dir or (work / "head-cache"),
        global_cache_dir=global_cache,
        prefix=work / "head-out",
    )
    with _base_worktree(repo_root, args.base_sha, work / "base-wt") as base_root:
        base_elf = _build_unstripped(
            zig=args.base_zig,
            repo_root=base_root,
            target=args.target,
            cache_dir=args.base_cache_dir or (work / "base-cache"),
            global_cache_dir=global_cache,
            prefix=work / "base-out",
        )
    return read_elf64_function_symbols(base_elf), read_elf64_function_symbols(head_elf)


def _read_pgso_ratio(path: pathlib.Path | None, target: str) -> tuple[float | None, str | None]:
    if path is None or not path.is_file():
        return None, None
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None, None
    targets = payload.get("targets") if isinstance(payload, dict) else None
    entry = targets.get(target) if isinstance(targets, dict) else None
    if not isinstance(entry, dict):
        return None, None
    ratio = entry.get("ratio")
    sha = payload.get("nightly_sha")
    if type(ratio) not in (int, float) or not math.isfinite(ratio) or ratio <= 0:
        return None, None
    return float(ratio), sha if isinstance(sha, str) else None


def _write_outputs(args: argparse.Namespace, markdown: str, payload: Mapping[str, object]) -> None:
    args.output_json.parent.mkdir(parents=True, exist_ok=True)
    args.output_markdown.parent.mkdir(parents=True, exist_ok=True)
    args.output_json.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    args.output_markdown.write_text(markdown, encoding="utf-8")
    print(markdown)
    if args.step_summary is not None:
        with args.step_summary.open("a", encoding="utf-8") as stream:
            stream.write(markdown)


def _parse_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="python3 -m scripts.binary_size_attribution",
        description="Attribute binary size growth across Zig namespaces and functions",
    )
    parser.add_argument("--target", required=True)
    parser.add_argument("--total-delta-bytes", type=int, required=True)
    parser.add_argument("--base-elf", type=pathlib.Path, default=None)
    parser.add_argument("--head-elf", type=pathlib.Path, default=None)
    parser.add_argument("--base-nm", type=pathlib.Path, default=None)
    parser.add_argument("--head-nm", type=pathlib.Path, default=None)
    parser.add_argument("--repo-root", type=pathlib.Path, default=pathlib.Path("."))
    parser.add_argument("--base-sha", default=None)
    parser.add_argument("--head-zig", default="zig", help="the Zig that the head commit pins")
    parser.add_argument("--base-zig", default="zig", help="the Zig that the base commit pins")
    parser.add_argument("--head-cache-dir", type=pathlib.Path, default=None)
    parser.add_argument("--base-cache-dir", type=pathlib.Path, default=None)
    parser.add_argument("--global-cache-dir", type=pathlib.Path, default=None)
    parser.add_argument("--pgso-estimate-json", type=pathlib.Path, default=None)
    parser.add_argument("--output-json", type=pathlib.Path, required=True)
    parser.add_argument("--output-markdown", type=pathlib.Path, required=True)
    parser.add_argument("--step-summary", type=pathlib.Path, default=None)
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = _parse_args(argv)
    try:
        with _signals_cancel(), tempfile.TemporaryDirectory(prefix="fx-binary-size-attr-") as tmp:
            symbols = _symbols_from_files(args)
            base_syms, head_syms = symbols if symbols is not None else _symbols_from_builds(args, pathlib.Path(tmp))
            diff = diff_symbol_sizes(base_syms, head_syms)
            pgso_ratio, pgso_sha = _read_pgso_ratio(args.pgso_estimate_json, args.target)
            markdown = format_attribution_markdown(
                target=args.target,
                total_delta_bytes=args.total_delta_bytes,
                diff=diff,
                pgso_ratio=pgso_ratio,
                pgso_nightly_sha=pgso_sha,
            )
            payload = {
                "schema_version": 1,
                "target": args.target,
                "total_delta_bytes": args.total_delta_bytes,
                "pgso_ratio": pgso_ratio,
                "pgso_nightly_sha": pgso_sha,
                **diff,
            }
            _write_outputs(args, markdown, payload)
    except (BinarySizeError, OSError) as error:
        raise SystemExit(display(str(error))) from error
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
