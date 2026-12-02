#!/usr/bin/env node
// One turn through libfx, for tests/tla/drivers/agent_runtime/turn_events.ts:
// the Node addon (native) or fx-core.wasm (wasm, under node
// --experimental-wasm-jspi), driven through the SDK (sdk/node.js) against a
// local fake model server, as the SDK's own tests do.
//
// The turn is the driver's: text and a read_note call, text and an edit_note
// call, then a final answer. The two tools are host tools, since libfx has no
// file tools of its own. The runner prints one JSON line: the events the host
// got, in order, as { k, c } records (TurnRules.tla), with the host's own
// prompt as the start and the turn's result as the end.
//
// --mutant plants a defect in a copy of the SDK's JavaScript, which both
// backends share, so the driver's --self-check can show the model rejects it:
//   drop-tool-end   the SDK drops every tool_end update        ResultAfterCall
//   late-text       the SDK yields one more text after the end NothingAfterEnd
//   double-final-text the SDK yields the final text twice     TurnEvents
//
// Usage: node [--experimental-wasm-jspi] turn_events_sdk.mjs native|wasm [--mutant <name>]
import { copyFileSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO_ROOT = resolve(fileURLToPath(new URL(".", import.meta.url)), "../../../..");
const SDK_DIR = join(REPO_ROOT, "sdk");
const ADDON = process.env.FX_LIBFX_ADDON ?? join(REPO_ROOT, "zig-out", "lib", "libfx.node");
const WASM = process.env.FX_CORE_WASM ?? join(REPO_ROOT, "zig-out", "bin", "fx-core.wasm");
const CALLS = { te_read_1: 1, te_edit_1: 2 };
const TOOL_END_GUARD = '(update.status === "completed" || update.status === "failed")) {';
const STREAM_LOOP = "for await (const update of rawTurn) {";
const STREAM_YIELD = "if (event) yield event;";

const MUTANTS = {
  // Every tool_end update is dropped.
  "drop-tool-end": (source) => replaceOnce(source, TOOL_END_GUARD, "false) {"),
  // After the turn's result settles, the stream yields one more text.
  "late-text": (source) => {
    const at = source.indexOf(STREAM_LOOP);
    const close = source.indexOf("\n          }\n", at);
    if (at < 0 || close < 0) throw new Error("engine.js no longer has the stream loop this mutant patches");
    const end = close + "\n          }\n".length;
    return `${source.slice(0, end)}          await result;\n          yield { type: "text_delta", delta: "TE_LATE" };\n${source.slice(end)}`;
  },
  // The final text is yielded twice.
  "double-final-text": (source) => replaceOnce(source, STREAM_YIELD,
    'if (event) { yield event; if (event.type === "text_delta" && event.delta.includes("TE_TEXT_3")) yield event; }'),
};

function replaceOnce(source, from, to) {
  const at = source.indexOf(from);
  if (at < 0 || source.indexOf(from, at + 1) >= 0) throw new Error(`engine.js no longer has exactly one ${JSON.stringify(from)}`);
  return source.slice(0, at) + to + source.slice(at + from.length);
}

/// The SDK to load: the checkout's, or a patched copy of its top-level files.
function sdkFor(mutant) {
  if (!mutant) return { entry: join(SDK_DIR, "node.js"), dispose() {} };
  const patch = MUTANTS[mutant];
  if (!patch) throw new Error(`unknown mutant ${mutant}`);
  const dir = mkdtempSync(join(tmpdir(), "fx-turn-events-sdk-"));
  for (const name of readdirSync(SDK_DIR)) {
    if (name.endsWith(".js") || name === "package.json") copyFileSync(join(SDK_DIR, name), join(dir, name));
  }
  writeFileSync(join(dir, "engine.js"), patch(readFileSync(join(dir, "engine.js"), "utf8")));
  return { entry: join(dir, "node.js"), dispose() { rmSync(dir, { recursive: true, force: true }); } };
}

function sse(events) {
  return [...events.map((event) => `data: ${JSON.stringify(event)}`), "data: [DONE]", ""].join("\n\n");
}

function finish(unified, step) {
  return { type: "finish", finishReason: { unified, raw: unified }, usage: { inputTokens: { total: step }, outputTokens: { total: 1 } } };
}

const REPLIES = [
  sse([{ type: "text-delta", delta: "TE_TEXT_1" }, { type: "tool-call", toolCallId: "te_read_1", toolName: "read_note", input: { name: "note" } }, finish("tool-calls", 1)]),
  sse([{ type: "text-delta", delta: "TE_TEXT_2" }, { type: "tool-call", toolCallId: "te_edit_1", toolName: "edit_note", input: { name: "note", text: "after" } }, finish("tool-calls", 2)]),
  sse([{ type: "text-delta", delta: "TE_TEXT_3" }, finish("stop", 3)]),
];

async function main() {
  const backend = process.argv[2];
  if (backend !== "native" && backend !== "wasm") throw new Error("usage: turn_events_sdk.mjs native|wasm [--mutant <name>]");
  const mutantAt = process.argv.indexOf("--mutant");
  const sdk = sdkFor(mutantAt > 0 ? process.argv[mutantAt + 1] : null);
  let requests = 0;
  const server = createServer((request, response) => {
    request.resume();
    request.on("end", () => {
      if (request.method === "GET") {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ object: "list", data: [{ id: "host/turn-events", type: "language", tags: ["tool-use"] }] }));
        return;
      }
      const reply = REPLIES[requests++];
      if (!reply) {
        response.writeHead(500);
        response.end("no more replies");
        return;
      }
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.end(reply);
    });
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  const { port } = server.address();
  const events = [];
  let agent = null;
  try {
    const { createFxEngine } = await import(pathToFileURL(sdk.entry).href);
    agent = await createFxEngine({
      backend,
      nativeAddon: ADDON,
      ...(backend === "wasm" ? { wasm: readFileSync(WASM) } : {}),
      fetch,
      apiKey: "turn-events-fake-key",
      gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
      model: "host/turn-events",
      tools: [{
        name: "read_note",
        description: "Read a note by name.",
        inputSchema: { type: "object", properties: { name: { type: "string" } }, required: ["name"] },
        async execute() { return "TURN_EVENTS_READ"; },
      }, {
        name: "edit_note",
        description: "Replace a note's text.",
        inputSchema: { type: "object", properties: { name: { type: "string" }, text: { type: "string" } }, required: ["name", "text"] },
        async execute() { return "edited"; },
      }],
    });
    events.push({ k: "start", c: 0 });
    const turn = agent.prompt("Read the note, then edit it.");
    const ended = turn.result.then((result) => {
      events.push({ k: "end", c: 0 });
      return result;
    });
    // A text may arrive in several deltas: consecutive deltas are one event,
    // numbered only when its merged text is exactly one TE_TEXT_<n> marker.
    let text = null;
    for await (const update of turn) {
      if (update.type === "text_delta") {
        if (!update.delta.trim()) continue;
        if (text && events.at(-1) === text) {
          text.body += update.delta;
        } else {
          text = { k: "text", c: 0, body: update.delta };
          events.push(text);
        }
        text.c = Number(/^TE_TEXT_(\d)$/.exec(text.body.trim())?.[1] ?? 0);
      } else if (update.type === "tool_start" || update.type === "tool_end") {
        events.push({ k: update.type, c: CALLS[update.id] ?? 0 });
      }
    }
    const result = await ended;
    // Anything the stream still yields after the end shows up here.
    await new Promise((done) => setTimeout(done, 200));
    await agent.close();
    agent = null;
    console.log(JSON.stringify({ events: events.map(({ k, c }) => ({ k, c })), stopReason: result.stopReason, requests, error: null }));
  } finally {
    await agent?.close().catch(() => {});
    server.closeAllConnections();
    await new Promise((done) => server.close(done));
    sdk.dispose();
  }
}

try {
  await main();
} catch (err) {
  console.log(JSON.stringify({ events: [], error: err instanceof Error ? err.stack ?? err.message : String(err) }));
  process.exitCode = 2;
}
