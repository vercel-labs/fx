"""The Linux PGSO platforms: ld.lld links of the static musl fx, and ELF checks.

Zig links the static musl control with its own ld.lld. A `zig cc` link of the
same object picks different inputs and flags, so the control build records
Zig's exact link command (`zig build --verbose-link`), and the instrumented
and candidate links reuse it with only the Zig object swapped. That keeps the
candidate's ELF layout identical to the control's, which `inspect_candidate`
checks.

`ARM64` and `X86_64` are the platforms. Only the host check, the profile
runtime, and `zig cc` depend on the architecture; every other step is shared.
The shared pipeline reaches a platform through `Toolchain.platform`; see
scripts/pgso/platforms.py for the functions every platform provides.
"""
from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import platform
import re
import shlex
from collections.abc import Collection, Mapping, Sequence
from typing import ClassVar

from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    move_file,
    path_error,
    read_sha256,
    read_text,
    remove_left_file,
    resolved,
    sha256_file,
    text_lines,
    write_text,
)
from scripts.pgso.pipeline import (
    _OUTLINED_IR_CALL,
    PipelinePaths,
    _defined_external_symbols,
    _require_nonempty_file,
    parse_llvm_function_name,
    ir_size_argv,
)
from scripts.pgso.runner import CommandResult, LARGE_OUTPUT_CHARS, run_checked
from scripts.pgso.toolchain import Toolchain, llvm_profile_runtime
from scripts.zig_imports import display

LIBLLVM_NAME = "libLLVM.so"
# Record Zig's own link of the control, which the other links reuse.
CONTROL_BUILD_FLAGS = ("--verbose-link",)
# Profile use compiles the cold functions for size, which on Linux slows these
# short commands past the startup gate, so their cold functions are exempt.
STARTUP_SCENARIOS = (
    "direct-help",
    "direct-version",
    "direct-status",
    "direct-sessions",
)
ZIG_CC_LINK_FLAGS = ("-Wl,--gc-sections",)


def external_control_strip_argv(
    _toolchain: Toolchain, _binary: pathlib.Path
) -> tuple[str, ...]:
    # The link's `-s` already removes every symbol.
    return ()
PROFILE_SECTIONS = ("__llvm_prf_cnts", "__llvm_prf_data")

_GC_REMOVED = re.compile(r"removing unused section (.+):\((.+)\)")
_OUTLINED_IR_HELPER = re.compile(r"outlined_ir_func_[0-9]+(?:\.[0-9]+)?")
_SEGMENT_TYPES = (
    "PHDR",
    "LOAD",
    "TLS",
    "GNU_RELRO",
    "GNU_STACK",
    "INTERP",
    "DYNAMIC",
    "GNU_EH_FRAME",
    "NOTE",
)


@dataclasses.dataclass(frozen=True)
class Tools:
    ld_lld: pathlib.Path
    readelf: pathlib.Path


@dataclasses.dataclass(frozen=True)
class CandidateMetadata:
    layout: dict[str, object]


def check_host(host_arch: str) -> str:
    """The host architecture, after checking the host can build and run the target."""
    if platform.system() != "Linux":
        raise PgsoError("Linux PGSO requires a Linux host")
    found = platform.machine()
    if found != host_arch:
        raise PgsoError(f"Linux PGSO for {host_arch} requires an {host_arch} host, not {found}")
    return found


def profile_runtime_path(triple: str) -> str:
    """The profile runtime for `triple` in the `lib` folder of clang's resource directory."""
    return f"{triple}/libclang_rt.profile.a"


def discover_tools(
    zig_path: pathlib.Path,
    clang: pathlib.Path,
    profile_runtime_triple: str,
) -> tuple[Tools, pathlib.Path]:
    """LLVM's linker and ELF reader from the configured root, and the profile runtime."""
    llvm_root = resolved(clang, "LLVM tool").parent
    found: dict[str, pathlib.Path] = {}
    for name in ("ld.lld", "llvm-readelf"):
        candidate = llvm_root / name
        try:
            usable = checked_is_file(candidate) and os.access(candidate, os.X_OK)
        except OSError as error:
            # A tool that is there and cannot be checked is not a missing one,
            # as in Toolchain.discover.
            raise PgsoError(f"could not read LLVM tool: {path_error(candidate, error)}") from error
        if not usable:
            raise PgsoError(f"missing executable: {name}")
        tool = resolved(candidate, "LLVM tool")
        if tool.parent != llvm_root:
            raise PgsoError(f"LLVM tool escapes configured root: {name}: {tool}")
        # Keep the name: `ld.lld` links to `lld`, which picks its linker
        # flavor from the name it was run as.
        found[name] = candidate
    # LLVM's release build of the runtime targets glibc; it has no libc
    # dependency the static musl link cannot satisfy.
    profile_runtime = llvm_profile_runtime(clang, profile_runtime_path(profile_runtime_triple))
    return Tools(ld_lld=found["ld.lld"], readelf=found["llvm-readelf"]), profile_runtime


def os_versions(paths: PipelinePaths) -> dict[str, str]:
    release = ""
    try:
        for line in pathlib.Path("/etc/os-release").read_text(encoding="utf-8").splitlines():
            if line.startswith("PRETTY_NAME="):
                release = line.split("=", 1)[1].strip().strip('"')
    except (OSError, UnicodeDecodeError) as error:
        raise PgsoError("could not read /etc/os-release") from error
    if not release:
        raise PgsoError("/etc/os-release has no PRETTY_NAME")
    return {"os_release": release, "kernel_release": platform.release()}


# The control's link.


def _control_link_output_names(paths: PipelinePaths) -> frozenset[str]:
    """Output basenames that Zig's final `ld.lld` link may write for `paths`."""
    if paths.selector == "unit_tests":
        # `install-test` installs `b.addTest(...)` (linked as `test`) as `bin/fx-test`.
        return frozenset({paths.binary_name, "test"})
    return frozenset({paths.binary_name})


def _link_output_name(argv: Sequence[str]) -> str | None:
    outputs: list[str] = []
    index = 1
    while index < len(argv):
        if argv[index] == "-o":
            if index + 1 >= len(argv):
                return None
            outputs.append(argv[index + 1])
            index += 2
            continue
        index += 1
    if len(outputs) != 1:
        return None
    return pathlib.PurePosixPath(outputs[0]).name


def _final_link(text: str, *, output_names: Collection[str] | None = None) -> list[str]:
    # A verbose build log can be several MiB. Split only lines that mention
    # the linker. Zig prefixes the first command with "error: " even on success.
    links: list[list[str]] = []
    for match in re.finditer(r"ld\.lld [^\n]*", text):
        start = text.rfind("\n", 0, match.start()) + 1
        for line in text[start:match.end()].splitlines():
            command = line.strip().removeprefix("error: ")
            if command.startswith("ld.lld ") and " -r " not in command:
                argv = shlex.split(command)
                if output_names is None or _link_output_name(argv) in output_names:
                    links.append(argv)
    if len(links) != 1:
        raise PgsoError(f"control build must print one final ld.lld link, found {len(links)}")
    return links[0]


def record_control_build(toolchain: Toolchain, result: CommandResult, paths: PipelinePaths) -> None:
    """Keep Zig's link of the control, and the hashes of the inputs it reuses."""
    if result.stdout_truncated or result.stderr_truncated:
        raise PgsoError("control build output was truncated before its link command")
    argv = _final_link(
        result.stdout + "\n" + result.stderr,
        output_names=_control_link_output_names(paths),
    )
    objects = [item for item in argv if item.endswith("_zcu.o")]
    if len(objects) != 1:
        raise PgsoError(f"control link must name one Zig object, found {objects}")
    if argv.count("-o") != 1:
        raise PgsoError("control link must name one output")
    inputs = sorted({item for item in argv[1:] if item.endswith((".o", ".a")) and item != objects[0]})
    hashes: dict[str, str] = {}
    for item in inputs:
        try:
            hashes[item] = sha256_file(pathlib.Path(item))
        except OSError as error:
            # The same error _control_link gives when it checks the input.
            raise PgsoError(f"could not read control link input: {display(item)}: {error.strerror or error}") from error
    record = {"argv": argv, "zig_object": objects[0], "inputs": hashes}
    write_text(paths.logs / "control-link.json", json.dumps(record, indent=2, sort_keys=True) + "\n", "control link record")


def read_control_link(logs: pathlib.Path) -> tuple[list[str], str]:
    """Read the recorded link and verify every cached runtime input before reuse."""
    path = logs / "control-link.json"
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
        argv, zig_object, inputs = record["argv"], record["zig_object"], record["inputs"]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise PgsoError(f"missing or invalid control link record: {display(str(path))}") from error
    for item, digest in inputs.items():
        input_path = pathlib.Path(item)
        try:
            # An input in a folder without search permission, or one the hash
            # read fails on, is an error that names it, not a changed input.
            changed = not checked_is_file(input_path) or sha256_file(input_path) != digest
        except OSError as error:
            raise PgsoError(f"could not read control link input: {display(str(item))}: {error.strerror or error}") from error
        if changed:
            raise PgsoError(f"control link input changed: {display(str(item))}")
    return argv, zig_object


def relink_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
    obj: pathlib.Path,
    output: pathlib.Path,
    *,
    flags: Sequence[str] = (),
    inputs: Sequence[pathlib.Path] = (),
) -> list[str]:
    """The control's link with `obj` and `inputs` in place of its Zig object."""
    argv, zig_object = read_control_link(paths.logs)
    argv = [str(toolchain.tools.ld_lld), *argv[1:]]
    at = argv.index(zig_object)
    argv[at:at + 1] = [str(obj), *map(str, inputs)]
    out = argv.index("-o")
    argv[out + 1] = str(output)
    argv[out:out] = list(flags)
    return argv


def _zig_cc_argv(
    toolchain: Toolchain,
    inputs: Sequence[pathlib.Path],
    output: pathlib.Path,
    *flags: str,
) -> tuple[str, ...]:
    return (
        str(toolchain.zig),
        "cc",
        "-target",
        toolchain.target,
        "-O2",
        *ZIG_CC_LINK_FLAGS,
        *flags,
        *map(str, inputs),
        "-o",
        str(output),
        "-lc",
    )


# The control's properties the candidate must match.


def _readelf(toolchain: Toolchain, binary: pathlib.Path, log_path: pathlib.Path, *flags: str) -> str:
    return run_checked(
        (str(toolchain.tools.readelf), *flags, str(binary)),
        cwd=binary.parent,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=log_path,
        require_empty_stderr=True,
    ).stdout


# A row of the `readelf --sections --wide` table: `[Nr] Name Type ...`.
_SECTION_ROW = re.compile(r"^[ \t]*\[[ \t]*\d+\][ \t]+(\S+)", re.MULTILINE)


def _section_names(sections: str) -> set[str]:
    """The whole section names in a `readelf --sections --wide` table. A row
    with no name, such as the null section in row 0, gives its type instead,
    and no type starts with `__llvm_prf_`."""
    return set(_SECTION_ROW.findall(sections))


def parse_elf_layout(headers: str, notes: str, sections: str) -> dict[str, object]:
    def field(label: str) -> str | None:
        # A label and its value stay on one line, as readelf prints them.
        match = re.search(rf"^[ \t]*{label}:[ \t]+(.+)$", headers, re.MULTILINE)
        return match.group(1).strip() if match else None

    segments = []
    for line in headers.splitlines():
        fields = line.split()
        if fields and fields[0] in _SEGMENT_TYPES and len(fields) >= 8:
            segments.append(
                {
                    "type": fields[0],
                    "vaddr": fields[2],
                    "memsz": fields[5],
                    # Flags sit between the memory size and the alignment.
                    "flags": " ".join(fields[6:-1]),
                }
            )
    stack = next((s for s in segments if s["type"] == "GNU_STACK"), None)
    return {
        "class": field("Class"),
        "type": field("Type"),
        "machine": field("Machine"),
        "abi": field("OS/ABI"),
        "segment_types": [s["type"] for s in segments],
        "first_load_vaddr": next((s["vaddr"] for s in segments if s["type"] == "LOAD"), None),
        "gnu_stack": {"memsz": stack["memsz"], "flags": stack["flags"]} if stack else None,
        "has_interp": any(s["type"] == "INTERP" for s in segments),
        "has_dynamic": any(s["type"] == "DYNAMIC" for s in segments),
        "has_tls": any(s["type"] == "TLS" for s in segments),
        "has_notes": bool(notes.strip()),
        "profile_sections": sorted(name for name in _section_names(sections) if name.startswith("__llvm_prf_")),
    }


def read_elf_layout(toolchain: Toolchain, binary: pathlib.Path, log_path: pathlib.Path) -> dict[str, object]:
    stem = log_path.with_suffix("")
    return parse_elf_layout(
        _readelf(toolchain, binary, stem.with_name(f"{stem.name}-headers.json"), "--file-header", "--program-headers", "--wide"),
        _readelf(toolchain, binary, stem.with_name(f"{stem.name}-notes.json"), "--notes"),
        _readelf(toolchain, binary, stem.with_name(f"{stem.name}-sections.json"), "--sections", "--wide"),
    )


def read_control_identity(
    toolchain: Toolchain,
    binary: pathlib.Path,
    log_path: pathlib.Path,
) -> dict[str, object]:
    """The control's ELF layout, as evidence fields."""
    return {"elf_layout": read_elf_layout(toolchain, binary, log_path)}


def control_identity_from_evidence(control: Mapping[str, object]) -> dict[str, object]:
    layout = control.get("elf_layout")
    if not isinstance(layout, dict):
        raise PgsoError("seed control ELF layout is invalid")
    return {"elf_layout": layout}


# The instrumented link.


def link_instrumented(
    toolchain: Toolchain,
    paths: PipelinePaths,
    control: Mapping[str, object],
    *,
    objects: Sequence[pathlib.Path] | None = None,
) -> None:
    link_objects = tuple(objects) if objects is not None else (paths.instrumented_object,)
    if not link_objects:
        raise PgsoError("instrumented link requires at least one object file")
    # clang adds this reference on Linux; without it the static link drops the
    # runtime's registration and the instrumented binary writes no profile.
    # llvm-split externalizes __llvm_prf_nm without SHF_GNU_RETAIN, so keep it
    # alive under --gc-sections when linking split shard objects.
    keep_runtime = (
        ("-u", "__llvm_profile_runtime", "-u", "__llvm_prf_nm")
        if len(link_objects) > 1
        else ("-u", "__llvm_profile_runtime")
    )
    if paths.selector == "fx":
        argv: Sequence[str] = relink_argv(
            toolchain,
            paths,
            link_objects[0],
            paths.instrumented_binary,
            flags=keep_runtime,
            inputs=(*link_objects[1:], toolchain.profile_runtime),
        )
    else:
        zig_keep = (
            ("-Wl,-u,__llvm_profile_runtime", "-Wl,-u,__llvm_prf_nm")
            if len(link_objects) > 1
            else ("-Wl,-u,__llvm_profile_runtime",)
        )
        argv = _zig_cc_argv(
            toolchain,
            (*link_objects, toolchain.profile_runtime),
            paths.instrumented_binary,
            *zig_keep,
        )
    run_checked(
        argv,
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "link-instrumented.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.instrumented_binary, "instrumented executable")
    sections = _readelf(
        toolchain,
        paths.instrumented_binary,
        paths.logs / "instrumented-sections.json",
        "--sections",
        "--wide",
    )
    names = _section_names(sections)
    required_sections = (
        (*PROFILE_SECTIONS, "__llvm_prf_names") if len(link_objects) > 1 else PROFILE_SECTIONS
    )
    missing = [section for section in required_sections if section not in names]
    if missing:
        raise PgsoError(f"instrumented executable lacks profile sections: {missing}")


# Profile use and the candidate link.


def public_api_flags(toolchain: Toolchain, paths: PipelinePaths) -> tuple[str, ...]:
    """Every symbol the seed defines stays external: `main` and Zig's weak libc."""
    public = _defined_external_symbols(
        toolchain,
        paths.bitcode,
        paths.logs / "public-api-symbols.json",
    )
    api = paths.logs / "public-api.txt"
    write_text(api, "".join(f"{name}\n" for name, _ in public), "public API list")
    return (f"-internalize-public-api-file={api}",)


def prepare_candidate_bitcode(toolchain: Toolchain, paths: PipelinePaths) -> None:
    """Give each private fx function a symbol, so the symbol order can place it."""
    if paths.selector != "fx":
        return
    named = paths.profile_use_bitcode.with_name(paths.profile_use_bitcode.name + ".named")
    made = False
    try:
        run_checked(
            ir_size_argv(toolchain, "name-functions", paths.profile_use_bitcode, named),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "name-functions.json",
            require_empty_stderr=True,
        )
        made = True
        _require_nonempty_file(named, "named-function bitcode")
        move_file(named, paths.profile_use_bitcode, "profile-use bitcode")
    except BaseException as error:
        # Also on Ctrl+C: no named-function bitcode is left behind.
        remove_left_file(named, "named-function bitcode", error, made=made)
        raise


def candidate_object_flags(paths: PipelinePaths) -> tuple[str, ...]:
    # lld orders whole sections and folds safe duplicates, so each fx function
    # and data object gets its own section with an address-significance table.
    return ("-function-sections", "-data-sections", "--addrsig") if paths.selector == "fx" else ()


def parse_function_symbols(text: str) -> dict[str, tuple[str, int, int]]:
    """{name: (section index, value, size)} for the defined functions `readelf --symbols` lists."""
    functions: dict[str, tuple[str, int, int]] = {}
    for line in text.splitlines():
        # Num: Value Size Type Bind Vis Ndx Name. Zig names can contain spaces.
        fields = line.split(maxsplit=7)
        if len(fields) < 8 or not fields[0].endswith(":") or fields[3] != "FUNC":
            continue
        if fields[6] in ("UND", "ABS"):
            continue
        key = (fields[6], int(fields[1], 16), int(fields[2]))
        if functions.get(fields[7], key) != key:
            raise PgsoError(f"ambiguous candidate text symbol: {fields[7]}")
        functions[fields[7]] = key
    return functions


def order_symbols(
    order_text: str,
    functions: Mapping[str, tuple[str, int, int]],
) -> tuple[list[str], dict[str, object], set[tuple[str, int]]]:
    """The profile order as candidate symbols, one per function body."""
    names = [line.strip() for line in order_text.splitlines() if line.strip() and not line.startswith("#")]
    ordered: list[str] = []
    seen: set[tuple[str, int]] = set()
    unmapped = 0
    for name in names:
        location = functions.get(name)
        if location is None:
            unmapped += 1
            continue
        if location[:2] not in seen:
            ordered.append(name)
            seen.add(location[:2])
    return ordered, {"profile_functions": len(names), "unmapped_profile_functions": unmapped}, seen


def append_outlined_helpers(
    ordered: Sequence[str],
    functions: Mapping[str, tuple[str, int, int]],
    profile_use_ir: pathlib.Path,
    seen: set[tuple[str, int]],
) -> tuple[list[str], dict[str, int]]:
    """Add each IR-outlined helper after the earliest ordered function that calls it."""
    helpers = {name for name in functions if _OUTLINED_IR_HELPER.fullmatch(name)}
    calls: dict[str, list[str]] = {}
    current = None
    for line in text_lines(profile_use_ir, "profile-use IR"):
        if line.startswith("define "):
            name = parse_llvm_function_name(line)
            current = name if name in functions else None
            continue
        if line.rstrip("\n") == "}":
            current = None
            continue
        if current is None:
            continue
        for helper in _OUTLINED_IR_CALL.findall(line):
            if helper in helpers:
                targets = calls.setdefault(current, [])
                if helper not in targets:
                    targets.append(helper)
    ranks: dict[str, int] = {}
    for rank, symbol in enumerate(ordered):
        pending = [symbol]
        while pending:
            for helper in calls.get(pending.pop(), ()):
                if helper not in ranks or rank < ranks[helper]:
                    ranks[helper] = rank
                    pending.append(helper)
    result = list(ordered)
    for helper in sorted(helpers, key=lambda name: (ranks.get(name, len(ordered)), name)):
        if functions[helper][:2] not in seen:
            result.append(helper)
            seen.add(functions[helper][:2])
    return result, {"outlined_helpers": len(helpers), "ranked_helpers": len(ranks)}


def removed_sections(linker_stdout: str, obj: pathlib.Path) -> set[str]:
    """The sections of `obj` that `--print-gc-sections` reports removed."""
    removed: set[str] = set()
    for line in linker_stdout.splitlines():
        match = _GC_REMOVED.fullmatch(line.strip())
        if match is None:
            raise PgsoError(f"unexpected linker output: {line}")
        if pathlib.Path(match[1]) == obj:
            section = match[2]
            removed.add(section)
            unescaped = section.replace('\\"', '"').replace("\\\\", "\\")
            if unescaped != section:
                removed.add(unescaped)
    return removed


def map_addresses(link_map: str, names: Sequence[str]) -> dict[str, int]:
    """The output address of each of `names` that the lld map lists."""
    needed = set(names)
    found: dict[str, int] = {}
    for line in link_map.splitlines():
        # VMA LMA Size Align Symbol; the symbol may contain spaces.
        fields = line.split(maxsplit=4)
        if len(fields) != 5:
            continue
        try:
            address = int(fields[0], 16)
        except ValueError:
            continue
        name = fields[4].strip()
        if name in needed and name not in found:
            found[name] = address
    return found


# An lld map line for a function section of `obj` that has no symbol: the
# assembler names a private function's section `.text..L<name>`, with a
# `.hot.` or `.unlikely.` prefix when the profile set one.
def unnamed_function_sections(link_map: str, obj: pathlib.Path) -> list[str]:
    """The function sections of `obj` in the lld map that have no symbol to order."""
    marker = f"{obj}:("
    unnamed = []
    for line in link_map.splitlines():
        start = line.find(marker)
        if start < 0:
            continue
        section = line[start + len(marker):].rstrip().removesuffix(")")
        if re.fullmatch(r"\.text(?:\.[a-z]+)?\.\.L.*", section):
            unnamed.append(section)
    return unnamed


_CRT1_ADDRSIG_WARNING = re.compile(
    r".*warning: .*/crt1\.o: --icf=safe conservatively ignores SHT_LLVM_ADDRSIG \[index \d+\] with sh_link=0.*"
)
# With `-z noseparate-code`, lld advances the file offset across `.tbss` to
# satisfy its alignment (16 bytes for `fx`), while TLS `SHT_NOBITS` does not
# advance the next non-TLS section's virtual address. When `.got` starts the
# RELRO `PT_LOAD` with a smaller alignment (8 bytes), its offset modulo
# `max-page-size` can fall below the post-`.tbss` offset and wrap by a full
# page (64 KiB on AArch64, 4 KiB on x86_64). Aligning `.got` to at least
# `.tbss`'s alignment avoids the wrap without altering `.text`, segment flags,
# RELRO, or `max-page-size`. In lld, `ALIGNOF(.tbss)` evaluates to 0 when
# `.tbss` is absent.
_GOT_ALIGN_SCRIPT = "OVERWRITE_SECTIONS { .got : ALIGN(MAX(8, ALIGNOF(.tbss))) { *(.got) } }\n"


def check_candidate_link_stderr(stderr: str) -> None:
    """Allow only lld's expected crt1.o SHT_LLVM_ADDRSIG warning under --icf=safe."""
    unexpected = [
        line.strip()
        for line in stderr.splitlines()
        if line.strip() and _CRT1_ADDRSIG_WARNING.fullmatch(line.strip()) is None
    ]
    if unexpected:
        raise PgsoError(f"unexpected candidate linker stderr: {unexpected[0]}")


def check_applied_order(
    ordered: Sequence[str],
    found: Mapping[str, int],
    removed: set[str],
) -> list[str]:
    """The ordered symbols the linker removed, after checking it applied the order."""
    missing = [name for name in ordered if name not in found]
    unexplained = [
        name for name in missing
        if not any(section.endswith("." + name) for section in removed)
    ]
    if unexplained:
        raise PgsoError(f"ordered symbols absent from the link map and not removed: {unexplained[:5]}")
    # Safe ICF folds identical functions onto the earliest ordered copy, so a
    # later ordered name can reuse an address placed earlier. The first
    # occurrence of each distinct address must still strictly rise.
    locations: list[int] = []
    seen: set[int] = set()
    for name in ordered:
        if name not in found:
            continue
        address = found[name]
        if address not in seen:
            locations.append(address)
            seen.add(address)
    if not locations or locations != sorted(locations):
        raise PgsoError("linker did not apply the profile function order")
    return missing


def link_order_text(paths: PipelinePaths, profile_order: pathlib.Path) -> str:
    """The startup functions in first-use order, then the profile order.

    The startup exemption removed the cold startup functions' records, so the
    profile order leaves them out.
    """
    _require_nonempty_file(paths.startup_order, "startup function order")
    return read_text(paths.startup_order, "startup function order") + read_text(profile_order, "candidate profile order")


def _link_ordered_candidate(toolchain: Toolchain, paths: PipelinePaths) -> None:
    order_path = paths.logs / "candidate-profile.order"
    run_checked(
        (str(toolchain.llvm_profdata), "order", str(paths.merged_profile), "-o", str(order_path)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "candidate-profile-order.json",
        require_empty_stderr=True,
    )
    symbols = run_checked(
        (str(toolchain.tools.readelf), "--symbols", "--wide", str(paths.profile_use_object)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "candidate-object-symbols.json",
        require_empty_stderr=True,
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if symbols.stdout_truncated:
        raise PgsoError("candidate object symbols exceeded the capture limit")
    functions = parse_function_symbols(symbols.stdout)
    ordered, mapping, seen = order_symbols(link_order_text(paths, order_path), functions)
    ordered, helpers = append_outlined_helpers(ordered, functions, paths.profile_use_ir, seen)
    order_file = paths.logs / "candidate-order.txt"
    write_text(order_file, "".join(f"{name}\n" for name in ordered), "candidate order")
    align_script = paths.logs / "candidate-got-align.ld"
    write_text(align_script, _GOT_ALIGN_SCRIPT, "candidate GOT alignment script")

    link_map = paths.logs / "candidate-link.map"
    argv = relink_argv(
        toolchain,
        paths,
        paths.profile_use_object,
        paths.candidate_binary,
        flags=(
            f"--symbol-ordering-file={order_file}",
            "--icf=safe",
            f"--script={align_script}",
            f"-Map={link_map}",
            # lld warns about every ordered symbol it removed; the map check
            # below accounts for each one instead.
            "--no-warn-symbol-ordering",
            "--print-gc-sections",
        ),
    )
    result = run_checked(
        argv,
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "link-candidate.json",
        require_empty_stderr=False,
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if result.stderr_truncated:
        raise PgsoError("candidate linker stderr exceeded the capture limit")
    check_candidate_link_stderr(result.stderr)
    if result.stdout_truncated:
        raise PgsoError("candidate linker output exceeded the capture limit")
    removed = removed_sections(result.stdout, paths.profile_use_object)
    map_text = read_text(link_map, "candidate link map", errors="replace")
    unnamed = unnamed_function_sections(map_text, paths.profile_use_object)
    if unnamed:
        raise PgsoError(
            f"{len(unnamed)} candidate function sections have no symbol, so the link order "
            f"cannot place them: {unnamed[:3]}"
        )
    found = map_addresses(map_text, ordered)
    linker_removed = check_applied_order(ordered, found, removed)
    layout = {
        "linker": "ld.lld",
        **mapping,
        **helpers,
        "ordered_symbols": len(ordered),
        "ordered_in_map": len(ordered) - len(linker_removed),
        "linker_removed_symbols": linker_removed,
        "removed_sections": len(removed),
        "order_sha256": read_sha256(order_file, "candidate order"),
        "link_map_sha256": read_sha256(link_map, "candidate link map"),
    }
    write_text(paths.logs / "candidate-layout.json", json.dumps(layout, indent=2, sort_keys=True) + "\n", "candidate layout")


def candidate_link_accepts_branch_addends(paths: PipelinePaths) -> bool:
    """ELF relocations carry their own addend, so both Linux links accept a
    branch to `symbol+offset`."""
    return True


def link_candidate_binary(toolchain: Toolchain, paths: PipelinePaths) -> None:
    """Link the candidate from `paths.profile_use_object`; both links strip with `-s`."""
    if paths.selector == "fx":
        _link_ordered_candidate(toolchain, paths)
    else:
        run_checked(
            _zig_cc_argv(toolchain, (paths.profile_use_object,), paths.candidate_binary, "-s"),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "link-candidate.json",
            require_empty_stderr=True,
        )
    _require_nonempty_file(paths.candidate_binary, "candidate executable")


def inspect_candidate(
    toolchain: Toolchain,
    paths: PipelinePaths,
    control: Mapping[str, object],
) -> CandidateMetadata:
    """The candidate's ELF layout, checked against the control's."""
    layout = read_elf_layout(toolchain, paths.candidate_binary, paths.logs / "candidate-elf.json")
    expected = control["elf_layout"]
    if not isinstance(expected, dict):
        raise PgsoError("control ELF layout is invalid")
    if layout["profile_sections"]:
        raise PgsoError("candidate retains an LLVM profile section")
    differences = {
        key: (expected.get(key), layout.get(key))
        for key in sorted(set(expected) | set(layout))
        if expected.get(key) != layout.get(key)
    }
    if differences:
        raise PgsoError(f"candidate ELF layout differs from the control: {differences}")
    return CandidateMetadata(layout=layout)


def candidate_evidence(metadata: CandidateMetadata) -> dict[str, object]:
    return {"elf_layout": metadata.layout}


@dataclasses.dataclass(frozen=True)
class Platform:
    """One Linux architecture, with the names scripts/pgso/platforms.py lists."""

    TARGET: str
    DISPLAY_NAME: str
    HOST_ARCH: str
    # The architecture of LLVM's release build of the profile runtime.
    PROFILE_RUNTIME_TRIPLE: str
    SIZE_CEILING_MIB: float
    # `llc` flags for every candidate object on this architecture.
    CODEGEN_FLAGS: tuple[str, ...] = ()

    LIBLLVM_NAME: ClassVar[str] = LIBLLVM_NAME
    CONTROL_BUILD_FLAGS: ClassVar[tuple[str, ...]] = CONTROL_BUILD_FLAGS
    STARTUP_SCENARIOS: ClassVar[tuple[str, ...]] = STARTUP_SCENARIOS
    STARTUP_EXCLUDE_SCENARIOS: ClassVar[tuple[str, ...]] = STARTUP_SCENARIOS
    ZIG_CC_LINK_FLAGS: ClassVar[tuple[str, ...]] = ZIG_CC_LINK_FLAGS

    os_versions = staticmethod(os_versions)
    record_control_build = staticmethod(record_control_build)
    external_control_strip_argv = staticmethod(external_control_strip_argv)
    read_control_identity = staticmethod(read_control_identity)
    control_identity_from_evidence = staticmethod(control_identity_from_evidence)
    link_instrumented = staticmethod(link_instrumented)
    public_api_flags = staticmethod(public_api_flags)
    prepare_candidate_bitcode = staticmethod(prepare_candidate_bitcode)
    candidate_link_accepts_branch_addends = staticmethod(candidate_link_accepts_branch_addends)
    link_candidate_binary = staticmethod(link_candidate_binary)
    inspect_candidate = staticmethod(inspect_candidate)
    candidate_evidence = staticmethod(candidate_evidence)

    def check_host(self) -> str:
        return check_host(self.HOST_ARCH)

    def candidate_object_flags(self, paths: PipelinePaths) -> tuple[str, ...]:
        return (*self.CODEGEN_FLAGS, *candidate_object_flags(paths))

    def discover_tools(
        self, zig_path: pathlib.Path, clang: pathlib.Path
    ) -> tuple[Tools, pathlib.Path]:
        return discover_tools(zig_path, clang, self.PROFILE_RUNTIME_TRIPLE)


ARM64 = Platform(
    TARGET="aarch64-linux",
    DISPLAY_NAME="Linux arm64",
    HOST_ARCH="aarch64",
    PROFILE_RUNTIME_TRIPLE="aarch64-unknown-linux-gnu",
    # Linux arm64 candidates have measured up to 8.553 MiB, so the 0.250 MiB preferred headroom
    # needs a ceiling of at least 8.803 MiB.
    SIZE_CEILING_MIB=9.000,
)
X86_64 = Platform(
    TARGET="x86_64-linux",
    DISPLAY_NAME="Linux x86_64",
    HOST_ARCH="x86_64",
    PROFILE_RUNTIME_TRIPLE="x86_64-unknown-linux-gnu",
    # x86_64 code is larger: candidates have measured 7.654 to 11.010 MiB. The
    # 0.250 MiB preferred headroom needs a ceiling of at least 11.260 MiB.
    SIZE_CEILING_MIB=11.500,
    # LLVM runs the machine outliner by default only on AArch64, where it
    # outlines the functions compiled for size. On x86_64, outline only code
    # the profile marks cold: code without profile data counts as hot, and the
    # startup functions are `nooutline`.
    CODEGEN_FLAGS=("-enable-machine-outliner=conservative-pgo",),
)
