#!/usr/bin/env node
// A steer on a plain turn that the cancel leaves untaken runs in the next turn,
// as src/protocol/spec/sh-fx.md "Steers" says. Today the native core drops it
// at the turn's end, and the wasm SDK clears it at the cancel, so the next turn
// never gets it. A turn that ends on its own with the steer untaken is not
// reachable from the plain SDK (no yield without a journal, and a steer during
// a reply is taken), so the core tests cover that case.
// A journaled session (`journal-cancel-now`) hands the steer back the same way: the journal holds it, and it runs next.
// `cancel-later` cancels 300 ms after the steer, when its request already carries the steer: it must then run once, not twice.
// In withdraw-after-cancel mode the host takes the untaken steer back before
// the next turn: withdraw_steer answers withdrawn, and no turn runs it
// (sh-fx.md "Host steering").
// Usage: node test-plain-steer-next-turn.mjs [native|wasm] [cancel-now|cancel-later|journal-cancel-now|withdraw-after-cancel,...]
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-plain-steer-next-turn.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const STEER = "keep this for next";
// A `two` mode sends this second steer right after the first, and both must run next turn, in call order.
const STEER_TWO = "and this one too";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm" ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) : undefined;

const watchdog = setTimeout(() => {
  console.error(`${backend}: no end within 60 s`);
  process.exit(4);
}, 60000);

function finish(response, text) {
  response.end([
    `data: ${JSON.stringify({ type: "text-delta", delta: text })}`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
    "data: [DONE]",
    "",
  ].join("\n\n"));
}

// A journal the session writes its records to: each record's bytes and the cursor of the last one.
function memoryJournal() {
  const records = [];
  return {
    async load() {
      return { journal: records.map((data, index) => ({ cursor: String(index), data })) };
    },
    async append({ expected, data }) {
      const head = records.length ? String(records.length - 1) : null;
      if (expected !== head) throw new Error(`fenced: expected ${expected}, head ${head}`);
      records.push(data.slice());
      return { cursor: String(records.length - 1) };
    },
  };
}

async function scenario(mode) {
  const bodies = [];
  const server = createServer((request, response) => {
    let body = "";
    request.setEncoding("utf8");
    request.on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      if (request.method === "GET") {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ object: "list", data: [{ id: "steering/model", type: "language" }] }));
        return;
      }
      bodies.push(body);
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (body.includes("next please")) return finish(response, "next-done");
      if (body.includes("start work")) {
        response.write('data: {"type":"text-delta","delta":"before"}\n\n');
        // The client stops the turn long before this timer fires.
        setTimeout(() => finish(response, "after"), 1500);
        return;
      }
      finish(response, "unexpected");
    });
  });
  await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
  const { port } = server.address();
  const agent = await createFxEngine({
    backend,
    nativeAddon: addon,
    ...(wasm ? { wasm } : {}),
    fetch: globalThis.fetch,
    apiKey: "steer-key",
    gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
    model: "steering/model",
    ...(mode.startsWith("journal-") ? { persistence: memoryJournal() } : {}),
  });

  const turn = agent.prompt("start work");
  let steer = null;
  let steerTwo = null;
  let steerId = null;
  for await (const event of turn) {
    if (!steer && event.type === "text_delta" && event.delta === "before") {
      const sent = turn.steer(STEER);
      steerId = sent.id;
      steer = sent.then(
        (value) => ({ outcome: "resolved", value }),
        (error) => ({ outcome: "rejected", message: error.message }),
      );
      if (mode.includes("two")) {
        steerTwo = turn.steer(STEER_TWO).then(
          (value) => ({ outcome: "resolved", value }),
          (error) => ({ outcome: "rejected", message: error.message }),
        );
      }
      if (mode.endsWith("cancel-now") || mode === "withdraw-after-cancel") turn.cancel();
      else if (mode.endsWith("cancel-later")) setTimeout(() => turn.cancel(), 300);
    }
  }
  const first = await turn.result;
  const steerOutcome = await steer;
  const secondOutcome = steerTwo ? await steerTwo : null;
  assert.ok(steer, `${mode}: the steer was never sent`);
  const withdrawResult = mode === "withdraw-after-cancel" ? await turn.withdraw(steerId) : null;

  const next = agent.prompt("next please");
  let nextText = "";
  for await (const event of next) if (event.type === "text_delta") nextText += event.delta;
  assert.equal((await next.result).stopReason, "end_turn", `${mode}: the next turn ends`);
  assert.equal(nextText, "next-done", `${mode}: the next turn replies`);

  const steerRequests = bodies.filter((body) => body.includes(STEER)).length;
  const lastBody = bodies.at(-1) ?? "";
  const report = {
    backend,
    mode,
    firstStopReason: first.stopReason,
    steerOutcome: steerOutcome.outcome,
    steerMessage: steerOutcome.message ?? null,
    withdrawResult,
    steerRequests,
    nextRequestHasSteer: lastBody.includes(STEER),
    requests: bodies.length,
  };
  console.log(JSON.stringify(report));
  assert.equal(steerOutcome.outcome, "resolved", `${mode}: the steer settles as accepted`);
  if (mode === "withdraw-after-cancel") {
    assert.equal(withdrawResult, "withdrawn", `${mode}: no turn took the steer, so the withdraw takes it back`);
    assert.equal(steerRequests, 0, `${mode}: a model request carried the withdrawn steer`);
    await agent.close();
    server.close();
    return;
  }
  // A request carries the whole conversation, so a placed steer stays in the later ones as history: the next
  // request must hold it once, which is one copy when the steer runs once and none when it was lost.
  const copies = lastBody.split(STEER).length - 1;
  assert.equal(copies, 1, `${mode}: the next request carries the steer ${copies} times, not once`);
  assert.ok(report.nextRequestHasSteer, `${mode}: the next turn's request does not carry the steer`);
  if (secondOutcome) {
    assert.equal(secondOutcome.outcome, "resolved", `${mode}: the second steer settles as accepted`);
    const copiesTwo = lastBody.split(STEER_TWO).length - 1;
    assert.equal(copiesTwo, 1, `${mode}: the next request carries the second steer ${copiesTwo} times, not once`);
    assert.ok(lastBody.indexOf(STEER) < lastBody.indexOf(STEER_TWO), `${mode}: the steers do not run in call order`);
  }

  await agent.close();
  server.close();
}

const modes = (process.argv[3] ?? "cancel-now,withdraw-after-cancel").split(",");
for (const mode of modes) await scenario(mode);
clearTimeout(watchdog);
console.log(`${backend}: test-plain-steer-next-turn passed`);
