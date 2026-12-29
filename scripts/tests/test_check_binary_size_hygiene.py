"""Tests for scripts/check_binary_size_hygiene.py."""

from __future__ import annotations

import contextlib
import io
import json
import pathlib
import tempfile
import unittest

from scripts import check_binary_size_hygiene as mod, zig_facts, zig_text

PINNED_STUBS: dict[str, str] = {
    "src/core/shared/text_utils.zig": (
        "pub const TerminalSafe = struct {\n"
        "    pub noinline fn format(\n"
        "        self: TerminalSafe,\n"
        "        writer: anytype,\n"
        "    ) void {\n"
        "        _ = self;\n"
        "        _ = writer;\n"
        "    }\n"
        "};\n"
    ),
    "src/core/agent/runtime/cache_warmer.zig": (
        "pub const OwnedBody = struct {\n"
        "    pub noinline fn deinit(self: *OwnedBody) void { _ = self; }\n"
        "};\n"
    ),
    "src/core/skills/skill_runtime.zig": (
        "const SkillPromptEntry = struct {\n"
        "    noinline fn deinit(self: SkillPromptEntry) void { _ = self; }\n"
        "};\n"
        "pub fn touch() void { var e: SkillPromptEntry = .{}; e.deinit(); }\n"
    ),
    "src/core/auth/credentials.zig": (
        "pub const Credential = struct {\n"
        "    pub noinline fn deinit(self: *Credential) void { _ = self; }\n"
        "};\n"
    ),
    "src/core/shared/io.zig": (
        "pub const VerifiedDir = struct {\n"
        "    pub noinline fn close(self: *VerifiedDir) void { _ = self; }\n"
        "};\n"
        "pub noinline fn awakeMilliTimestamp() i64 { return 0; }\n"
    ),
    "src/core/subagent/child_state.zig": (
        "pub const Registry = struct {\n"
        "    pub noinline fn deinit(self: *Registry) void { _ = self; }\n"
        "};\n"
    ),
    "src/core/session_manager/session.zig": (
        "pub const Page = struct {\n"
        "    pub noinline fn deinit(page: *Page) void { _ = page; }\n"
        "};\n"
    ),
    "src/core/shared/types.zig": "pub noinline fn freeImageAttachmentSlice() void {}\n",
    "src/core/gateway/model_catalog.zig": (
        "pub noinline fn freeModelCatalog(entries: anytype) void { _ = entries; }\n"
    ),
    "src/core/shared/profile_paths.zig": "pub noinline fn fxHomeParent() void {}\n",
}


def empty_baseline() -> dict[str, dict[str, int]]:
    return {rule: {} for rule in sorted(mod.RATCHET_RULES)}


class HygieneTestCase(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = pathlib.Path(scratch.name)
        (self.root / "src").mkdir()
        for rel, body in PINNED_STUBS.items():
            self.write_zig(rel, body)

    def write_zig(self, rel: str, content: str | bytes) -> pathlib.Path:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        data = content if isinstance(content, bytes) else content.encode("utf-8", "surrogateescape")
        path.write_bytes(data)
        return path

    def write_baseline_json(self, data: object, rel: str = "scripts/binary_size_hygiene_baseline.json") -> pathlib.Path:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        return path

    def run_cli(self, *args: str) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = mod.main([mod.PROGRAM, "--root", str(self.root), *args])
        return code, stdout.getvalue(), stderr.getvalue()

    def scan_rule(self, rule: str) -> list[tuple[str, int]]:
        return [(v.path, v.line) for v in mod.scan(self.root) if v.rule == rule]


class ZeroToleranceRuleTests(HygieneTestCase):
    def test_clean_pinned_stubs_have_zero_violations(self) -> None:
        self.assertEqual([], mod.scan(self.root))

    def test_std_math_big(self) -> None:
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            "pub fn bad1() void { _ = std.math.big.int; }\n"
            "pub fn bad2() void { _ = std . math . big; }\n"
            'pub fn ok() []const u8 { // std.math.big\n'
            '    const big_int = 1; _ = big_int; return "std.math.big";\n'
            "}\n"
            'test "skip" { _ = std.math.big; }\n',
        )
        self.assertEqual([("src/a.zig", 2), ("src/a.zig", 3)], self.scan_rule("std_math_big"))

    def test_std_smp_allocator(self) -> None:
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            "pub fn bad1() void { _ = std.heap.SmpAllocator; }\n"
            "pub fn bad2() void { _ = std.heap.smp_allocator; }\n"
            'pub fn ok() []const u8 { // SmpAllocator\n'
            '    const MySmpAllocator = 1; _ = MySmpAllocator; return "smp_allocator";\n'
            "}\n"
            'test "skip" { _ = std.heap.smp_allocator; }\n',
        )
        self.assertEqual([("src/a.zig", 2), ("src/a.zig", 3)], self.scan_rule("std_smp_allocator"))

    def test_fmt_b64_spec(self) -> None:
        self.write_zig(
            "src/a.zig",
            'pub const a = "v={b64}";\n'
            'pub const b = "v={b64e}";\n'
            "pub const c =\n"
            "    \\\\line {b64}\n"
            ";\n"
            '// "{b64}" in comment\n'
            'pub const ok1 = "escaped={{b64}}";\n'
            'pub const ok2 = "{s}";\n'
            'test "skip" { _ = "{b64e}"; }\n',
        )
        self.assertEqual([("src/a.zig", 1), ("src/a.zig", 2), ("src/a.zig", 4)], self.scan_rule("fmt_b64_spec"))

    def test_mem_utils_deinit_arena_by_value(self) -> None:
        self.write_zig(
            "src/a.zig",
            "pub fn f(mem_utils: anytype, a: anytype, p: anytype) void {\n"
            "    mem_utils.deinit_arena(a);\n"
            "    deinit_arena (a);\n"
            "    mem_utils.deinit_arena_ref(&a);\n"
            "    mem_utils.deinit_arena_ptr(p);\n"
            "    my_deinit_arena(a);\n"
            '    // deinit_arena(a)\n'
            '    _ = "deinit_arena(a)";\n'
            "}\n"
            'test "skip" { deinit_arena(1); }\n',
        )
        self.assertEqual([("src/a.zig", 2), ("src/a.zig", 3)], self.scan_rule("mem_utils_deinit_arena_by_value"))

    def test_release_mode_unsafe(self) -> None:
        self.write_zig(
            "src/a.zig",
            "pub fn f(m: anytype) void {\n"
            "    _ = m.ReleaseSmall;\n"
            "    _ = m.ReleaseFast;\n"
            "    _ = m.release_small;\n"
            "    _ = m.release_fast;\n"
            "    _ = m.ReleaseSafe;\n"
            "    _ = m.release_safe;\n"
            "    // ReleaseSmall\n"
            '    _ = "ReleaseFast";\n'
            "}\n"
            'test "skip" { _ = ReleaseSmall; }\n',
        )
        self.assertEqual(
            [("src/a.zig", 2), ("src/a.zig", 3), ("src/a.zig", 4), ("src/a.zig", 5)],
            self.scan_rule("release_mode_unsafe"),
        )

    def test_pinned_noinline_all_eleven_required(self) -> None:
        self.assertEqual(11, len(mod.PINNED_NOINLINE))
        for rel, body in PINNED_STUBS.items():
            with self.subTest(stripped=rel):
                self.write_zig(rel, body.replace("noinline ", ""))
                hits = self.scan_rule("pinned_noinline")
                expected = len(mod.PINNED_BY_PATH[rel])
                self.assertEqual([(rel, 1)] * expected, hits)
                self.write_zig(rel, body)

    def test_pinned_noinline_missing_file_and_test_only_decl(self) -> None:
        target = self.root / "src/core/shared/profile_paths.zig"
        target.unlink()
        self.assertEqual([("src/core/shared/profile_paths.zig", 1)], self.scan_rule("pinned_noinline"))

        # A pinned declaration hidden in a comment or string does not satisfy the rule.
        self.write_zig(
            "src/core/shared/profile_paths.zig",
            '// pub noinline fn fxHomeParent() void {}\n'
            'pub const s = "pub noinline fn fxHomeParent() void {}";\n',
        )
        self.assertEqual([("src/core/shared/profile_paths.zig", 1)], self.scan_rule("pinned_noinline"))

        # A private pinned declaration used only by tests is skipped as test code.
        self.write_zig(
            "src/core/skills/skill_runtime.zig",
            "const SkillPromptEntry = struct {\n"
            "    noinline fn deinit(self: SkillPromptEntry) void { _ = self; }\n"
            "};\n"
            'test "only" { var e: SkillPromptEntry = .{}; e.deinit(); }\n',
        )
        self.assertEqual(
            [("src/core/shared/profile_paths.zig", 1), ("src/core/skills/skill_runtime.zig", 1)],
            self.scan_rule("pinned_noinline"),
        )


class RatchetRuleTests(HygieneTestCase):
    def test_debug_trace_error_name(self) -> None:
        long_pad = "x" * 300
        self.write_zig(
            "src/a.zig",
            'const debug_trace = @import("debug_trace.zig");\n'
            "const trace = debug_trace;\n"
            "pub fn f(err: anyerror, ok: bool) void {\n"
            '    debug_trace.logf("s", "e={s}", .{@errorName(err)});\n'
            '    debug_trace.eventf("s", "ev", .{}, "e={s}", .{@errorName(err)});\n'
            '    trace.logf("s", "e={s}", .{if (ok) @errorName(err) else "none"});\n'
            f'    trace.eventf("s", "{long_pad}", .{{}}, "e={{s}}", .{{@errorName(err)}});\n'
            '    debug_trace.logf("s", "e={t}", .{err});\n'
            '    debug_trace.logf("s", "@errorName(err)", .{});\n'
            '    // debug_trace.logf("s", "{s}", .{@errorName(err)});\n'
            "}\n"
            'test "skip" { debug_trace.logf("s", "{s}", .{@errorName(error.Fail)}); }\n',
        )
        # Without a debug_trace import, `trace.logf` is ignored.
        self.write_zig(
            "src/other.zig",
            "pub fn g(trace: anytype, err: anyerror) void {\n"
            '    trace.logf("s", "{s}", .{@errorName(err)});\n'
            "}\n",
        )
        self.assertEqual(
            [("src/a.zig", 4), ("src/a.zig", 5), ("src/a.zig", 6), ("src/a.zig", 7)],
            self.scan_rule("debug_trace_error_name"),
        )

    def test_std_json_inner_parse(self) -> None:
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            "const json = std.json;\n"
            "pub fn f(alloc: anytype, src: anytype, opts: anytype, json_decode: anytype) void {\n"
            "    _ = std.json.innerParse(u8, alloc, src, opts);\n"
            "    _ = json.innerParse(u8, alloc, src, opts);\n"
            "    _ = std.json.innerParseFromValue(u8, alloc, src, opts);\n"
            "    _ = json_decode.innerParse(u8, alloc, src, opts);\n"
            "    _ = json_decode.text_only.innerParse(u8, alloc, src, opts);\n"
            "    // std.json.innerParse(u8)\n"
            '    _ = "json.innerParse(u8)";\n'
            "}\n"
            'test "skip" { _ = std.json.innerParse(u8); }\n',
        )
        self.write_zig(
            "src/core/shared/json_decode.zig",
            "pub fn f(json: anytype) void { _ = json.innerParse(u8); }\n",
        )
        self.assertEqual([("src/a.zig", 4), ("src/a.zig", 5)], self.scan_rule("std_json_inner_parse"))

    def test_set_runtime_safety_false(self) -> None:
        self.write_zig(
            "src/a.zig",
            "pub fn f() void {\n"
            "    @setRuntimeSafety(false);\n"
            "    @setRuntimeSafety( false );\n"
            "    @setRuntimeSafety(true);\n"
            "    // @setRuntimeSafety(false);\n"
            '    _ = "@setRuntimeSafety(false)";\n'
            "}\n"
            'test "skip" { @setRuntimeSafety(false); }\n',
        )
        self.assertEqual([("src/a.zig", 2), ("src/a.zig", 3)], self.scan_rule("set_runtime_safety_false"))

    def test_tag_name_errno_or_os(self) -> None:
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            'const builtin = @import("builtin");\n'
            "pub fn f(errno: anytype, target_os: anytype, os_tag: anytype, rc: anytype, e: anytype, kind: anytype) void {\n"
            "    _ = @tagName(errno);\n"
            "    _ = @tagName(target_os);\n"
            "    _ = @tagName(os_tag);\n"
            "    _ = @tagName(std.posix.errno(rc));\n"
            "    _ = @tagName(@as(std.posix.E, e));\n"
            "    _ = @tagName(@as(std.c.E, e));\n"
            "    _ = @tagName(@as(std.os.linux.E, e));\n"
            "    _ = @tagName(@as(std.Target.Os.Tag, e));\n"
            "    _ = @tagName(builtin.target.os.tag);\n"
            "    _ = @tagName(kind);\n"
            "    // @tagName(errno)\n"
            '    _ = "@tagName(os_tag)";\n'
            "}\n"
            'test "skip" { _ = @tagName(errno); }\n',
        )
        self.assertEqual(
            [("src/a.zig", line) for line in range(4, 12)],
            self.scan_rule("tag_name_errno_or_os"),
        )

    def test_raw_fmt_print(self) -> None:
        long_prefix = "p" * 280
        ok24 = "".join("{d}" for _ in range(24))
        bad25 = "".join("{d}" for _ in range(25))
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            'const debug_trace = @import("debug_trace.zig");\n'
            'pub const utf8_lead = "caf\u00e9 \u2014 \u2713";\n'
            "pub fn f(w: anytype, a: anytype, buf: anytype, fmt_rt: anytype, dyn: []const u8) !void {\n"
            '    try w.print("{s} {d} {x} {X} {c}", .{ "a", 1, 2, 3, 65 });\n'
            '    _ = try a.print("n={d}", .{1});\n'
            '    _ = try std.mem.print(buf, "x={s}", .{"ok"});\n'
            '    _ = try std.fmt.allocPrint(a, "{{escaped}} {d}", .{7});\n'
            '    _ = try std.fmt.bufPrint(buf, "c={c}", .{66});\n'
            '    _ = try a.allocator().print("id={d}", .{9});\n'
            f'    try w.print("{long_prefix}{{s}}", .{{"tail"}});\n'
            f'    try w.print("{ok24}", .{{}});\n'
            "    try w.print(\n"
            "        \\\\multi {s}\n"
            "    , .{\"v\"});\n"
            # Clean / excluded cases:
            '    try fmt_rt.print(w, "{s}", .{"ok"});\n'
            '    _ = returnFmt(try fmt_rt.allocPrint(a, "{d}", .{1}));\n'
            '    _ = try fmt_rt.bufPrint(buf, "{s}", .{"ok"});\n'
            '    std.debug.print("{s}", .{"ok"});\n'
            '    try debug_trace.print("{s}", .{"ok"});\n'
            '    try w.print("no placeholders", .{});\n'
            f'    try w.print("{bad25}", .{{}});\n'
            '    try w.print("{any}", .{1});\n'
            '    try w.print("{t}", .{error.E});\n'
            '    try w.print("{?d}", .{null});\n'
            '    try w.print("{d:0>2}", .{1});\n'
            "    try w.print(dyn, .{1});\n"
            '    try w.print("a=" ++ "{s}", .{"b"});\n'
            '    // w.print("{s}", .{"c"});\n'
            '    _ = "w.print(\\"{s}\\", .{\\"c\\"})";\n'
            "}\n"
            'test "skip" { try w.print("{s}", .{"t"}); }\n',
        )
        self.write_zig(
            "src/core/shared/fmt_rt.zig",
            'pub fn f(w: anytype) !void { try w.print("{s}", .{"ok"}); }\n',
        )
        self.write_zig(
            "src/protocol/msg.zig",
            'pub fn f(w: anytype) !void { try w.print("{s}", .{"ok"}); }\n',
        )
        self.assertEqual(
            [("src/a.zig", line) for line in (5, 6, 7, 8, 9, 10, 11, 12, 13)],
            self.scan_rule("raw_fmt_print"),
        )

    def test_raw_arena_parsed_deinit(self) -> None:
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            "pub const Holder = struct {\n"
            "    arena: std.heap.ArenaAllocator,\n"
            "    pub fn drop(self: *Holder) void {\n"
            "        self.arena.deinit();\n"
            "    }\n"
            "};\n"
            "pub fn bad(alloc: std.mem.Allocator, body: []const u8, mem_utils: anytype) !void {\n"
            "    var a1 = std.heap.ArenaAllocator.init(alloc);\n"
            "    defer a1.deinit();\n"
            "    var a2: std.heap.ArenaAllocator = .init(alloc);\n"
            "    errdefer a2.deinit();\n"
            "    var p1 = try std.json.parseFromSlice(u8, alloc, body, .{});\n"
            "    defer p1.deinit();\n"
            "    var p2: Parsed(u8) = undefined;\n"
            "    defer p2.deinit();\n"
            "    var w1: std.Io.Writer.Allocating = .init(alloc);\n"
            "    defer w1.deinit();\n"
            "    var w2 = try std.Io.Writer.Allocating.initCapacity(alloc, 16);\n"
            "    defer w2.deinit();\n"
            # Clean / non-matching cases:
            "    var leaky = try std.json.parseFromSliceLeaky(u8, alloc, body, .{});\n"
            "    leaky.deinit();\n"
            "    var list: std.ArrayList(u8) = .empty;\n"
            "    defer list.deinit(alloc);\n"
            "    var a3 = std.heap.ArenaAllocator.init(alloc);\n"
            "    defer mem_utils.deinit_arena_ref(&a3);\n"
            "    // a1.deinit();\n"
            '    _ = "a1.deinit()";\n'
            "}\n"
            "pub fn siblingScope(a1: anytype) void {\n"
            "    a1.deinit();\n"
            "}\n"
            'test "skip" {\n'
            "    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);\n"
            "    defer ta.deinit();\n"
            "}\n",
        )
        self.write_zig(
            "src/core/shared/mem_utils.zig",
            'const std = @import("std");\n'
            "pub fn f(alloc: std.mem.Allocator) void {\n"
            "    var a = std.heap.ArenaAllocator.init(alloc);\n"
            "    a.deinit();\n"
            "}\n",
        )
        self.write_zig(
            "src/protocol/msg.zig",
            'const std = @import("std");\n'
            "pub fn f(alloc: std.mem.Allocator) void {\n"
            "    var a = std.heap.ArenaAllocator.init(alloc);\n"
            "    a.deinit();\n"
            "}\n",
        )
        self.assertEqual(
            [("src/a.zig", line) for line in (5, 10, 12, 14, 16, 18, 20)],
            self.scan_rule("raw_arena_parsed_deinit"),
        )

    def test_queued_prompt_by_value(self) -> None:
        self.write_zig(
            "src/a.zig",
            "pub fn b1(job: QueuedPrompt) void { _ = job; }\n"
            "pub fn b2(x: u8, job: worker_runtime.QueuedPrompt) void { _ = x; _ = job; }\n"
            "pub fn b3(\n"
            "    comptime job: QueuedPrompt,\n"
            ") void { _ = job; }\n"
            "pub fn ok1(job: *const QueuedPrompt) void { _ = job; }\n"
            "pub fn ok2(job: *QueuedPrompt) void { _ = job; }\n"
            "pub fn ok3(job: ?*const QueuedPrompt) void { _ = job; }\n"
            "pub fn ok4(job: ?*QueuedPrompt) void { _ = job; }\n"
            "pub fn ok5(job: []const QueuedPrompt) void { _ = job; }\n"
            "pub fn ok6(job: []QueuedPrompt) void { _ = job; }\n"
            "pub fn ok7(job: [2]QueuedPrompt) void { _ = job; }\n"
            "pub fn ok8() QueuedPrompt { return undefined; }\n"
            "// pub fn commented(job: QueuedPrompt) void {}\n"
            'pub const s = "fn quoted(job: QueuedPrompt) void";\n'
            'test "skip" { _ = struct { fn t(job: QueuedPrompt) void { _ = job; } }; }\n',
        )
        self.assertEqual(
            [("src/a.zig", 1), ("src/a.zig", 2), ("src/a.zig", 3)],
            self.scan_rule("queued_prompt_by_value"),
        )

    def test_transitive_test_only_helper_skipped_but_shared_helper_checked(self) -> None:
        self.write_zig(
            "src/a.zig",
            'const std = @import("std");\n'
            "fn leafTestOnly() void { _ = std.math.big; }\n"
            "fn midTestOnly() void { leafTestOnly(); }\n"
            "fn sharedHelper() void { _ = std.math.big; }\n"
            "pub fn entry() void { sharedHelper(); }\n"
            'test "uses both" { midTestOnly(); sharedHelper(); }\n',
        )
        self.assertEqual([("src/a.zig", 4)], self.scan_rule("std_math_big"))


class CliAndBaselineTests(HygieneTestCase):
    def test_missing_baseline_and_init_flags(self) -> None:
        code, _, err = self.run_cli()
        self.assertEqual(1, code)
        self.assertIn("missing", err)

        code, _, err = self.run_cli("--write")
        self.assertEqual(1, code)
        self.assertIn("--init", err)

        code, _, _ = self.run_cli("--init")
        self.assertEqual(2, code)

        code, _, _ = self.run_cli("--unknown-flag")
        self.assertEqual(2, code)

        code, _, _ = self.run_cli("--check-baseline-against", "old.json", "--write")
        self.assertEqual(2, code)

    def test_init_write_and_round_trip(self) -> None:
        self.write_zig("src/a.zig", "pub fn f() void { @setRuntimeSafety(false); }\n")
        code, out, err = self.run_cli("--init", "--write")
        self.assertEqual(0, code, err)
        self.assertIn("Wrote initial baseline", out)

        baseline_file = self.root / mod.BASELINE
        raw = baseline_file.read_text(encoding="utf-8")
        self.assertTrue(raw.endswith("\n"))
        parsed = json.loads(raw)
        self.assertEqual(list(sorted(mod.RATCHET_RULES)), list(parsed.keys()))
        self.assertEqual({"src/a.zig": 1}, parsed["set_runtime_safety_false"])
        self.assertEqual({}, parsed["raw_fmt_print"])
        self.assertEqual(json.dumps(parsed, indent=2, sort_keys=True) + "\n", raw)

        code, out, err = self.run_cli()
        self.assertEqual(0, code, err)
        self.assertEqual("", out)
        self.assertEqual("", err)

    def test_ratchet_increase_decrease_and_write_refusal(self) -> None:
        self.write_zig("src/a.zig", "pub fn f() void { @setRuntimeSafety(false); }\n")
        self.run_cli("--init", "--write")

        # Add a second violation: default fails, --write refuses and keeps baseline intact.
        self.write_zig(
            "src/a.zig",
            "pub fn f() void { @setRuntimeSafety(false); @setRuntimeSafety(false); }\n",
        )
        code, _, err = self.run_cli()
        self.assertEqual(1, code)
        self.assertIn("src/a.zig:1: [set_runtime_safety_false]", err)
        self.assertIn("(fix:", err)

        code, _, err = self.run_cli("--write")
        self.assertEqual(1, code)
        self.assertIn("refusing --write", err)
        kept = mod.read_baseline(self.root / mod.BASELINE)
        self.assertEqual({"src/a.zig": 1}, kept["set_runtime_safety_false"])

        # Move the 1 violation from a.zig to b.zig: default fails (b.zig grew), --write accepts (total 1 <= 1).
        self.write_zig("src/a.zig", "pub fn f() void {}\n")
        self.write_zig("src/b.zig", "pub fn g() void { @setRuntimeSafety(false); }\n")
        code, _, err = self.run_cli()
        self.assertEqual(1, code)
        self.assertIn("src/b.zig", err)

        code, _, err = self.run_cli("--write")
        self.assertEqual(0, code, err)
        moved = mod.read_baseline(self.root / mod.BASELINE)
        self.assertEqual({"src/b.zig": 1}, moved["set_runtime_safety_false"])

        # Drop to 0: default passes with --write note; --write drops 0-count entry.
        self.write_zig("src/b.zig", "pub fn g() void {}\n")
        code, out, err = self.run_cli()
        self.assertEqual(0, code, err)
        self.assertIn("--write", out)
        code, _, err = self.run_cli("--write")
        self.assertEqual(0, code, err)
        tightened = mod.read_baseline(self.root / mod.BASELINE)
        self.assertEqual({}, tightened["set_runtime_safety_false"])

    def test_write_refuses_when_zero_tolerance_fires(self) -> None:
        self.write_baseline_json(empty_baseline())
        self.write_zig("src/a.zig", "pub fn f() void { _ = std.math.big; }\n")
        code, _, err = self.run_cli("--write")
        self.assertEqual(1, code)
        self.assertIn("[std_math_big]", err)

    def test_check_baseline_against(self) -> None:
        old = empty_baseline()
        old["raw_fmt_print"] = {"src/a.zig": 3}
        old_path = self.write_baseline_json(old, "old.json")

        same = empty_baseline()
        same["raw_fmt_print"] = {"src/b.zig": 3}
        self.write_baseline_json(same)
        code, _, err = self.run_cli("--check-baseline-against", str(old_path))
        self.assertEqual(0, code, err)

        lower = empty_baseline()
        lower["raw_fmt_print"] = {"src/a.zig": 2}
        self.write_baseline_json(lower)
        code, _, err = self.run_cli("--check-baseline-against", str(old_path))
        self.assertEqual(0, code, err)

        higher = empty_baseline()
        higher["raw_fmt_print"] = {"src/a.zig": 2, "src/b.zig": 2}
        self.write_baseline_json(higher)
        code, _, err = self.run_cli("--check-baseline-against", str(old_path))
        self.assertEqual(1, code)
        self.assertIn("raw_fmt_print", err)
        self.assertIn("3 to 4", err)

        # Added or removed rule key fails.
        extra = empty_baseline()
        extra["bogus_rule"] = {}
        self.write_baseline_json(extra)
        code, _, _ = self.run_cli("--check-baseline-against", str(old_path))
        self.assertEqual(1, code)

        removed = empty_baseline()
        del removed["raw_fmt_print"]
        self.write_baseline_json(removed)
        code, _, _ = self.run_cli("--check-baseline-against", str(old_path))
        self.assertEqual(1, code)

    def test_invalid_baseline_json_variants(self) -> None:
        bad_payloads: list[tuple[str, str]] = [
            ("syntax", "{not json"),
            ("list", "[]"),
            ("missing_rule", "{}"),
            ("unknown_rule", json.dumps({**empty_baseline(), "extra": {}})),
            ("negative", json.dumps({**empty_baseline(), "raw_fmt_print": {"src/a.zig": -1}})),
            ("bool", json.dumps({**empty_baseline(), "raw_fmt_print": {"src/a.zig": True}})),
            ("float", json.dumps({**empty_baseline(), "raw_fmt_print": {"src/a.zig": 1.5}})),
            ("string", json.dumps({**empty_baseline(), "raw_fmt_print": {"src/a.zig": "1"}})),
            ("non_dict_rule", json.dumps({**empty_baseline(), "raw_fmt_print": []})),
            ("duplicate_key", json.dumps(empty_baseline())[:-1] + ', "raw_fmt_print": {}}'),
        ]
        baseline_file = self.root / mod.BASELINE
        baseline_file.parent.mkdir(parents=True, exist_ok=True)
        for label, payload in bad_payloads:
            with self.subTest(case=label):
                baseline_file.write_text(payload, encoding="utf-8")
                code, _, err = self.run_cli()
                self.assertEqual(1, code, payload)
                self.assertIn(mod.PROGRAM, err)

    def test_parse_error_hard_fails(self) -> None:
        self.write_baseline_json(empty_baseline())
        self.write_zig("src/broken.zig", "const x = ;\n")
        with self.assertRaises(zig_facts.FactsError):
            mod.scan(self.root)
        code, _, err = self.run_cli()
        self.assertEqual(1, code)
        self.assertIn("broken.zig", err)
        self.assertNotIn("Traceback", err)

    def test_non_utf8_bytes_do_not_crash(self) -> None:
        self.write_baseline_json(empty_baseline())
        self.write_zig("src/raw.zig", b'pub const x = "bad \xff byte";\npub fn f() void { _ = std.math.big; }\n')
        code, _, err = self.run_cli()
        self.assertEqual(1, code)
        self.assertIn("[std_math_big]", err)


class FixTests(HygieneTestCase):
    def test_fix_rewrites_simple_and_preserves_complex(self) -> None:
        original = (
            'const debug_trace = @import("debug_trace.zig");\n'
            "const trace = debug_trace;\n"
            "pub fn f(err: anyerror, other: anyerror, n: usize, ok: bool, part: []const u8) void {\n"
            '    debug_trace.logf("s", "err={s}", .{@errorName(err)});\n'
            '    debug_trace.logf("s", "caf\u00e9 {{s}} \\u{73} n={d} err={s}", .{ n, @errorName(err) });\n'
            '    debug_trace.eventf("s", "ev", .{}, "a={s} b={s}", .{ @errorName(err), @errorName(other) });\n'
            '    trace.logf("s", "t={s}", .{@errorName(err)});\n'
            # Complex cases that must stay untouched:
            '    debug_trace.logf("s", "e={s}", .{if (ok) @errorName(err) else "none"});\n'
            '    debug_trace.logf("s", part ++ " e={s}", .{@errorName(err)});\n'
            '    debug_trace.logf(\n'
            '        "s",\n'
            '        "e={s}",\n'
            "        .{@errorName(err)},\n"
            "    );\n"
            '    debug_trace.logf("s", "e={any}", .{@errorName(err)});\n'
            '    debug_trace.logf("s", "e={s}", .{@errorName(err) ++ @errorName(other)});\n'
            '    debug_trace.logf("s", "a={s} b={s}", .{@errorName(err)});\n'
            "}\n"
            'test "skip" {\n'
            '    debug_trace.logf("s", "e={s}", .{@errorName(error.Fail)});\n'
            "}\n"
        )
        expected = (
            'const debug_trace = @import("debug_trace.zig");\n'
            "const trace = debug_trace;\n"
            "pub fn f(err: anyerror, other: anyerror, n: usize, ok: bool, part: []const u8) void {\n"
            '    debug_trace.logf("s", "err={t}", .{err});\n'
            '    debug_trace.logf("s", "caf\u00e9 {{s}} \\u{73} n={d} err={t}", .{ n, err });\n'
            '    debug_trace.eventf("s", "ev", .{}, "a={t} b={t}", .{ err, other });\n'
            '    trace.logf("s", "t={t}", .{err});\n'
            # Complex cases that must stay untouched:
            '    debug_trace.logf("s", "e={s}", .{if (ok) @errorName(err) else "none"});\n'
            '    debug_trace.logf("s", part ++ " e={s}", .{@errorName(err)});\n'
            '    debug_trace.logf(\n'
            '        "s",\n'
            '        "e={s}",\n'
            "        .{@errorName(err)},\n"
            "    );\n"
            '    debug_trace.logf("s", "e={any}", .{@errorName(err)});\n'
            '    debug_trace.logf("s", "e={s}", .{@errorName(err) ++ @errorName(other)});\n'
            '    debug_trace.logf("s", "a={s} b={s}", .{@errorName(err)});\n'
            "}\n"
            'test "skip" {\n'
            '    debug_trace.logf("s", "e={s}", .{@errorName(error.Fail)});\n'
            "}\n"
        )
        target = self.write_zig("src/a.zig", original)
        baseline = empty_baseline()
        baseline["debug_trace_error_name"] = {"src/a.zig": 10}
        self.write_baseline_json(baseline)

        code, out, err = self.run_cli("--fix")
        self.assertEqual(0, code, err)
        self.assertIn("Rewrote 4 debug_trace @errorName call(s) across 1 file(s)", out)
        self.assertEqual(expected, zig_text.read(target))
        self.assertEqual(len(zig_text.lines(expected)), len(zig_text.lines(zig_text.read(target))))

        # Running --fix again is a no-op.
        code2, out2, err2 = self.run_cli("--fix")
        self.assertEqual(0, code2, err2)
        self.assertIn("Rewrote 0 debug_trace @errorName call(s) across 0 file(s)", out2)

    def test_fix_preserves_non_utf8_bytes(self) -> None:
        raw = (
            b'const debug_trace = @import("debug_trace.zig");\n'
            b'pub const blob = "\xff";\n'
            b'pub fn f(err: anyerror) void { debug_trace.logf("s", "e={s}", .{@errorName(err)}); }\n'
        )
        want = (
            b'const debug_trace = @import("debug_trace.zig");\n'
            b'pub const blob = "\xff";\n'
            b'pub fn f(err: anyerror) void { debug_trace.logf("s", "e={t}", .{err}); }\n'
        )
        target = self.write_zig("src/raw.zig", raw)
        self.write_baseline_json(empty_baseline())
        code, _, err = self.run_cli("--fix")
        self.assertEqual(0, code, err)
        self.assertEqual(want, target.read_bytes())


class CheckedInBaselineFormatTests(unittest.TestCase):
    def test_checked_in_baseline_is_canonical(self) -> None:
        path = mod.REPO_ROOT / mod.BASELINE
        parsed = mod.read_baseline(path)
        raw = path.read_text(encoding="utf-8")
        canonical = json.dumps(parsed, indent=2, sort_keys=True) + "\n"
        self.assertEqual(canonical, raw)
        for rule, counts in parsed.items():
            for rel, count in counts.items():
                self.assertGreater(count, 0, f"{rule}[{rel}] should omit zero-count entries")


if __name__ == "__main__":
    unittest.main()
