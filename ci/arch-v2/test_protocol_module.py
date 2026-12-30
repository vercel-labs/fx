"""Checks for FXC-3922: src/protocol/ is its own Zig module, reached by name.

`crossings` lists each @import and @embedFile that crosses the edge of
src/protocol/: a file outside the folder that names a path inside it, or a
file in the folder that names a path outside it or a module other than std
and builtin. Imports come from Zig's own parser (scripts/zig_facts.py); an
@embedFile is read from the file's code and strings views, and only one whose
argument is a single string literal names a path the check can follow.
`wiring` lists what build.zig, src/main.zig and src/acp/ lack: build.zig
must make src/protocol/protocol.zig the module `protocol` for every fx root
that reaches src/acp/, and src/main.zig and a file in src/acp/ must import it
by that name. The tests run both on this checkout, which must pass, and on
planted trees, which must each fail.
"""

from __future__ import annotations

import pathlib
import posixpath
import re
import subprocess
import tempfile
import unittest

from scripts import zig_facts
from scripts.zig_imports import import_path, real_path, string_value

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
FOLDER = "src/protocol"
DOOR = "src/protocol/protocol.zig"
NAME = "protocol"
ALLOWED_MODULES = frozenset({"std", "builtin"})
# Each build.zig root module whose files reach src/acp/, through the helper
# that gives a root module its imports.
ROOTS = ("exe.root_module", "watcher_check.root_module", "fuzz_root", "benchmark_exports_mod", "wasm_exe.root_module", "lib.root_module")

_EMBED = re.compile(r"@embedFile\s*\(")
_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')


def inside(path: str) -> bool:
    return path == FOLDER or path.startswith(FOLDER + "/")


def zig_files(root: pathlib.Path) -> list[str]:
    """Every .zig file git lists in `root`, tracked or untracked but not ignored."""
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.zig"],
        cwd=root, check=True, capture_output=True,
    ).stdout
    return sorted({name for name in (part.decode("utf-8", "surrogateescape") for part in listed.split(b"\0")) if name and (root / name).is_file()})


def embedded(facts: zig_facts.Facts) -> list[tuple[int, str]]:
    """Each @embedFile whose argument is one string literal: its line and
    decoded path. Comments and strings are blank in the code view, and only
    strings are left in the strings view, both at the same offsets."""
    code, strings = facts.code or "", facts.strings or ""
    found = []
    for call in _EMBED.finditer(code):
        start = call.end()
        while start < len(strings) and strings[start].isspace():
            start += 1
        literal = _LITERAL.match(strings, start)
        if literal is None:
            continue
        after = code[literal.end():].lstrip()
        if after[:1] not in (")", ","):
            continue
        found.append((code.count("\n", 0, call.start()) + 1, string_value(literal.group(1))))
    return found


def crossings(root: pathlib.Path) -> list[str]:
    resolved = root.resolve()
    files = zig_files(resolved)
    facts = zig_facts.read(resolved, files, code=True, strings=True)
    found = []
    for source in files:
        fact = facts[source]
        if fact.error is not None:
            found.append(f"{source}: cannot be read: {fact.error}")
            continue
        home = inside(source)
        for line, target in fact.imports:
            named = import_path(source, target)
            shown = f'{source}:{line}: @import("{target}")'
            if named is None:
                if home and target not in ALLOWED_MODULES:
                    found.append(f"{shown}: src/protocol/ imports only std, builtin and its own files")
                continue
            real = real_path(resolved, named)
            paths = {named, real} if real is not None else {named}
            if home and (real is None or not all(inside(p) for p in paths)):
                found.append(f"{shown}: src/protocol/ imports only std, builtin and its own files")
            if not home and any(inside(p) for p in paths if p is not None):
                found.append(f'{shown}: outside src/protocol/, import it by name: @import("{NAME}")')
        for line, target in embedded(fact):
            named = posixpath.normpath(posixpath.join(posixpath.dirname(source), target))
            real = real_path(resolved, named)
            paths = {named, real} if real is not None else {named}
            shown = f'{source}:{line}: @embedFile("{target}")'
            if home and (real is None or not all(inside(p) for p in paths)):
                found.append(f"{shown}: src/protocol/ embeds only its own files")
            if not home and any(inside(p) for p in paths):
                found.append(f"{shown}: outside src/protocol/, reach its files through the protocol module")
    return found


def _collapsed(text: str) -> str:
    return " ".join(text.split())


def wiring(root: pathlib.Path) -> list[str]:
    found = []
    build = _collapsed((root / "build.zig").read_text(encoding="utf-8"))
    door = f'.root_source_file = b.path("{DOOR}")'
    if build.count(door) < 2:
        found.append(f"build.zig: make {DOOR} a module, for fx's roots and for its own test build")
    if f'mod.addImport("{NAME}", ' not in build or "fn attachProtocol(b: *std.Build, mod: *std.Build.Module) void {" not in build:
        found.append(f'build.zig: attachProtocol gives a root module the import "{NAME}"')
    for root_module in ROOTS:
        if f"attachProtocol(b, {root_module});" not in build:
            found.append(f"build.zig: {root_module} reaches src/acp/, so it needs attachProtocol(b, {root_module})")
    if "test_step.dependOn(&runTests(b, protocol_tests).step);" not in build:
        found.append("build.zig: `zig build test` runs the protocol module's own tests")
    resolved = root.resolve()
    acp = [name for name in zig_files(resolved) if name.startswith("src/acp/")]
    facts = zig_facts.read(resolved, ["src/main.zig", *acp])
    for who, names in (("src/main.zig", ["src/main.zig"]), ("src/acp/", acp)):
        if not any(target == NAME for name in names for _, target in facts[name].imports):
            found.append(f'{who}: import the protocol module by name: @import("{NAME}")')
    return found


def git(root: pathlib.Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=root, check=True, capture_output=True)


class ThisCheckoutTests(unittest.TestCase):
    def test_no_import_or_embed_crosses_the_edge_of_src_protocol(self) -> None:
        self.assertEqual([], crossings(REPO_ROOT))

    def test_build_zig_main_and_acp_wire_the_protocol_module_by_name(self) -> None:
        self.assertEqual([], wiring(REPO_ROOT))


class PlantedTreeTests(unittest.TestCase):
    """Each test plants one crossing in a small tree and expects exactly it."""

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        git(self.root, "init", "-q")
        self.write(DOOR, 'pub const spec = @import("spec/schemas.zig");\npub const schema = @embedFile("spec/schema.json");\n')
        self.write("src/protocol/spec/schemas.zig", 'const std = @import("std");\nconst builtin = @import("builtin");\n')
        self.write("src/protocol/spec/schema.json", "{}\n")
        self.write("src/acp/jsonrpc.zig", 'const protocol = @import("protocol");\nconst io = @import("../core/io.zig");\n')
        self.write("src/core/io.zig", 'const std = @import("std");\n')

    def write(self, path: str, text: str) -> None:
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text, encoding="utf-8")

    def assert_one(self, needle: str) -> None:
        found = crossings(self.root)
        self.assertEqual(1, len(found), found)
        self.assertIn(needle, found[0])

    def test_the_clean_tree_has_no_crossing(self) -> None:
        self.assertEqual([], crossings(self.root))

    def test_an_outside_import_of_a_file_inside_fails(self) -> None:
        self.write("src/main.zig", 'test {\n    _ = @import("protocol/spec/schemas.zig");\n}\n')
        self.assert_one('src/main.zig:2: @import("protocol/spec/schemas.zig")')

    def test_an_outside_import_of_the_front_door_by_path_fails(self) -> None:
        self.write("src/acp/types.zig", 'const p = @import("../protocol/protocol.zig");\n')
        self.assert_one("src/acp/types.zig:1")

    def test_an_outside_embed_of_a_file_inside_fails(self) -> None:
        self.write("src/acp/jsonrpc.zig", 'const s = @embedFile( // the schema\n    "../protocol/spec/schema.json");\n')
        self.assert_one('src/acp/jsonrpc.zig:1: @embedFile("../protocol/spec/schema.json")')

    def test_an_inside_import_of_a_file_outside_fails(self) -> None:
        self.write("src/protocol/spec/schemas.zig", 'const io = @import("../../core/io.zig");\n')
        self.assert_one('src/protocol/spec/schemas.zig:1: @import("../../core/io.zig")')

    def test_an_inside_import_of_another_module_fails(self) -> None:
        self.write("src/protocol/spec/schemas.zig", 'const options = @import("build_options");\n')
        self.assert_one('@import("build_options")')

    def test_an_inside_embed_of_a_file_outside_fails(self) -> None:
        self.write("src/protocol/spec/schemas.zig", 'const notes = @embedFile("../../../README.md");\n')
        self.assert_one('@embedFile("../../../README.md")')

    def test_an_outside_link_into_the_folder_fails(self) -> None:
        (self.root / "src/core/door.zig").symlink_to("../protocol/protocol.zig")
        self.write("src/core/io.zig", 'const door = @import("door.zig");\n')
        self.assert_one("src/core/io.zig:1")

    def test_an_outside_file_with_a_comment_or_string_naming_a_path_inside_passes(self) -> None:
        self.write("src/core/io.zig", '// @import("../protocol/protocol.zig")\nconst text = "@embedFile(\\"../protocol/spec/schema.json\\")";\n')
        self.assertEqual([], crossings(self.root))

    def test_wiring_on_a_tree_without_the_module_fails(self) -> None:
        self.write("build.zig", "pub fn build(b: *std.Build) void {}\n")
        self.write("src/main.zig", 'const std = @import("std");\n')
        self.write("src/acp/jsonrpc.zig", 'const std = @import("std");\n')
        found = wiring(self.root)
        self.assertIn("build.zig: attachProtocol", " ".join(found))
        self.assertTrue(any(line.startswith("src/main.zig:") for line in found), found)
        self.assertTrue(any(line.startswith("src/acp/:") for line in found), found)


if __name__ == "__main__":
    unittest.main()
