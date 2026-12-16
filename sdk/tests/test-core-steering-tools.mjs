#!/usr/bin/env node
// fx-core.wasm runs a step's tool calls on the host's one thread, and before
// each call it runs the host's steering pulse (`pulseHostSteering`). Here the
// model asks for two tool calls at once and sends each whole, as a `tool-call`
// event with no streamed arguments before it, and the host acts while the
// first tool runs. The step works on tools from its first call to its last,
// so a steer waits for both tools and joins the next request of the same
// turn, a handoff ends the turn only at the boundary after both tools
// (`tests/tla/sdk/DurableSteer.tla`), and a host that closes its steering
// still keeps the second call from starting.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { supportsJspi } from "../node.js";
import { createFxEngine } from "../fx-sdk.js";
import { wasmRuntimeFactory } from "../wasm-runtime.js";

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
const encoder = new TextEncoder();
const decoder = new TextDecoder();

function sse(events) {
  return new Response(
    encoder.encode(`${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`),
    { status: 200, headers: { "content-type": "text/event-stream" } },
  );
}

async function withTimeout(promise, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 10000);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

// An agent whose first model request answers with two whole calls of the
// `work` tool, and every later one with text. `whileFirstToolRuns` is what
// the host does while the first call runs; each call still returns normally.
// `onCoreMessage` sees each message the core sends as the core writes it.
async function twoToolAgent(whileFirstToolRuns, onCoreMessage = () => {}) {
  const run = { requests: [], calls: [], runtime: null, turn: null };
  async function fetch(_input, init = {}) {
    if ((init.method ?? "GET") === "GET") {
      return new Response('{"object":"list","data":[]}', { status: 200, headers: { "content-type": "application/json" } });
    }
    run.requests.push(typeof init.body === "string" ? init.body : decoder.decode(init.body));
    if (run.requests.length > 1) {
      return sse([
        { type: "text-delta", id: "answer", delta: `REPLY_${run.requests.length}` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    return sse([
      { type: "tool-call", toolCallId: "work_1", toolName: "work", input: { n: 1 } },
      { type: "tool-call", toolCallId: "work_2", toolName: "work", input: { n: 2 } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
  }
  const agent = await createFxEngine({
    apiKey: "steering-tools-key",
    model: "steering/model",
    fetch,
    onEvent: (event) => { if (event.type === "acp.receive") onCoreMessage(event.message, run); },
    runtimeFactory: async (options) => (run.runtime = await wasmRuntimeFactory(wasm)(options)),
    tools: [{
      name: "work",
      description: "Do one piece of work",
      inputSchema: { type: "object", properties: { n: { type: "number" } } },
      async execute(input) {
        run.calls.push(input.n);
        if (input.n === 1) await whileFirstToolRuns(run);
        await new Promise((resolveTick) => setTimeout(resolveTick, 0));
        return `WORK_DONE_${input.n}`;
      },
    }],
  });
  run.prompt = async (text) => {
    run.turn = agent.prompt(text);
    const events = [];
    const drain = (async () => { for await (const event of run.turn) events.push(event); })();
    const [result] = await withTimeout(Promise.all([run.turn.result, drain]), `the prompt "${text}"`);
    return { result, events, toolEnds: events.filter((event) => event.type === "tool_end") };
  };
  run.close = () => withTimeout(agent.close().catch(() => {}), "close");
  return run;
}

const bothToolsEnded = [["work_1", "WORK_DONE_1", false], ["work_2", "WORK_DONE_2", false]];
const ends = (toolEnds) => toolEnds.map((event) => [event.id, event.content, event.isError]);

const cases = {
  // A steer the host queues while the first tool runs waits for the second
  // tool, then joins the turn's next request with both results. The steer
  // settles only once the turn takes it, after both tools, so the first tool
  // starts it and the case awaits it after the prompt: a tool that awaited
  // it would wait for itself (#5706).
  async steer() {
    const steerText = "STEER_SENT_DURING_WORK_1";
    let steered = null;
    const run = await twoToolAgent(({ turn }) => {
      steered = turn.steer(steerText);
      // Awaited below; a rejection before then must not end the process.
      steered.catch(() => {});
    });
    try {
      const { result, events, toolEnds } = await run.prompt("do the work");
      assert.deepEqual(await steered, { id: steered.id }, "the turn took the steer");
      assert.deepEqual(run.calls, [1, 2], "both tools ran");
      assert.deepEqual(ends(toolEnds), bothToolsEnded, "no tool was cancelled");
      const order = events
        .filter((event) => event.type === "tool_end" || (event.type === "user_message" && event.id === steered.id))
        .map((event) => (event.type === "tool_end" ? event.id : event.text));
      assert.deepEqual(order, ["work_1", "work_2", steerText], "the turn took the steer after both tools");
      assert.equal(run.requests.length, 2, "the steer joined a second request of the same turn");
      for (const text of ["WORK_DONE_1", "WORK_DONE_2", steerText]) {
        assert.ok(run.requests[1].includes(text), `the second request holds ${text}`);
      }
      assert.equal(result.stopReason, "end_turn");
    } finally {
      await run.close();
    }
  },

  // A handoff the host asks for while the first tool runs ends the turn at
  // the boundary after both tools, and the next prompt's request holds both
  // results.
  async handoff() {
    let handedOff = null;
    const run = await twoToolAgent(({ runtime }) => { handedOff = runtime.handOffSteering(); });
    try {
      const { result, toolEnds } = await run.prompt("do the work");
      assert.equal(handedOff, true, "the running turn took the handoff");
      assert.deepEqual(run.calls, [1, 2], "the handoff waited for the second tool");
      assert.deepEqual(ends(toolEnds), bothToolsEnded, "no tool was cancelled");
      assert.equal(run.requests.length, 1, "the turn ended at the boundary after its tools");
      assert.equal(result.stopReason, "end_turn");
      const next = await run.prompt("go on");
      assert.equal(next.result.stopReason, "end_turn");
      assert.equal(run.requests.length, 2);
      assert.ok(!run.requests[1].includes("<turn_aborted>"), "a handoff is not a user cancellation");
      for (const text of ["WORK_DONE_1", "WORK_DONE_2"]) {
        assert.ok(run.requests[1].includes(text), `the next prompt's request holds ${text}`);
      }
    } finally {
      await run.close();
    }
  },

  // From #6780's deep review (FXC-5049): the web core hears a user cancel
  // only as closed steering, so a cancel after a handoff the turn had noted
  // was saved as the handoff, and the next request told the model nothing
  // was cancelled. The cancel comes as the second tool's result goes out,
  // with no tool running.
  async handoffThenCancel() {
    let cancelled = false;
    const run = await twoToolAgent(
      ({ runtime }) => { runtime.handOffSteering(); },
      (message, { turn }) => {
        const update = message.params?.update;
        if (cancelled || update?.sessionUpdate !== "tool_call_update" || update.toolCallId !== "work_2" || update.status !== "completed") return;
        cancelled = true;
        turn.cancel();
      },
    );
    try {
      const { result } = await run.prompt("do the work");
      assert.ok(cancelled, "the user cancelled after the second tool");
      assert.deepEqual(run.calls, [1, 2], "both tools ran");
      assert.equal(result.stopReason, "cancelled");
      const next = await run.prompt("go on");
      assert.equal(next.result.stopReason, "end_turn");
      assert.equal(run.requests.length, 2);
      assert.ok(run.requests[1].includes("<turn_aborted>"), "the user's cancel reaches the next request");
    } finally {
      await run.close();
    }
  },

  // A host that closes its steering while the first tool runs stops the turn
  // there: the second call never starts and no model request follows.
  async closed() {
    const run = await twoToolAgent(({ runtime }) => { runtime.closeSteering(); });
    try {
      const { result } = await run.prompt("do the work");
      assert.deepEqual(run.calls, [1], "the second tool never started");
      assert.equal(run.requests.length, 1, "no model request follows the cancel");
      assert.equal(result.stopReason, "cancelled");
    } finally {
      await run.close();
    }
  },
};

// Every case runs, so one run reports each case that fails.
const failed = [];
for (const [name, run] of Object.entries(cases)) {
  try {
    await run();
    console.log(`ok ${name}`);
  } catch (error) {
    failed.push(name);
    console.error(`FAIL ${name}: ${error.stack}`);
  }
}
if (failed.length > 0) {
  console.error(`core steering tools failed: ${failed.join(", ")}`);
  process.exit(1);
}
console.log("core steering tools passed: two whole tool calls; a steer during the first joined the next request with both results, a handoff waited for the second tool, and closed steering stopped the second tool");
