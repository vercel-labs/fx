from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import pathlib
import re
import shlex
import struct
import sys
import tempfile
from collections.abc import Mapping, Sequence

from scripts import child_process, clean_git, zig_verbose
from scripts.zig_imports import display


KIB = 1024
MIB = 1_048_576
CEILINGS_FILE = "scripts/binary-size-ceilings.json"
GROWTH_LABEL = "ci:size-growth"
WARN_GROWTH_BYTES = 16 * KIB
FAIL_GROWTH_BYTES = 32 * KIB
DEFAULT_WARNING_BYTES = WARN_GROWTH_BYTES
NEAR_CEILING_RATIO = 0.02
# Warn-only for the first week; flip to True in a one-line PR to fail CI.
ENFORCE_BUDGET = False
ZIG_BUILD_TIMEOUT_S = 900.0
GIT_WORKTREE_TIMEOUT_S = 120.0

SHA_PATTERN = re.compile(r"[0-9a-f]{40}")
TARGET_PATTERN = re.compile(r"[A-Za-z0-9_.-]+")
SEGMENT_PATTERN = re.compile(r"^Segment\s+(\S+):\s+(\d+)")
SECTION_PATTERN = re.compile(r"^Section\s+(\S+):\s+(\d+)")
ELF_SECTION_PATTERN = re.compile(r"^(\S+)\s+(\d+)\s+(?:0x)?[0-9A-Fa-f]+$")
NM_LINE_PATTERN = re.compile(r"^([0-9A-Fa-f]+)\s+([0-9A-Fa-f]+)\s+([A-Za-z])\s+(.+)$")

ELF_MAGIC = b"\x7fELF"
ELF_CLASS_64 = 2
ELF_DATA_LSB = 1
ELF_SHT_SYMTAB = 2
ELF_STT_FUNC = 2
TWO_SEGMENT_NAMESPACE_ROOTS = frozenset({"core", "tools", "acp", "ui"})
UNNAMED_NAMESPACE = "<unnamed>"
TOP_NAMESPACES = 10
TOP_FUNCTIONS = 15


class BinarySizeError(RuntimeError):
    pass


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def artifact_evidence(path: pathlib.Path, source_sha: str) -> dict[str, object]:
    if not path.is_file() or path.stat().st_size <= 0:
        raise BinarySizeError(f"binary is missing or empty: {path}")
    size_bytes = path.stat().st_size
    return {
        "source_sha": source_sha,
        "sha256": sha256_file(path),
        "size_bytes": size_bytes,
        "size_kib": size_bytes / KIB,
        "size_mib": size_bytes / MIB,
    }


def load_ceilings(path: pathlib.Path) -> dict[str, int]:
    if not path.is_file():
        raise BinarySizeError(f"ceilings file does not exist: {path}")
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise BinarySizeError(f"could not read ceilings file {path}: {error}") from error
    if not isinstance(raw, dict) or not raw:
        raise BinarySizeError(f"ceilings file must be a nonempty JSON object: {path}")
    ceilings: dict[str, int] = {}
    for target, entry in raw.items():
        if not isinstance(target, str) or not TARGET_PATTERN.fullmatch(target):
            raise BinarySizeError(f"invalid ceiling target in {path}: {target!r}")
        if not isinstance(entry, dict) or type(entry.get("bytes")) is not int or entry["bytes"] <= 0:
            raise BinarySizeError(f"invalid byte ceiling for {target} in {path}")
        ceilings[target] = entry["bytes"]
    return ceilings


def _unquote_git_path(raw: str) -> str:
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        inner = raw[1:-1]
        out = bytearray()
        index = 0
        escapes = {
            "a": 0x07, "b": 0x08, "f": 0x0C, "n": 0x0A,
            "r": 0x0D, "t": 0x09, "v": 0x0B, "\\": 0x5C, '"': 0x22,
        }
        while index < len(inner):
            ch = inner[index]
            if ch == "\\" and index + 1 < len(inner):
                nxt = inner[index + 1]
                if nxt in escapes:
                    out.append(escapes[nxt])
                    index += 2
                    continue
                if "0" <= nxt <= "7":
                    octal = inner[index + 1 : index + 4]
                    if len(octal) == 3 and all("0" <= c <= "7" for c in octal):
                        out.append(int(octal, 8))
                        index += 4
                        continue
            out.extend(ch.encode("utf-8"))
            index += 1
        return out.decode("utf-8", "replace")
    return raw


def parse_changed_files(text: str) -> tuple[tuple[str, str], ...]:
    """Parse `git diff --name-status` (normal or `-z` NUL-delimited) into
    `(status, path)` pairs without stripping spaces from filenames.

    For renames/copies (`R100` / `C100`), records both old and new paths so
    moving or renaming the ceilings file alongside another change is caught.
    """
    if "\x00" in text:
        tokens = text.split("\x00")
        if tokens and tokens[-1] == "":
            tokens.pop()
        entries: list[tuple[str, str]] = []
        index = 0
        while index < len(tokens):
            status = tokens[index]
            if not status:
                raise BinarySizeError("malformed NUL-delimited name-status output")
            needs_two = status[0] in ("R", "C")
            needed = 2 if needs_two else 1
            if index + needed >= len(tokens):
                raise BinarySizeError(f"truncated NUL-delimited name-status entry: {status!r}")
            for offset in range(1, needed + 1):
                entries.append((status, tokens[index + offset]))
            index += needed + 1
        return tuple(entries)

    entries = []
    for raw_line in text.splitlines():
        line = raw_line.rstrip("\r\n")
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            raise BinarySizeError(f"malformed name-status line: {line!r}")
        status = parts[0].strip()
        for raw_path in parts[1:]:
            if not raw_path:
                raise BinarySizeError(f"empty path in name-status line: {line!r}")
            entries.append((status, _unquote_git_path(raw_path)))
    return tuple(entries)


def parse_macho_sections(path: pathlib.Path) -> tuple[dict[str, int], dict[str, int]]:
    if not path.is_file():
        raise BinarySizeError(f"section report does not exist: {path}")
    segments: dict[str, int] = {}
    sections: dict[str, int] = {}
    seen_segments: set[str] = set()
    current_segment: str | None = None
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        segment_match = SEGMENT_PATTERN.match(line)
        if segment_match:
            current_segment = segment_match.group(1)
            if current_segment in seen_segments:
                raise BinarySizeError(
                    "section report contains duplicate segment "
                    f"{current_segment}: {path}"
                )
            seen_segments.add(current_segment)
            if current_segment != "__PAGEZERO":
                segments[current_segment] = int(segment_match.group(2))
            continue
        section_match = SECTION_PATTERN.match(line)
        if section_match and current_segment and current_segment != "__PAGEZERO":
            key = f"{current_segment}.{section_match.group(1)}"
            if key in sections:
                raise BinarySizeError(
                    f"section report contains duplicate section {key}: {path}"
                )
            sections[key] = int(section_match.group(2))
    if not segments:
        raise BinarySizeError(f"section report contains no Mach-O segments: {path}")
    if "__TEXT" not in segments:
        raise BinarySizeError(f"section report is missing __TEXT segment: {path}")
    return segments, sections


def parse_elf_sections(path: pathlib.Path) -> tuple[dict[str, int], dict[str, int]]:
    if not path.is_file():
        raise BinarySizeError(f"section report does not exist: {path}")
    sections: dict[str, int] = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        section_match = ELF_SECTION_PATTERN.match(raw_line.strip())
        if not section_match:
            continue
        name = section_match.group(1)
        if name in sections:
            raise BinarySizeError(
                f"section report contains duplicate section {name}: {path}"
            )
        sections[name] = int(section_match.group(2))
    if not sections:
        raise BinarySizeError(f"section report contains no ELF sections: {path}")
    if ".text" not in sections:
        raise BinarySizeError(f"section report is missing .text section: {path}")
    return {}, sections


def parse_sections(
    path: pathlib.Path,
    target: str,
) -> tuple[dict[str, int], dict[str, int]]:
    if target.endswith("-macos"):
        return parse_macho_sections(path)
    if target.endswith("-linux"):
        return parse_elf_sections(path)
    raise BinarySizeError(f"unsupported target: {target}")


def deltas(base: dict[str, int], head: dict[str, int]) -> dict[str, int]:
    return {
        key: head.get(key, 0) - base.get(key, 0)
        for key in sorted(set(base) | set(head))
        if head.get(key, 0) != base.get(key, 0)
    }


def format_kib(value: int, *, signed: bool = False) -> str:
    fmt = "+,.2f" if signed else ",.2f"
    return f"{format(value / KIB, fmt)} KiB"


def format_mib(value: int, *, signed: bool = False) -> str:
    fmt = "+.6f" if signed else ".6f"
    return f"{format(value / MIB, fmt)} MiB"


def _ceiling_change_failure(
    changed_files: Sequence[tuple[str, str]],
) -> str | None:
    ceiling_changed = any(
        path == CEILINGS_FILE and status != "A" for status, path in changed_files
    )
    others = sorted({path for _status, path in changed_files if path != CEILINGS_FILE})
    if not ceiling_changed or not others:
        return None
    shown = ", ".join(others[:5])
    more = f" and {len(others) - 5} more" if len(others) > 5 else ""
    return (
        f"{CEILINGS_FILE} changed together with other files ({shown}{more}). "
        "Change a ceiling in a pull request of its own."
    )


def judge_budget(
    *,
    target: str,
    head_bytes: int,
    base_bytes: int | None,
    ceiling_bytes: int | None,
    event: str = "pull_request",
    growth_label: bool = False,
    changed_files: Sequence[tuple[str, str]] | None = None,
    warn_growth_bytes: int = WARN_GROWTH_BYTES,
    fail_growth_bytes: int = FAIL_GROWTH_BYTES,
    near_ceiling_ratio: float = NEAR_CEILING_RATIO,
) -> dict[str, object]:
    if head_bytes <= 0:
        raise BinarySizeError("head size must be positive")
    if warn_growth_bytes <= 0 or fail_growth_bytes <= 0:
        raise BinarySizeError("growth thresholds must be positive")
    if warn_growth_bytes > fail_growth_bytes:
        raise BinarySizeError("warning threshold cannot exceed fail threshold")
    if ceiling_bytes is not None and ceiling_bytes <= 0:
        raise BinarySizeError("ceiling must be positive")

    warnings: list[str] = []
    failures: list[str] = []
    needs_attribution = False

    if base_bytes is not None:
        delta_bytes = head_bytes - base_bytes
        if delta_bytes >= fail_growth_bytes:
            needs_attribution = True
            detail = (
                f"{delta_bytes:+,} bytes ({format_kib(delta_bytes, signed=True)}, "
                f"{format_mib(delta_bytes, signed=True)})"
            )
            if event != "pull_request":
                warnings.append(
                    f"{target} ReleaseSafe grew by {detail} (threshold "
                    f"+{fail_growth_bytes // KIB} KiB; warn-only on {event})."
                )
            elif growth_label:
                warnings.append(
                    f"{target} ReleaseSafe grew by {detail}, allowed by the "
                    f"{GROWTH_LABEL} label."
                )
            else:
                failures.append(
                    f"{target} ReleaseSafe grew by {detail}, over the "
                    f"+{fail_growth_bytes // KIB} KiB limit. If this growth is intended, "
                    f"add the {GROWTH_LABEL} label and re-run."
                )
        elif delta_bytes >= warn_growth_bytes:
            needs_attribution = True
            detail = (
                f"{delta_bytes:+,} bytes ({format_kib(delta_bytes, signed=True)}, "
                f"{format_mib(delta_bytes, signed=True)})"
            )
            warnings.append(
                f"{target} ReleaseSafe grew by {detail}, at or above the "
                f"+{warn_growth_bytes // KIB} KiB warning threshold."
            )

    headroom_bytes: int | None = None
    if ceiling_bytes is not None:
        headroom_bytes = ceiling_bytes - head_bytes
        if head_bytes > ceiling_bytes:
            needs_attribution = True
            over = head_bytes - ceiling_bytes
            failures.append(
                f"{target} ReleaseSafe is {head_bytes:,} bytes ({format_mib(head_bytes)}), "
                f"{over:,} bytes ({format_kib(over)}) over its ceiling of "
                f"{ceiling_bytes:,} bytes ({format_mib(ceiling_bytes)})."
            )
        elif headroom_bytes <= near_ceiling_ratio * ceiling_bytes:
            # On a pull request that did not add bytes, avoid raising a warning
            # on every untouched PR while ceilings sit within 2% of main.
            grew = base_bytes is None or head_bytes > base_bytes
            if event != "pull_request" or grew:
                warnings.append(
                    f"{target} ReleaseSafe is {head_bytes:,} bytes ({format_mib(head_bytes)}), "
                    f"within {near_ceiling_ratio * 100:.0f}% of its ceiling of "
                    f"{ceiling_bytes:,} bytes ({format_mib(ceiling_bytes)}; "
                    f"{format_kib(headroom_bytes)} left). Raise the ceiling in a pull request "
                    "of its own before it blocks."
                )

    if event == "pull_request" and changed_files is not None:
        ceiling_failure = _ceiling_change_failure(changed_files)
        if ceiling_failure is not None:
            failures.append(ceiling_failure)

    return {
        "ceiling_bytes": ceiling_bytes,
        "ceiling_mib": ceiling_bytes / MIB if ceiling_bytes is not None else None,
        "headroom_bytes": headroom_bytes,
        "headroom_mib": headroom_bytes / MIB if headroom_bytes is not None else None,
        "warn_growth_bytes": warn_growth_bytes,
        "fail_growth_bytes": fail_growth_bytes,
        "event": event,
        "growth_label": growth_label,
        "warnings": warnings,
        "failures": failures,
        "needs_attribution": needs_attribution,
    }


def build_report(
    *,
    base_binary: pathlib.Path,
    head_binary: pathlib.Path,
    base_sections: pathlib.Path,
    head_sections: pathlib.Path,
    base_sha: str,
    head_sha: str,
    target: str,
    warning_bytes: int = WARN_GROWTH_BYTES,
    fail_bytes: int | None = None,
    ceiling_bytes: int | None = None,
    event: str = "pull_request",
    growth_label: bool = False,
    changed_files: Sequence[tuple[str, str]] | None = None,
    enforce: bool = ENFORCE_BUDGET,
) -> dict[str, object]:
    if not SHA_PATTERN.fullmatch(base_sha) or not SHA_PATTERN.fullmatch(head_sha):
        raise BinarySizeError("source SHAs must be lowercase 40-character hex values")
    if not TARGET_PATTERN.fullmatch(target):
        raise BinarySizeError(f"invalid target: {target!r}")
    if warning_bytes <= 0:
        raise BinarySizeError("warning threshold must be positive")
    resolved_fail_bytes = (
        max(FAIL_GROWTH_BYTES, warning_bytes) if fail_bytes is None else fail_bytes
    )

    base = artifact_evidence(base_binary, base_sha)
    head = artifact_evidence(head_binary, head_sha)
    base_segments, base_section_values = parse_sections(base_sections, target)
    head_segments, head_section_values = parse_sections(head_sections, target)
    delta_bytes = int(head["size_bytes"]) - int(base["size_bytes"])
    if delta_bytes > 0:
        direction = "increase"
    elif delta_bytes < 0:
        direction = "decrease"
    else:
        direction = "unchanged"

    budget = judge_budget(
        target=target,
        head_bytes=int(head["size_bytes"]),
        base_bytes=int(base["size_bytes"]),
        ceiling_bytes=ceiling_bytes,
        event=event,
        growth_label=growth_label,
        changed_files=changed_files,
        warn_growth_bytes=warning_bytes,
        fail_growth_bytes=resolved_fail_bytes,
    )
    budget["enforced"] = enforce
    failures = budget["failures"]
    warnings = budget["warnings"]
    assert isinstance(failures, list)
    assert isinstance(warnings, list)
    if failures and enforce:
        status = "fail"
    elif failures or warnings:
        status = "warning"
    else:
        status = "ok"

    return {
        "schema_version": 1,
        "status": status,
        "target": target,
        "warning_threshold_bytes": warning_bytes,
        "fail_threshold_bytes": resolved_fail_bytes,
        "base": base,
        "head": head,
        "delta": {
            "direction": direction,
            "size_bytes": delta_bytes,
            "size_kib": delta_bytes / KIB,
            "size_mib": delta_bytes / MIB,
            "percent": (delta_bytes / int(base["size_bytes"])) * 100,
        },
        "budget": budget,
        "segment_deltas_bytes": deltas(base_segments, head_segments),
        "section_deltas_bytes": deltas(base_section_values, head_section_values),
    }


def signed_bytes(value: int) -> str:
    return f"{value:+,} bytes"


def append_delta_table(
    lines: list[str],
    heading: str,
    values: dict[str, int],
    *,
    limit: int | None = None,
) -> None:
    lines.extend(["", heading, ""])
    ranked = sorted(values.items(), key=lambda item: (-abs(item[1]), item[0]))
    if limit is not None:
        ranked = ranked[:limit]
    if not ranked:
        lines.append("No changes detected.")
        return
    lines.extend(["| Name | Change in bytes |", "| --- | ---: |"])
    lines.extend(f"| `{name}` | {value:+,} |" for name, value in ranked)


def markdown_report(report: dict[str, object]) -> str:
    base = report["base"]
    head = report["head"]
    delta = report["delta"]
    budget = report.get("budget")
    assert isinstance(base, dict)
    assert isinstance(head, dict)
    assert isinstance(delta, dict)
    status = str(report["status"])
    direction = str(delta["direction"])
    delta_bytes = int(delta["size_bytes"])
    warning_bytes = int(report["warning_threshold_bytes"])
    fail_bytes = int(report.get("fail_threshold_bytes", FAIL_GROWTH_BYTES))
    budget_failures = budget.get("failures", []) if isinstance(budget, dict) else []
    if status == "fail":
        signal = (
            "Budget failed: see the budget findings below "
            f"(warn +{warning_bytes // KIB} KiB, limit +{fail_bytes // KIB} KiB)."
        )
    elif status == "warning" and delta_bytes >= warning_bytes:
        signal = (
            "Review recommended: the increase meets the warning threshold of "
            f"{warning_bytes:,} bytes ({warning_bytes / MIB:.6f} MiB, "
            f"{warning_bytes / KIB:.2f} KiB)."
        )
    elif status == "warning" and budget_failures:
        signal = "Budget warning (warn-only): see the budget failures below."
    elif status == "warning":
        signal = "Budget warning: see the budget warnings below."
    elif direction == "decrease":
        signal = "The PR binary is smaller than the base binary."
    elif direction == "unchanged":
        signal = "The PR and base binaries have the same file size."
    else:
        signal = "The increase is within the binary size budget."

    lines: list[str] = [
        "# Binary size",
        "",
        "Release PGSO qualification remains authoritative for shipped ceilings.",
        "",
        f"Target: `{report['target']}`",
        "",
        "| Artifact | Bytes | MiB | Source | SHA-256 |",
        "| --- | ---: | ---: | --- | --- |",
        (
            f"| Base | {int(base['size_bytes']):,} | "
            f"{float(base['size_mib']):.6f} | `{base['source_sha']}` | "
            f"`{base['sha256']}` |"
        ),
        (
            f"| PR | {int(head['size_bytes']):,} | "
            f"{float(head['size_mib']):.6f} | `{head['source_sha']}` | "
            f"`{head['sha256']}` |"
        ),
        "",
        (
            f"Change: **{signed_bytes(int(delta['size_bytes']))}** "
            f"({format_kib(int(delta['size_bytes']), signed=True)}, "
            f"{float(delta['size_mib']):+.6f} MiB, "
            f"{float(delta['percent']):+.3f}%)."
        ),
        "",
        signal,
    ]
    if isinstance(budget, dict):
        ceiling_bytes = budget.get("ceiling_bytes")
        headroom_bytes = budget.get("headroom_bytes")
        enforced = bool(budget.get("enforced", False))
        failures = budget.get("failures", [])
        warnings = budget.get("warnings", [])
        assert isinstance(failures, list)
        assert isinstance(warnings, list)
        if isinstance(ceiling_bytes, int) and isinstance(headroom_bytes, int):
            side = "under" if headroom_bytes >= 0 else "over"
            lines.extend(
                [
                    "",
                    (
                        f"Ceiling: {ceiling_bytes:,} bytes ({format_mib(ceiling_bytes)}); "
                        f"{format_kib(abs(headroom_bytes))} ({format_mib(abs(headroom_bytes))}) "
                        f"{side} ceiling. Enforcement: "
                        f"`{'enforced' if enforced else 'warn-only'}`."
                    ),
                ]
            )
        if failures:
            heading = "## Budget failures" if enforced else "## Budget failures (warn-only)"
            lines.extend(["", heading, ""])
            lines.extend(f"- {item}" for item in failures)
        if warnings:
            lines.extend(["", "## Budget warnings", ""])
            lines.extend(f"- {item}" for item in warnings)

    segment_deltas = report["segment_deltas_bytes"]
    section_deltas = report["section_deltas_bytes"]
    assert isinstance(segment_deltas, dict)
    assert isinstance(section_deltas, dict)
    append_delta_table(lines, "## Segment changes", segment_deltas)
    append_delta_table(
        lines,
        "## Largest section changes",
        section_deltas,
        limit=10,
    )
    return "\n".join(lines) + "\n"


def _read_c_string(buf: bytes, start: int, end: int, label: str) -> str:
    if start < 0 or start >= end or end > len(buf):
        raise BinarySizeError(f"{label} string offset out of bounds")
    nul = buf.find(b"\x00", start, end)
    if nul == -1:
        raise BinarySizeError(f"{label} string is not NUL-terminated")
    return buf[start:nul].decode("utf-8", "replace")


def read_elf64_function_symbols(path: pathlib.Path) -> dict[str, int]:
    """Read sized `STT_FUNC` symbol totals from an unstripped little-endian ELF64
    file's `.symtab`, deduplicating aliases that share `(address, size)`."""
    if not path.is_file():
        raise BinarySizeError(f"ELF binary does not exist: {path}")
    buf = path.read_bytes()
    if len(buf) < 64 or buf[:4] != ELF_MAGIC:
        raise BinarySizeError(f"not an ELF file: {path}")
    if buf[4] != ELF_CLASS_64 or buf[5] != ELF_DATA_LSB:
        raise BinarySizeError(f"expected little-endian ELF64: {path}")
    e_shoff, _, _, _, e_shentsize, e_shnum, _e_shstrndx = struct.unpack_from(
        "<QIIHHHH", buf, 40
    )
    if e_shoff == 0 or e_shnum == 0 or e_shentsize < 64:
        raise BinarySizeError(f"ELF file has no section table: {path}")
    table_end = e_shoff + e_shnum * e_shentsize
    if table_end > len(buf):
        raise BinarySizeError(f"ELF section table is truncated: {path}")

    sections: list[tuple[int, int, int, int, int, int, int, int, int, int]] = []
    for index in range(e_shnum):
        sections.append(
            struct.unpack_from("<IIQQQQIIQQ", buf, e_shoff + index * e_shentsize)
        )

    symtab = next((sec for sec in sections if sec[1] == ELF_SHT_SYMTAB), None)
    if symtab is None:
        raise BinarySizeError(f"ELF file has no .symtab section: {path}")
    sh_off, sh_size, sh_link, sh_entsize = symtab[4], symtab[5], symtab[6], symtab[9]
    if sh_entsize < 24 or sh_off + sh_size > len(buf) or sh_size % sh_entsize != 0:
        raise BinarySizeError(f"ELF .symtab section is malformed: {path}")
    if sh_link >= len(sections):
        raise BinarySizeError(f"ELF .symtab string table index is out of range: {path}")
    strtab = sections[sh_link]
    str_off, str_size = strtab[4], strtab[5]
    str_end = str_off + str_size
    if str_end > len(buf):
        raise BinarySizeError(f"ELF .strtab section is truncated: {path}")

    totals: dict[str, int] = {}
    seen_address_sizes: set[tuple[int, int]] = set()
    for offset in range(sh_off, sh_off + sh_size, sh_entsize):
        st_name, st_info, _, st_shndx, st_value, st_size = struct.unpack_from(
            "<IBBHQQ", buf, offset
        )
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
        line = raw_line.strip()
        if not line:
            continue
        match = NM_LINE_PATTERN.match(line)
        if match is None:
            continue
        sym_type = match.group(3)
        if sym_type not in ("T", "t", "W", "w"):
            continue
        addr = int(match.group(1), 16)
        size = int(match.group(2), 16)
        if size <= 0:
            continue
        key = (addr, size)
        if key in seen_address_sizes:
            continue
        seen_address_sizes.add(key)
        name = match.group(4).strip() or UNNAMED_NAMESPACE
        totals[name] = totals.get(name, 0) + size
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


def diff_symbol_sizes(
    base_symbols: Mapping[str, int],
    head_symbols: Mapping[str, int],
    *,
    top_namespaces: int = TOP_NAMESPACES,
    top_functions: int = TOP_FUNCTIONS,
) -> dict[str, object]:
    base_ns: dict[str, int] = {}
    head_ns: dict[str, int] = {}
    for name, size in base_symbols.items():
        ns = namespace_of(name)
        base_ns[ns] = base_ns.get(ns, 0) + size
    for name, size in head_symbols.items():
        ns = namespace_of(name)
        head_ns[ns] = head_ns.get(ns, 0) + size

    ns_rows: list[dict[str, object]] = []
    for ns in set(base_ns) | set(head_ns):
        b = base_ns.get(ns, 0)
        h = head_ns.get(ns, 0)
        delta = h - b
        if delta > 0:
            ns_rows.append(
                {
                    "namespace": ns,
                    "base_bytes": b,
                    "head_bytes": h,
                    "delta_bytes": delta,
                }
            )
    ns_rows.sort(key=lambda row: (-int(row["delta_bytes"]), str(row["namespace"])))

    fn_rows: list[dict[str, object]] = []
    for name in set(base_symbols) | set(head_symbols):
        b = base_symbols.get(name, 0)
        h = head_symbols.get(name, 0)
        delta = h - b
        if delta > 0:
            fn_rows.append(
                {
                    "name": name,
                    "namespace": namespace_of(name),
                    "base_bytes": b,
                    "head_bytes": h,
                    "delta_bytes": delta,
                }
            )
    fn_rows.sort(key=lambda row: (-int(row["delta_bytes"]), str(row["name"])))

    return {
        "base_code_bytes": sum(base_symbols.values()),
        "head_code_bytes": sum(head_symbols.values()),
        "total_code_delta_bytes": sum(head_symbols.values()) - sum(base_symbols.values()),
        "top_namespaces": ns_rows[:top_namespaces],
        "top_functions": fn_rows[:top_functions],
    }


def format_attribution_markdown(
    *,
    target: str,
    total_delta_bytes: int,
    diff: Mapping[str, object],
    pgso_ratio: float | None = None,
    pgso_nightly_sha: str | None = None,
) -> str:
    lines: list[str] = [
        "",
        f"## Size growth attribution (`{target}`)",
        "",
        (
            f"- Total ReleaseSafe delta: **{total_delta_bytes:+,} bytes** "
            f"({format_kib(total_delta_bytes, signed=True)}, "
            f"{format_mib(total_delta_bytes, signed=True)})"
        ),
    ]
    if type(pgso_ratio) in (int, float) and math.isfinite(pgso_ratio) and pgso_ratio > 0:
        est_pgso = round(total_delta_bytes * pgso_ratio)
        nightly_note = (
            f" (nightly `{pgso_nightly_sha[:10]}`, ratio {pgso_ratio:.4f})"
            if pgso_nightly_sha
            else f" (ratio {pgso_ratio:.4f})"
        )
        lines.append(
            f"- Estimated PGSO delta: **{est_pgso:+,} bytes** "
            f"({format_kib(est_pgso, signed=True)}, "
            f"{format_mib(est_pgso, signed=True)}){nightly_note}"
        )
    else:
        lines.append("- Estimated PGSO delta: unavailable (no recent nightly ratio)")

    code_delta = int(diff["total_code_delta_bytes"])
    lines.append(
        f"- Unstripped `.symtab` function delta: {code_delta:+,} bytes "
        f"({format_kib(code_delta, signed=True)})"
    )

    top_ns = diff["top_namespaces"]
    top_fn = diff["top_functions"]
    assert isinstance(top_ns, list)
    assert isinstance(top_fn, list)

    lines.extend(["", f"### Top {TOP_NAMESPACES} growing namespaces", ""])
    if not top_ns:
        lines.append("No growing namespaces detected.")
    else:
        lines.extend(["| Namespace | Delta (bytes) | Delta (KiB) | Head (KiB) |", "| --- | ---: | ---: | ---: |"])
        for row in top_ns:
            ns = display(str(row["namespace"]))
            d = int(row["delta_bytes"])
            h = int(row["head_bytes"])
            lines.append(f"| `{ns}` | {d:+,} | {d / KIB:+,.2f} | {h / KIB:,.2f} |")

    lines.extend(["", f"### Top {TOP_FUNCTIONS} growing functions", ""])
    if not top_fn:
        lines.append("No growing functions detected.")
    else:
        lines.extend(["| Function | Namespace | Delta (bytes) | Delta (KiB) |", "| --- | --- | ---: | ---: |"])
        for row in top_fn:
            fn = display(str(row["name"]))
            ns = display(str(row["namespace"]))
            d = int(row["delta_bytes"])
            lines.append(f"| `{fn}` | `{ns}` | {d:+,} | {d / KIB:+,.2f} |")
    return "\n".join(lines) + "\n"


def _is_fx_build_exe(argv: Sequence[str]) -> bool:
    if len(argv) < 2 or argv[1] != "build-exe":
        return False
    for index, token in enumerate(argv):
        if token == "--name" and index + 1 < len(argv) and argv[index + 1] == "fx":
            return True
        if token == "--name=fx":
            return True
    return False


def unstripped_build_argv(verbose_output: str, output_binary: pathlib.Path) -> tuple[str, ...]:
    """Rewrite the `zig build --verbose` `fx` `build-exe` command to keep
    `.symtab` (`-fno-strip`) and write the unstripped binary to `output_binary`."""
    candidates: list[list[str]] = []
    for command in zig_verbose.commands(verbose_output):
        try:
            argv = shlex.split(command)
        except ValueError as error:
            raise BinarySizeError(f"could not parse zig verbose command: {error}") from error
        if _is_fx_build_exe(argv):
            candidates.append(argv)
    if len(candidates) != 1:
        raise BinarySizeError(
            f"expected one zig build-exe command for fx in verbose output, found {len(candidates)}"
        )
    argv = candidates[0]
    if "-fstrip" not in argv:
        raise BinarySizeError("zig build-exe command did not contain -fstrip")
    rewritten: list[str] = []
    for token in argv:
        if token == "--listen=-" or token == "-fno-emit-bin" or token.startswith("-femit-bin"):
            continue
        if token == "-fstrip":
            rewritten.append("-fno-strip")
            continue
        rewritten.append(token)
    rewritten.append(f"-femit-bin={output_binary}")
    return tuple(rewritten)


def _build_unstripped_binary(
    *,
    repo_root: pathlib.Path,
    target: str,
    cache_dir: pathlib.Path,
    global_cache_dir: pathlib.Path,
    output_binary: pathlib.Path,
) -> pathlib.Path:
    env = zig_verbose.without_color({**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(global_cache_dir)})
    probe = child_process.run(
        [
            "zig",
            "build",
            f"-Dtarget={target}",
            "-Doptimize=ReleaseSafe",
            "--cache-dir",
            str(cache_dir),
            "--verbose",
        ],
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        cwd=repo_root,
        env=env,
        text=True,
    )
    if probe.returncode != 0:
        raise BinarySizeError(
            f"zig build --verbose failed in {repo_root} (exit {probe.returncode})"
        )
    argv = unstripped_build_argv((probe.stdout or "") + "\n" + (probe.stderr or ""), output_binary)
    output_binary.parent.mkdir(parents=True, exist_ok=True)
    built = child_process.run(
        argv,
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        cwd=repo_root,
        env=env,
        text=True,
    )
    if built.returncode != 0 or not output_binary.is_file():
        raise BinarySizeError(
            f"unstripped zig build-exe failed in {repo_root} (exit {built.returncode})"
        )
    return output_binary


def _read_pgso_ratio(path: pathlib.Path | None, target: str) -> tuple[float | None, str | None]:
    if path is None or not path.is_file():
        return None, None
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(payload, dict):
            return None, None
        targets = payload.get("targets", {})
        if not isinstance(targets, dict):
            return None, None
        entry = targets.get(target)
        if not isinstance(entry, dict):
            return None, None
        ratio = entry.get("ratio")
        sha = payload.get("nightly_sha")
        if type(ratio) in (int, float) and math.isfinite(ratio) and ratio > 0:
            return float(ratio), str(sha) if isinstance(sha, str) else None
    except (OSError, ValueError):
        return None, None
    return None, None


def parse_compare_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Compare stripped ReleaseSafe fx binaries and judge size budgets",
    )
    parser.add_argument("--base-binary", type=pathlib.Path, required=True)
    parser.add_argument("--head-binary", type=pathlib.Path, required=True)
    parser.add_argument("--base-sections", type=pathlib.Path, required=True)
    parser.add_argument("--head-sections", type=pathlib.Path, required=True)
    parser.add_argument("--base-sha", required=True)
    parser.add_argument("--head-sha", required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--warning-bytes", type=int, default=WARN_GROWTH_BYTES)
    parser.add_argument("--fail-bytes", type=int, default=None)
    parser.add_argument("--ceilings", type=pathlib.Path, default=None)
    parser.add_argument("--event", default="pull_request")
    parser.add_argument("--growth-label", action="store_true")
    parser.add_argument("--changed-files", type=pathlib.Path, default=None)
    enforce_group = parser.add_mutually_exclusive_group()
    enforce_group.add_argument("--enforce", dest="enforce", action="store_true", default=ENFORCE_BUDGET)
    enforce_group.add_argument("--no-enforce", dest="enforce", action="store_false")
    parser.add_argument("--output-json", type=pathlib.Path, required=True)
    parser.add_argument("--output-markdown", type=pathlib.Path, required=True)
    parser.add_argument("--github-output", type=pathlib.Path)
    return parser.parse_args(argv)


def parse_attribute_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="python3 -m scripts.binary_size attribute",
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
    parser.add_argument("--head-cache-dir", type=pathlib.Path, default=None)
    parser.add_argument("--base-cache-dir", type=pathlib.Path, default=None)
    parser.add_argument("--global-cache-dir", type=pathlib.Path, default=None)
    parser.add_argument("--pgso-estimate-json", type=pathlib.Path, default=None)
    parser.add_argument("--output-json", type=pathlib.Path, required=True)
    parser.add_argument("--output-markdown", type=pathlib.Path, required=True)
    parser.add_argument("--step-summary", type=pathlib.Path, default=None)
    return parser.parse_args(argv)


def main_attribute(argv: Sequence[str]) -> int:
    args = parse_attribute_args(argv)
    try:
        with tempfile.TemporaryDirectory(prefix="fx-binary-size-attr-") as tmp:
            work = pathlib.Path(tmp)
            if args.base_nm is not None or args.head_nm is not None:
                if args.base_nm is None or args.head_nm is None:
                    raise BinarySizeError("attribute requires both --base-nm and --head-nm")
                base_syms = parse_nm_symbols(args.base_nm.read_text(encoding="utf-8"))
                head_syms = parse_nm_symbols(args.head_nm.read_text(encoding="utf-8"))
            elif args.base_elf is not None or args.head_elf is not None:
                if args.base_elf is None or args.head_elf is None:
                    raise BinarySizeError("attribute requires both --base-elf and --head-elf")
                base_syms = read_elf64_function_symbols(args.base_elf)
                head_syms = read_elf64_function_symbols(args.head_elf)
            else:
                if not args.base_sha or not SHA_PATTERN.fullmatch(args.base_sha):
                    raise BinarySizeError(
                        "attribute requires --base-elf/--head-elf, --base-nm/--head-nm, or a 40-hex --base-sha"
                    )
                repo_root = args.repo_root.resolve()
                global_cache = args.global_cache_dir or (work / "global-cache")
                head_elf = _build_unstripped_binary(
                    repo_root=repo_root,
                    target=args.target,
                    cache_dir=args.head_cache_dir or (work / "head-cache"),
                    global_cache_dir=global_cache,
                    output_binary=work / "head-unstripped",
                )
                base_wt = work / "base-wt"
                git_env = clean_git.clean_git_environment()
                add_wt = child_process.run(
                    clean_git.git_command(repo_root, "worktree", "add", "--detach", str(base_wt), args.base_sha),
                    timeout_s=GIT_WORKTREE_TIMEOUT_S,
                    env=git_env,
                    text=True,
                )
                if add_wt.returncode != 0:
                    raise BinarySizeError(f"git worktree add failed for {args.base_sha} (exit {add_wt.returncode})")
                try:
                    base_elf = _build_unstripped_binary(
                        repo_root=base_wt,
                        target=args.target,
                        cache_dir=args.base_cache_dir or (work / "base-cache"),
                        global_cache_dir=global_cache,
                        output_binary=work / "base-unstripped",
                    )
                finally:
                    child_process.run(
                        clean_git.git_command(repo_root, "worktree", "remove", "--force", str(base_wt)),
                        timeout_s=GIT_WORKTREE_TIMEOUT_S,
                        env=git_env,
                    )
                base_syms = read_elf64_function_symbols(base_elf)
                head_syms = read_elf64_function_symbols(head_elf)
            diff = diff_symbol_sizes(base_syms, head_syms)
            pgso_ratio, pgso_sha = _read_pgso_ratio(args.pgso_estimate_json, args.target)
            md = format_attribution_markdown(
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
            args.output_json.parent.mkdir(parents=True, exist_ok=True)
            args.output_markdown.parent.mkdir(parents=True, exist_ok=True)
            args.output_json.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            args.output_markdown.write_text(md, encoding="utf-8")
            print(md)
            if args.step_summary is not None:
                with args.step_summary.open("a", encoding="utf-8") as stream:
                    stream.write(md)
    except (BinarySizeError, OSError) as error:
        raise SystemExit(display(str(error))) from error
    return 0


def main_compare(argv: Sequence[str] | None) -> int:
    args = parse_compare_args(argv)
    try:
        ceiling_bytes: int | None = None
        if args.ceilings is not None:
            ceilings = load_ceilings(args.ceilings)
            if args.target not in ceilings:
                raise BinarySizeError(f"{args.ceilings} has no ceiling for {args.target}")
            ceiling_bytes = ceilings[args.target]
        changed_files: tuple[tuple[str, str], ...] | None = None
        if args.changed_files is not None:
            if not args.changed_files.is_file():
                raise BinarySizeError(f"changed-files list does not exist: {args.changed_files}")
            changed_files = parse_changed_files(args.changed_files.read_text(encoding="utf-8"))
        report = build_report(
            base_binary=args.base_binary,
            head_binary=args.head_binary,
            base_sections=args.base_sections,
            head_sections=args.head_sections,
            base_sha=args.base_sha,
            head_sha=args.head_sha,
            target=args.target,
            warning_bytes=args.warning_bytes,
            fail_bytes=args.fail_bytes,
            ceiling_bytes=ceiling_bytes,
            event=args.event,
            growth_label=args.growth_label,
            changed_files=changed_files,
            enforce=args.enforce,
        )
    except BinarySizeError as error:
        raise SystemExit(display(str(error))) from error

    args.output_json.parent.mkdir(parents=True, exist_ok=True)
    args.output_markdown.parent.mkdir(parents=True, exist_ok=True)
    args.output_json.write_text(
        json.dumps(report, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    args.output_markdown.write_text(markdown_report(report), encoding="utf-8")

    budget = report["budget"]
    delta = report["delta"]
    assert isinstance(budget, dict)
    assert isinstance(delta, dict)
    failures = budget["failures"]
    assert isinstance(failures, list)
    would_fail = bool(failures)
    needs_attribution = bool(budget["needs_attribution"])

    if args.github_output:
        warning = str(report["status"] in ("warning", "fail")).lower()
        args.github_output.write_text(
            f"warning={warning}\n"
            f"needs_attribution={str(needs_attribution).lower()}\n"
            f"would_fail={str(would_fail).lower()}\n"
            f"delta_bytes={int(delta['size_bytes'])}\n"
            f"status={report['status']}\n",
            encoding="utf-8",
        )

    for item in failures:
        if args.enforce:
            print(f"::error title=Binary size budget::{display(str(item))}")
        else:
            print(f"::warning title=Binary size budget (warn-only)::{display(str(item))}")
    return 1 if (would_fail and args.enforce) else 0


def main(argv: Sequence[str] | None = None) -> int:
    args_list = list(argv) if argv is not None else sys.argv[1:]
    if args_list and args_list[0] == "attribute":
        return main_attribute(args_list[1:])
    return main_compare(args_list)


if __name__ == "__main__":
    raise SystemExit(main())
