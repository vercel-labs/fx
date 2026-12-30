#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";
import { createFxEngine as createSharedEngine } from "../fx-sdk.js";

const maxTools = 1024;
const maxDescriptionBytes = 64 * 1024;
const maxSchemaBytes = 64 * 1024;
const maxFrameBytes = 8 * 1024 * 1024;

const require = createRequire(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = require(addonPath);
const encoder = new TextEncoder();
const home = await mkdtemp(join(tmpdir(), "fx-host-tools-bounds-"));
const noop = () => "ok";

function makeTool(index, overrides = {}) {
  return {
    name: `tool_${index}`,
    description: "d",
    inputSchema: { type: "object" },
    execute: noop,
    ...overrides,
  };
}

function makeWireTool(index, description = "d") {
  return { name: `tool_${index}`, description, inputSchema: { type: "object" } };
}

function makeKeyedTools(count) {
  const out = {};
  for (let i = 0; i < count; i += 1) {
    out[`tool_${i}`] = { description: "d", inputSchema: { type: "object" }, execute: noop };
  }
  return out;
}

function makeSchemaOfExactBytes(targetBytes, fillChar = "a") {
  const base = { type: "object", description: "" };
  const overhead = encoder.encode(JSON.stringify(base)).length;
  const charBytes = encoder.encode(fillChar).length;
  const remaining = targetBytes - overhead;
  assert.ok(remaining >= 0 && remaining % charBytes === 0);
  const schema = { type: "object", description: fillChar.repeat(remaining / charBytes) };
  assert.equal(encoder.encode(JSON.stringify(schema)).length, targetBytes);
  return schema;
}

async function rawInitialize(tools) {
  const core = addon.createCore({ apiKey: "bounds-test-key", home, workspaceRoot: home });
  const fd = addon.takeCoreReadyFd(core);
  const socket = new Socket({ fd, readable: true, writable: false });
  let wake = null;
  let pending = false;
  const notify = () => { pending = true; wake?.(); };
  socket.on("data", notify);
  socket.on("end", notify);
  if (socket.pending) socket.connect({ fd });
  const socketClosed = once(socket, "close");

  const waitReady = async () => {
    if (pending) { pending = false; return; }
    let timer;
    try {
      await new Promise((resolveReady, reject) => {
        wake = resolveReady;
        timer = setTimeout(() => reject(new Error("native core timed out waiting for initialize reply")), 10_000);
      });
      pending = false;
    } finally {
      wake = null;
      clearTimeout(timer);
    }
  };

  try {
    const frame = JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: 1, clientCapabilities: { libfx: { tools } } },
    });
    addon.writeCore(core, Buffer.from(`${frame}\n`));
    let buffered = "";
    for (;;) {
      await waitReady();
      for (;;) {
        const chunk = addon.drainCore(core);
        if (!chunk.length) break;
        buffered += chunk.toString("utf8");
        const end = buffered.indexOf("\n");
        if (end >= 0) return JSON.parse(buffered.slice(0, end));
      }
      if (addon.coreExited(core)) throw new Error(`native core exited (${addon.coreExitCode(core)})`);
    }
  } finally {
    addon.closeCore(core);
    addon.destroyCore(core);
    socket.destroy();
    await socketClosed;
  }
}

async function expectRangeBeforeSpawn(options, label) {
  let runtimeCreations = 0;
  await assert.rejects(
    createSharedEngine({
      apiKey: "bounds-test-key",
      ...options,
      runtimeFactory() {
        runtimeCreations += 1;
        throw new Error(`runtimeFactory must not run for ${label}`);
      },
    }),
    (error) => error instanceof RangeError,
    `${label} should throw RangeError`,
  );
  assert.equal(runtimeCreations, 0, `${label} spawned runtime`);

  let runtimeStarts = 0;
  await assert.rejects(
    createFxEngine({
      backend: "native",
      nativeAddon: addonPath,
      home,
      workspaceRoot: home,
      apiKey: "bounds-test-key",
      ...options,
      onEvent(event) {
        if (event.type === "runtime.start") runtimeStarts += 1;
      },
    }),
    (error) => error instanceof RangeError && error.code !== "LIBFX_NATIVE_BACKPRESSURE",
    `${label} on native createFxEngine should throw RangeError`,
  );
  assert.equal(runtimeStarts, 0, `${label} emitted runtime.start`);
}

function makeExactFrameTools(targetFrameBytes, instructions = "") {
  const chunk = 60 * 1024;
  const tools = [];
  for (let i = 0; i < 120; i += 1) {
    tools.push(makeTool(i, { description: "a".repeat(chunk) }));
  }
  const padIndex = tools.length;
  tools.push(makeTool(padIndex, { description: "" }));
  const frameLen = () => {
    const descriptors = tools.map(({ name, description, inputSchema }) => ({ name, description, inputSchema }));
    return encoder.encode(JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: 1, clientCapabilities: { libfx: { tools: descriptors, instructions } } },
    })).length + 1;
  };
  let extra = padIndex + 1;
  while (targetFrameBytes - frameLen() > maxDescriptionBytes) {
    tools.push(makeTool(extra, { description: "a".repeat(chunk) }));
    extra += 1;
  }
  const gap = targetFrameBytes - frameLen();
  assert.ok(gap >= 0 && gap <= maxDescriptionBytes, `unexpected frame gap: ${gap}`);
  tools[padIndex].description = "b".repeat(gap);
  assert.equal(frameLen(), targetFrameBytes);
  return tools;
}

try {
  // 1. 1025 tools rejected (array, keyed object, sparse array) before spawning runtime.
  const tooMany = Array.from({ length: maxTools + 1 }, (_, i) => makeTool(i));
  await expectRangeBeforeSpawn({ tools: tooMany }, "1025 array tools");
  await expectRangeBeforeSpawn({ tools: makeKeyedTools(maxTools + 1) }, "1025 keyed tools");
  await expectRangeBeforeSpawn({ tools: new Array(1_000_000) }, "sparse 1e6 array tools");

  // Keyed object past 1024 must reject before reading tool getters.
  let getterReads = 0;
  const keyedWithGetters = {};
  for (let i = 0; i < maxTools + 1; i += 1) {
    Object.defineProperty(keyedWithGetters, `g_${i}`, {
      enumerable: true,
      get() { getterReads += 1; return makeTool(i); },
    });
  }
  await expectRangeBeforeSpawn({ tools: keyedWithGetters }, "1025 keyed getter tools");
  assert.equal(getterReads, 0, "oversized keyed tools must not read tool getters");

  // auto backend with inline Wasm bytes also rejects with RangeError before instantiating Wasm.
  await assert.rejects(
    createFxEngine({
      backend: "auto",
      nativeAddon: addonPath,
      wasm: new Uint8Array(0),
      home,
      workspaceRoot: home,
      apiKey: "bounds-test-key",
      tools: tooMany,
    }),
    (error) => error instanceof RangeError,
  );

  // 2. Raw ACP initialize against libfx.node: 1024 accepted, 1025 rejected (-32602).
  const rawOk = await rawInitialize(Array.from({ length: maxTools }, (_, i) => makeWireTool(i)));
  assert.equal(rawOk.id, 1);
  assert.ok(rawOk.result, `expected 1024 wire tools to initialize, got ${JSON.stringify(rawOk)}`);

  const rawTooMany = await rawInitialize(Array.from({ length: maxTools + 1 }, (_, i) => makeWireTool(i)));
  assert.equal(rawTooMany.id, 1);
  assert.equal(rawTooMany.error?.code, -32602, `expected -32602 for 1025 wire tools, got ${JSON.stringify(rawTooMany)}`);

  // 3. 1024 tools accepted cleanly through createFxEngine (array and keyed object).
  for (const tools of [
    Array.from({ length: maxTools }, (_, i) => makeTool(i)),
    makeKeyedTools(maxTools),
  ]) {
    const agent = await createFxEngine({
      backend: "native",
      nativeAddon: addonPath,
      home,
      workspaceRoot: home,
      apiKey: "bounds-test-key",
      tools,
    });
    await agent.close();
  }

  // 4. Description bounds: 64 KiB accepted; 64 KiB + 1, 65 KiB, and >64 KiB UTF-8 rejected.
  const exactDescAgent = await createFxEngine({
    backend: "native",
    nativeAddon: addonPath,
    home,
    workspaceRoot: home,
    apiKey: "bounds-test-key",
    tools: [makeTool(0, { description: "x".repeat(maxDescriptionBytes) })],
  });
  await exactDescAgent.close();

  await expectRangeBeforeSpawn({ tools: [makeTool(0, { description: "x".repeat(maxDescriptionBytes + 1) })] }, "64 KiB + 1 description");
  await expectRangeBeforeSpawn({ tools: [makeTool(0, { description: "x".repeat(65 * 1024) })] }, "65 KiB description");
  // 21846 * 3 = 65538 UTF-8 bytes, while UTF-16 length is 21846 <= 65536.
  const multiByteDesc = "\u20ac".repeat(21_846);
  assert.ok(multiByteDesc.length < maxDescriptionBytes && encoder.encode(multiByteDesc).length > maxDescriptionBytes);
  await expectRangeBeforeSpawn({ tools: [makeTool(0, { description: multiByteDesc })] }, "multibyte >64 KiB description");

  // 5. inputSchema bounds: 64 KiB accepted; 64 KiB + 1, 65 KiB, and >64 KiB UTF-8 rejected.
  const exactSchemaAgent = await createFxEngine({
    backend: "native",
    nativeAddon: addonPath,
    home,
    workspaceRoot: home,
    apiKey: "bounds-test-key",
    tools: [makeTool(0, { inputSchema: makeSchemaOfExactBytes(maxSchemaBytes) })],
  });
  await exactSchemaAgent.close();

  await expectRangeBeforeSpawn({ tools: [makeTool(0, { inputSchema: makeSchemaOfExactBytes(maxSchemaBytes + 1) })] }, "64 KiB + 1 inputSchema");
  await expectRangeBeforeSpawn({ tools: [makeTool(0, { inputSchema: makeSchemaOfExactBytes(65 * 1024) })] }, "65 KiB inputSchema");
  const multiByteSchema = makeSchemaOfExactBytes(maxSchemaBytes + 3, "\u20ac");
  assert.ok(JSON.stringify(multiByteSchema).length < maxSchemaBytes);
  await expectRangeBeforeSpawn({ tools: [makeTool(0, { inputSchema: multiByteSchema })] }, "multibyte >64 KiB inputSchema");

  // Non-serializable inputSchema via toJSON returning undefined stays TypeError.
  await assert.rejects(
    createSharedEngine({
      apiKey: "bounds-test-key",
      tools: [makeTool(0, { inputSchema: { toJSON() { return undefined; } } })],
      runtimeFactory() { throw new Error("must not spawn"); },
    }),
    (error) => error instanceof TypeError,
  );

  // 6. Aggregate initialize frame bounds: 150 * 60 KiB rejected before spawning runtime.
  const oversizedCatalog = Array.from({ length: 150 }, (_, i) => makeTool(i, { description: "x".repeat(60 * 1024) }));
  await expectRangeBeforeSpawn({ tools: oversizedCatalog }, "150 x 60 KiB descriptions");

  // JSON quote escaping doubles wire size: 75 * 60 KiB '"' is 4.5 MiB raw, ~9 MiB on wire.
  const escapedCatalog = Array.from({ length: 75 }, (_, i) => makeTool(i, { description: '"'.repeat(60 * 1024) }));
  await expectRangeBeforeSpawn({ tools: escapedCatalog }, "escaped >8 MiB initialize frame");

  // Exact 8 MiB initialize frame (including trailing newline) accepted; +1 byte rejected.
  const exactFrameTools = makeExactFrameTools(maxFrameBytes);
  const exactFrameAgent = await createFxEngine({
    backend: "native",
    nativeAddon: addonPath,
    home,
    workspaceRoot: home,
    apiKey: "bounds-test-key",
    tools: exactFrameTools,
  });
  await exactFrameAgent.close();

  const overByOneTools = makeExactFrameTools(maxFrameBytes + 1);
  await expectRangeBeforeSpawn({ tools: overByOneTools }, "8 MiB + 1 initialize frame");

  // Tools plus instructions crossing 8 MiB rejected before spawning runtime.
  const nearLimitTools = makeExactFrameTools(maxFrameBytes - 100);
  await expectRangeBeforeSpawn({ tools: nearLimitTools, instructions: "i".repeat(200) }, "tools + instructions >8 MiB");

  // 7. Fixed-seed outside fuzz over tool counts and UTF-8 description/schema sizes.
  let state = 0x1024cafe >>> 0;
  const nextU32 = () => {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    return state >>> 0;
  };
  for (let trial = 0; trial < 20; trial += 1) {
    const count = trial % 5 === 0 ? maxTools + (nextU32() % 4) + 1 : 1 + (nextU32() % 4);
    const descBytes = count <= maxTools && trial % 3 === 0 ? maxDescriptionBytes + 1 + (nextU32() % 64) : nextU32() % 256;
    const schemaBytes = count <= maxTools && descBytes <= maxDescriptionBytes && trial % 3 === 1
      ? maxSchemaBytes + 1 + (nextU32() % 64)
      : 64 + (nextU32() % 128);
    const tools = Array.from({ length: count }, (_, i) => makeTool(i, {
      description: i === 0 ? "z".repeat(descBytes) : "z",
      inputSchema: i === 0 ? makeSchemaOfExactBytes(schemaBytes) : { type: "object" },
    }));
    const shouldReject = count > maxTools || descBytes > maxDescriptionBytes || schemaBytes > maxSchemaBytes;
    let spawns = 0;
    const sentinel = new Error("reached runtimeFactory");
    await assert.rejects(
      createSharedEngine({
        apiKey: "bounds-test-key",
        tools,
        runtimeFactory() { spawns += 1; throw sentinel; },
      }),
      (error) => (shouldReject ? error instanceof RangeError : error === sentinel),
      `fuzz trial ${trial} (count=${count}, descBytes=${descBytes}, schemaBytes=${schemaBytes})`,
    );
    assert.equal(spawns, shouldReject ? 0 : 1, `fuzz trial ${trial} spawn count`);
  }

  // Proxy array whose length coerces differently on repeated reads must coerce once.
  let lenCalls = 0;
  let proxyReads = 0;
  const shiftingLength = new Proxy([], {
    get(target, prop, receiver) {
      if (prop === "length") return { valueOf() { lenCalls += 1; return lenCalls === 1 ? 1 : 1025; } };
      if (typeof prop === "string" && /^\d+$/.test(prop)) {
        proxyReads += 1;
        return { name: `p${prop}`, description: "ok", inputSchema: { type: "object" }, execute: () => "ok" };
      }
      return Reflect.get(target, prop, receiver);
    },
  });
  let proxySpawns = 0;
  const proxySentinel = new Error("stop-after-normalize");
  await assert.rejects(
    createSharedEngine({ apiKey: "bounds-test-key", tools: shiftingLength, runtimeFactory() { proxySpawns += 1; throw proxySentinel; } }),
    (error) => error === proxySentinel,
  );
  assert.equal(lenCalls, 1, "Proxy array length must be coerced only once");
  assert.equal(proxyReads, 1, "Proxy array must not read past coerced length");
  assert.equal(proxySpawns, 1);

  console.log("native host tools bounds passed");
} finally {
  await rm(home, { recursive: true, force: true });
}
