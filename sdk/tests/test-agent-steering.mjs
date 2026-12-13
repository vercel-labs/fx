#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";
import { testHooks } from "./hooks-fixture.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-steering.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm"
  ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"))
  : undefined;
let modelRequests = 0;

const finish = (response, text) => {
  response.end([
    `data: ${JSON.stringify({ type: "text-delta", delta: text })}`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":2},"outputTokens":{"total":1}}}',
    "data: [DONE]",
    "",
  ].join("\n\n"));
};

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

    modelRequests += 1;
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (modelRequests === 1) {
      response.write('data: {"type":"text-delta","delta":"before"}\n\n');
      setTimeout(() => {
        response.end([
          'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
          "data: [DONE]",
          "",
        ].join("\n\n"));
      }, 300);
      return;
    }
    if (modelRequests === 2) {
      assert.ok(body.includes("<user_steering>"), "next model step omitted the steering boundary");
      assert.ok(body.includes("focus on") && body.includes("tests"), "next model step omitted steering text");
      assert.ok(body.includes("before"), "next model step omitted in-flight assistant work");
      finish(response, "after");
      return;
    }
    if (modelRequests === 3) {
      assert.ok(body.includes("focus on") && body.includes("tests"), "checkpoint omitted applied steering");
      assert.ok(body.includes("after"), "checkpoint omitted the completed steered response");
      finish(response, "restored");
      return;
    }
    if (modelRequests === 4) {
      response.write('data: {"type":"text-delta","delta":"cancel-start"}\n\n');
      return;
    }
    assert.equal(modelRequests, 5, "unexpected extra model request");
    assert.ok(!body.includes("drop this steering"), "cancelled steering leaked into the next prompt");
    finish(response, "clean");
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

const options = (checkpoint) => ({
  ...(testHooks ? { hooks: testHooks } : {}),
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  ...(checkpoint ? { checkpoint } : {}),
  fetch,
  apiKey: "steering-key",
  gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
  model: "steering/model",
});

let agent;
try {
  agent = await createFxEngine(options());
  const turn = agent.prompt("start work");
  const events = [];
  let steered = null;
  for await (const event of turn) {
    events.push(event);
    if (!steered && event.type === "text_delta" && event.delta === "before") {
      steered = await turn.steer([
        { type: "text", text: "focus on" },
        { type: "text", text: "tests" },
      ]);
    }
  }
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.deepEqual(
    events.filter((event) => event.type === "text_delta" || event.type === "user_message"),
    [
      { type: "text_delta", delta: "before" },
      // The steer shows where it joined the turn, with its id.
      { type: "user_message", text: "focus on\ntests", id: steered.id },
      { type: "text_delta", delta: "after" },
    ],
  );
  await assert.rejects(turn.steer("too late"), /no prompt is running/);

  const checkpoint = await agent.checkpoint();
  await agent.close();
  agent = await createFxEngine(options(checkpoint));
  const restored = agent.prompt("continue saved work");
  let restoredText = "";
  for await (const event of restored) if (event.type === "text_delta") restoredText += event.delta;
  assert.equal((await restored.result).stopReason, "end_turn");
  assert.equal(restoredText, "restored");

  // A steer and then at once a cancel: the cancel wins, so the turn never
  // takes the steer, and the steer goes back to the host.
  const cancelled = agent.prompt("cancel this work");
  let cancellationSent = false;
  let dropped = null;
  for await (const event of cancelled) {
    if (!cancellationSent && event.type === "text_delta" && event.delta === "cancel-start") {
      cancellationSent = true;
      dropped = cancelled.steer("drop this steering");
      dropped.catch(() => {});
      cancelled.cancel();
    }
  }
  assert.equal((await cancelled.result).stopReason, "cancelled");
  await assert.rejects(dropped, /the turn ended before it took the steer/, "the cancelled turn hands the steer back");

  const clean = agent.prompt("start cleanly");
  let cleanText = "";
  for await (const event of clean) if (event.type === "text_delta") cleanText += event.delta;
  assert.equal((await clean.result).stopReason, "end_turn");
  assert.equal(cleanText, "clean");
  assert.equal(modelRequests, 5);
  console.log(`${backend} mid-turn steering integration passed`);
} finally {
  await agent?.close().catch(() => {});
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
}

// Without a journal too, a steer settles when the turn takes it. One sent
// while the first of two tool steps runs is taken at the boundary after that
// tool, so it resolves with its id before the second tool runs. One still
// waiting when the turn is cancelled, or when the agent closes, is handed
// back: its promise rejects, and no request carries it.
const toolBodies = [];
const usage = { inputTokens: { total: 1 }, outputTokens: { total: 1 } };
const toolCall = (toolCallId, toolName) => [
  { type: "tool-call", toolCallId, toolName, input: {} },
  { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
];
const reply = (text) => [
  { type: "text-delta", id: "reply", delta: text },
  { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
];
const toolServer = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "steering/model", type: "language", tags: ["tool-use"] }] }));
      return;
    }
    toolBodies.push(body);
    let events = reply("DONE");
    if (body.includes("AFTER_HAND_BACK")) events = reply("AFTER_DONE");
    else if (body.includes("TWO_STEPS") && !body.includes("first_step")) events = toolCall("first_step", "first");
    else if (body.includes("TWO_STEPS") && !body.includes("second_step")) events = toolCall("second_step", "second");
    else if (body.includes("TWO_STEPS")) events = reply("TWO_STEPS_DONE");
    else if (body.includes("WITHDRAW_FIRST") && !body.includes("withdraw_step")) events = toolCall("withdraw_step", "hold");
    else if (body.includes("WITHDRAW_FIRST")) events = reply("WITHDRAW_DONE");
    else if (body.includes("HAND_BACK")) events = toolCall("hold_step", "hold");
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(`${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`);
  });
});
await new Promise((resolveListen) => toolServer.listen(0, "127.0.0.1", resolveListen));
const toolOptions = (tools) => ({
  ...(testHooks ? { hooks: testHooks } : {}),
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  fetch,
  apiKey: "steering-key",
  gatewayChatUrl: `http://127.0.0.1:${toolServer.address().port}/chat`,
  model: "steering/model",
  tools: tools.map((tool) => ({ description: tool.name, inputSchema: { type: "object", properties: {} }, ...tool })),
});
const track = (promise) => {
  const state = { value: "pending" };
  promise.then(() => { state.value = "resolved"; }, () => { state.value = "rejected"; });
  return state;
};

try {
  // Taken between two tool steps.
  {
    let turn;
    let steered;
    let steeredState;
    let stateAtSecondTool = null;
    const between = await createFxEngine(toolOptions([
      { name: "first", async execute() { steered = turn.steer("BETWEEN_STEPS_STEER", "steer-between"); steeredState = track(steered); return "FIRST_DONE"; } },
      { name: "second", async execute() { stateAtSecondTool = steeredState.value; return "SECOND_DONE"; } },
    ]));
    try {
      const firstRequest = toolBodies.length;
      turn = between.prompt("TWO_STEPS please");
      const events = [];
      for await (const event of turn) events.push(event);
      assert.equal((await turn.result).stopReason, "end_turn");
      assert.deepEqual(await steered, { id: "steer-between" }, "the taken steer resolves with its id");
      assert.equal(stateAtSecondTool, "resolved", "the steer resolved when the boundary after the first tool took it, before the second tool ran");
      assert.ok(events.some((event) => event.type === "user_message" && event.id === "steer-between"), "the steer shows where it joined the turn");
      const bodies = toolBodies.slice(firstRequest);
      assert.equal(bodies.length, 3, "one request per step");
      assert.ok(!bodies[0].includes("BETWEEN_STEPS_STEER") && bodies[1].includes("BETWEEN_STEPS_STEER"), "the request after the first tool carries the steer");
    } finally {
      await between.close().catch(() => {});
    }
  }

  // Handed back by a cancel, and by closing the agent, while the tool runs.
  for (const close of ["cancel", "close"]) {
    let turn;
    let steered;
    let closing = null;
    const text = `HANDED_BACK_BY_${close.toUpperCase()}`;
    const handBack = await createFxEngine(toolOptions([
      {
        name: "hold",
        async execute() {
          steered = turn.steer(text, `steer-${close}`);
          steered.catch(() => {});
          if (close === "cancel") turn.cancel();
          else closing = handBack.close();
          return "HELD";
        },
      },
    ]));
    try {
      const firstRequest = toolBodies.length;
      turn = handBack.prompt("HAND_BACK please");
      for await (const _event of turn) {}
      assert.equal((await turn.result).stopReason, "cancelled", `the turn ends cancelled (${close})`);
      await assert.rejects(steered, /the turn ended before it took the steer/, `the steer is handed back (${close})`);
      if (close === "cancel") {
        const next = handBack.prompt("AFTER_HAND_BACK go on");
        for await (const _event of next) {}
        assert.equal((await next.result).stopReason, "end_turn", "the next prompt answers");
        assert.ok(!toolBodies.at(-1).includes(text), "the next prompt does not carry the steer");
      } else {
        await closing;
      }
      assert.ok(toolBodies.slice(firstRequest).every((body) => !body.includes(text)), `no request carries the steer (${close})`);
    } finally {
      await handBack.close().catch(() => {});
    }
  }
  // Withdrawn while the tool runs, before the boundary after it takes the
  // steer: `withdraw()` says the model never saw it, the steer's promise
  // resolves `{ id, withdrawn: true }`, and the turn goes on without it. The
  // withdraw comes at once, before the steer is sent, or one event-loop turn
  // later, once the steer waits for the core to take it.
  for (const [journaled, order] of [[false, "at once"], [false, "after the send"], [true, "at once"], [true, "after the send"]]) {
    const label = `${order}, ${journaled ? "with a journal" : "without a journal"}`;
    const key = `${journaled ? "journal" : "plain"}-${order === "at once" ? "now" : "later"}`;
    const id = `steer-withdrawn-${key}`;
    const text = `WITHDRAWN_BEFORE_TAKE_${key.toUpperCase()}`;
    const stored = [];
    let turn;
    let steered;
    let withdrawal;
    const withdrawing = await createFxEngine({
      ...toolOptions([
        {
          name: "hold",
          async execute() {
            steered = turn.steer(text, id);
            steered.catch(() => {});
            if (order === "after the send") await new Promise((resolveTick) => setImmediate(resolveTick));
            withdrawal = turn.withdraw(id);
            withdrawal.catch(() => {});
            return "HELD";
          },
        },
      ]),
      ...(journaled
        ? {
          persistence: {
            async load() { return { journal: [] }; },
            async append({ data }) {
              stored.push(...JSON.parse(new TextDecoder().decode(data)).events);
              return { cursor: String(stored.length) };
            },
          },
        }
        : {}),
    });
    try {
      const firstRequest = toolBodies.length;
      turn = withdrawing.prompt("WITHDRAW_FIRST please");
      const events = [];
      for await (const event of turn) events.push(event);
      assert.equal((await turn.result).stopReason, "end_turn", `the turn goes on (${label})`);
      assert.equal(await withdrawal, "withdrawn", `the model never saw the steer (${label})`);
      assert.deepEqual(await steered, { id, withdrawn: true }, `the steer settles as withdrawn (${label})`);
      assert.ok(!events.some((event) => event.type === "user_message" && event.id === id), `the steer never joined the turn (${label})`);
      const bodies = toolBodies.slice(firstRequest);
      assert.equal(bodies.length, 2, `the tool step and the reply (${label})`);
      assert.ok(bodies.every((body) => !body.includes(text)), `no request carries the steer (${label})`);
    } finally {
      await withdrawing.close().catch(() => {});
    }
  }
  console.log(`${backend} steer settlement passed: a steer taken between two tool steps resolved before the second tool, one waiting at a cancel or close was handed back, and one withdrawn before the take settled as withdrawn`);

  // The native core answers `libfx/steer` and `libfx/withdraw` after it sends
  // their journal events, so the turn can end before the answer reaches the
  // engine. Here the answer comes only after the turn's result, and the call
  // still settles.
  if (backend === "native") {
    const realAddon = createRequire(import.meta.url)(addon);
    // The addon holds the core's answers to the requests that name `method`
    // until `release()`; they then go out ahead of the core's next output.
    const holdAnswers = (method) => {
      const ids = new Set();
      const held = [];
      let carry = Buffer.alloc(0);
      let released = false;
      const holding = Object.create(realAddon);
      holding.writeCore = (core, data) => {
        for (const line of Buffer.from(data).toString("utf8").split("\n")) {
          if (line && JSON.parse(line).method === method) ids.add(JSON.parse(line).id);
        }
        return realAddon.writeCore(core, data);
      };
      holding.drainCore = (core) => {
        for (;;) {
          const chunk = realAddon.drainCore(core);
          const bytes = Buffer.concat([carry, chunk]);
          const end = bytes.lastIndexOf(10) + 1;
          carry = bytes.subarray(end);
          const lines = bytes.subarray(0, end).toString("utf8").split("\n").slice(0, -1).filter((line) => {
            const message = JSON.parse(line);
            if (released || message.method !== undefined || !ids.has(message.id)) return true;
            held.push(line);
            return false;
          });
          if (released) lines.unshift(...held.splice(0));
          if (lines.length || !chunk.length) return Buffer.from(lines.map((line) => `${line}\n`).join(""));
        }
      };
      return { addon: holding, held, release() { released = true; } };
    };
    const journalIn = (stored) => ({
      async load() { return { journal: [] }; },
      async append({ data }) {
        stored.push(...JSON.parse(new TextDecoder().decode(data)).events);
        return { cursor: String(stored.length) };
      },
    });
    const withTimeout = async (promise, label) => {
      let timer;
      try {
        return await Promise.race([promise, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`${label} timed out`)), 10000); })]);
      } finally {
        clearTimeout(timer);
      }
    };

    // The turn takes the steer at the boundary after the first tool and
    // ends; the core's answer to the steer comes after that.
    {
      const label = "the steer's answer after the turn ended";
      const id = "steer-answer-after-end";
      const hold = holdAnswers("libfx/steer");
      const stored = [];
      let turn;
      let steered;
      const answering = await createFxEngine({
        ...toolOptions([
          { name: "first", async execute() { steered = turn.steer("ANSWER_AFTER_END_STEER", id); steered.catch(() => {}); return "FIRST_DONE"; } },
          { name: "second", async execute() { return "SECOND_DONE"; } },
        ]),
        nativeAddon: hold.addon,
        persistence: journalIn(stored),
      });
      try {
        turn = answering.prompt("TWO_STEPS please");
        const events = [];
        for await (const event of turn) events.push(event);
        assert.equal((await turn.result).stopReason, "end_turn", `the turn ends (${label})`);
        assert.equal(hold.held.length, 1, `the core's answer to the steer waits until the turn ended (${label})`);
        assert.ok(events.some((event) => event.type === "user_message" && event.id === id), `the turn took the steer (${label})`);
        assert.ok(stored.some((event) => event.type === "input_accepted" && event.data?.id === id), `the journal stored the steer's acceptance (${label})`);
        hold.release();
        // The checkpoint's answer is the core's next output, which the held answer goes out ahead of.
        await answering.checkpoint();
        assert.deepEqual(await withTimeout(steered, `the steer (${label})`), { id }, `the steer resolves with its id (${label})`);
      } finally {
        await answering.close().catch(() => {});
      }
    }

    // The host withdraws the steer while the tool runs, and the turn ends
    // without it, so its end hands the steer back; the core's answer to the
    // withdrawal comes after that.
    {
      const label = "the withdrawal's answer after the turn ended";
      const id = "steer-withdrawal-after-end";
      const text = "WITHDRAWAL_AFTER_END_STEER";
      const hold = holdAnswers("libfx/withdraw");
      const stored = [];
      let turn;
      let steered;
      let withdrawal;
      const withdrawing = await createFxEngine({
        ...toolOptions([
          {
            name: "hold",
            async execute() {
              steered = turn.steer(text, id);
              steered.catch(() => {});
              withdrawal = turn.withdraw(id);
              withdrawal.catch(() => {});
              return "HELD";
            },
          },
        ]),
        nativeAddon: hold.addon,
        persistence: journalIn(stored),
      });
      try {
        const firstRequest = toolBodies.length;
        turn = withdrawing.prompt("WITHDRAW_FIRST please");
        const events = [];
        for await (const event of turn) events.push(event);
        assert.equal((await turn.result).stopReason, "end_turn", `the turn goes on without the steer (${label})`);
        assert.equal(hold.held.length, 1, `the core's answer to the withdrawal waits until the turn ended (${label})`);
        assert.ok(stored.some((event) => event.type === "input_withdrawn" && event.data?.id === id), `the journal stored the withdrawal (${label})`);
        hold.release();
        await withdrawing.checkpoint();
        assert.equal(await withTimeout(withdrawal, `the withdrawal (${label})`), "withdrawn", `the model never saw the steer (${label})`);
        await assert.rejects(steered, /the turn ended before it took the steer/, `the turn's end handed the steer back (${label})`);
        assert.ok(!events.some((event) => event.type === "user_message" && event.id === id), `the steer never joined the turn (${label})`);
        assert.ok(toolBodies.slice(firstRequest).every((body) => !body.includes(text)), `no request carries the steer (${label})`);
      } finally {
        await withdrawing.close().catch(() => {});
      }
    }
    console.log("native late answers passed: a steer and a withdrawal whose answers came after the turn ended still settled");
  }
} finally {
  toolServer.closeAllConnections();
  await new Promise((resolveClose) => toolServer.close(resolveClose));
}
