"""Checks the parts of scripts/quick_build.py that need no Mac and no build."""

from __future__ import annotations

import struct
import tempfile
import unittest
from pathlib import Path

from scripts import quick_build
from scripts.zig_verbose import PREFIX


def mach_o(sdk: int) -> bytes:
    """A Mach-O header with a load command before and after the build version."""
    other = struct.pack("<IIQ", 0x19, 16, 7)
    version = struct.pack("<6I", quick_build.LC_BUILD_VERSION, 24, 1, 0x000F0000, sdk, 0)
    commands = other + version + other
    return struct.pack("<8I", 0xFEEDFACF, 0x01000007, 3, 2, 3, len(commands), 0, 0) + commands + b"code"


class FxCompileTests(unittest.TestCase):
    def test_only_the_compile_of_fx_is_taken_without_its_listen_flag(self) -> None:
        self.assertEqual(
            ["/opt/zig", "build-exe", "-Mroot=src/main.zig", "--name", "fx"],
            quick_build.fx_compile(f"{PREFIX}/opt/zig build-exe -Mroot=src/main.zig --name fx --listen=-\n"))
        for line in (f"{PREFIX}/opt/zig build-exe --name configurer --listen=-", f"{PREFIX}/opt/zig build-obj --name fx", "build-exe --name fx"):
            self.assertIsNone(quick_build.fx_compile(line), line)


class MarkSdkTests(unittest.TestCase):
    def test_only_the_sdk_version_changes(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            binary = Path(folder) / "fx"
            binary.write_bytes(mach_o(0x001B0000))
            quick_build.mark_sdk(binary)
            self.assertEqual(mach_o(quick_build.SDK_15_4), binary.read_bytes())


class InstallTests(unittest.TestCase):
    def test_a_binary_that_cannot_start_leaves_the_last_good_one(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            built, target = Path(folder) / "built", Path(folder) / "bin" / "fx"
            built.write_bytes(mach_o(0x001B0000))
            target.parent.mkdir()
            target.write_text("last good")
            self.assertTrue(quick_build.install(built, target))
            self.assertEqual("last good", target.read_text())
            self.assertEqual([target], list(target.parent.iterdir()))


class FilesUnderTests(unittest.TestCase):
    def test_a_save_an_added_file_and_a_removed_file_are_noticed(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            nested = Path(folder) / "ui"
            nested.mkdir()
            source = nested / "a.zig"
            source.write_text("a")
            seen = [quick_build.files_under(Path(folder))]
            source.write_text("ab")
            seen.append(quick_build.files_under(Path(folder)))
            (nested / "b.zig").write_text("b")
            seen.append(quick_build.files_under(Path(folder)))
            source.unlink()
            seen.append(quick_build.files_under(Path(folder)))
            for before, after in zip(seen, seen[1:]):
                self.assertNotEqual(before, after)
            (nested / ".a.zig.swp").write_text("editor")
            self.assertEqual(seen[-1], quick_build.files_under(Path(folder)))


if __name__ == "__main__":
    unittest.main()
