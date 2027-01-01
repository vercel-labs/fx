#!/usr/bin/env node
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const backend = process.argv[2] ?? "native";
assert.ok(backend === "native" || backend === "wasm" || backend === "native-b2b", `unexpected backend: ${backend}`);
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

async function runBackToBackPrompts(homeDir, count) {
  const agent = await createFxEngine({
    backend: "native", nativeAddon: nativeAddonPath, home: homeDir, workspaceRoot: homeDir,
    apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
    fetch: async () => new Response(delta("ok") + finish),
  });
  try {
    for (let i = 0; i < count; i++) {
      const turn = agent.prompt(`turn-${i}`);
      for await (const _ of turn) {}
      const result = await withTimeout(turn.result, `b2b turn ${i}`);
      assert.equal(result.stopReason, "end_turn");
    }
  } finally { await withTimeout(agent.close(), "close after b2b"); }
}

if (backend === "native-b2b") {
  await withHome((home) => runBackToBackPrompts(join(home, "b2b"), 300));
  process.exit(0);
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

    const uniqueText = (length, tag) => {
      let out = "";
      for (let i = 0; out.length < length; i++) out += `${tag}${i.toString(36)}_`;
      return out.slice(0, length);
    };
    const openRawCore = async (dir, { onFrame } = {}) => {
      const core = realAddon.createCore({
        apiKey: "control-lane-fixture", model: "fixture/control",
        home: dir, workspaceRoot: home, gatewayChatUrl: "http://127.0.0.1:9/chat",
      });
      const fd = realAddon.takeCoreReadyFd(core);
      const sock = new Socket({ fd, readable: true, writable: false });
      const send = (msg) => realAddon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...msg })}\n`));
      const waiters = new Map();
      let paused = false;
      let nextBody = "";
      let streamOpen = false;
      let buf = "";
      let closed = false;
      const drain = () => {
        if (closed) return;
        for (let f; (f = realAddon.takeCoreFetch(core));) {
          const info = JSON.parse(f.request.toString("utf8"));
          realAddon.startCoreFetchResponse(core, info.handle, 200);
          const isCatalog = info.method === "GET";
          const body = Buffer.from(isCatalog
            ? JSON.stringify({ object: "list", data: catalog })
            : nextBody);
          let off = 0;
          const pushMore = () => {
            if (closed) return;
            while (off < body.length) {
              const end = Math.min(off + 65536, body.length);
              const r = realAddon.pushCoreFetchResponse(core, info.handle, body.subarray(off, end));
              if (r === 2) { setTimeout(pushMore, 2); return; }
              if (r === 0) return;
              off = end;
            }
            if (isCatalog || !streamOpen) realAddon.finishCoreFetch(core, info.handle);
          };
          pushMore();
        }
        const read = paused ? realAddon.drainCoreControl : realAddon.drainCore;
        for (let c; (c = read(core)).length;) buf += c.toString("utf8");
        const lines = buf.split("\n");
        buf = lines.pop();
        for (const line of lines) {
          if (!line) continue;
          const msg = JSON.parse(line);
          if (msg.method === "libfx/journal_flush") send({ id: msg.id, result: {} });
          onFrame?.(msg, Buffer.byteLength(line) + 1);
          if (msg.method === undefined && msg.id !== undefined) waiters.get(msg.id)?.resolve(msg);
        }
      };
      sock.on("data", drain);
      if (sock.pending) sock.connect({ fd });
      const req = (id, method, params, ms = 3000) => {
        const wait = deferred();
        waiters.set(id, wait);
        send({ id, method, params });
        return withTimeout(wait.promise, `${method}#${id}`, ms);
      };
      await req(1, "initialize", { protocolVersion: 1, clientCapabilities: {} });
      return {
        send, req, waiters, drain,
        setPaused(v) { paused = v; },
        setBody(b, keepOpen = false) { nextBody = b; streamOpen = keepOpen; },
        close() {
          if (closed) return;
          closed = true;
          realAddon.closeCore(core);
          sock.destroy();
          realAddon.destroyCore(core);
        },
      };
    };

    // 5. Filling the 8 MiB output queue right before prompt completion must not block reader control RPCs.
    {
      const maxOut = 8 * 1024 * 1024;
      let rawOverhead = 0;
      let rawPostUpdate = 0;
      {
        const cal = await openRawCore(join(home, "cal-raw"), {
          onFrame(msg, len) {
            if (msg.method !== "session/update") return;
            const kind = msg.params?.update?.sessionUpdate;
            if (kind === "agent_message_chunk") rawOverhead = len - 1000;
            else if (kind === "session_info_update") rawPostUpdate += len;
          },
        });
        try {
          await cal.req(2, "libfx/new", { sessionId: "cal" });
          await cal.req(3, "libfx/journal_open", { sessionId: "cal" });
          cal.setBody(delta(uniqueText(1000, "x")) + finish);
          await cal.req(4, "session/prompt", { sessionId: "cal", prompt: [{ type: "text", text: "hi" }] });
        } finally { cal.close(); }
      }
      assert.ok(rawOverhead > 0, "expected measured session/update overhead");
      const n = 64;
      const perFrame = maxOut / n;
      const buildExactBody = (overhead, postUpdate, prefix, gap = 20) => {
        const parts = [];
        for (let i = 0; i < n - 1; i++) parts.push(delta(uniqueText(perFrame - overhead, `${prefix}${i}`)));
        parts.push(delta(uniqueText(perFrame - overhead - postUpdate - gap, `${prefix}z`)));
        parts.push(finish);
        return parts.join("");
      };
      for (let trial = 0; trial < 3; trial++) {
        const gap = trial === 2 ? 0 : 20;
        const promptId = trial === 1 ? 'prompt-"1"' : 4;
        let outBytes = 0;
        const committed = deferred();
        const raw = await openRawCore(join(home, `end-raw-${trial}`), {
          onFrame(msg, len) {
            if (msg.method === "session/update") outBytes += len;
            if (msg.method === "libfx/journal_append" && msg.params.events.some((e) => e.type === "turn_committed")) {
              committed.resolve();
            }
          },
        });
        try {
          await raw.req(2, "libfx/new", { sessionId: "end" });
          await raw.req(3, "libfx/journal_open", { sessionId: "end" });
          outBytes = 0;
          raw.setBody(buildExactBody(rawOverhead, rawPostUpdate, `r${trial}`, gap));
          raw.setPaused(true);
          const promptWait = deferred();
          let promptSettled = false;
          void promptWait.promise.then(() => { promptSettled = true; });
          raw.waiters.set(promptId, promptWait);
          raw.send({ id: promptId, method: "session/prompt", params: { sessionId: "end", prompt: [{ type: "text", text: "hi" }] } });
          await withTimeout(committed.promise, "raw turn_committed at exact fill");
          await new Promise((r) => setTimeout(r, 80));
          const snap = await raw.req(5, "libfx/snapshot", { sessionId: "end" }, 1500);
          assert.ok(snap.result ? "snapshotAttachment" in snap.result : snap.error?.message === "Prompt already in progress", JSON.stringify(snap));
          const yld = await raw.req(6, "libfx/yield", { sessionId: "end" }, 1500);
          assert.equal(yld.result, null);
          const lateSteer = await raw.req(7, "libfx/steer", { sessionId: "end", id: "in_late", text: "x" }, 1500);
          assert.equal(lateSteer.error?.message, "No prompt is running");
          const cancel = await raw.req(8, "session/cancel", { sessionId: "end" }, 1500);
          assert.equal(cancel.result, null);
          assert.equal(promptSettled, false, "prompt response must stay behind unread updates on the output queue");
          let secondWait = null;
          if (trial === 2 && snap.result) {
            // Exercise a subsequent session/update hitting queued > max_output_bytes (headroom occupied).
            secondWait = deferred();
            raw.waiters.set(9, secondWait);
            raw.setBody(delta("after") + finish);
            raw.send({ id: 9, method: "session/prompt", params: { sessionId: "end", prompt: [{ type: "text", text: "next" }] } });
            await new Promise((r) => setTimeout(r, 20));
            const yld2 = await raw.req(10, "libfx/yield", { sessionId: "end" }, 1500);
            assert.equal(yld2.result, null);
          }
          raw.setPaused(false);
          raw.drain();
          const promptRes = await withTimeout(promptWait.promise, "raw prompt response after unpause");
          assert.equal(promptRes.result?.stopReason, "end_turn");
          if (secondWait) {
            const secondRes = await withTimeout(secondWait.promise, "second raw prompt response after unpause");
            assert.equal(secondRes.result?.stopReason, "end_turn");
          } else {
            assert.equal(maxOut - outBytes, gap, `expected ${gap} bytes free before prompt response, got ${maxOut - outBytes}`);
          }
        } finally { raw.close(); }
      }

      // Same exact-fill scenario via createFxEngine.
      let engOverhead = 0;
      let engPostUpdate = 0;
      {
        const agent = await createFxEngine({
          backend, nativeAddon: nativeAddonPath, home: join(home, "cal-eng"), workspaceRoot: home,
          apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
          persistence: makeJournal().persistence,
          fetch: async () => new Response(delta(uniqueText(1000, "e")) + finish),
          onEvent(event) {
            if (event.type !== "acp.receive" || event.message?.method !== "session/update") return;
            const len = Buffer.byteLength(JSON.stringify(event.message)) + 1;
            const kind = event.message.params?.update?.sessionUpdate;
            if (kind === "agent_message_chunk") engOverhead = len - 1000;
            else if (kind === "session_info_update") engPostUpdate += len;
          },
        });
        try {
          const t = agent.prompt("cal");
          for await (const _ of t) {}
          await t.result;
        } finally { await agent.close(); }
      }
      {
        const journal = makeJournal();
        const pressure = deferred();
        let streamCtrl;
        const agent = await createFxEngine({
          backend, nativeAddon: nativeAddonPath, home: join(home, "end-eng"), workspaceRoot: home,
          apiKey: "control-lane-fixture", model: "fixture/control", modelCatalog: catalog,
          persistence: journal.persistence,
          fetch(_url, init) {
            return new Response(new ReadableStream({
              start(controller) {
                streamCtrl = controller;
                init.signal.addEventListener("abort", () => { try { controller.error(init.signal.reason); } catch {} }, { once: true });
                controller.enqueue(encoder.encode(Array.from({ length: 257 }, (_, i) => delta(`t${i}`)).join("")));
              },
            }));
          },
          onEvent(event) { if (event.type === "output.backpressure") pressure.resolve(event); },
        });
        try {
          const turn = agent.prompt("engine-exact-fill");
          let engineSettled = false;
          turn.result.then(() => { engineSettled = true; }, () => { engineSettled = true; });
          await withTimeout(pressure.promise, "engine exact-fill pressure");
          await new Promise((r) => setTimeout(r, 50));
          streamCtrl.enqueue(encoder.encode(buildExactBody(engOverhead, engPostUpdate, "g")));
          streamCtrl.close();
          await journal.waitFor((e) => e.type === "turn_committed", "engine exact-fill turn_committed");
          await new Promise((r) => setTimeout(r, 80));
          const followUp = agent.followUp("after-end");
          followUp.catch(() => {});
          assert.deepEqual(await withTimeout(followUp.accepted, "followUp.accepted at exact fill", 1500), { id: followUp.id });
          await withTimeout(turn.yield(), "yield at exact fill", 1500);
          const lateSteer = turn.steer("late");
          await withTimeout(assert.rejects(lateSteer, /No prompt is running/), "late steer at exact fill", 1500);
          assert.equal(engineSettled, false, "engine turn.result must stay behind unread updates");
        } finally { await withTimeout(agent.close(), "close after engine exact fill"); }
      }
    }

    // 6. session/load replay updates strictly precede its response (journaled and disk-backed),
    // and post-response updates from libfx/new do not pin later control responses to the output lane.
    for (const mode of ["journaled", "disk"]) {
      for (let trial = 0; trial < 2; trial++) {
        const frames = [];
        const raw = await openRawCore(join(home, `load-${mode}-${trial}`), {
          onFrame(msg) { frames.push(msg); },
        });
        try {
          let sid = "j-sid";
          if (mode === "journaled") {
            await raw.req(2, "libfx/new", { sessionId: sid });
            await raw.req(3, "libfx/journal_open", { sessionId: sid });
          } else {
            const created = await raw.req(2, "session/new", { cwd: home, mcpServers: [] });
            sid = created.result.sessionId;
          }
          raw.setBody(delta("hello replay") + finish);
          await raw.req(4, "session/prompt", { sessionId: sid, prompt: [{ type: "text", text: "hi" }] });
          await new Promise((r) => setTimeout(r, 20));
          frames.length = 0;
          await raw.req(5, "session/load", { sessionId: sid, cwd: home, mcpServers: [] });
          await new Promise((r) => setTimeout(r, 20));
          const respIdx = frames.findIndex((m) => m.id === 5);
          assert.ok(respIdx > 0, `${mode}: expected replay updates before session/load response`);
          const afterResp = frames.filter((m, i) => i > respIdx && m.method === "session/update").length;
          assert.equal(afterResp, 0, `${mode}: session/load response overtook ${afterResp} replay updates`);
        } finally { raw.close(); }
      }
    }
    {
      // Without libfx/journal_open, the next prompt immediately follows libfx/new's trailing available_commands_update.
      const raw = await openRawCore(join(home, "no-journal-after-new"));
      try {
        await raw.req(2, "libfx/new", { sessionId: "nj" });
        raw.setBody(Array.from({ length: 260 }, (_, i) => delta(uniqueText(40000, `q${i}`))).join(""), true);
        raw.setPaused(true);
        raw.send({ id: 3, method: "session/prompt", params: { sessionId: "nj", prompt: [{ type: "text", text: "go" }] } });
        await new Promise((r) => setTimeout(r, 150));
        const modeRes = await raw.req(4, "session/set_mode", { sessionId: "nj", modeId: "ask" }, 1500);
        assert.equal(modeRes.result, null);
        const steerRes = await raw.req(5, "libfx/steer", { sessionId: "nj", id: "in_nj_1", text: "hi" }, 1500);
        assert.equal(steerRes.result, null);
      } finally { raw.close(); }
    }

    // 7. Back-to-back prompts sent immediately after the prior reply never get rejected as still in progress.
    {
      let ranPinned = false;
      if (process.platform === "linux") {
        const pinned = spawnSync("taskset", ["-c", "0", process.execPath, fileURLToPath(import.meta.url), "native-b2b", nativeAddonPath], {
          stdio: "inherit",
        });
        if (!pinned.error && pinned.status === 0) ranPinned = true;
        else if (pinned.error?.code !== "ENOENT") assert.equal(pinned.status, 0, "pinned back-to-back prompt loop failed");
      }
      if (!ranPinned) await runBackToBackPrompts(join(home, "b2b"), 300);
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
