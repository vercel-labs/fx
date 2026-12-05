#!/usr/bin/env node
// Checks that a libfx addon built with -Dlibfx-symbols=true names none of the
// functions libfx builds leave out. That build keeps the function names (the
// ELF .symtab) and the debug strings (.debug_str) that the shipped addon
// strips, and a function LLVM inlined into a caller still has its name in
// .debug_str. So the file's bytes are searched for each name, and a match in
// either place fails, even when the code moved into a caller under another
// name. test-package-size.mjs checks the shipped files by the text they hold;
// this check finds code that holds no text of its own.
//
//   node sdk/tests/test-left-out-symbols.mjs <libfx.node built with -Dlibfx-symbols=true> ...
import { readFileSync } from "node:fs";

// libfx hosts get MCP through sdk/mcp.js, so libfx's ACP sessions never
// prepare, take, or destroy an fx MCP host: `allowsAcpMcp()` in
// src/acp/sessions.zig is constant false in libfx builds (libfx_kernel in
// build.zig).
const leftOut = [
  "acp.mcp_servers.Preparation.deinit",
  "acp.mcp_servers.Preparation.takeHost",
  "core.mcp_host.host.Host.destroy",
  "core.mcp_host.runtime.retiring",
  // libfx never starts fx's subagent host (`allowsNativeTools()` in
  // src/acp/server.zig and src/acp/sessions.zig).
  "core.subagent.tool_host.Runtime.closeTree",
  "core.subagent.tool_host.Runtime.interruptApprovalWaits",
  "core.subagent.tool_host.Runtime.quiet",
  "core.subagent.managed_owner.Owner.closeTree",
  "core.subagent.managed_owner.Owner.interruptApprovalWaits",
  // The toolbox tool is one of fx's own tools, so libfx lists no toolbox
  // menu and none of the skills it would hold (toolboxMenu in
  // src/libfx/agent/runtime/orchestrator.zig).
  "core.skills.skill_runtime.writeDescriptionsShortened",
  "core.skills.skill_runtime.discoveryWarningMarker",
  "core.skills.skill_runtime.skillListBudget",
  "core.skills.skill_runtime.writeListShortened",
];

const paths = process.argv.slice(2);
if (paths.length === 0) {
  console.error("usage: test-left-out-symbols.mjs <libfx.node built with -Dlibfx-symbols=true> ...");
  process.exit(2);
}

// Without .debug_str, a function LLVM inlined into a caller has no name left
// to find, so a file that lacks either section is refused, not passed. ELF
// ends each section name with a NUL byte, so .debug_str_offsets is not a
// match for .debug_str.
const sections = [".symtab", ".debug_str"];

let failed = false;
for (const path of paths) {
  const bytes = readFileSync(path);
  const missing = sections.filter((section) => !bytes.includes(Buffer.from(`${section}\0`)));
  if (missing.length > 0) {
    for (const section of missing) {
      console.error(`FAIL ${path} has no ${section} section (build with -Dlibfx-symbols=true)`);
    }
    failed = true;
    continue;
  }
  const found = leftOut.filter((name) => bytes.includes(Buffer.from(name)));
  if (found.length > 0) {
    console.error(`FAIL ${path} names code libfx leaves out: ${found.join(", ")}`);
    failed = true;
  } else {
    console.log(`PASS ${path} names none of the ${leftOut.length} functions libfx leaves out`);
  }
}
process.exit(failed ? 1 : 0);
