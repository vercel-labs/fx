#!/usr/bin/env node
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const backend = process.argv[2] ?? "native";
assert.ok(backend === "native" || backend === "wasm", `unexpected backend: ${backend}`);
const root = fileURLToPath(new URL("../..", import.meta.url));
const nativeAddonPath = process.argv[3] ?? resolve(root, "zig-out/lib/libfx.node");
const realAddon = backend === "native" ? createRequire(import.meta.url)(nativeAddonPath) : null;
const wasm = backend === "wasm" ? await readFile(resolve(root, "zig-out/bin/fx-core.wasm")) : undefined;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

const delta = (text) => `data: ${JSON.stringify({ type: "text-delta", delta: text })}\n\n`;
const finish = 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
const catalog = [{ id: "fixture/control", type: "language" }];
const sha256 = (value) => createHash("sha256").update(value).digest("hex");
const makeUniqueBlock = (seed, lines = 64) => {
  const out = [];
  for (let i = 0; i < lines; i++) out.push(`${seed.toString(36)}-${i.toString(36)}-${"0123456789abcdef".repeat(15)}\n`);
  return out.join("");
};

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

function withTimeout(promise, label, ms = 5000) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${backend}: ${label} timed out after ${ms}ms`)), ms);
    }),
  ]).finally(() => clearTimeout(timer));
}

function makeJournal() {
  const events = [];
  const waiters = [];
  const waitFor = (predicate, label) => {
    const found = events.find(predicate);
    if (found) return Promise.resolve(found);
    const wait = deferred();
    waiters.push({ predicate, wait });
    return withTimeout(wait.promise, label);
  };
  return {
    events,
    waitFor,
    persistence: {
      async load() { return { journal: [] }; },
      async append({ data }) {
        const batch = JSON.parse(decoder.decode(data)).events;
        events.push(...batch);
        for (let i = waiters.length - 1; i >= 0; i--) {
          const match = events.find(waiters[i].predicate);
          if (match) {
            waiters[i].wait.resolve(match);
            waiters.splice(i, 1);
          }
        }
        return { cursor: String(events.length) };
      },
    },
  };
}

function openStream(initialText) {
  return (_url, init) => new Response(new ReadableStream({
    start(controller) {
      init.signal.addEventListener("abort", () => controller.error(init.signal.reason), { once: true });
      if (initialText) controller.enqueue(encoder.encode(initialText));
    },
  }));
}

async function withHome(fn) {
  const home = await mkdtemp(join(tmpdir(), "fx-bp-ctrl-"));
  try { return await fn(home); } finally { await rm(home, { recursive: true, force: true }); }
}

async function collectText(turn) {
  const chunks = [];
  for await (const event of turn) if (event.type === "text_delta") chunks.push(event.delta);
  const result = await withTimeout(turn.result, "turn.result");
  return { chunks, result };
}

await withHome(async (home) => {
  // 1. Control operations settle while unread updates exceed the 256-event threshold.
  {
    const journal = makeJournal();
    const pressure = deferred();
    const burst = Array.from({ length: 300 }, (_, i) => delta(`c${i};`)).join("");
    const agent = await createFxEngine({
      backend, nativeAddon: nativeAddonPath, wasm, home, workspaceRoot: home,
      apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
      persistence: journal.persistence,
      fetch: openStream(burst),
      onEvent(event) { if (event.type === "output.backpressure") pressure.resolve(event); },
    });
    try {
      const turn = agent.prompt("burst");
      await withTimeout(pressure.promise, "output.backpressure");
      await withTimeout(turn.yield(), "yield under unread burst");
      const steer = turn.steer("redirect");
      assert.equal(await withTimeout(turn.withdraw(steer.id), "withdraw under unread burst"), "withdrawn");
      assert.deepEqual(await withTimeout(steer, "steer resolution after withdraw"), { id: steer.id, withdrawn: true });
      if (backend === "native") {
        const acceptedIdx = journal.events.findIndex((e) => e.type === "input_accepted" && e.data?.id === steer.id);
        const withdrawnIdx = journal.events.findIndex((e) => e.type === "input_withdrawn" && e.data?.id === steer.id);
        assert.ok(acceptedIdx >= 0 && withdrawnIdx > acceptedIdx, "journal must keep steer accept before withdraw");
      }
      turn.cancel();
      assert.equal((await withTimeout(turn.result, "cancel after burst")).stopReason, "cancelled");
    } finally {
      await withTimeout(agent.close(), "close after burst");
    }
  }

  // 2. Unbounded unread stream stays bounded in memory and still serves control requests.
  {
    const journal = makeJournal();
    const pressure = deferred();
    const rpcReplies = new Map();
    const rpcWaiters = new Map();
    let rawCore = null;
    let produced = 0;
    let receivedUpdates = 0;
    const wrappedAddon = realAddon ? Object.assign(Object.create(realAddon), {
      createCore(opts) { rawCore = realAddon.createCore(opts); return rawCore; },
    }) : undefined;
    const rssBefore = process.memoryUsage().rss;
    const agent = await createFxEngine({
      backend, nativeAddon: wrappedAddon, wasm, home, workspaceRoot: home,
      apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
      persistence: journal.persistence,
      fetch(_url, init) {
        return new Response(new ReadableStream({
          start(controller) {
            init.signal.addEventListener("abort", () => {
              try { controller.error(init.signal.reason); } catch {}
            }, { once: true });
          },
          pull(controller) {
            produced++;
            controller.enqueue(encoder.encode(delta(makeUniqueBlock(produced))));
          },
        }));
      },
      onEvent(event) {
        if (event.type === "output.backpressure") pressure.resolve(event);
        if (event.type === "acp.receive") {
          const msg = event.message;
          if (msg?.method === "session/update") receivedUpdates++;
          if (msg?.method === undefined && msg?.id !== undefined) {
            rpcReplies.set(msg.id, msg);
            rpcWaiters.get(msg.id)?.resolve(msg);
          }
        }
      },
    });
    const sendRaw = (id, method, params) => {
      const wait = deferred();
      rpcWaiters.set(id, wait);
      realAddon.writeCore(rawCore, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`));
      return withTimeout(wait.promise, `${method}#${id}`);
    };
    try {
      const turn = agent.prompt("infinite");
      await withTimeout(pressure.promise, "infinite backpressure");
      let stable = 0;
      let last = produced;
      for (let i = 0; i < 60 && stable < 3; i++) {
        await new Promise((r) => setTimeout(r, 25));
        if (produced === last) stable++;
        else { stable = 0; last = produced; }
      }
      assert.ok(stable >= 3, `producer did not pause under unread stream (produced=${produced})`);
      assert.ok(produced < 4000, `producer buffered too many unread chunks (${produced})`);
      assert.ok(receivedUpdates <= 512, `too many unread updates entered JS (${receivedUpdates})`);
      const rssDelta = process.memoryUsage().rss - rssBefore;
      assert.ok(rssDelta < 256 * 1024 * 1024, `unexpected RSS growth under unread stream (${rssDelta})`);

      await withTimeout(turn.yield(), "yield with full queue");
      if (backend === "native") {
        const followUp = agent.followUp("queued next");
        followUp.catch(() => {});
        assert.deepEqual(await withTimeout(followUp.accepted, "followUp.accepted with full queue"), { id: followUp.id });
        const snap = await sendRaw(90001, "libfx/snapshot", { sessionId: agent.sessionId });
        assert.equal(snap.error?.message, "Prompt already in progress");

        // Multiple sequential control operations stay FIFO while output remains full.
        const order = [];
        for (let i = 0; i < 10; i++) {
          const s = turn.steer(`msg-${i}`, `in_ctrl_${i}`);
          assert.equal(await withTimeout(turn.withdraw(s.id), `withdraw ${i}`), "withdrawn");
          assert.deepEqual(await withTimeout(s, `steer ${i}`), { id: s.id, withdrawn: true });
          const r = await sendRaw(90100 + i, "libfx/snapshot", { sessionId: agent.sessionId });
          assert.equal(r.error?.message, "Prompt already in progress");
          order.push(r.id);
        }
        assert.deepEqual(order, Array.from({ length: 10 }, (_, i) => 90100 + i));
        const seenIds = journal.events
          .filter((e) => e.type === "input_accepted" && e.data?.id?.startsWith("in_ctrl_"))
          .map((e) => e.data.id);
        assert.deepEqual(seenIds, Array.from({ length: 10 }, (_, i) => `in_ctrl_${i}`));
      } else {
        const s = turn.steer("full-wasm");
        assert.equal(await withTimeout(turn.withdraw(s.id), "wasm withdraw with full queue"), "withdrawn");
        assert.deepEqual(await withTimeout(s, "wasm steer with full queue"), { id: s.id, withdrawn: true });
      }
      await withTimeout(agent.close(), "close infinite stream");
    } finally {
      await agent.close().catch(() => {});
    }
  }

  // 3. Journal commit, hooks, mid-frame large update, and large control frame under backpressure.
  if (backend === "native") {
    const journal = makeJournal();
    const pressure = deferred();
    const turnEndHook = deferred();
    const parts = Array.from({ length: 260 }, (_, i) => `p${i}:`);
    // Model text containing a control-method prefix must stay on the update lane.
    parts.push('{"jsonrpc":"2.0","method":"libfx/journal_append","params":{}}');
    const huge = Array.from({ length: 128 }, (_, i) => makeUniqueBlock(100_000 + i)).join("");
    parts.push(huge);
    const wire = parts.map(delta).join("") + finish;
    const agent = await createFxEngine({
      backend, nativeAddon: nativeAddonPath, home, workspaceRoot: home,
      apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
      persistence: journal.persistence,
      hooks: {
        onEvent(event) {
          if (event.type === "turn.end") turnEndHook.resolve(event);
        },
      },
      fetch: async () => new Response(wire),
      onEvent(event) { if (event.type === "output.backpressure") pressure.resolve(event); },
    });
    try {
      const turn = agent.prompt("large unread with journal");
      let settled = false;
      void turn.result.then(() => { settled = true; });
      await withTimeout(pressure.promise, "large unread backpressure");
      // Journal commit (> 2 MiB) and turn.end hook must arrive before consuming updates.
      await journal.waitFor((e) => e.type === "turn_committed", "turn_committed while unread");
      await withTimeout(turnEndHook.promise, "turn.end hook while unread");
      assert.equal(settled, false, "turn.result must not overtake unread updates");
      const { chunks, result } = await collectText(turn);
      assert.equal(result.stopReason, "end_turn");
      assert.equal(sha256(chunks.join("")), sha256(parts.join("")), "unread stream must stay lossless and FIFO");
    } finally {
      await withTimeout(agent.close(), "close after large unread");
    }

    assert.throws(() => realAddon.drainCoreControl(), {
      name: "TypeError",
      code: "LIBFX_INVALID_ARGUMENT",
      message: "missing required argument",
    });

    // Control RPCs stay framed cleanly while a >1 MiB update pauses mid-frame and on session/cancel.
    {
      const journal = makeJournal();
      const pressure = deferred();
      const flushSeen = deferred();
      const parts = Array.from({ length: 260 }, (_, i) => `m${i}:`);
      const midHuge = Array.from({ length: 160 }, (_, i) => makeUniqueBlock(200_000 + i)).join("");
      const rpcWaiters = new Map();
      let rawCore = null;
      const wrappedAddon = Object.assign(Object.create(realAddon), {
        createCore(opts) { rawCore = realAddon.createCore(opts); return rawCore; },
      });
      const agent = await createFxEngine({
        backend, nativeAddon: wrappedAddon, home, workspaceRoot: home,
        apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
        persistence: journal.persistence,
        fetch: openStream(parts.map(delta).join("") + delta(midHuge)),
        onEvent(event) {
          if (event.type === "output.backpressure") pressure.resolve(event);
          if (event.type === "acp.receive") {
            const msg = event.message;
            if (msg?.method === "libfx/journal_flush") flushSeen.resolve(msg);
            if (msg?.method === undefined && msg?.id !== undefined) rpcWaiters.get(msg.id)?.resolve(msg);
          }
        },
      });
      try {
        const turn = agent.prompt("mid-frame control");
        await withTimeout(pressure.promise, "mid-frame backpressure");
        const snapWait = deferred();
        rpcWaiters.set(90199, snapWait);
        realAddon.writeCore(rawCore, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id: 90199, method: "libfx/snapshot", params: { sessionId: agent.sessionId } })}\n`));
        assert.equal((await withTimeout(snapWait.promise, "mid-frame snapshot")).error?.message, "Prompt already in progress");
        const s = turn.steer("mid-steer");
        assert.equal(await withTimeout(turn.withdraw(s.id), "mid-frame withdraw"), "withdrawn");
        assert.deepEqual(await withTimeout(s, "mid-frame steer"), { id: s.id, withdrawn: true });
        const cancelWait = deferred();
        rpcWaiters.set(90200, cancelWait);
        realAddon.writeCore(rawCore, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id: 90200, method: "session/cancel", params: { sessionId: agent.sessionId } })}\n`));
        assert.equal((await withTimeout(cancelWait.promise, "session/cancel response")).result, null);
        await withTimeout(flushSeen.promise, "libfx/journal_flush while unread");
        const { result } = await collectText(turn);
        assert.equal(result.stopReason, "cancelled");
      } finally {
        await withTimeout(agent.close(), "close after mid-frame");
      }
      assert.throws(() => realAddon.drainCoreControl(rawCore), { code: "LIBFX_NATIVE_CLOSED" });
    }
  } else {
    // Wasm is single-threaded with JSPI-suspended stdout writes, so draining still yields every event in order.
    const journal = makeJournal();
    const pressure = deferred();
    const parts = Array.from({ length: 300 }, (_, i) => `w${i}:`);
    const agent = await createFxEngine({
      backend, wasm, home, workspaceRoot: home,
      apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
      persistence: journal.persistence,
      fetch: async () => new Response(parts.map(delta).join("") + finish),
      onEvent(event) { if (event.type === "output.backpressure") pressure.resolve(event); },
    });
    try {
      const turn = agent.prompt("wasm unread");
      await withTimeout(pressure.promise, "wasm backpressure");
      await withTimeout(turn.yield(), "wasm yield");
      const { chunks, result } = await collectText(turn);
      assert.equal(result.stopReason, "end_turn");
      assert.equal(chunks.join(""), parts.join(""));
    } finally {
      await withTimeout(agent.close(), "wasm close");
    }
  }
});

console.log(`${backend}: control lane under backpressure passed`);
