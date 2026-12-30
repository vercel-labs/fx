#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, createFxEngine, memory, supportsJspi } from "../node.js";
import { createFxEngine as createWasmSdkEngine } from "../fx-sdk.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const backend = process.argv[2] || "native";
if (backend !== "native" && backend !== "wasm") throw new Error("usage: test-host-tool-permission.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) { console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi"); process.exit(2); }

const nativeAddon = process.env.LIBFX_NATIVE_ADDON || resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasmPath = process.env.LIBFX_CORE_WASM || resolve(scriptDir, "../../zig-out/bin/fx-core.wasm");
const backendOpts = backend === "native" ? { backend, nativeAddon } : { backend, wasm: await readFile(wasmPath) };
const catalog = { object: "list", data: [{ id: "sdk/tool-model", type: "language", tags: ["tool-use"] }] };
const decoder = new TextDecoder();
const unhandled = [];
const onUnhandled = (err) => unhandled.push(err);
process.on("unhandledRejection", onUnhandled);

const flushTicks = async () => { await new Promise(setImmediate); await new Promise(setImmediate); };
const deferred = () => { let resolve, reject; return { promise: new Promise((a, b) => { resolve = a; reject = b; }), resolve, reject }; };
const withTimeout = async (promise, label, ms = 5000) => {
  let timer;
  try { return await Promise.race([promise, new Promise((_, rej) => { timer = setTimeout(() => rej(new Error(`${label} timed out`)), ms); })]); }
  finally { clearTimeout(timer); }
};
const sse = (...events) => new Response([...events.map((e) => `data: ${JSON.stringify(e)}\n\n`), "data: [DONE]\n\n"].join(""), { headers: { "content-type": "text/event-stream" } });
const finish = (r) => ({ type: "finish", finishReason: { unified: r, raw: r } });
const toolResults = (body) => body.prompt.flatMap((m) => (Array.isArray(m.content) ? m.content : [])).filter((p) => p.type === "tool-result");
const makeGateway = () => {
  let next = null;
  const bodies = [];
  return {
    bodies,
    set: (calls) => { next = calls; },
    async fetch(_url, init = {}) {
      if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(catalog);
      bodies.push(JSON.parse(typeof init.body === "string" ? init.body : decoder.decode(init.body)));
      const calls = next; next = null;
      return calls !== null
        ? sse(...calls.map((c) => ({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input })), finish("tool-calls"))
        : sse({ type: "text-delta", delta: "ok" }, finish("stop"));
    },
  };
};
const makeTool = (name, calls) => ({
  name, description: name, idempotent: false, inputSchema: { type: "object", additionalProperties: true },
  execute(input, ctx) { calls.push({ name, id: ctx.executionId, input: structuredClone(input) }); return "done"; },
});
const openEngine = (opts) => createFxEngine({ ...backendOpts, apiKey: "test-key", model: "sdk/tool-model", ...opts });
const withHarness = async (names, extra, fn) => {
  const calls = [];
  const gw = makeGateway();
  const engine = await openEngine({ fetch: gw.fetch, tools: names.map((n) => makeTool(n, calls)), ...extra });
  try { return await fn({ engine, gw, calls }); } finally { await withTimeout(engine.close().catch(() => {}), "engine close"); }
};
const runTurn = (turn, label) => withTimeout((async () => { const events = []; for await (const e of turn) events.push(e); return { result: await turn.result, events }; })(), label);
const ask = (target, gw, label, planned, opts) => { gw.set(planned); return runTurn(target.prompt(label, opts), label); };
const isPermTypeError = (e) => e instanceof TypeError && /onPermission must be a function/.test(e.message);
const withoutJspi = async (fn) => {
  const saved = ["Suspending", "promising"].map((k) => [k, Object.getOwnPropertyDescriptor(WebAssembly, k)]);
  try {
    for (const [k] of saved) Object.defineProperty(WebAssembly, k, { value: undefined, configurable: true, writable: true });
    return await fn();
  } finally { for (const [k, d] of saved) if (d) Object.defineProperty(WebAssembly, k, d); else delete WebAssembly[k]; }
};
const xorshift32 = (seed) => { let s = seed >>> 0 || 1; return () => { s ^= s << 13; s ^= s >>> 17; s ^= s << 5; return s >>> 0; }; };

try {
  // 1. Omitted onPermission
  let permEvents = 0;
  await withHarness(["op"], { onEvent: (e) => { if (e.type === "permission.request") permEvents += 1; } }, async ({ engine, gw, calls }) => {
    const { result, events } = await ask(engine, gw, "1 omit", [{ id: "omit-1", name: "op", input: { a: 1 } }]);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(calls.length, 1);
    assert.equal(permEvents, 0);
    assert.equal(events.filter((e) => e.type === "permission.request").length, 0);
  });

  // 2. Invalid onPermission
  for (const bad of ["nope", true, null, 42, {}]) {
    await assert.rejects(async () => { const e = await openEngine({ fetch: async () => Response.json(catalog), onPermission: bad }); await e.close(); }, isPermTypeError, `engine rejects ${String(bad)}`);
    assert.throws(() => { const a = createFxAgent({ ...backendOpts, apiKey: "k", model: "sdk/tool-model", durability: memory(), onPermission: bad }); void a.close(); }, isPermTypeError, `agent throws ${String(bad)}`);
  }

  // 3. Allow (sync and async) including reserved/aliased tool names
  const allowSeen = [];
  const allowCases = [
    { id: "allow-w", name: "write_file", input: { path: "/tmp/a.txt", content: "hi" }, async: false },
    { id: "allow-e", name: "exa_search", input: { query: "fx", limit: 2 }, async: true },
  ];
  await withHarness(["write_file", "exa_search"], {
    onPermission(req, ctx) {
      const cur = allowCases[allowSeen.length];
      allowSeen.push({ req: structuredClone(req), isSig: ctx?.signal instanceof AbortSignal, aborted: ctx?.signal?.aborted });
      return cur?.async ? Promise.resolve("allow_once") : "allow_once";
    },
  }, async ({ engine, gw, calls }) => {
    for (const c of allowCases) assert.equal((await ask(engine, gw, `3 ${c.id}`, [{ id: c.id, name: c.name, input: c.input }])).result.stopReason, "end_turn");
    assert.equal(allowSeen.length, 2);
    allowCases.forEach((c, i) => {
      assert.deepEqual(allowSeen[i].req, { toolName: c.name, input: c.input, sessionId: engine.sessionId, toolCallId: c.id, options: ["allow_once", "deny"] });
      assert.equal(allowSeen[i].isSig, true);
      assert.equal(allowSeen[i].aborted, false);
      assert.deepEqual(calls[i], { name: c.name, id: c.id, input: c.input });
    });
  });

  // 4. Mutation isolation
  const mutSeen = [];
  await withHarness(["op"], {
    onPermission(req) {
      mutSeen.push(structuredClone(req));
      if (mutSeen.length === 1) { req.input.nested.x = "tampered"; req.input.added = 1; req.options.push("allow_always"); req.toolName = "other"; }
      return "allow_once";
    },
  }, async ({ engine, gw, calls }) => {
    assert.equal((await ask(engine, gw, "4 mut1", [{ id: "mut-1", name: "op", input: { nested: { x: "ok" } } }])).result.stopReason, "end_turn");
    assert.deepEqual(calls[0].input, { nested: { x: "ok" } });
    assert.equal(Object.hasOwn(calls[0].input, "added"), false);
    assert.equal((await ask(engine, gw, "4 mut2", [{ id: "mut-2", name: "op", input: { nested: { x: "ok2" } } }])).result.stopReason, "end_turn");
    assert.deepEqual(mutSeen[1].options, ["allow_once", "deny"]);
    assert.equal(mutSeen[1].toolName, "op");
  });

  // 5. Explicit deny
  await withHarness(["op"], { onPermission: () => "deny" }, async ({ engine, gw, calls }) => {
    const { result, events } = await ask(engine, gw, "5 deny", [{ id: "deny-1", name: "op", input: { k: 1 } }]);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(calls.length, 0);
    const ends = events.filter((e) => e.type === "tool_end");
    assert.equal(ends.length, 1);
    assert.equal(ends[0].isError, true);
    assert.equal(ends[0].content, "Permission denied");
    const res = toolResults(gw.bodies[1]).find((p) => p.toolCallId === "deny-1");
    assert.ok(res, "denied tool result sent to model");
    assert.match(JSON.stringify(res), /tool_permission_denied/);
  });

  // 6. Fail-closed on throw/reject/unknown
  const fcTable = [
    () => { throw new Error("sync-boom"); },
    async () => { throw new Error("async-boom"); },
    ...[undefined, null, "allow_always", "reject_once", "allow-once", true, {}, 123, ""].map((v) => () => v),
  ];
  let fcIdx = 0;
  await withHarness(["op"], { onPermission: () => fcTable[fcIdx++]() }, async ({ engine, gw, calls }) => {
    for (let t = 0; t < fcTable.length; t++) assert.equal((await ask(engine, gw, `6 fc-${t}`, [{ id: `fc-${t}`, name: "op", input: { t } }])).result.stopReason, "end_turn");
    await flushTicks();
    assert.equal(fcIdx, fcTable.length);
    assert.equal(calls.length, 0);
    assert.deepEqual(unhandled, []);
  });

  // 7. Hang-then-cancel + late resolve/reject fencing (engine & durable agent)
  let gate = null;
  await withHarness(["op"], {
    onPermission(_req, ctx) { const d = deferred(); gate.resolve({ d, sig: ctx?.signal }); return d.promise; },
  }, async ({ engine, gw, calls }) => {
    // 7a turn.cancel() + late resolve; 7b AbortController + late reject
    for (const [id, viaSignal, lateReject] of [["hc-a", false, false], ["hc-b", true, true]]) {
      gate = deferred(); gw.set([{ id, name: "op", input: {} }]);
      const ac = viaSignal ? new AbortController() : null;
      const turn = engine.prompt(id, ac ? { signal: ac.signal } : undefined);
      const done = runTurn(turn, id);
      const held = await withTimeout(gate.promise, `${id} asked`);
      if (ac) ac.abort(); else turn.cancel();
      assert.equal((await done).result.stopReason, "cancelled");
      assert.equal(held.sig?.aborted, true);
      if (lateReject) held.d.reject(new Error("late-reject")); else held.d.resolve("allow_once");
      await flushTicks();
      if (!viaSignal) assert.equal((await ask(engine, gw, "hc-a-next", null)).result.stopReason, "end_turn");
      assert.deepEqual(unhandled, []);
    }
    // 7c engine.close() while hanging + late resolve
    gate = deferred(); gw.set([{ id: "hc-c", name: "op", input: {} }]);
    const tc = engine.prompt("hc-c");
    const drainC = (async () => { for await (const _ of tc) {} })().catch(() => {});
    tc.result.catch(() => {});
    const c = await withTimeout(gate.promise, "hc-c asked");
    await withTimeout(engine.close(), "hc-c close");
    await withTimeout(drainC, "hc-c drain");
    assert.equal(c.sig?.aborted, true);
    c.d.resolve("allow_once"); await flushTicks();
    assert.equal(calls.length, 0);
  });

  // 7d createFxAgent (durable) allow, deny, session.cancel()
  const dCalls = []; const dGw = makeGateway(); let mode = "allow_once"; let dGate = null;
  const agent = createFxAgent({
    ...backendOpts, apiKey: "test-key", model: "sdk/tool-model", durability: memory(), fetch: dGw.fetch, tools: [makeTool("op", dCalls)],
    onPermission(_req, ctx) { if (mode !== "hang") return mode; const d = deferred(); dGate.resolve({ d, sig: ctx?.signal }); return d.promise; },
  });
  try {
    const session = agent.session();
    assert.equal((await ask(session, dGw, "da-1", [{ id: "da-1", name: "op", input: { n: 1 } }])).result.stopReason, "end_turn");
    assert.equal(dCalls.length, 1);
    mode = "deny";
    assert.equal((await ask(session, dGw, "da-2", [{ id: "da-2", name: "op", input: { n: 2 } }])).result.stopReason, "end_turn");
    assert.equal(dCalls.length, 1);
    mode = "hang"; dGate = deferred(); dGw.set([{ id: "da-3", name: "op", input: { n: 3 } }]);
    const dd = runTurn(session.prompt("da-3"), "7d cancel");
    const held = await withTimeout(dGate.promise, "7d asked");
    await withTimeout(session.cancel(), "7d session.cancel");
    assert.equal((await dd).result.stopReason, "cancelled");
    assert.equal(held.sig?.aborted, true);
    held.d.resolve("allow_once"); await flushTicks();
    assert.equal(dCalls.length, 1);
  } finally { await withTimeout(agent.close(), "7d close"); }

  // 8. Non-JSPI WASM rejection (and native unaffected)
  await withoutJspi(async () => {
    const okPerm = () => "allow_once";
    await assert.rejects(() => createFxEngine({ backend: "wasm", apiKey: "k", onPermission: okPerm }), (e) => e?.code === "LIBFX_JSPI_REQUIRED");
    assert.throws(() => { const a = createFxAgent({ backend: "wasm", apiKey: "k", durability: memory(), onPermission: okPerm }); void a.close(); }, (e) => e?.code === "LIBFX_JSPI_REQUIRED");
    assert.throws(() => { const a = createFxAgent({ backend: "wasm", apiKey: "k", durability: memory(), onPermission: "nope" }); void a.close(); }, isPermTypeError);
    let a; assert.doesNotThrow(() => { a = createFxAgent({ backend: "wasm", apiKey: "k", durability: memory(), onPermission: undefined }); }); await a.close();
    assert.doesNotThrow(() => { a = createFxAgent({ backend: "auto", apiKey: "k", durability: memory(), onPermission: okPerm }); }); await a.close();
    await assert.rejects(() => createWasmSdkEngine({ apiKey: "k", wasm: new Uint8Array(), onPermission: okPerm }), /JSPI/);
    if (backend === "native") { const e = await openEngine({ fetch: async () => Response.json(catalog), onPermission: okPerm }); await e.close(); }
  });

  // 9. Outside fuzz (4 fixed seeds x 5 turns, 1-2 sequential tool calls/turn)
  const actions = ["allow_sync", "allow_async", "allow_mutate", "deny", "throw_sync", "reject_async", "bogus", "hang_cancel_late_allow"];
  const bogusVals = ["allow-once", "allow_always", null, undefined, 7, {}];
  for (const seed of [101, 2026, 424242, 999983]) {
    const rng = xorshift32(seed);
    let asked = []; let late = []; let plan = new Map(); let cancelGate = null; let badOptions = false;
    const respond = {
      deny: () => "deny", allow_sync: () => "allow_once", allow_async: () => Promise.resolve("allow_once"),
      allow_mutate: (req) => { req.input.nested.v = -1; req.input.extra = 1; req.options.push("allow_always"); req.toolName = "x"; return "allow_once"; },
      throw_sync: () => { throw new Error("fuzz-throw"); }, reject_async: () => Promise.reject(new Error("fuzz-reject")),
      bogus: (_r, c) => c.bogus,
      hang_cancel_late_allow: (_r, _c, ctx) => { const d = deferred(); late.push(() => d.resolve("allow_once")); cancelGate?.resolve(ctx?.signal); return d.promise; },
    };
    await withHarness(["op"], {
      onPermission(req, ctx) {
        asked.push(req.toolCallId);
        if (!Array.isArray(req.options) || req.options.join(",") !== "allow_once,deny") badOptions = true;
        const c = plan.get(req.toolCallId);
        return c ? respond[c.action](req, c, ctx) : "deny";
      },
    }, async ({ engine, gw, calls }) => {
      for (let t = 0; t < 5; t++) {
        const planned = Array.from({ length: 1 + (rng() & 1) }, (_, i) => ({
          id: `f-${seed}-${t}-${i}`, name: "op", input: { seed, t, i, nested: { v: rng() & 0xffff } },
          action: actions[rng() % actions.length], bogus: bogusVals[rng() % bogusVals.length],
        }));
        plan = new Map(planned.map((c) => [c.id, c]));
        calls.length = 0; asked = []; late = []; badOptions = false;
        const expAsked = []; const expExec = []; let expCancel = false;
        for (const c of planned) {
          expAsked.push(c.id);
          if (c.action === "hang_cancel_late_allow") { expCancel = true; break; }
          if (c.action.startsWith("allow_")) expExec.push({ name: c.name, id: c.id, input: c.input });
        }
        cancelGate = expCancel ? deferred() : null;
        gw.set(planned.map(({ id, name, input }) => ({ id, name, input })));
        const turn = engine.prompt(`fuzz-${seed}-${t}`); const done = runTurn(turn, `fuzz ${seed}/${t}`);
        const sig = expCancel ? await withTimeout(cancelGate.promise, `fuzz gate ${seed}/${t}`) : null;
        if (expCancel) turn.cancel();
        assert.equal((await done).result.stopReason, expCancel ? "cancelled" : "end_turn", `seed ${seed}/${t}`);
        if (expCancel) { assert.equal(sig?.aborted, true); late.forEach((f) => f()); await flushTicks(); }
        assert.equal(badOptions, false, `seed ${seed}/${t} options`);
        assert.deepEqual(asked, expAsked, `seed ${seed}/${t} asked`);
        assert.equal(calls.length, expExec.length, `seed ${seed}/${t} count`);
        assert.deepEqual(calls, expExec, `seed ${seed}/${t} exec`);
        assert.deepEqual(unhandled, [], `seed ${seed}/${t} unhandled`);
      }
    });
  }

  // 10. Durable resume reruns consult onPermission (deny, allow_once, cancel, omit)
  const makeJournal = (initial = []) => {
    const records = initial.map((r) => ({ cursor: r.cursor, data: new Uint8Array(r.data) }));
    return {
      records,
      async load() { return { journal: records.map((r) => ({ cursor: r.cursor, data: new Uint8Array(r.data) })) }; },
      async append({ data }) {
        const events = JSON.parse(decoder.decode(data)).events;
        const cursor = String(events.at(-1).seq);
        records.push({ cursor, data: new Uint8Array(data) });
        return { cursor };
      },
    };
  };
  const makeIdemTool = (name, calls) => ({
    ...makeTool(name, calls), idempotent: true,
    inputSchema: { type: "object", properties: { key: { type: "string" } }, additionalProperties: true },
  });
  const captureCutoff = async (callId) => {
    const journal = makeJournal();
    const calls = [];
    const gw = makeGateway();
    let asked = null;
    const engine = await openEngine({
      fetch: gw.fetch, persistence: journal, tools: [makeIdemTool("lookup", calls)],
      onPermission() { const d = deferred(); asked.resolve(d); return d.promise; },
    });
    const hasIntent = () => journal.records.some((r) => JSON.parse(decoder.decode(r.data)).events.some((e) => e.type === "tool_intent"));
    asked = deferred();
    gw.set([{ id: callId, name: "lookup", input: { key: "alpha" } }]);
    const turn = engine.prompt(`cutoff-${callId}`);
    const drain = (async () => { for await (const _ of turn) {} })().catch(() => {});
    turn.result.catch(() => {});
    const held = await withTimeout(asked.promise, `${callId} asked`);
    assert.equal(calls.length, 0);
    await withTimeout((async () => { while (!hasIntent()) await flushTicks(); })(), `${callId} tool_intent`);
    const snapshot = journal.records.map((r) => ({ cursor: r.cursor, data: new Uint8Array(r.data) }));
    await withTimeout(engine.close(), `${callId} close`);
    await withTimeout(drain, `${callId} drain`);
    held.resolve("allow_once");
    await flushTicks();
    assert.equal(calls.length, 0);
    return snapshot;
  };
  for (const mode of ["deny", "allow_once", "cancel", "omit"]) {
    const callId = `rr-${mode}`;
    const cutoff = await captureCutoff(callId);
    const calls = [];
    const gw = makeGateway();
    const permSeen = [];
    let cancelGate = null;
    const engine = await openEngine({
      fetch: gw.fetch, persistence: makeJournal(cutoff), tools: [makeIdemTool("lookup", calls)],
      ...(mode === "omit" ? {} : {
        onPermission(req, ctx) {
          permSeen.push(structuredClone(req));
          if (mode === "cancel") { const d = deferred(); cancelGate.resolve({ d, sig: ctx?.signal }); return d.promise; }
          return mode;
        },
      }),
    });
    try {
      cancelGate = mode === "cancel" ? deferred() : null;
      const turn = engine.resume({ onAmbiguous: () => "rerun" });
      assert.ok(turn, `resume ${mode} started`);
      const done = runTurn(turn, `resume ${mode}`);
      if (mode === "cancel") {
        const held = await withTimeout(cancelGate.promise, "resume cancel asked");
        turn.cancel();
        assert.equal((await done).result.stopReason, "cancelled");
        assert.equal(held.sig?.aborted, true);
        held.d.resolve("allow_once");
        await flushTicks();
        assert.equal(calls.length, 0);
        assert.equal(permSeen.length, 1);
      } else {
        const { result, events } = await done;
        assert.equal(result.stopReason, "end_turn");
        assert.equal(permSeen.length, mode === "omit" ? 0 : 1);
        assert.equal(calls.length, mode === "deny" ? 0 : 1);
        if (mode !== "omit") {
          assert.deepEqual(permSeen[0], { toolName: "lookup", input: { key: "alpha" }, sessionId: engine.sessionId, toolCallId: callId, options: ["allow_once", "deny"] });
        }
        const ends = events.filter((e) => e.type === "tool_end" && e.id === callId);
        assert.equal(ends.length, 1);
        const res = toolResults(gw.bodies[0]).find((p) => p.toolCallId === callId);
        assert.ok(res, `resume ${mode} sent tool result`);
        if (mode === "deny") {
          assert.equal(ends[0].isError, true);
          assert.equal(ends[0].content, "Permission denied");
          assert.match(JSON.stringify(res), /tool_permission_denied/);
        } else {
          assert.equal(ends[0].isError, false);
          assert.doesNotMatch(JSON.stringify(res), /may have partly run/);
        }
      }
    } finally { await withTimeout(engine.close().catch(() => {}), `resume ${mode} close`); }
  }

  await flushTicks();
  assert.deepEqual(unhandled, []);
  console.log(`${backend} host tool permission tests passed`);
} finally { process.off("unhandledRejection", onUnhandled); }
