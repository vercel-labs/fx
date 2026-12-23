"""Rebuild fx in about 8 seconds after each save, for prototyping on a Mac.

    python3 -m scripts.quick_build [--once]

Watches src/ and puts each good build at zig-out/bin/fx. A failed build prints
its errors and leaves the last good fx in place. Stop it with Ctrl+C.

The result is for trying things out, never for tests, benchmarks, or release:
it is a Debug build for Intel macOS, which runs under Rosetta on Apple silicon,
without debug info or the FX_TRACE_LOG trace log. It skips LLVM, which Zig 0.17
can do for Intel Macs but not yet for Apple silicon. Run `zig build` for the
real thing.
"""

from __future__ import annotations

import argparse
import ctypes
import os
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from scripts import zig_verbose

REPO_ROOT = Path(__file__).resolve().parents[1]
LIBC = ctypes.CDLL(None, use_errno=True)
GIB = 2**30
# A build takes about 1 GB. A Zig backend that goes wrong can take all of it.
MEMORY_LIMIT_BYTES = 4 * GIB
LOW_MEMORY_PERCENT = 15
FOOTPRINT_POLL_SECONDS = 0.03
FREE_MEMORY_POLL_SECONDS = 0.5
SOURCE_POLL_SECONDS = 0.2
FIRST_LAUNCH_TIMEOUT_SECONDS = 60
MACH_HEADER_BYTES = 32
LC_BUILD_VERSION = 0x32
SDK_15_4 = 0x000F0400


def say(text: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {text}", flush=True)


def footprint(pid: int) -> int:
    """Physical memory of one process, the number Activity Monitor shows."""
    usage = (ctypes.c_uint64 * 64)()
    return usage[9] if LIBC.proc_pid_rusage(pid, 2, ctypes.byref(usage)) == 0 else 0


def free_memory_percent() -> int:
    return int(subprocess.check_output(["sysctl", "-n", "kern.memorystatus_level"]))


def fx_compile(line: str) -> list[str] | None:
    """The words of the command that compiles fx, when `line` of a verbose
    build prints it, without the flag that ties it to the build runner."""
    for command in zig_verbose.commands(line):
        words = shlex.split(command)
        if "build-exe" in words and "--name" in words and words[words.index("--name") + 1] == "fx":
            return [word for word in words if not word.startswith("--listen")]
    return None


def compile_command() -> list[str]:
    """The command `zig build` runs to compile fx. It prints the command after
    writing the option files it names and before compiling, so the build is
    stopped there."""
    build = subprocess.Popen(
        ["zig", "build", "-Dtarget=x86_64-macos", "-Dupdate-channel=dev", "-Dstrip=true", "-Dtrace-log=false",
         "--verbose", "--prefix", "zig-out/quick-build"],
        cwd=REPO_ROOT, env=zig_verbose.without_color(os.environ),
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    output = []
    try:
        for line in build.stdout:
            output.append(line)
            if words := fx_compile(line):
                return words
    finally:
        try:
            os.killpg(build.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        build.wait()
    sys.exit("quick_build: `zig build` did not reach fx's compile:\n" + "".join(output[-30:]))


def compile_fx(command: list[str], cache: Path) -> tuple[Path | None, int, str | None]:
    """The binary or None, the peak memory, and why the build was stopped or
    None."""
    # Each build leaves a 100 MB binary here, and the next one reuses nothing.
    shutil.rmtree(cache / "o", ignore_errors=True)
    built = cache / "fx"
    peak, stopped, checked = 0, None, 0.0
    process = subprocess.Popen(
        ["nice", "-n", "5", *command, "-fno-llvm", "-fno-lld", "--cache-dir", str(cache), f"-femit-bin={built}"],
        cwd=REPO_ROOT, start_new_session=True)
    try:
        while process.poll() is None:
            used = footprint(process.pid)
            peak = max(peak, used)
            if used > MEMORY_LIMIT_BYTES:
                stopped = f"it passed the {MEMORY_LIMIT_BYTES / GIB:g} GB limit"
            elif time.monotonic() - checked > FREE_MEMORY_POLL_SECONDS:
                checked = time.monotonic()
                if free_memory_percent() < LOW_MEMORY_PERCENT:
                    stopped = "this Mac is low on memory"
            if stopped:
                break
            time.sleep(FOOTPRINT_POLL_SECONDS)
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
    return (built if process.returncode == 0 else None), peak, stopped


def mark_sdk(binary: Path) -> None:
    """Marks a Mach-O binary as built with the macOS 15.4 SDK. With a newer
    mark, dyld refuses the segment order that Zig's linker writes
    (https://codeberg.org/ziglang/zig/issues/35267)."""
    with open(binary, "r+b") as file:
        commands_bytes = struct.unpack_from("<I", file.read(MACH_HEADER_BYTES), 20)[0]
        commands = file.read(commands_bytes)
        at = 0
        while at < len(commands):
            kind, size = struct.unpack_from("<II", commands, at)
            if kind == LC_BUILD_VERSION:
                file.seek(MACH_HEADER_BYTES + at + 16)
                file.write(struct.pack("<I", SDK_15_4))
            at += size


def install(built: Path, target: Path) -> str | None:
    """Puts a copy of the binary at `target`. Returns why the binary cannot
    start, which leaves `target` as it was, or None."""
    target.parent.mkdir(parents=True, exist_ok=True)
    fresh = target.with_name(f".{target.name}.{os.getpid()}")
    try:
        shutil.copyfile(built, fresh)
        mark_sdk(fresh)
        fresh.chmod(0o755)
        # Rosetta translates a binary at its first launch. Doing that here
        # makes the person's own launch quick.
        with tempfile.TemporaryDirectory() as home:
            check = subprocess.run([fresh, "--version"], capture_output=True, text=True,
                                   env={**os.environ, "HOME": home}, timeout=FIRST_LAUNCH_TIMEOUT_SECONDS)
        if check.returncode != 0:
            return check.stderr.strip() or f"exit status {check.returncode}"
        fresh.replace(target)
        return None
    except (OSError, subprocess.TimeoutExpired) as error:
        return str(error)
    finally:
        fresh.unlink(missing_ok=True)


def files_under(folder: Path) -> dict[str, tuple[int, int]]:
    """The time and size of each file under `folder`, to notice a save."""
    files = {}
    pending = [str(folder)]
    while pending:
        with os.scandir(pending.pop()) as entries:
            for entry in entries:
                if entry.name.startswith("."):
                    continue
                if entry.is_dir(follow_symlinks=False):
                    pending.append(entry.path)
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except FileNotFoundError:
                    continue
                files[entry.path] = (info.st_mtime_ns, info.st_size)
    return files


def build_files() -> list[tuple[str, int]]:
    return [(path.name, path.stat().st_mtime_ns) for path in sorted(REPO_ROOT.glob("build*.zig*"))]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--once", action="store_true", help="build once and exit")
    args = parser.parse_args()
    if sys.platform != "darwin":
        sys.exit("quick_build: this runs on macOS only; use `zig build`")
    target = REPO_ROOT / "zig-out/bin/fx"
    cache = REPO_ROOT / ".zig-cache/quick-build"
    command, settings = [], None
    while True:
        sources, start = files_under(REPO_ROOT / "src"), time.monotonic()
        if settings != build_files():
            settings = build_files()
            command = compile_command()
        built, peak, stopped = compile_fx(command, cache)
        problem = install(built, target) if built else None
        took = time.monotonic() - start
        if stopped:
            say(f"stopped the build because {stopped}; fx is unchanged")
        elif not built:
            say(f"build failed after {took:.1f}s; fx is unchanged")
        elif problem:
            say(f"the new fx did not start, so the old one stays: {problem}")
        else:
            say(f"ready in {took:.1f}s, {peak / GIB:.1f} GB: {target}")
        if args.once:
            return 0 if built and not problem else 1
        while files_under(REPO_ROOT / "src") == sources and build_files() == settings:
            time.sleep(SOURCE_POLL_SECONDS)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(0)
