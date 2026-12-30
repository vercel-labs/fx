"""Compares a stripped ReleaseSafe fx binary with its base commit's and judges
it against the size budget: per pull request growth, the checked-in ceilings
in `scripts/binary-size-ceilings.json`, and the rule that a ceiling changes in
a pull request of its own. `scripts/binary_size_attribution.py` names the
symbols behind a growth."""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
from collections.abc import Sequence

from scripts.zig_imports import display


KIB = 1024
MIB = 1_048_576
CEILINGS_FILE = "scripts/binary-size-ceilings.json"
WARN_GROWTH_BYTES = 16 * KIB
FAIL_GROWTH_BYTES = 32 * KIB
NEAR_CEILING_HEADROOM_BYTES = 64 * KIB
# Fail CI by default on budget breaches; pass --no-enforce for warn-only runs.
ENFORCE_BUDGET = True
CHANGED_FILES_SHOWN = 5

SHA_PATTERN = re.compile(r"[0-9a-f]{40}")
TARGET_PATTERN = re.compile(r"[A-Za-z0-9_.-]+")
SEGMENT_PATTERN = re.compile(r"^Segment\s+(\S+):\s+(\d+)")
SECTION_PATTERN = re.compile(r"^Section\s+(\S+):\s+(\d+)")
ELF_SECTION_PATTERN = re.compile(r"^(\S+)\s+(\d+)\s+(?:0x)?[0-9A-Fa-f]+$")
ELF_HEADER_PATTERN = re.compile(r"^section\s+size\s+addr$", re.IGNORECASE)
ELF_TOTAL_PATTERN = re.compile(r"^Total\s+\d+$")
# ELF sections excluded from real file-backed section growth:
# - `.relro_padding`: linker page-fill padding
# - `.bss`/`.tbss`/`.sbss`: NOBITS zero-fill (0 bytes in file)
# - `.comment`, `.shstrtab`, `.strtab`, `.symtab`, `.debug_*`, etc.: non-loaded metadata
EXCLUDED_ELF_SECTIONS = frozenset({
    ".relro_padding",
    ".bss",
    ".tbss",
    ".sbss",
    ".comment",
    ".shstrtab",
    ".strtab",
    ".symtab",
    ".gnu.build.attributes",
})
EXCLUDED_ELF_PREFIXES = (
    ".bss.",
    ".tbss.",
    ".sbss.",
    ".comment.",
    ".debug_",
    ".zdebug_",
    ".gnu.build.attributes.",
)
# Mach-O zero-fill sections (NOBITS equivalent, 0 bytes in file).
EXCLUDED_MACHO_SECTION_SUFFIXES = (".__bss", ".__common", ".__thread_bss")
GIT_PATH_ESCAPES = {
    "a": 0x07, "b": 0x08, "f": 0x0C, "n": 0x0A,
    "r": 0x0D, "t": 0x09, "v": 0x0B, "\\": 0x5C, '"': 0x22,
}


class BinarySizeError(RuntimeError):
    pass


def read_outside_text(path: pathlib.Path, label: str) -> str:
    """The text of a file that a tool outside this script wrote, such as git
    or nm. Bytes that are not UTF-8 stay as surrogate escapes, which
    `display` shows as \\xNN; a file that cannot be read is a BinarySizeError."""
    try:
        return path.read_text(encoding="utf-8", errors="surrogateescape")
    except OSError as error:
        raise BinarySizeError(f"could not read {label} {path}: {error}") from error


def _sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(MIB), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _artifact_evidence(path: pathlib.Path, source_sha: str) -> dict[str, object]:
    if not path.is_file() or path.stat().st_size <= 0:
        raise BinarySizeError(f"binary is missing or empty: {path}")
    size_bytes = path.stat().st_size
    return {
        "source_sha": source_sha,
        "sha256": _sha256_file(path),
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


def _unescape_git_path(inner: str) -> bytes:
    out = bytearray()
    index = 0
    while index < len(inner):
        ch = inner[index]
        nxt = inner[index + 1] if index + 1 < len(inner) else ""
        octal = inner[index + 1 : index + 4]
        if ch == "\\" and nxt in GIT_PATH_ESCAPES:
            out.append(GIT_PATH_ESCAPES[nxt])
            index += 2
        elif ch == "\\" and len(octal) == 3 and all("0" <= c <= "7" for c in octal):
            out.append(int(octal, 8))
            index += 4
        else:
            out.extend(ch.encode("utf-8", "surrogateescape"))
            index += 1
    return bytes(out)


def _unquote_git_path(raw: str) -> str:
    """A path as `git diff --name-status` wrote it, without git's C quoting."""
    if len(raw) < 2 or raw[0] != '"' or raw[-1] != '"':
        return raw
    return _unescape_git_path(raw[1:-1]).decode("utf-8", "surrogateescape")


def _parse_nul_name_status(text: str) -> tuple[tuple[str, str], ...]:
    tokens = text.split("\x00")
    if tokens and tokens[-1] == "":
        tokens.pop()
    entries: list[tuple[str, str]] = []
    index = 0
    while index < len(tokens):
        status = tokens[index]
        if not status.strip():
            raise BinarySizeError("malformed NUL-delimited name-status output: empty status")
        needed = 2 if status[0] in ("R", "C") else 1
        if index + needed >= len(tokens):
            raise BinarySizeError(f"truncated NUL-delimited name-status entry: {display(status)!r}")
        for path in tokens[index + 1 : index + 1 + needed]:
            if not path:
                raise BinarySizeError(f"empty path in NUL-delimited name-status entry: {display(status)!r}")
            entries.append((status, path))
        index += needed + 1
    return tuple(entries)


def _parse_line_name_status(text: str) -> tuple[tuple[str, str], ...]:
    entries: list[tuple[str, str]] = []
    for raw_line in text.splitlines():
        line = raw_line.rstrip("\r\n")
        if not line:
            continue
        parts = line.split("\t")
        status = parts[0].strip()
        if len(parts) < 2 or not status:
            raise BinarySizeError(f"malformed name-status line: {display(line)!r}")
        for raw_path in parts[1:]:
            if not raw_path:
                raise BinarySizeError(f"empty path in name-status line: {display(line)!r}")
            entries.append((status, _unquote_git_path(raw_path)))
    return tuple(entries)


def parse_changed_files(text: str) -> tuple[tuple[str, str], ...]:
    """Parse `git diff --name-status` (normal or `-z` NUL-delimited) into
    `(status, path)` pairs without stripping spaces from filenames. Every
    entry needs a status and a path.

    For renames/copies (`R100` / `C100`), records both old and new paths so
    moving or renaming the ceilings file alongside another change is caught.
    """
    if "\x00" in text:
        return _parse_nul_name_status(text)
    return _parse_line_name_status(text)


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
    if not sections:
        raise BinarySizeError(f"section report contains no Mach-O sections: {path}")
    if "__TEXT.__text" not in sections:
        raise BinarySizeError(f"section report is missing __TEXT.__text section: {path}")
    return segments, sections


def parse_elf_sections(path: pathlib.Path) -> tuple[dict[str, int], dict[str, int]]:
    if not path.is_file():
        raise BinarySizeError(f"section report does not exist: {path}")
    sections: dict[str, int] = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        section_match = ELF_SECTION_PATTERN.match(line)
        if section_match:
            name = section_match.group(1)
            if name in sections:
                raise BinarySizeError(
                    f"section report contains duplicate section {name}: {path}"
                )
            sections[name] = int(section_match.group(2))
            continue
        if line.endswith(":") or ELF_HEADER_PATTERN.match(line) or ELF_TOTAL_PATTERN.match(line):
            continue
        raise BinarySizeError(f"malformed ELF section line in {path}: {display(line)!r}")
    if not sections:
        raise BinarySizeError(f"section report contains no ELF sections: {path}")
    if ".text" not in sections:
        raise BinarySizeError(f"section report is missing .text section: {path}")
    return {}, sections


def _is_excluded_section(name: str, target: str) -> bool:
    if target.endswith("-linux"):
        return name in EXCLUDED_ELF_SECTIONS or name.startswith(EXCLUDED_ELF_PREFIXES)
    if target.endswith("-macos"):
        return name.endswith(EXCLUDED_MACHO_SECTION_SUFFIXES)
    raise BinarySizeError(f"unsupported target: {target}")


def real_section_sum(sections: dict[str, int] | None, target: str) -> int:
    """Sum loaded file-backed section sizes, excluding padding, NOBITS/zero-fill,
    and non-loaded metadata sections. Fails closed on missing or malformed input."""
    if not isinstance(sections, dict) or not sections:
        raise BinarySizeError(f"missing or empty section list for {target}")
    required = ".text" if target.endswith("-linux") else "__TEXT.__text" if target.endswith("-macos") else None
    if required is None:
        raise BinarySizeError(f"unsupported target: {target}")
    if required not in sections:
        raise BinarySizeError(f"section list for {target} is missing {required}")
    total = 0
    for name, size in sections.items():
        if not isinstance(name, str) or not name or type(size) is not int or size < 0:
            raise BinarySizeError(f"malformed section entry for {target}: {name!r}={size!r}")
        if not _is_excluded_section(name, target):
            total += size
    if total <= 0:
        raise BinarySizeError(f"file-backed section sum must be positive for {target}")
    return total


def parse_sections(
    path: pathlib.Path,
    target: str,
) -> tuple[dict[str, int], dict[str, int]]:
    if target.endswith("-macos"):
        return parse_macho_sections(path)
    if target.endswith("-linux"):
        return parse_elf_sections(path)
    raise BinarySizeError(f"unsupported target: {target}")


def _deltas(base: dict[str, int], head: dict[str, int]) -> dict[str, int]:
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


def _growth_detail(delta_bytes: int) -> str:
    return (
        f"{delta_bytes:+,} bytes ({format_kib(delta_bytes, signed=True)}, "
        f"{format_mib(delta_bytes, signed=True)})"
    )


def _ceiling_change_failure(
    changed_files: Sequence[tuple[str, str]],
) -> str | None:
    ceiling_changed = any(
        path == CEILINGS_FILE and status != "A" for status, path in changed_files
    )
    others = sorted({path for _status, path in changed_files if path != CEILINGS_FILE})
    if not ceiling_changed or not others:
        return None
    shown = ", ".join(display(path) for path in others[:CHANGED_FILES_SHOWN])
    hidden = len(others) - CHANGED_FILES_SHOWN
    more = f" and {hidden} more" if hidden > 0 else ""
    return (
        f"{CEILINGS_FILE} changed together with other files ({shown}{more}). "
        "Change a ceiling in a pull request of its own."
    )


def _growth_findings(
    *,
    target: str,
    section_delta_bytes: int,
    file_delta_bytes: int,
    event: str,
    warn_growth_bytes: int,
    fail_growth_bytes: int,
) -> tuple[list[str], list[str]]:
    """The warnings and failures for real section growth over the base commit."""
    grew = (
        f"{target} ReleaseSafe real sections grew by {_growth_detail(section_delta_bytes)} "
        f"(file delta {_growth_detail(file_delta_bytes)})"
    )
    fail_limit = format_kib(fail_growth_bytes, signed=True)
    if section_delta_bytes < warn_growth_bytes:
        return [], []
    if section_delta_bytes < fail_growth_bytes:
        warn_limit = format_kib(warn_growth_bytes, signed=True)
        return [f"{grew}, at or above the {warn_limit} warning threshold."], []
    if event not in ("pull_request", "merge_group"):
        return [f"{grew} (threshold {fail_limit}; warn-only on {event})."], []
    return [], [f"{grew}, over the {fail_limit} limit."]


def _ceiling_findings(
    *,
    target: str,
    head_bytes: int,
    ceiling_bytes: int,
    near_ceiling_headroom_bytes: int,
) -> tuple[list[str], list[str]]:
    """The warnings and failures for the total size against its ceiling."""
    headroom_bytes = ceiling_bytes - head_bytes
    size = f"{target} ReleaseSafe is {head_bytes:,} bytes ({format_mib(head_bytes)})"
    ceiling = f"{ceiling_bytes:,} bytes ({format_mib(ceiling_bytes)}"
    if headroom_bytes < 0:
        over = -headroom_bytes
        return [], [f"{size}, {over:,} bytes ({format_kib(over)}) over its ceiling of {ceiling})."]
    if headroom_bytes >= near_ceiling_headroom_bytes:
        return [], []
    return [
        f"{size}, with {format_kib(headroom_bytes)} ({format_mib(headroom_bytes)}) left under "
        f"its ceiling of {ceiling}; warn below {format_kib(near_ceiling_headroom_bytes)} / "
        f"{format_mib(near_ceiling_headroom_bytes)}). Raise the ceiling in a pull "
        "request of its own before it blocks."
    ], []


def judge_budget(
    *,
    target: str,
    head_bytes: int,
    base_bytes: int | None,
    ceiling_bytes: int | None,
    head_sections: dict[str, int] | None = None,
    base_sections: dict[str, int] | None = None,
    event: str = "pull_request",
    changed_files: Sequence[tuple[str, str]] | None = None,
    warn_growth_bytes: int = WARN_GROWTH_BYTES,
    fail_growth_bytes: int = FAIL_GROWTH_BYTES,
    near_ceiling_headroom_bytes: int = NEAR_CEILING_HEADROOM_BYTES,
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
    section_delta_bytes: int | None = None
    file_delta_bytes: int | None = None
    if base_bytes is not None:
        if base_sections is None or head_sections is None:
            raise BinarySizeError("base_sections and head_sections are required to judge growth")
        base_section_bytes = real_section_sum(base_sections, target)
        head_section_bytes = real_section_sum(head_sections, target)
        section_delta_bytes = head_section_bytes - base_section_bytes
        file_delta_bytes = head_bytes - base_bytes
        growth_warnings, growth_failures = _growth_findings(
            target=target,
            section_delta_bytes=section_delta_bytes,
            file_delta_bytes=file_delta_bytes,
            event=event,
            warn_growth_bytes=warn_growth_bytes,
            fail_growth_bytes=fail_growth_bytes,
        )
        warnings += growth_warnings
        failures += growth_failures
        needs_attribution = section_delta_bytes >= warn_growth_bytes

    headroom_bytes: int | None = None
    if ceiling_bytes is not None:
        headroom_bytes = ceiling_bytes - head_bytes
        ceiling_warnings, ceiling_failures = _ceiling_findings(
            target=target,
            head_bytes=head_bytes,
            ceiling_bytes=ceiling_bytes,
            near_ceiling_headroom_bytes=near_ceiling_headroom_bytes,
        )
        warnings += ceiling_warnings
        failures += ceiling_failures
        needs_attribution = needs_attribution or headroom_bytes < 0

    if event == "pull_request" and changed_files is not None:
        ceiling_failure = _ceiling_change_failure(changed_files)
        if ceiling_failure is not None:
            failures.append(ceiling_failure)

    return {
        "ceiling_bytes": ceiling_bytes,
        "ceiling_mib": ceiling_bytes / MIB if ceiling_bytes is not None else None,
        "headroom_bytes": headroom_bytes,
        "headroom_mib": headroom_bytes / MIB if headroom_bytes is not None else None,
        "section_delta_bytes": section_delta_bytes,
        "file_delta_bytes": file_delta_bytes,
        "warn_growth_bytes": warn_growth_bytes,
        "fail_growth_bytes": fail_growth_bytes,
        "event": event,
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

    base = _artifact_evidence(base_binary, base_sha)
    head = _artifact_evidence(head_binary, head_sha)
    base_segments, base_section_values = parse_sections(base_sections, target)
    head_segments, head_section_values = parse_sections(head_sections, target)
    base_section_bytes = real_section_sum(base_section_values, target)
    head_section_bytes = real_section_sum(head_section_values, target)
    base["section_bytes"] = base_section_bytes
    head["section_bytes"] = head_section_bytes
    delta_bytes = int(head["size_bytes"]) - int(base["size_bytes"])
    section_delta_bytes = head_section_bytes - base_section_bytes
    if delta_bytes > 0:
        direction = "increase"
    elif delta_bytes < 0:
        direction = "decrease"
    else:
        direction = "unchanged"
    if section_delta_bytes > 0:
        section_direction = "increase"
    elif section_delta_bytes < 0:
        section_direction = "decrease"
    else:
        section_direction = "unchanged"

    budget = judge_budget(
        target=target,
        head_bytes=int(head["size_bytes"]),
        base_bytes=int(base["size_bytes"]),
        head_sections=head_section_values,
        base_sections=base_section_values,
        ceiling_bytes=ceiling_bytes,
        event=event,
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
            "section_direction": section_direction,
            "section_bytes": section_delta_bytes,
            "section_kib": section_delta_bytes / KIB,
            "section_mib": section_delta_bytes / MIB,
        },
        "budget": budget,
        "segment_deltas_bytes": _deltas(base_segments, head_segments),
        "section_deltas_bytes": _deltas(base_section_values, head_section_values),
    }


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


def _signal_line(report: dict[str, object]) -> str:
    """The one line under the size table that says what the change means."""
    delta = report["delta"]
    budget = report.get("budget")
    assert isinstance(delta, dict)
    status = str(report["status"])
    direction = str(delta["direction"])
    section_delta_bytes = int(delta.get("section_bytes", delta["size_bytes"]))
    warning_bytes = int(report["warning_threshold_bytes"])
    fail_bytes = int(report.get("fail_threshold_bytes", FAIL_GROWTH_BYTES))
    budget_failures = budget.get("failures", []) if isinstance(budget, dict) else []
    if status == "fail":
        return (
            "Budget failed: see the budget findings below "
            f"(warn {format_kib(warning_bytes, signed=True)}, "
            f"limit {format_kib(fail_bytes, signed=True)})."
        )
    if status == "warning" and section_delta_bytes >= warning_bytes:
        return (
            "Review recommended: the increase meets the warning threshold of "
            f"{warning_bytes:,} bytes ({format_mib(warning_bytes)}, {format_kib(warning_bytes)})."
        )
    if status == "warning" and budget_failures:
        return "Budget warning (warn-only): see the budget failures below."
    if status == "warning":
        return "Budget warning: see the budget warnings below."
    if direction == "decrease":
        return "The PR binary is smaller than the base binary."
    if direction == "unchanged":
        return "The PR and base binaries have the same file size."
    return "The increase is within the binary size budget."


def _budget_lines(budget: dict[str, object]) -> list[str]:
    """The ceiling line and the budget's failures and warnings."""
    lines: list[str] = []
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
    return lines


def markdown_report(report: dict[str, object]) -> str:
    base = report["base"]
    head = report["head"]
    delta = report["delta"]
    budget = report.get("budget")
    assert isinstance(base, dict)
    assert isinstance(head, dict)
    assert isinstance(delta, dict)
    lines: list[str] = [
        "# Binary size",
        "",
        "Release split-opt verification remains authoritative for shipped ceilings.",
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
            f"File change: **{int(delta['size_bytes']):+,} bytes** "
            f"({format_kib(int(delta['size_bytes']), signed=True)}, "
            f"{float(delta['size_mib']):+.6f} MiB, "
            f"{float(delta['percent']):+.3f}%)."
        ),
        (
            f"Section change (budget basis): **{int(delta.get('section_bytes', delta['size_bytes'])):+,} bytes** "
            f"({format_kib(int(delta.get('section_bytes', delta['size_bytes'])), signed=True)}, "
            f"{format_mib(int(delta.get('section_bytes', delta['size_bytes'])), signed=True)})."
        ),
        "",
        _signal_line(report),
    ]
    if isinstance(budget, dict):
        lines += _budget_lines(budget)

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


def _parse_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="python3 -m scripts.binary_size",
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
    parser.add_argument("--changed-files", type=pathlib.Path, default=None)
    enforce_group = parser.add_mutually_exclusive_group()
    enforce_group.add_argument("--enforce", dest="enforce", action="store_true", default=ENFORCE_BUDGET)
    enforce_group.add_argument("--no-enforce", dest="enforce", action="store_false")
    parser.add_argument("--output-json", type=pathlib.Path, required=True)
    parser.add_argument("--output-markdown", type=pathlib.Path, required=True)
    parser.add_argument("--github-output", type=pathlib.Path)
    return parser.parse_args(argv)


def _ceiling_for(args: argparse.Namespace) -> int | None:
    if args.ceilings is None:
        return None
    ceilings = load_ceilings(args.ceilings)
    if args.target not in ceilings:
        raise BinarySizeError(f"{args.ceilings} has no ceiling for {args.target}")
    return ceilings[args.target]


def _changed_files(args: argparse.Namespace) -> tuple[tuple[str, str], ...] | None:
    if args.changed_files is None:
        return None
    if not args.changed_files.is_file():
        raise BinarySizeError(f"changed-files list does not exist: {args.changed_files}")
    return parse_changed_files(read_outside_text(args.changed_files, "changed-files list"))


def _write_outputs(args: argparse.Namespace, report: dict[str, object]) -> None:
    budget = report["budget"]
    delta = report["delta"]
    assert isinstance(budget, dict)
    assert isinstance(delta, dict)
    args.output_json.parent.mkdir(parents=True, exist_ok=True)
    args.output_markdown.parent.mkdir(parents=True, exist_ok=True)
    args.output_json.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    args.output_markdown.write_text(markdown_report(report), encoding="utf-8")
    if args.github_output:
        warning = str(report["status"] in ("warning", "fail")).lower()
        args.github_output.write_text(
            f"warning={warning}\n"
            f"needs_attribution={str(bool(budget['needs_attribution'])).lower()}\n"
            f"would_fail={str(bool(budget['failures'])).lower()}\n"
            f"delta_bytes={int(delta['section_bytes'])}\n"
            f"status={report['status']}\n",
            encoding="utf-8",
        )


def _print_annotations(budget: dict[str, object], *, enforce: bool) -> None:
    failures = budget["failures"]
    warnings = budget["warnings"]
    assert isinstance(failures, list)
    assert isinstance(warnings, list)
    for item in failures:
        if enforce:
            print(f"::error title=Binary size budget::{display(str(item))}")
        else:
            print(f"::warning title=Binary size budget (warn-only)::{display(str(item))}")
    for item in warnings:
        print(f"::warning title=Binary size budget::{display(str(item))}")


def main(argv: Sequence[str] | None = None) -> int:
    args = _parse_args(argv)
    try:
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
            ceiling_bytes=_ceiling_for(args),
            event=args.event,
            changed_files=_changed_files(args),
            enforce=args.enforce,
        )
        _write_outputs(args, report)
    except (BinarySizeError, OSError) as error:
        raise SystemExit(display(str(error))) from error

    budget = report["budget"]
    assert isinstance(budget, dict)
    _print_annotations(budget, enforce=args.enforce)
    would_fail = bool(budget["failures"])
    return 1 if (would_fail and args.enforce) else 0


if __name__ == "__main__":
    raise SystemExit(main())
