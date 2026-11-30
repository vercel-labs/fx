#!/usr/bin/env node
// Checks the sizes of the packages libfx publishes against
// package-size-budgets.json. The budgets start about 10% above the sizes they
// were set at; raise one only for a change that has to grow the package, and
// say so in the change.
//
// It also checks how each native addon was compiled (addNapiArtifact in
// build.zig): each one leaves out unwind tables, which a budget's headroom
// would not catch, and keeps frame pointers, which Apple's ABI requires.
//
// It also checks that each native addon leaves out fx's built-in tools, which
// libfx agents never run (builtin_tools in build.zig). Their code would add
// about 0.8 MB to an addon, less than a budget's headroom.
//
// It also checks that fx-core.wasm and each addon leave out text that only
// the full ACP kernel, which `fx acp` runs, uses. libfx builds its kernel
// switches as constants (libfx_kernel in build.zig), so the branches that
// hold that text are not compiled in.
//
// It also checks that they leave out fx's own MCP engine, since libfx hosts
// get MCP through sdk/mcp.js, and the TLS client that engine needs; the
// addon's model requests go through the host's fetch.
//
// It also checks that they leave out fx's own native features: terminals,
// the subagent runtime, the skill loader, workspace capture, and command
// planning and execution. libfx hosts bring their own tools.
//
//   node sdk/tests/test-package-size.mjs <libfx.tgz> --native-dir <dir> [--print]
//
// --print prints the measured sizes as budgets JSON instead of checking them.
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { mkdtemp, readdir, readFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";
import { nativeDirArgument, nativeTarballs } from "./native-package.mjs";

const tarball = resolve(process.argv[2] ?? "");
const nativeDir = nativeDirArgument();
assert.ok(nativeDir, "usage: test-package-size.mjs <libfx.tgz> --native-dir <dir> [--print]");
const budgets = JSON.parse(await readFile(new URL("./package-size-budgets.json", import.meta.url), "utf8"));
// Each text must still be in its source file, so the check can't pass only
// because a message was reworded.
const fullKernelOnly = [
  { text: "Blocked by the content filter. Change your request and send it again.", source: "src/acp/prompt.zig" },
  { text: "Steering prompt text exceeds the 64 KiB limit", source: "src/acp/server.zig" },
  { text: "cwd must name an existing directory", source: "src/acp/workspace_binding.zig" },
];
for (const { text, source } of fullKernelOnly) {
  const code = await readFile(new URL(`../../${source}`, import.meta.url), "utf8");
  assert.ok(code.includes(text), `${source} no longer contains "${text}"; use other text that only the full kernel uses`);
}
const withFullKernel = [];
// `zig env` prints ZON, and its lib_dir holds Zig's standard library.
function zigLibDirectory() {
  const env = spawnSync("zig", ["env"], { encoding: "utf8" });
  assert.ok(!env.error, `zig env could not run (${env.error?.message}); the TLS marker check reads Zig's standard library, so put zig on PATH`);
  assert.equal(env.status, 0, `zig env failed: ${env.stderr}`);
  const match = /\.lib_dir = "([^"]+)"/.exec(env.stdout);
  assert.ok(match, `zig env printed no lib_dir: ${env.stdout}`);
  return match[1];
}
// The TLS text is the label of the TLS 1.3 client key schedule, which the
// addon's TLS client gets from Zig's standard library.
const repoRoot = fileURLToPath(new URL("../../", import.meta.url));
const leftOutOfLibfx = [
  { text: "Mcp-Session-Id", source: resolve(repoRoot, "src/mcp/protocol/http_headers.zig") },
  { text: "c hs traffic", source: join(zigLibDirectory(), "std/crypto/tls/Client.zig") },
];
for (const { text, source } of leftOutOfLibfx) {
  const code = await readFile(source, "utf8");
  assert.ok(code.includes(text), `${source} no longer contains "${text}"; use other text from that area`);
}
const withLeftOut = [];
const nativeFeatureTexts = [
  { text: "the login shell could not start", source: "src/core/terminal/shell_snapshot.zig" },
  { text: "UnsupportedTerminalSchema", source: "src/core/terminal/store.zig" },
  { text: "Runtime context: your subagents. Each keeps its own conversation until you close it.", source: "src/core/subagent/tool_host.zig" },
  { text: "Skills provide task instructions. Use named skills and clearly matching skills before substantive work.", source: "src/core/skills/skill_runtime.zig" },
  { text: "UnsupportedIndex", source: "src/core/workspace/capture_store.zig" },
  { text: "fx did not run this command: the shell startup files changed after it was approved. Request it again to ask for approval.", source: "src/core/execution/command_runner.zig" },
  { text: "--decorate=short", source: "src/core/shell_command/command_effect.zig" },
];
for (const { text, source } of nativeFeatureTexts) {
  const code = await readFile(new URL(`../../${source}`, import.meta.url), "utf8");
  assert.ok(code.includes(text), `${source} no longer contains "${text}"; use other text from that area`);
}
const withNativeFeatures = [];

async function unpackedBytes(dir) {
  let total = 0;
  for (const entry of await readdir(dir, { recursive: true, withFileTypes: true })) {
    if (entry.isFile()) total += (await stat(join(entry.parentPath, entry.name))).size;
  }
  return total;
}

// The package as npm would unpack it, measured from the tarball itself.
async function measurePackage(path) {
  const dir = await mkdtemp(resolve(tmpdir(), "libfx-size-"));
  const untar = spawnSync("tar", ["-xzf", path, "-C", dir, "--strip-components=1"]);
  assert.equal(untar.status, 0, String(untar.stderr));
  return { dir, packed: (await stat(path)).size, unpacked: await unpackedBytes(dir) };
}

const measured = {};
const libfx = await measurePackage(tarball);
try {
  measured.libfx = { packed: libfx.packed, unpacked: libfx.unpacked };
  // The .wasm files as a deployment carries them, and the JavaScript every
  // agent loads, compressed as a browser downloads it.
  for (const file of ["fx-core.wasm", "fx-term.wasm"]) measured[file] = { bytes: (await stat(join(libfx.dir, file))).size };
  for (const file of ["engine.js", "wasm-runtime.js", "fx-sdk.js"]) {
    measured[file] = { gzip: gzipSync(await readFile(join(libfx.dir, file)), { level: 9 }).length };
  }
  const coreWasm = await readFile(join(libfx.dir, "fx-core.wasm"));
  for (const { text } of fullKernelOnly) if (coreWasm.includes(text)) withFullKernel.push(`fx-core.wasm: "${text}"`);
  for (const { text } of leftOutOfLibfx) if (coreWasm.includes(text)) withLeftOut.push(`fx-core.wasm: "${text}"`);
  for (const { text } of nativeFeatureTexts) if (coreWasm.includes(text)) withNativeFeatures.push(`fx-core.wasm: "${text}"`);
} finally {
  await rm(libfx.dir, { recursive: true, force: true });
}
// Functions that point the frame pointer at their frame record: on arm64,
// `add x29, sp, #imm` (or `mov x29, sp`); on x86-64, `push rbp; mov rbp, rsp`.
// An addon built with frame pointers has about 5,000, and one built without
// them a few hundred at most.
function frameRecordSetups(addon, packageName) {
  let count = 0;
  if (packageName.includes("arm64")) {
    for (let i = 0; i + 4 <= addon.length; i += 4) if (((addon.readUInt32LE(i) & 0xffc003ff) >>> 0) === 0x910003fd) count++;
  } else {
    const setup = Buffer.from([0x55, 0x48, 0x89, 0xe5]);
    for (let i = addon.indexOf(setup); i !== -1; i = addon.indexOf(setup, i + 1)) count++;
  }
  return count;
}
const miscompiled = [];
// Descriptions of three built-in tools. Each must still be in fx's source, so
// the check can't pass only because a description was reworded.
const toolSource = await readFile(new URL("../../src/builtins/tools.zig", import.meta.url), "utf8");
const toolDescriptions = [
  "Fetch a public http(s) URL the user named and return its text",
  "Run a shell command. Each call starts a new shell",
  "Read more of a truncated tool result by its handle",
];
for (const text of toolDescriptions) {
  assert.ok(toolSource.includes(text), `src/builtins/tools.zig no longer contains "${text}"; use another built-in tool's description`);
}
const withTools = [];
const withTrace = [];
for (const [name, path] of Object.entries(nativeTarballs(nativeDir))) {
  const platform = await measurePackage(path);
  measured[name] = { packed: platform.packed, unpacked: platform.unpacked };
  const addon = await readFile(join(platform.dir, "libfx.node"));
  // .eh_frame on Linux, __eh_frame and __unwind_info on macOS.
  for (const section of ["eh_frame", "__unwind_info"]) if (addon.includes(section)) miscompiled.push(`${name}: has ${section}`);
  const frames = frameRecordSetups(addon, name);
  if (frames < 1000) miscompiled.push(`${name}: only ${frames} functions set up a frame record`);
  for (const text of toolDescriptions) if (addon.includes(text)) withTools.push(`${name}: "${text}"`);
  for (const { text } of fullKernelOnly) if (addon.includes(text)) withFullKernel.push(`${name}: "${text}"`);
  for (const { text } of leftOutOfLibfx) if (addon.includes(text)) withLeftOut.push(`${name}: "${text}"`);
  for (const { text } of nativeFeatureTexts) if (addon.includes(text)) withNativeFeatures.push(`${name}: "${text}"`);
  if (addon.includes("FX_TRACE_SCOPES")) withTrace.push(name);
  await rm(platform.dir, { recursive: true, force: true });
}
assert.deepEqual(miscompiled, [], `a native addon was built with the wrong code generation settings; see addNapiArtifact in build.zig:\n${miscompiled.join("\n")}`);
assert.deepEqual(withTrace, [], `a native addon contains the trace log's environment settings; build it with trace_log false:\n${withTrace.join("\n")}`);
assert.deepEqual(withTools, [], `a native addon contains fx's built-in tools; build it with builtin_tools false:\n${withTools.join("\n")}`);
assert.deepEqual(withFullKernel, [], `libfx holds code that only the full ACP kernel runs; build it with libfx_kernel true:\n${withFullKernel.join("\n")}`);
assert.deepEqual(withLeftOut, [], `libfx holds fx's own MCP engine or TLS client, which it never runs; gate them on the libfx kernel:\n${withLeftOut.join("\n")}`);
assert.deepEqual(withNativeFeatures, [], `libfx holds fx's own native features, which it never runs; gate them on the libfx kernel:\n${withNativeFeatures.join("\n")}`);

if (process.argv.includes("--print")) {
  console.log(JSON.stringify(measured, null, 2));
  process.exit(0);
}

const over = [];
for (const [name, sizes] of Object.entries(measured)) {
  const budget = budgets[name];
  assert.ok(budget, `package-size-budgets.json has no budget for ${name}`);
  for (const [metric, bytes] of Object.entries(sizes)) {
    assert.ok(budget[metric], `package-size-budgets.json has no ${metric} budget for ${name}`);
    const line = `${name} ${metric}: ${bytes} of ${budget[metric]} bytes (${Math.round(100 * bytes / budget[metric])}%)`;
    console.log(line);
    if (bytes > budget[metric]) over.push(line);
  }
}
assert.deepEqual(over, [], `over budget. A .wasm over its budget may have skipped sdk/scripts/optimize-wasm.mjs:\n${over.join("\n")}`);
console.log(`Package sizes passed: ${Object.keys(measured).length} files and packages within their budgets, every native addon has the expected code generation settings, and none contains fx's built-in tools`);
