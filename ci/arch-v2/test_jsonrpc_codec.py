"""Checks for FXC-4087: the JSON-RPC codec is one file that imports only std.

`problems` lists what keeps CODEC from being the pure codec that TRANSPORT
uses: CODEC must exist, import only std and builtin, embed no file, and
declare the decoder and the encoder (OWN); TRANSPORT must not declare them
again. Imports come from Zig's own parser (scripts/zig_facts.py); declarations
and @embedFile are read from the code view, where comments and strings are
blank. The tests run it on this checkout, which must pass, and on planted
trees, which must each fail.
"""

from __future__ import annotations

import pathlib
import re
import subprocess
import tempfile
import unittest

from scripts import zig_facts

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
CODEC = "src/protocol/jsonrpc_codec.zig"
TRANSPORT = "src/acp/jsonrpc.zig"
ALLOWED_MODULES = frozenset({"std", "builtin"})
# The decoder of one frame and the encoder of JSON strings.
OWN = ("parseFrame", "writeJsonStr")

_EMBED = re.compile(r"@embedFile\s*\(")


def declares(code: str, name: str) -> bool:
    return re.search(rf"\bfn\s+{name}\s*\(", code) is not None


def problems(root: pathlib.Path) -> list[str]:
    resolved = root.resolve()
    codec_file = resolved / CODEC
    if not codec_file.is_file() or codec_file.is_symlink():
        return [f"{CODEC}: missing; the codec is its own regular file"]
    facts = zig_facts.read(resolved, [CODEC, TRANSPORT], code=True)
    found = []
    for path in (CODEC, TRANSPORT):
        if facts[path].error is not None:
            found.append(f"{path}: cannot be read: {facts[path].error}")
    if found:
        return found
    codec, transport = facts[CODEC], facts[TRANSPORT]
    for line, target in codec.imports:
        if target not in ALLOWED_MODULES:
            found.append(f'{CODEC}:{line}: @import("{target}"): the codec imports only std and builtin')
    code = codec.code or ""
    for call in _EMBED.finditer(code):
        found.append(f"{CODEC}:{code.count(chr(10), 0, call.start()) + 1}: @embedFile: the codec embeds no file")
    for name in OWN:
        if not declares(code, name):
            found.append(f"{CODEC}: declare fn {name}; the codec owns it")
        if declares(transport.code or "", name):
            found.append(f"{TRANSPORT}: declares fn {name}; use the codec's, not a second copy")
    return found


def git(root: pathlib.Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=root, check=True, capture_output=True)


class ThisCheckoutTests(unittest.TestCase):
    def test_the_codec_imports_only_std_and_owns_the_decoder_and_encoder(self) -> None:
        self.assertEqual([], problems(REPO_ROOT))


class PlantedTreeTests(unittest.TestCase):
    """Each test plants one mistake in a small tree and expects exactly it."""

    CLEAN_CODEC = (
        'const std = @import("std");\nconst builtin = @import("builtin");\n'
        "pub fn parseFrame() void {}\npub fn writeJsonStr() void {}\n"
    )
    CLEAN_TRANSPORT = (
        'const codec = @import("jsonrpc_codec.zig");\nconst io = @import("../core/shared/io.zig");\n'
        "pub const parseFrame = codec.parseFrame;\npub const writeJsonStr = codec.writeJsonStr;\n"
    )

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        git(self.root, "init", "-q")
        self.write(CODEC, self.CLEAN_CODEC)
        self.write(TRANSPORT, self.CLEAN_TRANSPORT)

    def write(self, path: str, text: str) -> None:
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text, encoding="utf-8")

    def assert_one(self, needle: str) -> None:
        found = problems(self.root)
        self.assertEqual(1, len(found), found)
        self.assertIn(needle, found[0])

    def test_the_clean_tree_passes(self) -> None:
        self.assertEqual([], problems(self.root))

    def test_a_tree_without_the_codec_fails(self) -> None:
        (self.root / CODEC).unlink()
        self.assert_one(f"{CODEC}: missing")

    def test_a_codec_that_is_a_link_fails(self) -> None:
        (self.root / CODEC).unlink()
        self.write("src/acp/real.zig", self.CLEAN_CODEC)
        (self.root / CODEC).symlink_to("real.zig")
        self.assert_one(f"{CODEC}: missing")

    def test_each_import_the_ticket_names_fails(self) -> None:
        for target in ("../core/hosts/target.zig", "../core/shared/io.zig", "../core/shared/text_utils.zig", "../core/shared/json_depth.zig"):
            with self.subTest(target=target):
                self.write(CODEC, self.CLEAN_CODEC + f'const x = @import("{target}");\n')
                self.assert_one(f'{CODEC}:5: @import("{target}")')

    def test_another_module_fails(self) -> None:
        for target in ("protocol", "fuzz_corpus", "build_options"):
            with self.subTest(target=target):
                self.write(CODEC, self.CLEAN_CODEC + f'test {{ _ = @import("{target}"); }}\n')
                self.assert_one(f'@import("{target}")')

    def test_a_sibling_file_fails(self) -> None:
        self.write(CODEC, self.CLEAN_CODEC + 'const types = @import("types.zig");\n')
        self.assert_one('@import("types.zig")')

    def test_an_embed_fails(self) -> None:
        self.write(CODEC, self.CLEAN_CODEC + 'const s = @embedFile(\n    "../protocol/spec/schema.json");\n')
        self.assert_one(f"{CODEC}:5: @embedFile")

    def test_an_import_in_a_comment_or_string_passes(self) -> None:
        self.write(CODEC, self.CLEAN_CODEC + '// @import("../core/shared/io.zig")\nconst t = "@embedFile(\\"x\\")";\n')
        self.assertEqual([], problems(self.root))

    def test_a_codec_without_the_decoder_or_encoder_fails(self) -> None:
        for name in OWN:
            with self.subTest(name=name):
                self.write(CODEC, self.CLEAN_CODEC.replace(f"pub fn {name}() void {{}}\n", ""))
                self.assert_one(f"{CODEC}: declare fn {name}")

    def test_a_name_only_in_a_comment_does_not_count(self) -> None:
        self.write(CODEC, self.CLEAN_CODEC.replace("pub fn parseFrame() void {}\n", "// pub fn parseFrame() void {}\n"))
        self.assert_one(f"{CODEC}: declare fn parseFrame")

    def test_a_second_copy_in_the_transport_fails(self) -> None:
        for name in OWN:
            with self.subTest(name=name):
                self.write(TRANSPORT, self.CLEAN_TRANSPORT.replace(f"pub const {name} = codec.{name};", f"pub fn {name}() void {{}}"))
                self.assert_one(f"{TRANSPORT}: declares fn {name}")


if __name__ == "__main__":
    unittest.main()
