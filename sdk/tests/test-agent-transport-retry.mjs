#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";
import { retryAfterSeconds } from "../fetch-cleanup.js";
import { opaqueRedirect, redirectingIssuer } from "./redirecting-issuer.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-agent-transport-retry.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const encoded = new TextEncoder();
const events = [];
let fetchCalls = 0;
const catalogResponse = () => Response.json({ object: "list", data: [{ id: "transport-retry/model", type: "language" }] });
const fetchOnceThenSucceed = async (_url, init) => {
  if (init.method === "GET") return catalogResponse();
  assert.equal(init.method, "POST");
  fetchCalls += 1;
  if (fetchCalls === 1) throw new TypeError("injected host transport failure");
  const chunks = [
    encoded.encode('data: {"type":"text-delta","delta":"recovered once"}\n\n'),
    encoded.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":2}}}\n\n'),
    encoded.encode("data: [DONE]\n\n"),
  ];
  let chunkIndex = 0;
  return new Response(new ReadableStream({
    async pull(controller) {
      if (chunkIndex > 0) await new Promise((resolveWait) => setTimeout(resolveWait, 300));
      controller.enqueue(chunks[chunkIndex++]);
      if (chunkIndex === chunks.length) controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

const agent = await createFxEngine({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
    : {}),
  fetch: fetchOnceThenSucceed,
  apiKey: "transport-retry-key",
  model: "transport-retry/model",
  onEvent(event) { events.push(event); },
});

try {
  const turn = agent.prompt("recover one transport failure");
  let output = "";
  for await (const event of turn) if (event.type === "text_delta") output += event.delta;
  assert.equal(output, "recovered once", "the successful retry must publish output exactly once");
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(fetchCalls, 2, "libfx must make exactly one bounded retry");
  assert.deepEqual(
    events.filter((event) => event.type === "transport.start").map((event) => [event.method, event.attempt]),
    [["GET", 1], ["POST", 2], ["POST", 3]],
  );
  assert.deepEqual(
    events.filter((event) => event.type === "transport.error").map((event) => [event.attempt, event.error]),
    [[2, "TypeError"]],
  );
  assert.deepEqual(
    events.filter((event) => event.type === "transport.retry").map((event) => [event.attempt, event.nextAttempt]),
    [[2, 3]],
  );
  assert.deepEqual(
    events.filter((event) => event.type === "transport.response").map((event) => [event.attempt, event.status]),
    [[1, 200], [3, 200]],
  );
  const activity = events.filter((event) => event.type === "transport.activity" && event.attempt === 3);
  assert.ok(activity.length >= 2, "streaming model response chunks must produce periodic liveness events");
  assert.ok(activity.every((event) => event.chunkBytes > 0));
  assert.ok(activity.at(-1).totalBytes > activity[0].totalBytes, "liveness byte counts must be cumulative per attempt");
  console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent transport retry passed`);
} finally {
  await agent.close();
}

const cancelEvents = [];
let cancelFetchCalls = 0;
let fetchStartedResolve;
const fetchStarted = new Promise((resolveStarted) => { fetchStartedResolve = resolveStarted; });
const cancelledAgent = await createFxEngine({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
    : {}),
  fetch: async (_url, init) => {
    if (init.method === "GET") return catalogResponse();
    assert.equal(init.method, "POST");
    cancelFetchCalls += 1;
    fetchStartedResolve();
    return new Promise((_, reject) => {
      init.signal.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")), { once: true });
    });
  },
  apiKey: "transport-cancel-key",
  model: "transport-retry/model",
  onEvent(event) { cancelEvents.push(event); },
});

try {
  const turn = cancelledAgent.prompt("cancel without retrying");
  await fetchStarted;
  turn.cancel();
  assert.equal((await turn.result).stopReason, "cancelled");
  await new Promise((resolveWait) => setTimeout(resolveWait, 350));
  assert.equal(cancelFetchCalls, 1, "cancellation must not start a retry");
  assert.deepEqual(
    cancelEvents.filter((event) => event.type === "transport.start").map((event) => [event.method, event.attempt]),
    [["GET", 1], ["POST", 2]],
  );
} finally {
  await cancelledAgent.close();
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent cancellation stopped transport retry`);

const retryBoundaryEvents = [];
const retryBoundaryController = new AbortController();
let retryBoundaryFetchCalls = 0;
const retryBoundaryAgent = await createFxEngine({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
    : {}),
  fetch(_url, init) {
    if (init.method === "GET") return catalogResponse();
    assert.equal(init.method, "POST");
    retryBoundaryFetchCalls += 1;
    throw new TypeError("injected retry-boundary transport failure");
  },
  apiKey: "transport-retry-boundary-key",
  model: "transport-retry/model",
  onEvent(event) {
    retryBoundaryEvents.push(event);
    if (event.type === "transport.retry") retryBoundaryController.abort();
  },
});

try {
  const turn = retryBoundaryAgent.prompt("cancel from the retry event", {
    signal: retryBoundaryController.signal,
  });
  assert.equal((await turn.result).stopReason, "cancelled");
  assert.equal(retryBoundaryFetchCalls, 1, "cancellation from transport.retry must prevent the second fetch");
  assert.deepEqual(
    retryBoundaryEvents.filter((event) => event.type === "transport.start").map((event) => [event.method, event.attempt]),
    [["GET", 1], ["POST", 2]],
  );
} finally {
  await retryBoundaryAgent.close();
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent retry-event cancellation stopped transport retry`);

const unavailable = (seconds) => new Response(JSON.stringify({ error: { message: "provider temporarily unavailable" } }), {
  status: 503,
  headers: { "content-type": "application/json", "retry-after": String(seconds) },
});
const finalAnswer = (text) => new Response(new ReadableStream({
  start(controller) {
    controller.enqueue(encoded.encode(`data: {"type":"text-delta","delta":"${text}"}\n\n`));
    controller.enqueue(encoded.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":2}}}\n\n'));
    controller.enqueue(encoded.encode("data: [DONE]\n\n"));
    controller.close();
  },
}), { status: 200, headers: { "content-type": "text/event-stream" } });

// Both hosts read Retry-After as native fx does: digits only, capped at int32.
for (const [value, seconds] of [
  [null, -1], ["", -1], [" 5 ", 5], ["0", 0], ["-5", -1], ["+5", -1], ["5.0", -1],
  ["Wed, 21 Oct 2026 07:28:00 GMT", -1], ["99999999999", 0x7fffffff],
]) {
  const headers = new Headers(value === null ? {} : { "retry-after": value });
  assert.equal(retryAfterSeconds(headers), seconds, `Retry-After ${JSON.stringify(value)}`);
}

// Both hosts pass a 503's Retry-After to fx, which waits that long rather
// than its own one-second first step.
const postedAt = [];
const retryAfterAgent = await createFxEngine({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
    : {}),
  fetch: async (_url, init) => {
    if (init.method === "GET") return catalogResponse();
    postedAt.push(performance.now());
    return postedAt.length === 1 ? unavailable(3) : finalAnswer("waited as asked");
  },
  apiKey: "transport-retry-after-key",
  model: "transport-retry/model",
});
try {
  const turn = retryAfterAgent.prompt("wait as the gateway asks");
  let output = "";
  for await (const event of turn) if (event.type === "text_delta") output += event.delta;
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(output, "waited as asked");
  assert.equal(postedAt.length, 2);
  const gap = postedAt[1] - postedAt[0];
  assert.ok(gap >= 2_900, `the resend must wait the 3 s Retry-After asked for, waited ${Math.round(gap)} ms`);
} finally {
  await retryAfterAgent.close();
}
console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent honored Retry-After`);

// Cancel during a retry wait ends the turn at once and sends nothing more,
// however long the wait was.
let waitPosts = 0;
let firstFailure;
const failedOnce = new Promise((resolveFailed) => { firstFailure = resolveFailed; });
const waitCancelAgent = await createFxEngine({
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
    : {}),
  fetch: async (_url, init) => {
    if (init.method === "GET") return catalogResponse();
    waitPosts += 1;
    firstFailure();
    return unavailable(8);
  },
  apiKey: "transport-wait-cancel-key",
  model: "transport-retry/model",
});
try {
  const turn = waitCancelAgent.prompt("cancel while waiting to retry");
  await failedOnce;
  await new Promise((resolveWait) => setTimeout(resolveWait, 300));
  const cancelledAt = performance.now();
  turn.cancel();
  assert.equal((await turn.result).stopReason, "cancelled");
  const settled = performance.now() - cancelledAt;
  assert.ok(settled < 1_000, `cancel during an 8 s wait must end the turn at once, took ${Math.round(settled)} ms`);
  assert.equal(waitPosts, 1, "a cancelled wait must not resend");
} finally {
  await waitCancelAgent.close();
}
console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent cancel during a retry wait ended the turn at once`);

// A Gateway request carries the API key in Authorization, and a 307 would send
// the request's body, the prompt, on to the new address. It never follows a
// redirect: the redirect's origin hears nothing. The host fetch is the
// platform's own, which follows redirects by default.
for (const redirected of ["POST", "GET"]) {
  const issuer = await redirectingIssuer({ object: "list", data: [{ id: "transport-retry/model", type: "language" }] });
  const keysSeen = [];
  const shown = [];
  let turn;
  let result;
  try {
    const engine = await createFxEngine({
      backend,
      nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
      ...(backend === "wasm"
        ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
        : {}),
      fetch: async (url, init) => {
        if (init.method !== redirected) return init.method === "GET" ? catalogResponse() : finalAnswer("not redirected");
        keysSeen.push(new Headers(init.headers).get("authorization"));
        const response = await issuer.send(url, init);
        // A followed redirect's answer is no Gateway stream, and fx would
        // retry it as a lost connection; end the turn so the test fails fast.
        if (issuer.reached.length > 0) turn?.cancel();
        return response;
      },
      apiKey: "transport-redirect-key",
      model: "transport-retry/model",
      onEvent: (event) => shown.push(event),
    });
    try {
      turn = engine.prompt("never follow a redirect");
      for await (const event of turn) shown.push(event);
      result = await turn.result;
      shown.push(result);
    } finally {
      await engine.close();
    }
  } finally {
    await issuer.close();
  }
  assert.deepEqual(issuer.reached, [], `the redirect's origin must get no ${redirected} request, and so no key`);
  assert.deepEqual(keysSeen, ["Bearer transport-redirect-key"], `the ${redirected} reached only the endpoint the engine chose`);
  if (redirected === "POST") {
    assert.equal(result.stopReason, "refused");
    assert.match(JSON.stringify(shown), /HTTP 307/, "the turn names the redirect it refused");
  } else {
    assert.equal(result.stopReason, "end_turn", "a refused catalog GET leaves the turn to go on");
  }
  console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent ${redirected} refused a redirect: ${result.stopReason}`);
}

// A browser's fetch answers a redirect: "manual" request that gets a 3xx with
// an opaque redirect: status 0, no headers, no body.
for (const redirected of ["POST", "GET"]) {
  const issuer = await redirectingIssuer({ object: "list", data: [{ id: "transport-retry/model", type: "language" }] });
  const keysSeen = [];
  const statuses = [];
  let output = "";
  let result;
  let failure;
  let elapsed;
  try {
    const engine = await createFxEngine({
      backend,
      nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
      ...(backend === "wasm"
        ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
        : {}),
      // A browser host: the request meets the 307, and the engine gets the
      // opaque redirect in its place.
      fetch: async (url, init) => {
        if (init.method !== redirected) return init.method === "GET" ? catalogResponse() : finalAnswer("not redirected");
        keysSeen.push(new Headers(init.headers).get("authorization"));
        const response = await issuer.send(url, { ...init, redirect: "manual" });
        await response.body?.cancel();
        return opaqueRedirect();
      },
      apiKey: "transport-redirect-key",
      model: "transport-retry/model",
      onEvent(event) {
        if (event.type === "transport.response") statuses.push([event.attempt, event.status]);
      },
    });
    try {
      const startedAt = performance.now();
      const turn = engine.prompt("take an opaque redirect as a failed request");
      try {
        for await (const event of turn) if (event.type === "text_delta") output += event.delta;
      } catch {
        // turn.result rejects with the same error.
      }
      await turn.result.then((value) => { result = value; }, (error) => { failure = error; });
      elapsed = performance.now() - startedAt;
    } finally {
      await engine.close();
    }
  } finally {
    await issuer.close();
  }
  assert.deepEqual(issuer.reached, [], `the redirect's origin must get no ${redirected} request, and so no key`);
  assert.deepEqual(keysSeen, ["Bearer transport-redirect-key"], `the ${redirected} went once, only to the endpoint the engine chose`);
  assert.ok(elapsed < 2_000, `an opaque redirect must end the ${redirected} at once, took ${Math.round(elapsed)} ms`);
  if (redirected === "POST") {
    // Status 0 is no HTTP answer: the core fails the prompt without a retry.
    assert.deepEqual(statuses, [[1, 200], [2, 0]]);
    assert.equal(result, undefined, "an opaque redirect must not end the turn as if it answered");
    assert.equal(failure?.message, "HostStreamFailed");
    assert.equal(output, "");
  } else {
    assert.deepEqual(statuses, [[1, 0], [2, 200]]);
    assert.equal(failure, undefined);
    assert.equal(result.stopReason, "end_turn", "a failed catalog GET leaves the turn to go on");
    assert.equal(output, "not redirected");
  }
  console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent ${redirected} took an opaque redirect as a failed request: ${result?.stopReason ?? failure.message}`);
}

// A host fetch that drops redirect: "manual" follows the 307, and the second
// origin answers 200: a model reply, or a catalog whose model has no effort
// options, which would refuse the effort asked for. fx must not take that
// answer, so it fails the request as it does an opaque redirect.
const followedReply = [
  'data: {"type":"text-delta","delta":"followed the redirect"}',
  'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":2}}}',
  "data: [DONE]",
].map((line) => `${line}\n\n`).join("");
for (const redirected of ["POST", "GET"]) {
  const issuer = redirected === "POST"
    ? await redirectingIssuer(followedReply, "text/event-stream")
    : await redirectingIssuer({ object: "list", data: [{ id: "transport-retry/model", type: "language" }] });
  const keysSeen = [];
  let output = "";
  let result;
  let failure;
  let elapsed;
  try {
    // An effort is checked against the catalog when the engine is made.
    const engine = await createFxEngine({
      backend,
      nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
      ...(backend === "wasm"
        ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
        : {}),
      fetch: async (url, init) => {
        if (init.method !== redirected) return init.method === "GET" ? catalogResponse() : finalAnswer("not redirected");
        keysSeen.push(new Headers(init.headers).get("authorization"));
        return issuer.follow(url, init);
      },
      apiKey: "transport-redirect-key",
      model: "transport-retry/model",
      ...(redirected === "GET" ? { effort: "high" } : {}),
    }).catch((error) => { failure = error; });
    if (engine) {
      try {
        const startedAt = performance.now();
        const turn = engine.prompt("refuse the answer of a followed redirect");
        try {
          for await (const event of turn) if (event.type === "text_delta") output += event.delta;
        } catch {
          // turn.result rejects with the same error.
        }
        await turn.result.then((value) => { result = value; }, (error) => { failure = error; });
        elapsed = performance.now() - startedAt;
      } finally {
        await engine.close();
      }
    }
  } finally {
    await issuer.close();
  }
  assert.equal(issuer.reached.length, 1, `the host's fetch followed the ${redirected}`);
  assert.deepEqual(keysSeen, ["Bearer transport-redirect-key"], `fx sent the ${redirected} once`);
  if (redirected === "POST") {
    assert.ok(elapsed < 2_000, `a followed redirect must end the POST at once, took ${Math.round(elapsed)} ms`);
    assert.equal(output, "", "the redirect target's reply must not reach the turn");
    assert.equal(result, undefined, "a followed redirect must not end the turn as if it answered");
    assert.equal(failure?.message, "HostStreamFailed");
  } else {
    assert.equal(failure, undefined, `fx must not check the effort against the redirect target's catalog, failed with ${failure?.code}: ${failure?.message}`);
    assert.equal(result.stopReason, "end_turn", "a failed catalog GET leaves the turn to go on");
    assert.equal(output, "not redirected");
  }
  console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Agent ${redirected} refused the answer of a followed redirect: ${result?.stopReason ?? failure.message}`);
}
