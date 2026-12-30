#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const selfPath = fileURLToPath(import.meta.url);
if (process.argv[2] !== "--child") {
  const addonPath = resolve(process.argv[2] || resolve(selfPath, "../../../zig-out/lib/libfx.node"));
  const res = spawnSync(process.execPath, [selfPath, "--child", addonPath], { stdio: "inherit", timeout: 20_000 });
  assert.ok(res.signal === null && res.status === 0, `child failed: status=${res.status} signal=${res.signal} ${res.error ?? ""}`);
  process.exit(0);
}

const addon = createRequire(import.meta.url)(process.argv[3]);
const isBun = Boolean(process.versions.bun);
const rng = (s) => () => { s = (s + 0x6d2b79f5) | 0; let t = Math.imul(s ^ (s >>> 15), 1 | s); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
const detached = (len, fill, mk, clone = false) => {
  const ab = new ArrayBuffer(len); new Uint8Array(ab).fill(fill); const v = mk(ab);
  if (clone) structuredClone(ab, { transfer: [ab] }); else ab.transfer();
  return v;
};
const rabOob = (fill) => { const ab = new ArrayBuffer(16, { maxByteLength: 32 }); new Uint8Array(ab).fill(fill); const v = new Uint8Array(ab, 8, 4); ab.resize(4); return v; };
const zeroViews = (f = 0) => [
  Buffer.alloc(0), new Uint8Array(0), new Uint8Array(new ArrayBuffer(0)), Buffer.from(new ArrayBuffer(0)),
  detached(8, f, (a) => new Uint8Array(a)), detached(8, f, (a) => new Uint8Array(a), true),
  detached(8, f, (a) => Buffer.from(a)), detached(16, f, (a) => new Uint8Array(a, 4, 8)),
  detached(16, f, (a) => new DataView(a, 2, 4)), rabOob(f),
];
const viewOf = (ab, base, off, len, k) =>
  k === 0 ? new Uint8Array(ab, base + off, len) : k === 1 ? Buffer.from(ab, base + off, len)
  : k === 2 ? new DataView(ab, base + off, len) : new Uint16Array(ab, base + (off & ~1), len >>> 1);
const slice = (text, k) => { const b = Buffer.from(`XXXX${text}XXXX`); return viewOf(b.buffer, b.byteOffset, 4, b.byteLength - 8, k); };
const sseDelta = (d) => `data: ${JSON.stringify({ type: "text-delta", delta: d })}\n\n`;
const sseEnd = 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\ndata: [DONE]\n\n';

let probeCore, lifeCore, nextId = 1, pending = "";
const attach = (v) => { try { return addon.writeCoreAttachment(probeCore, 1, v); } finally { addon.discardCoreAttachments(probeCore); } };
const calls = (v) => [[() => addon.writeCore(probeCore, v), undefined], [() => attach(v), undefined], [() => addon.pushCoreFetchResponse(probeCore, 1, v), 0]];
const probeAll = (v) => { for (const [fn, ok] of calls(v)) assert.equal(fn(), ok); };
const push = (h, v) => assert.equal(addon.pushCoreFetchResponse(lifeCore, h, v), 1);
const send = (method, params, k) => { const id = nextId++; addon.writeCore(lifeCore, slice(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`, k)); return id; };
const poll = async (fn, label) => {
  const end = Date.now() + 5000;
  for (;;) { const v = fn(); if (v !== undefined) return v; assert.ok(Date.now() < end, `timeout: ${label}`); await new Promise((r) => setTimeout(r, 2)); }
};
const waitResp = (id) => {
  let text = "";
  return poll(() => {
    pending += addon.drainCore(lifeCore).toString("utf8");
    const lines = pending.split("\n"); pending = lines.pop();
    for (const line of lines) if (line) {
      const m = JSON.parse(line);
      if (m.method === "session/update" && m.params?.update?.sessionUpdate === "agent_message_chunk") text += m.params.update.content?.text ?? "";
      if (m.id === id) return { res: m.result, text };
    }
  }, `resp ${id}`);
};
const nextFetch = async (method) => {
  const f = await poll(() => { const x = addon.takeCoreFetch(lifeCore); return x ? JSON.parse(x.request.toString("utf8")) : undefined; }, method);
  assert.equal(f.method, method);
  assert.equal(addon.startCoreFetchResponse(lifeCore, f.handle, 200), 1);
  return f.handle;
};
const endFetch = (h) => { const r = addon.finishCoreFetch(lifeCore, h); assert.ok(r === 0 || r === 1, `unexpected finish: ${r}`); };

try {
  probeCore = addon.createCore({ apiKey: "buf-probe-key", home: "/tmp", workspaceRoot: "/tmp" });
  lifeCore = addon.createCore({ apiKey: "buf-life-key", model: "native/test-model", home: "/tmp", workspaceRoot: "/tmp", gatewayChatUrl: "http://127.0.0.1:31337/chat" });
  for (const bad of [null, undefined, 0, "abc", {}, []]) for (const [fn] of calls(bad)) assert.throws(fn, { code: "LIBFX_NAPI" });
  for (const v of [...zeroViews(0), new Uint8Array(new SharedArrayBuffer(4))]) probeAll(v);
  for (const ab of [new ArrayBuffer(4), new ArrayBuffer(0), detached(16, 0x58, (a) => a)]) {
    for (const [fn, ok] of calls(ab)) {
      if (!isBun) assert.throws(fn, { code: "LIBFX_NAPI" });
      else try { assert.equal(fn(), ok); } catch (e) { assert.equal(e?.code, "LIBFX_NAPI"); }
    }
  }
  assert.equal(attach(new Uint8Array(new ArrayBuffer(4 * 1024 * 1024 + 16), 8, 4 * 1024 * 1024)), undefined);

  assert.ok((await waitResp(send("initialize", { protocolVersion: 1, clientCapabilities: {} }, 0))).res);
  const { sessionId } = (await waitResp(send("session/new", {}, 1))).res;
  const p1 = send("session/prompt", { sessionId, prompt: [{ type: "text", text: "one" }] }, 0);
  const cat = await nextFetch("GET");
  push(cat, Buffer.from('{"object":"list","data":[{"id":"native/test-model","type":"language"}]}')); endFetch(cat);
  const f1 = await nextFetch("POST");
  for (const z of zeroViews(0x58)) push(f1, z);
  for (const [d, k] of [[sseDelta("alpha-"), 0], [sseDelta("beta"), 1], [sseEnd, 2]]) push(f1, slice(d, k));
  endFetch(f1);
  const r1 = await waitResp(p1);
  assert.deepEqual([r1.res.stopReason, r1.text], ["end_turn", "alpha-beta"]);

  const p2 = send("session/prompt", { sessionId, prompt: [{ type: "text", text: "two" }] }, 1);
  const f2 = await nextFetch("POST");
  let want = "";
  for (const seed of [0x1111, 0x2222, 0x3333, 0x4444]) {
    const r = rng(seed);
    for (let i = 0; i < 64; i++) {
      const zv = zeroViews(0x58), off = (r() * 8) | 0, len = (r() * 16) | 0, ab = new ArrayBuffer(off + len + 8);
      new Uint8Array(ab).fill(i);
      probeAll(r() < 0.5 ? zv[(r() * zv.length) | 0] : viewOf(ab, 0, off, len, (r() * 4) | 0));
      push(f2, zv[(r() * zv.length) | 0]);
      if (i % 16 === 0) { const tok = `${seed.toString(16)}:${i}|`; want += tok; push(f2, slice(sseDelta(tok), (r() * 3) | 0)); }
    }
  }
  push(f2, slice(sseEnd, 0)); endFetch(f2);
  const r2 = await waitResp(p2);
  assert.deepEqual([r2.res.stopReason, r2.text], ["end_turn", want]);
  console.log("test-native-core-buffer-safety: ok");
} finally { for (const c of [probeCore, lifeCore]) if (c) { addon.closeCore(c); addon.destroyCore(c); } }
