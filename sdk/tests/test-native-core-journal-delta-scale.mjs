#!/usr/bin/env node
// Opening a journal with a long chain of `turn_progress` deltas keeps peak RSS
// growth bounded instead of multiplying the base execution lists by the number
// of deltas, and saved version 1 and version 2 journals still open cleanly.
//
//   node sdk/tests/test-native-core-journal-delta-scale.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonArg = process.argv[2] && process.argv[2] !== "child" ? process.argv[2] : null;
const addonPath = resolve(addonArg || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const MODEL = "native/test-model";
const SESSION_ID = "journal-delta-scale";
const STEP_MS = 15_000;
const BASE_STEPS = 4000;
const DELTA_COUNT = 800;
const MAX_PEAK_DELTA_KIB = 40 * 1024;

function openCore(addon, home, workspace, replies) {
  const core = addon.createCore({
    apiKey: "journal-delta-scale-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const updates = [];
  const journalEvents = [];
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const answerFetch = (request) => {
    addon.startCoreFetchResponse(core, request.handle, 200);
    const body = request.method === "GET"
      ? JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })
      : `data: ${JSON.stringify({ type: "text-delta", delta: replies.shift() ?? "ok" })}\n\n`
        + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
    addon.pushCoreFetchResponse(core, request.handle, Buffer.from(body));
    addon.finishCoreFetch(core, request.handle);
  };
  const handle = (message) => {
    if (message.method === "session/update") updates.push(message.params.update);
    else if (message.method === "libfx/journal_append") journalEvents.push(...message.params.events);
    else if (message.method === "libfx/journal_flush") send({ id: message.id, result: {} });
    else if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
  };
  const waiters = new Set();
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) if (line) handle(JSON.parse(line));
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      answerFetch(JSON.parse(taken.request.toString("utf8")));
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const request = (method, params) => new Promise((resolveAnswer, rejectAnswer) => {
    const id = nextId++;
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (!answers.has(id)) return;
      settle();
      resolveAnswer(answers.get(id));
    };
    const expire = () => {
      settle();
      rejectAnswer(new Error(`timed out waiting for ${method}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    send({ id, method, params });
    pump();
  });
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return { core, result, updates, journalEvents, close };
}

async function prepareJournalSession(addon, fx, payload) {
  await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await fx.result("libfx/new", { sessionId: SESSION_ID });
  const params = { sessionId: SESSION_ID };
  if (payload !== null) {
    addon.writeCoreAttachment(fx.core, 1, payload);
    params.journalAttachment = 1;
  }
  return params;
}

if (process.argv.includes("child")) {
  const payloadPath = process.argv.at(-1);
  const addon = createRequire(import.meta.url)(addonPath);
  const payload = readFileSync(payloadPath);
  const home = mkdtempSync(join(tmpdir(), "fx-delta-scale-child-home-"));
  const workspace = mkdtempSync(join(tmpdir(), "fx-delta-scale-child-ws-"));
  const fx = openCore(addon, home, workspace, []);
  try {
    const params = await prepareJournalSession(addon, fx, payload);
    const beforeKiB = process.resourceUsage().maxRSS;
    const opened = await fx.result("libfx/journal_open", params);
    const afterKiB = process.resourceUsage().maxRSS;
    assert.equal(opened.turns, 0);
    assert.equal(opened.resumable, true);
    process.stdout.write(JSON.stringify({
      beforeKiB,
      afterKiB,
      deltaKiB: afterKiB - beforeKiB,
      payloadBytes: payload.length,
    }));
  } finally {
    await fx.close();
    rmSync(home, { recursive: true, force: true });
    rmSync(workspace, { recursive: true, force: true });
  }
  process.exit(0);
}

function makeStep(index) {
  return { assistant: `s${index}`, provider_replay: null, tool_calls: [], tool_results: [] };
}

function makeFile(index) {
  return {
    path: `f${index}.txt`,
    new_path: null,
    tool_call_id: `c${index}`,
    tool_name: "read_file",
    action: "read",
    status: "success",
    model_view_covers_full_file: false,
    stale: false,
  };
}

function makeSteering(index, afterSteps) {
  return { text: `g${index}`, assistant_prefix: null, after_tool_step_count: afterSteps };
}

function buildDeltaChain(templateData, baseSteps, deltaCount, extraEvery) {
  const baseData = structuredClone(templateData);
  const toolSteps = [];
  for (let i = 0; i < baseSteps; i += 1) toolSteps.push(makeStep(i));
  baseData.execution.tool_steps = toolSteps;
  baseData.execution.files = [makeFile(0)];
  baseData.execution.steering = [makeSteering(0, 0)];

  const deltaTemplate = structuredClone(templateData);
  delete deltaTemplate.user;
  deltaTemplate.execution.tool_steps = [];
  deltaTemplate.execution.files = [];
  deltaTemplate.execution.steering = [];

  const events = [{ v: 1, seq: 1, turn: 1, type: "turn_progress", data: baseData }];
  let totalSteps = baseSteps;
  let totalFiles = 1;
  let totalSteering = 1;
  for (let i = 1; i <= deltaCount; i += 1) {
    const add = extraEvery > 0 && i % extraEvery === 0;
    const data = add ? structuredClone(deltaTemplate) : deltaTemplate;
    if (add) {
      data.execution.tool_steps = [makeStep(totalSteps)];
      data.execution.files = [makeFile(totalFiles)];
      data.execution.steering = [makeSteering(totalSteering, totalSteps)];
      totalSteps += 1;
      totalFiles += 1;
      totalSteering += 1;
    }
    events.push({ v: 2, seq: i + 1, turn: 1, type: "turn_progress", base: i, steps: totalSteps, data });
  }
  return events;
}

const addon = createRequire(import.meta.url)(addonPath);
const work = mkdtempSync(join(tmpdir(), "fx-delta-scale-"));
const home = join(work, "home");
const workspace = join(work, "ws");
const home2 = join(work, "home2");
const home3 = join(work, "home3");
for (const dir of [home, workspace, home2, home3]) mkdirSync(dir, { recursive: true });
try {
  // Record a saved version 1 journal and verify it still opens and replays.
  const first = openCore(addon, home, workspace, ["saved answer"]);
  await first.result("libfx/journal_open", await prepareJournalSession(addon, first, null));
  const turn = await first.result("session/prompt", {
    sessionId: SESSION_ID,
    prompt: [{ type: "text", text: "saved question" }],
  });
  assert.equal(turn.stopReason, "end_turn");
  const savedEvents = [...first.journalEvents];
  await first.close();
  const template = savedEvents.find((event) => event.type === "turn_progress");
  assert.ok(template, "expected a turn_progress event from the recorded turn");

  const second = openCore(addon, home2, workspace, []);
  const reopened = await second.result(
    "libfx/journal_open",
    await prepareJournalSession(addon, second, Buffer.from(JSON.stringify(savedEvents))),
  );
  assert.equal(reopened.turns, 1);
  assert.equal(reopened.resumable, false);
  second.updates.length = 0;
  await second.result("session/load", { sessionId: SESSION_ID, mcpServers: [] });
  assert.deepEqual(
    second.updates.filter((u) => u.sessionUpdate === "user_message_chunk").map((u) => u.content.text),
    ["saved question"],
  );
  assert.deepEqual(
    second.updates.filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content.text),
    ["saved answer"],
  );
  await second.close();

  // A short version 2 delta chain opens cleanly as a resumable turn.
  const smallChain = buildDeltaChain(template.data, 2, 4, 2);
  const third = openCore(addon, home3, workspace, []);
  const smallOpened = await third.result(
    "libfx/journal_open",
    await prepareJournalSession(addon, third, Buffer.from(JSON.stringify(smallChain))),
  );
  assert.equal(smallOpened.turns, 0);
  assert.equal(smallOpened.resumable, true);
  await third.close();

  // A long delta chain keeps peak RSS growth bounded in a fresh process.
  const payloadPath = join(work, "delta-chain.json");
  const largeChain = buildDeltaChain(template.data, BASE_STEPS, DELTA_COUNT, 200);
  writeFileSync(payloadPath, JSON.stringify(largeChain));
  const child = spawnSync(process.execPath, [fileURLToPath(import.meta.url), addonPath, "child", payloadPath], {
    encoding: "utf8",
    env: { PATH: process.env.PATH, HOME: work },
    timeout: STEP_MS,
  });
  assert.equal(child.signal, null, `child killed by ${child.signal}\n${child.stderr}`);
  assert.equal(child.status, 0, `child exited ${child.status}\n${child.stderr}`);
  const stats = JSON.parse(child.stdout);
  const deltaMiB = (stats.deltaKiB / 1024).toFixed(1);
  const limitMiB = (MAX_PEAK_DELTA_KIB / 1024).toFixed(1);
  assert.ok(
    stats.deltaKiB < MAX_PEAK_DELTA_KIB,
    `peak RSS grew by ${deltaMiB} MiB (${stats.beforeKiB} -> ${stats.afterKiB} KiB) for ${BASE_STEPS} steps x ${DELTA_COUNT} deltas (${stats.payloadBytes} bytes), expected < ${limitMiB} MiB`,
  );
  console.log(
    `native journal delta scale passed: +${deltaMiB} MiB peak RSS (${stats.payloadBytes} bytes, ${BASE_STEPS} steps, ${DELTA_COUNT} deltas)`,
  );
} finally {
  rmSync(work, { recursive: true, force: true });
}
