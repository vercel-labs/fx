#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxTerminal, supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/fx-term.wasm");
const wasmPath = resolve(process.argv[2] || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/tests/test-term-session-resume.mjs");
  process.exit(2);
}

const wasm = await readFile(wasmPath);
const encoded = new TextEncoder();
let fetchCalls = 0;
const requestBodies = [];
const mockFetch = async (_input, init) => {
  fetchCalls += 1;
  const body = init?.body;
  requestBodies.push(typeof body === "string" ? body : body ? new TextDecoder().decode(body) : "");
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoded.encode('data: {"type":"text-delta","id":"answer","delta":"ZXQJ"}\n\n'));
      controller.enqueue(encoded.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n'));
      controller.enqueue(encoded.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

const records = new Map();
let nextRevision = 1;
let commits = 0;
const sessionStore = {
  load(id) {
    const record = records.get(id);
    return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
  },
  commit(id, bytes, expectedRevision) {
    const current = records.get(id);
    if (current?.revision !== expectedRevision) {
      const error = new Error("session revision conflict");
      error.code = "FX_SESSION_REVISION_CONFLICT";
      throw error;
    }
    const revision = String(nextRevision++);
    records.set(id, { bytes: bytes.slice(), revision, updatedAtMs: Date.now() });
    commits += 1;
    return { revision };
  },
  list() {
    return [...records.entries()].map(([id, record]) => ({
      id,
      updatedAtMs: record.updatedAtMs,
    }));
  },
  remove(id) {
    records.delete(id);
  },
};

function createTerminalCapture() {
  const decoder = new TextDecoder();
  let text = "";
  return {
    terminal: {
      cols: 80,
      rows: 24,
      write(value) {
        const bytes = value instanceof Uint8Array ? value : encoded.encode(value);
        text += decoder.decode(bytes, { stream: true });
      },
      async drain() {},
      onData() { return () => {}; },
      onResize() { return () => {}; },
    },
    text() { return text; },
  };
}

async function waitFor(predicate, label, diagnostics = () => "") {
  const deadline = performance.now() + 5000;
  while (!predicate()) {
    if (performance.now() >= deadline) {
      throw new Error(`timed out waiting for ${label}: ${diagnostics()}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function start(args = []) {
  const capture = createTerminalCapture();
  const runtime = await createFxTerminal({
  backend: "wasm",
    wasm,
    args,
    terminal: capture.terminal,
    env: { AI_GATEWAY_API_KEY: "term-session-test-key", FX_THEME: "dark" },
    fetch: mockFetch,
    sessionStore,
  });
  await waitFor(
    () => capture.text().includes(args.length ? "session resumed" : "Run /help for commands"),
    "fx-term startup",
    () => `output=${JSON.stringify(capture.text().slice(-1000))}`,
  );
  return { capture, runtime };
}

async function exit(runtime, label) {
  runtime.write("/exit\r");
  const exitCode = await Promise.race([
    runtime.exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label} exit`)), 5000)),
  ]);
  if (exitCode !== 0) throw new Error(`${label} exited with code ${exitCode}`);
}

const first = await start();
first.runtime.write("remember this browser turn\r");
await waitFor(
  () => fetchCalls === 1,
  "gateway response",
  () => `commits=${commits}, fetches=${fetchCalls}, output=${JSON.stringify(first.capture.text().slice(-1000))}`,
);
// A one-request turn commits twice: the save before its model request, then the whole turn.
await waitFor(
  () => commits === 2,
  "completed-turn session commit",
  () => `commits=${commits}, fetches=${fetchCalls}, output=${JSON.stringify(first.capture.text().slice(-1000))}`,
);
await exit(first.runtime, "first terminal");

const second = await start(["--resume", "last"]);
const restoredBeforeInput = second.capture.text();
if (!restoredBeforeInput.includes("remember this browser turn")) {
  throw new Error("second terminal did not replay the restored user prompt before input");
}
if (!restoredBeforeInput.includes("ZXQJ")) {
  throw new Error("second terminal did not replay the restored assistant reply before input");
}
if (fetchCalls !== 1) throw new Error("restore triggered an unexpected gateway request");
await exit(second.runtime, "second terminal");

// A snapshot published libfx 0.0.13 saved, before v1 sessions were removed
// (D63): its bytes load unchanged, the conversation replays, and the next
// turn sends the model the restored history.
const saved = JSON.parse(await readFile(resolve(scriptDir, "fixtures/libfx-0.0.13-term-session.json"), "utf8"));
if (saved.libfx !== "0.0.13") throw new Error(`the fixture names libfx ${saved.libfx}`);
records.clear();
records.set(saved.id, { bytes: new Uint8Array(Buffer.from(saved.snapshot, "base64")), revision: "libfx-0.0.13", updatedAtMs: 1 });
const restored = await start(["--resume", saved.id]);
const replayed = restored.capture.text();
if (!replayed.includes("remember the plum orchard") || !replayed.includes("PLUMQ")) {
  throw new Error(`the libfx 0.0.13 snapshot did not replay: ${JSON.stringify(replayed.slice(-1000))}`);
}
const sentBefore = requestBodies.length;
const commitsBefore = commits;
restored.runtime.write("what did I ask you to remember\r");
await waitFor(
  // The same two commits as the first turn: the save before its request, then the whole turn.
  () => requestBodies.length === sentBefore + 1 && commits === commitsBefore + 2,
  "the restored session's next turn",
  () => `commits=${commits}, fetches=${fetchCalls}, output=${JSON.stringify(restored.capture.text().slice(-1000))}`,
);
if (!requestBodies.at(-1).includes("remember the plum orchard")) {
  throw new Error("the next turn did not send the model the restored history");
}
await exit(restored.runtime, "restored terminal");

const baselineSummary = `commits=${commits}, records=${records.size}, restored_prompt=true, restored_reply=true, libfx_0.0.13_snapshot=true`;

const textDecoder = new TextDecoder();

function stripAnsi(text) {
  return text
    .replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "")
    .replace(/\x1b\][^\x07\x1b]*(\x07|\x1b\\)/g, "");
}

function sseResponse(events) {
  const payload = `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`;
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoded.encode(payload));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
}

function sseText(delta) {
  return sseResponse([
    { type: "text-delta", id: "answer", delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } },
  ]);
}

function sseToolCall(toolCallId, command) {
  return sseResponse([
    { type: "tool-call", toolCallId, toolName: "shell", input: { action: "run", command } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } },
  ]);
}

function createIsolatedStore() {
  const map = new Map();
  let rev = 1;
  let count = 0;
  return {
    records: map,
    get commits() { return count; },
    latestParsed() {
      const first = map.values().next().value;
      return first ? JSON.parse(textDecoder.decode(first.bytes)) : null;
    },
    store: {
      load(id) {
        const record = map.get(id);
        return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
      },
      commit(id, bytes, expectedRevision) {
        const current = map.get(id);
        if (current?.revision !== expectedRevision) {
          const error = new Error("session revision conflict");
          error.code = "FX_SESSION_REVISION_CONFLICT";
          throw error;
        }
        const revision = String(rev++);
        map.set(id, { bytes: bytes.slice(), revision, updatedAtMs: Date.now() });
        count += 1;
        return { revision };
      },
      list() {
        return [...map.entries()].map(([id, record]) => ({ id, updatedAtMs: record.updatedAtMs }));
      },
      remove(id) {
        map.delete(id);
      },
    },
  };
}

async function startTraced({ args = [], store, onPost }) {
  const capture = createTerminalCapture();
  const stderrDecoder = new TextDecoder();
  let stderr = "";
  const posts = [];
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm,
    args,
    terminal: capture.terminal,
    env: {
      AI_GATEWAY_API_KEY: "term-session-test-key",
      FX_THEME: "dark",
      FX_TRACE: "1",
      FX_TRACE_STDERR: "1",
      FX_TRACE_LOG: "stderr",
    },
    sessionStore: store,
    stderr(chunk) {
      stderr += stderrDecoder.decode(chunk, { stream: true });
    },
    async fetch(_input, init = {}) {
      if ((init.method || "GET").toUpperCase() === "GET") {
        return new Response(JSON.stringify({ object: "list", data: [] }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      const body = init.body;
      const text = typeof body === "string" ? body : body ? textDecoder.decode(body) : "";
      if (text.includes("Generate a short title")) return sseText("Title");
      posts.push(text);
      return onPost(posts.length, text, init);
    },
  });
  await waitFor(
    () => {
      const plain = stripAnsi(capture.text());
      return plain.includes("session resumed") || plain.includes("Run /help for commands");
    },
    `fx-term startup (${args.join(" ") || "new"})`,
    () => `output=${JSON.stringify(stripAnsi(capture.text()).slice(-600))}, stderr=${JSON.stringify(stderr.slice(-600))}`,
  );
  return {
    capture,
    runtime,
    posts,
    plain: () => stripAnsi(capture.text()),
    stderr: () => stderr,
  };
}

async function stopRuntime(runtime, label) {
  try {
    await exit(runtime, label);
  } catch {
    runtime.abort();
    await Promise.race([runtime.exited.catch(() => {}), new Promise((resolve) => setTimeout(resolve, 2000))]);
  }
}

function assertResumedWithoutDrop(instance, label) {
  const dropLine = instance.stderr().split("\n").find((line) => line.includes("InvalidSessionFormat") || line.includes("outcome=dropped"));
  if (!instance.plain().includes("session resumed") || dropLine) {
    throw new Error(`${label} did not resume cleanly: ${dropLine || "missing 'session resumed' banner"}`);
  }
}

const extraCases = [];
async function runExtraCase(name, fn) {
  try {
    await fn();
    extraCases.push({ name, ok: true });
    console.log(`PASS: ${name}`);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    extraCases.push({ name, ok: false, message });
    console.error(`FAIL: ${name}: ${message}`);
  }
}

// Control: turn 1 stays text-only (execution schema 15, empty tool_steps) and
// turn 2 records a tool result under the earlier schema without saved rules.
await runExtraCase("text-only turn 1 at schema 15 then tool-call turn 2 resumes last", async () => {
  const isolated = createIsolatedStore();
  let step = 0;
  const firstRun = await startTraced({
    store: isolated.store,
    onPost() {
      step += 1;
      if (step === 1) return sseText("CTRL_T1_REPLY");
      if (step === 2) return sseToolCall("ctrl_call_1", "echo ok");
      return sseText("CTRL_T2_REPLY");
    },
  });
  try {
    firstRun.runtime.write("CTRL_T1_PROMPT\r");
    await waitFor(
      () => isolated.latestParsed()?.history?.length === 1 && firstRun.plain().includes("CTRL_T1_REPLY"),
      "control turn 1 commit",
      () => `commits=${isolated.commits}, step=${step}`,
    );
    firstRun.runtime.write("CTRL_T2_PROMPT\r");
    await waitFor(
      () => {
        const doc = isolated.latestParsed();
        return doc?.history?.length === 2
          && doc.history[0]?.execution?.schema_version === 15
          && doc.history[0]?.execution?.tool_steps?.length === 0
          && doc.history[1]?.execution?.tool_steps?.[0]?.tool_results?.length === 1
          && firstRun.plain().includes("CTRL_T2_REPLY");
      },
      "control turn 2 tool-result commit",
      () => `commits=${isolated.commits}, step=${step}, doc=${JSON.stringify(isolated.latestParsed()?.history?.map((t) => t.execution?.schema_version))}`,
    );
  } finally {
    await stopRuntime(firstRun.runtime, "control first terminal");
  }

  const originalId = [...isolated.records.keys()][0];
  if (!originalId || isolated.records.size !== 1) {
    throw new Error(`expected 1 saved session, got ${isolated.records.size}`);
  }

  const resumedRun = await startTraced({
    args: ["--resume", "last"],
    store: isolated.store,
    onPost: () => sseText("CTRL_T3_REPLY"),
  });
  try {
    assertResumedWithoutDrop(resumedRun, "control resume");
    resumedRun.runtime.write("CTRL_T3_FOLLOWUP\r");
    await waitFor(
      () => resumedRun.plain().includes("CTRL_T3_REPLY") && resumedRun.posts.length >= 1,
      "control follow-up reply",
      () => `posts=${resumedRun.posts.length}`,
    );
    if (isolated.records.size !== 1 || !isolated.records.has(originalId)) {
      throw new Error(`expected session ${originalId} to stay intact, got ${JSON.stringify([...isolated.records.keys()])}`);
    }
    if (!resumedRun.posts[0].includes("CTRL_T1_PROMPT") || !resumedRun.posts[0].includes("CTRL_T2_PROMPT")) {
      throw new Error("control follow-up request omitted prior turn prompts");
    }
  } finally {
    await stopRuntime(resumedRun.runtime, "control resumed terminal");
  }
});

// Turn 1 in a workspace-less terminal saves rules (execution schema 15) and
// a tool result; reloading with --resume last must decode it cleanly.
await runExtraCase("turn 1 tool result at schema 15 resumes last without workspace", async () => {
  const isolated = createIsolatedStore();
  let step = 0;
  const firstRun = await startTraced({
    store: isolated.store,
    onPost() {
      step += 1;
      if (step === 1) return sseToolCall("v15_call_1", "echo ok");
      return sseText("V15_T1_REPLY");
    },
  });
  try {
    firstRun.runtime.write("V15_T1_PROMPT\r");
    await waitFor(
      () => {
        const doc = isolated.latestParsed();
        return doc?.history?.length === 1
          && doc.history[0]?.execution?.schema_version === 15
          && doc.history[0]?.execution?.tool_steps?.[0]?.tool_results?.length === 1
          && firstRun.plain().includes("V15_T1_REPLY");
      },
      "schema 15 turn 1 tool-result commit",
      () => `commits=${isolated.commits}, step=${step}, doc=${JSON.stringify(isolated.latestParsed()?.history?.map((t) => t.execution?.schema_version))}`,
    );
  } finally {
    await stopRuntime(firstRun.runtime, "schema 15 first terminal");
  }

  const originalId = [...isolated.records.keys()][0];
  if (!originalId || isolated.records.size !== 1) {
    throw new Error(`expected 1 saved session, got ${isolated.records.size}`);
  }

  const resumedRun = await startTraced({
    args: ["--resume", "last"],
    store: isolated.store,
    onPost: () => sseText("V15_T2_REPLY"),
  });
  try {
    assertResumedWithoutDrop(resumedRun, "schema 15 turn 1 resume");
    resumedRun.runtime.write("V15_T2_FOLLOWUP\r");
    await waitFor(
      () => resumedRun.plain().includes("V15_T2_REPLY") && resumedRun.posts.length >= 1,
      "schema 15 follow-up reply",
      () => `posts=${resumedRun.posts.length}`,
    );
    if (isolated.records.size !== 1 || !isolated.records.has(originalId)) {
      throw new Error(`expected session ${originalId} to stay intact, got ${JSON.stringify([...isolated.records.keys()])}`);
    }
    if (!resumedRun.posts[0].includes("V15_T1_PROMPT")) {
      throw new Error("schema 15 follow-up request omitted the prior turn prompt");
    }
  } finally {
    await stopRuntime(resumedRun.runtime, "schema 15 resumed terminal");
  }
});

// Mid-turn reload after a tool result is checkpointed under execution schema 15.
await runExtraCase("mid-turn tool result at schema 15 resumes by id without workspace", async () => {
  const isolated = createIsolatedStore();
  let step = 0;
  const firstRun = await startTraced({
    store: isolated.store,
    onPost(_n, _body, init) {
      step += 1;
      if (step === 1) return sseToolCall("v15_mid_call_1", "echo ok");
      return new Promise((_resolve, reject) => {
        init.signal?.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")), { once: true });
      });
    },
  });
  try {
    firstRun.runtime.write("V15_MID_PROMPT\r");
    await waitFor(
      () => {
        const rec = isolated.latestParsed()?.recovery_checkpoint;
        return rec?.execution?.schema_version === 15
          && rec.execution.tool_steps?.[0]?.tool_results?.length === 1;
      },
      "schema 15 mid-turn tool-result checkpoint",
      () => `commits=${isolated.commits}, step=${step}, rec=${JSON.stringify(isolated.latestParsed()?.recovery_checkpoint?.execution?.schema_version)}`,
    );
  } finally {
    firstRun.runtime.abort();
    await Promise.race([firstRun.runtime.exited.catch(() => {}), new Promise((resolve) => setTimeout(resolve, 2000))]);
  }

  const originalId = [...isolated.records.keys()][0];
  if (!originalId || isolated.records.size !== 1) {
    throw new Error(`expected 1 saved session, got ${isolated.records.size}`);
  }

  const resumedRun = await startTraced({
    args: ["--resume", originalId],
    store: isolated.store,
    onPost: () => sseText("V15_MID_AFTER"),
  });
  try {
    assertResumedWithoutDrop(resumedRun, "schema 15 mid-turn resume");
    resumedRun.runtime.write("V15_MID_NEXT\r");
    await waitFor(
      () => resumedRun.plain().includes("V15_MID_AFTER") && resumedRun.posts.length >= 1,
      "schema 15 mid-turn follow-up reply",
      () => `posts=${resumedRun.posts.length}`,
    );
    if (isolated.records.size !== 1 || !isolated.records.has(originalId)) {
      throw new Error(`expected session ${originalId} to stay intact, got ${JSON.stringify([...isolated.records.keys()])}`);
    }
    if (!resumedRun.posts.some((body) => body.includes("V15_MID_PROMPT"))) {
      throw new Error("schema 15 mid-turn follow-up request omitted the interrupted turn prompt");
    }
  } finally {
    await stopRuntime(resumedRun.runtime, "schema 15 mid-turn resumed terminal");
  }
});

const failedCases = extraCases.filter((entry) => !entry.ok);
if (failedCases.length > 0) {
  throw new Error(`${failedCases.length} of ${extraCases.length} extra term session resume cases failed`);
}
console.log(`term session resume passed: ${baselineSummary}, extra_cases=${extraCases.length}`);
