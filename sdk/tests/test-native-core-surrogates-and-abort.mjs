#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine as createRawEngine } from "../engine.js";
import { createFxEngine, createMemoryPersistence } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const persistenceImages = Symbol.for("libfx.persistenceImages");
const pngOne = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
const pngTwo = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";

function sse(...events) {
  return new Response(
    [...events.map((event) => `data: ${JSON.stringify(event)}\n\n`), "data: [DONE]\n\n"].join(""),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function withTimeout(promise, label, ms = 3000) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms);
      timer.unref?.();
    }),
  ]).finally(() => clearTimeout(timer));
}

function flushTicks(count = 4) {
  let chain = Promise.resolve();
  for (let i = 0; i < count; i += 1) {
    chain = chain.then(() => new Promise((resolveTick) => setImmediate(resolveTick)));
  }
  return chain;
}

function toWellFormedDeep(value) {
  if (typeof value === "string") return value.toWellFormed();
  if (Array.isArray(value)) return value.map(toWellFormedDeep);
  if (value && typeof value === "object") {
    const out = {};
    for (const [key, entry] of Object.entries(value)) {
      if (entry === undefined) continue;
      Object.defineProperty(out, key.toWellFormed(), {
        value: toWellFormedDeep(entry),
        enumerable: true,
        writable: true,
        configurable: true,
      });
    }
    return out;
  }
  return value;
}

function hasUnpairedSurrogateEscape(json) {
  let slashes = 0;
  for (let i = 0; i < json.length; i += 1) {
    if (json[i] === "\\") {
      slashes += 1;
      continue;
    }
    if (slashes % 2 === 1 && json[i] === "u") {
      const hex = json.slice(i + 1, i + 5);
      if (/^[dD][89a-fA-F][0-9a-fA-F]{2}$/.test(hex)) return true;
    }
    slashes = 0;
  }
  return false;
}

function hasDuplicateJsonKeys(json) {
  let i = 0;
  const skipWs = () => {
    while (i < json.length && (json[i] === " " || json[i] === "\t" || json[i] === "\n" || json[i] === "\r")) i += 1;
  };
  const readString = () => {
    const start = i;
    i += 1;
    while (i < json.length) {
      if (json[i] === "\\") i += 2;
      else if (json[i] === "\"") { i += 1; return JSON.parse(json.slice(start, i)); }
      else i += 1;
    }
    throw new SyntaxError("unterminated JSON string");
  };
  const checkValue = () => {
    skipWs();
    const ch = json[i];
    if (ch === "{") {
      i += 1;
      const keys = new Set();
      skipWs();
      if (json[i] === "}") { i += 1; return false; }
      while (i < json.length) {
        skipWs();
        const key = readString();
        if (keys.has(key)) return true;
        keys.add(key);
        skipWs();
        if (json[i] !== ":") throw new SyntaxError(`expected ':' at ${i}`);
        i += 1;
        if (checkValue()) return true;
        skipWs();
        if (json[i] === ",") { i += 1; continue; }
        if (json[i] !== "}") throw new SyntaxError(`expected '}' at ${i}`);
        i += 1;
        return false;
      }
      throw new SyntaxError("unterminated JSON object");
    }
    if (ch === "[") {
      i += 1;
      skipWs();
      if (json[i] === "]") { i += 1; return false; }
      while (i < json.length) {
        if (checkValue()) return true;
        skipWs();
        if (json[i] === ",") { i += 1; continue; }
        if (json[i] !== "]") throw new SyntaxError(`expected ']' at ${i}`);
        i += 1;
        return false;
      }
      throw new SyntaxError("unterminated JSON array");
    }
    if (ch === "\"") { readString(); return false; }
    while (i < json.length && !",}] \t\n\r".includes(json[i])) i += 1;
    return false;
  };
  return checkValue();
}

function createFakeRuntime({ deferPrompt = false } = {}) {
  let lineHandler = () => {};
  let resolveExit;
  const exited = new Promise((resolvePromise) => { resolveExit = resolvePromise; });
  const writes = [];
  const deferredPrompts = [];
  const pendingWrites = [];
  let hostToolExecutor = null;

  const deliver = (message) => queueMicrotask(() => lineHandler(message));

  const runtimeFactory = (options) => {
    hostToolExecutor = options.hostToolExecutor;
    return {
      exited,
      error: null,
      write(data) {
        writes.push(data);
        const parsed = JSON.parse(data);
        pendingWrites.push(parsed);
        if (parsed.method === "initialize") {
          deliver({ jsonrpc: "2.0", id: parsed.id, result: { protocolVersion: 1 } });
        } else if (parsed.method === "libfx/new") {
          deliver({ jsonrpc: "2.0", id: parsed.id, result: { sessionId: "sess_fake" } });
        } else if (parsed.method === "libfx/journal_open") {
          deliver({ jsonrpc: "2.0", id: parsed.id, result: { resumable: false, turns: 0 } });
        } else if (parsed.method === "libfx/journal_flush") {
          deliver({ jsonrpc: "2.0", id: parsed.id, result: {} });
        } else if (parsed.method === "session/prompt") {
          const finish = (stopReason = "end_turn") => deliver({ jsonrpc: "2.0", id: parsed.id, result: { stopReason } });
          if (deferPrompt) deferredPrompts.push(finish);
          else finish();
        }
      },
      writeAttachment() {},
      takeAttachment() { return null; },
      discardAttachments() {},
      closeStdin() { queueMicrotask(() => resolveExit(0)); },
      abortHostEffects() {},
      abort() { queueMicrotask(() => resolveExit(0)); },
      setLineHandler(handler) { lineHandler = handler; },
    };
  };

  return {
    runtimeFactory,
    writes,
    deferredPrompts,
    pendingWrites,
    get hostToolExecutor() { return hostToolExecutor; },
  };
}

function mulberry32(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

async function testWellFormedJsonFuzz() {
  const rand = mulberry32(0x5eed1234);
  const tokens = [
    "a", "u", "d800", "dfff", "D800", "DFFF", "d7ff", "e000", "fffd",
    "\\", "\\\\", "\"", "\\\"", "\n", "\t", "\x00", "\x1f",
    "\ud800", "\udbff", "\udc00", "\udfff",
    "\ud83d", "\ude00", "\ud83d\ude00", "\ud7ff", "\ue000", "\ufffd",
    "\\ud800", "\\\\ud800", "\\\ud800", "\\\\\ud800",
    "\"\\ud800", "\"\\\ud800", "\\\"\\ud800", "\\\"\\\ud800",
    "\udc00\ud800", "\ud800\ud800\udc00", "\ud800\udc00\udc00",
    "\ud800\ud83d\ude00\udfff",
  ];
  const randomString = () => {
    const len = Math.floor(rand() * 10);
    let out = "";
    for (let i = 0; i < len; i += 1) out += tokens[Math.floor(rand() * tokens.length)];
    return out;
  };

  const edgeValues = [
    "\ud800", "\udbff", "\udc00", "\udfff",
    "\\ud800", "\\\\ud800", "\\\ud800", "\\\\\ud800",
    "\\uD800", "\\uDFFF", "\\uD7FF", "\\uE000",
    "\"\\ud800", "\"\\\ud800", "\\\"\\ud800", "\\\"\\\ud800",
    "\ud83d\ude00", "\udc00\ud800", "\ud800\ud800\udc00", "\ud800\udc00\udc00",
    "\ud800\ud83d\ude00\udfff", "\ud7ff", "\ue000", "\ufffd",
  ];
  const toolCount = 50;
  const propsPerTool = 200;
  const toolSpecs = Array.from({ length: toolCount }, (_, t) => {
    const properties = {};
    for (let j = 0; j < propsPerTool; j += 1) {
      const i = t * propsPerTool + j;
      const suffix = i < edgeValues.length ? edgeValues[i] : randomString();
      const val = i < edgeValues.length ? edgeValues[(i + 7) % edgeValues.length] : randomString();
      properties[`k${i}:${suffix}`] = { type: "string", default: val };
    }
    return {
      name: `fuzz_tool_${t}`,
      description: "bad\udc00 \\udc00",
      inputSchema: { type: "object", properties },
    };
  });

  const fake = createFakeRuntime();
  const agent = await createRawEngine({
    runtimeFactory: fake.runtimeFactory,
    apiKey: "fuzz-key",
    model: "test/model",
    tools: toolSpecs.map((spec) => ({
      ...spec,
      inputSchema: { ...spec.inputSchema, toJSON: undefined },
      execute: () => "ok",
    })),
  });
  try {
    const initLine = fake.writes[0];
    assert.ok(initLine.endsWith("\n"));
    const initJson = initLine.slice(0, -1);
    assert.equal(hasUnpairedSurrogateEscape(initJson), false, "initialize frame must contain no unpaired surrogate escapes");
    assert.equal(hasDuplicateJsonKeys(initJson), false, "initialize frame must contain no duplicate keys");
    const parsedInit = JSON.parse(initJson);
    const expectedInitObj = {
      jsonrpc: "2.0",
      id: parsedInit.id,
      method: "initialize",
      params: {
        protocolVersion: 1,
        clientCapabilities: {
          libfx: {
            tools: toolSpecs,
            instructions: "",
          },
        },
      },
    };
    assert.equal(initJson, JSON.stringify(toWellFormedDeep(expectedInitObj)));

    const promptBlocks = edgeValues.map((text) => ({ type: "text", text }));
    for (let i = 0; i < 200; i += 1) promptBlocks.push({ type: "text", text: randomString() });
    await agent.prompt(promptBlocks).result;
    const promptLine = fake.writes.find((line) => line.includes('"session/prompt"'));
    const promptJson = promptLine.slice(0, -1);
    assert.equal(hasUnpairedSurrogateEscape(promptJson), false, "prompt frame must contain no unpaired surrogate escapes");
    assert.equal(hasDuplicateJsonKeys(promptJson), false, "prompt frame must contain no duplicate keys");
    const rawPromptObj = {
      jsonrpc: "2.0",
      id: JSON.parse(promptJson).id,
      method: "session/prompt",
      params: { sessionId: "sess_fake", prompt: promptBlocks },
    };
    assert.equal(promptJson, JSON.stringify(toWellFormedDeep(rawPromptObj)));
    assert.ok(Buffer.byteLength(promptJson) <= Buffer.byteLength(JSON.stringify(rawPromptObj)), "sanitized JSON must not grow in UTF-8 bytes");
  } finally {
    await agent.close();
  }

  // Also check object keys that collide after replacement, __proto__ own property, and toJSON() outputs.
  const collideProps = {};
  Object.defineProperty(collideProps, "__proto__", {
    value: { type: "string", default: "own" },
    enumerable: true,
    writable: true,
    configurable: true,
  });
  Object.assign(collideProps, {
    "\ud800": { type: "string" },
    "\udc00": { type: "number" },
    "\ud801": { type: "boolean" },
    "\uFFFD": { type: "integer" },
    nested: {
      type: "object",
      properties: { "\ud800": { type: "string" }, "\udc00": { type: "number" } },
    },
  });
  const shortTokens = ["\ud800", "\ud801", "\udc00", "\udfff", "\uFFFD", "\\ud800", "a"];
  for (let i = 0; i < 500; i += 1) {
    const key = shortTokens[Math.floor(rand() * shortTokens.length)] + shortTokens[Math.floor(rand() * shortTokens.length)];
    collideProps[key] = { type: "string", default: `v${i}` };
  }
  const collideFake = createFakeRuntime();
  const collideAgent = await createRawEngine({
    runtimeFactory: collideFake.runtimeFactory,
    apiKey: "fuzz-key",
    model: "test/model",
    tools: [{
      name: "collide_tool",
      description: "ok",
      inputSchema: {
        type: "object",
        properties: collideProps,
        nested: { toJSON: () => ({ ["j\udc00"]: "v\ud800", ["j\ud800"]: "v\udc00" }) },
      },
      execute: () => "ok",
    }],
  });
  try {
    const initJson = collideFake.writes[0].slice(0, -1);
    assert.equal(hasUnpairedSurrogateEscape(initJson), false);
    assert.equal(hasDuplicateJsonKeys(initJson), false, "colliding surrogate keys must not emit duplicate JSON keys");
    const parsed = JSON.parse(initJson);
    const parsedProps = parsed.params.clientCapabilities.libfx.tools[0].inputSchema.properties;
    assert.equal(Object.hasOwn(parsedProps, "__proto__"), true);
    assert.deepEqual(parsedProps.__proto__, { type: "string", default: "own" });
    assert.equal(Object.getPrototypeOf(parsedProps), Object.prototype);
    assert.equal(Object.prototype.default, undefined);
    assert.deepEqual(parsed.params.clientCapabilities.libfx.tools[0].inputSchema.nested, { "j\uFFFD": "v\uFFFD" });
    assert.deepEqual(parsedProps, toWellFormedDeep(collideProps));

    // Fast path: well-formed frames (including literal \ud800 and valid emoji) must not trigger extra JSON.parse.
    const origParse = JSON.parse;
    let parseCalls = 0;
    JSON.parse = (...args) => { parseCalls += 1; return origParse(...args); };
    try {
      await collideAgent.prompt("clean \\ud800 \ud83d\ude00 \uFFFD").result;
    } finally {
      JSON.parse = origParse;
    }
    assert.equal(parseCalls, 1, "only fake runtime write() should parse a well-formed prompt frame");
  } finally {
    await collideAgent.close();
  }
}

async function withTempHome(fn) {
  const home = await mkdtemp(join(tmpdir(), "fx-native-surrogates-"));
  try {
    return await fn(home);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
}

function catalogResponse(model = "m/a") {
  return Response.json({ object: "list", data: [{ id: model, type: "language", tags: ["tool-use", "vision", "file-input"] }] });
}

function okResponse() {
  return sse(
    { type: "text-delta", delta: "ok" },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  );
}

async function testNativeSurrogates() {
  // 1. prompt with lone surrogate, literal \ud800, escaped backslash + lone surrogate, and valid emoji
  await withTempHome(async (home) => {
    const seen = [];
    const agent = await withTimeout(createFxEngine({
      backend: "native",
      nativeAddon: addon,
      home,
      workspaceRoot: home,
      apiKey: "test-key",
      model: "m/a",
      fetch(_url, init) {
        if (init.method === "GET") return catalogResponse();
        seen.push(JSON.parse(Buffer.from(init.body).toString("utf8")));
        return okResponse();
      },
    }), "create agent for prompt");
    try {
      const r1 = await withTimeout(agent.prompt("hi\ud800").result, "prompt lone surrogate");
      assert.equal(r1.stopReason, "end_turn");
      assert.equal(seen[0].prompt[0].content[0].text, "hi\uFFFD");

      const r2 = await withTimeout(agent.prompt("lit \\ud800 emoji \ud83d\ude00 esc \\\ud800").result, "prompt escapes");
      assert.equal(r2.stopReason, "end_turn");
      assert.equal(seen[1].prompt.at(-1).content[0].text, "lit \\ud800 emoji \ud83d\ude00 esc \\\uFFFD");

      assert.throws(
        () => agent.prompt([{ type: "image", mimeType: "image/png", sourceRef: "img-\ud800" }]),
        /TypeError:.*valid UTF-8/,
      );
    } finally {
      await withTimeout(agent.close(), "close prompt agent");
    }
  });

  // 2. instructions, tool description, tool inputSchema key
  await withTempHome(async (home) => {
    const agent = await withTimeout(createFxEngine({
      backend: "native",
      nativeAddon: addon,
      home,
      workspaceRoot: home,
      apiKey: "test-key",
      model: "m/a",
      instructions: "hi\ud800",
      tools: [{
        name: "schema_tool",
        description: "bad\udc00",
        inputSchema: { type: "object", properties: { "\ud800": { type: "string" } } },
        execute: () => "ok",
      }],
      fetch(_url, init) {
        return init.method === "GET" ? catalogResponse() : okResponse();
      },
    }), "create agent with instructions/tool surrogates");
    try {
      const result = await withTimeout(agent.prompt("hello").result, "prompt with instructions/tool surrogates");
      assert.equal(result.stopReason, "end_turn");
    } finally {
      await withTimeout(agent.close(), "close instructions/tool agent");
    }
  });

  // 2b. colliding tool inputSchema keys must not emit duplicate keys or hang native initialize
  for (const [label, properties] of [
    ["high+low surrogate", { "\ud800": { type: "string" }, "\udc00": { type: "number" } }],
    ["surrogate+replacement", { "\ud800": { type: "string" }, "\uFFFD": { type: "boolean" } }],
    ["two high surrogates", { "\ud800": { type: "string" }, "\ud801": { type: "integer" } }],
    ["nested colliding keys", {
      outer: {
        type: "object",
        properties: {
          "\ud800": { type: "object", properties: { "\udc00": { type: "string" }, "\udc01": { type: "number" } } },
          "\ud801": { type: "object", properties: { "\ud802": { type: "string" }, "\uFFFD": { type: "boolean" } } },
        },
      },
      inner: {
        type: "object",
        properties: { "\ud800": { type: "string" }, "\udc00": { type: "number" } },
      },
    }],
  ]) {
    await withTempHome(async (home) => {
      let rawBody;
      const agent = await withTimeout(createFxEngine({
        backend: "native",
        nativeAddon: addon,
        home,
        workspaceRoot: home,
        apiKey: "test-key",
        model: "m/a",
        tools: [{
          name: "collide_schema_tool",
          description: "ok",
          inputSchema: { type: "object", properties },
          execute: () => "ok",
        }],
        fetch(_url, init) {
          if (init.method === "GET") return catalogResponse();
          rawBody = Buffer.from(init.body).toString("utf8");
          return okResponse();
        },
      }), `create agent with colliding schema keys (${label})`, 2000);
      try {
        const result = await withTimeout(agent.prompt("hello").result, `prompt with colliding schema keys (${label})`, 2000);
        assert.equal(result.stopReason, "end_turn");
        assert.equal(hasDuplicateJsonKeys(rawBody), false, `gateway request for ${label} must have no duplicate keys`);
        const tool = JSON.parse(rawBody).tools.find((entry) => entry.name === "collide_schema_tool");
        assert.deepEqual(tool.inputSchema.properties, toWellFormedDeep(properties));
      } finally {
        await withTimeout(agent.close(), `close colliding schema agent (${label})`, 2000);
      }
    });
  }

  // 3. tool returning plain string with lone surrogate, and rich tool result with lone surrogate
  for (const [label, toolReturn, checkOutput] of [
    ["plain string tool result", "bad\ud800", (out) => assert.equal(out.value, "bad\uFFFD")],
    ["rich tool result", { type: "libfx.tool-result", text: "bad\ud800", images: [] }, (out) => {
      assert.notEqual(out.type, "error-text");
      assert.ok(JSON.stringify(out).includes("bad\uFFFD"), `expected replacement char in ${JSON.stringify(out)}`);
    }],
  ]) {
    await withTempHome(async (home) => {
      let step = 0;
      let secondBody;
      const agent = await withTimeout(createFxEngine({
        backend: "native",
        nativeAddon: addon,
        home,
        workspaceRoot: home,
        apiKey: "test-key",
        model: "m/a",
        tools: [{
          name: "echo",
          description: "Echo",
          inputSchema: { type: "object" },
          execute: () => toolReturn,
        }],
        fetch(_url, init) {
          if (init.method === "GET") return catalogResponse();
          step += 1;
          if (step === 1) {
            return sse(
              { type: "tool-call", toolCallId: "c1", toolName: "echo", input: {} },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            );
          }
          secondBody = JSON.parse(Buffer.from(init.body).toString("utf8"));
          return okResponse();
        },
      }), `create agent for ${label}`);
      try {
        const result = await withTimeout(agent.prompt("call tool").result, label);
        assert.equal(result.stopReason, "end_turn");
        const toolMsg = secondBody.prompt.find((msg) => msg.role === "tool");
        checkOutput(toolMsg.content[0].output);
      } finally {
        await withTimeout(agent.close(), `close agent for ${label}`);
      }
    });
  }

  // 4. turn.steer with lone surrogate
  await withTempHome(async (home) => {
    let step = 0;
    let turn;
    let steered;
    let secondBody;
    const agent = await withTimeout(createFxEngine({
      backend: "native",
      nativeAddon: addon,
      home,
      workspaceRoot: home,
      apiKey: "test-key",
      model: "m/a",
      tools: [{
        name: "pause",
        description: "Pause",
        inputSchema: { type: "object" },
        execute() {
          steered = turn.steer("bad\ud800", "s1");
          steered.catch(() => {});
          return "done";
        },
      }],
      fetch(_url, init) {
        if (init.method === "GET") return catalogResponse();
        step += 1;
        if (step === 1) {
          return sse(
            { type: "tool-call", toolCallId: "c1", toolName: "pause", input: {} },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          );
        }
        secondBody = JSON.parse(Buffer.from(init.body).toString("utf8"));
        return okResponse();
      },
    }), "create agent for steer");
    try {
      turn = agent.prompt("go");
      const result = await withTimeout(turn.result, "steer turn");
      assert.equal(result.stopReason, "end_turn");
      assert.deepEqual(await withTimeout(steered, "steer resolve"), { id: "s1" });
      assert.ok(JSON.stringify(secondBody.prompt).includes("bad\uFFFD"));
    } finally {
      await withTimeout(agent.close(), "close steer agent");
    }
  });

  // 5. model with lone surrogate + checkpoint()
  await withTempHome(async (home) => {
    const agent = await withTimeout(createFxEngine({
      backend: "native",
      nativeAddon: addon,
      home,
      workspaceRoot: home,
      apiKey: "test-key",
      model: "m/\ud800",
      fetch(_url, init) {
        return init.method === "GET" ? catalogResponse("m/\uFFFD") : okResponse();
      },
    }), "create agent for model checkpoint");
    try {
      const checkpoint = await withTimeout(agent.checkpoint(), "checkpoint");
      assert.ok(checkpoint instanceof Uint8Array && checkpoint.byteLength > 0);
    } finally {
      await withTimeout(agent.close(), "close model checkpoint agent");
    }
  });
}

async function testNativeStoredToolContentAbort(viaError) {
  await withTempHome(async (home) => {
    let putCalls = 0;
    let firstPutStarted;
    let settleFirstPut;
    const firstStarted = new Promise((resolvePromise) => { firstPutStarted = resolvePromise; });
    const persistence = Object.assign(createMemoryPersistence(), {
      [persistenceImages]: {
        put: async () => {
          putCalls += 1;
          if (putCalls === 1) {
            firstPutStarted();
            await new Promise((resolvePromise, rejectPromise) => {
              settleFirstPut = viaError ? () => rejectPromise(new Error("store boom")) : resolvePromise;
            });
          }
        },
        get: async () => undefined,
      },
    });
    const events = [];
    const unhandled = [];
    const onUnhandled = (error) => unhandled.push(error);
    process.on("unhandledRejection", onUnhandled);

    let step = 0;
    const toolResult = {
      type: "libfx.tool-result",
      text: "two images",
      images: [
        { type: "image", data: pngOne, mimeType: "image/png" },
        { type: "image", data: pngTwo, mimeType: "image/png" },
      ],
    };
    const agent = await withTimeout(createFxEngine({
      backend: "native",
      nativeAddon: addon,
      home,
      workspaceRoot: home,
      apiKey: "test-key",
      model: "m/a",
      persistence,
      onEvent(event) { events.push(event); },
      tools: [{
        name: "img_tool",
        description: "Return two images",
        inputSchema: { type: "object" },
        execute() {
          if (viaError) throw Object.assign(new Error("tool failed"), { toolResult });
          return toolResult;
        },
      }],
      fetch(_url, init) {
        if (init.method === "GET") return catalogResponse();
        step += 1;
        if (step === 1) {
          return sse(
            { type: "tool-call", toolCallId: "c1", toolName: "img_tool", input: {} },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          );
        }
        return okResponse();
      },
    }), `create agent for storedToolContent abort (viaError=${viaError})`);
    try {
      const turn = agent.prompt("show images");
      await withTimeout(firstStarted, "first image put start");
      turn.cancel();
      const result = await withTimeout(turn.result, "cancel during image put");
      assert.equal(result.stopReason, "cancelled");
      const sendsAfterCancel = events.filter((event) => event.type === "acp.send").length;
      settleFirstPut?.();
      await flushTicks();
      assert.equal(putCalls, 1, `second image must not be stored after cancel (viaError=${viaError})`);
      assert.equal(events.filter((event) => event.type === "acp.send").length, sendsAfterCancel);
      assert.deepEqual(unhandled, []);
    } finally {
      settleFirstPut?.();
      await withTimeout(agent.close(), "close abort agent").catch(() => {});
      process.off("unhandledRejection", onUnhandled);
    }
  });
}

async function testFakeRuntimeToolStoreGates() {
  const toolResult = {
    type: "libfx.tool-result",
    text: "img",
    images: [{ type: "image", data: pngOne, mimeType: "image/png" }],
  };

  // A. hostToolExecutor settles immediately on abort while imageStorage.put stays pending (return & error.toolResult).
  for (const viaError of [false, true]) {
    let firstPutStarted;
    const firstStarted = new Promise((resolvePromise) => { firstPutStarted = resolvePromise; });
    const persistence = Object.assign(createMemoryPersistence(), {
      [persistenceImages]: {
        put: () => {
          firstPutStarted();
          return new Promise(() => {});
        },
        get: async () => undefined,
      },
    });
    const fake = createFakeRuntime({ deferPrompt: true });
    const agent = await createRawEngine({
      runtimeFactory: fake.runtimeFactory,
      apiKey: "test-key",
      model: "m/a",
      persistence,
      tools: [{
        name: "hang_put",
        description: "Hang on image put",
        inputSchema: { type: "object" },
        execute() {
          if (viaError) throw Object.assign(new Error("boom"), { toolResult });
          return toolResult;
        },
      }],
    });
    try {
      const turn = agent.prompt("go");
      await flushTicks(2);
      const execPromise = fake.hostToolExecutor("hang_put", {}, "sess_fake", "call_1");
      await withTimeout(firstStarted, "hang_put start");
      turn.cancel();
      const execResult = await withTimeout(execPromise, `hostToolExecutor settle on abort (viaError=${viaError})`, 1000);
      assert.equal(execResult.cancelled, true);
      fake.deferredPrompts[0]("cancelled");
      await turn.result;
    } finally {
      await agent.close();
    }
  }

  // B. If turn finishes (not current) before execute resolves, or cancels synchronously before throwing error.toolResult, put is never called.
  for (const mode of ["stale-return", "cancelled-throw"]) {
    let putCalls = 0;
    let execCalls = 0;
    let resolveExec;
    let execStarted;
    const started = new Promise((resolvePromise) => { execStarted = resolvePromise; });
    let activeTurnHandle;
    const persistence = Object.assign(createMemoryPersistence(), {
      [persistenceImages]: {
        put: async () => { putCalls += 1; },
        get: async () => undefined,
      },
    });
    const fake = createFakeRuntime({ deferPrompt: true });
    const agent = await withTimeout(createRawEngine({
      runtimeFactory: fake.runtimeFactory,
      apiKey: "test-key",
      model: "m/a",
      persistence,
      tools: [{
        name: "late_img",
        description: "Late image",
        inputSchema: { type: "object" },
        execute() {
          execCalls += 1;
          execStarted();
          if (mode === "cancelled-throw") {
            activeTurnHandle.cancel();
            throw Object.assign(new Error("cancelled boom"), { toolResult });
          }
          return new Promise((resolvePromise) => { resolveExec = resolvePromise; });
        },
      }],
    }), `create fake agent (${mode})`);
    try {
      activeTurnHandle = agent.prompt("go");
      await flushTicks(2);
      const execPromise = fake.hostToolExecutor("late_img", {}, "sess_fake", "call_2");
      await withTimeout(started, `exec start (${mode})`);
      if (mode === "stale-return") {
        fake.deferredPrompts[0]("end_turn");
        await activeTurnHandle.result;
        resolveExec(toolResult);
      } else {
        fake.deferredPrompts[0]("cancelled");
        await activeTurnHandle.result;
      }
      const execResult = await withTimeout(execPromise, `hostToolExecutor (${mode})`, 1000);
      assert.equal(execCalls, 1, `execute must run in ${mode}`);
      assert.equal(execResult.cancelled, true);
      await flushTicks();
      assert.equal(putCalls, 0, `put must not be called in ${mode}`);
    } finally {
      await agent.close();
    }
  }
}

await testWellFormedJsonFuzz();
await testNativeSurrogates();
await testNativeStoredToolContentAbort(false);
await testNativeStoredToolContentAbort(true);
await testFakeRuntimeToolStoreGates();
console.log("native well-formed JSON and tool image-store abort tests passed");
