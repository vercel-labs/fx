import { execFileSync, spawnSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { describe, expect, test } from "bun:test";
import { allowlist, type AllowRule, ruleNames, unusedRuleFindings } from "./render-lab/direct-write-rules";

const repoRoot = join(import.meta.dir, "..", "..");
const auditScript = join(import.meta.dir, "render-lab", "audit-direct-writes.ts");

// The audit reads every Zig file under src/, about 1.4 million lines in
// December 2026, and grows with the tree. It walks the third of them that
// name a primitive and took about 2 s idle, 4.5 s with twice as many busy
// processes as CPUs, as a loaded CI runner has, and 10 s with four times as
// many, past Bun's 5 s default. 30 s leaves room for a busier runner, a larger
// tree, and the stale-name test's two runs.
const REPOSITORY_AUDIT_TIMEOUT_MS = 30_000;
// Each fixture is an audit of its own, a Bun process. Thirty of them took
// 2.5 s idle and up to 4.4 s with four times as many busy processes as CPUs,
// near Bun's 5 s default.
const FIXTURE_AUDITS_TIMEOUT_MS = 30_000;

type Fixture = {
  name: string;
  path: string;
  source: string;
  accepted: boolean;
  /** For a rejected fixture: the function the audit must name for the write. */
  functionName?: string;
  /** For a rejected fixture with `functionName`: each primitive the audit must report in that function. */
  primitives?: string[];
};

function writeSource(root: string, path: string, source: string): void {
  const fullPath = join(root, path);
  mkdirSync(join(fullPath, ".."), { recursive: true });
  writeFileSync(fullPath, `${source.trim()}\n`);
}

function writeFrameCommit(root: string, writes = 1, layout: "a line each" | "one line" = "a line each"): void {
  const write = "_ = shell.stdout_file.writeStreaming(io, &.{}, &.{bytes}, 1);";
  const body = layout === "a line each"
    ? `    ${write}\n`.repeat(writes)
    : `    ${Array(writes).fill(write).join(" ")}\n`;
  writeSource(root, "src/ui/transcript/io.zig", `fn writeFrameBytes(shell: anytype, bytes: []const u8) void {\n${body}}`);
}

function runFixture(fixture: Fixture): ReturnType<typeof spawnSync> {
  const root = mkdtempSync(join(tmpdir(), "fx-direct-write-audit-"));
  try {
    writeFrameCommit(root);
    writeSource(root, fixture.path, fixture.source);
    return spawnSync("bun", [auditScript, "--repo-root", root], {
      cwd: repoRoot,
      encoding: "utf8",
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

/** Whether the audit's diagnostics name the function, with each primitive, or with any primitive when none is given. */
function namesFunction(stderr: string, functionName: string, primitives: string[] | undefined): boolean {
  if (primitives === undefined) return stderr.includes(` function=${functionName} primitive=`);
  return primitives.every((primitive) => stderr.includes(` function=${functionName} primitive=${primitive}: `));
}

/** The names of the fixtures that the audit does not accept or reject as each expects. */
function failedFixtures(fixtures: Fixture[]): string[] {
  const failed: string[] = [];
  for (const fixture of fixtures) {
    const result = runFixture(fixture);
    const stderr = String(result.stderr);
    const held = fixture.accepted
      ? result.status === 0 && String(result.stdout).includes("frame_commit=1")
      : result.status !== 0 && stderr.includes(`unclassified_direct_write ${fixture.path}`) &&
        (fixture.functionName === undefined || namesFunction(stderr, fixture.functionName, fixture.primitives));
    if (!held) failed.push(fixture.name);
  }
  return failed;
}

/** The primitives whose names hold a shorter primitive's name, each with the one it holds. */
const longerPrimitives = [
  { name: "stdio_acquisition_write", holds: "stdio_acquisition" },
  { name: "buffered_stdio_acquisition", holds: "stdio_acquisition" },
  { name: "buffered_stdio_write", holds: "stdio_write" },
] as const;

type LongerPrimitive = (typeof longerPrimitives)[number]["name"];

/** The code that makes each of `longerPrimitives`, in a function or at the top level. */
const longerPrimitiveCode: Record<LongerPrimitive, { inFunction: (name: string) => string; topLevel?: string }> = {
  stdio_acquisition_write: {
    inFunction: (name) => `pub fn ${name}(io: std.Io) void { const out = std.Io.File.stdout(); out.writeStreamingAll(io, "leak") catch {}; }`,
    topLevel: `const out = std.Io.File.stdout(); const leak = out.writeStreamingAll(std.testing.io, "leak") catch {};`,
  },
  buffered_stdio_acquisition: {
    inFunction: (name) => `pub fn ${name}(stdout: std.Io.File, io: std.Io) void { var buf: [64]u8 = undefined; _ = std.Io.File.Writer.initStreaming(stdout, io, &buf); }`,
    topLevel: `var buf: [64]u8 = undefined; const leak = std.Io.File.Writer.initStreaming(std.Io.File.stdout(), std.testing.io, &buf);`,
  },
  buffered_stdio_write: {
    inFunction: (name) => `pub fn ${name}(shell: anytype) void { shell.flush_writer(); }`,
  },
};

/**
 * Code that makes `primitive` in the code that `entry` covers: the first
 * function that its pattern names, a function it matches, or the top level.
 */
function longerPrimitiveFixture(entry: AllowRule, primitive: LongerPrimitive): Fixture {
  const pattern = entry.functionName.source.slice(1, -1);
  const plain = pattern === "<top-level>" || /^[A-Za-z_][A-Za-z0-9_]*$/.test(pattern);
  const functionName = entry.names?.[0] ?? (plain ? pattern : entry.functionName.test("rogue") ? "rogue" : undefined);
  if (functionName === undefined) throw new Error(`no fixture for the function pattern ${pattern} of ${entry.path}`);
  const code = longerPrimitiveCode[primitive];
  const line = functionName === "<top-level>" ? code.topLevel : code.inFunction(functionName);
  if (line === undefined) throw new Error(`no top-level fixture for ${primitive} in ${entry.path}`);
  return {
    name: `${primitive} in ${entry.path} ${functionName}`,
    path: entry.path,
    accepted: false,
    functionName,
    primitives: [primitive],
    source: [`const std = @import("std");`, line].join("\n"),
  };
}

type StdoutHandle = "a handle the function made" | "a struct's stdout file" | "a parameter named stdout";

/**
 * A buffered writer or a write of stdout, read through `unwrap`, an
 * optional's `.?` or a pointer's `.*`, in the function `rogue`. The audit
 * reads text, not types, so a handle the function made takes either.
 */
function unwrappedStdoutFixture(
  handle: StdoutHandle,
  unwrap: ".?" | ".*",
  call: "initStreaming" | "writeStreamingAll",
): Fixture {
  const fileType = unwrap === ".?" ? "?std.Io.File" : "*const std.Io.File";
  const name = { "a handle the function made": "out", "a struct's stdout file": "self.stdout_file", "a parameter named stdout": "stdout" };
  const target = `${name[handle]}${unwrap}`;
  const use = call === "initStreaming"
    ? [`var buf: [64]u8 = undefined;`, `_ = std.Io.File.Writer.initStreaming(${target}, io, &buf);`]
    : [`${target}.writeStreamingAll(io, "leak") catch {};`];
  const body = (indent: string) => use.map((line) => `${indent}${line}`);
  const lines = {
    "a handle the function made": [`fn rogue(io: std.Io) void {`, `    const out = std.Io.File.stdout();`, ...body("    "), `}`],
    "a struct's stdout file": [
      `const Shell = struct {`,
      `    stdout_file: ${fileType},`,
      `    fn rogue(self: *Shell, io: std.Io) void {`,
      ...body("        "),
      `    }`,
      `};`,
    ],
    "a parameter named stdout": [`fn rogue(stdout: ${fileType}, io: std.Io) void {`, ...body("    "), `}`],
  }[handle];
  return {
    name: `a ${call} of ${handle}, read through ${unwrap}`,
    path: "src/core/buffered_writers.zig",
    accepted: false,
    functionName: "rogue",
    primitives: [call === "initStreaming" ? "buffered_stdio_acquisition" : "stdio_write"],
    source: [`const std = @import("std");`, ...lines].join("\n"),
  };
}

// The .zig files under `root` whose text holds one of `needles`, each with
// its text. A search of the raw bytes skips the other files before any
// decoding (FXC-4260); each needle is ASCII, so it finds the same files.
function zigSourcesNaming(root: string, needles: readonly string[]): Array<{ path: string; source: string }> {
  const files: Array<{ path: string; source: string }> = [];
  const visit = (dir: string): void => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) {
        visit(path);
      } else if (entry.isFile() && entry.name.endsWith(".zig")) {
        const bytes = readFileSync(path);
        if (!needles.some((needle) => bytes.indexOf(needle) >= 0)) continue;
        files.push({
          path: relative(repoRoot, path),
          source: bytes.toString("utf8"),
        });
      }
    }
  };
  visit(root);
  return files.sort((a, b) => a.path.localeCompare(b.path));
}

describe("tui: direct-write audit", () => {
  test("classifies the real repository with one frame commit", () => {
    const output = execFileSync(
      "bun",
      [auditScript, "--repo-root", repoRoot, "--inventory"],
      { cwd: repoRoot, encoding: "utf8" },
    );
    expect(output).toContain("frame_commit=1");
    expect(output).toContain("unclassified=0");
    expect(output).toContain("path=src/ui/transcript/io.zig");
    expect(output).toContain("category=acp_protocol_transport");
    expect(output).toContain("category=subprocess_protocol_transport");
    expect(output).toMatch(
      /path=src\/core\/terminal\/native_session\.zig .*function=acceptMarker .*category=subprocess_protocol_transport/,
    );
    expect(output).toMatch(
      /path=src\/core\/terminal\/native_session\.zig .*function=runLauncher .*category=subprocess_protocol_transport/,
    );
    expect(output).toContain("path=src/core/app/app_entry_runtime.zig");
    expect(output).toContain("function=writeRealStdout");
  }, REPOSITORY_AUDIT_TIMEOUT_MS);

  test("accepts owned forms and rejects unowned acquisition or writes", () => {
    const fixtures: Fixture[] = [
      {
        name: "terminal probe",
        path: "src/ui/shell_runtime.zig",
        accepted: true,
        source: `const std = @import("std");
          fn queryCursorPosition() !void {
            const stdout = std.Io.File.stdout();
            try stdout.writeStreamingAll(io, "\\x1b[6n");
          }`,
      },
      {
        name: "stdout terminal probe for help and session lists",
        path: "src/core/shared/terminal_env.zig",
        accepted: true,
        source: `const std = @import("std");
          fn stdoutIsTerminal() bool {
            return std.c.isatty(std.posix.STDOUT_FILENO) != 0;
          }`,
      },
      {
        name: "tmux history reset outside the frame",
        path: "src/ui/shell_runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn clearTmuxScreenAndHistory() !void {
            const stdout_file = std.Io.File.stdout();
            try stdout_file.writeStreamingAll(io, "\\x1b[3J");
          }`,
      },
      {
        name: "ordinary file output",
        path: "src/core/files/write.zig",
        accepted: true,
        source: `fn writeFile(file: anytype, bytes: []const u8) !void {
          try file.writeStreamingAll(io, bytes);
        }`,
      },
      {
        name: "local stdout alias",
        path: "src/core/unexpected/local.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak(bytes: []const u8) !void {
            const output = std.Io.File.stdout();
            try output.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "stdout function-value alias",
        path: "src/core/unexpected/stdout-function-alias.zig",
        accepted: false,
        source: `const std = @import("std");
          const acquireOutput = std.Io.File.stdout;
          fn leak(bytes: []const u8) !void {
            const output = acquireOutput();
            try output.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "stderr function-value alias with renamed handle",
        path: "src/core/unexpected/stderr-function-alias.zig",
        accepted: false,
        source: `const std = @import("std");
          const acquireError = std.Io.File.stderr;
          fn leak(bytes: []const u8) !void {
            const diagnostic = acquireError();
            try diagnostic.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "renamed stored stdout handle",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          const terminalOutput = std.Io.File.stdout();
          fn leak(bytes: []const u8) !void {
            const renamed = terminalOutput;
            try renamed.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "direct stdout function-value alias call in allowlisted owner",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          const acquireOutput = std.Io.File.stdout;
          fn leak(bytes: []const u8) !void {
            try acquireOutput().writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "stored stdout handle",
        path: "src/core/unexpected/stored.zig",
        accepted: false,
        source: `const std = @import("std");
          const Runtime = struct { stdout_file: std.Io.File = std.Io.File.stdout() };`,
      },
      {
        name: "buffered stdout",
        path: "src/core/unexpected/buffered.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak() void {
            const output = std.Io.File.stdout();
            var buffer: [64]u8 = undefined;
            _ = std.Io.File.Writer.initStreaming(output, io, &buffer);
          }`,
      },
      {
        name: "fixed descriptor",
        path: "src/core/unexpected/fd.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak(bytes: []const u8) void {
            _ = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr, bytes.len);
          }`,
      },
      {
        name: "interactive write",
        path: "src/ui/leak.zig",
        accepted: false,
        source: `fn leak(shell: anytype, bytes: []const u8) !void {
          try shell.stdout_file.writeStreamingAll(io, bytes);
        }`,
      },
      {
        name: "debug print",
        path: "src/core/unexpected/debug.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak() void { std.debug.print("leak", .{}); }`,
      },
      {
        name: "debug print in a test whose name and text hold braces",
        path: "src/core/shared/brace_test.zig",
        accepted: true,
        source: `const std = @import("std");
          test "a URL joined to the next one by \`}\`" {
            const joined = "https://a.com}https://b.com"; // }
            const close = '}';
            const text =
              \\\\}
            ;
            errdefer std.debug.print("{s} {c} {s}\\n", .{ joined, close, text });
          }`,
      },
      {
        name: "debug print after a test whose text holds an open brace",
        path: "src/core/unexpected/after_brace_test.zig",
        accepted: false,
        source: `const std = @import("std");
          test "brace text" {
            const open = "{";
            _ = open;
          }
          fn leak() void { std.debug.print("leak", .{}); }`,
      },
      {
        name: "stdout in a function whose signature comment holds an open brace",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn rogue(
            // returns {handle}
            x: usize,
          ) void {
            _ = x;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "debug print in a test whose name holds an escaped quote",
        path: "src/core/shared/escaped_test.zig",
        accepted: true,
        source: `const std = @import("std");
          test "checks \\"shared\\": false" {
            std.debug.print("inside test\\n", .{});
          }`,
      },
      {
        name: "stdout in a function whose signature string holds an open brace",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn rogue(
            x: @TypeOf("{"),
          ) void {
            _ = x;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a function whose signature character literal holds an open brace",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn rogue(
            x: @TypeOf('{'),
          ) void {
            _ = x;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "debug print in a test whose name ends in an escaped backslash",
        path: "src/core/shared/backslash_test.zig",
        accepted: true,
        source: `const std = @import("std");
          test "ends with \\\\" {
            std.debug.print("inside test\\n", .{});
          }`,
      },
      {
        name: "debug print in the production note of the subagent tool host",
        path: "src/core/subagent/tool_host.zig",
        accepted: false,
        source: `const std = @import("std");
          const LeftoverDrops = struct {
            fn note(self: *LeftoverDrops) void {
              _ = self;
              std.debug.print("leak", .{});
            }
          };`,
      },
      {
        name: "stdout in a noinline function of the transcript runtime",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          const TranscriptRuntime = struct {
            pub noinline fn init() TranscriptRuntime {
              const s = std.Io.File.stdout();
              _ = s;
              return .{};
            }
          };`,
      },
      {
        name: "stdout in an inline function of the transcript runtime",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          pub inline fn rogue() void {
            _ = std.Io.File.stdout();
          }`,
      },
      {
        name: "stdout in an export function of the transcript runtime",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          export fn rogue() callconv(.c) void {
            _ = std.Io.File.stdout();
          }`,
      },
      {
        name: "stored stdout handle after an extern prototype",
        path: "src/ui/transcript/runtime.zig",
        accepted: true,
        source: `const std = @import("std");
          extern "c" fn write(
            fd: c_int,
          ) isize;
          const Holder = struct {
            stdout_file: std.Io.File = std.Io.File.stdout(),
          };`,
      },
      {
        name: "stdout in a function with an inline struct parameter",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn rogue(
            options: struct { width: usize },
          ) void {
            _ = options;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a function with a struct parameter over several lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn rogue(
            options: struct {
              width: usize,
            },
          ) void {
            _ = options;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a function whose error set return type spans lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          fn rogue(
            x: usize,
          ) error{
            Bad,
          }!void {
            _ = x;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "debug print in the production run of a detached stop job",
        path: "src/tools/shell/shell.zig",
        accepted: false,
        source: `const std = @import("std");
          const DetachedStopJob = struct {
            fn run(self: *DetachedStopJob) void {
              _ = self;
              std.debug.print("leak", .{});
            }
          };`,
      },
    ];

    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads a signature whose inline types declare methods, nest parentheses, or break lines", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a function whose struct return type spans lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue(
            x: usize,
          ) struct {
            width: usize,
          } {
            _ = x;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        // zig fmt keeps "} {" on one line, which hides a type brace read as
        // the body's; here the body's brace has a line of its own.
        name: "stdout in a function whose packed struct return type nests its backing type three deep",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue() packed struct(std.meta.Int(.unsigned, @bitSizeOf(u32))) {
            width: u32,
          }
          {
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a function whose struct return type declares a method",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue() struct {
            fn helper() void {}
          } {
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a function whose struct parameter declares a method",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue(
            options: struct {
              fn helper() void {}
            },
          ) void {
            _ = options;
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        // "struct" starts its line, so only the line break parts it from "packed".
        name: "stdout in a function whose return type breaks the line between packed and struct",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `fn rogue() packed`,
          `struct {`,
          `    width: u8,`,
          `}`,
          `{`,
          `    const s = std.Io.File.stdout();`,
          `    _ = s;`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stdout in a function whose union(enum(...)) return type spans its parentheses over lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue() union(enum(
            u8
          )) {
            width: u8,
          }
          {
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a function whose return type puts packed, struct, (u32) and its brace on lines of their own",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `fn rogue() packed`,
          `struct`,
          `(u32)`,
          `{`,
          `    width: u32,`,
          `}`,
          `{`,
          `    const s = std.Io.File.stdout();`,
          `    _ = s;`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads a method of an inline struct as a function of its own, then the function around it", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a function after a method of a struct in its body",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue(items: []u32) void {
            std.mem.sort(u32, items, {}, struct {
              fn lessThan(_: void, a: u32, b: u32) bool {
                return a < b;
              }
            }.lessThan);
            const s = std.Io.File.stdout();
            _ = s;
          }`,
      },
      {
        name: "stdout in a method of a function's inline struct return type",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        source: `const std = @import("std");
          fn rogue() struct {
            pub fn helper() void {
              const s = std.Io.File.stdout();
              _ = s;
            }
          } {
            return .{};
          }`,
      },
      {
        name: "stdout in a method of a function's inline struct parameter type",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        source: `const std = @import("std");
          fn rogue(
            options: struct {
              pub fn helper() void {
                const s = std.Io.File.stdout();
                _ = s;
              }
            },
          ) void {
            _ = options;
          }`,
      },
      {
        name: "stdout in a method of an extern prototype's packed struct parameter that nests its backing type three deep",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        source: `const std = @import("std");
          extern "c" fn rogue(
            options: packed struct(std.meta.Int(.unsigned, @bitSizeOf(u32))) {
              width: u32,
              fn helper() void {
                const s = std.Io.File.stdout();
                _ = s;
              }
            },
          ) void;`,
      },
      {
        name: "stored stdout handle after an extern prototype whose struct parameter declares a method",
        path: "src/ui/transcript/runtime.zig",
        accepted: true,
        source: `const std = @import("std");
          extern "c" fn write(
            options: struct {
              fn helper() void {}
            },
          ) isize;
          const Holder = struct {
            stdout_file: std.Io.File = std.Io.File.stdout(),
          };`,
      },
      {
        // A signature's line belongs to its function, not to the top level,
        // whose stored handles the transcript runtime may keep.
        name: "stdout as a field default of a function's inline struct return type",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: `const std = @import("std");
          fn rogue() struct {
            out: std.Io.File = std.Io.File.stdout(),
          } {
            return .{};
          }`,
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("names every line of a prototype after the prototype, its last line included, and no line after it", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a field default of a one-line extern prototype's struct parameter",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `extern "c" fn rogue(x: extern struct { fd: c_int = std.Io.File.stdout().handle }) void;`,
          `pub fn use() void {`,
          `    rogue(.{});`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stdout on the last line of an extern prototype over several lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `extern "c" fn rogue(`,
          `    x: c_int,`,
          `) align(@intFromBool(@TypeOf(std.Io.File.stdout()) == std.Io.File)) void;`,
        ].join("\n"),
      },
      {
        // The ask presenter's init may keep stdout, so the prototype must not take its name.
        name: "stdout in a one-line extern prototype of a local struct in the ask presenter's init",
        path: "src/ui/ask_presentation.zig",
        accepted: false,
        functionName: "helper",
        source: [
          `const std = @import("std");`,
          `pub fn init() void {`,
          `    const Local = struct {`,
          `        extern "c" fn helper(x: extern struct { fd: c_int = std.Io.File.stdout().handle }) void;`,
          `    };`,
          `    _ = Local;`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stored stdout handle on the line after a one-line extern prototype",
        path: "src/ui/transcript/runtime.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `extern "c" fn write(fd: c_int, bytes: [*]const u8, len: usize) isize;`,
          `const Holder = struct {`,
          `    stdout_file: std.Io.File = std.Io.File.stdout(),`,
          `};`,
        ].join("\n"),
      },
      {
        name: "stdout that the ask presenter's init keeps after a local struct's one-line extern prototype",
        path: "src/ui/ask_presentation.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `pub fn init() void {`,
          `    const Local = struct {`,
          `        extern "c" fn write(fd: c_int, bytes: [*]const u8, len: usize) isize;`,
          `    };`,
          `    _ = Local;`,
          `    const out = std.Io.File.stdout();`,
          `    _ = out;`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads the stdio names of every function around a line, as a local struct's method can use them", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout through the ask presenter init's alias in a local struct's method",
        path: "src/ui/ask_presentation.zig",
        accepted: false,
        functionName: "helper",
        primitives: ["stdio_acquisition", "stdio_write"],
        source: [
          `const std = @import("std");`,
          `pub fn init(io: std.Io) void {`,
          `    const out = std.Io.File.stdout;`,
          `    const Local = struct {`,
          `        fn helper(io2: std.Io) void {`,
          `            const h = out();`,
          `            h.writeStreamingAll(io2, "leak") catch {};`,
          `        }`,
          `    };`,
          `    Local.helper(io);`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // Zig reads a container's declarations in any order, so a method above a
  // declaration can use it; a function's own names it can use only below them.
  test("reads a container's stdio names in all of the container, above their declaration too", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout through a top-level alias declared below the function that uses it",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition", "stdio_write"],
        source: [
          `const std = @import("std");`,
          `fn rogue(io: std.Io) void {`,
          `    const h = out();`,
          `    h.writeStreamingAll(io, "leak") catch {};`,
          `}`,
          `const out = std.Io.File.stdout;`,
        ].join("\n"),
      },
      {
        name: "stdout through a local struct's alias declared below the method that uses it, in the ask presenter's init",
        path: "src/ui/ask_presentation.zig",
        accepted: false,
        functionName: "helper",
        primitives: ["stdio_acquisition", "stdio_write"],
        source: [
          `const std = @import("std");`,
          `pub fn init(io: std.Io) void {`,
          `    const Local = struct {`,
          `        fn helper(io2: std.Io) void {`,
          `            const h = out();`,
          `            h.writeStreamingAll(io2, "leak") catch {};`,
          `        }`,
          `        const out = std.Io.File.stdout;`,
          `    };`,
          `    Local.helper(io);`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stdout through a chain of container aliases, each declared below its use",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition", "stdio_write"],
        source: [
          `const std = @import("std");`,
          `fn rogue(io: std.Io) void {`,
          `    const h = second();`,
          `    h.writeStreamingAll(io, "leak") catch {};`,
          `}`,
          `const second = first;`,
          `const first = std.Io.File.stdout;`,
        ].join("\n"),
      },
      {
        // A block's name ends with the block, so a write above the function's
        // own stdout handle of the same name is not to stdout.
        name: "a file write in a block above the ask presenter init's stdout handle of the same name",
        path: "src/ui/ask_presentation.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `pub fn init(file: std.Io.File, io: std.Io) void {`,
          `    {`,
          `        const h = file;`,
          `        h.writeStreamingAll(io, "saved") catch {};`,
          `    }`,
          `    const h = std.Io.File.stdout();`,
          `    _ = h;`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // zig fmt refuses these one-line layouts, but the audit does not rely on zig fmt.
  test("reads every fn on a line, and names each part of the line after the function open over it", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a method of a one-line struct at the top level",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        source: [
          `const std = @import("std");`,
          `const Holder = struct { pub fn helper() void { const s = std.Io.File.stdout(); _ = s; } };`,
        ].join("\n"),
      },
      {
        name: "stdout in a method of a method's inline struct type, all on one line",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "inner",
        source: [
          `const std = @import("std");`,
          `fn rogue() struct { fn helper() struct { fn inner() void { const s = std.Io.File.stdout(); _ = s; } } { return .{}; } } { return .{}; }`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);

    // A write before a one-line method and a write after it, on the method's line, belong to the function around it.
    const result = runFixture({
      name: "stdio before, in, and after a one-line method of a local struct",
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      source: [
        `const std = @import("std");`,
        `fn rogue() void {`,
        `    const a = std.Io.File.stdout(); const Local = struct { fn helper() void { const b = std.Io.File.stderr(); _ = b; } }; const c = std.Io.File.stderr(); _ = .{ a, c }; _ = Local;`,
        `}`,
      ].join("\n"),
    });
    const unclassified = String(result.stderr)
      .split("\n")
      .flatMap((line) => /^unclassified_direct_write (\S+) (function=\S+) primitive=/.exec(line)?.slice(1, 3).join(" ") ?? []);
    expect({ failed: result.status !== 0, unclassified }).toEqual({
      failed: true,
      unclassified: [
        "src/ui/transcript/runtime.zig:3 function=rogue",
        "src/ui/transcript/runtime.zig:3 function=helper",
        "src/ui/transcript/runtime.zig:3 function=rogue",
      ],
    });
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("names each part of a line across a prototype's end, a function right after a body, and a struct parameter's method", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a function after a one-line extern prototype on its line",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `extern "c" fn write(fd: c_int) isize; fn rogue() void { const s = std.Io.File.stdout(); _ = s; }`,
        ].join("\n"),
      },
      {
        name: "stdout at the top level after a one-line extern prototype on its line",
        path: "src/ui/ask_presentation.zig",
        accepted: false,
        functionName: "<top-level>",
        source: [
          `const std = @import("std");`,
          `extern "c" fn write(fd: c_int) isize; const s = std.Io.File.stdout();`,
        ].join("\n"),
      },
      {
        name: "stdout in a function that starts right at the brace closing another",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `fn quiet() void {}fn rogue() void { const s = std.Io.File.stdout(); _ = s; }`,
        ].join("\n"),
      },
      {
        name: "stdout in a function after its one-line struct parameter's method",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `fn rogue(x: struct { fn helper() void {} }) void { _ = x; const s = std.Io.File.stdout(); _ = s; }`,
        ].join("\n"),
      },
      {
        name: "stdout in a one-line struct parameter's method",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        source: [
          `const std = @import("std");`,
          `fn rogue(x: struct { fn helper() void { const s = std.Io.File.stdout(); _ = s; } }) void { _ = x; }`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("skips a test block wherever on a line it starts and ends, and no code beside it", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a function after a one-line test on its line",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `test "t" {} fn rogue() void { const s = std.Io.File.stdout(); _ = s; }`,
        ].join("\n"),
      },
      {
        name: "stdout in a function that starts on the line closing a test",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `test "t" {`,
          `    _ = 1;`,
          `} fn rogue() void {`,
          `    const s = std.Io.File.stdout();`,
          `    _ = s;`,
          `}`,
        ].join("\n"),
      },
      {
        name: "debug print in a test that starts after a function on its line",
        path: "src/core/shared/one_line_test.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `fn quiet() void {} test "t" { std.debug.print("in a test\\n", .{}); }`,
        ].join("\n"),
      },
      {
        name: "debug print in a local struct's method in a test",
        path: "src/core/shared/method_test.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `test "t" {`,
          `    const Local = struct {`,
          `        fn helper() void {`,
          `            std.debug.print("in a test\\n", .{});`,
          `        }`,
          `    };`,
          `    Local.helper();`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads every assignment and reports every primitive in a part of a line", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout through the second assignment on a line of the ask presenter's init, in a local struct's method",
        path: "src/ui/ask_presentation.zig",
        accepted: false,
        functionName: "helper",
        primitives: ["stdio_write"],
        source: [
          `const std = @import("std");`,
          `pub fn init() void {`,
          `    const x = 1; const out = std.Io.File.stdout(); const Local = struct { fn helper(io2: std.Io) void { out.writeStreamingAll(io2, "leak") catch {}; } };`,
          `    _ = .{ x, Local };`,
          `}`,
        ].join("\n"),
      },
      {
        name: "debug print beside the stdout that the ask presenter's init keeps",
        path: "src/ui/ask_presentation.zig",
        accepted: false,
        functionName: "init",
        primitives: ["debug_print"],
        source: [
          `const std = @import("std");`,
          `pub fn init() void { const s = std.Io.File.stdout(); std.debug.print("leak\\n", .{}); _ = s; }`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads only code, not a comment or a string", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a comment after a one-line function of the ask presenter",
        path: "src/ui/ask_presentation.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `pub fn init() void {} // std.Io.File.stdout()`,
        ].join("\n"),
      },
      {
        name: "debug print in a string at the top level",
        path: "src/core/unexpected/help_text.zig",
        accepted: true,
        source: `const help = "call std.debug.print(...) to debug";`,
      },
      {
        name: "stdout in a string in a one-line function",
        path: "src/core/unexpected/function_text.zig",
        accepted: true,
        source: `fn quiet() void { _ = "std.Io.File.stdout()"; }`,
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("names a function whose return type is a labeled block or whose name is in quotes", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout in a one-line function whose return type is a labeled block",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `fn rogue() blk: { break :blk void; } { const s = std.Io.File.stdout(); _ = s; }`,
        ].join("\n"),
      },
      {
        name: "stdout in a function whose labeled block return type spans lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        source: [
          `const std = @import("std");`,
          `fn rogue() blk: {`,
          `    break :blk void;`,
          `} {`,
          `    const s = std.Io.File.stdout();`,
          `    _ = s;`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stdout in a one-line struct's method whose name is in quotes",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        source: [
          `const std = @import("std");`,
          `const Holder = struct { pub fn @"helper"() void { const s = std.Io.File.stdout(); _ = s; } };`,
        ].join("\n"),
      },
      {
        name: "stdout in a function whose name in quotes holds a brace",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "odd{name",
        source: [
          `const std = @import("std");`,
          `fn @"odd{name"() void {`,
          `    const s = std.Io.File.stdout();`,
          `    _ = s;`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("keeps a container's stdio names in it, so a sibling's handle of the same name hides no later write", () => {
    expect(failedFixtures([{
      name: "a write through a handle that an acquirer below it makes, beside a sibling's handle of the same name",
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      functionName: "rogue",
      primitives: ["stdio_write"],
      source: [
        `const std = @import("std");`,
        `const A = struct {`,
        `    const x = std.Io.File.stdout();`,
        `};`,
        `const B = struct {`,
        `    fn rogue(io: std.Io) void {`,
        `        z.writeStreamingAll(io, "leak") catch {};`,
        `    }`,
        `    const z = y();`,
        `    const y = x;`,
        `    const x = std.Io.File.stdout;`,
        `};`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("keeps a container's stdio names out of a function beside it, so a file parameter of the same name is no stdio", () => {
    expect(failedFixtures([{
      name: "a write to a file parameter named as a struct's stdout handle",
      path: "src/ui/transcript/runtime.zig",
      accepted: true,
      source: [
        `const std = @import("std");`,
        `const A = struct {`,
        `    const h = std.Io.File.stdout();`,
        `};`,
        `fn regularFile(h: std.Io.File, io: std.Io) !void {`,
        `    try h.writeStreamingAll(io, "not stdout");`,
        `}`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A block outside a function, such as `blk: {` or `comptime {`, is no
  // container: its names are visible below their declaration, in it alone.
  test("reads the stdio names of a block outside a function, in the block alone", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout through a top-level labeled block's alias, in a method of the struct the block returns",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition_write"],
        source: [
          `const std = @import("std");`,
          `const S = blk: {`,
          `    const out = std.Io.File.stdout;`,
          `    break :blk struct {`,
          `        fn rogue(io: std.Io) void {`,
          `            out().writeStreamingAll(io, "leak") catch {};`,
          `        }`,
          `    };`,
          `};`,
        ].join("\n"),
      },
      {
        name: "a write through a top-level labeled block's stdout handle, in a method of the struct the block returns",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_write"],
        source: [
          `const std = @import("std");`,
          `const S = blk: {`,
          `    const out = std.Io.File.stdout();`,
          `    break :blk struct {`,
          `        fn rogue(io: std.Io) void {`,
          `            out.writeStreamingAll(io, "leak") catch {};`,
          `        }`,
          `    };`,
          `};`,
        ].join("\n"),
      },
      {
        name: "stdout through a labeled block's alias in a struct, in a method of the struct the block returns",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition_write"],
        source: [
          `const std = @import("std");`,
          `const Outer = struct {`,
          `    const Inner = blk: {`,
          `        const out = std.Io.File.stdout;`,
          `        break :blk struct {`,
          `            fn rogue(io: std.Io) void {`,
          `                out().writeStreamingAll(io, "leak") catch {};`,
          `            }`,
          `        };`,
          `    };`,
          `};`,
        ].join("\n"),
      },
      {
        name: "a write through a stdout handle in a top-level comptime block",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "<top-level>",
        primitives: ["stdio_write"],
        source: [
          `const std = @import("std");`,
          `const io: std.Io = undefined;`,
          `comptime {`,
          `    const out = std.Io.File.stdout();`,
          `    out.writeStreamingAll(io, "leak") catch {};`,
          `}`,
        ].join("\n"),
      },
      {
        name: "a write to a file parameter named as the stdout handle of a block beside the one it is in",
        path: "src/ui/transcript/runtime.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `const A = blk: {`,
          `    const h = std.Io.File.stdout();`,
          `    _ = h;`,
          `    break :blk u8;`,
          `};`,
          `const B = blk: {`,
          `    break :blk struct {`,
          `        fn regularFile(h: std.Io.File, io: std.Io) !void {`,
          `            try h.writeStreamingAll(io, "not stdout");`,
          `        }`,
          `    };`,
          `};`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("opens a container whose header's parentheses span lines", () => {
    const fixtures: Fixture[] = [
      {
        name: "stdout through an alias below the method of a packed struct whose backing type is on its own line",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        primitives: ["stdio_acquisition_write"],
        source: [
          `const std = @import("std");`,
          `const Packed = packed struct(`,
          `    u32`,
          `) {`,
          `    bits: u32,`,
          `    fn helper(io: std.Io) void {`,
          `        out().writeStreamingAll(io, "leak") catch {};`,
          `    }`,
          `    const out = std.Io.File.stdout;`,
          `};`,
        ].join("\n"),
      },
      {
        name: "stdout through an alias below the method of a union whose tag type spans lines",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "helper",
        primitives: ["stdio_acquisition_write"],
        source: [
          `const std = @import("std");`,
          `const Tagged = union(enum(`,
          `    u8`,
          `)) {`,
          `    a: u8,`,
          `    b: u16,`,
          `    fn helper(io: std.Io) void {`,
          `        out().writeStreamingAll(io, "leak") catch {};`,
          `    }`,
          `    const out = std.Io.File.stdout;`,
          `};`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A test's code is no part of a type's header, whatever its lines hold, so
  // a call that a line with a brace opens and a later line closes changes no
  // header's parentheses.
  test("keeps a test's code out of the header of a type whose parentheses span lines", () => {
    const afterTest = (callLines: string[]): string => [
      `const std = @import("std");`,
      `fn foo(_: anytype) void {}`,
      `const Packed = packed struct(blk: {`,
      `    const T = struct {`,
      `        test "t" {`,
      ...callLines,
      `            _ = x;`,
      `        }`,
      `    };`,
      `    _ = T;`,
      `    break :blk u32;`,
      `}) {`,
      `    bits: u32,`,
      `    fn rogue(io: std.Io) void {`,
      `        out().writeStreamingAll(io, "leak") catch {};`,
      `    }`,
      `    const out = std.Io.File.stdout;`,
      `};`,
    ].join("\n");
    const fixtures: Fixture[] = [
      {
        name: "stdout through an alias below the method, after a test whose call opens on a line with a brace",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition_write"],
        source: afterTest([
          `            const x = .{ .a = 1 }; _ = foo(`,
          `                1,`,
          `            );`,
        ]),
      },
      {
        name: "stdout through an alias below the method, after a test whose call opens on a line of its own",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition_write"],
        source: afterTest([
          `            const x = .{ .a = 1 };`,
          `            _ = foo(`,
          `                1,`,
          `            );`,
        ]),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("opens a container whose brace is on the line after its keyword", () => {
    expect(failedFixtures([{
      name: "stdout through an alias below the method of a struct whose brace is on its own line",
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      functionName: "rogue",
      primitives: ["stdio_acquisition_write"],
      source: [
        `const std = @import("std");`,
        `const S = struct`,
        `{`,
        `    fn rogue(io: std.Io) void {`,
        `        out().writeStreamingAll(io, "leak") catch {};`,
        `    }`,
        `    const out = std.Io.File.stdout;`,
        `};`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("checks every buffered writer on a line, not only the first", () => {
    expect(failedFixtures([{
      name: "a buffered stdout writer after a buffered file writer on one line",
      path: "src/core/buffered_writers.zig",
      accepted: false,
      functionName: "rogue",
      primitives: ["buffered_stdio_acquisition"],
      source: [
        `const std = @import("std");`,
        `fn rogue(io: std.Io, file: std.Io.File) void {`,
        `    const out = std.Io.File.stdout();`,
        `    var b1: [64]u8 = undefined;`,
        `    var b2: [64]u8 = undefined;`,
        `    _ = std.Io.File.Writer.initStreaming(file, io, &b1); _ = std.Io.File.Writer.initStreaming(out, io, &b2);`,
        `}`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A buffered writer takes its file by its last name, as a write does.
  test("checks a buffered writer of a stdio handle that a path or a handle's own name gives", () => {
    const fixtures: Fixture[] = [
      {
        name: "a buffered writer of a struct's stdout file, read through self",
        path: "src/core/buffered_writers.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["buffered_stdio_acquisition"],
        source: [
          `const std = @import("std");`,
          `const Shell = struct {`,
          `    stdout_file: std.Io.File,`,
          `    fn rogue(self: *Shell, io: std.Io) void {`,
          `        var buf: [64]u8 = undefined;`,
          `        _ = std.Io.File.Writer.initStreaming(self.stdout_file, io, &buf);`,
          `    }`,
          `};`,
        ].join("\n"),
      },
      {
        name: "a buffered writer of a parameter named stdout",
        path: "src/core/buffered_writers.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["buffered_stdio_acquisition"],
        source: [
          `const std = @import("std");`,
          `fn rogue(stdout: std.Io.File, io: std.Io) void {`,
          `    var buf: [64]u8 = undefined;`,
          `    _ = std.Io.File.Writer.initStreaming(stdout, io, &buf);`,
          `}`,
        ].join("\n"),
      },
      {
        name: "a buffered writer of a struct's log file, read through self",
        path: "src/core/buffered_writers.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `const Logger = struct {`,
          `    log_file: std.Io.File,`,
          `    fn open(self: *Logger, io: std.Io) void {`,
          `        var buf: [64]u8 = undefined;`,
          `        _ = std.Io.File.Writer.initStreaming(self.log_file, io, &buf);`,
          `    }`,
          `};`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // An optional's unwrap or a pointer's dereference reads the handle that
  // its name holds, for a buffered writer and a write alike.
  test("checks a buffered writer and a write of a stdio handle read through .? or .*", () => {
    const fixtures: Fixture[] = [];
    for (const handle of ["a handle the function made", "a struct's stdout file", "a parameter named stdout"] as const) {
      for (const unwrap of [".?", ".*"] as const) {
        for (const call of ["initStreaming", "writeStreamingAll"] as const) fixtures.push(unwrappedStdoutFixture(handle, unwrap, call));
      }
    }
    expect(fixtures).toHaveLength(12);
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A name that holds a stdio handle read through a path, an optional's
  // unwrap, or a pointer's dereference is a stdio handle too.
  test("checks a buffered writer and a write of a name that holds a stdio handle read through a path, .?, or .*", () => {
    const fixtures: Fixture[] = [];
    const sources = [
      { source: "out.?", lines: [`fn rogue(io: std.Io) void {`, `    const out: ?std.Io.File = std.Io.File.stdout();`] },
      { source: "stdout.*", lines: [`fn rogue(stdout: *const std.Io.File, io: std.Io) void {`] },
      { source: "self.stdout_file", lines: [`const Shell = struct { stdout_file: std.Io.File };`, `fn rogue(self: *Shell, io: std.Io) void {`] },
      { source: "self.stdout_file.?", lines: [`const Shell = struct { stdout_file: ?std.Io.File };`, `fn rogue(self: *Shell, io: std.Io) void {`] },
    ];
    for (const { source, lines } of sources) {
      for (const call of ["initStreaming", "writeStreamingAll"] as const) {
        const use = call === "initStreaming"
          ? [`    var buf: [64]u8 = undefined;`, `    _ = std.Io.File.Writer.initStreaming(h, io, &buf);`]
          : [`    h.writeStreamingAll(io, "leak") catch {};`];
        fixtures.push({
          name: `a ${call} of a name that holds ${source}`,
          path: "src/core/buffered_writers.zig",
          accepted: false,
          functionName: "rogue",
          primitives: [call === "initStreaming" ? "buffered_stdio_acquisition" : "stdio_write"],
          source: [`const std = @import("std");`, ...lines, `    const h = ${source};`, ...use, `}`].join("\n"),
        });
      }
    }
    fixtures.push({
      name: "a write of a name that holds a struct's log file, read through .?",
      path: "src/core/buffered_writers.zig",
      accepted: true,
      source: [
        `const std = @import("std");`,
        `const Logger = struct { log_file: ?std.Io.File };`,
        `fn open(self: *Logger, io: std.Io) void {`,
        `    const h = self.log_file.?;`,
        `    h.writeStreamingAll(io, "log") catch {};`,
        `}`,
      ].join("\n"),
    });
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A writer that a struct takes for its stdout or stderr is delegated
  // however the code reads it: by a path, an optional's unwrap, or a
  // pointer's dereference.
  test("checks a delegated writer read through a path, .?, or .*", () => {
    const fixtures: Fixture[] = ["writer", "self.writer", "self.writer.?", "writer.*", "self.writer.?.*"].map((path) => ({
      name: `a stdout writer delegated through ${path}`,
      path: "src/core/buffered_writers.zig",
      accepted: false,
      functionName: "rogue",
      primitives: ["writer_delegation"],
      source: [
        `const std = @import("std");`,
        `const Sinks = struct { stdout: *std.Io.Writer };`,
        `fn rogue(${path.startsWith("self.") ? "self" : "writer"}: anytype) Sinks {`,
        `    return .{ .stdout = &${path}.interface };`,
        `}`,
      ].join("\n"),
    }));
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // An acquirer read through a path, an address, or a pointer's dereference
  // is an acquirer too, by its last name. The stdout acquirer is the struct's
  // own, in a file whose top level may hold one, so only the function's use
  // of it is unowned.
  test("checks an acquirer read through a path, an address, or .*", () => {
    const acquirerFixture = (name: string, body: string[], primitives: string[]): Fixture => ({
      name,
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      functionName: "rogue",
      primitives,
      source: [
        `const std = @import("std");`,
        `const S = struct {`,
        `    const out = std.Io.File.stdout;`,
        `    fn rogue(io: std.Io) void {`,
        ...body.map((line) => `        ${line}`),
        `    }`,
        `};`,
      ].join("\n"),
    });
    const fixtures: Fixture[] = [
      acquirerFixture(
        "a call of a name that holds a struct's acquirer, read through a path",
        [`const f = S.out;`, `f().writeStreamingAll(io, "leak") catch {};`],
        ["stdio_acquisition", "stdio_acquisition_write"],
      ),
      acquirerFixture(
        "a write of a name that holds a call of a struct's acquirer, read through a path",
        [`const h = S.out();`, `h.writeStreamingAll(io, "leak") catch {};`],
        ["stdio_acquisition", "stdio_write"],
      ),
      acquirerFixture(
        "a call through .* of a pointer to a struct's acquirer",
        [`const p = &S.out;`, `p.*().writeStreamingAll(io, "leak") catch {};`],
        ["stdio_acquisition", "stdio_acquisition_write"],
      ),
      {
        name: "a call of a name that holds a struct's other function, read through a path",
        path: "src/ui/transcript/runtime.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `const S = struct {`,
          `    const out = std.Io.File.stdout;`,
          `    fn logFile() std.Io.File {`,
          `        return undefined;`,
          `    }`,
          `    fn open(io: std.Io) void {`,
          `        const f = S.logFile;`,
          `        f().writeStreamingAll(io, "log") catch {};`,
          `    }`,
          `};`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A pointer to a stdio handle, taken with `&`, holds that handle, so a
  // write or a buffered writer through it, read with `.*` or not, is one of
  // the handle.
  test("checks a buffered writer and a write through a pointer to a stdio handle", () => {
    const fixtures: Fixture[] = [];
    const sources = [
      { source: "&out", lines: [`fn rogue(io: std.Io) void {`, `    const out = std.Io.File.stdout();`] },
      { source: "&self.stdout_file", lines: [`const Shell = struct { stdout_file: std.Io.File };`, `fn rogue(self: *Shell, io: std.Io) void {`] },
      { source: "&stdout.?", lines: [`fn rogue(stdout: ?std.Io.File, io: std.Io) void {`] },
    ];
    for (const { source, lines } of sources) {
      for (const target of ["p", "p.*"] as const) {
        for (const call of ["initStreaming", "writeStreamingAll"] as const) {
          const use = call === "initStreaming"
            ? [`    var buf: [64]u8 = undefined;`, `    _ = std.Io.File.Writer.initStreaming(${target}, io, &buf);`]
            : [`    ${target}.writeStreamingAll(io, "leak") catch {};`];
          fixtures.push({
            name: `a ${call} of ${target}, where p holds ${source}`,
            path: "src/core/buffered_writers.zig",
            accepted: false,
            functionName: "rogue",
            primitives: [call === "initStreaming" ? "buffered_stdio_acquisition" : "stdio_write"],
            source: [`const std = @import("std");`, ...lines, `    const p = ${source};`, ...use, `}`].join("\n"),
          });
        }
      }
    }
    fixtures.push({
      name: "a write through a pointer to a struct's log file",
      path: "src/core/buffered_writers.zig",
      accepted: true,
      source: [
        `const std = @import("std");`,
        `const Logger = struct { log_file: std.Io.File };`,
        `fn open(self: *Logger, io: std.Io) void {`,
        `    const p = &self.log_file;`,
        `    p.*.writeStreamingAll(io, "log") catch {};`,
        `}`,
      ].join("\n"),
    });
    expect(fixtures).toHaveLength(13);
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A pointer to an acquirer, or to the handle a call of one gives, holds
  // what the acquirer or the handle holds, also when it is taken directly
  // from `std.Io.File`. A pointer the struct holds is the struct's own, in a
  // file whose top level may hold one, so only the function's use of it is
  // unowned.
  test("checks a pointer taken with & to std.Io.File's acquirer, its call, or a struct acquirer's call", () => {
    const structFixture = (name: string, pointer: string, body: string[], primitives: string[]): Fixture => ({
      name,
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      functionName: "rogue",
      primitives,
      source: [
        `const std = @import("std");`,
        `const S = struct {`,
        `    const out = std.Io.File.stdout;`,
        `    const p = ${pointer};`,
        `    fn rogue(io: std.Io) void {`,
        ...body.map((line) => `        ${line}`),
        `    }`,
        `};`,
      ].join("\n"),
    });
    const fixtures: Fixture[] = [];
    for (const stream of ["stdout", "stderr"] as const) {
      const pointer = `&std.Io.File.${stream}`;
      fixtures.push(
        structFixture(
          `a call through .* of a struct's ${pointer}`,
          pointer,
          [`p.*().writeStreamingAll(io, "leak") catch {};`],
          ["stdio_acquisition_write"],
        ),
        structFixture(
          `a write of a name that holds a call through .* of a struct's ${pointer}`,
          pointer,
          [`const h = p.*();`, `h.writeStreamingAll(io, "leak") catch {};`],
          ["stdio_acquisition", "stdio_write"],
        ),
      );
    }
    for (const pointer of ["&std.Io.File.stdout()", "&S.out()"]) {
      for (const target of ["p", "p.*"] as const) {
        fixtures.push(
          structFixture(
            `a write of ${target}, where the struct's p holds ${pointer}`,
            pointer,
            [`${target}.writeStreamingAll(io, "leak") catch {};`],
            ["stdio_write"],
          ),
          structFixture(
            `a buffered writer of ${target}, where the struct's p holds ${pointer}`,
            pointer,
            [`var buf: [64]u8 = undefined;`, `_ = std.Io.File.Writer.initStreaming(${target}, io, &buf);`],
            ["buffered_stdio_acquisition"],
          ),
        );
      }
    }
    for (const target of ["p", "p.*"] as const) {
      for (const call of ["initStreaming", "writeStreamingAll"] as const) {
        const use = call === "initStreaming"
          ? [`    var buf: [64]u8 = undefined;`, `    _ = std.Io.File.Writer.initStreaming(${target}, io, &buf);`]
          : [`    ${target}.writeStreamingAll(io, "leak") catch {};`];
        fixtures.push({
          name: `a ${call} of ${target}, where p holds &std.Io.File.stdout()`,
          path: "src/core/buffered_writers.zig",
          accepted: false,
          functionName: "rogue",
          primitives: ["stdio_acquisition", call === "initStreaming" ? "buffered_stdio_acquisition" : "stdio_write"],
          source: [
            `const std = @import("std");`,
            `fn rogue(io: std.Io) void {`,
            `    const p = &std.Io.File.stdout();`,
            ...use,
            `}`,
          ].join("\n"),
        });
      }
    }
    fixtures.push({
      name: "a write through a pointer to a call of a struct's other function",
      path: "src/ui/transcript/runtime.zig",
      accepted: true,
      source: [
        `const std = @import("std");`,
        `const S = struct {`,
        `    const out = std.Io.File.stdout;`,
        `    fn logFile() std.Io.File {`,
        `        return undefined;`,
        `    }`,
        `    fn open(io: std.Io) void {`,
        `        const p = &S.logFile();`,
        `        p.writeStreamingAll(io, "log") catch {};`,
        `    }`,
        `};`,
      ].join("\n"),
    });
    expect(fixtures).toHaveLength(17);
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  // A rule names whole primitives, so a rule for a stdio acquisition or write
  // allows no longer primitive that holds its name unless it names that one
  // too: an acquisition and a write on one line are one site,
  // `stdio_acquisition_write`, and a buffered writer of stdout is
  // `buffered_stdio_acquisition` or `buffered_stdio_write`. Every rule that
  // matches the shorter name gets a fixture for each longer one, so a rule
  // that matches a longer name by its substring fails here, a new rule too.
  test("allows no longer primitive that holds a rule's own under a rule that names only the shorter one", () => {
    const namesWhole = (entry: AllowRule, name: string) => new RegExp(`^(?:${entry.primitive.source})$`).test(name);
    const covered = allowlist.flatMap((entry) =>
      longerPrimitives
        .filter(({ name, holds }) => entry.primitive.test(holds) && !namesWhole(entry, name))
        .map(({ name }) => longerPrimitiveFixture(entry, name))
    );
    for (const { name } of longerPrimitives) expect(covered.some((fixture) => fixture.primitives?.[0] === name)).toBe(true);
    expect(failedFixtures(covered)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads a switch in a return type as part of the type", () => {
    expect(failedFixtures([{
      name: "stdout in a function whose return type is a switch",
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      functionName: "rogue",
      primitives: ["stdio_acquisition"],
      source: [
        `const std = @import("std");`,
        `fn rogue(comptime T: type) switch (T) {`,
        `    u8 => void,`,
        `    else => u32,`,
        `} {`,
        `    const s = std.Io.File.stdout();`,
        `    _ = s;`,
        `}`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("reads a block with a label in quotes in a return type as part of the type", () => {
    expect(failedFixtures([{
      name: "stdout in a function whose return type is a block with a label in quotes",
      path: "src/ui/transcript/runtime.zig",
      accepted: false,
      functionName: "rogue",
      primitives: ["stdio_acquisition"],
      source: [
        `const std = @import("std");`,
        `fn rogue() @"blk": {`,
        `    break :@"blk" void;`,
        `} {`,
        `    const s = std.Io.File.stdout();`,
        `    _ = s;`,
        `}`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("skips a test block whose name is in quotes after an @", () => {
    expect(failedFixtures([{
      name: "a debug print in a test of a declaration whose name is in quotes",
      path: "src/core/quoted_test.zig",
      accepted: true,
      source: [
        `const std = @import("std");`,
        `fn @"my helper"() void {}`,
        `test @"my helper" { std.debug.print("in test\\n", .{}); }`,
      ].join("\n"),
    }])).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("skips a test block in a struct in a parameter type or a return type, and no code of the function after it", () => {
    const fixtures: Fixture[] = [
      {
        name: "a debug print in a test of a struct that a function returns",
        path: "src/core/signature_test.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `fn ok() struct {`,
          `    test "inside return struct" {`,
          `        std.debug.print("in test\\n", .{});`,
          `    }`,
          `} {`,
          `    return .{};`,
          `}`,
        ].join("\n"),
      },
      {
        name: "a debug print in a test of a struct that a parameter's type declares",
        path: "src/core/signature_test.zig",
        accepted: true,
        source: [
          `const std = @import("std");`,
          `fn takes(value: struct {`,
          `    test "inside parameter struct" {`,
          `        std.debug.print("in test\\n", .{});`,
          `    }`,
          `}) void {`,
          `    _ = value;`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stdout in the body of a function after a test of the struct it returns",
        path: "src/core/signature_test.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition_write"],
        source: [
          `const std = @import("std");`,
          `fn rogue(io: std.Io) struct {`,
          `    test "inside return struct" {`,
          `        std.debug.print("in test\\n", .{});`,
          `    }`,
          `} {`,
          `    std.Io.File.stdout().writeStreamingAll(io, "leak") catch {};`,
          `    return .{};`,
          `}`,
        ].join("\n"),
      },
      {
        name: "stdout in the body of a function after a test of a struct that a parameter's type declares",
        path: "src/core/signature_test.zig",
        accepted: false,
        functionName: "rogue",
        primitives: ["stdio_acquisition_write"],
        source: [
          `const std = @import("std");`,
          `fn rogue(value: struct {`,
          `    test "inside parameter struct" {`,
          `        std.debug.print("in test\\n", .{});`,
          `    }`,
          `}, io: std.Io) void {`,
          `    _ = value;`,
          `    std.Io.File.stdout().writeStreamingAll(io, "leak") catch {};`,
          `}`,
        ].join("\n"),
      },
    ];
    expect(failedFixtures(fixtures)).toEqual([]);
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("requires exactly one normal interactive frame commit", () => {
    // Two writes on one line are two frame commits.
    for (const [writes, layout] of [[0, "a line each"], [2, "a line each"], [2, "one line"]] as const) {
      const root = mkdtempSync(join(tmpdir(), "fx-direct-write-audit-"));
      try {
        if (writes > 0) writeFrameCommit(root, writes, layout);
        const result = spawnSync("bun", [auditScript, "--repo-root", root], {
          cwd: repoRoot,
          encoding: "utf8",
        });
        expect(result.status).not.toBe(0);
        expect(result.stderr).toContain(`frame_commit expected=1 actual=${writes}`);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("skips only code that matches no primitive of its table, so a primitive added there is reported in any file", () => {
    // A copy of the audit with one more primitive, a libc write through an
    // alias of `std.c`, in a file that names no other primitive and no stdio:
    // a skip by any list but the audit's table would skip the whole file.
    const temp = mkdtempSync(join(tmpdir(), "fx-direct-write-new-primitive-"));
    try {
      const lab = join(temp, "lab");
      const root = join(temp, "root");
      mkdirSync(lab, { recursive: true });
      writeFileSync(join(lab, "direct-write-rules.ts"), readFileSync(join(import.meta.dir, "render-lab", "direct-write-rules.ts")));
      writeFrameCommit(root);
      writeSource(root, "src/core/libc_alias.zig", `
const c = @import("std").c;

fn rogue(bytes: []const u8) void {
    _ = c.write(1, bytes.ptr, bytes.len);
}`);
      const audit = readFileSync(auditScript, "utf8");
      const replaceOnce = (text: string, from: string, to: string): string => {
        expect(text.split(from).length).toBe(2);
        return text.replace(from, () => to);
      };
      const withPrimitive = (pattern: string): string => replaceOnce(
        replaceOnce(audit, "const primitiveText = {\n", `const primitiveText = {\n  aliasedLibcWrite: ${pattern},\n`),
        '  if (primitiveText.debugPrint.test(code)) primitives.push("debug_print");\n',
        '  if (primitiveText.debugPrint.test(code)) primitives.push("debug_print");\n' +
          '  if (primitiveText.aliasedLibcWrite.test(code)) primitives.push("aliased_libc_write");\n',
      );
      const run = (script: string) => {
        writeFileSync(join(lab, "audit-direct-writes.ts"), script);
        return spawnSync("bun", [join(lab, "audit-direct-writes.ts"), "--repo-root", root], { cwd: repoRoot, encoding: "utf8" });
      };

      const unchanged = run(audit);
      expect(unchanged.stderr).toBe("");
      expect(unchanged.status).toBe(0);

      const added = run(withPrimitive(String.raw`/\bc\.write\(/`));
      expect(added.status).toBe(1);
      expect(added.stderr).toContain("unclassified_direct_write src/core/libc_alias.zig:4 function=rogue primitive=aliased_libc_write: ");

      // A pattern that can match in a part of a line but not in the line's code is refused.
      const anchored = run(withPrimitive(String.raw`/^c\.write\(/`));
      expect(anchored.status).toBe(1);
      expect(anchored.stderr).toContain("primitiveText.aliasedLibcWrite must match in a line's code wherever it matches in a part of it");
    } finally {
      rmSync(temp, { recursive: true, force: true });
    }
  }, FIXTURE_AUDITS_TIMEOUT_MS);

  test("keeps one render-request authority and no obsolete scheduler", () => {
    const obsoleteSymbols = [
      "force_footer_redraw",
      "pending_frame_invalidations",
      "ResizeCoordinator",
      "RenderHooks",
      "redrawNow",
      "checkResizeAndRedraw",
      "renderFrameIfAdmitted",
      "loopRenderFrame",
      "takePendingFrameInvalidations",
      "drainFrameInvalidation",
    ];
    // Every file that names an obsolete symbol or flushRequestedFrame.
    const sources = zigSourcesNaming(join(repoRoot, "src"), [...obsoleteSymbols, "flushRequestedFrame("]);

    for (const symbol of obsoleteSymbols) {
      const hits = sources
        .filter(({ source }) => source.includes(symbol))
        .map(({ path }) => path);
      expect(hits, symbol).toEqual([]);
    }

    expect(existsSync(join(repoRoot, "src", "ui", "input", "submission.zig"))).toBe(false);

    const flushFiles = sources
      .filter(({ source }) => source.includes("flushRequestedFrame("))
      .map(({ path }) => path);
    expect(flushFiles).toEqual([
      "src/core/app/app_render_runtime.zig",
      "src/main.zig",
    ]);

    const main = sources.find(({ path }) => path === "src/main.zig")!.source;
    expect(main.match(/RenderAppRuntime\.flushRequestedFrame\(self, self\.screenAgent\(\)\)/g) ?? []).toHaveLength(1);

    const coordinator = sources.find(
      ({ path }) => path === "src/core/app/app_render_runtime.zig",
    )!.source;
    const productionCoordinator = coordinator.split('\ntest "')[0]!;
    expect(productionCoordinator.match(/flushRequestedFrame\(/g) ?? []).toHaveLength(1);
    expect(
      productionCoordinator.match(/attemptRequestedFrame\(app, agent, snapshot\)/g) ?? [],
    ).toHaveLength(1);
    // It searches every file under src/, which on a loaded runner can pass
    // Bun's 5 s default (FXC-4260).
  }, 30_000);

  test("reads the names a rule lists, with a shared prefix or suffix, each once", () => {
    expect(ruleNames("(?:enableBracketedPaste|disablePasteEvents)")).toEqual(["enableBracketedPaste", "disablePasteEvents"]);
    expect(ruleNames("(?:query|requestResize)CursorPosition")).toEqual(["queryCursorPosition", "requestResizeCursorPosition"]);
    expect(ruleNames("requestTheme(?:ColorScheme|Background)")).toEqual(["requestThemeColorScheme", "requestThemeBackground"]);
    expect(ruleNames("(?:finish|holdForTest|finish)")).toEqual(["finish", "holdForTest"]);
    // One name, any function, or a pattern that is not a list of names.
    for (const pattern of ["writeFrameBytes", "<top-level>", ".+", "(?:finish)", "(?:finish|hold.*)", "(?:finish|hold)+"]) {
      expect(ruleNames(pattern)).toBeNull();
    }
  });

  test("checks each name of every rule that lists names", () => {
    const lists = allowlist.filter((entry) => entry.functionName.source.includes("|"));
    expect(lists.length).toBeGreaterThan(0);
    expect(lists.filter((entry) => entry.names === null).map((entry) => `${entry.path} ${entry.functionName.source}`)).toEqual([]);
  });

  test("reports a listed name that classifies no site, and a rule with no site only as a rule", () => {
    const entry = (path: string, names: string[] | null): AllowRule => ({
      path,
      functionName: new RegExp(`^${names ? `(?:${names.join("|")})` : "write"}$`),
      names,
      primitive: /stdio_write/,
      category: "tests",
      reason: "test",
    });
    const listed = entry("src/a.zig", ["a", "b", "c"]);
    const unused = entry("src/b.zig", ["d", "e"]);
    const single = entry("src/c.zig", null);
    const findings = unusedRuleFindings([listed, unused, single], new Set([listed, single]), new Map([[listed, new Set(["a", "c"])]]));
    expect(findings.rules).toEqual([unused]);
    expect(findings.names.map(({ entry, name }) => `${entry.path} ${name}`)).toEqual(["src/a.zig b"]);
    // Each name used and each rule used: nothing to report.
    expect(unusedRuleFindings([listed, single], new Set([listed, single]), new Map([[listed, new Set(["a", "b", "c"])]]))).toEqual({ rules: [], names: [] });
  });

  test("fails the repository audit on a stale name in a rule's list, and on no other finding", () => {
    // The repository's own sources and rules, in a folder of their own whose
    // rules a test can change; the audit checks unused rules and names only
    // against its own repository.
    const root = mkdtempSync(join(tmpdir(), "fx-direct-write-stale-name-"));
    try {
      symlinkSync(join(repoRoot, "src"), join(root, "src"));
      const lab = join(root, "tests", "e2e", "render-lab");
      mkdirSync(lab, { recursive: true });
      writeFileSync(join(lab, "audit-direct-writes.ts"), readFileSync(auditScript));
      const rules = readFileSync(join(import.meta.dir, "render-lab", "direct-write-rules.ts"), "utf8");
      const audit = () => spawnSync("bun", [join(lab, "audit-direct-writes.ts"), "--repo-root", root], { cwd: root, encoding: "utf8" });

      writeFileSync(join(lab, "direct-write-rules.ts"), rules);
      const kept = audit();
      expect(kept.stderr).toBe("");
      expect(kept.status).toBe(0);

      const stale = rules.replace('"(?:query|requestResize)CursorPosition"', '"(?:query|requestResize|requestStale)CursorPosition"');
      expect(stale).not.toBe(rules);
      writeFileSync(join(lab, "direct-write-rules.ts"), stale);
      const failed = audit();
      expect(failed.status).toBe(1);
      expect(failed.stderr).toContain("unused_direct_write_rule_name src/ui/shell_runtime.zig function=requestStaleCursorPosition\n");
      expect(failed.stderr).toContain("direct-write audit found 1 rule name(s) that classify no site");
      expect(failed.stderr).not.toContain("unused_direct_write_rule ");
      expect(failed.stderr).not.toContain("unclassified_direct_write");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, REPOSITORY_AUDIT_TIMEOUT_MS);
});
