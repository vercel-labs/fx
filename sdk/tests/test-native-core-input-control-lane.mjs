#!/usr/bin/env node
// Verifies that the native input queue reserves bounded FIFO headroom above
// 8 MiB for single control frames without accepting oversized, malformed,
// multi-frame, or non-control writes, and checks the matching Wasm behavior.
//
//   node sdk/tests/test-native-core-input-control-lane.mjs [libfx.node]
//   node --experimental-wasm-jspi sdk/tests/test-native-core-input-control-lane.mjs wasm [fx-core.wasm]
import { strict as assert } from "node:assert";
import { mkdtempSync, rmSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, createMemoryPersistence, supportsJspi } from "../node.js";
import { instantiate } from "../wasm-runtime.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const repoRoot = resolve(scriptDir, "../..");
const mode = process.argv[2] === "wasm" ? "wasm" : "native";
const MAX_INPUT_BYTES = 8 * 1024 * 1024;
const MAX_CONTROL_BYTES = 512 * 1024;
// Each "{}\n" produces a 76-byte -32600 reply; 130,000 (~9.88 MiB) overflows the
// 8 MiB output queue and blocks the native reader thread on OutputQueue.write.
const OUTPUT_FILL_BURST = Buffer.from("{}\n".repeat(130_000));
const NEWLINE_PADS = [1024 * 1024, 256 * 1024, 64 * 1024, 16 * 1024, 4096, 1024, 256, 64, 16, 4, 1].map(
  (size) => Buffer.alloc(size, 0x0a),
);
const ONE_NEWLINE = Buffer.from("\n");
const MODEL = "native/test-model";
const CONTROL_METHODS = [
  "session/cancel",
  "$/cancel_request",
  "libfx/steer",
  "libfx/withdraw",
  "libfx/yield",
  "libfx/handoff",
  "libfx/snapshot",
];

const deadline = setTimeout(() => {
  console.error(`input control lane test (${mode}) timed out`);
  process.exit(1);
}, 25_000);
deadline.unref();

const root = mkdtempSync(resolve(tmpdir(), "libfx-input-control-"));
let passed = 0;
const failures = [];

async function run(name, fn) {
  try {
    await fn();
    passed += 1;
    console.log(`ok - ${name}`);
  } catch (error) {
    failures.push({ name, error });
    console.error(`FAIL - ${name}: ${error?.stack || error}`);
  }
}

function makeRng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function deferred() {
  let resolvePromise;
  let rejectPromise;
  const promise = new Promise((res, rej) => {
    resolvePromise = res;
    rejectPromise = rej;
  });
  return { promise, resolve: resolvePromise, reject: rejectPromise };
}

function withTimeout(promise, ms, label) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_res, rej) => {
      timer = setTimeout(() => rej(new Error(`timed out after ${ms}ms: ${label}`)), ms);
    }),
  ]).finally(() => clearTimeout(timer));
}

const pause = (ms) => new Promise((res) => setTimeout(res, ms));
const frameBuf = (obj) => Buffer.from(`${JSON.stringify(obj)}\n`);

function isBackpressure(error) {
  return error?.code === "LIBFX_NATIVE_BACKPRESSURE";
}

function paddedResponse(id, totalBytes) {
  const prefix = `{"jsonrpc":"2.0","id":${id},"result":{"content":"`;
  const suffix = '","isError":false}}\n';
  const pad = totalBytes - prefix.length - suffix.length;
  assert.ok(pad >= 0, `totalBytes ${totalBytes} too small for response envelope`);
  return Buffer.from(`${prefix}${"x".repeat(pad)}${suffix}`);
}

function paddedControl(method, sessionId, totalBytes, extra = {}) {
  const base = { jsonrpc: "2.0", method, params: { sessionId, ...extra, pad: "" } };
  const empty = Buffer.byteLength(`${JSON.stringify(base)}\n`);
  const pad = totalBytes - empty;
  assert.ok(pad >= 0, `totalBytes ${totalBytes} too small for ${method} envelope`);
  base.params.pad = "p".repeat(pad);
  const buf = frameBuf(base);
  assert.equal(buf.length, totalBytes);
  return buf;
}

function makeControlFrame(method, sessionId, id = 1000) {
  switch (method) {
    case "session/cancel":
      return frameBuf({ jsonrpc: "2.0", method, params: { sessionId } });
    case "$/cancel_request":
      return frameBuf({ jsonrpc: "2.0", method, params: { requestId: id } });
    case "libfx/steer":
      return frameBuf({ jsonrpc: "2.0", id, method, params: { sessionId, id: `st-${id}`, text: "pivot" } });
    case "libfx/withdraw":
      return frameBuf({ jsonrpc: "2.0", id, method, params: { sessionId, id: `st-${id}` } });
    case "libfx/yield":
    case "libfx/handoff":
      return frameBuf({ jsonrpc: "2.0", id, method, params: { sessionId } });
    case "libfx/snapshot":
      return frameBuf({ jsonrpc: "2.0", id, method, params: { sessionId, checkpointMeta: {} } });
    default:
      throw new Error(`unknown method ${method}`);
  }
}

function fillNewlinesToCap(addon, core) {
  let written = 0;
  for (const pad of NEWLINE_PADS) {
    for (;;) {
      try {
        addon.writeCore(core, pad);
        written += pad.length;
      } catch (error) {
        assert.ok(isBackpressure(error), `unexpected error filling input queue: ${error}`);
        break;
      }
    }
  }
  return written;
}

// Minimum bytes of OUTPUT_FILL_BURST the reader must pull before the 8 MiB
// output queue can overflow (each 3-byte "{}\n" emits a 76-byte error reply).
const MIN_PARK_DRAIN_BYTES = Math.floor((8 * 1024 * 1024) / 76) * 3;

// Parks the native core reader thread inside OutputQueue.write and saturates
// InputQueue to exact MAX_INPUT_BYTES (8,388,608) with `leadingFrames` placed
// immediately after the output-filling burst, leaving zero bytes of regular space.
async function parkAndSaturateInput(addon, core, leadingFrames = [], timeoutMs = 15000, minDrainBytes = MIN_PARK_DRAIN_BYTES) {
  addon.writeCore(core, OUTPUT_FILL_BURST);
  let totalWritten = OUTPUT_FILL_BURST.length;
  for (const frame of leadingFrames) {
    addon.writeCore(core, frame);
    totalWritten += frame.length;
  }
  const stopAt = Date.now() + timeoutMs;
  let stable = 0;
  while (Date.now() < stopAt) {
    totalWritten += fillNewlinesToCap(addon, core);
    await pause(20);
    try {
      addon.writeCore(core, ONE_NEWLINE);
      totalWritten += 1;
      stable = 0;
    } catch (error) {
      assert.ok(isBackpressure(error), `unexpected error probing input cap: ${error}`);
      if (totalWritten - MAX_INPUT_BYTES >= minDrainBytes) {
        stable += 1;
        if (stable >= 4) return;
      }
    }
  }
  throw new Error(`timed out waiting for native reader to park at full output queue (drained=${totalWritten - MAX_INPUT_BYTES})`);
}

function createCoreHarness(addon) {
  const core = addon.createCore({
    apiKey: "control-lane-test-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    home: root,
    workspaceRoot: root,
  });
  let nextId = 1;
  let buffered = "";
  let parseErrors = 0;
  const answers = new Map();
  const fetches = [];

  function pump() {
    for (;;) {
      const fetchReq = addon.takeCoreFetch(core);
      if (!fetchReq) break;
      fetches.push({
        meta: JSON.parse(fetchReq.request.toString("utf8")),
        body: fetchReq.body,
      });
    }
    for (;;) {
      const chunk = addon.drainCore(core);
      if (!chunk.length) break;
      buffered += chunk.toString("utf8");
      const lines = buffered.split("\n");
      buffered = lines.pop();
      for (const line of lines) {
        if (!line) continue;
        // Skip fast over the "{}\n" burst replies without parsing 130k objects.
        if (line.startsWith('{"jsonrpc":"2.0","id":null,"error":{"code":-32600,')) continue;
        const msg = JSON.parse(line);
        if (msg.error?.code === -32700) parseErrors += 1;
        if (msg.id !== undefined && msg.id !== null && !msg.method) {
          answers.set(msg.id, msg);
        }
      }
    }
  }

  async function waitFor(pred, label, ms = 8000) {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      pump();
      const val = pred();
      if (val) return val;
      await pause(2);
    }
    pump();
    const val = pred();
    if (val) return val;
    throw new Error(`timed out waiting for ${label}`);
  }

  function send(obj) {
    const id = obj.id ?? nextId++;
    addon.writeCore(core, frameBuf({ jsonrpc: "2.0", ...obj, id }));
    return id;
  }

  async function request(method, params = {}) {
    const id = send({ method, params });
    return waitFor(() => answers.get(id), `${method} reply`);
  }

  async function initSession(sessionId = `sess-${nextId}`) {
    const init = await request("initialize", { protocolVersion: 1, clientCapabilities: { libfx: {} } });
    assert.ok(init.result, `initialize failed: ${JSON.stringify(init)}`);
    const created = await request("libfx/new", { sessionId });
    assert.ok(created.result?.sessionId, `libfx/new failed: ${JSON.stringify(created)}`);
    return created.result.sessionId;
  }

  function answerCatalog(catalog) {
    const body = Buffer.from(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] }));
    addon.startCoreFetchResponse(core, catalog.meta.handle, 200);
    addon.pushCoreFetchResponse(core, catalog.meta.handle, body);
    addon.finishCoreFetch(core, catalog.meta.handle);
  }

  return {
    core,
    pump,
    waitFor,
    send,
    request,
    initSession,
    answerCatalog,
    answers,
    fetches,
    get parseErrors() { return parseErrors; },
    destroy: () => addon.destroyCore(core),
  };
}

async function runNative() {
  const addonPath = resolve(process.argv[2] || resolve(repoRoot, "zig-out/lib/libfx.node"));
  const addon = createRequire(import.meta.url)(addonPath);

  await run("all control methods succeed behind a full 8 MiB input queue and reach the core", async () => {
    const h = createCoreHarness(addon);
    try {
      const sessionId = await h.initSession("all-controls");
      const promptId = h.send({ method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "run" }] } });
      const catalog = await h.waitFor(() => h.fetches.find((f) => f.meta.method === "GET"), "catalog fetch");
      h.answerCatalog(catalog);
      await h.waitFor(() => h.fetches.find((f) => f.meta.method === "POST"), "stalled model POST");

      // Queue two 3.5 MiB ignored tool responses behind the output-fill burst and saturate to exact 8 MiB.
      await parkAndSaturateInput(addon, h.core, [
        paddedResponse(90001, 3.5 * 1024 * 1024),
        paddedResponse(90002, 3.5 * 1024 * 1024),
      ]);

      // Regular writes are rejected at exact 8 MiB.
      assert.throws(() => addon.writeCore(h.core, paddedResponse(90003, 128)), isBackpressure);
      assert.throws(
        () => addon.writeCore(h.core, frameBuf({ jsonrpc: "2.0", id: 200, method: "session/prompt", params: { sessionId, prompt: [] } })),
        isBackpressure,
      );
      assert.throws(
        () => addon.writeCore(h.core, frameBuf({ jsonrpc: "2.0", id: 201, method: "initialize", params: {} })),
        isBackpressure,
      );

      // Every control method fits in the reserved headroom.
      const steerId = 501;
      const withdrawId = 502;
      const yieldId = 503;
      const handoffId = 504;
      const snapshotId = 505;
      const cancelReqId = 506;
      const reorderedId = 507;
      addon.writeCore(h.core, makeControlFrame("libfx/steer", sessionId, steerId));
      addon.writeCore(h.core, makeControlFrame("libfx/withdraw", sessionId, withdrawId));
      addon.writeCore(h.core, makeControlFrame("libfx/yield", sessionId, yieldId));
      addon.writeCore(h.core, makeControlFrame("libfx/handoff", sessionId, handoffId));
      addon.writeCore(h.core, makeControlFrame("libfx/snapshot", sessionId, snapshotId));
      addon.writeCore(h.core, makeControlFrame("$/cancel_request", sessionId, promptId));
      addon.writeCore(h.core, frameBuf({ jsonrpc: "2.0", id: cancelReqId, method: "session/cancel", params: { sessionId } }));
      // Empty write remains a no-op while headroom is occupied.
      addon.writeCore(h.core, Buffer.alloc(0));
      // Reordered JSON keys with whitespace still qualify.
      addon.writeCore(h.core, Buffer.from(`{ "params": {"sessionId":"${sessionId}"}, "id": ${reorderedId}, "method": "libfx/yield", "jsonrpc": "2.0" }\n`));

      // Drain output and confirm the prompt cancels and every reply arrives intact.
      const promptReply = await h.waitFor(() => h.answers.get(promptId), "prompt reply after cancel", 10_000);
      assert.equal(promptReply.result?.stopReason, "cancelled", `unexpected prompt reply: ${JSON.stringify(promptReply)}`);
      for (const id of [steerId, withdrawId, yieldId, handoffId, snapshotId, cancelReqId, reorderedId]) {
        assert.ok(await h.waitFor(() => h.answers.get(id), `reply for ${id}`, 8000));
      }
      assert.equal(h.parseErrors, 0, "no JSON frame may be split or corrupted");
    } finally {
      h.destroy();
    }
  });

  await run("maximum 64 KiB escaped steer plus cancel fit behind exact 8 MiB", async () => {
    const h = createCoreHarness(addon);
    try {
      const sessionId = await h.initSession("big-steer");
      const promptId = h.send({ method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "run" }] } });
      const catalog = await h.waitFor(() => h.fetches.find((f) => f.meta.method === "GET"), "catalog fetch");
      h.answerCatalog(catalog);
      await h.waitFor(() => h.fetches.find((f) => f.meta.method === "POST"), "stalled model POST");

      await parkAndSaturateInput(addon, h.core);
      const escapedSteer = frameBuf({
        jsonrpc: "2.0",
        id: 601,
        method: "libfx/steer",
        params: { sessionId, id: "big-steer", text: "\x01".repeat(64 * 1024) },
      });
      assert.ok(escapedSteer.length > 384 * 1024 && escapedSteer.length < MAX_CONTROL_BYTES);
      addon.writeCore(h.core, escapedSteer);
      addon.writeCore(h.core, makeControlFrame("session/cancel", sessionId));

      const reply = await h.waitFor(() => h.answers.get(promptId), "prompt cancel reply", 10_000);
      assert.equal(reply.result?.stopReason, "cancelled");
      assert.ok(await h.waitFor(() => h.answers.get(601), "big steer reply", 8000));
      assert.equal(h.parseErrors, 0);
    } finally {
      h.destroy();
    }
  });

  await run("non-control, nested-method, malformed, multi-frame, and oversized writes stay rejected at 8 MiB", async () => {
    const h = createCoreHarness(addon);
    try {
      const sessionId = await h.initSession("rejections");
      await parkAndSaturateInput(addon, h.core);

      const rejected = [
        ["prompt embedding cancel string", frameBuf({ jsonrpc: "2.0", id: 1, method: "session/prompt", params: { text: '"method":"session/cancel"' } })],
        ["nested params.method before real method", frameBuf({ jsonrpc: "2.0", id: 2, params: { method: "session/cancel" }, method: "session/prompt" })],
        ["duplicate method cancel then prompt", Buffer.from('{"jsonrpc":"2.0","id":3,"method":"session/cancel","method":"session/prompt"}\n')],
        ["duplicate method prompt then cancel", Buffer.from('{"jsonrpc":"2.0","id":4,"method":"session/prompt","method":"session/cancel"}\n')],
        ["escaped duplicate method key", Buffer.from('{"jsonrpc":"2.0","id":5,"method":"session/cancel","\\u006dethod":"session/prompt"}\n')],
        ["batched cancel plus prompt", Buffer.concat([makeControlFrame("session/cancel", sessionId), frameBuf({ jsonrpc: "2.0", id: 6, method: "session/prompt", params: {} })])],
        ["unterminated cancel frame", Buffer.from(`{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"${sessionId}"}}`)],
        ["trailing byte after newline", Buffer.from(`{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"${sessionId}"}}\n `)],
        ["mixed method and result", Buffer.from('{"jsonrpc":"2.0","id":7,"method":"session/cancel","result":{}}\n')],
        ["deeply nested cancel", Buffer.from(`{"jsonrpc":"2.0","method":"session/cancel","params":{"a":${"[".repeat(300)}${"]".repeat(300)}}}\n`)],
        ["invalid json", Buffer.from('{"method":"session/cancel",\n')],
        ["bare newline", Buffer.from("\n")],
        ["non-string method", Buffer.from('{"jsonrpc":"2.0","id":8,"method":123}\n')],
        ["array frame", Buffer.from('[{"jsonrpc":"2.0","method":"session/cancel"}]\n')],
        ["oversized control frame 512 KiB + 1", paddedControl("session/cancel", sessionId, MAX_CONTROL_BYTES + 1)],
        ["oversized control frame 8 MiB + 1", paddedControl("session/cancel", sessionId, MAX_INPUT_BYTES + 1)],
        ["regular follow_up", frameBuf({ jsonrpc: "2.0", id: 9, method: "libfx/follow_up", params: { sessionId, id: "f1", text: "next" } })],
        ["regular response", frameBuf({ jsonrpc: "2.0", id: 10, result: { content: "ok", isError: false } })],
        ["empty response", frameBuf({ jsonrpc: "2.0", id: 11, result: {} })],
      ];

      for (const [label, buf] of rejected) {
        assert.throws(() => addon.writeCore(h.core, buf), isBackpressure, `expected rejection for: ${label}`);
      }

      // A genuine control frame still fits because none of the rejected frames consumed headroom.
      addon.writeCore(h.core, makeControlFrame("session/cancel", sessionId));
    } finally {
      h.destroy();
    }
  });

  await run("control headroom is strictly bounded at 8 MiB + 512 KiB", async () => {
    const h = createCoreHarness(addon);
    try {
      const sessionId = await h.initSession("cap-exact");
      await parkAndSaturateInput(addon, h.core);
      // Fill exact 512 KiB using two 256 KiB control frames.
      addon.writeCore(h.core, paddedControl("session/cancel", sessionId, MAX_CONTROL_BYTES / 2));
      addon.writeCore(h.core, paddedControl("session/cancel", sessionId, MAX_CONTROL_BYTES / 2));
      // Even the smallest valid control frame is rejected once the headroom is full.
      assert.throws(() => addon.writeCore(h.core, makeControlFrame("session/cancel", sessionId)), isBackpressure);
      assert.throws(() => addon.writeCore(h.core, paddedResponse(93002, 128)), isBackpressure);
    } finally {
      h.destroy();
    }

    const h2 = createCoreHarness(addon);
    try {
      const sessionId = await h2.initSession("cap-small");
      await parkAndSaturateInput(addon, h2.core);
      const small = makeControlFrame("session/cancel", sessionId);
      let accepted = 0;
      for (;;) {
        try {
          addon.writeCore(h2.core, small);
          accepted += small.length;
        } catch (error) {
          assert.ok(isBackpressure(error), `unexpected error: ${error}`);
          break;
        }
      }
      assert.ok(accepted > 0 && accepted <= MAX_CONTROL_BYTES, `accepted=${accepted}`);
      assert.ok(MAX_CONTROL_BYTES - accepted < small.length, `leftover=${MAX_CONTROL_BYTES - accepted}`);
    } finally {
      h2.destroy();
    }
  });

  await run("FIFO order holds: cancel queued in headroom after a 7 MiB prompt cancels that prompt", async () => {
    const h = createCoreHarness(addon);
    try {
      const sessionId = await h.initSession("fifo-session");
      const promptId = 777;
      const promptPrefix = `{"jsonrpc":"2.0","id":${promptId},"method":"session/prompt","params":{"sessionId":"${sessionId}","prompt":[{"type":"text","text":"`;
      const promptSuffix = '"}]}}\n';
      const bigPrompt = Buffer.from(`${promptPrefix}${"a".repeat(7 * 1024 * 1024)}${promptSuffix}`);

      // Queue the 7 MiB prompt behind the output-fill burst, then saturate to exact 8 MiB.
      await parkAndSaturateInput(addon, h.core, [bigPrompt]);
      // Queue session/cancel into the control headroom; it must execute AFTER the 7 MiB prompt.
      addon.writeCore(h.core, frameBuf({ jsonrpc: "2.0", id: 778, method: "session/cancel", params: { sessionId } }));

      // Drain output; answer catalog GET if the worker reaches it before observing cancel.
      const answeredFetches = new Set();
      const reply = await h.waitFor(() => {
        for (const f of h.fetches) {
          if (f.meta.method === "GET" && !answeredFetches.has(f.meta.handle)) {
            answeredFetches.add(f.meta.handle);
            h.answerCatalog(f);
          }
        }
        return h.answers.get(promptId);
      }, "fifo prompt reply", 10_000);
      assert.equal(reply.result?.stopReason, "cancelled", `prompt was not cancelled (FIFO broken): ${JSON.stringify(reply)}`);
      const cancelReply = await h.waitFor(() => h.answers.get(778), "fifo cancel reply", 5000);
      assert.equal(cancelReply.result, null);
      assert.equal(h.parseErrors, 0);
    } finally {
      h.destroy();
    }
  });

  await run("single 8 MiB prompt accepted and immediate cancel succeeds when queue stays full", async () => {
    const h = createCoreHarness(addon);
    try {
      const sessionId = await h.initSession("exact-8m");
      // Confirm an exact 8 MiB - 1 regular payload followed by 1 newline is accepted on an empty queue.
      const almostFull = paddedResponse(94001, MAX_INPUT_BYTES - 1);
      addon.writeCore(h.core, almostFull);
      addon.writeCore(h.core, ONE_NEWLINE);
      // Confirm an 8 MiB + 1 write is still rejected even when empty.
      assert.throws(() => addon.writeCore(h.core, paddedResponse(94002, MAX_INPUT_BYTES + 1)), isBackpressure);
      // Park at exact 8 MiB, then confirm cancel still succeeds.
      await parkAndSaturateInput(addon, h.core);
      addon.writeCore(h.core, frameBuf({ jsonrpc: "2.0", id: 779, method: "session/cancel", params: { sessionId } }));
      const cancelReply = await h.waitFor(() => h.answers.get(779), "cancel reply", 8000);
      assert.equal(cancelReply.result, null);
    } finally {
      h.destroy();
    }
  });

  await run("fixed-seed randomized writes preserve headroom and framing invariants (20 trials)", async () => {
    const rng = makeRng(0x5eedc0de);
    const runTrial = async (trial, plan) => {
      const h = createCoreHarness(addon);
      try {
        const sessionId = await h.initSession(`fuzz-${trial}`);
        await parkAndSaturateInput(addon, h.core);
        let controlUsed = 0;
        for (let step = 0; step < plan.length; step += 1) {
          const item = plan[step];
          if (item.type === "control") {
            const buf = paddedControl(item.method, sessionId, item.size, { id: `r-${trial}-${step}`, requestId: step + 1, text: "hi" });
            const shouldFit = buf.length <= MAX_CONTROL_BYTES && controlUsed + buf.length <= MAX_CONTROL_BYTES;
            if (shouldFit) {
              addon.writeCore(h.core, buf);
              controlUsed += buf.length;
            } else {
              assert.throws(() => addon.writeCore(h.core, buf), isBackpressure, `trial=${trial} step=${step} over-cap`);
            }
          } else if (item.type === "normal") {
            assert.throws(() => addon.writeCore(h.core, paddedResponse(96000 + step, item.size)), isBackpressure, `trial=${trial} step=${step} normal`);
          } else {
            const embedded = frameBuf({ jsonrpc: "2.0", id: step, method: "session/prompt", params: { text: `"method":"${item.method}"` } });
            assert.throws(() => addon.writeCore(h.core, embedded), isBackpressure, `trial=${trial} step=${step} embedded`);
          }
        }
        assert.ok(controlUsed <= MAX_CONTROL_BYTES);
      } finally {
        h.destroy();
      }
    };
    const plans = Array.from({ length: 20 }, () =>
      Array.from({ length: 30 }, (_, step) => {
        const kind = rng();
        if (kind < 0.45) {
          return { type: "control", method: CONTROL_METHODS[Math.floor(rng() * CONTROL_METHODS.length)], size: 128 + Math.floor(rng() * 64 * 1024) };
        }
        if (kind < 0.8) return { type: "normal", size: 128 + Math.floor(rng() * 4096) };
        return { type: "embedded", method: CONTROL_METHODS[step % CONTROL_METHODS.length] };
      }),
    );
    for (let i = 0; i < plans.length; i += 1) {
      await runTrial(i, plans[i]);
    }
  });

  await run("createFxEngine turn.cancel succeeds under unread output backpressure and saturated 8 MiB input", async () => {
    let coreHandle = null;
    let holdControl = false;
    const pressure = deferred();
    const wrappedAddon = new Proxy(addon, {
      get(target, prop) {
        const value = Reflect.get(target, prop);
        if (typeof value !== "function") return value;
        if (prop === "createCore") {
          return (...args) => {
            coreHandle = value.apply(target, args);
            return coreHandle;
          };
        }
        if (prop === "drainCoreControl") {
          return (...args) => (holdControl ? Buffer.alloc(0) : value.apply(target, args));
        }
        return value.bind(target);
      },
    });
    const pad248 = "d".repeat(248);
    const makeUniqueChunk = (index) => {
      const lines = [];
      for (let i = 0; i < 64; i += 1) lines.push(`${(index * 64 + i).toString(36).padStart(7, "0")}${pad248}\n`);
      return `data: ${JSON.stringify({ type: "text-delta", delta: lines.join("") })}\n\n`;
    };
    const sseBytes = new TextEncoder().encode(Array.from({ length: 256 }, (_, i) => makeUniqueChunk(i)).join(""));
    const agent = await createFxEngine({
      nativeAddon: wrappedAddon,
      backend: "native",
      home: root,
      workspaceRoot: root,
      apiKey: "engine-control-lane-key",
      gatewayChatUrl: "http://127.0.0.1:9/chat",
      model: MODEL,
      persistence: createMemoryPersistence(),
      onEvent(event) {
        if (event.type === "output.backpressure") pressure.resolve();
      },
      fetch(_url, init) {
        if (init.method === "GET") {
          return Response.json({ object: "list", data: [{ id: MODEL, type: "language" }] });
        }
        const body = new ReadableStream({
          start(controller) {
            controller.enqueue(sseBytes);
            init.signal.addEventListener("abort", () => {
              try { controller.error(new DOMException("aborted", "AbortError")); } catch {}
            }, { once: true });
          },
        });
        return new Response(body, { status: 200, headers: { "content-type": "text/event-stream" } });
      },
    });
    let succeeded = false;
    try {
      // Intentionally do not iterate `turn` so unread events trigger output.backpressure.
      const turn = agent.prompt("stream");
      turn.result.catch(() => {});
      await withTimeout(pressure.promise, 6000, "output.backpressure");
      // With drainOutput paused, also pause control-lane draining so OUTPUT_FILL_BURST parks the reader thread.
      holdControl = true;
      await parkAndSaturateInput(addon, coreHandle, [paddedResponse(97001, 4 * 1024 * 1024)], 15000);
      assert.throws(() => addon.writeCore(coreHandle, paddedResponse(97002, 128)), isBackpressure);
      // turn.cancel() must resume output and queue session/cancel without throwing LIBFX_NATIVE_BACKPRESSURE.
      holdControl = false;
      assert.doesNotThrow(() => turn.cancel());
      const result = await withTimeout(turn.result, 12_000, "engine cancelled turn");
      assert.equal(result.stopReason, "cancelled");
      await withTimeout(agent.close(), 8000, "engine close");
      succeeded = true;
    } finally {
      holdControl = false;
      if (!succeeded && coreHandle) {
        try { addon.abortCoreFetch(coreHandle); } catch {}
        try { addon.closeCore(coreHandle); } catch {}
      }
      if (!succeeded) await withTimeout(agent.close().catch(() => {}), 2000, "engine close cleanup").catch(() => {});
    }
  });
}

async function runWasm() {
  if (!supportsJspi()) {
    throw new Error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi");
  }
  const wasmPath = resolve(process.argv[3] || resolve(repoRoot, "zig-out/bin/fx-core.wasm"));
  const wasmBytes = await readFile(wasmPath);

  await run("wasm stdin queue accepts control frames behind 8 MiB of normal input without backpressure", async () => {
    const rt = await instantiate({
      wasm: wasmBytes,
      args: ["acp"],
      env: { HOME: root, AI_GATEWAY_API_KEY: "wasm-control-lane-key" },
    });
    const received = [];
    rt.setLineHandler((msg) => received.push(msg));
    try {
      // Wasm ByteQueue has no 8 MiB cap; queueing 8 MiB plus every control frame must succeed.
      rt.write(`${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: { libfx: {} } } })}\n`);
      rt.write(paddedResponse(98001, MAX_INPUT_BYTES).toString("utf8"));
      for (let i = 0; i < CONTROL_METHODS.length; i += 1) {
        assert.doesNotThrow(() => rt.write(makeControlFrame(CONTROL_METHODS[i], "wasm-sess", 800 + i).toString("utf8")));
      }
      const end = Date.now() + 8000;
      while (!received.some((m) => m.id === 1) && Date.now() < end) await pause(5);
      assert.ok(received.some((m) => m.id === 1 && m.result), `wasm core did not answer initialize: ${JSON.stringify(received.slice(0, 3))}`);
    } finally {
      rt.closeStdin();
      await withTimeout(rt.exited, 5000, "wasm runtime exit");
    }
  });

  await run("wasm createFxEngine cancels a near-8 MiB prompt and accepts yield without backpressure", async () => {
    const fetchStarted = deferred();
    const agent = await createFxEngine({
      backend: "wasm",
      wasm: wasmBytes,
      apiKey: "wasm-control-lane-key",
      model: MODEL,
      persistence: createMemoryPersistence(),
      fetch: (_url, init) => {
        if (init.method === "GET") {
          return Response.json({ object: "list", data: [{ id: MODEL, type: "language" }] });
        }
        fetchStarted.resolve();
        return new Promise((_res, rej) => {
          init.signal.addEventListener("abort", () => rej(new DOMException("aborted", "AbortError")), { once: true });
        });
      },
    });
    try {
      const turn = agent.prompt("a".repeat(MAX_INPUT_BYTES - 4096));
      await withTimeout(fetchStarted.promise, 10_000, "wasm POST started");
      await withTimeout(turn.yield(), 5000, "wasm yield");
      assert.doesNotThrow(() => turn.cancel());
      const result = await withTimeout(turn.result, 10_000, "wasm cancelled turn");
      assert.equal(result.stopReason, "cancelled");
    } finally {
      await withTimeout(agent.close(), 5000, "wasm engine close");
    }
  });
}

if (mode === "wasm") await runWasm();
else await runNative();

rmSync(root, { recursive: true, force: true });
clearTimeout(deadline);
if (failures.length > 0) {
  console.error(`${failures.length} failed, ${passed} passed (${mode})`);
  process.exit(1);
}
console.log(`input control lane passed (${passed} checks, ${mode})`);
