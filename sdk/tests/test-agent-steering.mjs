#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { maxSteersPerTurn } from "../engine.js";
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
    // The resumed turn's request carries the first agent's steps.
    else if (body.includes("RESUME_STEER") && !body.includes("resume_first_step")) events = toolCall("resume_first_step", "first");
    else if (body.includes("RESUME_STEER") && !body.includes("resume_second_step")) events = toolCall("resume_second_step", "second");
    else if (body.includes("RESUME_STEER") && !body.includes("resume_third_step")) events = toolCall("resume_third_step", "third");
    else if (body.includes("RESUME_STEER")) events = reply("RESUME_STEER_DONE");
    // The second turn's request also carries the first turn.
    else if (body.includes("TURN_TWO") && !body.includes("turn_two_step")) events = toolCall("turn_two_step", "first");
    else if (body.includes("TURN_TWO")) events = reply("TURN_TWO_DONE");
    else if (body.includes("TURN_ONE") && !body.includes("turn_one_step")) events = toolCall("turn_one_step", "first");
    else if (body.includes("TURN_ONE")) events = reply("TURN_ONE_DONE");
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

  // A second steer with the id of one still open is refused at once and never
  // reaches the model, and the first settles as before.
  {
    let turn;
    let first;
    let second;
    let secondState = null;
    const repeating = await createFxEngine(toolOptions([
      {
        name: "hold",
        async execute() {
          first = turn.steer("REPEATED_ID_FIRST", "steer-repeated");
          first.catch(() => {});
          second = turn.steer("REPEATED_ID_SECOND", "steer-repeated");
          const state = track(second);
          await new Promise((resolveTick) => setImmediate(resolveTick));
          secondState = state.value;
          return "HELD";
        },
      },
    ]));
    try {
      const firstRequest = toolBodies.length;
      turn = repeating.prompt("WITHDRAW_FIRST please");
      const events = [];
      for await (const event of turn) events.push(event);
      assert.equal((await turn.result).stopReason, "end_turn", "the turn with a repeated steer id goes on");
      assert.equal(secondState, "rejected", "the second steer with the open id is refused at once, while the tool still runs");
      await assert.rejects(second, /Invalid or repeated input id/, "the second steer names the repeated id");
      assert.deepEqual(await first, { id: "steer-repeated" }, "the first steer settles as before");
      assert.deepEqual(
        events.filter((event) => event.type === "user_message" && event.id === "steer-repeated").map((event) => event.text),
        ["REPEATED_ID_FIRST"],
        "only the first steer joins the turn",
      );
      const bodies = toolBodies.slice(firstRequest);
      assert.equal(bodies.length, 2, "the tool step and the reply");
      assert.ok(bodies[1].includes("REPEATED_ID_FIRST"), "the reply's request carries the first steer");
      assert.ok(bodies.every((body) => !body.includes("REPEATED_ID_SECOND")), "no request carries the second steer");
    } finally {
      await repeating.close().catch(() => {});
    }
  }

  // A steer id names one input of the turn, also once that steer settled:
  // taken or withdrawn, a steer that reuses it in the same turn is refused at
  // once and never reaches the model, and the stored session, whose journal
  // takes an id once per turn, opens again.
  const storedJournal = () => {
    const records = [];
    return {
      events: () => records.flatMap((record) => JSON.parse(new TextDecoder().decode(record.data)).events),
      async load() { return { journal: records.slice() }; },
      async append({ data }) {
        records.push({ cursor: String(records.length + 1), data: Uint8Array.from(data) });
        return { cursor: String(records.length) };
      },
    };
  };
  const expectOpensAgain = async (store, label) => {
    const reopened = await createFxEngine({ ...toolOptions([]), persistence: store });
    try {
      const next = reopened.prompt("AFTER_HAND_BACK go on");
      for await (const _event of next) {}
      assert.equal((await next.result).stopReason, "end_turn", `the stored session opens again and answers (${label})`);
    } finally {
      await reopened.close().catch(() => {});
    }
  };
  for (const settled of ["taken", "withdrawn"]) {
    const label = `a steer id reused after its steer was ${settled}`;
    const id = `steer-reused-${settled}`;
    const firstText = `REUSED_${settled.toUpperCase()}_FIRST`;
    const secondText = `REUSED_${settled.toUpperCase()}_SECOND`;
    const store = storedJournal();
    let turn;
    let first;
    let second;
    let secondState = null;
    const reuse = async () => {
      second = turn.steer(secondText, id);
      second.catch(() => {});
      const state = track(second);
      await new Promise((resolveTick) => setImmediate(resolveTick));
      secondState = state.value;
    };
    const tools = settled === "taken"
      ? [
        { name: "first", async execute() { first = turn.steer(firstText, id); first.catch(() => {}); return "FIRST_DONE"; } },
        { name: "second", async execute() { await first; await reuse(); return "SECOND_DONE"; } },
      ]
      : [
        {
          name: "hold",
          async execute() {
            first = turn.steer(firstText, id);
            first.catch(() => {});
            assert.equal(await turn.withdraw(id), "withdrawn", `the first steer is withdrawn (${label})`);
            await first;
            await reuse();
            return "HELD";
          },
        },
      ];
    const reusing = await createFxEngine({ ...toolOptions(tools), persistence: store });
    try {
      const firstRequest = toolBodies.length;
      turn = reusing.prompt(settled === "taken" ? "TWO_STEPS please" : "WITHDRAW_FIRST please");
      const events = [];
      for await (const event of turn) events.push(event);
      assert.equal((await turn.result).stopReason, "end_turn", `the turn goes on (${label})`);
      assert.equal(secondState, "rejected", `the steer that reuses the id is refused at once, while the tool still runs (${label})`);
      await assert.rejects(second, /Invalid or repeated input id/, `the refusal names the repeated id (${label})`);
      assert.deepEqual(await first, settled === "taken" ? { id } : { id, withdrawn: true }, `the first steer settles as before (${label})`);
      assert.deepEqual(
        events.filter((event) => event.type === "user_message" && event.id === id).map((event) => event.text),
        settled === "taken" ? [firstText] : [],
        `only the first steer can join the turn (${label})`,
      );
      assert.ok(toolBodies.slice(firstRequest).every((body) => !body.includes(secondText)), `no request carries the second steer (${label})`);
      assert.ok(store.events().filter((event) => event.type === "input_accepted" && event.data?.id === id).length <= 1, `the journal accepts the id once (${label})`);
    } finally {
      await reusing.close().catch(() => {});
    }
    await expectOpensAgain(store, label);
  }

  // The next turn takes the id again.
  {
    const id = "steer-next-turn";
    const store = storedJournal();
    let turn;
    const steered = [];
    const nextTurn = await createFxEngine({
      ...toolOptions([
        {
          name: "first",
          async execute() {
            const steer = turn.steer(`NEXT_TURN_STEER_${steered.length + 1}`, id);
            steer.catch(() => {});
            steered.push(steer);
            return "FIRST_DONE";
          },
        },
      ]),
      persistence: store,
    });
    try {
      for (const prompt of ["TURN_ONE please", "TURN_TWO please"]) {
        turn = nextTurn.prompt(prompt);
        const events = [];
        for await (const event of turn) events.push(event);
        assert.equal((await turn.result).stopReason, "end_turn", `the turn ends (${prompt})`);
        assert.deepEqual(await steered.at(-1), { id }, `the steer with the id resolves (${prompt})`);
        assert.ok(events.some((event) => event.type === "user_message" && event.id === id), `the steer joins its turn (${prompt})`);
      }
    } finally {
      await nextTurn.close().catch(() => {});
    }
    await expectOpensAgain(store, "a steer id reused in the next turn");
  }

  // A turn another agent resumes from the journal keeps the ids the first
  // agent's steers took: a steer that reuses one is refused, and the stored
  // session opens again.
  {
    const label = "a steer id the resumed turn took before the handoff";
    const id = "steer-before-handoff";
    const store = storedJournal();
    let turn;
    let first;
    const handing = await createFxEngine({
      ...toolOptions([
        { name: "first", async execute() { first = turn.steer("BEFORE_HANDOFF", id); first.catch(() => {}); return "FIRST_DONE"; } },
        { name: "second", async execute() { await first; turn.cancel({ reason: "handoff" }); return "HANDED"; } },
      ]),
      persistence: store,
    });
    try {
      turn = handing.prompt("RESUME_STEER please");
      for await (const _event of turn) {}
      assert.equal((await turn.result).stopReason, "cancelled", `the handed-off turn ends as a cancel (${label})`);
      assert.deepEqual(await first, { id }, `the first agent's steer joins the turn (${label})`);
    } finally {
      await handing.close().catch(() => {});
    }
    let again = null;
    const resuming = await createFxEngine({
      ...toolOptions([
        { name: "third", async execute() { again = turn.steer("AFTER_HANDOFF", id); again.catch(() => {}); return "THIRD_DONE"; } },
      ]),
      persistence: store,
    });
    try {
      const firstRequest = toolBodies.length;
      turn = resuming.resume();
      for await (const _event of turn) {}
      assert.equal((await turn.result).stopReason, "end_turn", `the resumed turn ends (${label})`);
      assert.ok(again, `the resumed turn ran the tool that steers (${label})`);
      await assert.rejects(again, /Invalid or repeated input id/, `the resumed turn refuses the id (${label})`);
      assert.ok(toolBodies.slice(firstRequest).every((body) => !body.includes("AFTER_HANDOFF")), `no request carries the refused steer (${label})`);
      assert.equal(store.events().filter((event) => event.type === "input_accepted" && event.data?.id === id).length, 1, `the journal accepts the id once (${label})`);
    } finally {
      await resuming.close().catch(() => {});
    }
    await expectOpensAgain(store, label);
  }

  // A turn takes at most maxSteersPerTurn steer ids, withdrawn ones too; the
  // next turn takes ids again.
  {
    const label = "the most steers a turn takes";
    let turn;
    let turns = 0;
    let over = null;
    let next = null;
    const capped = await createFxEngine({
      ...toolOptions([
        {
          name: "first",
          async execute() {
            turns += 1;
            if (turns === 2) {
              next = turn.steer("CAP_NEXT_TURN", "cap-0");
              next.catch(() => {});
              return "FIRST_DONE";
            }
            for (let index = 0; index < maxSteersPerTurn; index += 1) {
              const steer = turn.steer("CAP_WITHDRAWN", `cap-${index}`);
              steer.catch(() => {});
              assert.equal(await turn.withdraw(`cap-${index}`), "withdrawn", `steer ${index} is withdrawn (${label})`);
              await steer;
            }
            over = turn.steer("CAP_OVER", "cap-over");
            over.catch(() => {});
            return "FIRST_DONE";
          },
        },
      ]),
      persistence: storedJournal(),
    });
    try {
      for (const prompt of ["TURN_ONE please", "TURN_TWO please"]) {
        turn = capped.prompt(prompt);
        for await (const _event of turn) {}
        assert.equal((await turn.result).stopReason, "end_turn", `the turn ends (${prompt}, ${label})`);
      }
      await assert.rejects(over, /Too many steers in this turn/, `the steer past the limit is refused (${label})`);
      assert.deepEqual(await next, { id: "cap-0" }, `the next turn takes an id again (${label})`);
    } finally {
      await capped.close().catch(() => {});
    }
  }

  // A steer the core refuses, as its full queue does, was never accepted:
  // withdraw() finds nothing to take back, and the turn takes the id again.
  {
    const id = "steer-refused-full";
    let turn;
    let refusal = null;
    let overWithdrawal = null;
    let queuedWithdrawal = null;
    let again;
    const refusing = await createFxEngine(toolOptions([
      {
        name: "hold",
        async execute() {
          for (let index = 0; index < 64; index++) turn.steer(`CORE_QUEUED_${index}`, `steer-core-queued-${index}`).catch(() => {});
          refusal = await turn.steer("CORE_REFUSED", id).then(() => null, (error) => error);
          overWithdrawal = await turn.withdraw(id);
          queuedWithdrawal = await turn.withdraw("steer-core-queued-0");
          again = turn.steer("CORE_AGAIN", id);
          again.catch(() => {});
          return "HELD";
        },
      },
    ]));
    try {
      const firstRequest = toolBodies.length;
      turn = refusing.prompt("WITHDRAW_FIRST please");
      for await (const _event of turn) {}
      assert.equal((await turn.result).stopReason, "end_turn", "the turn with a refused steer goes on");
      assert.match(String(refusal?.message), /steering queue is full/i, "the core's full queue refuses the 65th steer");
      assert.equal(overWithdrawal, "already_placed", "withdraw() finds no refused steer to take back");
      assert.equal(queuedWithdrawal, "withdrawn", "a queued steer is withdrawn");
      assert.deepEqual(await again, { id }, "the id the core refused takes a steer again, and the turn takes it");
      const bodies = toolBodies.slice(firstRequest);
      assert.ok(bodies.at(-1).includes("CORE_AGAIN"), "the reply's request carries the new steer");
      assert.ok(bodies.every((body) => !body.includes("CORE_REFUSED")), "no request carries the refused steer");
    } finally {
      await refusing.close().catch(() => {});
    }
  }
  console.log(`${backend} repeated steer ids passed: a steer with an id the turn used, open, taken, or withdrawn, was refused at once and the stored session opened again, the next turn took the id, and an id the core refused took a steer again`);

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

    // A follow-up sent while a tool runs: the native core stores its
    // acceptance, then answers, and the host hands the session off as the
    // acceptance comes in, so no journal stores it. The follow-up and its
    // acceptance fail with the handoff's error instead of waiting forever.
    {
      const label = "a follow-up whose acceptance a handoff dropped";
      const stored = [];
      let turn;
      let agent;
      let followed = null;
      let handedOffAtAccept = false;
      let carry = Buffer.alloc(0);
      const watching = Object.create(realAddon);
      watching.drainCore = (core) => {
        const chunk = realAddon.drainCore(core);
        const bytes = Buffer.concat([carry, chunk]);
        const end = bytes.lastIndexOf(10) + 1;
        carry = Buffer.from(bytes.subarray(end));
        const accepts = (line) => line.includes('"libfx/journal_append"') && line.includes('"input_accepted"') && line.includes(followed.id);
        if (followed && !handedOffAtAccept && bytes.subarray(0, end).toString("utf8").split("\n").some(accepts)) {
          handedOffAtAccept = true;
          turn.cancel({ reason: "handoff" });
        }
        return chunk;
      };
      agent = await createFxEngine({
        ...toolOptions([
          {
            name: "hold",
            async execute() {
              followed = agent.followUp("FOLLOW_UP_AT_HANDOFF");
              followed.catch(() => {});
              followed.accepted.catch(() => {});
              return "HELD";
            },
          },
        ]),
        nativeAddon: watching,
        persistence: journalIn(stored),
      });
      try {
        turn = agent.prompt("WITHDRAW_FIRST please");
        for await (const _event of turn) {}
        assert.equal((await turn.result).stopReason, "cancelled", `the handed-off turn ends as a cancel (${label})`);
        assert.ok(handedOffAtAccept, `the host handed the session off as the core sent the follow-up's acceptance (${label})`);
        await withTimeout(
          assert.rejects(followed.accepted, /this agent handed its session off; open it again to continue/, `the follow-up's acceptance fails with the handoff's error (${label})`),
          `the follow-up's acceptance (${label})`,
        );
        await assert.rejects(followed, /this agent handed its session off; open it again to continue/, `the follow-up fails with the handoff's error (${label})`);
        assert.ok(!stored.some((event) => event.type === "input_accepted" && event.data?.id === followed.id), `the journal never says it accepted the follow-up (${label})`);
      } finally {
        await agent.close().catch(() => {});
      }
    }
    console.log("native follow-up at a handoff passed: a follow-up whose acceptance the handoff dropped failed with the handoff's error");
  }

  // A steer that waits for the prompt's images and is withdrawn meanwhile
  // settles as withdrawn, whether the turn then starts or a cancel stops it
  // first, and no request carries it.
  {
    const png = Uint8Array.from(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=", "base64"));
    const imageBodies = [];
    const imageFetch = async (_url, init = {}) => {
      if (String(init.method ?? "GET").toUpperCase() === "GET") {
        return Response.json({ object: "list", data: [{ id: "steering/vision", type: "language", tags: ["vision"] }] });
      }
      imageBodies.push(typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body));
      return new Response(`${reply("SEEN").map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`, {
        status: 200,
        headers: { "content-type": "text/event-stream" },
      });
    };
    for (const end of ["cancel", "start"]) {
      const label = `withdrawn while the images are prepared, then ${end === "cancel" ? "cancelled" : "started"}`;
      const id = `steer-images-${end}`;
      const text = `WITHDRAWN_DURING_IMAGES_${end.toUpperCase()}`;
      const imaging = await createFxEngine({
        ...(testHooks ? { hooks: testHooks } : {}),
        backend,
        nativeAddon: addon,
        ...(wasm ? { wasm } : {}),
        fetch: imageFetch,
        apiKey: "steering-key",
        model: "steering/vision",
        resizeImage: (image) => image,
      });
      try {
        const firstRequest = imageBodies.length;
        const turn = imaging.prompt([{ type: "text", text: "look at this" }, { type: "image", data: png, mimeType: "image/png" }]);
        const steered = turn.steer(text, id);
        steered.catch(() => {});
        const withdrawal = turn.withdraw(id);
        if (end === "cancel") turn.cancel();
        for await (const _event of turn) {}
        assert.equal((await turn.result).stopReason, end === "cancel" ? "cancelled" : "end_turn", `how the turn ended (${label})`);
        assert.equal(await withdrawal, "withdrawn", `the model never saw the steer (${label})`);
        assert.deepEqual(await steered, { id, withdrawn: true }, `the steer settles as withdrawn (${label})`);
        const bodies = imageBodies.slice(firstRequest);
        assert.equal(bodies.length, end === "cancel" ? 0 : 1, `the requests the turn made (${label})`);
        assert.ok(bodies.every((body) => !body.includes(text)), `no request carries the steer (${label})`);
      } finally {
        await imaging.close().catch(() => {});
      }
    }
    // A steer the full queue refuses before it is sent was never accepted:
    // withdraw() finds nothing to take back, and a steer that uses the id
    // again meets the full queue, not a repeated id. The queue holds at most
    // 64 steers while the images are prepared.
    {
      const id = "steer-images-full";
      const imaging = await createFxEngine({
        ...(testHooks ? { hooks: testHooks } : {}),
        backend,
        nativeAddon: addon,
        ...(wasm ? { wasm } : {}),
        fetch: imageFetch,
        apiKey: "steering-key",
        model: "steering/vision",
        resizeImage: (image) => image,
      });
      try {
        const firstRequest = imageBodies.length;
        const turn = imaging.prompt([{ type: "text", text: "look at this" }, { type: "image", data: png, mimeType: "image/png" }]);
        const queued = Array.from({ length: 64 }, (_, index) => turn.steer(`IMAGES_FULL_QUEUED_${index}`, `steer-images-queued-${index}`));
        for (const steered of queued) steered.catch(() => {});
        const refused = turn.steer("IMAGES_FULL_REFUSED", id);
        refused.catch(() => {});
        const refusedWithdrawal = turn.withdraw(id);
        const again = turn.steer("IMAGES_FULL_AGAIN", id);
        again.catch(() => {});
        // Nothing reaches the model: each queued steer is withdrawn.
        const withdrawals = queued.map((steered) => turn.withdraw(steered.id));
        const repeated = turn.steer("IMAGES_FULL_REPEATED", queued[0].id);
        repeated.catch(() => {});
        for await (const _event of turn) {}
        assert.equal((await turn.result).stopReason, "end_turn", "the turn with a refused steer goes on");
        await assert.rejects(refused, /steering queue is full/, "the full queue refuses the steer");
        assert.equal(await refusedWithdrawal, "already_placed", "withdraw() finds no refused steer to take back");
        await assert.rejects(again, /steering queue is full/, "a steer that uses the refused id again meets the full queue, not a repeated id");
        assert.deepEqual(await Promise.all(withdrawals), queued.map(() => "withdrawn"), "each queued steer is withdrawn");
        await assert.rejects(repeated, /Invalid or repeated input id/, "a withdrawn steer still holds its id in the turn");
        assert.ok(imageBodies.slice(firstRequest).every((body) => !body.includes("IMAGES_FULL_")), "no request carries a steer");
      } finally {
        await imaging.close().catch(() => {});
      }
    }
    // The preparation fails: the turn fails with resizeImage's error, the
    // withdrawn steer still settles as withdrawn, and no request goes out.
    {
      const label = "withdrawn while the images are prepared, then the preparation failed";
      const id = "steer-images-fails";
      const imaging = await createFxEngine({
        ...(testHooks ? { hooks: testHooks } : {}),
        backend,
        nativeAddon: addon,
        ...(wasm ? { wasm } : {}),
        fetch: imageFetch,
        apiKey: "steering-key",
        model: "steering/vision",
        resizeImage: () => { throw new Error("RESIZE_FAILED_ON_PURPOSE"); },
      });
      try {
        const firstRequest = imageBodies.length;
        const turn = imaging.prompt([{ type: "text", text: "look at this" }, { type: "image", data: png, mimeType: "image/png" }]);
        const steered = turn.steer("WITHDRAWN_DURING_IMAGES_FAILS", id);
        steered.catch(() => {});
        const withdrawal = turn.withdraw(id);
        try { for await (const _event of turn) {} } catch {}
        await assert.rejects(turn.result, /RESIZE_FAILED_ON_PURPOSE/, `the turn fails with resizeImage's error (${label})`);
        assert.equal(await withdrawal, "withdrawn", `the model never saw the steer (${label})`);
        assert.deepEqual(await steered, { id, withdrawn: true }, `the steer settles as withdrawn (${label})`);
        assert.equal(imageBodies.length - firstRequest, 0, `no request goes out (${label})`);
      } finally {
        await imaging.close().catch(() => {});
      }
    }
    console.log(`${backend} steer withdrawn during image preparation passed: it settled as withdrawn after a cancel, after the start, and after resizeImage failed, and no request carried it; a steer the full queue refused held no id`);
  }

  // A queued follow-up settles when no turn can start for it. A short wait
  // shows one that never settles.
  const settledWithin = async (promise, label) => {
    let timer;
    try {
      return await Promise.race([
        promise.then((value) => ({ value }), (error) => ({ error })),
        new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`${label} never settled`)), 3000); }),
      ]);
    } finally {
      clearTimeout(timer);
    }
  };

  // The journal fails to store the end of the turn a follow-up waits for. No
  // turn starts after a failed append, so the follow-up fails with that
  // failure, and no request carries it.
  {
    const label = "a follow-up queued behind a turn whose end the journal failed to store";
    const text = "QUEUED_BEHIND_FAILED_JOURNAL";
    const stored = [];
    let agent;
    let followed;
    agent = await createFxEngine({
      ...toolOptions([
        { name: "hold", async execute() { followed = agent.followUp(text); followed.catch(() => {}); followed.accepted.catch(() => {}); return "HELD"; } },
      ]),
      persistence: {
        async load() { return { journal: [] }; },
        async append({ data }) {
          const events = JSON.parse(new TextDecoder().decode(data)).events;
          if (events.some((event) => event.type === "turn_committed")) throw new Error("the store refused the turn's end");
          stored.push(...events);
          return { cursor: String(stored.length) };
        },
      },
    });
    try {
      const firstRequest = toolBodies.length;
      const turn = agent.prompt("WITHDRAW_FIRST please");
      try { for await (const _event of turn) {} } catch {}
      await assert.rejects(turn.result, /libfx journal append failed/, `the turn fails with the journal's failure (${label})`);
      const settled = await settledWithin(followed, `the follow-up (${label})`);
      assert.match(String(settled.error?.message), /libfx journal append failed/, `the follow-up fails with the journal's failure (${label})`);
      assert.ok(toolBodies.slice(firstRequest).every((body) => !body.includes(text)), `no request carries the follow-up (${label})`);
    } finally {
      await agent.close().catch(() => {});
    }
  }
  console.log(`${backend} follow-up behind a failed journal write passed: it failed with the journal's failure and never ran`);

  // close() while a turn runs and a follow-up waits for it: close begins
  // before the turn ends, so the follow-up never starts, no request carries
  // it, and it fails with the close's error.
  {
    const label = "a follow-up queued when close() began";
    const text = "QUEUED_WHEN_CLOSE_BEGAN";
    const lateText = "ASKED_AFTER_CLOSE_BEGAN";
    let agent;
    let followed;
    let late;
    let closed;
    agent = await createFxEngine(toolOptions([
      {
        name: "hold",
        async execute() {
          followed = agent.followUp(text);
          followed.catch(() => {});
          followed.accepted.catch(() => {});
          closed = agent.close();
          // The turn has not ended yet, but close began.
          late = agent.followUp(lateText);
          late.catch(() => {});
          return "HELD";
        },
      },
    ]));
    try {
      const firstRequest = toolBodies.length;
      const turn = agent.prompt("WITHDRAW_FIRST please");
      try { for await (const _event of turn) {} } catch {}
      await turn.result.catch(() => {});
      assert.ok(!("error" in await settledWithin(closed, `close (${label})`)), `close ends cleanly (${label})`);
      const carried = toolBodies.slice(firstRequest).filter((body) => body.includes(text) || body.includes(lateText));
      assert.equal(carried.length, 0, `no request carries either follow-up (${label})`);
      const settled = await settledWithin(followed, `the follow-up (${label})`);
      assert.match(String(settled.error?.message), /fx agent closed before the follow-up ran/, `the follow-up fails with the close's error (${label})`);
      const accepted = await settledWithin(followed.accepted, `the follow-up's acceptance (${label})`);
      assert.match(String(accepted.error?.message), /fx agent closed before the follow-up ran/, `the follow-up's acceptance fails with the close's error (${label})`);
      const refused = await settledWithin(late, `the follow-up asked for after close began (${label})`);
      assert.match(String(refused.error?.message), /fx agent is closed/, `a follow-up asked for after close began fails at once (${label})`);
    } finally {
      await agent.close().catch(() => {});
    }
  }
  console.log(`${backend} follow-up queued when close began passed: it never started, no request carried it, and it failed with the close's error`);

  // close() still waits for the core before it stops it, but prompt() and
  // resume() asked for once it began are refused at once, as followUp() is.
  {
    const label = "a prompt or resume asked for after close() began";
    const text = "PROMPT_AFTER_CLOSE_BEGAN";
    const agent = await createFxEngine(toolOptions([]));
    try {
      const firstRequest = toolBodies.length;
      const closed = agent.close();
      assert.throws(() => agent.resume(), /fx agent is closed/, `resume() is refused (${label})`);
      assert.throws(() => agent.prompt(text), /fx agent is closed/, `prompt() is refused (${label})`);
      assert.ok(!("error" in await settledWithin(closed, `close (${label})`)), `close ends cleanly (${label})`);
      assert.equal(toolBodies.slice(firstRequest).filter((body) => body.includes(text)).length, 0, `no request carries the prompt (${label})`);
    } finally {
      await agent.close().catch(() => {});
    }
  }
  console.log(`${backend} prompt and resume after close began passed: both were refused at once, and no request carried the prompt`);
} finally {
  toolServer.closeAllConnections();
  await new Promise((resolveClose) => toolServer.close(resolveClose));
}
