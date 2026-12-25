"""Profile-guided size optimization of the libfx Node addon.

The addon keeps every Zig ReleaseSafe check. Like the fx candidate
(scripts/pgso/pipeline.py), it starts from the module Zig generates before
LLVM's passes, trains an instrumented build on the addon's own workloads, and
compiles the functions that the profile finds cold for size.

  python3 -m scripts.pgso.addon build --llvm-bin <dir> --output-dir <dir> [--target-flags <flags>]
  python3 -m scripts.pgso.addon measure --control <addon> --candidate <addon> --output-dir <dir>

`build` writes the ReleaseSafe control and the candidate. It trains on the
host, so it builds for the platform it runs on: a profile from another target
matches that target's code only in part, and the spike that chose these
settings measured such candidates both larger and slower.
"""

from __future__ import annotations

import argparse
import contextlib
import dataclasses
import gzip
import json
import os
import pathlib
import platform
import re
import shlex
import statistics
import struct
import sys
from collections.abc import Mapping, Sequence

from scripts.pgso import linux, macos
from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    copy_file,
    make_folder,
    move_file,
    path_error,
    present,
    raw_profiles,
    raw_profiles_under,
    read_bytes,
    read_sha256,
    read_start,
    remove_file,
    remove_left_file,
    resolved,
    write_text_replacing,
)
from scripts.pgso.pipeline import GENERATION_FLAGS, USE_FLAGS, verify_release_safe_ir
# The fx candidate's gate reads its p50 and p95 the same way (scripts/pgso/README.md).
from scripts.pgso.qualify import percentile
from scripts import zig_verbose
from scripts.zig_imports import display
from scripts.pgso.repository_copy import repository_copy
from scripts.pgso.runner import (
    LARGE_OUTPUT_CHARS,
    PipelineCancelled,
    cancellation_guard,
    emit_progress,
    error_with_notes,
    hermetic_environment,
    run_checked,
)
from scripts.pgso.toolchain import llvm_profile_runtime, require_llvm_version


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
# Where the SDK tests and libfx benchmarks load the addon, relative to the
# repository. Training and measuring place an addon there only in a copy of
# the repository (scripts/pgso/repository_copy.py), never in the repository.
ADDON_IN_REPOSITORY = "zig-out/lib/libfx.node"
# The build outputs a copy links to the repository's, such as fx-core.wasm.
LINKED_OUTPUTS = ("zig-out",)
ADDON_ROOT_SOURCE = "src/napi_core_main.zig"
ZIG_BUILD_TIMEOUT_S = 1800
LLVM_STEP_TIMEOUT_S = 900
SCENARIO_TIMEOUT_S = 600
LLVM_TOOLS = ("opt", "llc", "llvm-profdata", "llvm-dis", "llvm-nm", "llvm-objdump", "clang")


@dataclasses.dataclass(frozen=True)
class Scenario:
    name: str
    argv: tuple[str, ...]
    env: tuple[tuple[str, str], ...] = ()


# The workloads whose hot code keeps its speed: the native SDK lane, the
# native integrations CI runs after it, and the libfx benchmarks.
TRAINING = (
    Scenario("napi-lane", ("node", "sdk/tests/test-node-napi.mjs")),
    Scenario("minimal-api", ("node", "sdk/tests/test-minimal-api.mjs")),
    Scenario("host-tools", ("node", "sdk/tests/test-host-tools.mjs", "native")),
    Scenario("hooks", ("node", "sdk/tests/test-hooks.mjs", "native")),
    Scenario("steering", ("node", "sdk/tests/test-agent-steering.mjs", "native"), (("LIBFX_TEST_HOOKS", "1"),)),
    Scenario("tool-cancel", ("node", "sdk/tests/test-host-tool-cancel.mjs", "native")),
    Scenario("mcp-stdio", ("node", "sdk/tests/test-mcp-adapter.mjs", "stdio", "native")),
    Scenario("skills-disk", ("node", "sdk/tests/test-skills-adapter.mjs", "disk", "native")),
    Scenario(
        "bench-runtime",
        ("node", "benchmarks/libfx/bench-runtime.mjs", "--backend", "native", "--warm-samples", "100", "--stream-samples", "10"),
    ),
    Scenario("bench-capacity", ("node", "--expose-gc", "benchmarks/libfx/bench-capacity.mjs", "--backend", "native", "--count", "25")),
)

# The size passes of ir_size.py that apply to a library: zero-fill-globals
# needs a `main` to store its bytes from, and the addon has none.
SIZE_PASSES: tuple[str, ...] = ("sparse-constants", "overlay-constants", "compact-error-names", "cold-memops")
# The candidate's code generation; the control keeps Zig's. LLVM runs the
# machine outliner on size-compiled AArch64 code by default. On the addon it
# cost up to 10% speed and moved frame-record setups out of the
# functions that crash reports and profilers walk (scripts/pgso/README.md).
CODEGEN_FLAGS: tuple[str, ...] = ("-enable-machine-outliner=never",)

SPEED_LIMIT_RATIO = 1.10
# Many short alternating blocks, as the fx startup gate uses, so a slow moment
# of a shared runner lands on both addons instead of one addon's tail.
MEASURE_ROUNDS = 40
# Each round's p95 has five samples above it, so one slow sample does not set
# it; with 30, the p95 is the second slowest sample.
WARM_SAMPLES = 100
STREAM_SAMPLES = 100
CAPACITY_AGENTS = 25


# Paths.


@dataclasses.dataclass(frozen=True)
class AddonPaths:
    root: pathlib.Path

    @property
    def logs(self) -> pathlib.Path:
        return self.root / "logs"

    @property
    def zig_cache(self) -> pathlib.Path:
        return self.root / "zig-cache"

    @property
    def control(self) -> pathlib.Path:
        return self.root / "control" / "libfx.node"

    @property
    def bitcode(self) -> pathlib.Path:
        return self.root / "addon.bc"

    @property
    def instrumented(self) -> pathlib.Path:
        return self.root / "instrumented" / "libfx.node"

    @property
    def raw_profiles(self) -> pathlib.Path:
        return self.root / "raw-profiles"

    @property
    def profile(self) -> pathlib.Path:
        return self.root / "profile.profdata"

    @property
    def candidate(self) -> pathlib.Path:
        return self.root / "candidate" / "libfx.node"

    @property
    def home(self) -> pathlib.Path:
        return self.root / "home"

    @property
    def manifest(self) -> pathlib.Path:
        return self.root / "manifest.json"


@dataclasses.dataclass(frozen=True)
class Tools:
    zig: str
    llvm_bin: pathlib.Path
    libllvm: pathlib.Path

    def llvm(self, name: str) -> pathlib.Path:
        return self.llvm_bin / name

    @classmethod
    def discover(cls, zig: str, llvm_bin: str) -> Tools:
        # os.access() says False for a tool in a folder without search
        # permission too; a tool that is there and cannot be checked is an
        # error that names it, not a missing one; and a tool must be a file,
        # as Toolchain.discover asks, not a folder with a tool's name
        # (`checked_is_file`).
        root = resolved(pathlib.Path(llvm_bin).expanduser(), "LLVM bin folder")
        for name in LLVM_TOOLS:
            tool = root / name
            try:
                usable = checked_is_file(tool) and os.access(tool, os.X_OK)
            except OSError as error:
                raise PgsoError(f"could not read LLVM tool: {path_error(tool, error)}") from error
            if not usable:
                raise PgsoError(f"missing LLVM tool: {tool}")
        libllvm = root.parent / "lib" / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")
        try:
            found = checked_is_file(libllvm)
        except OSError as error:
            raise PgsoError(f"could not read LLVM C library: {path_error(libllvm, error)}") from error
        if not found:
            raise PgsoError(f"missing LLVM C library: {libllvm}")
        return cls(zig=zig, llvm_bin=root, libllvm=libllvm)


# Zig's compile and link of the addon.


def addon_compile_argv(build_output: str) -> list[str]:
    """The addon compile that `zig build libfx-napi --verbose` printed, without
    its build-runner pipe."""
    compiles = [
        command
        for command in zig_verbose.commands(build_output)
        if " build-lib " in command and f"-Mroot={ADDON_ROOT_SOURCE}" in command
    ]
    if len(compiles) != 1:
        raise PgsoError(f"zig build libfx-napi must print one addon compile, found {len(compiles)}")
    argv = [item for item in shlex.split(compiles[0]) if item != "--listen=-"]
    modes = {item for item in argv if item.startswith("-O")}
    if modes != {"-Osafe"}:
        raise PgsoError(f"the addon must compile ReleaseSafe, not {sorted(modes)}")
    return argv


def bitcode_argv(compile_argv: Sequence[str], bitcode: pathlib.Path) -> list[str]:
    """The addon compile, changed to write only the module Zig generated, before LLVM's passes."""
    return [*compile_argv, "-fno-emit-bin", f"--verbose-llvm-bc={bitcode}"]


def link_argv(
    compile_argv: Sequence[str],
    obj: pathlib.Path,
    output: pathlib.Path,
    *,
    inputs: Sequence[pathlib.Path] = (),
    flags: Sequence[str] = (),
) -> list[str]:
    """The addon compile with `obj` in place of its Zig modules: Zig links it
    with the control's linker, options, libc, and compiler runtime."""
    argv: list[str] = []
    skip_value = False
    for item in compile_argv:
        if skip_value:
            skip_value = False
        elif item == "--dep":
            skip_value = True
        elif not item.startswith("-M"):
            argv.append(item)
    return [*argv, *flags, str(obj), *map(str, inputs), f"-femit-bin={output}"]


def zig_build_argv(tools: Tools, paths: AddonPaths, target_flags: Sequence[str], update_channel: str) -> list[str]:
    return [
        tools.zig, "build", "libfx-napi", "-Dnapi-surface=core", *target_flags,
        f"-Dupdate-channel={update_channel}",
        # A fresh cache, so the build always runs and prints the addon compile.
        "--prefix", str(paths.root / "control-prefix"), "--cache-dir", str(paths.zig_cache), "--verbose",
    ]


def parse_target_flags(text: str) -> list[str]:
    try:
        flags = shlex.split(text)
    except ValueError as error:
        raise PgsoError(f"--target-flags is not a list of shell words: {error}") from error
    for flag in flags:
        if not flag.startswith(("-Dtarget=", "-Dcpu=")):
            raise PgsoError(f"--target-flags takes only -Dtarget= and -Dcpu=, not {flag}")
    return flags


# Inspecting a built addon.


def section_sizes(objdump_output: str) -> dict[str, int]:
    """{section name: size} from `llvm-objdump --section-headers`."""
    sizes: dict[str, int] = {}
    for line in objdump_output.splitlines():
        fields = line.split()
        # Index, name, size, address, and an optional type; ELF's null section has no name.
        if len(fields) >= 4 and fields[0].isdigit():
            sizes[fields[1]] = sizes.get(fields[1], 0) + int(fields[2], 16)
    return sizes


def text_section_size(sections: Mapping[str, int]) -> int:
    return sections.get(".text", sections.get("__text", 0))


AARCH64_FRAME_RECORD_MASK = 0xFFC003FF
AARCH64_FRAME_RECORD_SETUP = 0x910003FD  # add x29, sp, #imm
X86_64_FRAME_RECORD_SETUP = b"\x55\x48\x89\xe5"  # push rbp; mov rbp, rsp


def is_arm64(data: bytes) -> bool:
    if data[:4] == b"\x7fELF":
        return struct.unpack_from("<H", data, 0x12)[0] == 0xB7
    return struct.unpack_from("<I", data, 4)[0] == 0x0100000C


def outlines_helpers(control: bytes) -> bool:
    """Whether outline-helpers runs. On x86-64 the calls to the helpers made the
    1000 x 1 B stream up to 12% slower than the control (scripts/pgso/README.md)."""
    return is_arm64(control)


def frame_record_setups(data: bytes) -> int:
    """The count sdk/tests/test-package-size.mjs checks: functions that point the frame pointer at their frame record."""
    if is_arm64(data):
        words = struct.iter_unpack("<I", data[: len(data) - len(data) % 4])
        return sum(1 for (word,) in words if word & AARCH64_FRAME_RECORD_MASK == AARCH64_FRAME_RECORD_SETUP)
    return data.count(X86_64_FRAME_RECORD_SETUP)


def exported_symbols(nm_output: str) -> list[str]:
    return sorted(line.split()[-1] for line in nm_output.splitlines() if line.strip())


# Matches sdk/tests/test-package-size.mjs: an addon built with frame pointers
# sets up thousands of frame records, while one compiled without them sets up
# only a few hundred. Checking this floor instead of the control's exact count
# lets ICF, function merging, and outlining remove duplicate functions without
# rejecting a valid candidate.
MIN_FRAME_RECORDS = 1000


def candidate_problems(control: Mapping[str, object], candidate: Mapping[str, object]) -> list[str]:
    """What makes the candidate unlike the control in a way the host can see."""
    problems = []
    if candidate["exports"] != control["exports"]:
        problems.append(f"exports differ: {control['exports']} != {candidate['exports']}")
    for key in ("profile_sections", "unwind_sections"):
        if candidate[key]:
            problems.append(f"candidate has {key}: {candidate[key]}")
    frames = candidate["frame_records"]
    if not isinstance(frames, int) or isinstance(frames, bool) or frames < MIN_FRAME_RECORDS:
        problems.append(
            f"candidate sets up {frames} frame records, minimum is {MIN_FRAME_RECORDS} "
            f"(control {control['frame_records']})"
        )
    return problems


def describe_addon(tools: Tools, path: pathlib.Path, logs: pathlib.Path, label: str) -> dict[str, object]:
    data = read_bytes(path, f"{label} addon")
    objdump = run_checked(
        (tools.llvm("llvm-objdump"), "--section-headers", path),
        cwd=REPO_ROOT, env=os.environ.copy(), timeout_s=120,
        log_path=logs / f"{label}-sections.json", require_empty_stderr=True,
    )
    sections = section_sizes(objdump.stdout)
    macho = data[:4] != b"\x7fELF"
    nm = run_checked(
        (tools.llvm("llvm-nm"), "--extern-only" if macho else "--dynamic", "--defined-only", "--format=just-symbols", path),
        cwd=REPO_ROOT, env=os.environ.copy(), timeout_s=120,
        log_path=logs / f"{label}-exports.json", require_empty_stderr=True,
    )
    return {
        "sha256": read_sha256(path, f"{label} addon"),
        "file_bytes": len(data),
        "gzip9_bytes": len(gzip.compress(data, 9)),
        "text_bytes": text_section_size(sections),
        "exports": exported_symbols(nm.stdout),
        "frame_records": frame_record_setups(data),
        "profile_sections": sorted(name for name in sections if name.startswith("__llvm_prf_")),
        "unwind_sections": sorted(name for name in sections if name in (".eh_frame", "__eh_frame", "__unwind_info")),
    }


# Building.


def _run(tools: Tools, argv: Sequence[object], paths: AddonPaths, name: str, *, timeout_s: float = LLVM_STEP_TIMEOUT_S):
    return run_checked(
        tuple(map(str, argv)), cwd=REPO_ROOT, env=os.environ.copy(), timeout_s=timeout_s,
        log_path=paths.logs / f"{name}.json", require_empty_stderr=True,
    )


def check_llvm_version(tools: Tools) -> None:
    """The same exact version check the fx candidate's tools pass (scripts/pgso/toolchain.py)."""
    require_llvm_version(tools.llvm("opt"), "opt")


def build_control(tools: Tools, paths: AddonPaths, target_flags: Sequence[str], update_channel: str) -> list[str]:
    """Build the ReleaseSafe addon as publish-libfx.yml does, and return its compile."""
    result = run_checked(
        zig_build_argv(tools, paths, target_flags, update_channel), cwd=REPO_ROOT,
        # The compile that `addon_compile_argv` reads comes without color.
        env=zig_verbose.without_color(os.environ),
        timeout_s=ZIG_BUILD_TIMEOUT_S, log_path=paths.logs / "build-control.json",
    )
    if result.stdout_truncated or result.stderr_truncated:
        raise PgsoError("zig build output was truncated before the addon compile")
    compile_argv = addon_compile_argv(result.stdout + "\n" + result.stderr)
    make_folder(paths.control.parent, "control addon folder")
    copy_file(paths.root / "control-prefix" / "lib" / "libfx.node", paths.control, "control addon", "control addon copy")
    return compile_argv


def emit_bitcode(tools: Tools, paths: AddonPaths, compile_argv: Sequence[str], outline_helpers: bool) -> None:
    unoptimized = paths.root / "addon-unoptimized.bc"
    made = False
    try:
        run_checked(
            bitcode_argv(compile_argv, unoptimized), cwd=REPO_ROOT, env=os.environ.copy(),
            timeout_s=ZIG_BUILD_TIMEOUT_S, log_path=paths.logs / "emit-bitcode.json",
        )
        made = True
        if read_start(unoptimized, 4, "unoptimized addon bitcode") != b"BC\xc0\xde":
            raise PgsoError("Zig did not write the addon bitcode")
        if not outline_helpers:
            move_file(unoptimized, paths.bitcode, "addon bitcode")
            return
        # The same helpers the fx candidate keeps out of line (ir_size.py outline-helpers).
        _ir_size(tools, paths, "outline-helpers", unoptimized, paths.bitcode)
    except BaseException as error:
        # Also on Ctrl+C: no unoptimized addon bitcode is left behind.
        remove_left_file(unoptimized, "unoptimized addon bitcode", error, made=made)
        raise
    remove_file(unoptimized, "unoptimized addon bitcode")


def _ir_size(tools: Tools, paths: AddonPaths, command: str, source: pathlib.Path, output: pathlib.Path) -> str:
    return _run(
        tools, (sys.executable, REPO_ROOT / "scripts" / "pgso" / "ir_size.py", "--libllvm", tools.libllvm, command, source, output),
        paths, command,
    ).stdout


def compile_object(tools: Tools, paths: AddonPaths, source: pathlib.Path, obj: pathlib.Path, flags: Sequence[str], name: str) -> None:
    _run(tools, (tools.llvm("llc"), "-filetype=obj", "-O=2", "-relocation-model=pic", *flags, source, "-o", obj), paths, name)


LINUX_PROFILE_RUNTIME_TRIPLES = {target.HOST_ARCH: target.PROFILE_RUNTIME_TRIPLE for target in (linux.ARM64, linux.X86_64)}


def profile_runtime(tools: Tools) -> pathlib.Path:
    """LLVM's profile runtime for this host, the only platform an instrumented addon runs on."""
    if sys.platform == "darwin":
        relative = macos.PROFILE_RUNTIME
    elif platform.machine() in LINUX_PROFILE_RUNTIME_TRIPLES:
        relative = linux.profile_runtime_path(LINUX_PROFILE_RUNTIME_TRIPLES[platform.machine()])
    else:
        raise PgsoError(f"no LLVM profile runtime for {sys.platform} {platform.machine()}")
    return llvm_profile_runtime(tools.llvm("clang"), relative)


# Each process keeps its counts in its own file as it runs, as for the fx
# candidate. A process that wrote them at exit while one of the addon's
# threads still ran would crash, which
# sdk/tests/test-native-core-worker-termination.mjs does.
RAW_PROFILE_NAME = "%m-%p-%c.profraw"


def darwin_link_facts(verbose_link_output: str) -> tuple[str, pathlib.Path]:
    """The minimum macOS version and the compiler runtime of the Mach-O link
    that `--verbose-link` printed."""
    links = [line[line.index("zig ld "):] for line in verbose_link_output.splitlines() if "zig ld " in line]
    if len(links) != 1:
        raise PgsoError(f"the Zig link must print one zig ld line, found {len(links)}")
    argv = shlex.split(links[0])
    try:
        at = argv.index("-platform_version")
        platform_name, minimum = argv[at + 1], argv[at + 2]
    except (ValueError, IndexError):
        raise PgsoError("the Zig link names no platform version") from None
    runtimes = [item for item in argv if pathlib.Path(item).name == "libcompiler_rt.a"]
    if platform_name != "macos" or len(runtimes) != 1:
        raise PgsoError(f"unexpected Zig Mach-O link: {links[0][:200]}")
    return minimum, pathlib.Path(runtimes[0])


def link_instrumented_darwin(tools: Tools, paths: AddonPaths, compile_argv: Sequence[str], obj: pathlib.Path, runtime: pathlib.Path) -> None:
    """Zig's Mach-O linker resolves each profile record's relative reference
    to its counters wrongly, so this links with Apple's linker, as the fx
    candidate's macOS build does, with its profile sections on 16 KiB
    boundaries, which are page boundaries on Apple silicon and Intel Macs."""
    probe_output = paths.root / "zig-link-probe" / "libfx.node"
    make_folder(probe_output.parent, "zig link probe folder")
    probe = run_checked(
        link_argv(compile_argv, obj, probe_output, flags=("--verbose-link",)),
        cwd=REPO_ROOT, env=os.environ.copy(), timeout_s=LLVM_STEP_TIMEOUT_S, log_path=paths.logs / "zig-link-probe.json",
    )
    minimum, compiler_runtime = darwin_link_facts(probe.stdout + "\n" + probe.stderr)
    sdk = _run(tools, ("xcrun", "--show-sdk-path"), paths, "macos-sdk").stdout.strip()
    _run(
        tools,
        (
            tools.llvm("clang"), "-target", f"{platform.machine()}-apple-macos{minimum}", "-isysroot", sdk,
            # Node resolves the addon's Node-API imports when it loads it; Apple's
            # linker warns that chained fixups may not resolve them that way.
            "-dynamiclib", "-Wl,-undefined,dynamic_lookup", "-Wl,-no_fixup_chains", *macos.PROFILE_SECTION_ALIGNMENTS,
            obj, runtime, compiler_runtime, "-o", paths.instrumented, "-lc",
        ),
        paths, "link-instrumented",
    )


def build_instrumented(tools: Tools, paths: AddonPaths, compile_argv: Sequence[str]) -> None:
    instrumented_bitcode = paths.root / "instrumented.bc"
    instrumented_object = paths.root / "instrumented.o"
    default_profile = paths.raw_profiles / f"default-{RAW_PROFILE_NAME}"
    _run(tools, (tools.llvm("opt"), *GENERATION_FLAGS, f"-profile-file={default_profile}", paths.bitcode, "-o", instrumented_bitcode), paths, "instrument")
    compile_object(tools, paths, instrumented_bitcode, instrumented_object, (), "instrumented-object")
    make_folder(paths.instrumented.parent, "instrumented addon folder")
    runtime = profile_runtime(tools)
    if sys.platform == "darwin":
        link_instrumented_darwin(tools, paths, compile_argv, instrumented_object, runtime)
    else:
        # clang adds this reference on Linux; without it the link drops the runtime's registration.
        run_checked(
            link_argv(compile_argv, instrumented_object, paths.instrumented, inputs=(runtime,), flags=("--force_undefined", "__llvm_profile_runtime")),
            cwd=REPO_ROOT, env=os.environ.copy(), timeout_s=LLVM_STEP_TIMEOUT_S, log_path=paths.logs / "link-instrumented.json",
            require_empty_stderr=True,
        )
    sections = describe_addon(tools, paths.instrumented, paths.logs, "instrumented")["profile_sections"]
    # The sections Linux PGSO requires of the instrumented fx; Mach-O names them the same.
    missing = [name for name in linux.PROFILE_SECTIONS if name not in sections]
    if missing:
        raise PgsoError(f"the instrumented addon lacks the profile sections {missing}")


def scenario_environment(paths: AddonPaths, scenario: Scenario, profile_pattern: pathlib.Path) -> dict[str, str]:
    """No model credentials, tracing, or caller profile path reach a training run."""
    environment = hermetic_environment(paths.home)
    environment.update({"FX_SOUND": "0", "LLVM_PROFILE_FILE": str(profile_pattern), **dict(scenario.env)})
    return environment


def train(tools: Tools, paths: AddonPaths) -> dict[str, object]:
    make_folder(paths.home, "addon runtime home")
    evidence: dict[str, object] = {}
    with repository_copy(REPO_ROOT, "instrumented", {ADDON_IN_REPOSITORY: paths.instrumented}, LINKED_OUTPUTS) as copy:
        for scenario in TRAINING:
            folder = paths.raw_profiles / scenario.name
            make_folder(folder, "raw profile folder")
            result = run_checked(
                scenario.argv, cwd=copy, env=scenario_environment(paths, scenario, folder / RAW_PROFILE_NAME),
                timeout_s=SCENARIO_TIMEOUT_S, log_path=paths.logs / f"train-{scenario.name}.json",
            )
            profiles = sorted(raw_profiles(folder))
            if not profiles:
                raise PgsoError(f"training scenario {scenario.name} wrote no profile")
            evidence[scenario.name] = {"seconds": round(result.elapsed_seconds, 1), "profiles": len(profiles)}
    # Children that set their own environment write to the addon's built-in path.
    profiles = sorted(raw_profiles_under(paths.raw_profiles, "raw profile folder"))
    _run(tools, (tools.llvm("llvm-profdata"), "merge", "--failure-mode=all", "-o", paths.profile, *profiles), paths, "merge-profiles")
    summary = profile_summary(_run(tools, (tools.llvm("llvm-profdata"), "show", paths.profile), paths, "profile-summary").stdout)
    if summary["functions"] == 0 or summary["maximum_count"] == 0:
        raise PgsoError(f"the training profile holds no counts: {summary}")
    return {"scenarios": evidence, "raw_profiles": len(profiles), "profile_sha256": read_sha256(paths.profile, "training profile"), **summary}


def profile_summary(show_output: str) -> dict[str, int]:
    """The function count and largest count `llvm-profdata show` prints."""
    def field(label: str) -> int:
        match = re.search(rf"^{label}: (\d+)$", show_output, re.MULTILINE)
        if match is None:
            raise PgsoError(f"llvm-profdata show printed no {label}")
        return int(match.group(1))

    return {"functions": field("Total functions"), "maximum_count": field("Maximum function count")}


def hash_mismatches(stderr: str) -> list[str]:
    return re.findall(r"function control flow change detected \(hash mismatch\) (\S+)", stderr)


def apply_profile(tools: Tools, paths: AddonPaths, profile: pathlib.Path) -> tuple[pathlib.Path, list[str]]:
    """The whole-program profile use of the fx candidate, then the size passes
    that fit a library. Returns the bitcode and the functions whose profile
    record no longer matches their code: those keep the speed-shaped build."""
    used = paths.root / "profile-use.bc"
    result = run_checked(
        tuple(map(str, (tools.llvm("opt"), *USE_FLAGS, f"-profile-file={profile}", paths.bitcode, "-o", used))),
        cwd=REPO_ROOT,
        env=os.environ.copy(),
        timeout_s=LLVM_STEP_TIMEOUT_S,
        log_path=paths.logs / "profile-use.json",
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if getattr(result, "stderr_truncated", False):
        raise PgsoError(
            f"addon profile use stderr exceeded the {LARGE_OUTPUT_CHARS} character capture limit "
            f"({result.stderr_total_chars} characters)"
        )
    mismatched = hash_mismatches(result.stderr)
    unexplained = [line for line in result.stderr.splitlines() if line.strip() and "hash mismatch" not in line]
    if unexplained:
        raise PgsoError(f"profile use printed unexpected output: {unexplained[:3]}")
    current = used
    for step in SIZE_PASSES:
        output = paths.root / f"{step}.bc"
        emit_progress(f"{step}: {_ir_size(tools, paths, step, current, output).strip()}")
        remove_file(current, "intermediate addon bitcode")
        current = output
    final = paths.root / "candidate.bc"
    _run(tools, (tools.llvm("opt"), "-passes=globaldce,verify", current, "-o", final), paths, "size-cleanup")
    remove_file(current, "intermediate addon bitcode")
    return final, mismatched


def require_release_safe(tools: Tools, paths: AddonPaths, bitcode: pathlib.Path) -> None:
    text = paths.root / "candidate.ll"
    _run(tools, (tools.llvm("llvm-dis"), bitcode, "-o", text), paths, "candidate-ir")
    verify_release_safe_ir(text)
    remove_file(text, "candidate addon IR text")


def build_candidate(tools: Tools, paths: AddonPaths, compile_argv: Sequence[str], profile: pathlib.Path) -> dict[str, object]:
    bitcode, mismatched = apply_profile(tools, paths, profile)
    require_release_safe(tools, paths, bitcode)
    obj = paths.root / "candidate.o"
    compile_object(tools, paths, bitcode, obj, CODEGEN_FLAGS, "candidate-object")
    make_folder(paths.candidate.parent, "candidate addon folder")
    run_checked(
        link_argv(compile_argv, obj, paths.candidate), cwd=REPO_ROOT, env=os.environ.copy(),
        timeout_s=LLVM_STEP_TIMEOUT_S, log_path=paths.logs / "link-candidate.json", require_empty_stderr=True,
    )
    control = describe_addon(tools, paths.control, paths.logs, "control")
    candidate = describe_addon(tools, paths.candidate, paths.logs, "candidate")
    problems = candidate_problems(control, candidate)
    if problems:
        raise PgsoError("; ".join(problems))
    return {
        "profile_sha256": read_sha256(profile, "training profile"),
        "hash_mismatched_functions": len(mismatched),
        "control": control,
        "candidate": candidate,
    }


# Speed.


def stream_metric(chunks: int, chunk_bytes: int) -> str:
    return f"stream_{chunks}x{chunk_bytes}_completion_ms"


def runtime_samples(report: Mapping[str, object]) -> dict[str, list[float]]:
    """Per-sample times from one bench-runtime.mjs report."""
    samples: dict[str, list[float]] = {"warm_first_text_ms": [], "warm_completion_ms": []}
    for row in report["warm_samples"]:
        samples["warm_first_text_ms"].append(row["first_text_at"] - row["prompt_at"])
        samples["warm_completion_ms"].append(row["completed_at"] - row["prompt_at"])
    for stream in report["streams"]:
        samples[stream_metric(stream["chunks"], stream["bytes"])] = [row["completion_ms"] for row in stream["rows"]]
    return samples


# One addon's samples in one round, by metric.
Round = dict[str, list[float]]
PERCENTILES = (("p50", 0.5), ("p95", 0.95))


def median_round_ratios(control: Sequence[Round], candidate: Sequence[Round]) -> dict[str, dict[str, float]]:
    """For each metric and percentile, the median over rounds of the candidate's
    value over the control's in the same round. A slow moment of a shared
    runner lands in a few rounds and can move a p95 over all samples by 20%;
    a slower addon is slower in every round."""
    if not control or len(control) != len(candidate):
        raise PgsoError("the control and the candidate need the same rounds")
    metrics = sorted(control[0])
    for name, rounds in (("control", control), ("candidate", candidate)):
        for index, samples in enumerate(rounds):
            if sorted(samples) != metrics:
                raise PgsoError(f"round {index + 1} of the {name} measured {sorted(samples)}, not {metrics}")
    ratios: dict[str, dict[str, float]] = {}
    for metric in metrics:
        ratios[metric] = {}
        for label, fraction in PERCENTILES:
            per_round = []
            for index, (theirs, ours) in enumerate(zip(control, candidate)):
                base = percentile(theirs[metric], fraction)
                if base == 0:
                    raise PgsoError(f"the control's {metric} {label} is 0 in round {index + 1}")
                per_round.append(percentile(ours[metric], fraction) / base)
            ratios[metric][label] = statistics.median(per_round)
    return ratios


def speed_regressions(ratios: Mapping[str, Mapping[str, float]]) -> list[str]:
    """Each metric whose median round is more than the limit slower at p50 or p95."""
    return [
        f"{metric} {label}: the median round is {ratio:.5f} x the control"
        for metric, by_percentile in sorted(ratios.items())
        for label, ratio in sorted(by_percentile.items())
        if ratio > SPEED_LIMIT_RATIO
    ]


def summarize(rounds: Sequence[Round]) -> dict[str, dict[str, float]]:
    """p50 and p95 over every sample of every round."""
    pooled: dict[str, list[float]] = {}
    for samples in rounds:
        for metric, values in samples.items():
            pooled.setdefault(metric, []).extend(values)
    return {
        metric: {"samples": len(values), **{label: round(percentile(values, fraction), 4) for label, fraction in PERCENTILES}}
        for metric, values in sorted(pooled.items())
    }


def _bench(paths: AddonPaths, repository: pathlib.Path, argv: Sequence[str], name: str) -> tuple[dict, float]:
    environment = hermetic_environment(paths.home)
    environment["FX_SOUND"] = "0"
    result = run_checked(argv, cwd=repository, env=environment, timeout_s=SCENARIO_TIMEOUT_S, log_path=paths.logs / f"{name}.json")
    return json.loads(result.stdout), result.elapsed_seconds * 1000


def measure_round(paths: AddonPaths, repository: pathlib.Path, name: str) -> Round:
    """One round of both benchmarks, run from `repository`, a copy that holds the addon to time."""
    report, _ = _bench(
        paths,
        repository,
        ("node", "benchmarks/libfx/bench-runtime.mjs", "--backend", "native",
         "--warm-samples", str(WARM_SAMPLES), "--stream-samples", str(STREAM_SAMPLES)),
        f"{name}-runtime",
    )
    capacity, elapsed_ms = _bench(
        paths,
        repository,
        ("node", "--expose-gc", "benchmarks/libfx/bench-capacity.mjs", "--backend", "native", "--count", str(CAPACITY_AGENTS)),
        f"{name}-capacity",
    )
    if capacity["failures"]:
        raise PgsoError(f"bench-capacity failed for {name}: {capacity['failures']}")
    return {**runtime_samples(report), "capacity_run_ms": [elapsed_ms]}


def measure_once(paths: AddonPaths, addons: Mapping[str, pathlib.Path], rounds: int, label: str) -> dict[str, list[Round]]:
    """Time each addon once a round, in alternating order, each from its own
    copy of the repository."""
    measured: dict[str, list[Round]] = {name: [] for name in addons}
    names = list(addons)
    with contextlib.ExitStack() as copies:
        repositories = {
            name: copies.enter_context(repository_copy(REPO_ROOT, f"{label}-{name}", {ADDON_IN_REPOSITORY: addon}, LINKED_OUTPUTS))
            for name, addon in addons.items()
        }
        for round_index in range(rounds):
            order = names if round_index % 2 == 0 else names[::-1]
            for name in order:
                measured[name].append(measure_round(paths, repositories[name], f"{label}-{name}-{round_index}"))
            emit_progress(f"{label}: round {round_index + 1} of {rounds}")
    return measured


def measure(paths: AddonPaths, control: pathlib.Path, candidate: pathlib.Path, rounds: int) -> dict[str, object]:
    """Fail when the candidate's median round is more than the limit slower on
    any p50 or p95.

    One measurement decides. The median of paired rounds already leaves out a
    runner's slow moments, and a second measurement that could overrule the
    first would pass a candidate that either one passes (scripts/pgso/README.md)."""
    make_folder(paths.home, "addon runtime home")
    measured = measure_once(paths, {"control": control, "candidate": candidate}, rounds, "measure")
    ratios = median_round_ratios(measured["control"], measured["candidate"])
    regressions = speed_regressions(ratios)
    return {
        "passed": not regressions,
        "limit_ratio": SPEED_LIMIT_RATIO,
        "rounds": rounds,
        "median_round_ratios": ratios,
        "control": summarize(measured["control"]),
        "candidate": summarize(measured["candidate"]),
        "regressions": regressions,
    }


# Command line.


def fresh_output(path: pathlib.Path) -> AddonPaths:
    # A symlink loop is RuntimeError on Python 3.12 (`resolved`).
    path = resolved(path, "output directory")
    try:
        # exists() is False on Python 3.14 for a path it cannot check.
        found = present(path)
    except OSError as error:
        raise PgsoError(f"could not read output directory: {path_error(path, error)}") from error
    try:
        if found and (not path.is_dir() or any(path.iterdir())):
            raise PgsoError(f"output directory is not empty: {path}")
        paths = AddonPaths(path)
        paths.logs.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        # As __main__.ensure_fresh_output: a folder that cannot be listed or
        # made is an error that names it, not only the command's net.
        raise PgsoError(f"could not prepare output directory: {display(str(path))}: {error.strerror or error}") from error
    return paths


def write_manifest(paths: AddonPaths, payload: Mapping[str, object]) -> None:
    write_text_replacing(paths.manifest, json.dumps(payload, indent=2, sort_keys=True) + "\n", "addon manifest")


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.pgso.addon", description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("build", help="Train on this host, then build the ReleaseSafe control and the candidate")
    command.add_argument("--llvm-bin", required=True)
    command.add_argument("--output-dir", required=True, type=pathlib.Path)
    command.add_argument(
        "--target-flags", default="",
        help="the -Dtarget= and -Dcpu= flags publish-libfx.yml builds with; write one flag as --target-flags=<flag>",
    )
    command.add_argument("--update-channel", choices=("stable", "dev"), default="stable")
    command.add_argument("--zig", default="zig")
    command = commands.add_parser("measure", help="Fail when the candidate is too slow against the control")
    command.add_argument("--control", required=True, type=pathlib.Path)
    command.add_argument("--candidate", required=True, type=pathlib.Path)
    command.add_argument("--output-dir", required=True, type=pathlib.Path)
    command.add_argument("--rounds", type=int, default=MEASURE_ROUNDS)
    return parser


def build(arguments: argparse.Namespace, paths: AddonPaths) -> dict[str, object]:
    tools = Tools.discover(arguments.zig, arguments.llvm_bin)
    check_llvm_version(tools)
    target_flags = parse_target_flags(arguments.target_flags)
    compile_argv = build_control(tools, paths, target_flags, arguments.update_channel)
    outline_helpers = outlines_helpers(read_bytes(paths.control, "control addon"))
    emit_bitcode(tools, paths, compile_argv, outline_helpers)
    build_instrumented(tools, paths, compile_argv)
    training = train(tools, paths)
    return {
        "target_flags": target_flags,
        "update_channel": arguments.update_channel,
        "outline_helpers": outline_helpers,
        "bitcode_sha256": read_sha256(paths.bitcode, "addon bitcode"),
        "training": training,
        **build_candidate(tools, paths, compile_argv, paths.profile),
    }


def main(argv: Sequence[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    # SIGINT and SIGTERM end the run as an error, so each repository copy
    # and child process is cleaned up as on any other failure.
    try:
        with cancellation_guard():
            return _run_command(arguments)
    except (PgsoError, PipelineCancelled, OSError) as error:
        # An OSError that no step turned into a PgsoError, such as a path a
        # caller gave in a folder fx cannot search, ends the run the same
        # way: one escaped line on stderr, not a traceback.
        # emit_progress makes the message safe to show, as for every caller.
        emit_progress(f"error: {error_with_notes(error)}", sink=sys.stderr)
        return 1


def _run_command(arguments: argparse.Namespace) -> int:
    paths = fresh_output(arguments.output_dir)
    if arguments.command == "build":
        write_manifest(paths, {"command": "build", **build(arguments, paths)})
        return 0
    control = resolved(arguments.control, "control addon")
    candidate = resolved(arguments.candidate, "candidate addon")
    result = measure(paths, control, candidate, arguments.rounds)
    write_manifest(paths, {"command": "measure", **result})
    if not result["passed"]:
        raise PgsoError("the candidate is too slow: " + "; ".join(result["regressions"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
