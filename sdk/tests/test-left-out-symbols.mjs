#!/usr/bin/env node
// Checks that a libfx addon built with -Dlibfx-symbols=true names none of the
// functions libfx builds leave out. That build keeps the function names (the
// ELF .symtab) and the debug strings (.debug_str) that the shipped addon
// strips, and a function LLVM inlined into a caller still has its name in
// .debug_str. So a left-out name fails when it is the name of a function
// symbol in .symtab, or a whole string in .debug_str, even when the code moved
// into a caller under another name. test-package-size.mjs checks the shipped
// files by the text they hold; this check finds code that holds no text of
// its own.
//
//   node sdk/tests/test-left-out-symbols.mjs <libfx.node built with -Dlibfx-symbols=true> ...
import { readFileSync } from "node:fs";
import {
  ELF_SECTION_TYPE_SYMTAB,
  ELF_SYMBOL_TYPE_FUNC,
  readNamedSections,
  readString,
  requireElf64,
  requireSectionInFile,
  symbols,
} from "../scripts/elf64.mjs";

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
  // The toolbox tool is one of fx's own tools, so in libfx no call is a
  // toolbox call (`toolbox.isCall` in src/core/tooling/toolbox.zig), even a
  // host tool's that has its name, and no toolbox menu is listed, with none
  // of the skills it would hold.
  "core.tooling.toolbox.isAdvertised",
  "core.tooling.toolbox.lookupOf",
  "core.tooling.toolbox.skillNamed",
  "core.tooling.toolbox.runs",
  "core.tooling.toolbox.runArguments",
  "core.tooling.toolbox.carriedCall",
  "core.tooling.toolbox.shownBuiltinRun",
  "core.tooling.tool_presentation.toolboxStreamedAction",
  "core.agent.runtime.tool_presentation.toolboxBuiltinRunRow",
  "core.agent.runtime.orchestrator.toolboxRunSubject",
  "core.agent.runtime.orchestrator.toolboxSubject",
  "core.agent.runtime.agent.Agent.restoreToolboxMenu",
  "core.skills.skill_runtime.writeDescriptionsShortened",
  "core.skills.skill_runtime.discoveryWarningMarker",
  "core.skills.skill_runtime.skillListBudget",
  "core.skills.skill_runtime.writeListShortened",
  // Only a bash tool program sends a bridged file change or skill/agent call
  // (fx tool edit, write, skill, agent), and libfx runs only its host's
  // tools, so it leaves those bridge handlers out (`bridge_file_changes` in
  // src/core/tooling/tool_runtime.zig).
  "core.tooling.tool_runtime.authorizeBridgeFile",
  "core.tooling.tool_runtime.runBridgeFileCall",
  "core.tooling.tool_runtime.failedBridgeFileRow",
  "core.tooling.tool_runtime.publishBridgeFileChange",
  // Only a bash tool program sends the bridge's other bash-tool operations (skill, agent,
  // web, view, and ask), so libfx leaves their handlers out too, under the same condition
  // as the file handler (`bridge_file_changes` in src/core/tooling/tool_runtime.zig).
  "core.tooling.tool_runtime.authorizeBridgeBashTool",
  "core.tooling.tool_runtime.bashToolAvailabilityRefusal",
  "core.tooling.tool_runtime.bridgeBashToolCall",
  "core.tooling.tool_runtime.bridgeRequestRefusal",
  "core.tooling.tool_runtime.runBridgeBashToolCall",
  "core.tooling.tool_runtime.executeBridgeBashToolOperation",
  "core.tooling.tool_runtime.runBridgeAsk",
  "core.tooling.tool_runtime.runBridgeView",
  "core.tooling.tool_runtime.runBridgeViewOfPath",
  "core.tooling.tool_runtime.runBridgeWebFetch",
  "core.tooling.tool_runtime.runBridgeWebSearch",
  "core.tooling.tool_runtime.bridgeWebOutcome",
  "core.tooling.tool_runtime.runBridgeSkillList",
  "core.tooling.tool_runtime.runBridgeSkillOpen",
  "core.tooling.tool_runtime.runBridgeAgentCall",
  // Under the same gate, libfx's hosts give no call fx's own tool registry to
  // check bridged calls with, so its names-only tools, which answer each call
  // with the Unsupported tool text, stay out (`registry` in
  // src/builtins/tools.zig).
  "builtins.tools.unavailableCall",
  "builtins.tools.unavailableDecode",
];

const paths = process.argv.slice(2);
if (paths.length === 0) {
  console.error("usage: test-left-out-symbols.mjs <libfx.node built with -Dlibfx-symbols=true> ...");
  process.exit(2);
}

// Without .debug_str, a function LLVM inlined into a caller has no name left
// to find, so a file that lacks either section, or whose section holds no
// name at all, is refused, not passed.
const required = [".symtab", ".debug_str"];

function functionNames(bytes, symtab, sections) {
  if (symtab.type !== ELF_SECTION_TYPE_SYMTAB) throw new Error("has a .symtab section that is not a symbol table");
  const strtab = sections[symtab.link];
  if (!strtab) throw new Error("its .symtab has no linked string table");
  requireSectionInFile(bytes, symtab, ".symtab");
  requireSectionInFile(bytes, strtab, "its string table");
  const names = new Set();
  for (const symbol of symbols(bytes, symtab)) {
    if (symbol.type === ELF_SYMBOL_TYPE_FUNC) names.add(readString(bytes, strtab, symbol.nameOffset, "a symbol name"));
  }
  names.delete("");
  if (names.size === 0) throw new Error("has no function names in its .symtab section (build with -Dlibfx-symbols=true)");
  return names;
}

// A debug string is read at an offset, and a linker may point that offset
// into the tail of a longer string, so a name counts as present wherever it
// ends a string. A longer name that merely starts with it, such as
// `...Runtime.quietly` for `...Runtime.quiet`, does not count.
function endsAString(table, name) {
  return table.includes(Buffer.from(`${name}\0`));
}

// The left-out names the file holds, or the reasons it can't be checked.
function check(bytes) {
  requireElf64(bytes);
  const sections = readNamedSections(bytes);
  const missing = required.filter((name) => !sections.some((section) => section.name === name));
  if (missing.length > 0) {
    return { refused: missing.map((name) => `has no ${name} section (build with -Dlibfx-symbols=true)`) };
  }
  const named = (name) => sections.find((section) => section.name === name);
  const functions = functionNames(bytes, named(".symtab"), sections);
  const debugStr = named(".debug_str");
  requireSectionInFile(bytes, debugStr, ".debug_str");
  const debugStrings = bytes.subarray(debugStr.offset, debugStr.offset + debugStr.size);
  if (!debugStrings.some((byte) => byte !== 0)) throw new Error("has no strings in its .debug_str section (build with -Dlibfx-symbols=true)");
  return { found: leftOut.filter((name) => functions.has(name) || endsAString(debugStrings, name)) };
}

let failed = false;
for (const path of paths) {
  let bytes;
  try {
    bytes = readFileSync(path);
  } catch (error) {
    console.error(`FAIL ${path} cannot be read: ${error.message}`);
    failed = true;
    continue;
  }
  let result;
  try {
    result = check(bytes);
  } catch (error) {
    result = { refused: [error.message] };
  }
  if (result.refused) {
    for (const reason of result.refused) console.error(`FAIL ${path} ${reason}`);
    failed = true;
  } else if (result.found.length > 0) {
    console.error(`FAIL ${path} names code libfx leaves out: ${result.found.join(", ")}`);
    failed = true;
  } else {
    console.log(`PASS ${path} names none of the ${leftOut.length} functions libfx leaves out`);
  }
}
process.exit(failed ? 1 : 0);
