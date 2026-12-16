#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const backend = process.argv[2] || "native";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
let modelRequests = 0;
let requestBodies = [];
const server = createServer((request, response) => {
  let body = "";
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end('{"object":"list","data":[]}');
      return;
    }
    modelRequests += 1;
    requestBodies.push(body);
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (modelRequests > 1) {
      response.end('data: {"type":"text-delta","delta":"recovered"}\n\ndata: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n');
      return;
    }
    response.end('data: {"type":"tool-call","toolCallId":"cancel_1","toolName":"wait","input":{}}\n\ndata: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"}}\n\ndata: [DONE]\n\n');
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));

async function withTimeout(promise, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 5000);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function exerciseCancellation(settlement, closeBeforeSettle) {
  modelRequests = 0;
  requestBodies = [];
  let toolStartedResolve;
  const toolStarted = new Promise((resolveStarted) => { toolStartedResolve = resolveStarted; });
  let settleTool;
  let toolCalls = 0;
  let toolSignalAborted = false;
  const events = [];
  const unhandledRejections = [];
  const recordUnhandled = (error) => unhandledRejections.push(error);
  process.on("unhandledRejection", recordUnhandled);
  const controller = new AbortController();
  let agent;
  try {
    agent = await createFxEngine({
      backend,
      nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
      ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
      fetch(input, init) {
        const url = init.method === "GET" ? `http://127.0.0.1:${server.address().port}/models` : input;
        assert.equal(new URL(url).origin, `http://127.0.0.1:${server.address().port}`);
        return fetch(url, init);
      },
      traceWasi: process.env.LIBFX_TRACE_WASM === "1",
      onEvent(event) {
        events.push(event);
        const message = event.message;
        const beforeTool = backend === "native"
          ? message?.method === "libfx/tool_call"
          : message?.method === "session/update" && message.params?.update?.sessionUpdate === "tool_call";
        if (settlement === "before-start" && event.type === "acp.receive" && beforeTool) {
          controller.abort();
          toolStartedResolve();
        }
      },
      tools: [{
        name: "wait",
        description: "Wait until cancelled",
        inputSchema: { type: "object", properties: {} },
        execute(_input, { signal }) {
          toolCalls += 1;
          return new Promise((resolveTool, rejectTool) => {
            settleTool = () => settlement === "reject"
              ? rejectTool(new Error("late tool failure"))
              : resolveTool("late tool result");
            signal.addEventListener("abort", () => {
              toolSignalAborted = true;
              if (settlement === "cooperative") rejectTool(new DOMException("aborted", "AbortError"));
            }, { once: true });
            toolStartedResolve();
          });
        },
      }],
      apiKey: "cancel-key",
      gatewayChatUrl: `http://127.0.0.1:${server.address().port}/chat`,
      model: "cancel/model",
    });
    const turn = agent.prompt("wait", { signal: controller.signal });
    const drain = (async () => { for await (const _event of turn) {} })();
    await withTimeout(toolStarted, "tool start");
    controller.abort();
    const [result] = await withTimeout(Promise.all([turn.result, drain]), "cancelled turn and event stream");
    assert.equal(result.stopReason, "cancelled");
    assert.equal(toolCalls, settlement === "before-start" ? 0 : 1);
    assert.equal(toolSignalAborted, settlement !== "before-start");
    assert.equal(modelRequests, 1);

    const followup = agent.prompt("continue after cancellation");
    let text = "";
    await withTimeout((async () => {
      for await (const event of followup) if (event.type === "text_delta") text += event.delta;
      assert.equal((await followup.result).stopReason, "end_turn");
    })(), "follow-up prompt");
    assert.equal(text, "recovered");
    assert.equal(modelRequests, 2);
    assert.ok(requestBodies.every((body) => !body.includes("late tool result") && !body.includes("late tool failure")));

    if (closeBeforeSettle) await withTimeout(agent.close(), "close before tool settlement");
    const eventsBeforeSettle = events.length;
    const checkpoint = closeBeforeSettle ? null : await agent.checkpoint();
    const sendsBeforeSettle = events.filter((event) => event.type === "acp.send").length;
    settleTool?.();
    await new Promise((resolveWait) => setTimeout(resolveWait, 25));
    assert.deepEqual(unhandledRejections, []);
    assert.equal(events.filter((event) => event.type === "acp.send").length, sendsBeforeSettle);
    if (closeBeforeSettle) assert.equal(events.length, eventsBeforeSettle);
    else assert.deepEqual(await agent.checkpoint(), checkpoint);
    await withTimeout(agent.close(), "close");
    console.log(`${backend} host tool cancellation passed: ${settlement}, closeBeforeSettle=${closeBeforeSettle}`);
  } finally {
    settleTool?.();
    await withTimeout(agent?.close().catch(() => {}), "cleanup");
    process.off("unhandledRejection", recordUnhandled);
  }
}

/**
 * The client answers the host tool and cancels the turn in the same breath. A gate around the native core holds
 * both frames, then writes them in one buffer in the order a trial asks for, so the core reads them back to back.
 * An answer read before the cancel is a finished result and stays in the history; one read after it is dropped.
 */
async function exerciseAnswerWithCancel(order) {
  modelRequests = 0;
  requestBodies = [];
  const native = createRequire(import.meta.url)(resolve(scriptDir, "../../zig-out/lib/libfx.node"));
  const marker = `answered ${order}`;
  const held = { answer: null, cancel: null };
  let answerId;
  let gating = false;
  let core;
  let answerHeld;
  const answerArrived = new Promise((resolveHeld) => { answerHeld = resolveHeld; });
  let cancelHeld;
  const cancelArrived = new Promise((resolveHeld) => { cancelHeld = resolveHeld; });
  const gate = {
    ...native,
    writeCore(handle, buffer) {
      core = handle;
      if (!gating) return native.writeCore(handle, buffer);
      for (const line of Buffer.from(buffer).toString("utf8").split("\n").filter(Boolean)) {
        const message = JSON.parse(line);
        const answers = message.method === undefined && message.result !== undefined && message.id === answerId;
        if (answers || message.method === "session/cancel") {
          held[answers ? "answer" : "cancel"] = `${line}\n`;
          (answers ? answerHeld : cancelHeld)();
        } else native.writeCore(handle, Buffer.from(`${line}\n`));
      }
    },
  };
  let toolStartedResolve;
  const toolStarted = new Promise((resolveStarted) => { toolStartedResolve = resolveStarted; });
  let answerTool;
  const controller = new AbortController();
  const agent = await createFxEngine({
    backend: "native",
    nativeAddon: gate,
    fetch(input, init) {
      const url = init.method === "GET" ? `http://127.0.0.1:${server.address().port}/models` : input;
      return fetch(url, init);
    },
    onEvent(event) {
      if (event.type === "acp.receive" && event.message?.method === "libfx/tool_call") answerId = event.message.id;
    },
    tools: [{
      name: "wait",
      description: "Wait for the test to answer",
      inputSchema: { type: "object", properties: {} },
      execute() {
        return new Promise((resolveTool) => {
          answerTool = () => resolveTool(marker);
          toolStartedResolve();
        });
      },
    }],
    apiKey: "cancel-key",
    gatewayChatUrl: `http://127.0.0.1:${server.address().port}/chat`,
    model: "cancel/model",
  });
  try {
    const turn = agent.prompt("wait", { signal: controller.signal });
    const drain = (async () => { for await (const _event of turn) {} })();
    await withTimeout(toolStarted, "tool start");
    gating = true;
    answerTool();
    await withTimeout(answerArrived, "the held answer");
    controller.abort();
    await withTimeout(cancelArrived, "the held cancel");
    gating = false;
    const frames = order === "answer-first" ? [held.answer, held.cancel] : [held.cancel, held.answer];
    native.writeCore(core, Buffer.from(frames.join("")));
    const [result] = await withTimeout(Promise.all([turn.result, drain]), "cancelled turn and event stream");
    assert.equal(result.stopReason, "cancelled");
    assert.equal(modelRequests, 1, "no model request follows a cancelled turn");

    const followup = agent.prompt("continue after cancellation");
    await withTimeout((async () => { for await (const _event of followup) {} })(), "follow-up prompt");
    assert.equal(modelRequests, 2);
    assert.ok(requestBodies[1].includes("<turn_aborted>"));
    assert.equal(requestBodies[1].includes(marker), order === "answer-first", `${order}: the result is kept only when its answer came first`);
    console.log(`native host tool answer with cancel passed: ${order}`);
  } finally {
    answerTool?.();
    await withTimeout(agent.close().catch(() => {}), "cleanup");
  }
}

/** A prompt whose signal's removeEventListener throws still ends: its events finish and the next prompt runs. */
async function exerciseBrokenSignal() {
  // Every model request after the first answers with text.
  modelRequests = 1;
  const agent = await createFxEngine({
    backend,
    nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
    ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
    fetch(input, init) {
      const url = init.method === "GET" ? `http://127.0.0.1:${server.address().port}/models` : input;
      return fetch(url, init);
    },
    apiKey: "cancel-key",
    gatewayChatUrl: `http://127.0.0.1:${server.address().port}/chat`,
    model: "cancel/model",
  });
  try {
    const broken = Object.assign(new EventTarget(), { aborted: false });
    broken.removeEventListener = () => { throw new Error("the signal broke"); };
    const turn = agent.prompt("hello", { signal: broken });
    const drain = (async () => { for await (const _event of turn) {} })();
    const [result] = await withTimeout(Promise.all([turn.result, drain]), "turn with a broken signal and its event stream");
    assert.equal(result.stopReason, "end_turn");
    assert.equal((await withTimeout(agent.prompt("again").result, "the next prompt")).stopReason, "end_turn");
    console.log(`${backend} prompt with a broken signal passed`);
  } finally {
    await withTimeout(agent.close().catch(() => {}), "cleanup");
  }
}

try {
  await exerciseBrokenSignal();
  await exerciseCancellation("cooperative", false);
  await exerciseCancellation("before-start", false);
  for (const settlement of ["resolve", "reject"]) {
    await exerciseCancellation(settlement, false);
    await exerciseCancellation(settlement, true);
  }
  if (backend === "native") {
    await exerciseAnswerWithCancel("answer-first");
    await exerciseAnswerWithCancel("cancel-first");
  }
} finally {
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
}
