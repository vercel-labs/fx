#!/usr/bin/env node
// The browser terminal runs each turn on the app's own stack. A finished
// turn's commit can wait behind paced text: its words still reveal, and the
// tool row after them holds the drain. A prompt typed meanwhile must start
// only after that commit, with the finished turn in its context, and nothing
// it saves may come before the commit: not its first piece, and not the
// compaction that its start runs when turn one filled the context.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import xtermHeadless from "@xterm/headless";
import { createFxTerminal, supportsJspi, xtermAdapter } from "../node.js";

const { Terminal } = xtermHeadless;
const wasmPath = resolve(process.argv[2] || fileURLToPath(new URL("../../zig-out/bin/fx-term.wasm", import.meta.url)));
if (!supportsJspi()) {
  console.error("JSPI is required: node --experimental-wasm-jspi sdk/node/test-term-commit-order.mjs");
  process.exit(2);
}

const decoder = new TextDecoder();
const pacedWords = Array.from({ length: 400 }, (_, index) => `word${index}`).join(" ");

function sse(events) {
  return new Response(`${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}
function finalText(text, inputTokens = 3) {
  return sse([
    { type: "text-delta", id: "answer", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: inputTokens }, outputTokens: { total: 5 } } },
  ]);
}

async function scenario(name, { compacts }) {
  const commits = [];
  const records = new Map();
  let revision = 0;
  const sessionStore = {
    load(id) {
      const record = records.get(id);
      return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
    },
    commit(id, bytes, expectedRevision) {
      const current = records.get(id);
      if (current?.revision !== expectedRevision) {
        throw Object.assign(new Error("session revision conflict"), { code: "FX_SESSION_REVISION_CONFLICT" });
      }
      const next = String(++revision);
      records.set(id, { bytes: bytes.slice(), revision: next, updatedAtMs: Date.now() });
      commits.push(decoder.decode(bytes));
      return { revision: next };
    },
    list() { return [...records].map(([id, value]) => ({ id, updatedAtMs: value.updatedAtMs })); },
    remove(id) { records.delete(id); },
  };

  const requests = [];
  let summaries = 0;
  let turnOneDone = false;
  const fetch = async (_url, init = {}) => {
    if ((init.method ?? "GET") === "GET") {
      return Response.json({ object: "list", data: [{ id: "test/order-model", type: "language", released: 1, tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
    }
    const body = JSON.parse(typeof init.body === "string" ? init.body : decoder.decode(init.body));
    const messages = body.prompt ?? body.messages ?? [];
    const text = JSON.stringify(messages);
    const last = JSON.stringify(messages.at(-1) ?? "");
    if ((body.toolChoice?.type === "none" && body.tools?.length === 0) || last.includes("Write the compaction notes")) {
      summaries += 1;
      // Notes in the form fx asks for, under every heading a request can
      // list; fx keeps only the turns it asked for.
      const notes = Array.from({ length: 40 }, (_, index) => `Turn ${index + 1}\nIn between: SUMMARY_OF_TURN_ONE`);
      return finalText([...notes, "Turn in progress\nIn between: SUMMARY_OF_TURN_ONE"].join("\n\n"));
    }
    requests.push(text);
    if (last.includes("TURN_TWO_PROMPT")) return finalText("TURN_TWO_DONE");
    if (text.includes("turn-one-shell")) {
      turnOneDone = true;
      // Near the 128K window, so turn two's start compacts.
      return finalText("TURN_ONE_DONE", compacts ? 120000 : 3);
    }
    if (last.includes("TURN_ONE_PROMPT")) {
      return sse([
        { type: "text-delta", id: "words", delta: pacedWords },
        { type: "tool-call", toolCallId: "turn-one-shell", toolName: "shell", input: { action: "run", command: "printf ok" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    throw new Error(`unexpected gateway request: ${last}`);
  };

  const terminal = new Terminal({ cols: 100, rows: 34, allowProposedApi: true, scrollback: 4000 });
  let stderr = "";
  const config = new Map([["model", "test/order-model"], ["mode", "auto"]]);
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm: await readFile(wasmPath),
    terminal: xtermAdapter(terminal),
    env: { AI_GATEWAY_API_KEY: "order-key", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1" },
    fetch,
    sessionStore,
    configStore: { get(id) { return config.get(id) ?? null; }, set(id, value) { config.set(id, value); } },
    stderr(chunk) { stderr += decoder.decode(chunk, { stream: true }); },
    workspace: {
      info: { version: 1, root: "/workspace", cwd: "/workspace", home: "/home/visitor", gitAvailable: false, ephemeral: true },
      permission: "allow-sandboxed",
      exec() { return { stdout: "ok\n", stderr: "", exitCode: 0 }; },
    },
  });
  const grid = () => {
    const lines = [];
    for (let row = 0; row < terminal.buffer.active.length; row += 1) lines.push(terminal.buffer.active.getLine(row)?.translateToString(true) ?? "");
    return lines.join("\n");
  };
  async function waitFor(predicate, label, timeout = 20_000) {
    const deadline = performance.now() + timeout;
    while (!predicate()) {
      await new Promise((done) => terminal.write("", done));
      assert(performance.now() < deadline, `${name}: timed out waiting for ${label}:\n${stderr}\n${grid().slice(-3000)}`);
      await new Promise((done) => setTimeout(done, 5));
    }
  }

  try {
    await waitFor(() => grid().includes("𝒇x"), "startup");
    if (compacts) {
      // The window comes from the catalog, so it must be loaded before the
      // usage that fills it.
      runtime.write("/model\r");
      await waitFor(() => grid().includes("128K context") && /^models\s/m.test(grid()), "model capabilities loaded");
      runtime.write("\x1b");
      await waitFor(() => !/^models\s/m.test(grid()), "model catalog closed");
    }
    runtime.write("TURN_ONE_PROMPT\r");
    await waitFor(() => turnOneDone, "turn one's last request");
    // Typed while turn one's words still reveal.
    runtime.write("TURN_TWO_PROMPT\r");
    await waitFor(() => grid().includes("TURN_TWO_DONE") && grid().includes("word399"), "both turns shown");
    await waitFor(() => commits.some((snapshot) => snapshot.includes("TURN_TWO_DONE")), "turn two committed");

    const turnTwoRequest = requests.find((text) => text.includes("TURN_TWO_PROMPT"));
    const firstTurnOneCommit = commits.findIndex((snapshot) => snapshot.includes("TURN_ONE_DONE"));
    const firstTurnTwoSave = commits.findIndex((snapshot) => snapshot.includes("TURN_TWO_PROMPT"));
    // Once turn two saved its prompt, every later snapshot keeps it: a late
    // commit of turn one must not clear turn two's checkpoint.
    const turnTwoDropped = commits.findIndex((snapshot, index) => index > firstTurnTwoSave && !snapshot.includes("TURN_TWO_PROMPT"));
    const firstSummarySave = commits.findIndex((snapshot) => snapshot.includes("SUMMARY_OF_TURN_ONE"));
    const finalSnapshot = commits.at(-1);
    const facts = {
      turnTwoSawTurnOne: turnTwoRequest.includes("TURN_ONE_DONE") || turnTwoRequest.includes("SUMMARY_OF_TURN_ONE"),
      firstTurnOneCommit,
      firstTurnTwoSave,
      turnTwoDropped,
      summaries,
      firstSummarySave,
      turnOneInFinal: finalSnapshot.split("TURN_ONE_DONE").length - 1,
      commits: commits.length,
    };
    if (process.env.FX_ORDER_DUMP) {
      for (const [index, snapshot] of commits.entries()) console.log(`--- commit ${index}\n${snapshot.slice(0, 1500)}`);
    }
    console.log(`${name}: ${JSON.stringify(facts)}`);
    // Turn two's model request carries turn one (`tests/tla/subagent/MainMail.tla` CommitBeforeNextTurn).
    assert(facts.turnTwoSawTurnOne, `${name}: turn two's request lacks turn one`);
    // Turn two saves nothing before turn one's commit (PieceAfterCommit).
    assert(firstTurnOneCommit >= 0 && firstTurnOneCommit < firstTurnTwoSave, `${name}: turn two saved before turn one's commit`);
    assert.equal(turnTwoDropped, -1, `${name}: a later snapshot dropped turn two's saved prompt`);
    if (compacts) {
      // The summary that covers turn one is saved after turn one's commit,
      // so a reload shows turn one at most once (CommitBeforeCompaction).
      assert.equal(summaries, 1, `${name}: turn two's start did not compact`);
      assert(firstSummarySave > firstTurnOneCommit, `${name}: the summary was saved before turn one's commit`);
      assert(facts.turnOneInFinal <= 1, `${name}: the saved session holds turn one twice`);
    } else {
      assert.equal(summaries, 0, `${name}: compacted without a full context`);
    }
    runtime.write("/exit\r");
    assert.equal(await Promise.race([runtime.exited, new Promise((_, reject) => setTimeout(() => reject(new Error("exit timeout")), 5000))]), 0);
    assert.equal(stderr, "");
  } finally {
    terminal.dispose();
  }
}

await scenario("typed prompt", { compacts: false });
await scenario("typed prompt that compacts", { compacts: true });
console.log("term commit order passed");
