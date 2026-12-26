#!/usr/bin/env node
// libfx persistence: a session written as journal records and rebuilt from
// them and its latest checkpoint, across backends, through a crash, and
// through host-side failures.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, createMemoryPersistence, FxFencedError, FxJournalVersionError } from "../node.js";
import { createFxEngine as createScriptedEngine } from "../fx-sdk.js";

const sourceBackend = process.argv[2] || "native";
const targetBackend = process.argv[3] || "wasm";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
const usage = { inputTokens: { total: 1 }, outputTokens: { total: 1 } };

const textOf = (message) => typeof message.content === "string"
  ? message.content
  : message.content.filter((part) => part.type === "text").map((part) => part.text).join("");
// The user message the gateway adds after a tool result's images.
const toolImageFollowUp = "Attached image(s) from the tool result.";
const isPrompt = (message) => message.role === "user" && textOf(message) !== toolImageFollowUp;
const lastUserText = (prompt) => textOf(prompt.filter(isPrompt).at(-1));
const toolResults = (prompt) => prompt
  .flatMap((message) => Array.isArray(message.content) ? message.content : [])
  .filter((part) => part.type === "tool-result");

// A record's bytes are libfx's own; these tests read them to check the events.
const encodeRecord = (events) => new TextEncoder().encode(JSON.stringify({ format: "libfx-journal-v1", events }));
const decodeRecord = (data) => JSON.parse(new TextDecoder().decode(data)).events;
const storedEvents = (store) => store.records.flatMap((record) => decodeRecord(record.data));
// A crash during the last turn's model request: the store kept only the
// progress written before that request.
const crashDuringRequest = (events) => {
  const last = events.at(-1).turn;
  return events.slice(0, events.findIndex((event) => event.turn === last && event.type === "turn_progress") + 1);
};

// The tests shape sessions as event lists, such as a crash that lost the last
// events. `persisted` keeps such a list behind the persistence interface: each
// record's events join the list, and a cursor is the last seq it holds, so an
// append that does not continue the list is fenced.
function eventJournal(initial = []) {
  const events = initial.map((event) => structuredClone(event));
  return {
    events,
    async append(batch) { events.push(...batch); },
    async load() { return { events: events.slice() }; },
  };
}

function persisted(journal) {
  const headOf = (events) => (events.length ? String(events.at(-1).seq) : null);
  return {
    async load() {
      const { events } = await journal.load();
      return { journal: events.length ? [{ cursor: headOf(events), data: encodeRecord(events) }] : [] };
    },
    async append({ expected, data }) {
      const batch = decodeRecord(data);
      if (journal.events && expected !== headOf(journal.events)) {
        throw new FxFencedError(`expected ${expected}, head ${headOf(journal.events)}`);
      }
      await journal.append(batch);
      return { cursor: String(batch.at(-1).seq) };
    },
  };
}

// "use the tool" asks for one host tool call, then answers with its result.
// "gather everything" calls bulky bulkySteps times, one call per response.
// Any other prompt is answered with its own text.
const bulkySteps = 24;
// An image prompt's text ends with a marker per image, which the scripts
// ignore.
function scriptText(prompt) {
  const text = lastUserText(prompt).replace(/(\n\[Image #\d+\])+$/u, "");
  // A resumed request ends with the resume notice; a "keep using the tool" turn
  // is still scripted by its own prompt, so its resumed request calls the tool too.
  const asked = prompt.filter(isPrompt).at(-2);
  if (text === "Resuming from unexpected session interruption." && asked && textOf(asked) === "keep using the tool") return "keep using the tool";
  return text;
}
function framesFor(prompt) {
  const text = scriptText(prompt);
  // "keep using the tool" asks for a lookup until three results are in, so an
  // agent that ignored a fence would keep calling it.
  if (text === "keep using the tool") {
    const done = toolResults(prompt).length;
    if (done < 3) {
      return [
        { type: "tool-call", toolCallId: `call-keep-${done}`, toolName: "lookup", input: { key: "alpha" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
      ];
    }
    return [
      { type: "text-delta", id: "answer", delta: "kept at it" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
    ];
  }
  if (text === "explain and use the tool") {
    if (toolResults(prompt).length === 0) {
      return [
        { type: "text-delta", id: "note", delta: "Looking it up." },
        { type: "tool-call", toolCallId: "call-1", toolName: "lookup", input: { key: "alpha" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
      ];
    }
    return [
      { type: "text-delta", id: "answer", delta: "found it" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
    ];
  }
  if (text === "gather everything") {
    const done = toolResults(prompt).length;
    if (done < bulkySteps) {
      return [
        { type: "tool-call", toolCallId: `call-bulky-${done}`, toolName: "bulky", input: { part: done } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
      ];
    }
    return [
      { type: "text-delta", id: "answer", delta: "gathered" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
    ];
  }
  // "album N" shows N album pages at once in one response, then says it saw
  // them.
  const pages = /^album (\d+)$/u.exec(text);
  if (pages) {
    if (toolResults(prompt.slice(prompt.findLastIndex(isPrompt) + 1)).length === 0) {
      return [
        ...Array.from({ length: Number(pages[1]) }, (_, page) => ({ type: "tool-call", toolCallId: `call-page-${page}`, toolName: "album", input: { page } })),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
      ];
    }
    return [
      { type: "text-delta", id: "answer", delta: "saw the album" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
    ];
  }
  // "screenshot N" takes screenshot N once in its turn, then says it saw it.
  const shot = /^screenshot (\d+)$/u.exec(text);
  if (shot) {
    if (toolResults(prompt.slice(prompt.findLastIndex(isPrompt) + 1)).length === 0) {
      return [
        { type: "tool-call", toolCallId: `call-shot-${shot[1]}`, toolName: "screenshot", input: { shot: Number(shot[1]) } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
      ];
    }
    return [
      { type: "text-delta", id: "answer", delta: `saw ${shot[1]}` },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
    ];
  }
  if ((text === "use the tool" || text === "use the tool, then hold") && toolResults(prompt).length === 0) {
    return [
      { type: "tool-call", toolCallId: "call-1", toolName: "lookup", input: { key: "alpha" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
    ];
  }
  const answer = text === "use the tool" ? "tool said beta" : `answer to ${text}`;
  return [
    { type: "text-delta", id: "answer", delta: answer },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
  ];
}

// A model the catalog lists with the Ultrafast tier.
const ultrafastModel = "openai/journal-ultrafast";
const requests = [];
const sessionHeaders = [];
// While armed, the model request that follows the tool step of "use the
// tool, then hold" stays open with no response, so a test can cancel it.
const hold = { armed: false, responses: [], onHeld: null, busyOnce: false };
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [
        { id: "journal/model", type: "language" },
        { id: ultrafastModel, type: "language", owned_by: "openai", pricing: { service_tiers: { ultrafast: { input: 0.00006, output: 0.0003 } } } },
      ] }));
      return;
    }
    const { prompt, toolChoice } = JSON.parse(body);
    // Which agent sent it: a fenced agent's last request can arrive late.
    Object.defineProperty(prompt, "sessionId", { value: request.headers["x-session-id"] });
    // Whether the model could call tools: "none" while a turn reconciles.
    Object.defineProperty(prompt, "toolChoice", { value: toolChoice?.type ?? null });
    requests.push(prompt);
    sessionHeaders.push([request.headers["x-session-id"], request.headers["x-session-affinity"]]);
    if (scriptText(prompt) === "retry please" && hold.busyOnce) {
      // A 503 whose Retry-After keeps the core in its retry wait until the
      // test cancels the turn.
      hold.busyOnce = false;
      response.writeHead(503, { "content-type": "application/json", "retry-after": "30" });
      response.end(JSON.stringify({ error: { message: "busy for the test", type: "server_error" } }));
      return;
    }
    // A refused request with new images goes once more without them, a note
    // in place of each, and the refusal stands for that request too.
    if (scriptText(prompt).endsWith("fail please")) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { message: "refused for the test", type: "invalid_request_error" } }));
      return;
    }
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (hold.armed && scriptText(prompt) === "use the tool, then hold" && toolResults(prompt).length > 0) {
      hold.armed = false;
      hold.responses.push(response);
      hold.onHeld?.();
      return;
    }
    response.end(framesFor(prompt).map((frame) => `data: ${JSON.stringify(frame)}\n\n`).join("") + "data: [DONE]\n\n");
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();
const loopbackFetch = (input, init) => {
  const url = new URL(String(input?.url ?? input));
  const method = String(init?.method ?? input?.method ?? "GET").toUpperCase();
  if (url.hostname === "ai-gateway.vercel.sh" && method === "GET") {
    return fetch(`http://127.0.0.1:${port}${url.pathname}${url.search}`, init);
  }
  return fetch(input, init);
};

const lookup = {
  name: "lookup",
  description: "Looks up a key",
  inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
  execute: async ({ key }) => `value of ${key} is beta`,
};
// Each result is large, so the open turn's progress grows with every step.
const bulky = {
  name: "bulky",
  description: "Returns a large part",
  inputSchema: { type: "object", properties: { part: { type: "number" } } },
  execute: async ({ part }) => `${part}:${"x".repeat(60_000)}`,
};
// Returns screenshot `shot` as a typed result: a PNG distinct per shot.
const screenshot = {
  name: "screenshot",
  description: "Takes a screenshot",
  inputSchema: { type: "object", properties: { shot: { type: "number" } }, required: ["shot"] },
  execute: async ({ shot }) => ({
    type: "libfx.tool-result",
    text: `shot ${shot}`,
    images: [{ type: "image", data: base64Of(screenshotOf(shot)), mimeType: "image/png" }],
  }),
};
// Returns album page `page`: a result's 8 images, small and distinct from
// every other page's.
const albumImage = (index) => {
  const bytes = new Uint8Array(71);
  bytes.set(Buffer.from(pngData, "base64"));
  new DataView(bytes.buffer).setUint32(67, index);
  return bytes;
};
const album = {
  name: "album",
  description: "Shows an album page",
  inputSchema: { type: "object", properties: { page: { type: "number" } }, required: ["page"] },
  execute: async ({ page }) => ({
    type: "libfx.tool-result",
    text: `page ${page}`,
    images: Array.from({ length: 8 }, (_, index) => ({ type: "image", data: base64Of(albumImage(page * 8 + index)), mimeType: "image/png" })),
  }),
};
const options = (backend, journal, extra = {}) => ({
  backend,
  nativeAddon: addon,
  ...(backend === "wasm" ? { wasm } : {}),
  fetch: loopbackFetch,
  apiKey: "journal-key",
  gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
  model: "journal/model",
  tools: [lookup],
  ...(journal === undefined ? {} : { persistence: persisted(journal) }),
  ...extra,
});

async function run(agent, input) {
  const turn = agent.prompt(input);
  let text = "";
  for await (const update of turn) if (update.type === "text_delta") text += update.delta;
  return { text, result: await turn.result };
}

// Every event continues the one before it: seq has no gaps, and the turn
// number moves on after each commit.
// One turn: progress before each model request and after each response,
// intents before tool calls run, then one commit. The first progress lands
// before any response exists.
function assertTurn(events) {
  assert.ok(events.length >= 2, "a turn records progress and a commit");
  assert.ok(events.slice(0, -1).every((event) => event.type === "turn_progress" || event.type === "tool_intent" || event.type === "tool_result"));
  assert.equal(events[0].type, "turn_progress");
  assert.equal(events.at(-1).type, "turn_committed");
  assert.equal(events[0].data.consumed_provider_attempts, 0);
  assert.equal(events[0].data.assistant_source, "");
}

function eventHasProvenance(event) {
  const execHas = (exec) => exec?.tool_steps?.some((step) => step.tool_calls.some((call) => call.provenance !== undefined)) ?? false;
  if (event.type === "tool_intent") return event.data.some((call) => call.provenance !== undefined);
  if (event.type === "turn_progress") return execHas(event.data?.execution);
  if (event.type === "turn_committed") return Boolean(event.data?.tool_call?.provenance !== undefined || execHas(event.data?.execution));
  if (event.type === "history_replaced") return event.data.some((turn) => Boolean(turn.tool_call?.provenance !== undefined || execHas(turn.execution)));
  return false;
}

function assertContiguous(events) {
  let turn = 1;
  events.forEach((event, index) => {
    // Version bumps apply only where an event needs them, so an older libfx
    // still loads a journal without such events: 2 for deltas/tool_result,
    // 5 for turn_resumed, 6 for turn_cancelling, 8 for durable tool-call provenance.
    const version = eventHasProvenance(event) ? 8 : event.type === "turn_cancelling" ? 6 : event.type === "turn_resumed" ? 5 : event.type === "tool_result" || event.base !== undefined ? 2 : 1;
    assert.equal(event.v, version, JSON.stringify(event).slice(0, 200));
    assert.equal(event.seq, index + 1, `event ${index} has seq ${event.seq}`);
    assert.equal(event.turn, turn, `event ${event.seq} has turn ${event.turn}`);
    if (event.type === "turn_committed") turn += 1;
  });
}

const cases = [];
const test = (name, body) => cases.push({ name, body });

test("a journaled session restores on another backend", async () => {
  const journal = eventJournal();
  const source = await createFxEngine(options(sourceBackend, journal));
  assert.equal((await run(source, "remember plums")).text, "answer to remember plums");
  await source.close();
  assertContiguous(journal.events);
  assertTurn(journal.events);
  assert.equal(journal.events.at(-1).data.kind, "assistant");
  const firstTurnEvents = journal.events.length;

  const target = await createFxEngine(options(targetBackend, journal));
  requests.length = 0;
  assert.equal((await run(target, "what did I say")).text, "answer to what did I say");
  await target.close();
  const said = (role, text) => requests[0].filter((message) => message.role === role && textOf(message).includes(text)).length;
  assert.equal(said("user", "remember plums"), 1, "restored turn appears once");
  assert.equal(said("assistant", "answer to remember plums"), 1, "restored answer appears once");
  assertContiguous(journal.events);
  // The restored session appended only its own turn.
  const ownTurn = journal.events.slice(firstTurnEvents);
  assert.equal(ownTurn.length, firstTurnEvents);
  assertTurn(ownTurn);
});

test("an Ultrafast turn's progress says it runs Ultrafast", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, { model: { id: ultrafastModel, ultrafast: true } }));
  // The loopback reply does not confirm the tier, so fx adds a notice after the answer.
  assert.match((await run(agent, "go fast")).text, /^answer to go fast/);
  await agent.close();
  const progress = journal.events.filter((event) => event.type === "turn_progress");
  assert.ok(progress.length > 0, JSON.stringify(journal.events.map((event) => event.type)));
  // A resume after a crash compares this record with the turn's settings,
  // so it must say how the turn ran.
  for (const event of progress) {
    assert.match(JSON.stringify(event.data), /"requested_ultrafast_mode":true/, JSON.stringify(event.data).slice(0, 600));
  }
});

test("a tool turn records progress before each model request", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  assertContiguous(journal.events);
  assertTurn(journal.events);
  // The call's result is recorded as it finishes, and the progress before
  // the second request holds the finished tool step.
  const holding = (type) => journal.events.findIndex((event) => event.type === type && /value of alpha is beta/.test(JSON.stringify(event.data)));
  assert.ok(holding("tool_result") >= 0 && holding("turn_progress") > holding("tool_result"), JSON.stringify(journal.events.map((event) => event.type)));

  const restored = await createFxEngine(options(targetBackend, journal));
  requests.length = 0;
  await run(restored, "and now");
  await restored.close();
  assert.equal(toolResults(requests[0]).length, 1, "restored history keeps the tool result");
});

// Whether each call had its intent stored when it started. A call with
// effects never starts unrecorded, and an idempotent writer waits so a rerun
// keeps its execution id; an idempotent call that does not write runs ahead,
// since a crash before its intent lands only makes the model ask again.
async function intentStoredAtStart(tool) {
  // A remote store: each call lands 30 ms after it, behind earlier calls.
  const stored = [];
  let previous = Promise.resolve();
  const journal = {
    append(batch) {
      const delay = new Promise((resolveDelay) => setTimeout(resolveDelay, 30));
      previous = Promise.all([previous, delay]).then(() => { stored.push(...batch); });
      return previous;
    },
    async load() { return { events: stored.slice() }; },
  };
  const seen = [];
  const send = {
    ...tool,
    execute: async (input, { executionId: callId }) => {
      seen.push(stored.some((event) => event.type === "tool_intent" && event.data.some((call) => call.id === callId)));
      return tool.execute(input);
    },
  };
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [send] }));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  assertContiguous(stored);
  assert.equal(seen.length, 1);
  return seen[0];
}

test("a tool call starts only after its intent is stored", async () => {
  assert.equal(await intentStoredAtStart(lookup), true, "the intent was durable when execute started");
});

test("an idempotent writer's call starts only after its intent is stored", async () => {
  assert.equal(await intentStoredAtStart({ ...lookup, idempotent: true, writes: true }), true, "the intent was durable when execute started");
});

test("an idempotent call that does not write starts before its intent is stored", async () => {
  assert.equal(await intentStoredAtStart({ ...lookup, idempotent: true }), false, "execute started while the intent was still on its way");
});

// A remote store whose appends each land 30 ms after they are made: it keeps
// what each one carried, and whether libfx said it waits for it.
function slowStore() {
  const appends = [];
  let head = null;
  return {
    appends,
    events: () => appends.flatMap((append) => append.events),
    async load() { return {}; },
    async append({ expected, data, barrier }) {
      await new Promise((resolveDelay) => setTimeout(resolveDelay, 30));
      if (expected !== head) throw new FxFencedError(`expected ${expected}, head ${head}`);
      appends.push({ events: decodeRecord(data), barrier });
      head = String(appends.length);
      return { cursor: head };
    },
  };
}
const typesOf = (append) => append.events.map((event) => event.type);

test("events that arrive while an append is in flight go out as one record, and only waited-for records are barriers", async () => {
  for (const [tool, waits] of [[{ ...lookup, idempotent: true }, false], [{ ...lookup, idempotent: true, writes: true }, true], [lookup, true]]) {
    const store = slowStore();
    const agent = await createFxEngine(options(sourceBackend, undefined, { tools: [tool], persistence: store }));
    assert.equal((await run(agent, "use the tool")).text, "tool said beta");
    await agent.close();
    assertContiguous(store.events());
    // The turn's first progress holds the prompt, which the store must have
    // before the model sees it.
    assert.equal(store.appends[0].barrier, true);
    assert.equal(store.appends[0].events[0].type, "turn_progress");
    const shape = JSON.stringify(store.appends.map((append) => ({ barrier: append.barrier, events: typesOf(append) })));
    const intent = store.appends.find((append) => typesOf(append).includes("tool_intent"));
    const flags = JSON.stringify({ idempotent: tool.idempotent, writes: tool.writes });
    // A call that waits for its intent makes its record a barrier. One that
    // runs ahead does not: its record is one only when it also carries the
    // turn's end, which the turn waits for.
    if (waits) assert.equal(intent.barrier, true, `the intent of ${flags} is a barrier: ${shape}`);
    else assert.ok(!intent.barrier || typesOf(intent).includes("turn_committed"), `the intent of ${flags} is no barrier: ${shape}`);
    // Events that came while an append was in flight went out together, so
    // the turn took fewer appends than it has events.
    assert.ok(store.appends.length < store.events().length && store.appends.some((append) => append.events.length > 1), shape);
  }
});

test("a progress after the turn's first carries only what is new, and folds back into the whole turn", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  const progress = journal.events.filter((event) => event.type === "turn_progress");
  assert.ok(progress.length >= 2, JSON.stringify(journal.events.map((event) => event.type)));
  assert.equal(progress[0].base, undefined, "a turn's first progress carries all of it");
  assert.ok(progress[0].data.user, "with the prompt");
  progress.slice(1).forEach((event, index) => {
    assert.equal(event.base, progress[index].seq, `progress ${event.seq} names the one it extends`);
    assert.equal(event.data.user, undefined, "and leaves out what that one holds");
  });
  const stepped = progress.find((event) => event.steps === 1);
  assert.equal(stepped.data.execution.tool_steps.length, 1, "the progress after the tool carries only its step");
  // A crash right after it: the turn folds back whole, prompt and step.
  const survived = journal.events.slice(0, journal.events.indexOf(stepped) + 1);
  const resumed = await createFxEngine(options(targetBackend, eventJournal(survived)));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.ok(userTexts(requests[0]).includes("use the tool"), "the prompt came back from the first progress");
  assert.equal(toolResults(requests[0]).length, 1, "the step came back from the delta");
  assert.ok(JSON.stringify(requests[0]).includes("value of"), "with the tool's result");
});

test("a call that finished before a crash is answered with its result, not as possibly run", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  const result = journal.events.find((event) => event.type === "tool_result");
  assert.ok(result, "the finished call was recorded as it finished");
  assert.equal(result.data.status, "success");
  // The process died after the call finished, before the next progress.
  const survived = journal.events.slice(0, journal.events.indexOf(result) + 1);
  const asked = [];
  const resumed = await createFxEngine(options(targetBackend, eventJournal(survived)));
  requests.length = 0;
  const turn = resumed.resume({ onAmbiguous: (call) => { asked.push(call.executionId); } });
  const events = [];
  for await (const event of turn) events.push(event);
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(asked, [], "a call with a recorded result is not ambiguous");
  assert.deepEqual(events.filter((event) => event.type === "tool_end"), [], "nor shown as possibly run");
  const sent = JSON.stringify(requests[0]);
  assert.ok(sent.includes(JSON.stringify(result.data.output).slice(1, -1)), "the model gets the call's own result");
  assert.ok(!sent.includes("may have partly run"));
});

test("a call that a crash cut off is answered as possibly run, and its turn shows that", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  const intent = journal.events.find((event) => event.type === "tool_intent");
  const survived = journal.events.slice(0, journal.events.indexOf(intent) + 1);
  const resumed = await createFxEngine(options(targetBackend, eventJournal(survived)));
  requests.length = 0;
  const turn = resumed.resume();
  const events = [];
  for await (const event of turn) events.push(event);
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  const ends = events.filter((event) => event.type === "tool_end");
  assert.equal(ends.length, 1);
  assert.deepEqual({ ...ends[0], content: undefined }, { type: "tool_end", id: intent.data[0].id, name: "lookup", content: undefined, isError: true });
  assert.ok(ends[0].content.includes("may have partly run"));
  assert.ok(JSON.stringify(requests[0]).includes(JSON.stringify(ends[0].content).slice(1, -1)), "the turn shows what the model heard");
  const continuePrompt = "Continue from the confirmed tool result above without repeating the tool.";
  assert.equal(requests[0].filter((message) => message.role === "user" && textOf(message) === continuePrompt).length, 0, "the model is told no confirmed tool");
  assert.equal(events[0], ends[0], "before anything the resumed turn does");
});

test("a crash before a response's calls are stored asks the model again", async () => {
  const tools = [{ ...lookup, idempotent: true }];
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, { tools }));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  // The process died after the progress that saw the response's calls, and
  // before their intent: the lookup may have run ahead, but nothing records it.
  const intent = journal.events.findIndex((event) => event.type === "tool_intent");
  const crashed = eventJournal(journal.events.slice(0, intent));
  assert.equal(crashed.events.at(-1).type, "turn_progress");
  assert.equal(crashed.events.at(-1).data.tool_state, "uncertain");

  const resumed = await createFxEngine(options(targetBackend, crashed, { tools }));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  const result = await turn.result;
  await resumed.close();
  assert.equal(result.stopReason, "end_turn");
  // Asked again with its tools, so it can call the lookup again, instead of
  // reconciling calls it cannot see with tools turned off.
  assert.notEqual(requests[0].toolChoice, "none", "the resumed request may call tools");
  assert.equal(toolResults(requests[0]).length, 0, "no call is answered: none was recorded");
});

test("a crash between a finished tool step and the next request resumes with no confirmed-tool prompt", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  assert.equal((await run(agent, "use the tool")).text, "tool said beta");
  await agent.close();
  // The process died after the call's result, before the progress that starts
  // the next request. Its tool state is confirmed, as a provider-run call's is
  // once its result is admitted.
  const step = journal.events.findIndex((event) => event.type === "tool_result");
  const next = journal.events.findIndex((event, index) => index > step && event.type === "turn_progress");
  const crashed = eventJournal(journal.events.slice(0, next + 1));
  crashed.events.at(-1).data.tool_state = "confirmed";
  const resumed = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  const continuePrompt = "Continue from the confirmed tool result above without repeating the tool.";
  assert.equal(requests[0].filter((message) => message.role === "user" && textOf(message) === continuePrompt).length, 0, "the model is not told to continue from a confirmed tool");
});

test("resume continues a crashed turn and tells the model", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  // The process died during the model request, before its response.
  const crashed = eventJournal(crashDuringRequest(journal.events));
  assert.equal(crashed.events.at(-1).type, "turn_progress");
  assert.equal(crashed.events.at(-1).data.assistant_source, "");

  const events = [];
  const resumed = await createFxEngine(options(targetBackend, crashed, { onEvent: (event) => events.push(event) }));
  const open = events.find((event) => event.type === "journal.open");
  assert.equal(open.resumable, true);
  assert.equal(open.turns, 1);
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(resumed.resume(), null, "the turn resumes once");
  await resumed.close();
  const body = JSON.stringify(requests[0]);
  assert.ok(body.includes("Resuming from unexpected session interruption."), "the model is told");
  const said = (text) => requests[0].filter((message) => message.role === "user" && textOf(message) === text).length;
  assert.equal(said("remember plums"), 1, "the interrupted prompt is the turn's own, once");
  // The resumed turn is the open turn, committed once.
  const commits = crashed.events.filter((event) => event.type === "turn_committed");
  assert.equal(commits.length, 2);
  assert.equal(commits.at(-1).data.kind, "assistant");
  assert.equal(commits.at(-1).data.user.text, "remember plums");
  assertContiguous(crashed.events);
});

test("a turn resumed after each of several crashes tells the model once", async () => {
  const notice = "Resuming from unexpected session interruption.";
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "use the tool");
  await agent.close();
  // The process died during the request after the turn's tool step.
  const step = journal.events.findIndex((event) => event.type === "tool_result");
  let events = journal.events.slice(0, journal.events.findIndex((event, index) => index > step && event.type === "turn_progress") + 1);
  const isNotice = (message) => message.role === "user" && textOf(message) === notice;
  // Two resumes are two crashes; a third would be the crash-loop guard, which
  // the crash-loop test below checks.
  for (const resume of [1, 2]) {
    const store = eventJournal(events);
    const resumed = await createFxEngine(options(targetBackend, store));
    requests.length = 0;
    const turn = resumed.resume();
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "end_turn");
    await resumed.close();
    const prompt = requests[0];
    assert.equal(prompt.filter(isNotice).length, 1, `resume ${resume} tells the model once`);
    assert.ok(prompt.findIndex(isNotice) > prompt.findIndex((message) => message.role === "tool"), "after the step it followed");
    // The process died again during that resume's first request: only the
    // resume's count and the progress before it, which holds the notice, were stored.
    assert.equal(store.events[events.length].type, "turn_resumed");
    assert.equal(store.events[events.length + 1].type, "turn_progress");
    events = store.events.slice(0, events.length + 2);
    if (resume === 2) assertContiguous(store.events);
  }
});

test("a crash after the final reply, before its turn ends, delivers the saved reply without asking the model again", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  // The process died after the reply was stored, before the turn's end.
  const crashed = eventJournal(journal.events.slice(0, -1));
  const saved = crashed.events.at(-1);
  assert.equal(saved.type, "turn_progress");
  assert.equal(saved.data.assistant_source, "answer to remember plums");
  assert.equal(saved.data.action, "delivering_response");

  const resumed = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  const turn = resumed.resume();
  let text = "";
  for await (const update of turn) if (update.type === "text_delta") text += update.delta;
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(resumed.resume(), null, "the turn resumes once");
  assert.equal(requests.length, 0, "the saved reply is delivered without a model request");
  // The new engine's host holds none of the turn, so the resumed turn sends
  // the saved reply as its text, with no restart notice.
  assert.equal(text, "answer to remember plums", "the resumed turn sends the saved reply as its text");
  // The next turn's history holds the delivered reply once.
  await run(resumed, "and then");
  await resumed.close();
  const replies = requests[0].filter((message) => message.role === "assistant" && textOf(message) === "answer to remember plums");
  assert.equal(replies.length, 1);
  const commits = crashed.events.filter((event) => event.type === "turn_committed");
  assert.equal(commits.length, 3);
  assert.equal(commits[1].data.kind, "assistant");
  assert.equal(commits[1].data.user.text, "remember plums");
  assertContiguous(crashed.events);

  // A durable session's stream already holds what the turn sent, so its
  // worker resumes saying so: the turn ends with the saved reply and sends
  // nothing again.
  const again = await createFxEngine(options(targetBackend, eventJournal(journal.events.slice(0, -1))));
  requests.length = 0;
  const shown = again.resume({ [Symbol.for("libfx.resumeOutputShown")]: true });
  let shownText = "";
  for await (const update of shown) if (update.type === "text_delta") shownText += update.delta;
  assert.equal((await shown.result).stopReason, "end_turn");
  await again.close();
  assert.equal(requests.length, 0);
  assert.equal(shownText, "", "a host that holds the reply is not sent it again");
});

test("a resume that restarts a reply the last process had started sends that start first", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "remember plums");
  await agent.close();
  // The process died after the response's checkpoint, before the turn
  // accepted the response as its reply: the reply is held for a restart.
  const crashed = eventJournal(journal.events.slice(0, -2));
  const held = crashed.events.at(-1);
  assert.equal(held.type, "turn_progress");
  assert.equal(held.data.assistant_source, "answer to remember plums");
  assert.notEqual(held.data.action, "delivering_response");

  const resumed = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  const turn = resumed.resume();
  let text = "";
  for await (const update of turn) if (update.type === "text_delta") text += update.delta;
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.equal(requests.length, 1, "the restarted reply asks the model again");
  // The new engine's host saw none of the turn: it gets what the last
  // process had sent of the reply, then the restart.
  assert.ok(text.startsWith("answer to remember plums"), JSON.stringify(text));
  assert.ok(text.includes("↻ Restarted the answer"), JSON.stringify(text));
});

test("a turn's result waits until its end is stored", async () => {
  const journal = eventJournal();
  const store = persisted(journal);
  let holding = false;
  let endBarrier = null;
  let release;
  const held = new Promise((resolveHeld) => { release = resolveHeld; });
  const holdingEnd = {
    ...store,
    async append(input) {
      if (decodeRecord(input.data).some((event) => event.type === "turn_committed")) {
        holding = true;
        endBarrier = input.barrier;
        await held;
      }
      return store.append(input);
    },
  };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: holdingEnd }));
  const turn = agent.prompt("hold the end");
  let drained = false;
  const updates = (async () => { for await (const _ of turn) {} drained = true; })();
  let resolved = false;
  void turn.result.then(() => { resolved = true; });
  for (let waited = 0; !holding && waited < 5_000; waited += 10) await sleepMs(10);
  assert.ok(holding, "the turn's end reached the store");
  // A store may acknowledge other records before they are durable, but not
  // a barrier, so the record that ends the turn is one.
  assert.equal(endBarrier, true, "the record holding the turn's end is a barrier");
  await sleepMs(100);
  assert.equal(resolved, false, "the result waits while the turn's end is being stored");
  assert.equal(drained, false, "the turn's updates end with its result");
  release();
  await updates;
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(journal.events.at(-1).type, "turn_committed");
  await agent.close();
});

test("a turn whose end fails to store rejects its result", async () => {
  const journal = eventJournal();
  const store = persisted(journal);
  const failingEnd = {
    ...store,
    async append(input) {
      if (decodeRecord(input.data).some((event) => event.type === "turn_committed")) throw new Error("disk full");
      return store.append(input);
    },
  };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: failingEnd }));
  const turn = agent.prompt("lose the end");
  const failed = (error) => error.code === "FX_JOURNAL_APPEND_FAILED" && error.cause.message === "disk full";
  // The reply streamed, but the turn never counted as done: its updates and
  // its result end with the store's error.
  await assert.rejects((async () => { for await (const _ of turn) {} })(), failed);
  await assert.rejects(turn.result, failed);
  await agent.close().catch(() => {});
});

test("a resumed turn answers a call a crash left running instead of running it again", async () => {
  const journal = eventJournal();
  let sends = 0;
  const send = { ...lookup, execute: async (input) => { sends += 1; return lookup.execute(input); } };
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [send] }));
  await run(agent, "use the tool");
  await agent.close();
  assert.equal(sends, 1);
  // The process died while the call ran: after its intent, before any result.
  const intent = journal.events.findIndex((event) => event.type === "tool_intent");
  assert.ok(intent > 0);
  const crashed = eventJournal(journal.events.slice(0, intent + 1));
  const resumed = await createFxEngine(options(targetBackend, crashed, { tools: [send] }));
  requests.length = 0;
  const turn = resumed.resume();
  const events = [];
  for await (const event of turn) events.push(event);
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.equal(sends, 1, "the call did not run again");
  const results = toolResults(requests[0]);
  assert.equal(results.length, 1, "the running call is answered");
  assert.match(JSON.stringify(results[0]), /may have partly run/);
  // The host sees the call end with the answer the model got, before the
  // turn goes on.
  const [answered] = events;
  assert.equal(answered?.type, "tool_end");
  assert.equal(answered.id, "call-1");
  assert.equal(answered.name, "lookup");
  assert.equal(answered.isError, true);
  assert.ok(JSON.stringify(results[0]).includes(answered.content), `the event carries the model's answer: ${answered.content}`);
  assert.equal(events.filter((event) => event.id === "call-1").length, 1, "the call ends once, and does not start again");
  assertContiguous(crashed.events);
});

test("a host that knows a running call never ran has the resumed turn run it again", async () => {
  const journal = eventJournal();
  const seen = [];
  const send = { ...lookup, execute: async (input, { executionId: callId }) => { seen.push(callId); return lookup.execute(input); } };
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [send] }));
  await run(agent, "use the tool");
  await agent.close();
  const intent = journal.events.findIndex((event) => event.type === "tool_intent");
  const crashed = eventJournal(journal.events.slice(0, intent + 1));

  const resumed = await createFxEngine(options(targetBackend, crashed, { tools: [send] }));
  assert.throws(() => resumed.resume({ onAmbiguous: "rerun" }), /onAmbiguous must be a function/);
  const asked = [];
  requests.length = 0;
  const turn = resumed.resume({ onAmbiguous: (call) => { asked.push(call); return "rerun"; } });
  const events = [];
  for await (const event of turn) events.push(event);
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(asked, [{ executionId: "call-1", name: "lookup", input: { key: "alpha" } }]);
  // The host sees the call run again as it saw it run the first time.
  const rerun = events.filter((event) => event.id === "call-1").map((event) => event.type);
  assert.deepEqual(rerun, ["tool_start", "tool_end"], "the rerun shows as a tool call");
  assert.deepEqual(seen, ["call-1", "call-1"], "the call ran again under the id the model gave it");
  const results = toolResults(requests[0]);
  assert.equal(results.length, 1, "the call has one result");
  assert.doesNotMatch(JSON.stringify(results[0]), /may have partly run/);
  assert.match(JSON.stringify(results[0]), /is beta/);
  assertContiguous(crashed.events);
});

test("a resumed turn keeps what the model wrote before the calls a crash left running", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "explain and use the tool");
  await agent.close();
  const intent = journal.events.findIndex((event) => event.type === "tool_intent");
  assert.ok(intent > 0);
  const resumed = await createFxEngine(options(targetBackend, eventJournal(journal.events.slice(0, intent + 1))));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  const assistant = requests[0].filter((message) => message.role === "assistant").flatMap((message) => message.content);
  assert.deepEqual(assistant.map((part) => part.type), ["text", "tool-call"]);
  assert.equal(assistant[0].text, "Looking it up.");
});

test("a new prompt instead of resume ends the crashed turn as interrupted", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "use the tool");
  await agent.close();
  const crashed = eventJournal(journal.events.slice(0, -1));
  const resumed = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  await run(resumed, "after the crash");
  assert.equal(resumed.resume(), null, "a new prompt ended the open turn");
  await resumed.close();
  assert.ok(JSON.stringify(requests[0]).includes("use the tool"), "the interrupted turn stays in history");
  const commits = crashed.events.filter((event) => event.type === "turn_committed").map((event) => event.data.kind);
  assert.deepEqual(commits, ["interrupted", "assistant"]);
  assertContiguous(crashed.events);
});

test("each turn appends its own events, not the whole history", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  const sizes = [];
  for (let index = 0; index < 6; index++) {
    const before = journal.events.length;
    await run(agent, `turn ${index}`);
    sizes.push(JSON.stringify(journal.events.slice(before)).length);
  }
  await agent.close();
  assertContiguous(journal.events);
  // The last turn costs about what the first did; a checkpoint grows.
  assert.ok(sizes.at(-1) < sizes[0] * 1.5, `turn bytes grew: ${sizes.join(", ")}`);
});

test("a slow store receives one opaque record at a time, each naming the cursor before it", async () => {
  const store = createMemoryPersistence();
  const calls = [];
  let inFlight = 0;
  let maxInFlight = 0;
  const slow = {
    load: () => store.load(),
    async append(input, ...rest) {
      assert.equal(rest.length, 0, "append receives one argument");
      assert.deepEqual(Object.keys(input).sort(), ["barrier", "data", "expected", "idempotencyKey"]);
      assert.equal(typeof input.barrier, "boolean");
      assert.ok(input.data instanceof Uint8Array);
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      try {
        await sleepMs(15);
        const result = await store.append(input);
        calls.push({ expected: input.expected, key: input.idempotencyKey, cursor: result.cursor });
        return result;
      } finally {
        inFlight -= 1;
      }
    },
  };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: slow }));
  await run(agent, "use the tool");
  await run(agent, "second");
  // The result does not wait for lazy appends; close does.
  await agent.close();
  assert.equal(maxInFlight, 1, "each append waits for the cursor before it");
  calls.forEach((call, index) => assert.equal(call.expected, index === 0 ? null : calls[index - 1].cursor));
  assert.equal(new Set(calls.map((call) => call.key)).size, calls.length, "each write has its own key");
  const events = storedEvents(store);
  assert.equal(events.at(-1).type, "turn_committed");
  assertContiguous(events);
});

test("a second agent on the same store fences the first", async () => {
  const store = createMemoryPersistence();
  const first = await createFxEngine(options(sourceBackend, undefined, { persistence: store }));
  await run(first, "from the first");
  const second = await createFxEngine(options(targetBackend, undefined, { persistence: store }));
  await run(second, "from the second");
  await second.close();
  const turn = first.prompt("too late");
  const fenced = (error) => error.code === "FX_JOURNAL_APPEND_FAILED" && error.cause instanceof FxFencedError;
  await assert.rejects((async () => { for await (const _ of turn) {} })(), fenced);
  await assert.rejects(turn.result, fenced);
  await first.close();
  assertContiguous(storedEvents(store));
});

test("a journal that does not fold is refused", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "one");
  await agent.close();
  const invalid = (pattern) => (error) => pattern.test(error.message) && error.code === "FX_JOURNAL_INVALID";
  const duplicated = eventJournal([...journal.events, journal.events.at(-1)]);
  await assert.rejects(createFxEngine(options(targetBackend, duplicated)), invalid(/libfx journal events are out of order/));
  const newer = eventJournal([{ ...journal.events[0], v: 9 }]);
  await assert.rejects(createFxEngine(options(targetBackend, newer)), /libfx journal was written by a newer fx/);
  const garbled = eventJournal([{ v: 1, seq: 1, turn: 1, type: "turn_committed", data: { kind: "nope" } }]);
  await assert.rejects(createFxEngine(options(targetBackend, garbled)), invalid(/Invalid libfx journal/));
  const huge = eventJournal([{ ...journal.events.at(-1), seq: 1, turn: 1, padding: "x".repeat(4 * 1024 * 1024) }]);
  await assert.rejects(
    createFxEngine(options(targetBackend, huge)),
    (error) => /libfx journal is too large/.test(error.message) && error.code === "FX_JOURNAL_TOO_LARGE",
  );
});

test("a failed append fails the turn and stops the agent", async () => {
  const journal = {
    async append() { throw new Error("disk full"); },
    async load() { return { events: [] }; },
  };
  const agent = await createFxEngine(options(sourceBackend, journal));
  const turn = agent.prompt("doomed");
  const failed = (error) => error.code === "FX_JOURNAL_APPEND_FAILED" && error.cause.message === "disk full";
  // The turn's updates end with the same error its result reports.
  await assert.rejects((async () => { for await (const _ of turn) {} })(), failed);
  await assert.rejects(turn.result, failed);
  assert.throws(() => agent.prompt("again"), (error) => error.code === "FX_JOURNAL_APPEND_FAILED");
  await agent.close();
});

test("persistence options are checked before the core starts", async () => {
  await assert.rejects(
    createFxEngine(options(sourceBackend, undefined, { persistence: { load() {} } })),
    /persistence must be an object with load\(\), append\(\) and, optionally, saveCheckpoint\(\)/,
  );
  await assert.rejects(
    createFxEngine(options(sourceBackend, undefined, { persistence: { load() {}, append() {}, saveCheckpoint: 1 } })),
    /persistence must be an object/,
  );
  await assert.rejects(
    createFxEngine(options(sourceBackend, eventJournal(), { checkpoint: new Uint8Array(64) })),
    /persistence cannot be combined with checkpoint/,
  );
  await assert.rejects(createFxEngine(options(sourceBackend, undefined, { checkpointAfterBytes: 10 })), /checkpointAfterBytes needs persistence/);
  await assert.rejects(
    createFxEngine(options(sourceBackend, eventJournal(), { checkpointAfterBytes: -1 })),
    /checkpointAfterBytes must be a non-negative integer/,
  );
  const agent = await createFxEngine(options(sourceBackend, eventJournal()));
  assert.throws(() => agent.prompt("hello", { turnId: "a b" }), /turnId must be 1 to 128/);
  await agent.close();
});

// A laptop runs a turn; while its tool runs, a function opens the same
// journal and resumes the turn. The laptop's next append is fenced, and it
// stops at once: no further request, tool call, or write.
test("a session taken over mid-turn fences the first agent, which stops at once", async () => {
  const journal = eventJournal();
  let toolStarted;
  const started = new Promise((resolveStarted) => { toolStarted = resolveStarted; });
  let releaseTool;
  const released = new Promise((resolveReleased) => { releaseTool = resolveReleased; });
  let laptopRuns = 0;
  const slowLookup = { ...lookup, execute: async () => { laptopRuns += 1; toolStarted(); await released; return "value of alpha is beta"; } };
  sessionHeaders.length = 0;
  const laptop = await createFxEngine(options(sourceBackend, journal, { tools: [slowLookup] }));
  const turn = laptop.prompt("keep using the tool");
  const drained = (async () => { for await (const _ of turn) {} })();
  await started;
  const [laptopSession] = sessionHeaders[0];

  const takeover = await createFxEngine(options(targetBackend, journal));
  const resumed = takeover.resume();
  assert.ok(resumed, "the function finds the laptop's turn open");
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  await takeover.close();
  const eventsAfterTakeover = journal.events.length;
  const laptopRequests = () => sessionHeaders.filter(([id]) => id === laptopSession).length;

  // The laptop learns of the takeover from its next append. Progress appends
  // do not hold up model requests, so the request the tool's result
  // starts while that append is in flight may still arrive, even after the
  // turn has failed; nothing starts once the laptop knows.
  const requestsBeforeRelease = laptopRequests();
  releaseTool();
  const fenced = (error) => error.code === "FX_JOURNAL_APPEND_FAILED" && error.cause instanceof FxFencedError && error.cause.code === "FX_FENCED";
  await assert.rejects(drained, fenced);
  await assert.rejects(turn.result, fenced);
  await laptop.close();
  await new Promise((resolveWait) => setTimeout(resolveWait, 50));
  assert.ok(laptopRequests() <= requestsBeforeRelease + 1, `the laptop started no request once fenced (${laptopRequests()} after ${requestsBeforeRelease})`);
  assert.equal(journal.events.length, eventsAfterTakeover, "the laptop wrote nothing after the fence");
  assert.equal(laptopRuns, 1);
  assertContiguous(journal.events);
  assert.equal(journal.events.at(-1).type, "turn_committed");

  const reopened = await createFxEngine(options(sourceBackend, eventJournal(journal.events)));
  assert.equal(reopened.resume(), null);
  assert.equal((await run(reopened, "what did I say")).text, "answer to what did I say");
  await reopened.close();
});

// The fencing invariants for a call a takeover catches running.
test("a takeover does not run a running call again and records one outcome for it", async () => {
  const journal = eventJournal();
  let toolStarted;
  const started = new Promise((resolveStarted) => { toolStarted = resolveStarted; });
  let releaseTool;
  const released = new Promise((resolveReleased) => { releaseTool = resolveReleased; });
  const runs = [];
  const sender = (who, wait) => ({
    ...lookup,
    execute: async () => {
      runs.push(who);
      if (wait) { toolStarted(); await released; }
      return `${who} looked up alpha`;
    },
  });
  const laptop = await createFxEngine(options(sourceBackend, journal, { tools: [sender("laptop", true)] }));
  const turn = laptop.prompt("use the tool");
  const drained = (async () => { for await (const _ of turn) {} })();
  await started;
  const takeover = await createFxEngine(options(targetBackend, journal, { tools: [sender("takeover", false)] }));
  const resumed = takeover.resume();
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  await takeover.close();
  releaseTool();
  await assert.rejects(drained, (error) => error.cause instanceof FxFencedError);
  await assert.rejects(turn.result, (error) => error.cause instanceof FxFencedError);
  await laptop.close();

  // AtMostOneRun: the call ran once, on the laptop, and the takeover did not run it again.
  assert.deepEqual(runs, ["laptop"]);
  // OneIntent and OutcomeFollowsIntent: one stored intent, before the commit that answers it.
  const intents = journal.events.filter((event) => event.type === "tool_intent" && event.data.some((call) => call.id === "call-1"));
  assert.equal(intents.length, 1);
  assert.ok(intents[0].seq < journal.events.findLast((event) => event.type === "turn_committed").seq);
  // OneOutcome and ResultByRunner: the session holds one result for the call, and it is
  // the takeover's account of a call it did not run, not the fenced laptop's output.
  const reopened = await createFxEngine(options(sourceBackend, eventJournal(journal.events), { tools: [sender("reopened", false)] }));
  await run(reopened, "what did I say");
  await reopened.close();
  // The fenced laptop's last request, carrying its own result, may arrive
  // late; only the reopened agent's request shows the session.
  const ownRequest = requests.find((prompt) => prompt.sessionId === reopened.sessionId);
  const results = toolResults(ownRequest).filter((part) => part.toolCallId === "call-1");
  assert.equal(results.length, 1);
  assert.match(JSON.stringify(results[0]), /may have partly run/);
  assert.doesNotMatch(JSON.stringify(results[0]), /laptop looked up alpha/);
});

// A turn whose tool waits until released, so steers arrive mid-turn and the
// boundary after the tool takes them.
async function steeredTurn(journal) {
  let toolStarted;
  const started = new Promise((resolveStarted) => { toolStarted = resolveStarted; });
  let releaseTool;
  const released = new Promise((resolveReleased) => { releaseTool = resolveReleased; });
  const slowLookup = { ...lookup, execute: async () => { toolStarted(); await released; return "value of alpha is beta"; } };
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [slowLookup] }));
  requests.length = 0;
  const turn = agent.prompt("use the tool");
  const drained = (async () => { for await (const _ of turn) {} })();
  await started;
  return { agent, turn, drained, releaseTool };
}

const placedBy = (events, id) => events.filter((event) => event.type === "turn_progress" && (event.inputs ?? []).includes(id));

// Settles once `journal` stores an event of `type` for input `id`.
function storedInput(journal, type, id) {
  return new Promise((resolveStored) => {
    const append = journal.append;
    journal.append = async (batch) => {
      await append(batch);
      if (batch.some((event) => event.type === type && event.data?.id === id)) resolveStored();
    };
  });
}

test("a steer is stored before the model request that carries it", async () => {
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const steered = turn.steer("answer in one word");
  assert.match(steered.id, /^in_[0-9a-f-]+$/);
  // The turn takes the steer at the boundary after the tool, on both cores.
  releaseTool();
  await drained;
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.deepEqual(await steered, { id: steered.id });
  await agent.close();

  const accepted = journal.events.findIndex((event) => event.type === "input_accepted" && event.data.id === steered.id);
  assert.ok(accepted >= 0, "the steer's acceptance is in the journal");
  assert.equal(journal.events[accepted].data.text, "answer in one word");
  const placements = placedBy(journal.events, steered.id);
  assert.equal(placements.length, 1, "one progress places the steer");
  assert.ok(placements[0].seq > journal.events[accepted].seq);
  assert.ok(JSON.stringify(requests.at(-1)).includes("answer in one word"), "the request after the tool carries it");
  assertContiguous(journal.events);
});

test("a steer withdrawn before its boundary never reaches the model", async () => {
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const kept = turn.steer("keep this one");
  const dropped = turn.steer("forget this one");
  assert.equal(await turn.withdraw(dropped.id), "withdrawn");
  assert.equal(await turn.withdraw(dropped.id), "already_placed");
  releaseTool();
  await drained;
  await turn.result;
  await kept;
  assert.equal(await turn.withdraw(kept.id), "already_placed");
  await agent.close();

  const body = JSON.stringify(requests.at(-1));
  assert.ok(body.includes("keep this one"));
  assert.ok(!body.includes("forget this one"), "the withdrawn steer was never sent");
  assert.equal(placedBy(journal.events, dropped.id).length, 0);
  assert.equal(placedBy(journal.events, kept.id).length, 1);
  if (sourceBackend === "native") {
    // The native core accepted it before the withdraw, so both are stored.
    assert.ok(journal.events.some((event) => event.type === "input_withdrawn" && event.data.id === dropped.id));
  }
  const reopened = await createFxEngine(options(targetBackend, eventJournal(journal.events)));
  assert.equal(reopened.resume(), null);
  await reopened.close();
});

test("a steer accepted before a crash reaches the model when the turn resumes", async () => {
  if (sourceBackend !== "native") return; // the web core accepts a steer only when it places it
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  // The native core stores the acceptance while the tool still runs; the turn
  // takes the steer, and its promise resolves, only after the tool.
  const accepted = storedInput(journal, "input_accepted", "steer-plums");
  const steered = turn.steer("mention plums", "steer-plums");
  await accepted;
  // The crash: everything after the acceptance is lost.
  const cut = journal.events.findIndex((event) => event.type === "input_accepted" && event.data.id === steered.id);
  const survived = journal.events.slice(0, cut + 1);
  releaseTool();
  await drained;
  await turn.result;
  assert.deepEqual(await steered, { id: "steer-plums" });
  await agent.close();

  const crashed = eventJournal(survived);
  const resumedAgent = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  const resumed = resumedAgent.resume();
  assert.ok(resumed);
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  await resumedAgent.close();
  const body = JSON.stringify(requests[0]);
  assert.ok(body.includes("Resuming from unexpected session interruption."));
  assert.ok(body.includes("mention plums"), "the pending steer goes with the resume");
  assert.equal(placedBy(crashed.events, steered.id).length, 1, "the resumed turn places it once");
  assertContiguous(crashed.events);
});

// A steer still waiting when its turn is cancelled is handed back on both
// cores: its promise rejects, no progress places it, and no request carries
// it. The web core never accepted it; the native core stored its acceptance
// when it queued it, and its withdrawal before the turn's end, so a durable
// session runs it next (`tests/tla/sdk/DurableSteer.tla` HandBack).
test("a steer still waiting when its turn is cancelled is handed back, never placed", async () => {
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const id = "steer-cancelled";
  const queued = sourceBackend === "native" ? storedInput(journal, "input_accepted", id) : null;
  const steered = turn.steer("never placed", id);
  steered.catch(() => {});
  await queued;
  turn.cancel();
  releaseTool();
  await drained;
  assert.equal((await turn.result).stopReason, "cancelled");
  await assert.rejects(steered, /the turn ended before it took the steer/);
  await agent.close();

  assert.equal(placedBy(journal.events, id).length, 0, "no progress places it");
  assert.ok(requests.every((prompt) => !JSON.stringify(prompt).includes("never placed")), "no request carries it");
  const kinds = journal.events.filter((event) => event.data?.id === id).map((event) => event.type);
  if (sourceBackend === "native") {
    assert.deepEqual(kinds, ["input_accepted", "input_withdrawn"]);
    const withdrawnAt = journal.events.findIndex((event) => event.type === "input_withdrawn" && event.data.id === id);
    assert.ok(withdrawnAt < journal.events.findLastIndex((event) => event.type === "turn_committed"), "it is withdrawn before the turn's end");
  } else {
    assert.deepEqual(kinds, [], "the web core never accepted it");
  }
  assertContiguous(journal.events);
});

const followUpAccepted = (events, id) => events.filter((event) => event.type === "input_accepted" && event.data.id === id && event.data.kind === "follow_up");

test("a follow-up queued during a turn runs after it as its own turn", async () => {
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const next = agent.followUp("then summarize");
  assert.match(next.id, /^in_[0-9a-f-]+$/);
  if (sourceBackend === "native") {
    assert.deepEqual(await next.accepted, { id: next.id });
    assert.equal(followUpAccepted(journal.events, next.id).length, 1, "stored while the first turn runs");
  }
  releaseTool();
  await drained;
  assert.equal((await turn.result).stopReason, "end_turn");
  const second = await next;
  requests.length = 0;
  for await (const _ of second) {}
  assert.equal((await second.result).stopReason, "end_turn");
  assert.deepEqual(await next.accepted, { id: next.id });
  await agent.close();

  assert.equal(lastUserText(requests[0]), "then summarize");
  assert.equal(followUpAccepted(journal.events, next.id).length, 1);
  assert.equal(placedBy(journal.events, next.id).length, 1, "its own turn places it once");
  assert.equal(journal.events.filter((event) => event.type === "turn_committed").length, 2);
  assertContiguous(journal.events);
});

test("a follow-up the journal holds runs when the session resumes", async () => {
  if (sourceBackend !== "native") return; // the web core stores a follow-up when its turn starts
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const next = agent.followUp("then summarize");
  await next.accepted;
  releaseTool();
  await drained;
  await turn.result;
  // The crash: the process stops after the first turn, before the follow-up runs.
  const firstCommit = journal.events.findIndex((event) => event.type === "turn_committed");
  const survived = journal.events.slice(0, firstCommit + 1);
  await agent.close();
  await next.catch(() => {});

  const crashed = eventJournal(survived);
  const reopened = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  const resumed = reopened.resume();
  assert.ok(resumed, "the held follow-up is the work left");
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  assert.equal(reopened.resume(), null);
  await reopened.close();
  assert.equal(lastUserText(requests[0]), "then summarize");
  assert.equal(placedBy(crashed.events, next.id).length, 1);
  const again = await createFxEngine(options(sourceBackend, eventJournal(crashed.events)));
  assert.equal(again.resume(), null, "nothing is left after the follow-up ran");
  await again.close();
});

test("a held follow-up waits for resume() without holding up the agent's own", async () => {
  if (sourceBackend !== "native") return; // the web core stores a follow-up when its turn starts
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const next = agent.followUp("then summarize");
  await next.accepted;
  releaseTool();
  await drained;
  await turn.result;
  const firstCommit = journal.events.findIndex((event) => event.type === "turn_committed");
  const survived = journal.events.slice(0, firstCommit + 1);
  await agent.close();
  await next.catch(() => {});

  const reopened = await createFxEngine(options(targetBackend, eventJournal(survived)));
  requests.length = 0;
  let timer;
  const late = new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("the agent's own follow-up never started")), 10_000); });
  const own = await Promise.race([reopened.followUp("my own follow-up"), late]);
  clearTimeout(timer);
  for await (const _ of own) {}
  assert.equal((await own.result).stopReason, "end_turn");
  assert.equal(lastUserText(requests.at(-1)), "my own follow-up");
  const held = reopened.resume();
  assert.ok(held, "the held follow-up still waits for resume()");
  for await (const _ of held) {}
  await held.result;
  assert.equal(lastUserText(requests.at(-1)), "then summarize");
  assert.equal(reopened.resume(), null);
  await reopened.close();
});

test("a follow-up on an idle agent runs at once", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  const queued = agent.followUp("right away");
  const now = await queued;
  for await (const _ of now) {}
  assert.equal((await now.result).stopReason, "end_turn");
  assert.deepEqual(await queued.accepted, { id: queued.id });
  await agent.close();
  // Its own turn stored it as accepted, then placed it in its first progress.
  assert.equal(followUpAccepted(journal.events, queued.id).length, 1);
  assert.equal(placedBy(journal.events, queued.id).length, 1);
  assert.equal(journal.events.filter((event) => event.type === "turn_committed").length, 1);
  assertContiguous(journal.events);
});

const sleepMs = (ms) => new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
const userTexts = (prompt) => prompt.filter((message) => message.role === "user").map(textOf);

test("a turn left open resumes under the tools the new agent has", async () => {
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  const survived = journal.events.slice();
  releaseTool();
  await drained;
  await turn.result;
  await agent.close();

  const changed = { ...lookup, description: "Looks up a key in another store" };
  const other = await createFxEngine(options(targetBackend, eventJournal(survived), { tools: [changed] }));
  requests.length = 0;
  const resumed = other.resume();
  assert.ok(resumed, "the open turn resumes");
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  await other.close();
  assert.ok(JSON.stringify(requests[0]).includes("Resuming from unexpected session interruption."));
});

test("a journal from a newer libfx is refused", async () => {
  const future = eventJournal([{ v: 9, seq: 1, turn: 1, type: "turn_progress", data: {} }]);
  const newer = (error) => error instanceof FxJournalVersionError && error.code === "FX_JOURNAL_VERSION";
  await assert.rejects(createFxEngine(options(sourceBackend, future)), newer);
  const record = (format) => ({
    async load() { return { journal: [{ cursor: "1", data: new TextEncoder().encode(JSON.stringify({ format, events: [] })) }] }; },
    async append() { throw new Error("not reached"); },
  });
  await assert.rejects(createFxEngine(options(sourceBackend, undefined, { persistence: record("libfx-journal-v2") })), newer);
  await assert.rejects(
    createFxEngine(options(sourceBackend, undefined, { persistence: record("something-else") })),
    (error) => error.code === "FX_JOURNAL_INVALID",
  );
});

test("a checkpoint from a newer libfx is refused with the journal's typed error", async () => {
  const source = await createFxEngine(options(sourceBackend));
  const turn = source.prompt("hello");
  for await (const _ of turn) {}
  await turn.result;
  const saved = await source.checkpoint();
  await source.close();
  const future = saved.slice();
  // The checkpoint's version, after its four-byte magic, as a newer fx writes.
  new DataView(future.buffer, future.byteOffset).setUint16(4, 0x7fff, true);
  await assert.rejects(
    createFxEngine(options(targetBackend, undefined, { checkpoint: future })),
    (error) => error instanceof FxJournalVersionError && error.code === "FX_JOURNAL_VERSION",
  );
  // The checkpoint as written still restores.
  const restored = await createFxEngine(options(targetBackend, undefined, { checkpoint: saved }));
  await restored.close();
});

// Written by the first libfx with journals (format v1): a journal whose last
// turn stopped while its tool ran, holding a steer and a follow-up. Later
// releases must keep resuming it; a new format adds a fixture beside this one.
const fixture = JSON.parse(await readFile(resolve(scriptDir, "fixtures/libfx-journal-v1.json"), "utf8"));

test("a v1 journal from the first journaled libfx still resumes", async () => {
  assert.equal(fixture.format, "libfx-journal-v1");
  const plain = await createFxEngine(options(targetBackend, eventJournal(fixture.plain.events)));
  requests.length = 0;
  const resumed = plain.resume();
  assert.ok(resumed, "the open turn resumes");
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  assert.ok(userTexts(requests[0]).includes("remember plums"));
  assert.ok(JSON.stringify(requests).includes("answer in one word"), "the held steer reached the model");
  const followUp = plain.resume();
  assert.ok(followUp, "the held follow-up runs next");
  for await (const _ of followUp) {}
  await followUp.result;
  assert.equal(lastUserText(requests.at(-1)), "then summarize");
  assert.equal(plain.resume(), null);
  await plain.close();
});

// No published libfx wrote journals before this one; the sessions the
// previous release saved are checkpoints. This one was taken by published
// libfx 0.0.11 after a plain turn and a tool turn.
const previousCheckpoint = JSON.parse(await readFile(resolve(scriptDir, "fixtures/libfx-0.0.11-checkpoint.json"), "utf8"));

test("a checkpoint saved by the previous published libfx restores in this one", async () => {
  assert.equal(previousCheckpoint.libfx, "0.0.11");
  const checkpoint = new Uint8Array(Buffer.from(previousCheckpoint.checkpoint, "base64"));
  const agent = await createFxEngine(options(targetBackend, undefined, { checkpoint }));
  requests.length = 0;
  await run(agent, "what did I say");
  await agent.close();
  const users = userTexts(requests[0]);
  for (const text of ["remember plums", "use the tool", "what did I say"]) assert.ok(users.includes(text), `${text} is in the history`);
  assert.ok(JSON.stringify(toolResults(requests[0])).includes("value of alpha is beta"), "the tool result survived");
});

test("each progress event names the model its request goes to", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "use the tool");
  await agent.close();
  const progress = journal.events.filter((event) => event.type === "turn_progress");
  assert.ok(progress.length >= 2);
  for (const event of progress) assert.equal(event.model, "journal/model", `event ${event.seq}`);
});

test("a turn handed off mid-tool stays open for the next agent", async () => {
  const journal = eventJournal();
  const { agent, turn, drained, releaseTool } = await steeredTurn(journal);
  turn.cancel({ reason: "handoff" });
  releaseTool();
  await drained;
  await turn.result;
  assert.throws(() => agent.prompt("again"), /handed its session off/);
  assert.throws(() => agent.resume(), /handed its session off/);
  await assert.rejects(agent.followUp("later"), /handed its session off/);
  await agent.close();
  const ends = journal.events.filter((event) => event.type === "turn_committed" || event.type === "turn_progress_cleared");
  assert.deepEqual(ends, [], "nothing ended the handed-off turn");

  const next = await createFxEngine(options(targetBackend, eventJournal(journal.events)));
  requests.length = 0;
  const resumed = next.resume();
  assert.ok(resumed, "the next agent resumes the turn");
  for await (const _ of resumed) {}
  assert.equal((await resumed.result).stopReason, "end_turn");
  await next.close();
  assert.ok(JSON.stringify(requests[0]).includes("Resuming from unexpected session interruption"));
});

test("a handoff needs persistence and takes no other reason", async () => {
  const plain = await createFxEngine(options(sourceBackend));
  const turn = plain.prompt("hello");
  assert.throws(() => turn.cancel({ reason: "handoff" }), /needs persistence/);
  assert.throws(() => turn.cancel({ reason: "later" }), /reason must be "handoff"/);
  for await (const _ of turn) {}
  await turn.result;
  await plain.close();
});

test("a long tool turn stores each step once in its progress, and a crash late in it restores", async () => {
  const journal = eventJournal();
  const tools = [lookup, bulky];
  const source = await createFxEngine(options(sourceBackend, journal, { tools }));
  const { text } = await run(source, "gather everything");
  assert.equal(text, "gathered");
  await source.close();
  // The process died just before the commit, with every step stored.
  const crashed = journal.events.slice(0, journal.events.findLastIndex((event) => event.type === "turn_progress") + 1);
  const bytesOf = (events) => new TextEncoder().encode(JSON.stringify(events)).byteLength;
  // Each step's large result is stored twice: as the call finished, and in
  // the progress after it. A progress that held the whole turn would store
  // it once per later step too, past 15 MB here.
  const stepBytes = bulkySteps * 60_000;
  assert.ok(bytesOf(crashed) < 2.5 * stepBytes, `the turn's events hold ${bytesOf(crashed)} bytes for ${stepBytes} bytes of results`);
  const progress = crashed.filter((event) => event.type === "turn_progress");
  assert.ok(bytesOf(progress) < 1.5 * stepBytes, `its progress holds ${bytesOf(progress)} bytes`);

  const target = await createFxEngine(options(targetBackend, eventJournal(crashed), { tools }));
  const turn = target.resume();
  assert.ok(turn, "the crashed turn is open");
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(toolResults(requests.at(-1)).length, bulkySteps, "the resumed request carries every step");
  await target.close();
});

test("a turn that fails ends in the journal and is not resumed", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal));
    const failed = await run(agent, "fail please");
    assert.notEqual(failed.result.stopReason, "end_turn");
    await agent.close();
    assert.equal(journal.events.at(-1).type, "turn_progress_cleared", journal.events.map((event) => event.type).join(","));

    const next = await createFxEngine(options(backend, eventJournal(journal.events)));
    assert.equal(next.resume(), null, "a failed turn is not a crashed one");
    assert.equal((await run(next, "hello")).text, "answer to hello");
    await next.close();
  }
});

test("a follow-up cancelled as its turn starts never runs again", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal));
    await run(agent, "one");
    // On an idle agent the follow-up starts at once; the cancel lands before
    // its first model request.
    const queued = agent.followUp("cancel me");
    const cancelled = await queued;
    cancelled.cancel();
    for await (const _ of cancelled) {}
    await cancelled.result;
    await agent.close();

    const reopened = await createFxEngine(options(backend, eventJournal(journal.events)));
    assert.equal(reopened.resume(), null, "the cancelled follow-up is not run again");
    await reopened.close();
  }
});

test("a cancel during a slow journal's barrier ends the turn as the agent does", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const stored = eventJournal();
    let previous = Promise.resolve();
    // Each append lands 300 ms after the one before it.
    const journal = {
      load: () => stored.load(),
      append(batch) {
        previous = previous.then(() => sleepMs(300)).then(() => stored.append(batch));
        return previous;
      },
    };
    const agent = await createFxEngine(options(backend, journal));
    const turn = agent.prompt("slow start");
    const drained = (async () => { for await (const _ of turn) {} })();
    await sleepMs(100);
    turn.cancel();
    await drained;
    assert.equal((await turn.result).stopReason, "cancelled");
    requests.length = 0;
    await run(agent, "next");
    const live = userTexts(requests.at(-1)).includes("slow start");
    await agent.close();
    const committed = stored.events.some((event) => event.type === "turn_committed" && event.data.user?.text === "slow start");
    const types = `${backend}: ${stored.events.map((event) => event.type).join(",")}`;
    assert.equal(committed, live, `the journal keeps the cancelled turn exactly when the agent does; ${types}`);
    // The native core waits for that barrier, so the cancel lands there; the
    // turn ends as interrupted, as a cancel anywhere else in a step does.
    if (backend === "native") assert.ok(committed, types);

    const reopened = await createFxEngine(options(backend, eventJournal(stored.events)));
    assert.equal(reopened.resume(), null, "a cancelled turn is not resumed");
    requests.length = 0;
    await run(reopened, "again");
    await reopened.close();
    assert.equal(userTexts(requests.at(-1)).includes("slow start"), live, "the restored history matches the live one");
  }
});

test("a resumed turn cancelled during a slow journal's barrier is committed once", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal));
    await run(agent, "use the tool");
    await agent.close();
    // The crash: after the progress that holds the tool's result.
    const crashed = journal.events.slice(0, journal.events.findLastIndex((event) => event.type === "turn_progress") + 1);
    const stored = eventJournal(crashed);
    let previous = Promise.resolve();
    const slow = {
      load: () => stored.load(),
      append(batch) {
        previous = previous.then(() => sleepMs(300)).then(() => stored.append(batch));
        return previous;
      },
    };
    const reopened = await createFxEngine(options(backend, slow));
    const turn = reopened.resume();
    assert.ok(turn);
    const drained = (async () => { for await (const _ of turn) {} })();
    await sleepMs(100);
    turn.cancel();
    await drained;
    await turn.result;
    requests.length = 0;
    await run(reopened, "next");
    await reopened.close();
    const commits = stored.events.filter((event) => event.type === "turn_committed" && event.data.user?.text === "use the tool");
    assert.equal(commits.length, 1, `${backend}: ${stored.events.map((event) => event.type).join(",")}`);
    assert.equal(userTexts(requests.at(-1)).filter((text) => text === "use the tool").length, 1);
  }
});

test("a turn cancelled after a tool step keeps its id, so retrying its prompt does not run it again", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal));
    hold.armed = true;
    const turn = agent.prompt("use the tool, then hold", { turnId: "turn-cancelled-after-tool" });
    const drained = (async () => { for await (const _ of turn) {} })();
    // The tool step is done and the next model request is open.
    for (let waited = 0; hold.responses.length === 0 && waited < 5_000; waited += 10) await sleepMs(10);
    assert.equal(hold.responses.length, 1, `${backend}: the request after the tool step never arrived`);
    turn.cancel();
    await drained;
    assert.equal((await turn.result).stopReason, "cancelled");
    for (const response of hold.responses.splice(0)) response.destroy();
    // Retried on the same agent, as on a new one below, the cancelled turn
    // does not run again; the web core answers its cancel with an error.
    const sentBefore = requests.length;
    const again = agent.prompt("use the tool, then hold", { turnId: "turn-cancelled-after-tool" });
    for await (const _ of again) {}
    await again.result;
    assert.equal(requests.length - sentBefore, 0, `${backend}: the same agent ran the cancelled turn again`);
    await agent.close();
    const types = `${backend}: ${journal.events.map((event) => event.type).join(",")}`;
    assert.equal(journal.events.filter((event) => event.type === "turn_committed").length, 1, types);

    // A host retrying the cancelled prompt with its id gets the ended turn
    // back, and the model is not asked again.
    const reopened = await createFxEngine(options(backend, eventJournal(journal.events)));
    assert.equal(reopened.resume(), null, `a cancelled turn is not resumed; ${types}`);
    requests.length = 0;
    const retried = reopened.prompt("use the tool, then hold", { turnId: "turn-cancelled-after-tool" });
    for await (const _ of retried) {}
    await retried.result;
    await reopened.close();
    assert.equal(requests.length, 0, `the retried prompt ran again; ${types}`);
  }
});

// Cancels "use the tool, then hold" on `backend` while its model request
// after the tool step is open, with a store that holds the first record
// carrying the cancel, its mark (`turn_cancelling`) or the turn's end, until
// the core has answered the prompt: fx itself never waits for the mark, so
// the turn's result must wait for it through the engine's ordered appends.
// Returns the turn's result, whether that record was stored when the result
// came, and the events.
const endsTurn = (event) => event.type === "turn_committed" || event.type === "turn_progress_cleared";
async function cancelWhileHeld(backend) {
  const journal = eventJournal();
  const base = persisted(journal);
  let release;
  const released = new Promise((resolveRelease) => { release = resolveRelease; });
  let held = false;
  let cancelStored = false;
  const persistence = {
    load: base.load,
    async append(batch) {
      if (held || !decodeRecord(batch.data).some((event) => event.type === "turn_cancelling" || endsTurn(event))) return base.append(batch);
      held = true;
      await released;
      const cursor = await base.append(batch);
      cancelStored = true;
      return cursor;
    },
  };
  // The core's answer to the prompt, a stop reason or the web core's error
  // for a cancelled request, ends the hold once the work that answer starts
  // has run, so a result that did not wait for the store would come first.
  const onEvent = (event) => {
    if (event.type !== "acp.receive") return;
    if (typeof event.message?.result?.stopReason === "string" || event.message?.error?.message === "Cancelled") setImmediate(release);
  };
  const agent = await createFxEngine(options(backend, undefined, { persistence, onEvent }));
  hold.armed = true;
  const requestHeld = new Promise((resolveHeld) => { hold.onHeld = resolveHeld; });
  const turn = agent.prompt("use the tool, then hold");
  const drained = (async () => { for await (const _ of turn) {} })();
  // The tool step is done and the next model request is open.
  await requestHeld;
  hold.onHeld = null;
  turn.cancel();
  const result = await turn.result.then((value) => ({ value, cancelStored }));
  await drained;
  release();
  for (const response of hold.responses.splice(0)) response.destroy();
  await agent.close();
  return { result: result.value, cancelStoredAtResult: result.cancelStored, events: journal.events };
}

// `tests/tla/sdk/CancelMark.tla` `HearCancel`, `Store` and `SayCancelled`,
// whose rule `SaidAfterMark` this checks against the engine. On the native
// core, `turn.cancel()` aborts only the host's own fetch and leaves the
// core's side of the turn's open request to the core: the core takes the
// cancel on its reader, marks the turn, and only then ends the request, so
// the mark goes ahead of the end whenever the cancel arrives (`CancelEnd`,
// and the test of a late cancel below). The web core reads no ACP message
// while a prompt runs: there the host's cancel closes steering and aborts the
// open request in one step, and the core takes the failed read with steering
// closed as the cancel, so it marks the turn before it ends it
// (`HearAtAbortedRead`).
test("a turn's result says cancelled only once its cancel is stored, ahead of its end, on both cores", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const { result, cancelStoredAtResult, events } = await cancelWhileHeld(backend);
    const committed = events.filter((event) => event.type === "turn_committed").at(-1);
    const types = `${backend}: ${events.map((event) => event.type).join(",")}; end ${JSON.stringify(committed?.data).slice(0, 200)}`;
    assert.equal(result.stopReason, "cancelled", types);
    assert.equal(cancelStoredAtResult, true, `the result said cancelled before the cancel was stored; ${types}`);
    const mark = events.findIndex((event) => event.type === "turn_cancelling");
    const end = events.findIndex(endsTurn);
    assert.ok(mark >= 0 && end > mark, `the cancel is stored, and before the turn's end; ${types}`);
    assert.equal(events[mark].v, 6, types);
    assert.equal(committed?.data?.kind, "interrupted", types);
    assert.equal(committed?.data?.terminal_reason, "cancelled", types);
    // The ended turn is not resumed.
    const reopened = await createFxEngine(options(targetBackend, eventJournal(events)));
    assert.equal(reopened.resume(), null, types);
    await reopened.close();
  }
});

// `tests/tla/sdk/CancelMark.tla` `Resume`: planted bug resume_ignores_mark.
test("a process that dies after a turn's cancel never continues the turn: resume() ends it cancelled with no model request", async () => {
  // The native core stores the mark ahead of the end (previous test).
  const { events } = await cancelWhileHeld("native");
  // The process died before the turn's end was stored.
  const crashed = eventJournal(events.slice(0, events.findIndex(endsTurn)));
  const types = crashed.events.map((event) => event.type).join(",");
  const resumed = await createFxEngine(options(targetBackend, crashed));
  const before = requests.length;
  const asked = [];
  const turn = resumed.resume({ onAmbiguous: (call) => { asked.push(call.name); return "rerun"; } });
  assert.ok(turn, `the open turn is there to end; ${types}`);
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "cancelled", types);
  assert.equal(requests.length - before, 0, `a cancelled turn sends no model request; ${types}`);
  assert.deepEqual(asked, [], "a cancelled turn runs no call again, so the host is asked about none");
  // Its end is stored as cancelled, and the session goes on.
  const committed = crashed.events.filter((event) => event.type === "turn_committed").at(-1);
  assert.equal(committed?.data?.kind, "interrupted", JSON.stringify(committed).slice(0, 300));
  assert.equal(committed?.data?.terminal_reason, "cancelled", JSON.stringify(committed).slice(0, 300));
  assert.equal(resumed.resume(), null);
  assert.equal((await run(resumed, "after the cancel")).result.stopReason, "end_turn");
  await resumed.close();
  assertContiguous(crashed.events);
});

// `tests/tla/sdk/CancelMark.tla` `HostCancel`, `HearCancel` and `CancelEnd`:
// planted bug AbortFirst. On the native core, the addon holds the turn's
// `session/cancel` on its way to the core. When the core's side of the open
// request is still open after `cancel()`, the cancel goes on at once: the
// core marks the turn, and only then ends the request, so the turn ends
// cancelled. A host that ended the core's side as it cancelled lets the
// failed request end the turn on its own, as a finished turn with no mark;
// the cancel reaches the core only after that and finds no turn to mark. On
// the web core, the host's cancel aborts the request, and the core takes the
// failed read with steering closed as the cancel (`HearAtAbortedRead`,
// planted bug WebReadEndsFinished).
async function cancelWithRequestOpen(backend) {
  const nativeModule = createRequire(import.meta.url)(addon);
  let holding = true;
  let heldCancel = null;
  let open = null;
  const nativeAddon = {
    ...nativeModule,
    takeCoreFetch(core) {
      const fetchRequest = nativeModule.takeCoreFetch(core);
      if (fetchRequest) open = { core, handle: JSON.parse(fetchRequest.request.toString("utf8")).handle };
      return fetchRequest;
    },
    writeCore(core, data) {
      if (holding && data.includes('"method":"session/cancel"')) {
        heldCancel = () => nativeModule.writeCore(core, data);
        return undefined;
      }
      return nativeModule.writeCore(core, data);
    },
  };
  let sawAnswer;
  const answered = new Promise((resolveAnswer) => { sawAnswer = resolveAnswer; });
  // The core's answer to the prompt: a stop reason, or the error of a request
  // that failed.
  const onEvent = (event) => {
    if (event.type !== "acp.receive" || event.message?.id === undefined) return;
    if (typeof event.message.result?.stopReason === "string" || event.message.error !== undefined) sawAnswer();
  };
  const journal = eventJournal();
  const native = backend === "native";
  const agent = await createFxEngine(options(backend, journal, { onEvent, ...(native ? { nativeAddon } : {}) }));
  hold.armed = true;
  const requestHeld = new Promise((resolveHeld) => { hold.onHeld = resolveHeld; });
  const turn = agent.prompt("use the tool, then hold");
  const drained = (async () => { for await (const _ of turn) {} })();
  // The tool step is done and the next model request is open.
  await requestHeld;
  hold.onHeld = null;
  turn.cancel();
  holding = false;
  let coreSideOpen = null;
  if (native) {
    assert.equal(typeof heldCancel, "function", "the addon held the cancel");
    coreSideOpen = nativeModule.coreFetchDisposition(open.core, open.handle) === 1;
    if (!coreSideOpen) await answered;
    heldCancel();
  }
  const result = await turn.result;
  await drained;
  for (const response of hold.responses.splice(0)) response.destroy();
  await agent.close();
  const events = journal.events;
  const committed = events.filter((event) => event.type === "turn_committed").at(-1);
  const side = native ? `the core's side ${coreSideOpen ? "stayed open" : "ended"} at cancel()` : backend;
  const types = `${side}: ${events.map((event) => event.type).join(",")}; end ${JSON.stringify(committed?.data).slice(0, 200)}`;
  assert.equal(result.stopReason, "cancelled", types);
  const mark = events.findIndex((event) => event.type === "turn_cancelling");
  const end = events.findIndex(endsTurn);
  assert.ok(mark >= 0 && end > mark, `the mark is stored ahead of the turn's end; ${types}`);
  assert.equal(committed?.data?.kind, "interrupted", types);
  assert.equal(committed?.data?.terminal_reason, "cancelled", types);
  if (native) assert.equal(coreSideOpen, true, `cancel() left the core's side of the request to the core; ${types}`);
  // The ended turn is not resumed.
  const reopened = await createFxEngine(options(targetBackend, eventJournal(events)));
  assert.equal(reopened.resume(), null, types);
  await reopened.close();
  // A process that died before the turn's end was stored never continues it.
  const crashed = eventJournal(events.slice(0, end));
  const resumed = await createFxEngine(options(targetBackend, crashed));
  const before = requests.length;
  const again = resumed.resume();
  assert.ok(again, `the open turn is there to end; ${types}`);
  for await (const _ of again) {}
  assert.equal((await again.result).stopReason, "cancelled", types);
  assert.equal(requests.length - before, 0, `a cancelled turn sends no model request; ${types}`);
  await resumed.close();
}

test("a cancel while the turn's model request is open ends it cancelled, with its mark ahead of its end, on both cores, even one the native core takes late", async () => {
  for (const backend of [sourceBackend, targetBackend]) await cancelWithRequestOpen(backend);
});

// `tests/tla/sdk/CancelMark.tla` `HearAtAbortedRead` hears only the host's
// cancel, which closes the turn's steering. A read that fails while steering
// stays open is no cancel: here the host's own fetch ends the model's reply
// with an AbortError, as an app's fetch wrapper can, and a network fault
// fails a request once, or every time. Each turn ends as it did before the
// web core heard a cancel at a failed read, and none has a cancel mark.
async function turnWithFailingFetch(backend, failure) {
  const prompt = `the host fetch fails: ${failure}`;
  let posts = 0;
  const failingFetch = async (input, init = {}) => {
    const body = typeof init.body === "string" ? init.body : init.body ? new TextDecoder().decode(init.body) : "";
    if (String(init.method ?? "GET").toUpperCase() !== "POST" || !body.includes(prompt)) return loopbackFetch(input, init);
    posts += 1;
    if (failure === "network" || (failure === "network once" && posts === 1)) throw new TypeError("network down for the test");
    if (failure !== "aborted read") return loopbackFetch(input, init);
    // One frame of the reply, then the host's AbortError.
    let pulls = 0;
    const reply = new ReadableStream({
      pull(controller) {
        pulls += 1;
        if (pulls === 1) controller.enqueue(new TextEncoder().encode(`data: ${JSON.stringify({ type: "text-delta", id: "reply", delta: "PART" })}\n\n`));
        else controller.error(new DOMException("the host's fetch stopped the read", "AbortError"));
      },
    });
    return new Response(reply, { status: 200, headers: { "content-type": "text/event-stream" } });
  };
  const journal = eventJournal();
  const agent = await createFxEngine(options(backend, journal, { fetch: failingFetch }));
  const turn = agent.prompt(prompt);
  const drained = (async () => { try { for await (const _ of turn) {} } catch {} })();
  const outcome = await turn.result.then((value) => ({ value }), (error) => ({ error }));
  await drained;
  await agent.close();
  const events = journal.events;
  const committed = events.filter((event) => event.type === "turn_committed").at(-1);
  const label = `${backend}, ${failure}: ${outcome.error ? `rejected ${outcome.error.message}` : `resolved ${JSON.stringify(outcome.value)}`}; ${posts} requests; ${events.map((event) => event.type).join(",")}; end ${JSON.stringify(committed?.data && { kind: committed.data.kind, terminal_reason: committed.data.terminal_reason })}`;
  assert.ok(!events.some((event) => event.type === "turn_cancelling"), `no cancel mark; ${label}`);
  return { outcome, posts, events, committed, label };
}

test("a model read the host's own fetch aborts while steering is open, or a network fault, ends as before, with no cancel mark", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const aborted = await turnWithFailingFetch(backend, "aborted read");
    assert.ok(aborted.outcome.error, `the turn fails, it is not cancelled; ${aborted.label}`);
    assert.equal(aborted.committed?.data?.kind, "interrupted", aborted.label);
    assert.equal(aborted.committed?.data?.terminal_reason, "failed", aborted.label);

    const once = await turnWithFailingFetch(backend, "network once");
    assert.equal(once.outcome.value?.stopReason, "end_turn", `the request is sent again and the turn ends; ${once.label}`);
    assert.equal(once.posts, 2, once.label);

    const always = await turnWithFailingFetch(backend, "network");
    assert.match(String(always.outcome.error?.message), /HostStreamFailed/, `the turn fails with the network fault; ${always.label}`);
    assert.equal(always.events.at(-1)?.type, "turn_progress_cleared", always.label);
  }
});

// A new prompt after the crash, instead of a resume, ends the marked turn as
// cancelled too, and runs only itself.
test("a new prompt after a turn's cancel and a crash ends that turn as cancelled", async () => {
  const { events } = await cancelWhileHeld("native");
  const crashed = eventJournal(events.slice(0, events.findIndex(endsTurn)));
  const reopened = await createFxEngine(options(targetBackend, crashed));
  const before = requests.length;
  assert.equal((await run(reopened, "something new")).result.stopReason, "end_turn");
  await reopened.close();
  assert.equal(requests.length - before, 1, "only the new prompt asked the model");
  const ended = crashed.events.find((event) => event.type === "turn_committed");
  assert.equal(ended?.data?.kind, "interrupted", JSON.stringify(ended).slice(0, 300));
  assert.equal(ended?.data?.terminal_reason, "cancelled", JSON.stringify(ended).slice(0, 300));
  assertContiguous(crashed.events);
});

// The web core reads no ACP message while a host tool runs: it learns of the
// cancel when the call comes back cancelled, and stores the mark then, before
// the turn's end, as the native core does as it takes the cancel.
test("a cancel during a host tool call is stored before the turn's end on both cores, and a crash after it never continues the turn", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    let started;
    const toolStarted = new Promise((resolveStarted) => { started = resolveStarted; });
    const slow = {
      ...lookup,
      // Runs until the cancel aborts it.
      execute: (_input, { signal }) => new Promise((resolveTool) => {
        started();
        signal.addEventListener("abort", () => resolveTool("stopped"), { once: true });
      }),
    };
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal, { tools: [slow] }));
    const turn = agent.prompt("use the tool");
    const drained = (async () => { for await (const _ of turn) {} })();
    await toolStarted;
    turn.cancel();
    assert.equal((await turn.result).stopReason, "cancelled");
    await drained;
    await agent.close();
    const types = `${backend}: ${journal.events.map((event) => event.type).join(",")}`;
    const mark = journal.events.findIndex((event) => event.type === "turn_cancelling");
    const end = journal.events.findIndex(endsTurn);
    assert.ok(mark >= 0 && end > mark, `the cancel is stored, and before the turn's end; ${types}`);
    // The process died before the turn's end was stored.
    const crashed = eventJournal(journal.events.slice(0, end));
    const resumed = await createFxEngine(options(backend === "native" ? "wasm" : "native", crashed));
    const before = requests.length;
    const again = resumed.resume();
    for await (const _ of again) {}
    assert.equal((await again.result).stopReason, "cancelled", types);
    assert.equal(requests.length - before, 0, `a cancelled turn sends no model request; ${types}`);
    await resumed.close();
  }
});

// During a retry wait the native core stores the mark as it takes the
// cancel. The web core reads no message there: the first record it sends
// after the cancel is the mark or the turn's end.
test("a cancel during a retry wait is stored before the turn's end, or the end is its first record", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    let waiting;
    const retryWait = new Promise((resolveWait) => { waiting = resolveWait; });
    let cancelSent = false;
    const afterCancel = [];
    // The core says it waits to send the request again.
    const onEvent = (event) => {
      if (event.type !== "acp.receive") return;
      if (event.message?.method === "session/update" && /retry|· in \d+s \(try /i.test(JSON.stringify(event.message.params))) waiting();
      if (cancelSent && event.message?.method === "libfx/journal_append") afterCancel.push(...event.message.params.events.map((sent) => sent.type));
    };
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal, { onEvent }));
    await run(agent, "first");
    hold.busyOnce = true;
    const turn = agent.prompt("retry please");
    const drained = (async () => { for await (const _ of turn) {} })();
    await retryWait;
    cancelSent = true;
    turn.cancel();
    assert.equal((await turn.result).stopReason, "cancelled");
    await drained;
    await agent.close();
    hold.busyOnce = false;
    const types = `${backend}: after the cancel ${afterCancel.join(",")}`;
    const first = afterCancel[0];
    assert.ok(first === "turn_cancelling" || (backend !== "native" && endsTurn({ type: first })), `the cancel's first record is its mark or the turn's end; ${types}`);
    assert.ok(afterCancel.some((type) => endsTurn({ type })), `the turn ended; ${types}`);
  }
});

// A cancel that comes after the core stopped the turn at its yield, before
// the turn's result settled: the engine ends the turn as cancelled first, so
// the result's "cancelled" is true of the journal too. The host cancels as
// the core's answer arrives, the last moment before the result settles.
test("a cancel that comes after the turn yielded ends the turn before the result says cancelled", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const journal = eventJournal();
    let turn;
    let yieldedUsage;
    const onEvent = (event) => {
      if (event.type !== "acp.receive" || event.message?.result?.stopReason !== "yielded") return;
      yieldedUsage = event.message.result.usage;
      turn.cancel();
    };
    // The tool asks the turn to stop at its next safe point.
    const yielding = { ...lookup, execute: async (input) => { void turn.yield(); return lookup.execute(input); } };
    const agent = await createFxEngine(options(backend, journal, { onEvent, tools: [yielding] }));
    turn = agent.prompt("use the tool");
    const drained = (async () => { for await (const _ of turn) {} })();
    const result = await turn.result;
    assert.equal(result.stopReason, "cancelled");
    // The end asks the model nothing, so the turn's usage is that of its
    // steps before the yield.
    assert.ok(yieldedUsage?.inputTokens > 0, `${backend}: the yielded turn reported its usage`);
    assert.deepEqual(result.usage, { inputTokens: yieldedUsage.inputTokens, outputTokens: yieldedUsage.outputTokens }, `${backend}: the cancelled turn keeps its usage`);
    await drained;
    await agent.close();
    const types = `${backend}: ${journal.events.map((event) => event.type).join(",")}`;
    const yielded = journal.events.findIndex((event) => event.type === "turn_yielded");
    const ended = journal.events.findIndex(endsTurn);
    assert.ok(yielded >= 0 && ended > yielded, `the turn's end is stored after its yield; ${types}`);
    assert.equal(journal.events[ended].data?.terminal_reason, "cancelled", types);
    // Nothing is left to continue.
    const reopened = await createFxEngine(options(backend === "native" ? "wasm" : "native", eventJournal(journal.events)));
    assert.equal(reopened.resume(), null, types);
    await reopened.close();
  }
});

// A cancel after the yield whose cancelled resume fails, as when the core
// stops, leaves the turn open in the journal: the result must not say
// cancelled then, or a later start continues a turn fx called cancelled. A
// scripted core answers the prompt as yielded and refuses the resume.
test("a cancel after the turn yielded that fx cannot end says the turn yielded", async () => {
  let handler;
  let exit;
  let turn;
  const prompts = [];
  const runtime = {
    exited: new Promise((resolveExit) => { exit = resolveExit; }),
    setLineHandler(value) { handler = value; },
    write(data) {
      const message = JSON.parse(data);
      const deliver = (value) => queueMicrotask(() => handler(value));
      if (message.method === "initialize") deliver({ id: message.id, result: {} });
      if (message.method === "libfx/new") deliver({ id: message.id, result: { sessionId: "session" } });
      if (message.method === "libfx/journal_open") deliver({ id: message.id, result: { turns: 0, resumable: false } });
      if (message.method === "session/prompt") {
        prompts.push(message.params?._meta?.fx ?? {});
        if (message.params?._meta?.fx?.cancelled) deliver({ id: message.id, error: { code: -32603, message: "the core stopped" } });
        else deliver({ id: message.id, result: { stopReason: "yielded" } });
      }
    },
    abortHostEffects() {},
    closeStdin() { exit(0); },
  };
  const onEvent = (event) => {
    if (event.type === "acp.receive" && event.message?.result?.stopReason === "yielded") turn.cancel();
  };
  const agent = await createScriptedEngine({ apiKey: "scripted", runtimeFactory: () => runtime, persistence: createMemoryPersistence(), onEvent });
  turn = agent.prompt("work until the yield");
  const result = await turn.result;
  assert.equal(prompts.filter((fx) => fx.cancelled).length, 1, "fx tried to end the turn as cancelled");
  assert.equal(result.stopReason, "yielded", "the turn fx could not end does not read as cancelled");
  await agent.close();
});

// A cancel while the engine still reads a prompt's image comes before the
// prompt reaches the core: nothing of the turn is on record, so nothing can
// continue it.
test("a cancel while a prompt's image is read leaves nothing on record to continue", async () => {
  for (const backend of [sourceBackend, targetBackend]) {
    const journal = eventJournal();
    const agent = await createFxEngine(options(backend, journal, visionCatalog));
    await run(agent, "first");
    const stored = journal.events.length;
    let finishRead;
    class SlowBlob extends Blob {
      arrayBuffer() { return new Promise((resolveRead) => { finishRead = resolveRead; }); }
    }
    const before = requests.length;
    const turn = agent.prompt([{ type: "text", text: "look" }, { type: "image", data: new SlowBlob([Buffer.from(pngData, "base64")], { type: "image/png" }) }]);
    await Promise.resolve();
    turn.cancel();
    assert.equal((await turn.result).stopReason, "cancelled");
    finishRead(Buffer.from(pngData, "base64"));
    await agent.close();
    assert.equal(requests.length - before, 0, `${backend}: the cancelled prompt asked the model nothing`);
    assert.equal(journal.events.length, stored, `${backend}: the cancelled prompt wrote nothing`);
    const reopened = await createFxEngine(options(backend, eventJournal(journal.events), visionCatalog));
    assert.equal(reopened.resume(), null);
    await reopened.close();
  }
});

// `tests/tla/sdk/CancelMark.tla` `Resume` with the host's cancel: planted bug
// resume_then_cancel, which a durable session's worker does with
// `harness.resume({ cancelled: true })` (`test-durable-core.mjs`).
test("a resume of a turn whose cancel only the host holds ends it cancelled with no model request", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashed = eventJournal(crashDuringRequest(journal.events));
  const resumed = await createFxEngine(options(targetBackend, crashed));
  const before = requests.length;
  const turn = resumed.resume({ [Symbol.for("libfx.resumeCancelled")]: true });
  assert.ok(turn);
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "cancelled");
  assert.equal(requests.length - before, 0, "the cancelled resume sends no model request");
  assert.equal(resumed.resume(), null);
  await resumed.close();
  assert.equal(crashed.events.some((event) => event.type === "turn_resumed"), false, "nothing was resumed");
  assertContiguous(crashed.events);
});

// The same turn cut off during a call: a cancelled turn runs no call again,
// so it asks `onAmbiguous` about none and shows none ended, as when the
// journal holds the cancel (`sdk/README.md`).
test("a resume of a turn whose cancel only the host holds asks about no running call and shows none ended", async () => {
  const seen = [];
  const send = { ...lookup, execute: async (input, { executionId: callId }) => { seen.push(callId); return lookup.execute(input); } };
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [send] }));
  await run(agent, "use the tool");
  await agent.close();
  const intent = journal.events.findIndex((event) => event.type === "tool_intent");
  const crashed = eventJournal(journal.events.slice(0, intent + 1));
  const resumed = await createFxEngine(options(targetBackend, crashed, { tools: [send] }));
  const before = requests.length;
  const asked = [];
  const turn = resumed.resume({ [Symbol.for("libfx.resumeCancelled")]: true, onAmbiguous: (call) => { asked.push(call.name); return "rerun"; } });
  const events = [];
  for await (const event of turn) events.push(event);
  assert.equal((await turn.result).stopReason, "cancelled");
  await resumed.close();
  assert.deepEqual(asked, [], "the host is asked about no call");
  assert.deepEqual(events.filter((event) => event.type === "tool_end"), [], "the turn shows no call ended");
  assert.deepEqual(seen, ["call-1"], "the call ran only before the crash");
  assert.equal(requests.length - before, 0, "the cancelled resume sends no model request");
  const committed = crashed.events.filter((event) => event.type === "turn_committed").at(-1);
  assert.equal(committed?.data?.terminal_reason, "cancelled", JSON.stringify(committed).slice(0, 300));
  assertContiguous(crashed.events);
});

// A steer sent to a cancelled resume as it starts: the native core can accept
// it while the turn ends, and the end hands it back as withdrawn before its
// commit, as every turn's end does with the steers it never placed, so the
// host can run it next. The steer races the end, so several trials make the
// order where the core accepts it show. The web core takes a steer only at a
// boundary, which a cancelled resume never reaches.
test("a steer a cancelled resume accepted is withdrawn before the turn's end on the native core", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options("native", journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashedEvents = crashDuringRequest(journal.events);
  let accepted = 0;
  for (let trial = 0; trial < 5; trial += 1) {
    const crashed = eventJournal(crashedEvents);
    const resumed = await createFxEngine(options("native", crashed));
    const turn = resumed.resume({ [Symbol.for("libfx.resumeCancelled")]: true });
    const id = `steer-${trial}`;
    const steered = turn.steer("and pears", id).then(() => "accepted", () => "refused");
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "cancelled");
    await steered;
    await resumed.close();
    const added = crashed.events.slice(crashedEvents.length);
    const types = `trial ${trial}: ${added.map((event) => event.type).join(",")}`;
    const end = added.findIndex((event) => event.type === "turn_committed");
    const acceptedAt = added.findIndex((event) => event.type === "input_accepted" && event.data.id === id);
    const withdrawnAt = added.findIndex((event) => event.type === "input_withdrawn" && event.data.id === id);
    assert.ok(end >= 0, types);
    if (acceptedAt >= 0) accepted += 1;
    assert.ok(acceptedAt < 0 || (acceptedAt < withdrawnAt && withdrawnAt < end), `an accepted steer goes back before the turn's end; ${types}`);
    assertContiguous(crashed.events);
  }
  assert.ok(accepted > 0, "the core accepted the steer in no trial, so the test proved nothing");
});

const pngData = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";

test("an image prompt after a crashed image turn gets the next image id", async () => {
  const vision = { modelCatalog: [{ id: "journal/model", type: "language", tags: ["tool-use", "vision", "file-input"] }] };
  const image = { type: "image", data: pngData, mimeType: "image/png" };
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, vision));
  await run(agent, [{ type: "text", text: "look at this" }, image]);
  await agent.close();
  // The crash: the turn's first progress is stored, its commit is not.
  const firstProgress = journal.events.findIndex((event) => event.type === "turn_progress");
  const reopened = await createFxEngine(options(targetBackend, eventJournal(journal.events.slice(0, firstProgress + 1)), vision));
  requests.length = 0;
  const { result } = await run(reopened, [{ type: "text", text: "and this" }, image]);
  await reopened.close();
  assert.equal(result.stopReason, "end_turn");
  assert.match(lastUserText(requests.at(-1)), /\[Image #2\]$/);
});

// Images for the image store's tests: a PNG header, then filler that differs
// per salt, so each image has its own name.
const visionCatalog = { modelCatalog: [{ id: "journal/model", type: "language", tags: ["tool-use", "vision", "file-input"] }] };
const pngOf = (size, salt) => {
  const bytes = new Uint8Array(size);
  bytes.set(Buffer.from(pngData, "base64"));
  for (let index = 67; index < size; index += 1) bytes[index] = (index * 31 + salt) & 255;
  return bytes;
};
const base64Of = (bytes) => Buffer.from(bytes).toString("base64");
const imageBlock = (bytes) => ({ type: "image", data: bytes, mimeType: "image/png" });
const nameOf = async (bytes) => Buffer.from(await crypto.subtle.digest("SHA-256", bytes)).toString("hex");
// Whether saved bytes hold any of an image, raw or as base64.
const holdsImage = (data, bytes) => Buffer.from(data).includes(Buffer.from(bytes.subarray(200, 264))) ||
  Buffer.from(data).includes(Buffer.from(base64Of(bytes).slice(400, 480)));
const savedData = (store) => [...store.records.map((record) => record.data), ...(store.checkpoint ? [store.checkpoint.data] : [])];
const requestImages = (prompt) => prompt
  .flatMap((message) => Array.isArray(message.content) ? message.content : [])
  .filter((part) => part.type === "file")
  .map((part) => part.data?.data ?? part.data);
// libfx's own key for a persistence's image store, which durable sessions
// give the engines they run.
const persistenceImages = Symbol.for("libfx.persistenceImages");
// `persistence` with an image store that keeps each image once, by name, in
// `images`, as a durable session gives its engines.
const withImageStore = (persistence, images = new Map()) => Object.assign(persistence, {
  images,
  [persistenceImages]: {
    put: async (name, bytes) => { if (!images.has(name)) images.set(name, bytes.slice()); },
    get: async (name) => images.get(name)?.slice(),
  },
});
const createImagePersistence = () => withImageStore(createMemoryPersistence());

test("a store keeps each prompt image once, and records and checkpoints only name it", async () => {
  const store = createImagePersistence();
  const first = pngOf(300_000, 1);
  const second = pngOf(200_000, 2);
  const source = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: store, checkpointAfterBytes: 0 }));
  await run(source, [{ type: "text", text: "one" }, imageBlock(first)]);
  await run(source, [{ type: "text", text: "two" }, imageBlock(second), imageBlock(first)]);
  // A turn without images: its events name none.
  await run(source, "no image here");
  await source.close();
  assert.equal(store.images.size, 2);
  assert.deepEqual([...store.images.keys()].sort(), [await nameOf(first), await nameOf(second)].sort());
  assert.ok(store.checkpoint, "a checkpoint was saved");
  for (const data of savedData(store)) {
    assert.ok(!holdsImage(data, first) && !holdsImage(data, second), "saved data holds no image bytes");
  }
  // Events that name an image are version 3. A progress that extends another
  // (`base`) is version 2 and leaves out the user's turn, so it names none;
  // every other event stays version 1.
  const versions = storedEvents(store).map((event) => [JSON.stringify(event).includes("inline_ref"), event.v, event.base !== undefined || event.type === "tool_result"]);
  assert.ok(versions.some(([named]) => named), "some events name images");
  for (const [named, version, delta] of versions) {
    assert.ok(!(named && delta), "a delta names no image");
    assert.equal(version, named ? 3 : delta ? 2 : 1);
  }
  assert.ok(versions.some(([named]) => !named), "the text-only turn's events name none");

  const target = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: store }));
  requests.length = 0;
  const { result } = await run(target, "four");
  await target.close();
  assert.equal(result.stopReason, "end_turn");
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(first), base64Of(second), base64Of(first)]);
});

test("a session whose store lost an image is refused, naming it", async () => {
  const store = createImagePersistence();
  const kept = pngOf(50_000, 4);
  const lost = pngOf(60_000, 5);
  const source = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: store, checkpointAfterBytes: 0 }));
  await run(source, [{ type: "text", text: "one" }, imageBlock(kept), imageBlock(lost)]);
  await source.close();
  const name = await nameOf(lost);
  store.images.delete(name);
  await assert.rejects(
    createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: store })),
    (error) => error.code === "FX_JOURNAL_IMAGE_MISSING" && error.image === name && error.message.includes(name),
  );
});

test("a persistence without an image store keeps writing images inline", async () => {
  const image = pngOf(20_000, 6);
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, visionCatalog));
  await run(agent, [{ type: "text", text: "inline" }, imageBlock(image)]);
  await agent.close();
  // No event is the version that names stored images; a progress that
  // extends another is version 2, every other event version 1.
  for (const event of journal.events) assert.equal(event.v, event.base !== undefined || event.type === "tool_result" ? 2 : 1);
  assert.ok(JSON.stringify(journal.events).includes(base64Of(image)));
  assert.ok(!JSON.stringify(journal.events).includes("inline_ref"));
});

test("an image turn that crashed after a delta reopens with its image", async () => {
  // The turn's first progress names the image. The one after the tool step
  // extends it and leaves out the user's turn, so a crash right after that
  // one brings the image back from the first.
  const image = pngOf(50_000, 8);
  const images = new Map();
  const journal = eventJournal();
  const source = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: withImageStore(persisted(journal), images) }));
  assert.equal((await run(source, [{ type: "text", text: "use the tool" }, imageBlock(image)])).text, "tool said beta");
  await source.close();
  const progress = journal.events.filter((event) => event.type === "turn_progress");
  assert.equal(progress[0].v, 3, "the first progress names the image");
  const stepped = progress.find((event) => event.steps === 1);
  assert.ok(stepped?.base !== undefined && stepped.v === 8, "the progress after the tool extends it with durable provenance");
  assert.ok(!JSON.stringify(stepped).includes("inline_ref"), "and names no image");
  const survived = journal.events.slice(0, journal.events.indexOf(stepped) + 1);
  const resumed = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: withImageStore(persisted(eventJournal(survived)), images) }));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(requestImages(requests[0]), [base64Of(image)], "the image came back from the first progress");
  assert.equal(toolResults(requests[0]).length, 1, "the step came back from the delta");
});

// A smaller image window than the core's, so a test reaches its edge.
const imageWindow = Symbol.for("libfx.imageWindow");
const droppedNote = /\[Image #1 is no longer in this session, which keeps only its newest images\.\]/;

for (const [label, limits] of [["images", { images: 2 }], ["bytes", { bytes: 2 * 40_000 }]]) {
  test(`a session keeps its newest images within its window of ${label}, and an older one leaves as a note`, async () => {
    const store = createImagePersistence();
    const pictures = [pngOf(40_000, 11), pngOf(40_000, 12), pngOf(40_000, 13)];
    const window = { [imageWindow]: limits };
    const source = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: store, checkpointAfterBytes: 0, ...window }));
    for (const [index, picture] of pictures.entries()) {
      await run(source, [{ type: "text", text: `look ${index}` }, imageBlock(picture)]);
    }
    // The third turn's request still carries every image; once it entered the
    // history, its image pushed the first out, and the next request carries
    // the two newest and a note where the first was.
    assert.deepEqual(requestImages(requests.at(-1)), pictures.map(base64Of));
    await run(source, "and then?");
    assert.deepEqual(requestImages(requests.at(-1)), [base64Of(pictures[1]), base64Of(pictures[2])]);
    assert.match(JSON.stringify(requests.at(-1)), droppedNote);
    await source.close();
    assert.ok(savedData(store).some((data) => Buffer.from(data).includes("\"dropped\":true")), "the checkpoint keeps the first image's name alone");

    // A store that lost the first image still opens the session, which reads
    // only the images its window keeps.
    store.images.delete(await nameOf(pictures[0]));
    const read = [];
    const { get } = store[persistenceImages];
    store[persistenceImages].get = async (name) => {
      read.push(name);
      return get(name);
    };
    const target = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: store, ...window }));
    await run(target, "and now?");
    await target.close();
    assert.deepEqual(read.sort(), [await nameOf(pictures[1]), await nameOf(pictures[2])].sort());
    assert.deepEqual(requestImages(requests.at(-1)), [base64Of(pictures[1]), base64Of(pictures[2])]);
    assert.match(JSON.stringify(requests.at(-1)), droppedNote);
  });
}

test("a turn that fails before it enters the history drops no image", async () => {
  const store = createImagePersistence();
  const pictures = [pngOf(40_000, 21), pngOf(40_000, 22), pngOf(40_000, 23)];
  const agent = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: store, [imageWindow]: { images: 2 } }));
  await run(agent, [{ type: "text", text: "look 0" }, imageBlock(pictures[0])]);
  await run(agent, [{ type: "text", text: "look 1" }, imageBlock(pictures[1])]);
  const failed = await run(agent, [{ type: "text", text: "fail please" }, imageBlock(pictures[2])]);
  assert.notEqual(failed.result.stopReason, "end_turn");
  // The resend left out only the refused request's new image.
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(pictures[0]), base64Of(pictures[1])]);
  // The failed turn is not in the history, so the window still holds both.
  await run(agent, "and then?");
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(pictures[0]), base64Of(pictures[1])]);
  assert.doesNotMatch(JSON.stringify(requests.at(-1)), /no longer in this session/);
  await agent.close();
});

test("a turn that crashed with a full image window reopens with all of its images", async () => {
  // An open stages the whole window and the open turn's images, which the
  // window leaves out: one prompt's, up to 8 of them.
  const tiny = (n) => {
    const bytes = pngOf(80, 0);
    new DataView(bytes.buffer).setUint32(70, n);
    return bytes;
  };
  let made = 0;
  const prompt = (text) => [{ type: "text", text }, ...Array.from({ length: 8 }, () => imageBlock(tiny(made++)))];
  const images = new Map();
  const journal = eventJournal();
  const source = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: withImageStore(persisted(journal), images) }));
  for (let turn = 0; turn < 4096 / 8; turn += 1) await run(source, prompt(`look ${turn}`));
  const open = prompt("use the tool");
  assert.equal((await run(source, open)).text, "tool said beta");
  await source.close();
  assert.equal(images.size, 4096 + 8);
  // A crash after the last turn's tool step leaves it open, with the window
  // full of the turns before it.
  // The last progress before the saved final reply, which a resume would
  // deliver without asking the model.
  const stepped = journal.events.findLast((event) => event.type === "turn_progress" && event.steps === 1 && event.data.action !== "delivering_response");
  const survived = journal.events.slice(0, journal.events.indexOf(stepped) + 1);
  const read = new Set();
  const reading = withImageStore(persisted(eventJournal(survived)), images);
  const { get } = reading[persistenceImages];
  reading[persistenceImages].get = async (name) => { read.add(name); return get(name); };
  const resumed = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: reading }));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.equal(read.size, 4096 + 8, "the open read the window and the open turn's images");
  const sent = requestImages(requests[0]);
  for (const block of open.slice(1)) assert.ok(sent.includes(base64Of(block.data)), "the open turn kept its images");
});

test("a failed image write fails the prompt before it is sent", async () => {
  const store = createImagePersistence();
  store[persistenceImages].put = async () => { throw new Error("disk full"); };
  const agent = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: store }));
  requests.length = 0;
  const turn = agent.prompt([{ type: "text", text: "look" }, imageBlock(pngOf(1_000, 7))]);
  // The store's own error.
  await assert.rejects(turn.result, (error) => error.message === "disk full");
  assert.equal(requests.length, 0, "the prompt never reached the model");
  assert.equal(storedEvents(store).length, 0, "nothing was recorded");
  const { result } = await run(agent, "text only");
  assert.equal(result.stopReason, "end_turn");
  await agent.close();
});

test("a session saved inline opens behind an image store, and only new images are stored", async () => {
  const old = pngOf(40_000, 8);
  const fresh = pngOf(30_000, 9);
  const journal = eventJournal();
  const before = await createFxEngine(options(sourceBackend, journal, visionCatalog));
  await run(before, [{ type: "text", text: "old" }, imageBlock(old)]);
  await before.close();

  const images = new Map();
  const upgraded = withImageStore(persisted(journal), images);
  const after = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: upgraded }));
  requests.length = 0;
  await run(after, [{ type: "text", text: "new" }, imageBlock(fresh)]);
  await after.close();
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(old), base64Of(fresh)]);
  assert.deepEqual([...images.keys()], [await nameOf(fresh)]);

  const again = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: upgraded }));
  requests.length = 0;
  await run(again, "again");
  await again.close();
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(old), base64Of(fresh)]);
});

test("images too large for a checkpoint are named instead", async () => {
  // Two 2.1 MiB images: more than one checkpoint holds raw.
  const images = [pngOf(2_200_000, 10), pngOf(2_200_000, 11)];
  const prompt = [{ type: "text", text: "large" }, ...images.map(imageBlock)];

  // Without an image store, the core refuses the checkpoint.
  const inline = createMemoryPersistence();
  const without = await createFxEngine(options(sourceBackend, undefined, { ...visionCatalog, persistence: inline, checkpointAfterBytes: 0 }));
  await run(without, prompt);
  await without.close();
  assert.equal(inline.checkpoint, null);

  const store = createImagePersistence();
  const saved = [];
  const named = await createFxEngine(options(sourceBackend, undefined, {
    ...visionCatalog, persistence: store, checkpointAfterBytes: 0,
    onEvent: (event) => { if (event.type === "checkpoint.save") saved.push(event.type); },
  }));
  await run(named, prompt);
  await named.close();
  assert.deepEqual(saved, ["checkpoint.save"]);
  assert.ok(store.checkpoint.data.byteLength < 64 * 1024, `checkpoint is ${store.checkpoint.data.byteLength} bytes`);

  const reopened = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: store }));
  requests.length = 0;
  const { result } = await run(reopened, "and now");
  await reopened.close();
  assert.equal(result.stopReason, "end_turn");
  assert.deepEqual(requestImages(requests.at(-1)), images.map(base64Of));
});

test("a session holds more images than a checkpoint could, turn after turn", async () => {
  const store = createImagePersistence();
  const images = Array.from({ length: 5 }, (_, index) => pngOf(1024 * 1024, 20 + index));
  let saves = 0;
  const countSaves = { onEvent: (event) => { if (event.type === "checkpoint.save") saves += 1; } };
  for (const [index, image] of images.entries()) {
    // Each turn reopens the session, as a new process would.
    const agent = await createFxEngine(options(index % 2 ? targetBackend : sourceBackend, undefined, { ...visionCatalog, ...countSaves, persistence: store, checkpointAfterBytes: 0 }));
    const { result } = await run(agent, [{ type: "text", text: `turn ${index}` }, imageBlock(image)]);
    await agent.close();
    assert.equal(result.stopReason, "end_turn");
  }
  assert.equal(saves, images.length, "every turn saved a checkpoint");
  const last = await createFxEngine(options(targetBackend, undefined, { ...visionCatalog, persistence: store }));
  requests.length = 0;
  await run(last, "all of them");
  await last.close();
  assert.deepEqual(requestImages(requests.at(-1)), images.map(base64Of));
});

const screenshotOf = (shot) => pngOf(300_000, 100 + shot);
const withScreenshots = { ...visionCatalog, tools: [lookup, screenshot] };
const toolDroppedNote = /\[1 image from this result is no longer in this session, which keeps only its newest images\.\]/;

test("a store keeps each tool image once, and records and checkpoints only name it", async () => {
  const store = createImagePersistence();
  const source = await createFxEngine(options(sourceBackend, undefined, { ...withScreenshots, persistence: store, checkpointAfterBytes: 0 }));
  for (const shot of [1, 2, 3]) assert.equal((await run(source, `screenshot ${shot}`)).text, `saw ${shot}`);
  await source.close();
  const shots = [1, 2, 3].map(screenshotOf);
  assert.deepEqual([...store.images.keys()].sort(), (await Promise.all(shots.map(nameOf))).sort());
  assert.ok(store.checkpoint, "a checkpoint was saved");
  for (const data of savedData(store)) assert.ok(shots.every((bytes) => !holdsImage(data, bytes)), "saved data holds no tool image bytes");
  // An event that names an image is version 3, a progress that extends
  // another and names a new tool image too.
  const events = storedEvents(store);
  assert.ok(events.some((event) => event.base !== undefined && JSON.stringify(event).includes("inline_ref")), "a delta names its tool image");
  for (const event of events) {
    const named = JSON.stringify(event).includes("inline_ref");
    assert.equal(event.v, eventHasProvenance(event) ? 8 : named ? 3 : event.base !== undefined || event.type === "tool_result" ? 2 : 1);
  }

  const target = await createFxEngine(options(targetBackend, undefined, { ...withScreenshots, persistence: store }));
  requests.length = 0;
  const { result } = await run(target, "after the shots");
  await target.close();
  assert.equal(result.stopReason, "end_turn");
  assert.deepEqual(requestImages(requests.at(-1)), shots.map(base64Of));
});

test("a tool image leaves the window oldest first, as a note, and stays out after a reopen", async () => {
  const store = createImagePersistence();
  const window = { [imageWindow]: { images: 2 } };
  const shots = [1, 2, 3].map(screenshotOf);
  const source = await createFxEngine(options(sourceBackend, undefined, { ...withScreenshots, ...window, persistence: store, checkpointAfterBytes: 0 }));
  for (const shot of [1, 2, 3]) await run(source, `screenshot ${shot}`);
  requests.length = 0;
  await run(source, "what is left");
  await source.close();
  assert.deepEqual(requestImages(requests.at(-1)), [shots[1], shots[2]].map(base64Of));
  assert.match(JSON.stringify(requests.at(-1)), toolDroppedNote);
  assert.ok(savedData(store).some((data) => Buffer.from(data).includes("\"dropped\":true")), "the first shot keeps its name alone");

  const target = await createFxEngine(options(targetBackend, undefined, { ...withScreenshots, ...window, persistence: store }));
  requests.length = 0;
  await run(target, "and after reopening");
  await target.close();
  assert.deepEqual(requestImages(requests.at(-1)), [shots[1], shots[2]].map(base64Of));
  assert.match(JSON.stringify(requests.at(-1)), toolDroppedNote);
});

test("a tool image the store refuses stays in the session inline", async () => {
  const store = createImagePersistence();
  store[persistenceImages].put = async () => { throw new Error("store is full"); };
  const agent = await createFxEngine(options(sourceBackend, undefined, { ...withScreenshots, persistence: store }));
  requests.length = 0;
  const { text, result } = await run(agent, "screenshot 4");
  await agent.close();
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "saw 4");
  // The tool ran, so its image is not lost: the model saw it, and the
  // records hold it inline.
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(screenshotOf(4))]);
  assert.ok(savedData(store).some((data) => holdsImage(data, screenshotOf(4))), "the records hold the image inline");
  assert.equal(store.images.size, 0);

  const reopened = await createFxEngine(options(targetBackend, undefined, { ...withScreenshots, persistence: store }));
  requests.length = 0;
  await run(reopened, "after the refusal");
  await reopened.close();
  assert.deepEqual(requestImages(requests.at(-1)), [base64Of(screenshotOf(4))]);
});

test("a turn that crashed after its screenshot's progress reopens with the screenshot", async () => {
  const journal = eventJournal();
  const images = new Map();
  const source = await createFxEngine(options(sourceBackend, undefined, { ...withScreenshots, persistence: withImageStore(persisted(journal), images) }));
  assert.equal((await run(source, "screenshot 5")).text, "saw 5");
  await source.close();
  // The progress after the tool step extends the first, and names the shot.
  const stepped = journal.events.find((event) => event.type === "turn_progress" && event.steps === 1);
  assert.ok(stepped?.base !== undefined && stepped.v === 8 && JSON.stringify(stepped).includes("inline_ref"), "the delta names the screenshot");
  assert.ok(!JSON.stringify(stepped).includes(base64Of(screenshotOf(5)).slice(0, 400)), "and does not hold it");
  const survived = journal.events.slice(0, journal.events.indexOf(stepped) + 1);
  const resumed = await createFxEngine(options(targetBackend, undefined, { ...withScreenshots, persistence: withImageStore(persisted(eventJournal(survived)), images) }));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(requestImages(requests[0]), [base64Of(screenshotOf(5))], "the screenshot came back from the store");
});

test("a turn that crashed right after its screenshot's result reopens with the screenshot, without running the tool again", async () => {
  const journal = eventJournal();
  const images = new Map();
  let shots = 0;
  const counting = { ...screenshot, execute: async (input) => { shots += 1; return screenshot.execute(input); } };
  const withCounting = { ...visionCatalog, tools: [lookup, counting] };
  const source = await createFxEngine(options(sourceBackend, undefined, { ...withCounting, persistence: withImageStore(persisted(journal), images) }));
  assert.equal((await run(source, "screenshot 9")).text, "saw 9");
  await source.close();
  // The result names the screenshot as the call finished, before any
  // progress holds the step.
  const result = journal.events.find((event) => event.type === "tool_result");
  assert.ok(result?.v === 3 && result.data.images?.[0]?.inline_ref === await nameOf(screenshotOf(9)), "the result names the screenshot");
  assert.ok(!JSON.stringify(result).includes(base64Of(screenshotOf(9)).slice(0, 400)), "and does not hold it");
  const survived = journal.events.slice(0, journal.events.indexOf(result) + 1);
  assert.ok(!survived.some((event) => event.type === "turn_progress" && event.steps === 1), "no progress holds the step yet");
  const resumed = await createFxEngine(options(targetBackend, undefined, { ...withCounting, persistence: withImageStore(persisted(eventJournal(survived)), images) }));
  requests.length = 0;
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.equal(shots, 1, "the tool ran once");
  assert.deepEqual(requestImages(requests[0]), [base64Of(screenshotOf(9))], "the screenshot came back from the store");
});

test("a tool image the store refused leaves the window like any other, as a note", async () => {
  const store = createImagePersistence();
  const refusedName = await nameOf(screenshotOf(6));
  const { put } = store[persistenceImages];
  store[persistenceImages].put = async (name, bytes) => {
    if (name === refusedName) throw new Error("store is full");
    return put(name, bytes);
  };
  const window = { [imageWindow]: { images: 2 } };
  const source = await createFxEngine(options(sourceBackend, undefined, { ...withScreenshots, ...window, persistence: store, checkpointAfterBytes: 0 }));
  for (const shot of [6, 7, 8]) assert.equal((await run(source, `screenshot ${shot}`)).text, `saw ${shot}`);
  requests.length = 0;
  await run(source, "what is left");
  await source.close();
  // The refused shot, held inline, is the oldest image: it leaves first.
  assert.deepEqual(requestImages(requests.at(-1)), [7, 8].map((shot) => base64Of(screenshotOf(shot))));
  assert.match(JSON.stringify(requests.at(-1)), toolDroppedNote);
  assert.ok(!holdsImage(store.checkpoint.data, screenshotOf(6)), "the checkpoint no longer holds it");

  const target = await createFxEngine(options(targetBackend, undefined, { ...withScreenshots, ...window, persistence: store }));
  requests.length = 0;
  await run(target, "and after reopening");
  await target.close();
  assert.deepEqual(requestImages(requests.at(-1)), [7, 8].map((shot) => base64Of(screenshotOf(shot))));
  assert.match(JSON.stringify(requests.at(-1)), toolDroppedNote);
});

test("a turn whose tools returned more images than a window and a prompt hold reopens with all of them", async () => {
  // 514 pages of 8: 4,112 images, more than the 4,096 a session keeps and
  // the 8 of one prompt, all an open stages unless it reports more missing.
  const pages = 514;
  const journal = eventJournal();
  const images = new Map();
  let staged = 0;
  const withImages = (persistence) => {
    const counted = withImageStore(persistence, images);
    const { get } = counted[persistenceImages];
    counted[persistenceImages].get = async (name) => { staged += 1; return get(name); };
    return counted;
  };
  const withAlbum = { ...visionCatalog, tools: [album] };
  const source = await createFxEngine(options(sourceBackend, undefined, { ...withAlbum, persistence: withImages(persisted(journal)) }));
  assert.equal((await run(source, `album ${pages}`)).text, "saw the album");
  await source.close();
  assert.equal(images.size, pages * 8);
  const stepped = journal.events.find((event) => event.type === "turn_progress" && event.steps === 1);
  assert.ok(stepped, "a progress holds the album's step");
  const survived = journal.events.slice(0, journal.events.indexOf(stepped) + 1);
  const resumed = await createFxEngine(options(targetBackend, undefined, { ...withAlbum, persistence: withImages(persisted(eventJournal(survived))) }));
  assert.equal(staged, pages * 8, "the open staged every image of the open turn");
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
});

test("a journal past the turn limit is refused by name", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "one");
  await agent.close();
  const commit = journal.events.find((event) => event.type === "turn_committed");
  const turns = Array.from({ length: 1025 }, (_, index) => ({ ...commit, seq: index + 1, turn: index + 1 }));
  await assert.rejects(
    createFxEngine(options(targetBackend, eventJournal(turns))),
    (error) => error.message === "libfx journal holds more than 1024 turns" && error.code === "FX_JOURNAL_TOO_LARGE",
  );
});

test("a host session id reaches the gateway and stays the same across a restore", async () => {
  const journal = eventJournal();
  sessionHeaders.length = 0;
  const source = await createFxEngine(options(sourceBackend, journal, { sessionId: "app-session-1" }));
  await run(source, "remember plums");
  await source.close();
  const target = await createFxEngine(options(targetBackend, eventJournal(journal.events), { sessionId: "app-session-1" }));
  await run(target, "what did I say");
  await target.close();
  assert.ok(sessionHeaders.length >= 2);
  assert.ok(sessionHeaders.every(([id, affinity]) => id === "app-session-1" && affinity === "app-session-1"), JSON.stringify(sessionHeaders));
});

test("a session id must be safe to send as a header", async () => {
  await assert.rejects(createFxEngine(options(sourceBackend, eventJournal(), { sessionId: "a b" })), /sessionId must be 1 to 255/);
  await assert.rejects(createFxEngine(options(sourceBackend, eventJournal(), { sessionId: "a\r\nx-injected: 1" })), /sessionId must be 1 to 255/);
});

test("a checkpoint is saved after a turn, and a restore reads it and only the records after it", async () => {
  const store = createMemoryPersistence();
  const saves = [];
  const onEvent = (event) => { if (event.type.startsWith("checkpoint.")) saves.push(event); };
  const source = await createFxEngine(options(sourceBackend, undefined, { persistence: store, checkpointAfterBytes: 0, onEvent }));
  await run(source, "remember plums");
  const last = source.prompt("use the tool", { turnId: "turn-last" });
  for await (const _ of last) {}
  await last.result;
  await source.close();
  assert.ok(saves.length >= 1 && saves.every((event) => event.type === "checkpoint.save"), JSON.stringify(saves));
  assert.ok(store.checkpoint, "the store holds a checkpoint");
  assert.equal(store.checkpoint.through, store.records.at(-1).cursor, "it covers every record the session wrote");

  // The checkpoint alone knows the last turn ended, so its retry does not run.
  const target = await createFxEngine(options(targetBackend, undefined, { persistence: store }));
  requests.length = 0;
  const retried = target.prompt("use the tool", { turnId: "turn-last" });
  assert.equal((await retried.result).stopReason, "end_turn");
  assert.equal(requests.length, 0, "the ended turn did not run again");
  await run(target, "what did I say");
  await target.close();
  const users = userTexts(requests[0]);
  for (const text of ["remember plums", "use the tool", "what did I say"]) assert.ok(users.includes(text), `${text} is in the history`);
  assert.equal(toolResults(requests[0]).length, 1);
  const loaded = await store.load();
  assert.ok(loaded.checkpoint);
  assert.ok(loaded.journal.length > 0 && loaded.journal.length < store.records.length, "a load returns only the records after the checkpoint");
  assertContiguous(storedEvents(store));
});

test("a checkpoint after a turn counts the records still being stored", async () => {
  // With inputs stored first, no record of the turn holds it up, so its
  // records may still be on their way when it ends.
  const store = createMemoryPersistence();
  const slow = {
    load: () => store.load(),
    append: async (input) => { await new Promise((wait) => setTimeout(wait, 20)); return store.append(input); },
    saveCheckpoint: (input) => store.saveCheckpoint(input),
  };
  const saves = [];
  const onEvent = (event) => { if (event.type === "checkpoint.save") saves.push(event); };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: slow, inputsDurable: true, checkpointAfterBytes: 0, onEvent }));
  await run(agent, "remember plums");
  await agent.close();
  assert.equal(saves.length, 1, JSON.stringify(saves));
  assert.equal(store.checkpoint.through, store.records.at(-1).cursor, "it covers every record the turn wrote");
});

test("a failed checkpoint save is reported and the records still restore the session", async () => {
  const store = createMemoryPersistence();
  const failing = { load: () => store.load(), append: (input) => store.append(input), async saveCheckpoint() { throw new Error("bucket full"); } };
  const errors = [];
  const onEvent = (event) => { if (event.type === "checkpoint.error") errors.push(event.message); };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: failing, checkpointAfterBytes: 0, onEvent }));
  await run(agent, "remember plums");
  await agent.close();
  assert.deepEqual(errors, ["bucket full"]);
  const target = await createFxEngine(options(targetBackend, undefined, { persistence: store }));
  requests.length = 0;
  await run(target, "what did I say");
  await target.close();
  assert.ok(userTexts(requests[0]).includes("remember plums"));
});

test("a retried prompt with the same turn id continues its open turn instead of adding the prompt again", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  const turn = agent.prompt("remember plums", { turnId: "turn-7" });
  assert.equal(turn.id, "turn-7");
  for await (const _ of turn) {}
  await turn.result;
  await agent.close();
  assert.ok(journal.events.some((event) => event.type === "turn_progress" && event.turnId === "turn-7"), "the turn's first progress records its id");
  // The crash: the process died during the turn's model request.
  const crashed = eventJournal(crashDuringRequest(journal.events));
  const retried = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  const again = retried.prompt("remember plums", { turnId: "turn-7" });
  assert.equal(again.id, "turn-7");
  for await (const _ of again) {}
  assert.equal((await again.result).stopReason, "end_turn");
  await retried.close();
  assert.ok(JSON.stringify(requests[0]).includes("Resuming from unexpected session interruption."));
  assert.equal(userTexts(requests[0]).filter((text) => text === "remember plums").length, 1, "the prompt is in the history once");
  assert.deepEqual(crashed.events.filter((event) => event.type === "turn_committed").map((event) => event.data.kind), ["assistant", "assistant"]);
  assertContiguous(crashed.events);
});

test("a retried prompt with the id of a turn that ended does not run it again", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  const turn = agent.prompt("remember plums", { turnId: "turn-8" });
  for await (const _ of turn) {}
  await turn.result;
  requests.length = 0;
  const same = agent.prompt("remember plums", { turnId: "turn-8" });
  assert.equal((await same.result).stopReason, "end_turn");
  await agent.close();

  const restored = await createFxEngine(options(targetBackend, journal));
  const retried = restored.prompt("remember plums", { turnId: "turn-8" });
  assert.equal(retried.id, "turn-8");
  for await (const _ of retried) {}
  assert.equal((await retried.result).stopReason, "end_turn");
  assert.equal(requests.length, 0, "no model request ran for the ended turn");
  // Another id is another turn.
  const next = restored.prompt("and now", { turnId: "turn-9" });
  for await (const _ of next) {}
  assert.equal((await next.result).stopReason, "end_turn");
  await restored.close();
  assert.equal(requests.length, 1);
  assert.equal(journal.events.filter((event) => event.type === "turn_committed").length, 2);
  assertContiguous(journal.events);
});

test("a tool receives the model's call id as its execution id, and its session's id", async () => {
  const seen = [];
  const recording = {
    ...lookup,
    execute: async (input, context) => {
      seen.push({ keys: Object.keys(context).sort(), executionId: context.executionId, sessionId: context.sessionId, signal: context.signal instanceof AbortSignal });
      return lookup.execute(input);
    },
  };
  const agent = await createFxEngine(options(sourceBackend, eventJournal(), { tools: [recording] }));
  const turn = agent.prompt("use the tool", { turnId: "turn-tools" });
  for await (const _ of turn) {}
  await turn.result;
  const { sessionId } = agent;
  await agent.close();
  assert.deepEqual(seen, [{ keys: ["executionId", "sessionId", "signal"], executionId: "call-1", sessionId, signal: true }]);
});

test("a yielded turn resumed in place after its checkpoint reopens from any cut", async () => {
  // The store keeps a copy of itself after each append, as a crash there
  // would leave it.
  const store = createMemoryPersistence();
  const states = [];
  const append = store.append.bind(store);
  store.append = async (input) => {
    const out = await append(input);
    states.push({
      records: store.records.map((record) => ({ ...record, data: record.data.slice() })),
      checkpoint: store.checkpoint && { through: store.checkpoint.through, data: store.checkpoint.data.slice() },
    });
    return out;
  };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: store, checkpointAfterBytes: 0 }));
  const first = agent.prompt("use the tool", { yieldAt: Date.now() });
  for await (const _ of first) {}
  assert.equal((await first.result).stopReason, "yielded");
  for (let wait = 0; wait < 100 && !store.checkpoint; wait += 1) await new Promise((resolve) => setTimeout(resolve, 20));
  assert.ok(store.checkpoint, "a checkpoint holding the open turn was saved at the yield");
  const before = states.length;
  const turn = agent.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await agent.close();
  const cuts = states.slice(before).filter((state) => state.checkpoint);
  assert.ok(cuts.length > 0, "the resumed turn appended after the checkpoint");
  for (const [index, state] of cuts.entries()) {
    const copy = createMemoryPersistence();
    copy.records.push(...state.records);
    await copy.saveCheckpoint(state.checkpoint);
    const reopened = await createFxEngine(options(targetBackend, undefined, { persistence: copy })).catch((error) => {
      throw new Error(`the cut after resumed append ${index + 1} (checkpoint through ${state.checkpoint.through}, ${state.records.length} records) did not reopen: ${error.code}`);
    });
    await reopened.close();
  }
});

test("a turn the host asks to yield stops before its next model request, and resume() continues it", async () => {
  let turn;
  // Asked while its tool runs: the turn's first request is out, so the save
  // before its next one is its first safe point.
  const asking = { ...lookup, execute: async (input) => { await turn.yield(); return lookup.execute(input); } };
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: createMemoryPersistence(), tools: [asking] }));
  const before = requests.length;
  turn = agent.prompt("use the tool");
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "yielded");
  assert.equal(requests.length - before, 1, "the request after the tool never went out");
  const resumed = agent.resume();
  let text = "";
  for await (const update of resumed) if (update.type === "text_delta") text += update.delta;
  assert.equal((await resumed.result).stopReason, "end_turn");
  assert.equal(text, "tool said beta");
  assert.equal(requests.length - before, 2, "the resumed turn sent its next request once");
  assert.equal(toolResults(requests.at(-1)).length, 1, "the model sees the tool's result once");
  assert.equal(lastUserText(requests.at(-1)), "use the tool", "the model is not told the turn stopped");
  await agent.close();
});

test("a yield asked before a turn's first model request lets that request out", async () => {
  const agent = await createFxEngine(options(sourceBackend, undefined, { persistence: createMemoryPersistence() }));
  const before = requests.length;
  // A turn whose only request is its first ends as usual.
  const answer = agent.prompt("hello there");
  await answer.yield();
  for await (const _ of answer) {}
  assert.equal((await answer.result).stopReason, "end_turn");
  const tool = agent.prompt("use the tool");
  await tool.yield();
  for await (const _ of tool) {}
  assert.equal((await tool.result).stopReason, "yielded");
  assert.equal(requests.length - before, 2, "each turn sent its first request, and nothing after the tool");
  await agent.close();
});

test("a yield needs persistence to keep the turn in", async () => {
  const agent = await createFxEngine(options(sourceBackend, undefined));
  const turn = agent.prompt("hello there");
  assert.throws(() => turn.yield(), { name: "TypeError", message: "a yield needs persistence to keep the turn in" });
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await agent.close();
});
// The journal a process that died during a resumed turn leaves: the events up
// to the resume's count, and nothing the resumed turn did after it.
const diedAfterResume = (events) => events.slice(0, events.findLastIndex((event) => event.type === "turn_resumed") + 1);
const resumeCounts = (events) => events.filter((event) => event.type === "turn_resumed").map((event) => event.data.crashes);

test("a resumed turn stores turn_resumed with its count before any request goes out", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashed = eventJournal(crashDuringRequest(journal.events));
  const base = persisted(crashed);
  const before = requests.length;
  let requestsWhenStored = null;
  const watched = {
    load: base.load,
    async append(batch) {
      if (requestsWhenStored === null && decodeRecord(batch.data).some((event) => event.type === "turn_resumed")) requestsWhenStored = requests.length - before;
      return base.append(batch);
    },
  };
  const resumed = await createFxEngine(options(targetBackend, undefined, { persistence: watched }));
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.equal(requestsWhenStored, 0, "the count is stored before the resumed turn sends its request");
  assert.deepEqual(resumeCounts(crashed.events), [1]);
  assertContiguous(crashed.events);
});

// A store that holds the record carrying a resume's turn_resumed until
// `release()`. `stored` says whether that record is stored yet, and `holding`
// resolves once the store holds it.
function holdResumeCount(journal) {
  const base = persisted(journal);
  let release;
  const released = new Promise((resolveRelease) => { release = resolveRelease; });
  let held;
  const holding = new Promise((resolveHolding) => { held = resolveHolding; });
  const hold = {
    stored: false,
    release,
    holding,
    persistence: {
      load: base.load,
      async append(batch) {
        if (!decodeRecord(batch.data).some((event) => event.type === "turn_resumed")) return base.append(batch);
        held();
        await released;
        const cursor = await base.append(batch);
        hold.stored = true;
        return cursor;
      },
    },
  };
  return hold;
}

// How long the web core's hold on a resume's count lasts; see releaseWhenAwaited.
const resumeHoldMs = 500;

// An onEvent that ends `hold` once fx waits for the resume's count: the
// native core asks for every event it sent to be stored with a
// libfx/journal_flush request after its turn_resumed. The web core asks
// through a host import no event shows, so there the hold ends after
// resumeHoldMs. The tests read whether the count was stored when the step
// they watch ran, never the clock.
function releaseWhenAwaited(hold, backend) {
  if (backend !== "native") void hold.holding.then(() => setTimeout(hold.release, resumeHoldMs));
  let countSent = false;
  return (event) => {
    if (event.type !== "acp.receive") return;
    const { method, params } = event.message;
    if (method === "libfx/journal_append" && params.events.some((sent) => sent.type === "turn_resumed")) countSent = true;
    else if (method === "libfx/journal_flush" && countSent) hold.release();
  };
}

test("a resumed turn runs a call again only after its turn_resumed is stored", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "use the tool");
  await agent.close();
  // The process died while the call ran: its intent is stored, its result is not.
  const crashed = eventJournal(journal.events.slice(0, journal.events.findIndex((event) => event.type === "tool_intent") + 1));
  const hold = holdResumeCount(crashed);
  const storedAtRerun = [];
  const watched = {
    ...lookup,
    execute: async (input) => {
      storedAtRerun.push(hold.stored);
      hold.release();
      return lookup.execute(input);
    },
  };
  const resumed = await createFxEngine(options(targetBackend, undefined, { persistence: hold.persistence, tools: [watched], onEvent: releaseWhenAwaited(hold, targetBackend) }));
  const turn = resumed.resume({ onAmbiguous: () => "rerun" });
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(storedAtRerun, [true], "the call ran again once, after turn_resumed was stored");
  assert.deepEqual(resumeCounts(crashed.events), [1]);
  assertContiguous(crashed.events);
});

test("a resumed turn of a host that stores inputs first sends its request only after its turn_resumed is stored", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashed = eventJournal(crashDuringRequest(journal.events));
  const hold = holdResumeCount(crashed);
  const storedAtSend = [];
  const watchedFetch = (input, init) => {
    const url = new URL(String(input?.url ?? input));
    if (url.port === String(port) && url.pathname === "/chat") {
      storedAtSend.push(hold.stored);
      hold.release();
    }
    return loopbackFetch(input, init);
  };
  // With inputs stored first, as a durable session does, no progress before
  // the request is one fx waits for.
  const resumed = await createFxEngine(options(targetBackend, undefined, { persistence: hold.persistence, inputsDurable: true, fetch: watchedFetch, onEvent: releaseWhenAwaited(hold, targetBackend) }));
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(storedAtSend, [true], "the request went out once, after turn_resumed was stored");
  assert.deepEqual(resumeCounts(crashed.events), [1]);
  assertContiguous(crashed.events);
});

test("a resumed turn cancelled while its turn_resumed is stored ends as interrupted and is not resumed again", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashed = eventJournal(crashDuringRequest(journal.events));
  const hold = holdResumeCount(crashed);
  const resumed = await createFxEngine(options(targetBackend, undefined, { persistence: hold.persistence, inputsDurable: true }));
  const before = requests.length;
  const turn = resumed.resume();
  const drained = (async () => { for await (const _ of turn) {} })();
  await hold.holding;
  // The cancel reaches the core before the store's answer does, so the native
  // core's wait for the store ends at the cancel. The turn's end then waits
  // for the host to store its commit, behind the held record.
  turn.cancel();
  hold.release();
  await drained;
  assert.equal((await turn.result).stopReason, "cancelled");
  assert.equal(resumed.resume(), null, "the cancelled turn is not resumed again");
  await resumed.close();
  assert.equal(requests.length - before, 0, "the cancelled turn sends no model request");
  assert.deepEqual(resumeCounts(crashed.events), [1]);
  const last = crashed.events.at(-1);
  assert.equal(last.type, "turn_committed", `the cancel ends the open turn; ${crashed.events.map((event) => event.type).join(",")}`);
  // The web core reads the cancel only at its request, which it stops before
  // it goes out, so only the native core ends the turn before its first step.
  if (targetBackend === "native") assert.equal(last.data.kind, "interrupted");
  assertContiguous(crashed.events);
});

test("an old journal with no turn_resumed resumes with count 1", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashed = eventJournal(crashDuringRequest(journal.events));
  assert.deepEqual(resumeCounts(crashed.events), [], "the journal predates turn_resumed");
  const resumed = await createFxEngine(options(targetBackend, crashed));
  const turn = resumed.resume();
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(resumeCounts(crashed.events), [1]);
});

test("crash, resume, crash, resume counts 1 then 2", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  let events = crashDuringRequest(journal.events);
  const stores = [];
  for (let resume = 0; resume < 2; resume += 1) {
    const store = eventJournal(events);
    const resumed = await createFxEngine(options(targetBackend, store));
    const turn = resumed.resume();
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "end_turn");
    await resumed.close();
    stores.push(store);
    events = diedAfterResume(store.events);
  }
  assert.deepEqual(resumeCounts(stores[0].events), [1]);
  assert.deepEqual(resumeCounts(stores[1].events), [1, 2]);
  assertContiguous(stores[1].events);
});

test("a turn that crashes three times ends with crash_loop, reruns nothing, and sends no request", async () => {
  let lookups = 0;
  const counted = { ...lookup, execute: async (input) => { lookups += 1; return lookup.execute(input); } };
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [counted] }));
  await run(agent, "use the tool");
  await agent.close();
  lookups = 0;
  // The process died while the tool's call ran: its intent is stored, its result is not.
  const intent = journal.events.findIndex((event) => event.type === "tool_intent");
  let events = journal.events.slice(0, intent + 1);
  for (let resume = 0; resume < 2; resume += 1) {
    const store = eventJournal(events);
    const resumed = await createFxEngine(options(targetBackend, store, { tools: [counted] }));
    const turn = resumed.resume();
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "end_turn");
    await resumed.close();
    events = diedAfterResume(store.events);
  }
  const store = eventJournal(events);
  const resumed = await createFxEngine(options(targetBackend, store, { tools: [counted] }));
  requests.length = 0;
  const turn = resumed.resume({ onAmbiguous: () => "rerun" });
  const failed = (error) => error.code === "crash_loop" && /crashed fx three times/.test(error.message);
  await assert.rejects((async () => { for await (const _ of turn) {} })(), failed);
  await assert.rejects(turn.result, failed);
  await resumed.close();
  assert.equal(lookups, 0, "the guard reruns no call");
  assert.equal(requests.length, 0, "the guard sends no model request");
  assert.deepEqual(resumeCounts(store.events), [1, 2, 3]);
  const last = store.events.at(-1);
  assert.equal(last.type, "turn_committed", "the guard ends the open turn");
  assert.equal(last.data.kind, "interrupted");
  const later = await createFxEngine(options(targetBackend, store, { tools: [counted] }));
  assert.equal(later.resume(), null, "a later open has no pending resume");
  await later.close();
});

// The journal a turn leaves when the process died during it, and again right
// after each of its first two resumes stored its count: its next resume is
// its third crash, where the crash-loop guard stops it.
const atCrashLoopGuard = (events) => {
  const { seq, turn } = events.at(-1);
  return [...events, ...[1, 2].map((crashes) => ({ v: 5, seq: seq + crashes, turn, type: "turn_resumed", data: { crashes } }))];
};

// Resolves to whether the core holds the steer the turn sends: the native
// core answers libfx/steer once it queued the steer, or with an error when it
// did not; the web core reads steers from the runtime's queue, which steer()
// fills at once.
function steerHeldByCore(backend) {
  if (backend !== "native") return { held: Promise.resolve(true), onEvent: () => {} };
  let requestId = null;
  let resolveHeld;
  const held = new Promise((resolve) => { resolveHeld = resolve; });
  const onEvent = (event) => {
    const { message } = event;
    if (event.type === "acp.send" && message.method === "libfx/steer") requestId = message.id;
    else if (event.type === "acp.receive" && requestId !== null && message.id === requestId && message.method === undefined) resolveHeld(message.error === undefined);
  };
  return { held, onEvent };
}

test("a steer waiting as a resumed turn reaches the crash-loop guard does not take the turn past it", async () => {
  const failed = (error) => error.code === "crash_loop" && /crashed fx three times/.test(error.message);
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const crashed = eventJournal(atCrashLoopGuard(crashDuringRequest(journal.events)));
  // The resume's count stays on its way until the core holds the steer, so
  // the steer already waits when the turn decides whether to go on.
  const hold = holdResumeCount(crashed);
  const steer = steerHeldByCore(targetBackend);
  const resumed = await createFxEngine(options(targetBackend, undefined, { persistence: hold.persistence, inputsDurable: true, onEvent: steer.onEvent }));
  const before = requests.length;
  const turn = resumed.resume();
  // At the guard the turn never takes the steer, so its promise may not settle.
  turn.steer("keep going anyway").catch(() => {});
  void steer.held.then(hold.release);
  await assert.rejects((async () => { for await (const _ of turn) {} })(), failed);
  await assert.rejects(turn.result, failed);
  await resumed.close();
  assert.equal(await steer.held, true, "the core held the steer as the turn reached the guard");
  assert.equal(requests.length - before, 0, "the guard sends no model request");
  assert.deepEqual(resumeCounts(crashed.events), [1, 2, 3]);
  const last = crashed.events.at(-1);
  assert.equal(last.type, "turn_committed", "the guard ends the open turn");
  assert.equal(last.data.kind, "interrupted");
  assertContiguous(crashed.events);
});

test("a turn the crash-loop guard stops keeps the text its earlier run wrote", async () => {
  const failed = (error) => error.code === "crash_loop" && /crashed fx three times/.test(error.message);
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  // The process died after the response's checkpoint, before the turn
  // accepted the response as its reply: the text is held for a restart.
  const heldReply = journal.events.slice(0, -2);
  assert.equal(heldReply.at(-1).data.assistant_source, "answer to remember plums");
  assert.notEqual(heldReply.at(-1).data.action, "delivering_response");
  const crashed = eventJournal(atCrashLoopGuard(heldReply));
  const resumed = await createFxEngine(options(targetBackend, crashed));
  const before = requests.length;
  const turn = resumed.resume();
  let streamed = "";
  await assert.rejects((async () => {
    for await (const event of turn) if (event.type === "text_delta") streamed += event.delta;
  })(), failed);
  await assert.rejects(turn.result, failed);
  await resumed.close();
  assert.equal(requests.length - before, 0, "the guard sends no model request");
  assert.equal(
    streamed,
    "answer to remember plums\n\nThis turn crashed fx three times, so fx stopped it. Send a message to go on.",
    "the guard's notice is a paragraph of its own after the earlier run's text",
  );
  const last = crashed.events.at(-1);
  assert.equal(last.type, "turn_committed", "the guard ends the open turn");
  assert.equal(last.data.kind, "interrupted");
  assert.equal(last.data.assistant, "answer to remember plums", "the ended turn keeps the earlier run's text");
  assertContiguous(crashed.events);

  // The next turn's history holds that text as the ended turn's reply.
  const later = await createFxEngine(options(targetBackend, crashed));
  requests.length = 0;
  await run(later, "go on");
  await later.close();
  const replies = requests[0].filter((message) => message.role === "assistant" && textOf(message).includes("answer to remember plums"));
  assert.equal(replies.length, 1, JSON.stringify(requests[0]).slice(0, 2000));
});

test("a yielded turn resumed and then crashed counts that crash once, not the yield", async () => {
  let turn;
  // Asked while its tool runs, the turn yields before its next request.
  const asking = { ...lookup, execute: async (input) => { await turn.yield(); return lookup.execute(input); } };
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal, { tools: [asking] }));
  turn = agent.prompt("use the tool");
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "yielded");
  await agent.close();
  const yielded = eventJournal(journal.events);
  const resumed = await createFxEngine(options(targetBackend, yielded));
  const continued = resumed.resume();
  for await (const _ of continued) {}
  assert.equal((await continued.result).stopReason, "end_turn");
  await resumed.close();
  assert.deepEqual(resumeCounts(yielded.events), [0], "the resume of a yield counts no death");
  const crashed = eventJournal(diedAfterResume(yielded.events));
  const again = await createFxEngine(options(targetBackend, crashed));
  const retried = again.resume();
  for await (const _ of retried) {}
  assert.equal((await retried.result).stopReason, "end_turn");
  await again.close();
  assert.deepEqual(resumeCounts(crashed.events), [0, 1], "the crash after it counts once");
});

// The internal resume option a deadline cut-off sets (`resumeAfterCutoff` in engine.js).
const afterCutoff = Symbol.for("libfx.resumeAfterCutoff");

test("a resume after the host stopped the turn itself does not count that stop as a crash", async () => {
  const journal = eventJournal();
  const agent = await createFxEngine(options(sourceBackend, journal));
  await run(agent, "first");
  await run(agent, "remember plums");
  await agent.close();
  const cut = eventJournal(crashDuringRequest(journal.events));
  const stopped = await createFxEngine(options(targetBackend, cut));
  const turn = stopped.resume({ [afterCutoff]: true });
  for await (const _ of turn) {}
  assert.equal((await turn.result).stopReason, "end_turn");
  await stopped.close();
  assert.deepEqual(resumeCounts(cut.events), [0], "the host's stop counts no death");
  const died = eventJournal(diedAfterResume(cut.events));
  const again = await createFxEngine(options(targetBackend, died));
  const retried = again.resume();
  for await (const _ of retried) {}
  assert.equal((await retried.result).stopReason, "end_turn");
  await again.close();
  assert.deepEqual(resumeCounts(died.events), [0, 1], "a resume without the stop counts its death");
  assertContiguous(died.events);
});

// Every state a memory store took, as a crash after that append would leave it.
function statesOf(store) {
  const states = [];
  const append = store.append.bind(store);
  store.append = async (input) => {
    const out = await append(input);
    states.push({
      events: decodeRecord(input.data),
      records: store.records.map((record) => ({ ...record, data: record.data.slice() })),
      checkpoint: store.checkpoint && { through: store.checkpoint.through, data: store.checkpoint.data.slice() },
    });
    return out;
  };
  return states;
}

// A memory store holding a state's records and checkpoint.
async function reopened(state) {
  const copy = createMemoryPersistence();
  copy.records.push(...state.records);
  if (state.checkpoint) await copy.saveCheckpoint(state.checkpoint);
  return copy;
}

test("a turn that crashed twice, yielded at its deadline and was snapshotted, ends with crash_loop at its next crash", async () => {
  const failed = (error) => error.code === "crash_loop" && /crashed fx three times/.test(error.message);
  // The process died while the turn's call ran.
  const first = createMemoryPersistence();
  const firstStates = statesOf(first);
  const origin = await createFxEngine(options(sourceBackend, undefined, { persistence: first, tools: [lookup] }));
  await run(origin, "keep using the tool");
  await origin.close();
  const running = firstStates.find((state) => state.events.some((event) => event.type === "tool_intent"));
  assert.ok(running, "the call's intent was stored");

  // The first resume counts that death; the process died right after storing the count.
  const second = await reopened(running);
  const secondStates = statesOf(second);
  const firstResume = await createFxEngine(options(targetBackend, undefined, { persistence: second, tools: [lookup] }));
  const turn1 = firstResume.resume();
  for await (const _ of turn1) {}
  assert.equal((await turn1.result).stopReason, "end_turn");
  await firstResume.close();
  const counted1 = secondStates.find((state) => state.events.some((event) => event.type === "turn_resumed"));
  assert.ok(counted1, "the first resume stored its count");

  // The second resume yields at its deadline, after its first request, and the
  // yield is snapshotted.
  const third = await reopened(counted1);
  const secondResume = await createFxEngine(options(targetBackend, undefined, { persistence: third, tools: [lookup], checkpointAfterBytes: 0 }));
  const turn2 = secondResume.resume({ yieldAt: Date.now() });
  for await (const _ of turn2) {}
  assert.equal((await turn2.result).stopReason, "yielded");
  await secondResume.close();
  for (let wait = 0; wait < 100 && !third.checkpoint; wait += 1) await new Promise((resolve) => setTimeout(resolve, 20));
  assert.ok(third.checkpoint, "the yield saved a snapshot holding the open turn");
  const snapshot = {
    records: third.records.map((record) => ({ ...record, data: record.data.slice() })),
    checkpoint: { through: third.checkpoint.through, data: third.checkpoint.data.slice() },
  };

  // The resume from the snapshot does not count the yield, and the process died
  // right after storing that count.
  const fourth = await reopened(snapshot);
  const fourthStates = statesOf(fourth);
  const afterYield = await createFxEngine(options(targetBackend, undefined, { persistence: fourth, tools: [lookup] }));
  const turn3 = afterYield.resume();
  for await (const _ of turn3) {}
  assert.equal((await turn3.result).stopReason, "end_turn");
  await afterYield.close();
  const counted2 = fourthStates.find((state) => state.events.some((event) => event.type === "turn_resumed"));
  assert.ok(counted2, "the resume from the snapshot stored its count");

  // The next resume is the third crash: the guard ends the turn, and no request goes out.
  const fifth = await reopened(counted2);
  const before = requests.length;
  const guarded = await createFxEngine(options(targetBackend, undefined, { persistence: fifth, tools: [lookup] }));
  const turn4 = guarded.resume();
  await assert.rejects((async () => { for await (const _ of turn4) {} })(), failed);
  await assert.rejects(turn4.result, failed);
  assert.equal(requests.length - before, 0, "the guard sends no model request");
  await guarded.close();
});

try {
  for (const { name, body } of cases) {
    await body();
    console.log(`ok - ${name}`);
  }
  console.log(`journal integration passed: ${sourceBackend} -> ${targetBackend}`);
} finally {
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
}
