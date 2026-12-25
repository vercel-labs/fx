"""The macOS arm64 PGSO platform: Apple's tools, Mach-O links, and checks.

The shared pipeline reaches this module through `Toolchain.platform`; see
scripts/pgso/platforms.py for the functions every platform provides.
"""
from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import platform
import posixpath
import re
from collections.abc import Mapping, Sequence

from scripts.pgso.model import (
    PgsoError,
    checked_is_dir,
    checked_is_file,
    entry_present,
    make_folder,
    move_file,
    path_error,
    read_sha256,
    read_text,
    remove_file,
    resolved,
    text_lines,
    write_text,
)
from scripts.pgso.pipeline import (
    _OUTLINED_IR_CALL,
    PipelinePaths,
    _discover_compiler_runtime,
    _extract_compiler_runtime,
    _require_nonempty_file,
    parse_compiler_runtime,
    parse_llvm_function_name,
    validate_archive_unchanged,
)
from scripts.pgso.runner import CommandResult, emit_progress, run_checked
from scripts.pgso.toolchain import Toolchain, _capture, _resolve_executable, llvm_profile_runtime

TARGET = "aarch64-macos"
DISPLAY_NAME = "macOS arm64"
HOST_ARCH = "arm64"
LIBLLVM_NAME = "libLLVM.dylib"
# Candidates have measured up to 8.260 MiB, and the 0.250 MiB preferred headroom needs a ceiling of at least 8.510 MiB.
SIZE_CEILING_MIB = 8.750
# The ordinary control build already records everything the links reuse.
CONTROL_BUILD_FLAGS: tuple[str, ...] = ()
# Apple ld's dead-code stripping for `zig cc` links.
ZIG_CC_LINK_FLAGS = ("-Wl,-dead_strip",)
STARTUP_EXCLUDE_SCENARIOS: tuple[str, ...] = (
    "direct-help",
    "direct-version",
    "direct-status",
    "direct-sessions",
)
STARTUP_SCENARIOS: tuple[str, ...] = STARTUP_EXCLUDE_SCENARIOS


def external_control_strip_argv(
    toolchain: Toolchain, binary: pathlib.Path
) -> tuple[str, ...]:
    return (str(toolchain.tools.strip), "-S", "-x", str(binary))


@dataclasses.dataclass(frozen=True)
class Tools:
    apple_ld: pathlib.Path
    apple_ld_version: str
    strip: pathlib.Path
    codesign: pathlib.Path
    otool: pathlib.Path
    xcrun: pathlib.Path
    sdk: pathlib.Path
    sdk_version: str
    zig_darwin_sdk: pathlib.Path
    zig_sdk_version: str


def check_host() -> str:
    """The host architecture, after checking the host can build and run the target."""
    if platform.system() != "Darwin":
        raise PgsoError("PGSO requires a Darwin host")
    host_arch = platform.machine()
    if host_arch != HOST_ARCH:
        raise PgsoError("PGSO requires an arm64 host")
    return host_arch


def _zig_darwin_sdk(zig: pathlib.Path) -> tuple[pathlib.Path, str]:
    output = _capture((str(zig), "env"), "Zig environment")
    # Every part stays on its line: an indent or a path that may cross lines
    # retries the later lines from each line start, which is quadratic.
    matches = re.findall(r'^[ \t]*\.lib_dir = ("(?:[^"\\\n]|\\.)*"),[ \t]*$', output, re.MULTILINE)
    if len(matches) != 1:
        raise PgsoError("Zig environment must contain one lib_dir")
    try:
        lib_dir = pathlib.Path(json.loads(matches[0]))
    except (ValueError, TypeError) as error:
        raise PgsoError("invalid Zig library directory") from error
    if not lib_dir.is_absolute():
        raise PgsoError("Zig library directory must be absolute")
    sdk = resolved(lib_dir / "libc" / "darwin", "Zig macOS libc folder")
    stub = sdk / "libSystem.tbd"
    try:
        missing = not checked_is_file(stub) or stub.stat().st_size == 0
    except OSError as error:
        raise PgsoError(f"could not read Zig libSystem stub: {path_error(stub, error)}") from error
    if missing:
        raise PgsoError(f"missing Zig libSystem stub: {stub}")
    try:
        settings = json.loads((sdk / "SDKSettings.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise PgsoError("could not read Zig Darwin SDK settings") from error
    # Zig 0.17.1's stub names the version `Version`, the key its linker reads;
    # 0.17.0's named it `MinimalDisplayName`.
    version = settings.get("Version") if isinstance(settings, dict) else None
    if not isinstance(version, str) or re.fullmatch(r"\d+\.\d+(?:\.\d+)?", version) is None:
        raise PgsoError("invalid Zig Darwin SDK version")
    return sdk, version


PROFILE_RUNTIME = "darwin/libclang_rt.profile_osx.a"


def discover_tools(zig_path: pathlib.Path, clang: pathlib.Path) -> tuple[Tools, pathlib.Path]:
    """Apple's linker, signing, and inspection tools, and the LLVM profile runtime."""
    strip = _resolve_executable("strip", "strip")
    codesign = _resolve_executable("codesign", "codesign")
    otool = _resolve_executable("otool", "otool")
    xcrun = _resolve_executable("xcrun", "xcrun")
    apple_ld = _resolve_executable(
        _capture((str(xcrun), "--find", "ld"), "Apple linker path"),
        "Apple linker",
    )
    try:
        details = json.loads(_capture((str(apple_ld), "-version_details"), "Apple linker version"))
    except ValueError as error:
        raise PgsoError("invalid Apple linker version details") from error
    apple_ld_version = details.get("version") if isinstance(details, dict) else None
    if not isinstance(apple_ld_version, str) or re.fullmatch(r"\d+(?:\.\d+)*", apple_ld_version) is None:
        raise PgsoError("invalid Apple linker version")
    architectures = details.get("architectures")
    if not isinstance(architectures, list) or "arm64" not in architectures:
        raise PgsoError("Apple linker does not support arm64")
    zig_darwin_sdk, zig_sdk_version = _zig_darwin_sdk(zig_path)

    sdk_output = _capture(
        (str(xcrun), "--sdk", "macosx", "--show-sdk-path"),
        "macOS SDK path",
    )
    sdk = resolved(pathlib.Path(sdk_output).expanduser(), "macOS SDK")
    try:
        found = checked_is_dir(sdk)
    except OSError as error:
        raise PgsoError(f"could not read macOS SDK: {path_error(sdk, error)}") from error
    if not found:
        raise PgsoError(f"macOS SDK does not exist: {sdk}")
    sdk_version = _capture(
        (str(xcrun), "--sdk", "macosx", "--show-sdk-version"),
        "macOS SDK version",
    )
    if re.fullmatch(r"\d+\.\d+(?:\.\d+)?", sdk_version) is None:
        raise PgsoError(f"invalid macOS SDK version: {sdk_version}")

    profile_runtime = llvm_profile_runtime(clang, PROFILE_RUNTIME)

    return (
        Tools(
            apple_ld=apple_ld,
            apple_ld_version=apple_ld_version,
            strip=strip,
            codesign=codesign,
            otool=otool,
            xcrun=xcrun,
            sdk=sdk,
            sdk_version=sdk_version,
            zig_darwin_sdk=zig_darwin_sdk,
            zig_sdk_version=zig_sdk_version,
        ),
        profile_runtime,
    )


CANDIDATE_SIGNING_PAGE_SIZE = 16 * 1024


PROFILE_SECTION_ALIGNMENTS = (
    "-Wl,-sectalign,__DATA,__llvm_prf_cnts,0x4000",
    "-Wl,-sectalign,__DATA,__llvm_prf_data,0x4000",
    "-Wl,-sectalign,__DATA,__llvm_prf_bits,0x4000",
)


PROFILE_SECTIONS = (
    "__llvm_prf_cnts",
    "__llvm_prf_data",
    "__llvm_prf_bits",
)


@dataclasses.dataclass(frozen=True)
class CandidateMetadata:
    signature_valid: bool
    architecture: str
    min_macos: str
    load_commands: str
    dependencies: str


@dataclasses.dataclass(frozen=True)
class MacosLinkContract:
    platform: int
    min_macos: str
    sdk_version: str
    stack_size: int
    dylibs: tuple[tuple[str, str, str, str], ...]


def instrumented_link_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
    compiler_runtime_object: pathlib.Path,
    min_macos: str,
    *,
    objects: Sequence[pathlib.Path] | None = None,
) -> tuple[str, ...]:
    link_objects = tuple(objects) if objects is not None else (paths.instrumented_object,)
    if not link_objects:
        raise PgsoError("instrumented link requires at least one object file")
    keep_names = ("-Wl,-u,___llvm_prf_nm",) if len(link_objects) > 1 else ()
    return (
        str(toolchain.clang),
        "-target",
        f"arm64-apple-macos{min_macos}",
        f"-mmacosx-version-min={min_macos}",
        "-isysroot",
        str(toolchain.tools.sdk),
        "-Wl,-dead_strip",
        *keep_names,
        # The map names the function at each address of the stripped
        # binary, for its crash reports.
        f"-Wl,-map,{paths.logs / 'instrumented-link.map'}",
        *PROFILE_SECTION_ALIGNMENTS,
        *(str(obj) for obj in link_objects),
        str(toolchain.profile_runtime),
        str(compiler_runtime_object),
        "-o",
        str(paths.instrumented_binary),
        "-lc",
    )


def candidate_link_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> tuple[str, ...]:
    return (
        str(toolchain.zig),
        "cc",
        "-target",
        toolchain.target,
        "-O2",
        # Match fx's -fno-unwind-tables so Zig's compiler_rt omits __eh_frame.
        "-fno-unwind-tables",
        *ZIG_CC_LINK_FLAGS,
        "-s",
        str(paths.profile_use_object),
        "-o",
        str(paths.candidate_binary),
        "-lc",
    )


def candidate_runtime_probe_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> tuple[str, ...]:
    probe_paths = dataclasses.replace(paths, profile_use_object=paths.candidate / "runtime-probe.o")
    command = candidate_link_argv(toolchain, probe_paths)
    return (*command[:2], "-###", *command[2:])


_STUB_TARGET_LIST = re.compile(r"(targets:\s*)\[([^\]]*)\]")


def apple_ld_system_stub(text: str) -> str:
    # Zig 0.17's macOS 27 stub lists arm64e.x1 targets, which the Xcode 16.4
    # linker rejects as an unknown architecture. An arm64 link never uses them.
    def drop_arm64e_x1(match: re.Match[str]) -> str:
        targets = [target.strip() for target in match.group(2).split(",")]
        kept = [t for t in targets if t and not t.startswith("arm64e.x1-")]
        if not kept:
            raise PgsoError("system stub section targets only arm64e.x1")
        return f"{match.group(1)}[ {', '.join(kept)} ]"

    result = _STUB_TARGET_LIST.sub(drop_arm64e_x1, text)
    if "arm64e.x1" in result:
        raise PgsoError("system stub names arm64e.x1 outside a target list")
    return result


def temporal_candidate_link_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
    compiler_runtime: pathlib.Path,
    contract: MacosLinkContract,
    system_stub: pathlib.Path,
    *,
    deduplicate: bool = True,
) -> tuple[str, ...]:
    return (
        str(toolchain.tools.apple_ld),
        "-arch",
        "arm64",
        "-platform_version",
        "macos",
        contract.min_macos,
        contract.sdk_version,
        "-stack_size",
        format(contract.stack_size, "x"),
        "-syslibroot",
        str(toolchain.tools.sdk),
        "-dead_strip",
        "-e",
        "_main",
        "-deduplicate" if deduplicate else "-no_deduplicate",
        "-no_function_starts",
        # fx builds without unwind tables; newer ld otherwise emits ~160 KB.
        "-no_compact_unwind",
        # link_candidate_binary signs at 16 KiB pages after strip; skip ld's
        # 4 KiB-page ad-hoc signature so stale hashes are never left behind.
        "-no_adhoc_codesign",
        "-order_file",
        str(paths.logs / "candidate-order.txt"),
        "-map",
        str(paths.logs / "candidate-link.map"),
        str(paths.profile_use_object),
        str(compiler_runtime),
        str(system_stub),
        "-o",
        str(paths.candidate_binary),
    )


def unit_tests_link_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
    compiler_runtime: pathlib.Path,
    contract: MacosLinkContract,
    system_stub: pathlib.Path,
) -> tuple[str, ...]:
    """Apple ld link for transformed macOS unit tests (same flags as fx, no order file)."""
    return (
        str(toolchain.tools.apple_ld),
        "-arch",
        "arm64",
        "-platform_version",
        "macos",
        contract.min_macos,
        contract.sdk_version,
        "-stack_size",
        format(contract.stack_size, "x"),
        "-syslibroot",
        str(toolchain.tools.sdk),
        "-dead_strip",
        "-e",
        "_main",
        "-deduplicate",
        "-no_function_starts",
        "-no_compact_unwind",
        "-no_adhoc_codesign",
        str(paths.profile_use_object),
        str(compiler_runtime),
        str(system_stub),
        "-o",
        str(paths.candidate_binary),
    )


def _candidate_text_symbols(symbol_text: str) -> dict[str, int]:
    symbols: dict[str, int] = {}
    for line in symbol_text.splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(
            r"(.+) ([A-Za-z?]) ([0-9a-fA-F]+) ([0-9a-fA-F]+)", line,
        )
        if match is None:
            raise PgsoError("invalid candidate object symbol output")
        name, kind, address, _ = match.groups()
        if kind not in ("t", "T"):
            continue
        value = int(address, 16)
        if name in symbols and symbols[name] != value:
            raise PgsoError(f"ambiguous candidate text symbol: {name}")
        symbols[name] = value
    return symbols


def map_temporal_symbols(
    order_text: str,
    symbol_text: str,
    *,
    startup_order_text: str | None = None,
) -> tuple[tuple[str, ...], dict[str, object]]:
    count = re.findall(r"(?m)^# Ordered (\d+) functions$", order_text)
    profile_names = tuple(
        line.strip() for line in order_text.splitlines()
        if line.strip() and not line.startswith("#")
    )
    if (
        len(count) != 1
        or not profile_names
        or len(set(profile_names)) != len(profile_names)
        or (
            int(count[0]) != len(profile_names)
            if startup_order_text is None
            else int(count[0]) < len(profile_names)
        )
    ):
        raise PgsoError("invalid temporal function order")
    if startup_order_text is not None:
        startup_names = [
            line.strip() for line in startup_order_text.splitlines()
            if line.strip() and not line.startswith("#")
        ]
        if not startup_names or len(set(startup_names)) != len(startup_names):
            raise PgsoError("invalid temporal function order")
        seen_names: set[str] = set(startup_names)
        names = tuple(startup_names) + tuple(
            name for name in profile_names if name not in seen_names
        )
    else:
        names = profile_names
    symbols = _candidate_text_symbols(symbol_text)
    ordered: list[str] = []
    addresses: set[int] = set()
    bindings: list[dict[str, object]] = []
    unmapped: list[str] = []
    # Apple ld matches an order file line to a symbol only when the name is
    # printable ASCII; it lays out any other ordered name last, after every
    # ordered function, and the order check then fails. Such a name, like a
    # cold_blob instance that holds raw blob bytes, keeps its normal place.
    unorderable: list[str] = []
    for name in names:
        candidates = tuple(
            value for value in ("_" + name, "l_" + name) if value in symbols
        )
        locations = {symbols[value] for value in candidates}
        if not locations:
            unmapped.append(name)
            continue
        if len(locations) != 1:
            raise PgsoError(f"ambiguous temporal symbol: {name}")
        selected = candidates[0]
        if any(character in selected for character in ("\r", "\n", "\0")):
            raise PgsoError("unrepresentable temporal symbol")
        if not (selected.isascii() and selected.isprintable()):
            unorderable.append(selected)
            continue
        address = symbols[selected]
        bindings.append({
            "profile_name": name,
            "symbols": candidates,
            "selected": selected,
            "address": address,
        })
        if address not in addresses:
            ordered.append(selected)
            addresses.add(address)
    if not ordered:
        raise PgsoError("temporal order contains no defined text symbols")
    return tuple(ordered), {
        "profile_functions": len(names),
        "bindings": bindings,
        "unmapped_symbols": unmapped,
        "unorderable_symbols": unorderable,
    }


_OUTLINED_IR_SYMBOL = re.compile(
    r"_outlined_ir_func_[0-9]+(?:\.[0-9]+)?"
)


def order_outlined_ir_helpers(
    ordered: Sequence[str],
    symbol_text: str,
    ir_path: pathlib.Path,
) -> tuple[tuple[str, ...], dict[str, int]]:
    symbols = _candidate_text_symbols(symbol_text)
    helpers = {
        name for name in symbols if _OUTLINED_IR_SYMBOL.fullmatch(name)
    }
    calls: dict[str, list[str]] = {}
    current: str | None = None
    for line in text_lines(ir_path, "profile-use IR"):
        if line.startswith("define "):
            name = parse_llvm_function_name(line)
            candidates = tuple(
                value
                for value in ("_" + name, "l_" + name)
                if value in symbols
            )
            locations = {symbols[value] for value in candidates}
            if len(locations) > 1:
                raise PgsoError(f"ambiguous candidate text symbol: {name}")
            current = candidates[0] if candidates else None
            continue
        if line.rstrip("\n") == "}":
            current = None
            continue
        if current is None:
            continue
        for name in _OUTLINED_IR_CALL.findall(line):
            helper = "_" + name
            if helper not in helpers:
                continue
            targets = calls.setdefault(current, [])
            if helper not in targets:
                targets.append(helper)

    ranks: dict[str, int] = {}
    for rank, symbol in enumerate(ordered):
        pending = [symbol]
        while pending:
            for helper in calls.get(pending.pop(), ()):
                previous = ranks.get(helper)
                if previous is None or rank < previous:
                    ranks[helper] = rank
                    pending.append(helper)

    result = list(ordered)
    addresses = {symbols[name] for name in ordered}
    for helper in sorted(
        helpers,
        key=lambda name: (ranks.get(name, len(ordered)), symbols[name], name),
    ):
        address = symbols[helper]
        if address not in addresses:
            result.append(helper)
            addresses.add(address)
    return tuple(result), {
        "outlined_helpers": len(helpers),
        "profile_ranked_outlined_helpers": len(ranks),
    }


def _ordered_locations_match_order(
    ranks_by_location: Mapping[int, Sequence[int]],
) -> bool:
    """True when each surviving ordered address has a strictly rising rank."""
    previous = -1
    for location in sorted(ranks_by_location):
        next_rank = next(
            (rank for rank in ranks_by_location[location] if rank > previous),
            None,
        )
        if next_rank is None:
            return False
        previous = next_rank
    return previous >= 0


class _TemporalOrderMismatch(PgsoError):
    """The map accounts for each symbol, but their addresses violate the order."""


def validate_temporal_link_map(
    link_map: str,
    object_path: pathlib.Path,
    ordered: Sequence[str],
) -> dict[str, object]:
    try:
        object_table, remainder = (
            link_map.split("# Object files:\n", 1)[1].split("# Sections:\n", 1)
        )
        sections, _ = remainder.split("# Symbols:\n", 1)
    except (IndexError, ValueError) as error:
        raise PgsoError("incomplete candidate linker map") from error
    text_sections = re.findall(
        r"(?m)^0x([0-9a-fA-F]+)[ \t]+0x([0-9a-fA-F]+)[ \t]+__TEXT[ \t]+__text[ \t]*$",
        sections,
    )
    if len(text_sections) != 1:
        raise PgsoError("linker map must identify one text section")
    text_start, text_size = (int(value, 16) for value in text_sections[0])
    objects = re.findall(r"(?m)^\[[ \t]*(\d+)\] (.+)$", object_table)
    candidate = resolved(object_path, "candidate object")
    indexes = [
        int(index) for index, path in objects
        if resolved(pathlib.Path(path), "linker map object") == candidate
    ]
    if len(indexes) != 1:
        raise PgsoError("linker map must identify the candidate object exactly once")
    live: dict[str, int] = {}
    folded: dict[str, int] = {}
    sizes: dict[int, int] = {}
    removed: set[str] = set()
    needed = set(ordered)
    section = ""
    for line in link_map.splitlines():
        if line.startswith("# "):
            if line == "# Symbols:":
                section = "live"
            elif line == "# Dead Stripped Symbols:":
                section = "removed"
            continue
        match = re.fullmatch(
            r"(0x[0-9a-fA-F]+|<<dead>>)\s+0x([0-9a-fA-F]+)\s+\[\s*(\d+)\]\s+(.+)",
            line,
        )
        if match is None:
            continue
        address, size, file_index, name = match.groups()
        index = int(file_index)
        if section == "live" and address != "<<dead>>" and index == 0 and int(size, 16) == 0:
            location = int(address, 16)
            if name in needed and text_start <= location < text_start + text_size:
                if name in folded and folded[name] != location:
                    raise PgsoError(f"ambiguous linker map symbol: {name}")
                folded[name] = location
            continue
        if index != indexes[0]:
            continue
        if section == "removed":
            if name in needed:
                removed.add(name)
        elif section == "live" and address != "<<dead>>":
            location = int(address, 16)
            if not text_start <= location < text_start + text_size:
                continue
            if name in needed:
                if name in live and live[name] != location:
                    raise PgsoError(f"ambiguous linker map symbol: {name}")
                live[name] = location
            sizes[location] = max(sizes.get(location, 0), int(size, 16))
    missing = [name for name in ordered if name not in live and name not in removed]
    if missing:
        raise PgsoError(f"ordered symbols absent from linker map: {missing[:5]}")
    locations = [live[name] for name in ordered if name in live]
    live_locations = set(locations)
    if not locations or len(live_locations) != len(locations):
        raise PgsoError("linker did not apply the temporal function order")
    # Apple ld -deduplicate folds identical functions onto a surviving atom,
    # emitting a 0-byte [0] alias and marking the folded [1] symbol dead.
    ranks_by_location: dict[int, list[int]] = {}
    for rank, name in enumerate(ordered):
        if name in live:
            ranks_by_location.setdefault(live[name], []).append(rank)
        elif name in removed and name in folded and folded[name] in live_locations:
            ranks_by_location.setdefault(folded[name], []).append(rank)
    if not _ordered_locations_match_order(ranks_by_location):
        raise _TemporalOrderMismatch("linker did not apply the temporal function order")
    ordered_bytes = sum(sizes[location] for location in locations)
    if ordered_bytes <= 0:
        raise PgsoError("temporal linker map contains no ordered code bytes")
    return {
        "ordered_sections": len(locations),
        "ordered_bytes": ordered_bytes,
        "linker_removed_symbols": [name for name in ordered if name in removed],
    }


def validate_profile_section_alignment(load_commands: str) -> None:
    for section in PROFILE_SECTIONS:
        # The section's own block runs to the next sectname. Its name and its
        # align field each sit on one line, as otool prints them.
        pattern = re.compile(
            rf"^[ \t]*sectname[ \t]+{re.escape(section)}[ \t]*$"
            rf"(?:(?!sectname).)*?^[ \t]*align[ \t]+2\^14[ \t]+\(16384\)[ \t]*$",
            re.DOTALL | re.MULTILINE,
        )
        if pattern.search(load_commands) is None:
            raise PgsoError(
                f"profile section alignment is not 16 KiB: {section}"
            )


def _read_control_link_contract(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> MacosLinkContract:
    _require_nonempty_file(paths.control_binary, "ReleaseSafe control")
    contract = read_macos_link_contract(
        toolchain,
        paths.control_binary,
        paths.logs / "link-control-macos.json",
    )
    if _version_tuple(toolchain.tools.zig_sdk_version) != _version_tuple(contract.sdk_version):
        raise PgsoError("control SDK does not match the pinned Zig SDK")
    return contract


def _probe_and_extract_compiler_runtime(
    toolchain: Toolchain,
    paths: PipelinePaths,
    contract: MacosLinkContract,
    *,
    log_prefix: str,
    runtime_label: str,
) -> tuple[pathlib.Path, str, pathlib.Path]:
    probe_source = paths.candidate / "runtime-probe.c"
    probe_object = paths.candidate / "runtime-probe.o"
    try:
        write_text(probe_source, "int main(void) { return 0; }\n", "runtime probe stub source")
        run_checked(
            (
                str(toolchain.zig),
                "cc",
                "-c",
                "-target",
                toolchain.target,
                "-O2",
                str(probe_source),
                "-o",
                str(probe_object),
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=120,
            log_path=paths.logs / f"{log_prefix}-runtime-probe-stub.json",
        )
        probe = run_checked(
            candidate_runtime_probe_argv(toolchain, paths),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=120,
            log_path=paths.logs / f"{log_prefix}-runtime-probe.json",
        )
    finally:
        remove_file(probe_source, "runtime probe stub source", missing_ok=True)
        remove_file(probe_object, "runtime probe object", missing_ok=True)
    probe_output = probe.stdout + "\n" + probe.stderr
    runtime = parse_compiler_runtime(probe_output)
    platform_versions = re.findall(
        r"-platform_version macos (\d+(?:\.\d+)+) (\d+(?:\.\d+)+)",
        probe_output,
    )
    if len(platform_versions) != 1 or (
        _version_tuple(platform_versions[0][0]), _version_tuple(platform_versions[0][1])
    ) != (_version_tuple(contract.min_macos), _version_tuple(contract.sdk_version)):
        raise PgsoError(
            "optimized Zig runtime probe does not match the control platform and SDK"
        )
    _require_nonempty_file(runtime, runtime_label)
    runtime_hash = read_sha256(runtime, runtime_label)
    runtime_object = _extract_compiler_runtime(
        toolchain,
        runtime,
        paths,
        destination=paths.candidate_binary.parent / "compiler-runtime",
        log_stem=f"{log_prefix}-compiler-runtime",
    )
    return runtime, runtime_hash, runtime_object


def _stage_apple_ld_system_stub(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> tuple[pathlib.Path, str, pathlib.Path, str]:
    system_stub = toolchain.tools.zig_darwin_sdk / "libSystem.tbd"
    _require_nonempty_file(system_stub, "pinned Zig system library stub")
    stub_hash = read_sha256(system_stub, "pinned Zig system library stub")
    linked_stub = paths.candidate_binary.parent / "system-stub" / "libSystem.tbd"
    make_folder(linked_stub.parent, "system stub folder")
    write_text(
        linked_stub,
        apple_ld_system_stub(read_text(system_stub, "pinned Zig system library stub")),
        "linked system stub",
    )
    linked_stub_hash = read_sha256(linked_stub, "linked system stub")
    return system_stub, stub_hash, linked_stub, linked_stub_hash


def _verify_apple_ld_link_integrity(
    toolchain: Toolchain,
    paths: PipelinePaths,
    contract: MacosLinkContract,
    *,
    contract_log: str,
    runtime: pathlib.Path,
    runtime_hash: str,
    runtime_object: pathlib.Path,
    runtime_object_hash: str,
    runtime_object_label: str,
    system_stub: pathlib.Path,
    stub_hash: str,
    linked_stub: pathlib.Path,
    linked_stub_hash: str,
    changed_subject: str,
) -> None:
    linked_contract = read_macos_link_contract(
        toolchain, paths.candidate_binary, paths.logs / contract_log,
    )
    validate_macos_link_contract(linked_contract, contract)
    validate_archive_unchanged(runtime, runtime_hash)
    if (
        read_sha256(runtime_object, runtime_object_label) != runtime_object_hash
        or read_sha256(system_stub, "pinned Zig system library stub") != stub_hash
        or read_sha256(linked_stub, "linked system stub") != linked_stub_hash
    ):
        raise PgsoError(f"{changed_subject} runtime object or system stub changed during link")


def _link_temporal_candidate(toolchain: Toolchain, paths: PipelinePaths) -> None:
    _require_nonempty_file(paths.merged_profile, "temporal production profile")
    contract = _read_control_link_contract(toolchain, paths)
    runtime, runtime_hash, runtime_object = _probe_and_extract_compiler_runtime(
        toolchain,
        paths,
        contract,
        log_prefix="candidate",
        runtime_label="candidate compiler runtime",
    )
    try:
        _link_with_runtime(toolchain, paths, contract, runtime, runtime_hash, runtime_object)
    finally:
        # A later code-generation attempt extracts its own object into the same folder.
        remove_file(runtime_object, "candidate compiler runtime object", missing_ok=True)


def _read_optional_startup_order(paths: PipelinePaths) -> str | None:
    if entry_present(paths.startup_order):
        _require_nonempty_file(paths.startup_order, "startup function order")
        return read_text(paths.startup_order, "startup function order")
    return None


def _link_with_runtime(
    toolchain: Toolchain,
    paths: PipelinePaths,
    contract: MacosLinkContract,
    runtime: pathlib.Path,
    runtime_hash: str,
    runtime_object: pathlib.Path,
) -> None:
    runtime_object_hash = read_sha256(runtime_object, "candidate compiler runtime object")
    system_stub, stub_hash, linked_stub, linked_stub_hash = _stage_apple_ld_system_stub(
        toolchain, paths,
    )
    order_path = paths.logs / "candidate-profile.order"
    run_checked(
        (str(toolchain.llvm_profdata), "order", str(paths.merged_profile), "-o", str(order_path)),
        cwd=paths.root, env=os.environ.copy(), timeout_s=120,
        log_path=paths.logs / "candidate-profile-order.json", require_empty_stderr=True,
    )
    symbols = run_checked(
        (str(toolchain.llvm_nm), "--defined-only", "--format=posix", "--radix=x", str(paths.profile_use_object)),
        cwd=paths.root, env=os.environ.copy(), timeout_s=120,
        log_path=paths.logs / "candidate-object-symbols.json", require_empty_stderr=True,
        max_capture_chars=8 * 1024 * 1024,
    )
    if symbols.stdout_truncated:
        raise PgsoError("candidate object symbols exceeded the bounded capture limit")
    startup_order_text = _read_optional_startup_order(paths)
    ordered, mapping = map_temporal_symbols(
        read_text(order_path, "candidate profile order"),
        symbols.stdout,
        startup_order_text=startup_order_text,
    )
    ordered, outlined_layout = order_outlined_ir_helpers(
        ordered,
        symbols.stdout,
        paths.profile_use_ir,
    )
    mapping.update(outlined_layout)
    mapped_order = paths.logs / "candidate-order.txt"
    write_text(
        mapped_order,
        "".join(f"{paths.profile_use_object.name}:{name}\n" for name in ordered),
        "candidate order",
    )
    write_text(paths.logs / "candidate-order-mapping.json", json.dumps(mapping, indent=2) + "\n", "candidate order mapping")
    link_map = paths.logs / "candidate-link.map"
    link_log = paths.logs / "link-candidate.json"

    def link(*, deduplicate: bool) -> dict[str, object]:
        result = run_checked(
            temporal_candidate_link_argv(
                toolchain, paths, runtime_object, contract, linked_stub, deduplicate=deduplicate,
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=link_log,
            require_empty_stderr=True,
        )
        if result.stdout:
            raise PgsoError("unexpected temporal linker stdout")
        # Apple maps include opaque literal bytes outside the named text symbols.
        return validate_temporal_link_map(
            read_text(link_map, "candidate link map", errors="surrogateescape"),
            paths.profile_use_object, ordered,
        )

    fallback = None
    try:
        layout = link(deduplicate=True)
    except _TemporalOrderMismatch as error:
        # Apple ld can place a folded function at a rank none of its aliases had.
        fallback = str(error)
        emit_progress(f"warning: {fallback}; relinking without deduplication")
        move_file(link_map, paths.logs / "candidate-link-deduplicated.map", "rejected link map")
        move_file(link_log, paths.logs / "link-candidate-deduplicated.json", "rejected link log")
        remove_file(paths.candidate_binary, "misordered candidate")
        layout = link(deduplicate=False)
    _verify_apple_ld_link_integrity(
        toolchain,
        paths,
        contract,
        contract_log="linked-macos-contract.json",
        runtime=runtime,
        runtime_hash=runtime_hash,
        runtime_object=runtime_object,
        runtime_object_hash=runtime_object_hash,
        runtime_object_label="candidate compiler runtime object",
        system_stub=system_stub,
        stub_hash=stub_hash,
        linked_stub=linked_stub,
        linked_stub_hash=linked_stub_hash,
        changed_subject="candidate",
    )
    evidence = {
        "linker": "apple-ld",
        "linker_version": toolchain.tools.apple_ld_version,
        "deduplicate": fallback is None,
        "deduplication_fallback": fallback,
        "minimum_macos": contract.min_macos,
        "sdk_version": contract.sdk_version,
        "main_stack_size": contract.stack_size,
        "dependencies": contract.dylibs,
        "sysroot_sdk_version": toolchain.tools.sdk_version,
        "sysroot": str(toolchain.tools.sdk),
        "system_stub": str(system_stub),
        "system_stub_sha256": stub_hash,
        "linked_system_stub_sha256": linked_stub_hash,
        "runtime_archive_sha256": runtime_hash,
        "runtime_object_sha256": runtime_object_hash,
        "profile_sha256": read_sha256(paths.merged_profile, "merged profile"),
        "order_sha256": read_sha256(mapped_order, "candidate order"),
        "link_map_sha256": read_sha256(link_map, "candidate link map"),
        "unmapped_profile_functions": len(mapping["unmapped_symbols"]),
        **layout,
    }
    write_text(paths.logs / "candidate-layout.json", json.dumps(evidence, indent=2, sort_keys=True) + "\n", "candidate layout")


_ARCHITECTURES = {"ARM64": "arm64", "X86_64": "x86_64"}


def _parse_architecture(header: str) -> str:
    # `otool -hv` prints the binary's path, then one `MH_MAGIC_64 <cputype>`
    # row for each architecture; a thin 64-bit binary has exactly one.
    cputypes = re.findall(r"^[ \t]*MH_MAGIC_64[ \t]+(\S+)", header, re.MULTILINE)
    if len(cputypes) != 1 or cputypes[0] not in _ARCHITECTURES:
        raise PgsoError("could not parse candidate architecture")
    return _ARCHITECTURES[cputypes[0]]


def _parse_minos(load_commands: str) -> str:
    # minos and its version fill one whole line, as otool prints them.
    match = re.search(r"^[ \t]*minos[ \t]+(\d+(?:\.\d+)+)[ \t]*$", load_commands, re.MULTILINE)
    if match is None:
        raise PgsoError("could not parse minimum macOS version")
    return match.group(1)


def _version_tuple(value: str) -> tuple[int, int, int]:
    if re.fullmatch(r"\d+(?:\.\d+){1,2}", value) is None:
        raise PgsoError(f"invalid Mach-O version: {value}")
    parts = tuple(map(int, value.split(".")))
    return parts[0], parts[1], parts[2] if len(parts) == 3 else 0


def parse_macos_link_contract(load_commands: str) -> MacosLinkContract:
    commands: dict[str, list[str]] = {}
    for block in re.split(r"(?m)^Load command \d+\n", load_commands):
        command = re.findall(r"(?m)^[ \t]*cmd (LC_[A-Z0-9_]+)[ \t]*$", block)
        if len(command) == 1:
            commands.setdefault(command[0], []).append(block)

    def one(kind: str) -> str:
        blocks = commands.get(kind, [])
        if len(blocks) != 1:
            raise PgsoError(f"Mach-O requires exactly one {kind}")
        return blocks[0]

    # A field and its value stay on one line, as otool prints them.
    def field(block: str, key: str, pattern: str) -> str:
        values = re.findall(rf"(?m)^[ \t]*{re.escape(key)}[ \t]+({pattern})[ \t]*$", block)
        if len(values) != 1:
            raise PgsoError(f"invalid Mach-O {key}")
        return values[0]

    build = one("LC_BUILD_VERSION")
    platform = int(field(build, "platform", r"\d+"))
    if platform != 1:
        raise PgsoError("candidate platform is not macOS")
    minimum = field(build, "minos", r"\d+(?:\.\d+){1,2}")
    sdk = field(build, "sdk", r"\d+(?:\.\d+){1,2}")
    stack_size = int(field(one("LC_MAIN"), "stacksize", r"\d+"))
    if stack_size > (1 << 64) - 1:
        raise PgsoError("invalid Mach-O stack size")
    dylibs: list[tuple[str, str, str, str]] = []
    for kind in (
        "LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB",
        "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB",
    ):
        for block in commands.get(kind, []):
            name = field(block, "name", r".+ \(offset \d+\)").rsplit(" (offset ", 1)[0]
            current = field(block, "current version", r"\d+(?:\.\d+){1,2}")
            compatible = field(block, "compatibility version", r"\d+(?:\.\d+){1,2}")
            dylibs.append((kind, name, current, compatible))
    return MacosLinkContract(platform, minimum, sdk, stack_size, tuple(sorted(dylibs)))


def read_macos_link_contract(
    toolchain: Toolchain,
    binary: pathlib.Path,
    log_path: pathlib.Path,
) -> MacosLinkContract:
    result = run_checked(
        (str(toolchain.tools.otool), "-l", str(binary)),
        cwd=binary.parent, env=os.environ.copy(), timeout_s=60,
        log_path=log_path, require_empty_stderr=True,
    )
    if result.stdout_truncated:
        raise PgsoError("Mach-O load commands exceeded the capture limit")
    return parse_macos_link_contract(result.stdout)


def validate_macos_link_contract(
    actual: MacosLinkContract,
    expected: MacosLinkContract,
) -> None:
    for attribute, label in (
        ("platform", "platform"), ("min_macos", "minimum macOS version"),
        ("sdk_version", "SDK compatibility"), ("stack_size", "main stack size"),
        ("dylibs", "dynamic library dependencies"),
    ):
        actual_value = getattr(actual, attribute)
        expected_value = getattr(expected, attribute)
        if actual_value != expected_value:
            raise PgsoError(
                f"candidate {label} mismatch: expected {expected_value}, got {actual_value}"
            )


def read_macos_minos(
    toolchain: Toolchain,
    binary: pathlib.Path,
    log_path: pathlib.Path,
) -> str:
    result = run_checked(
        (str(toolchain.tools.otool), "-l", str(binary)),
        cwd=binary.parent,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=log_path,
        require_empty_stderr=True,
    )
    return _parse_minos(result.stdout)


def validate_candidate_metadata(
    metadata: CandidateMetadata,
    *,
    expected_minos: str,
    expected_contract: MacosLinkContract,
) -> None:
    if not metadata.signature_valid:
        raise PgsoError("candidate code signature is missing or invalid")
    if metadata.architecture != "arm64":
        raise PgsoError(
            f"candidate architecture is {metadata.architecture}, expected arm64"
        )
    if metadata.min_macos != expected_minos:
        raise PgsoError(
            "candidate minimum macOS version mismatch: "
            f"expected {expected_minos}, got {metadata.min_macos}"
        )
    # `otool -L` prints the binary's path, then one `<path> (compatibility
    # version ...)` row for each library it loads.
    loaded = re.findall(r"^[ \t]*(\S.*?) \(compatibility version ", metadata.dependencies, re.MULTILINE)
    if any(posixpath.basename(path).startswith("libclang_rt.profile") for path in loaded):
        raise PgsoError("candidate has an LLVM profile runtime dependency")
    if re.search(r"^[ \t]*sectname[ \t]+__llvm_prf_\S*[ \t]*$", metadata.load_commands, re.MULTILINE):
        raise PgsoError("candidate retains an LLVM profile section")
    validate_macos_link_contract(parse_macos_link_contract(metadata.load_commands), expected_contract)


# The platform functions the shared pipeline calls (scripts/pgso/platforms.py).


def read_control_identity(
    toolchain: Toolchain,
    binary: pathlib.Path,
    log_path: pathlib.Path,
) -> dict[str, str]:
    """The control's properties the candidate must match, as evidence fields."""
    return {"minimum_macos": read_macos_minos(toolchain, binary, log_path)}


def control_identity_from_evidence(control: Mapping[str, object]) -> dict[str, str]:
    minimum_macos = control.get("minimum_macos")
    if not isinstance(minimum_macos, str):
        raise PgsoError("seed control minimum macOS is invalid")
    return {"minimum_macos": minimum_macos}


def link_instrumented(
    toolchain: Toolchain,
    paths: PipelinePaths,
    control: Mapping[str, str],
    *,
    objects: Sequence[pathlib.Path] | None = None,
) -> None:
    link_objects = tuple(objects) if objects is not None else (paths.instrumented_object,)
    if not link_objects:
        raise PgsoError("instrumented link requires at least one object file")
    archive = _discover_compiler_runtime(toolchain, paths, objects=link_objects)
    compiler_runtime_object = _extract_compiler_runtime(toolchain, archive, paths)
    run_checked(
        instrumented_link_argv(
            toolchain,
            paths,
            compiler_runtime_object,
            control["minimum_macos"],
            objects=link_objects,
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "link-instrumented.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.instrumented_binary, "instrumented executable")

    load_commands = run_checked(
        (str(toolchain.tools.otool), "-l", str(paths.instrumented_binary)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / "instrumented-load-commands.json",
        require_empty_stderr=True,
    )
    validate_profile_section_alignment(load_commands.stdout)
    run_checked(
        (
            str(toolchain.tools.codesign),
            "--verify",
            "--strict",
            str(paths.instrumented_binary),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / "instrumented-signature.json",
        require_empty_stderr=True,
    )


def record_control_build(toolchain: Toolchain, result: CommandResult, paths: PipelinePaths) -> None:
    """Nothing to record: the macOS links rebuild their own commands."""


def prepare_candidate_bitcode(toolchain: Toolchain, paths: PipelinePaths) -> None:
    """The Apple link orders sections, so private functions need no symbol."""


def candidate_object_flags(paths: PipelinePaths) -> tuple[str, ...]:
    return ()


def os_versions(paths: PipelinePaths) -> dict[str, str]:
    result = run_checked(
        ("sw_vers", "-productVersion"),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=30,
        log_path=paths.logs / "macos-version.json",
        require_empty_stderr=True,
    )
    return {"macos_version": result.stdout.strip()}


def public_api_flags(toolchain: Toolchain, paths: PipelinePaths) -> tuple[str, ...]:
    """The symbols the outlined-IR cleanup keeps external."""
    return (
        "-internalize-public-api-list=main,_mh_execute_header,__pgso_inflate_once,__pgso_inflate_once_ro,__pgso_patch_ptrs,__pgso_zstd_once_ro,__pgso_index_cstrings",
    )


def _links_with_apple_ld(paths: PipelinePaths) -> bool:
    return paths.selector in ("fx", "unit_tests")


def candidate_link_accepts_branch_addends(paths: PipelinePaths) -> bool:
    """Apple ld accepts a branch to `symbol+offset` (`ARM64_RELOC_ADDEND`
    before `ARM64_RELOC_BRANCH26`). The `zig cc` link of the measured
    benchmarks always rejects it (test_outliner_suffix.py pins both)."""
    return _links_with_apple_ld(paths)


def _link_unit_tests_apple_ld(toolchain: Toolchain, paths: PipelinePaths) -> None:
    """Link transformed macOS unit tests with Apple ld using the control contract."""
    contract = _read_control_link_contract(toolchain, paths)
    runtime, runtime_hash, runtime_object = _probe_and_extract_compiler_runtime(
        toolchain,
        paths,
        contract,
        log_prefix="unit-tests",
        runtime_label="unit test compiler runtime",
    )
    try:
        runtime_object_hash = read_sha256(runtime_object, "unit test compiler runtime object")
        system_stub, stub_hash, linked_stub, linked_stub_hash = _stage_apple_ld_system_stub(
            toolchain, paths,
        )
        result = run_checked(
            unit_tests_link_argv(toolchain, paths, runtime_object, contract, linked_stub),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "link-unit-tests.json",
            require_empty_stderr=True,
        )
        if result.stdout:
            raise PgsoError("unexpected unit test linker stdout")
        _verify_apple_ld_link_integrity(
            toolchain,
            paths,
            contract,
            contract_log="linked-unit-tests-macos-contract.json",
            runtime=runtime,
            runtime_hash=runtime_hash,
            runtime_object=runtime_object,
            runtime_object_hash=runtime_object_hash,
            runtime_object_label="unit test compiler runtime object",
            system_stub=system_stub,
            stub_hash=stub_hash,
            linked_stub=linked_stub,
            linked_stub_hash=linked_stub_hash,
            changed_subject="unit test",
        )
    finally:
        remove_file(runtime_object, "unit test compiler runtime object", missing_ok=True)


def link_candidate_binary(toolchain: Toolchain, paths: PipelinePaths) -> None:
    """Link, strip, and sign the candidate from `paths.profile_use_object`."""
    if paths.selector == "fx":
        _link_temporal_candidate(toolchain, paths)
    elif paths.selector == "unit_tests":
        _link_unit_tests_apple_ld(toolchain, paths)
    else:
        run_checked(
            candidate_link_argv(toolchain, paths),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "link-candidate.json",
            require_empty_stderr=True,
        )
    _require_nonempty_file(paths.candidate_binary, "candidate executable")
    run_checked(
        (
            str(toolchain.tools.strip),
            "-S",
            "-x",
            str(paths.candidate_binary),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=120,
        log_path=paths.logs / "strip-candidate.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.candidate_binary, "stripped candidate executable")
    run_checked(
        (
            str(toolchain.tools.codesign),
            "--force",
            "--sign",
            "-",
            "--options",
            "linker-signed",
            "--pagesize",
            str(CANDIDATE_SIGNING_PAGE_SIZE),
            str(paths.candidate_binary),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=120,
        log_path=paths.logs / "resign-candidate.json",
        require_empty_stderr=False,
    )
    _require_nonempty_file(paths.candidate_binary, "re-signed candidate executable")


def inspect_candidate(
    toolchain: Toolchain,
    paths: PipelinePaths,
    control: Mapping[str, str],
) -> CandidateMetadata:
    """The candidate's signature and Mach-O layout, checked against the control's."""
    run_checked(
        (
            str(toolchain.tools.codesign),
            "--verify",
            "--strict",
            str(paths.candidate_binary),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / "candidate-signature.json",
        require_empty_stderr=True,
    )
    header = run_checked(
        (str(toolchain.tools.otool), "-hv", str(paths.candidate_binary)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / "candidate-header.json",
        require_empty_stderr=True,
    )
    load_commands = run_checked(
        (str(toolchain.tools.otool), "-l", str(paths.candidate_binary)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / "candidate-load-commands.json",
        require_empty_stderr=True,
    )
    dependencies = run_checked(
        (str(toolchain.tools.otool), "-L", str(paths.candidate_binary)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / "candidate-dependencies.json",
        require_empty_stderr=True,
    )
    metadata = CandidateMetadata(
        signature_valid=True,
        architecture=_parse_architecture(header.stdout),
        min_macos=_parse_minos(load_commands.stdout),
        load_commands=load_commands.stdout,
        dependencies=dependencies.stdout,
    )
    expected_contract = read_macos_link_contract(
        toolchain, paths.control_binary, paths.logs / "verify-control-contract.json",
    )
    validate_candidate_metadata(
        metadata,
        expected_minos=control["minimum_macos"],
        expected_contract=expected_contract,
    )
    return metadata


def candidate_evidence(metadata: CandidateMetadata) -> dict[str, object]:
    return {
        "architecture": metadata.architecture,
        "minimum_macos": metadata.min_macos,
        "signature_valid": metadata.signature_valid,
    }
