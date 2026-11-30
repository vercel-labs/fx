from __future__ import annotations

import pathlib
import stat
import sys
import tempfile
import unittest

from scripts.check_reached_tests import (
    extract_declared_tests,
    find_unreached_tests,
    main as check_main,
    map_runner_names,
    scan_declared_tests,
)

_FAKE_LISTENER_PY = """#!{python}
import struct, sys

def rx(n):
    b = bytearray()
    while len(b) < n:
        c = sys.stdin.buffer.read(n - len(b))
        if not c: break
        b.extend(c)
    return bytes(b)

def send(tag, payload):
    sys.stdout.buffer.write(struct.pack("<II", tag, len(payload)) + payload)
    sys.stdout.buffer.flush()

send(0, b"0.17.1")
names = {names!r}
while True:
    hdr = rx(8)
    if len(hdr) < 8:
        break
    tag, ln = struct.unpack("<II", hdr)
    rx(ln)
    if tag == 0:
        break
    if tag == 4:
        raw = bytearray()
        offs = []
        for name in names:
            offs.append(len(raw))
            raw.extend(name.encode("utf-8") + b"\\x00")
        hdr_bytes = struct.pack("<II", len(raw), len(names))
        off_bytes = struct.pack(f"<{{len(names)}}I", *offs) if names else b""
        send(3, hdr_bytes + off_bytes + bytes(raw))
"""


class CheckReachedTestsUnit(unittest.TestCase):
    def test_extract_declared_tests_handles_escapes_and_ignores_comments(self) -> None:
        source = r'''
// test "commented out" {
const s =
    \\ test "multiline string" {
    ;
test "plain unit test" {
    _ = 1;
}
    test "indented \"quoted\" \x1b[0m \u{301}" {
        _ = 2;
    }
test {
    _ = @import("other.zig");
}
'''
        self.assertEqual(
            extract_declared_tests(source),
            ['plain unit test', 'indented "quoted" \x1b[0m \u0301'],
        )

    def test_map_and_find_unreached_tests_reports_missing_file_and_name(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            src = root / "src"
            (src / "core").mkdir(parents=True)
            (src / "core" / "reached.zig").write_text('test "ok" {}\n', encoding="utf-8")
            (src / "core" / "unreached.zig").write_text('test "never runs" {}\n', encoding="utf-8")
            declared = scan_declared_tests(src, root)
            reached = map_runner_names(src, root, ["core.reached.test.ok"])
            missing = find_unreached_tests(declared, reached)
            self.assertEqual(len(missing), 1)
            self.assertEqual(missing[0].file, "src/core/unreached.zig")
            self.assertEqual(missing[0].name, "never runs")

    def test_cli_fails_when_declared_test_is_missing_and_passes_when_reached(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src" / "core").mkdir(parents=True)
            (root / "src" / "core" / "a.zig").write_text('test "alpha" {}\n', encoding="utf-8")
            (root / "src" / "core" / "b.zig").write_text('test "beta" {}\n', encoding="utf-8")

            bin_missing = root / "fake-missing"
            bin_missing.write_text(
                _FAKE_LISTENER_PY.format(python=sys.executable, names=["core.a.test.alpha"]),
                encoding="utf-8",
            )
            bin_missing.chmod(bin_missing.stat().st_mode | stat.S_IXUSR)
            self.assertEqual(
                check_main(["--repo-root", str(root), "--binary", f"src={bin_missing}"]),
                1,
            )

            bin_ok = root / "fake-ok"
            bin_ok.write_text(
                _FAKE_LISTENER_PY.format(
                    python=sys.executable,
                    names=["core.a.test.alpha", "core.b.test.beta"],
                ),
                encoding="utf-8",
            )
            bin_ok.chmod(bin_ok.stat().st_mode | stat.S_IXUSR)
            self.assertEqual(
                check_main(["--repo-root", str(root), "--binary", f"src={bin_ok}"]),
                0,
            )


if __name__ == "__main__":
    unittest.main()
