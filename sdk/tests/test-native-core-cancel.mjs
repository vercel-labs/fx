#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine as createEngine } from "../engine.js";
import { createFxEngine, createMemoryPersistence } from "../node.js";

let requestStartedResolve;
const requestStarted = new Promise((resolveStarted) => { requestStartedResolve = resolveStarted; });
const server = createServer((request) => {
  assert.equal(request.method, "POST");
  assert.equal(request.url, "/stall");
  request.resume();
  request.once("end", requestStartedResolve);
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const withTimeout = (promise, label, ms = 5000) => {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms);
    }),
  ]).finally(() => clearTimeout(timer));
};
try {
  let aborted = false;
  const agent = await createFxEngine({
    nativeAddon: addon,
    backend: "native",
    fetch(input, init) {
      if (init.method === "GET") {
        return Response.json({ object: "list", data: [{ id: "native/test-model", type: "language" }] });
      }
      assert.equal(init.method, "POST");
      assert.equal(input, `http://127.0.0.1:${port}/stall`);
      init.signal.addEventListener("abort", () => { aborted = true; }, { once: true });
      return fetch(input, init);
    },
    apiKey: "native-core-cancel-key",
    gatewayChatUrl: `http://127.0.0.1:${port}/stall`,
    model: "native/test-model",
  });
  const turn = agent.prompt("stall");
  await withTimeout(requestStarted, "stalled gateway POST");
  turn.cancel();
  const result = await withTimeout(turn.result, "native cancellation");
  assert.equal(result.stopReason, "cancelled");
  assert.equal(aborted, true, "turn cancellation must abort Node fetch");
  assert.equal(await agent.close(), undefined);
  console.log("native core cancellation passed: stalled request cancelled and runtime closed");
} finally {
  server.closeAllConnections();
  server.close();
}

const nativeAddon = createRequire(import.meta.url)(addon);
const MODEL = "native/test-model";
const catalogBody = JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] });
const decoder = new TextDecoder();
const storedEvents = (store) => store.records.flatMap((record) => JSON.parse(decoder.decode(record.data)).events);

// 1. transportFetch on native with activeTurn.cancelled must not call abortCoreFetch
//    while session/cancel is still held at writeCore; once delivered, the core keeps the cancel.
{
  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-cancel-transport-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  let coreHandle = null;
  let holding = true;
  let delayedPrompt = null;
  let delayedCancel = null;
  let abortCoreFetchCalls = 0;
  let abortBeforeCancel = 0;
  let failCoreFetchCalls = 0;
  let hostFetches = 0;
  let transportErrorResolve;
  const transportErrorSeen = new Promise((r) => { transportErrorResolve = r; });
  let turnSettledEarly = false;

  const wrappedAddon = {
    ...nativeAddon,
    createCore(opts) { return coreHandle = nativeAddon.createCore(opts); },
    writeCore(handle, bytes) {
      const message = JSON.parse(bytes.toString("utf8"));
      if (holding && message.method === "session/prompt") {
        delayedPrompt = bytes;
      } else if (holding && message.method === "session/cancel") {
        delayedCancel = bytes;
        if (delayedPrompt) {
          nativeAddon.writeCore(handle, delayedPrompt);
          delayedPrompt = null;
        }
      } else {
        nativeAddon.writeCore(handle, bytes);
      }
    },
    abortCoreFetch(handle) {
      abortCoreFetchCalls += 1;
      if (delayedCancel !== null) abortBeforeCancel += 1;
      return nativeAddon.abortCoreFetch(handle);
    },
    failCoreFetch(handle, id) {
      failCoreFetchCalls += 1;
      return nativeAddon.failCoreFetch(handle, id);
    },
  };

  const store = createMemoryPersistence();
  const agent = await createFxEngine({
    nativeAddon: wrappedAddon,
    backend: "native",
    home,
    workspaceRoot: workspace,
    persistence: store,
    apiKey: "native-cancel-transport-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    modelCatalogBody: catalogBody,
    fetch() {
      hostFetches += 1;
      return new Promise(() => {});
    },
    onEvent(event) {
      if (holding && event.type === "transport.error") transportErrorResolve();
    },
  });
  try {
    const turn = agent.prompt("cancel before transportFetch runs");
    turn.result.then(() => { if (delayedCancel !== null) turnSettledEarly = true; }, () => { if (delayedCancel !== null) turnSettledEarly = true; });
    turn.cancel();
    await withTimeout(transportErrorSeen, "transport.error on cancelled turn");
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(abortBeforeCancel, 0, "transportFetch must not call abortCoreFetch before session/cancel");
    assert.equal(abortCoreFetchCalls, 0, "transportFetch must not call abortCoreFetch on native cancel");
    assert.equal(failCoreFetchCalls, 0, "transportFetch cancel must not call failCoreFetch");
    assert.equal(hostFetches, 0, "cancelled turn must not invoke host fetch");
    assert.equal(turnSettledEarly, false, "turn must not end before session/cancel is delivered");

    holding = false;
    const cancelBytes = delayedCancel;
    delayedCancel = null;
    nativeAddon.writeCore(coreHandle, cancelBytes);
    const result = await withTimeout(turn.result, "turn result after session/cancel");
    assert.equal(result.stopReason, "cancelled");
    assert.equal(abortCoreFetchCalls, 0, "abortCoreFetch must stay 0 after session/cancel");

    assert.equal(await agent.close(), undefined);
    const types = storedEvents(store).map((event) => event.type);
    assert.ok(types.includes("turn_cancelling"), `journal missing turn_cancelling; types: ${types.join(",")}`);
    console.log(`native transportFetch cancel passed: abortCoreFetch=0 before/after cancel, types=${types.join(",")}`);
  } finally {
    if (coreHandle && delayedCancel) {
      holding = false;
      try { nativeAddon.writeCore(coreHandle, delayedCancel); } catch {}
    }
    if (coreHandle) { try { nativeAddon.abortCoreFetch(coreHandle); } catch {} }
    await agent.close().catch(() => {});
    rmSync(root, { recursive: true, force: true });
  }
}

// 2. transportFetch falls back to abortHostEffects() when cancelHostFetch is absent (wasm)
//    or when closing is true.
for (const mode of ["wasm", "closing"]) {
  let handler;
  let exitResolve;
  let runtimeFetch;
  let hostFetches = 0;
  let cancelHostFetchCalls = 0;
  let abortHostEffectsCalls = 0;
  let fetchController = null;
  let closingCheckPromise = null;
  let beforeCloseAbort = 0;
  let beforeCloseCancel = 0;
  const runtime = {
    exited: new Promise((r) => { exitResolve = r; }),
    setLineHandler(fn) { handler = fn; },
    write(data) {
      const message = JSON.parse(data);
      if (message.method === "session/prompt" || message.method === "session/cancel") return;
      if (message.id !== undefined) {
        queueMicrotask(() => handler({
          id: message.id,
          result: message.method === "session/new" || message.method === "libfx/new" ? { sessionId: `s-${mode}` } : {},
        }));
      }
    },
    ...(mode === "closing" ? { cancelHostFetch() { cancelHostFetchCalls += 1; fetchController?.abort(); } } : {}),
    abortHostEffects() { abortHostEffectsCalls += 1; fetchController?.abort(); },
    closeStdin() { exitResolve(0); },
  };
  const engine = await createEngine({
    apiKey: "fallback-key",
    fetch() {
      hostFetches += 1;
      return new Promise(() => {});
    },
    runtimeFactory(opts) {
      runtimeFetch = opts.fetch;
      return runtime;
    },
    onEvent(event) {
      if (mode === "closing" && event.type === "runtime.exit") {
        beforeCloseAbort = abortHostEffectsCalls;
        beforeCloseCancel = cancelHostFetchCalls;
        fetchController = new AbortController();
        closingCheckPromise = runtimeFetch("http://127.0.0.1:9/chat", { method: "POST", signal: fetchController.signal });
      }
    },
  });
  try {
    const turn = engine.prompt("fallback check");
    turn.cancel();
    if (mode === "wasm") {
      const beforeAbort = abortHostEffectsCalls;
      fetchController = new AbortController();
      await assert.rejects(() => runtimeFetch("http://127.0.0.1:9/chat", { method: "POST", signal: fetchController.signal }), { name: "AbortError" });
      assert.equal(abortHostEffectsCalls, beforeAbort + 1, "wasm fallback must call abortHostEffects()");
      assert.equal(hostFetches, 0);
      exitResolve(0);
      await turn.result.catch(() => {});
    } else {
      exitResolve(0);
      await turn.result.catch(() => {});
      assert.ok(closingCheckPromise, "runtime.exit must have triggered transportFetch while closing");
      await assert.rejects(() => closingCheckPromise, { name: "AbortError" });
      assert.equal(abortHostEffectsCalls, beforeCloseAbort + 1, "closing fallback must call abortHostEffects()");
      assert.equal(cancelHostFetchCalls, beforeCloseCancel, "closing fallback must not call cancelHostFetch()");
      assert.equal(hostFetches, 0);
    }
    console.log(`transportFetch ${mode} fallback passed: called abortHostEffects()`);
  } finally {
    exitResolve(0);
    await engine.close().catch(() => {});
  }
}

// 3. pumpFetch microtask abort race: turn.cancel() synchronously after pumpFetch queues
//    its microtask must skip options.fetch (and transport events) and not call abortCoreFetch.
{
  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-cancel-pump-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  let cancelNext = false;
  let cancelledInRace = false;
  let turn = null;
  let abortCoreFetchCalls = 0;
  let failCoreFetchCalls = 0;
  let postHostFetches = 0;
  let postTransportStarts = 0;
  let postTransportErrors = 0;
  const wrappedAddon = {
    ...nativeAddon,
    takeCoreFetch(handle) {
      const req = nativeAddon.takeCoreFetch(handle);
      if (req && JSON.parse(req.request.toString("utf8")).method === "POST") {
        cancelNext = true;
      }
      return req;
    },
    coreExitCode(handle) {
      if (cancelNext && turn) {
        cancelNext = false;
        cancelledInRace = true;
        turn.cancel();
      }
      return nativeAddon.coreExitCode(handle);
    },
    abortCoreFetch(handle) {
      abortCoreFetchCalls += 1;
      return nativeAddon.abortCoreFetch(handle);
    },
    failCoreFetch(handle, id) {
      failCoreFetchCalls += 1;
      return nativeAddon.failCoreFetch(handle, id);
    },
  };
  const agent = await createFxEngine({
    nativeAddon: wrappedAddon,
    backend: "native",
    home,
    workspaceRoot: workspace,
    apiKey: "native-cancel-pump-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    modelCatalogBody: catalogBody,
    fetch(_input, init) {
      if (init.method === "POST") postHostFetches += 1;
      return new Promise(() => {});
    },
    onEvent(event) {
      if (event.type === "transport.start" && event.method === "POST") postTransportStarts += 1;
      if (event.type === "transport.error") postTransportErrors += 1;
    },
  });
  try {
    turn = agent.prompt("cancel before pumpFetch microtask runs");
    const result = await withTimeout(turn.result, "pumpFetch microtask cancel");
    assert.equal(cancelledInRace, true, "turn.cancel() must have fired before pumpFetch microtask");
    assert.equal(result.stopReason, "cancelled");
    assert.equal(postHostFetches, 0, "host fetch must not run after microtask abort");
    assert.equal(postTransportStarts, 0, "transport.start must not fire when aborted before microtask");
    assert.equal(postTransportErrors, 0, "transport.error must not fire when aborted before microtask");
    assert.equal(abortCoreFetchCalls, 0, "abortCoreFetch must not be called");
    assert.equal(failCoreFetchCalls, 0, "failCoreFetch must not be called");
    assert.equal(await agent.close(), undefined);
    console.log("native pumpFetch microtask abort race passed: skipped fetch and abortCoreFetch=0");
  } finally {
    await agent.close().catch(() => {});
    rmSync(root, { recursive: true, force: true });
  }
}

// 4. Cancellation during transport.retry on native stops retry and does not call abortCoreFetch.
{
  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-cancel-retry-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  let abortCoreFetchCalls = 0;
  let postFetches = 0;
  let turn = null;
  const wrappedAddon = {
    ...nativeAddon,
    abortCoreFetch(handle) {
      abortCoreFetchCalls += 1;
      return nativeAddon.abortCoreFetch(handle);
    },
  };
  const agent = await createFxEngine({
    nativeAddon: wrappedAddon,
    backend: "native",
    home,
    workspaceRoot: workspace,
    apiKey: "native-cancel-retry-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    modelCatalogBody: catalogBody,
    fetch(_input, init) {
      if (init.method === "POST") postFetches += 1;
      throw new TypeError("injected retry failure");
    },
    onEvent(event) {
      if (event.type === "transport.retry") turn.cancel();
    },
  });
  try {
    turn = agent.prompt("cancel during transport.retry");
    const result = await withTimeout(turn.result, "retry cancel");
    assert.equal(result.stopReason, "cancelled");
    assert.equal(postFetches, 1, "cancel during transport.retry must not issue a second fetch");
    assert.equal(abortCoreFetchCalls, 0, "cancel during transport.retry must not call abortCoreFetch");
    assert.equal(await agent.close(), undefined);
    console.log("native transport.retry cancel passed: no extra fetch and abortCoreFetch=0");
  } finally {
    await agent.close().catch(() => {});
    rmSync(root, { recursive: true, force: true });
  }
}
