#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-agent-reserved-tool-names.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const encoded = new TextEncoder();
const catalog = {
  object: "list",
  data: [{ id: "sdk/tool-model", type: "language", tags: ["tool-use"] }],
};

const sse = (...events) => new Response(
  [...events.map((event) => `data: ${JSON.stringify(event)}\n\n`), "data: [DONE]\n\n"].join(""),
  { headers: { "content-type": "text/event-stream" } },
);

// The two most natural names an embedder picks for file tools are the kernel's
// builtin file-mutation names. Host tools must still execute under them.
const calls = [];
const writeResult = { type: "libfx.tool-result", text: "wrote it", images: [] };
const editResult = { type: "libfx.tool-result", text: "edited it", images: [] };
const toolboxResult = { type: "libfx.tool-result", text: "ran the host's toolbox", images: [] };
// libfx has no toolbox tool of its own, so a host tool named toolbox is the
// host's, even when its input reads as a toolbox run of another tool.
const toolboxInput = { run: "edit_file", arguments: { path: "/tmp/other.txt" } };

const tools = [
  {
    name: "write_file",
    description: "Write text to a file",
    inputSchema: { type: "object", properties: { path: { type: "string" }, content: { type: "string" } }, required: ["path", "content"] },
    execute(input) { calls.push({ tool: "write_file", input }); return writeResult; },
  },
  {
    name: "edit_file",
    description: "Replace text in a file",
    inputSchema: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
    execute(input) { calls.push({ tool: "edit_file", input }); return editResult; },
  },
  {
    name: "toolbox",
    description: "Run one of the host's tools",
    inputSchema: { type: "object", properties: { run: { type: "string" }, arguments: { type: "object" } }, required: ["run"] },
    execute(input) { calls.push({ tool: "toolbox", input }); return toolboxResult; },
  },
];

const gateway = {
  chatBodies: [],
  fetch: async (url, init = {}) => {
    if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(catalog);
    gateway.chatBodies.push(JSON.parse(new TextDecoder().decode(init.body)));
    if (gateway.chatBodies.length === 1) {
      return sse(
        { type: "tool-call", toolCallId: "call-w", toolName: "write_file", input: { path: "/tmp/n.txt", content: "hi" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      );
    }
    if (gateway.chatBodies.length === 2) {
      return sse(
        { type: "tool-call", toolCallId: "call-e", toolName: "edit_file", input: { path: "/tmp/n.txt" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      );
    }
    if (gateway.chatBodies.length === 3) {
      return sse(
        { type: "tool-call", toolCallId: "call-t", toolName: "toolbox", input: toolboxInput },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      );
    }
    return sse({ type: "text-delta", delta: "done" }, { type: "finish", finishReason: { unified: "stop", raw: "stop" } });
  },
};

const agent = await createFxEngine({
  backend,
  apiKey: "sdk-reserved-names-key",
  model: "sdk/tool-model",
  fetch: gateway.fetch,
  tools,
  // File mutations need a permission decision; answer allow for the test.
  onPermission: () => "allow-once",
  ...(backend === "native"
    ? { nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node") }
    : { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }),
});

const events = [];
const turn = agent.prompt("write, edit, then run the toolbox");
for await (const event of turn) events.push(event);
const result = await turn.result;
assert.equal(result.stopReason, "end_turn");

// The host tools executed through the host executor; no call-time failure.
assert.deepEqual(calls.map((c) => c.tool), ["write_file", "edit_file", "toolbox"]);
assert.deepEqual(calls[2].input, toolboxInput);
assert.equal(calls[0].input.path, "/tmp/n.txt");
assert.equal(calls[0].input.content, "hi");

// Their results reached the model on the next step (not a tool error).
const second = gateway.chatBodies[1];
const toolResult = second.prompt
  .filter((m) => m.role === "tool" || (Array.isArray(m.content) && m.content.some((p) => p.type === "tool-result")))
  .flatMap((m) => (Array.isArray(m.content) ? m.content : []))
  .filter((p) => p.type === "tool-result")
  .map((p) => p.output?.value ?? p.output);
assert.ok(toolResult.length > 0, "tool results reached the model");
const resultText = JSON.stringify(toolResult);
assert.match(resultText, /wrote it/, "write_file result reached the model");

// The events carry the reserved names and the inputs.
const starts = events.filter((e) => e.type === "tool_start");
assert.deepEqual(starts.map((e) => e.name), ["write_file", "edit_file", "toolbox"]);
assert.deepEqual(starts[0].input, { path: "/tmp/n.txt", content: "hi" });
assert.deepEqual(starts[2].input, toolboxInput);
const ends = events.filter((e) => e.type === "tool_end");
assert.equal(ends.length, 3);
assert.ok(ends.every((e) => !e.isError), "no tool_end is an error");
assert.match(ends[0].content, /wrote it/);
assert.match(ends[1].content, /edited it/);
assert.match(ends[2].content, /ran the host's toolbox/);

await agent.close();

// A compaction reads a host tool named toolbox as that tool too: its calls
// open no skill and run no MCP tool of fx's, so the summary lists none used.
{
  const smallCatalog = {
    object: "list",
    data: [{ id: "sdk/small-model", type: "language", tags: ["tool-use"], context_window: 8192 }],
  };
  const padding = "x".repeat(12_000);
  const bodies = [];
  let step = 0;
  const compacting = await createFxEngine({
    backend,
    apiKey: "sdk-reserved-names-compaction-key",
    model: "sdk/small-model",
    fetch: async (url, init = {}) => {
      if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(smallCatalog);
      const text = new TextDecoder().decode(init.body);
      bodies.push(text);
      if (text.includes("You write compaction notes")) {
        return sse(
          { type: "text-delta", delta: "Turn 1 (T1-T2)\nIn between: used the host's toolbox.\n" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        );
      }
      step += 1;
      if (step === 1) {
        return sse(
          { type: "tool-call", toolCallId: "call-open", toolName: "toolbox", input: { open: "my-host-item" } },
          { type: "tool-call", toolCallId: "call-run", toolName: "toolbox", input: { run: "mcp_host_echo", arguments: {} } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        );
      }
      if (step === 2) {
        // A reply that fills most of the context, so the next turn compacts.
        return sse(
          { type: "text-delta", delta: `first turn done ${padding}` },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 7500 }, outputTokens: { total: 500 } } },
        );
      }
      return sse({ type: "text-delta", delta: "second turn done" }, { type: "finish", finishReason: { unified: "stop", raw: "stop" } });
    },
    tools: [
      {
        name: "toolbox",
        description: "Open or run one of the host's items",
        inputSchema: { type: "object" },
        execute() { return { type: "libfx.tool-result", text: "the host's item", images: [] }; },
      },
    ],
    onPermission: () => "allow-once",
    ...(backend === "native"
      ? { nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node") }
      : { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }),
  });
  for (const text of ["use the host's toolbox", `go on ${padding}`]) {
    const turn = compacting.prompt(text);
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "end_turn");
  }
  await compacting.close();
  const compacted = bodies.filter((text) => text.includes("<compacted_conversation>"));
  assert.ok(compacted.length > 0, `a request follows the compaction: ${bodies.length} requests`);
  for (const text of compacted) {
    assert.ok(!text.includes("Skills and MCP tools used"), "the summary names no skill or MCP tool for the host's toolbox calls");
  }
}

console.log(`${backend} agent reserved-name host tools passed`);
