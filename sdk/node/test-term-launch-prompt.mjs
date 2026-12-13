#!/usr/bin/env node
// A bare `fx --resume -- <prompt>` names no session, and fx-term.wasm has no
// session picker: it starts a fresh session, and the prompt waits in its
// composer, unsent, as it does when a picker closes without opening one (D112).
// So does a resume this host cannot open: a missing id, an empty `last`, or a
// saved session it cannot read; and a plain launch's prompt when a /new from
// keys the host passed on early replaced the launch's session.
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

/// A session store for one terminal, with `records` already saved.
function createSessionStore(records = new Map()) {
  let nextRevision = 1;
  return {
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
}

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

/// Starts fx-term with `args`, writes `early` before its first frame, as a host
/// that passes on keys typed while fx-term loads does, waits for `ready`, and
/// checks that the launch prompt `prompt` waits in the composer, unsent, and
/// goes on Enter alone.
async function launch(label, args, prompt, ready, sessionStore = createSessionStore(), early = "") {
  requests.length = 0;
  const terminal = new Terminal({ cols: 100, rows: 24, allowProposedApi: true, scrollback: 1000 });
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm,
    args,
    terminal: xtermAdapter(terminal),
    env: { AI_GATEWAY_API_KEY: "term-launch-prompt-key", FX_SOUND: "0" },
    fetch,
    sessionStore,
  });
  if (early) runtime.write(early);
  await waitFor(terminal, () => grid(terminal).includes(ready), `${label}: ${ready}`);
  // The prompt waits in the composer, so a typed key goes after it.
  runtime.write("X");
  await waitFor(terminal, () => grid(terminal).includes(`${prompt}X`), `${label}: the launch prompt in the composer`);
  if (requests.length !== 0) throw new Error(`${label}: the launch prompt was sent: ${requests.length} requests`);
  runtime.write("\r");
  await waitFor(terminal, () => requests.some((body) => body.includes(`${prompt}X`)), `${label}: the prompt sent on Enter`);
  if (requests.filter((body) => body.includes(prompt)).length !== 1) {
    throw new Error(`${label}: expected one request with the prompt, got ${requests.length} requests`);
  }
  await waitFor(terminal, () => grid(terminal).includes("ok"), `${label}: the answer`);
  runtime.write("/exit\r");
  const code = await Promise.race([
    runtime.exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`${label}: timed out waiting for exit`)), 5000)),
  ]);
  if (code !== 0) throw new Error(`${label}: fx-term exited with code ${code}`);
}

await launch("bare --resume", ["--resume", "--", "TERM_PICK_PROMPT"], "TERM_PICK_PROMPT", "session picker is unavailable in this host");
// A resume this host cannot open starts a fresh session, which the launch did
// not name, so its prompt waits in the composer the same way (D112).
await launch("--resume of a missing id", ["--resume", "no-such-session", "--", "TERM_MISSING_PROMPT"], "TERM_MISSING_PROMPT", "Run /help for commands");
await launch("--resume last with nothing saved", ["--resume", "last", "--", "TERM_LAST_PROMPT"], "TERM_LAST_PROMPT", "Run /help for commands");
const unreadable = new Map([["broken-session", { bytes: new TextEncoder().encode("not a session"), revision: "1", updatedAtMs: 1 }]]);
await launch("--resume of a session that cannot be read", ["--resume", "broken-session", "--", "TERM_BROKEN_PROMPT"], "TERM_BROKEN_PROMPT", "Run /help for commands", createSessionStore(unreadable));
// A /new that runs before the first frame replaces the plain launch's new
// session, so its prompt waits in the composer of the session /new opened.
await launch("a /new before the first frame", ["TERM_NEW_PROMPT"], "TERM_NEW_PROMPT", "Run /help for commands", createSessionStore(), "/new\r");
console.log("fx-term: a launch prompt waits in the composer, unsent, when a resume or a /new opens a fresh session");
