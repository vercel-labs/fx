from __future__ import annotations

import dataclasses
import os
import pathlib
import re
import subprocess

from typing import Any

from scripts import child_process
from scripts.pgso.model import PgsoError, checked_is_dir, checked_is_file, path_error, resolve_executable, resolved


REQUIRED_ZIG_VERSION = "0.17.1"
REQUIRED_LLVM_VERSION = "22.1.8"
DEFAULT_TARGET = "aarch64-macos"
IR_SIZE_SCRIPT = pathlib.Path(__file__).resolve().with_name("ir_size.py")
IR_MERGE_SIMILAR_SCRIPT = pathlib.Path(__file__).resolve().with_name("ir_merge_similar.py")
IR_COLD_PRE_MINSIZE_SCRIPT = pathlib.Path(__file__).resolve().with_name("ir_cold_pre_minsize.py")


def _resolve_executable(command: str, display_name: str) -> pathlib.Path:
    return resolve_executable(command, "executable", display_name)


def _require_pass_script(script: pathlib.Path, what: str) -> None:
    """`script`, one of the LLVM passes beside this file, must be a file. It
    sits in the folder Python imported this module from, so that folder can
    be searched, but a script that cannot be checked is still named as one."""
    try:
        found = checked_is_file(script)
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(script, error)}") from error
    if not found:
        raise PgsoError(f"missing {what}: {script}")


def _capture(argv: tuple[str, ...], stage: str) -> str:
    try:
        result = child_process.run(
            argv,
            timeout_s=10,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not query {stage}: {error}") from error
    if result.returncode != 0:
        reason = result.stderr.strip()
        raise PgsoError(
            f"could not query {stage}: exit code {result.returncode}"
            + (f": {reason}" if reason else "")
        )
    return result.stdout.strip()


def llvm_profile_runtime(clang: pathlib.Path, relative: str) -> pathlib.Path:
    """LLVM's profile runtime at `relative` in the `lib` folder of clang's resource directory."""
    resource_dir = pathlib.Path(
        _capture((str(clang), "--print-resource-dir"), "clang resource directory")
    ).expanduser()
    resource_dir = resolved(resource_dir, "clang resource directory")
    runtime = resource_dir / "lib" / relative
    try:
        missing = not checked_is_file(runtime) or runtime.stat().st_size == 0
    except OSError as error:
        # A runtime that is there and cannot be checked is not a missing one,
        # as in Toolchain.discover.
        raise PgsoError(f"could not read LLVM profile runtime: {path_error(runtime, error)}") from error
    if missing:
        raise PgsoError(f"missing LLVM profile runtime: {runtime}")
    return runtime


def require_llvm_version(tool: pathlib.Path, display_name: str) -> str:
    """The version `tool --version` prints, which must be REQUIRED_LLVM_VERSION exactly."""
    output = _capture((str(tool), "--version"), f"{display_name} version")
    match = re.search(r"\b\d+\.\d+\.\d+\b", output)
    if match is None:
        raise PgsoError(f"could not parse LLVM version from {display_name}: {output}")
    version = match.group(0)
    if version != REQUIRED_LLVM_VERSION:
        raise PgsoError(
            f"PGSO requires LLVM {REQUIRED_LLVM_VERSION}; "
            f"{display_name} reported {version}"
        )
    return version


@dataclasses.dataclass(frozen=True)
class Toolchain:
    zig: pathlib.Path
    llvm_bin: pathlib.Path
    opt: pathlib.Path
    llc: pathlib.Path
    llvm_profdata: pathlib.Path
    llvm_ar: pathlib.Path
    llvm_nm: pathlib.Path
    llvm_link: pathlib.Path
    llvm_split: pathlib.Path
    clang: pathlib.Path
    libllvm: pathlib.Path
    ir_size: pathlib.Path
    # The platform module that builds `target` (scripts/pgso/platforms.py),
    # and its native tools.
    platform: Any
    tools: Any
    profile_runtime: pathlib.Path
    zig_version: str
    llvm_version: str
    target: str
    host_arch: str
    ir_merge_similar: pathlib.Path = IR_MERGE_SIMILAR_SCRIPT
    ir_cold_pre_minsize: pathlib.Path = IR_COLD_PRE_MINSIZE_SCRIPT
    llvm_mc: pathlib.Path | None = None

    @classmethod
    def discover(
        cls,
        zig: str,
        llvm_bin: str,
        target: str,
    ) -> "Toolchain":
        # Platform modules import this one, so load the registry here.
        from scripts.pgso import platforms

        host = platforms.for_target(target)
        host_arch = host.check_host()

        zig_path = _resolve_executable(zig, "zig")
        zig_version = _capture((str(zig_path), "version"), "Zig version")
        if zig_version != REQUIRED_ZIG_VERSION:
            raise PgsoError(
                f"PGSO requires Zig {REQUIRED_ZIG_VERSION}; "
                f"zig reported {zig_version}"
            )

        # A folder, tool, or library that is there and cannot be checked is
        # an error that names it, not a missing one (`checked_is_file`).
        llvm_root = resolved(pathlib.Path(llvm_bin).expanduser(), "LLVM bin folder")
        try:
            found = checked_is_dir(llvm_root)
        except OSError as error:
            raise PgsoError(f"could not read LLVM bin root: {path_error(llvm_root, error)}") from error
        if not found:
            raise PgsoError(f"LLVM bin root does not exist: {llvm_root}")

        llvm_tools: dict[str, pathlib.Path] = {}
        for name in (
            "opt",
            "llc",
            "llvm-mc",
            "llvm-profdata",
            "llvm-ar",
            "llvm-nm",
            "llvm-link",
            "llvm-split",
            "clang",
        ):
            candidate = llvm_root / name
            try:
                usable = checked_is_file(candidate) and os.access(candidate, os.X_OK)
            except OSError as error:
                raise PgsoError(f"could not read LLVM tool: {path_error(candidate, error)}") from error
            if not usable:
                raise PgsoError(f"missing executable: {name}")
            tool = resolved(candidate, "LLVM tool")
            if tool.parent != llvm_root:
                raise PgsoError(
                    f"LLVM tool escapes configured root: {name}: {tool}"
                )
            llvm_tools[name] = tool

        versions = {
            name: require_llvm_version(path, name)
            for name, path in llvm_tools.items()
        }
        llvm_version = versions["opt"]

        libllvm = resolved(llvm_root.parent / "lib" / host.LIBLLVM_NAME, "LLVM library")
        try:
            missing = not checked_is_file(libllvm) or libllvm.stat().st_size == 0
        except OSError as error:
            raise PgsoError(f"could not read LLVM C library: {path_error(libllvm, error)}") from error
        if missing:
            raise PgsoError(f"missing LLVM C library: {libllvm}")
        _require_pass_script(IR_SIZE_SCRIPT, "IR size passes")
        _require_pass_script(IR_MERGE_SIMILAR_SCRIPT, "IR merge-similar pass")
        _require_pass_script(IR_COLD_PRE_MINSIZE_SCRIPT, "IR cold pre-minsize pass")

        tools, profile_runtime = host.discover_tools(zig_path, llvm_tools["clang"])

        return cls(
            zig=zig_path,
            llvm_bin=llvm_root,
            opt=llvm_tools["opt"],
            llc=llvm_tools["llc"],
            llvm_profdata=llvm_tools["llvm-profdata"],
            llvm_ar=llvm_tools["llvm-ar"],
            llvm_nm=llvm_tools["llvm-nm"],
            llvm_link=llvm_tools["llvm-link"],
            llvm_split=llvm_tools["llvm-split"],
            clang=llvm_tools["clang"],
            libllvm=libllvm,
            ir_size=IR_SIZE_SCRIPT,
            platform=host,
            tools=tools,
            profile_runtime=resolved(profile_runtime, "LLVM profile runtime"),
            zig_version=zig_version,
            llvm_version=llvm_version,
            target=target,
            host_arch=host_arch,
            ir_merge_similar=IR_MERGE_SIMILAR_SCRIPT,
            ir_cold_pre_minsize=IR_COLD_PRE_MINSIZE_SCRIPT,
            llvm_mc=llvm_tools["llvm-mc"],
        )
