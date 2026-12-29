#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

if (!supportsJspi()) { console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi"); process.exit(2); }
setTimeout(() => { console.error("test-wasm-trap-isolation: timed out"); process.exit(124); }, 25_000).unref();
const wasmPath = resolve(process.argv[2] || resolve(fileURLToPath(new URL(".", import.meta.url)), "../../zig-out/bin/fx-core.wasm"));
const wasmBytes = await readFile(wasmPath);
const unhandled = [], live = [], gates = [], dec = new TextDecoder();
process.on("unhandledRejection", (err) => unhandled.push(err));
const trapUnreachable = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,0x60,0,0,3,2,1,0,7,5,1,1,0x74,0,0,10,5,1,3,0,0,0x0b]))).exports.t;
const rng = (s) => () => { s = (s + 0x6d2b79f5) | 0; let t = Math.imul(s ^ (s >>> 15), 1 | s); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
const defer = () => { let resolve; return { promise: new Promise((r) => { resolve = r; }), resolve }; };
const sse = (tok) => new Response(
  `data: ${JSON.stringify({ type: "text-delta", delta: tok })}\n\ndata: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\ndata: [DONE]\n\n`,
  { status: 200, headers: { "content-type": "text-event-stream" } },
);

async function spawnAgent(fetchImpl, hook) {
  const desc = Object.getOwnPropertyDescriptor(WebAssembly, "instantiate");
  const real = WebAssembly.instantiate.bind(WebAssembly);
  let instance;
  Object.defineProperty(WebAssembly, "instantiate", {
    ...desc, configurable: true,
    value: async (mod, imports) => {
      const orig = imports.fx.fx_http_stream_open;
      return (instance = await real(mod, { ...imports, fx: { ...imports.fx, fx_http_stream_open: (...a) => {
        if (hook.mode && dec.decode(new Uint8Array(instance.exports.memory.buffer, a[0], a[1])) === "POST") {
          const mode = hook.mode; hook.mode = null;
          if (mode === "wipe") {
            const snap = hook.watch ? Buffer.from(hook.watch.buffer.slice(0)) : null;
            new Uint8Array(instance.exports.memory.buffer).fill(0xff);
            try { trapUnreachable(); }
            finally { if (snap) hook.watchOk = Buffer.compare(Buffer.from(hook.watch.buffer), snap) === 0; }
          }
          if (mode === "proc_exit") imports.wasi_snapshot_preview1.proc_exit(1);
          trapUnreachable();
        }
        return orig(...a);
      } } }));
    },
  });
  try {
    const engine = await createFxEngine({ backend: "wasm", wasm: wasmBytes, fetch: fetchImpl, apiKey: "test-key", model: "sdk/core-model" });
    live.push(engine);
    return { engine, instance, hook };
  } finally { Object.defineProperty(WebAssembly, "instantiate", desc); }
}

const makeAgent = () => {
  const hook = { mode: null, next: null, watch: null, watchOk: false };
  return spawnAgent(async (_u, init) => {
    if (init.method === "GET") return Response.json({ object: "list", data: [{ id: "sdk/core-model", type: "language" }] });
    const req = hook.next; hook.next = null;
    if (init.signal?.aborted) return Promise.reject(init.signal.reason ?? new DOMException("Aborted", "AbortError"));
    if (req.gate) { req.started.resolve(); init.signal?.addEventListener("abort", () => req.gate.resolve(), { once: true }); await req.gate.promise; }
    return sse(req.tok);
  }, hook);
};
const startTurn = async (agent, tok, pause) => {
  const gate = pause ? defer() : null, started = pause ? defer() : null;
  if (gate) gates.push(gate);
  agent.hook.next = { tok, gate, started };
  const turn = agent.engine.prompt(`say ${tok}`);
  if (started) await started.promise;
  return { turn, release: () => gate?.resolve(), tok };
};
const finishTurn = async ({ turn, tok }) => {
  let out = "";
  for await (const e of turn) if (e.type === "text_delta") out += e.delta;
  assert.deepEqual([out, (await turn.result).stopReason], [tok, "end_turn"]);
};
const closeOk = async (agent) => assert.equal(await agent.engine.close(), undefined);
const killVictim = async (agent, mode) => {
  agent.hook.mode = mode; agent.hook.next = { tok: "never" };
  await assert.rejects(agent.engine.prompt("trap").result, mode === "proc_exit" ? /exited with code 1/ : WebAssembly.RuntimeError);
  assert.equal(agent.hook.mode, null);
  await closeOk(agent);
};

try {
  const [a, b] = [await makeAgent(), await makeAgent()];
  assert.notEqual(a.instance, b.instance);
  assert.notEqual(a.instance.exports.memory, b.instance.exports.memory);
  const tb = await startTurn(b, "tok-b1", true);
  a.hook.watch = b.instance.exports.memory;
  await killVictim(a, "wipe");
  assert.equal(a.hook.watchOk, true);
  tb.release(); await finishTurn(tb);
  await finishTurn(await startTurn(b, "tok-b2", false));
  await closeOk(b);

  const c = await makeAgent();
  await finishTurn(await startTurn(c, "tok-c1", false));
  await closeOk(c);

  const [vp, sp] = [await makeAgent(), await makeAgent()];
  const tsp = await startTurn(sp, "tok-sp", true);
  await killVictim(vp, "proc_exit");
  tsp.release(); await finishTurn(tsp); await closeOk(sp);

  const modes = ["unreachable", "wipe", "proc_exit"];
  for (const seed of [0x101, 0x202, 0x303, 0x404]) {
    const r = rng(seed), group = [await makeAgent(), await makeAgent(), await makeAgent()], idx = [0, 1, 2];
    for (let i = 2; i > 0; i--) { const j = (r() * (i + 1)) | 0; [idx[i], idx[j]] = [idx[j], idx[i]]; }
    const vc = 1 + ((r() * 2) | 0), victims = idx.slice(0, vc), survs = idx.slice(vc);
    const paused = await Promise.all(survs.map((i) => startTurn(group[i], `f-${seed}-${i}`, true)));
    for (const i of victims) await killVictim(group[i], modes[(r() * 3) | 0]);
    for (let k = 0; k < paused.length; k++) { paused[k].release(); await finishTurn(paused[k]); await closeOk(group[survs[k]]); }
  }
  await new Promise((r) => setImmediate(r));
  assert.equal(unhandled.length, 0, `unhandled rejections: ${unhandled.map(String).join("; ")}`);
  console.log("test-wasm-trap-isolation: ok");
} finally { for (const g of gates) g.resolve(); await Promise.allSettled(live.map((e) => e.close())); }
