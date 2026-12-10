#!/usr/bin/env node
// A bare `fx --resume -- <prompt>` names no session, and fx-term.wasm has no
// session picker: it starts a fresh session, and the prompt waits in its
// composer, unsent, as it does when a picker closes without opening one (D112).
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import xtermHeadless from "@xterm/headless";
import { createFxTerminal, supportsJspi, xtermAdapter } from "../node.js";

const { Terminal } = xtermHeadless;
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasmPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/bin/fx-term.wasm"));
if (!supportsJspi()) process.exit(2);
const wasm = await readFile(wasmPath);
const encoded = new TextEncoder();
const requests = [];
const fetch = async (_input, init) => {
  const body = init?.body;
  requests.push(typeof body === "string" ? body : body ? new TextDecoder().decode(body) : "");
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoded.encode('data: {"type":"text-delta","delta":"ok"}\n\n'));
      controller.enqueue(encoded.encode('data: {"type":"finish","finishReason":{"unified":"stop"}}\n\n'));
      controller.enqueue(encoded.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

const records = new Map();
let nextRevision = 1;
const sessionStore = {
  load(id) {
    const record = records.get(id);
    return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
  },
  commit(id, bytes) {
    const revision = String(nextRevision++);
    records.set(id, { bytes: bytes.slice(), revision, updatedAtMs: Date.now() });
    return { revision };
  },
  list() {
    return [...records.entries()].map(([id, record]) => ({ id, updatedAtMs: record.updatedAtMs }));
  },
  remove(id) {
    records.delete(id);
  },
};

function grid(terminal) {
  const lines = [];
  for (let row = 0; row < terminal.buffer.active.length; row++) {
    lines.push(terminal.buffer.active.getLine(row)?.translateToString(true) ?? "");
  }
  return lines.join("\n");
}

async function waitFor(terminal, predicate, label) {
  const deadline = performance.now() + 5000;
  while (!predicate()) {
    await new Promise((resolve) => terminal.write("", resolve));
    if (performance.now() >= deadline) throw new Error(`timed out waiting for ${label}:\n${grid(terminal)}\nrequests=${requests.length}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

const terminal = new Terminal({ cols: 100, rows: 24, allowProposedApi: true, scrollback: 1000 });
const runtime = await createFxTerminal({
  backend: "wasm",
  wasm,
  args: ["--resume", "--", "TERM_PICK_PROMPT"],
  terminal: xtermAdapter(terminal),
  env: { AI_GATEWAY_API_KEY: "term-launch-prompt-key", FX_SOUND: "0" },
  fetch,
  sessionStore,
});
await waitFor(terminal, () => grid(terminal).includes("session picker is unavailable in this host"), "the notice that this host has no picker");
// The prompt waits in the composer, so a typed key goes after it.
runtime.write("X");
await waitFor(terminal, () => grid(terminal).includes("TERM_PICK_PROMPTX"), "the launch prompt in the composer");
if (requests.length !== 0) throw new Error(`the launch prompt was sent behind the notice: ${requests.length} requests`);
runtime.write("\r");
await waitFor(terminal, () => requests.some((body) => body.includes("TERM_PICK_PROMPTX")), "the prompt sent on Enter");
if (requests.filter((body) => body.includes("TERM_PICK_PROMPT")).length !== 1) {
  throw new Error(`expected one request with the prompt, got ${requests.length} requests`);
}
await waitFor(terminal, () => grid(terminal).includes("ok"), "the answer");
runtime.write("/exit\r");
const code = await Promise.race([
  runtime.exited,
  new Promise((_, reject) => setTimeout(() => reject(new Error("timed out waiting for exit")), 5000)),
]);
if (code !== 0) throw new Error(`fx-term exited with code ${code}`);
console.log("fx-term: a bare --resume prompt waits in the composer, unsent");
