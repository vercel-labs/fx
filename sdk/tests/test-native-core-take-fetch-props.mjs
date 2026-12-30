#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const mode = process.env.LIBFX_TAKE_FETCH_PROPS_MODE || "";

const catalogBody = Buffer.from(JSON.stringify({
  object: "list",
  data: [{ id: "native/test-model", type: "language" }],
}));

function finishBody(text) {
  return Buffer.from([
    `data: ${JSON.stringify({ type: "text-delta", delta: text })}\n\n`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n',
    "data: [DONE]\n\n",
  ].join(""));
}

function createClient(addon) {
  const workDir = mkdtempSync(resolve(tmpdir(), "libfx-take-fetch-"));
  const core = addon.createCore({
    apiKey: "take-fetch-props-key",
    model: "native/test-model",
    home: workDir,
    workspaceRoot: workDir,
    gatewayChatUrl: "http://127.0.0.1:31337/chat",
  });
  const readyFd = addon.takeCoreReadyFd(core);
  const socket = new Socket({ fd: readyFd, readable: true, writable: false });
  let wake = null;
  let pendingReady = false;
  const notify = () => {
    pendingReady = true;
    wake?.();
  };
  socket.on("data", notify);
  socket.on("end", notify);
  if (socket.pending) socket.connect({ fd: readyFd });
  const socketClosed = once(socket, "close");

  let nextId = 1;
  let buffered = "";
  const pendingMessages = new Map();

  async function waitReady(label, ms = 5000) {
    if (pendingReady) {
      pendingReady = false;
      return;
    }
    let timer;
    try {
      await new Promise((resolveReady, reject) => {
        wake = resolveReady;
        timer = setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms);
      });
      pendingReady = false;
    } finally {
      wake = null;
      clearTimeout(timer);
    }
  }

  function send(method, params = {}) {
    const id = nextId++;
    addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`));
    return id;
  }

  async function waitForResponse(id, label) {
    for (;;) {
      if (pendingMessages.has(id)) {
        const message = pendingMessages.get(id);
        pendingMessages.delete(id);
        return message;
      }
      for (;;) {
        const chunk = addon.drainCore(core);
        if (!chunk.length) break;
        buffered += chunk.toString("utf8");
        for (;;) {
          const end = buffered.indexOf("\n");
          if (end < 0) break;
          const line = buffered.slice(0, end);
          buffered = buffered.slice(end + 1);
          if (!line) continue;
          const message = JSON.parse(line);
          if (Object.hasOwn(message, "id")) pendingMessages.set(message.id, message);
        }
      }
      if (pendingMessages.has(id)) continue;
      await waitReady(label);
    }
  }

  async function request(method, params = {}) {
    return waitForResponse(send(method, params), method);
  }

  async function waitForFetch(label, takeFn) {
    for (;;) {
      const taken = takeFn();
      if (taken !== null) return taken;
      await waitReady(label);
    }
  }

  function respond(handle, body) {
    assert.equal(addon.startCoreFetchResponse(core, handle, 200), 1);
    assert.equal(addon.pushCoreFetchResponse(core, handle, body), 1);
    const done = addon.finishCoreFetch(core, handle);
    assert.ok(done === 0 || done === 1, `unexpected finishCoreFetch result: ${done}`);
  }

  async function close() {
    addon.closeCore(core);
    addon.destroyCore(core);
    socket.destroy();
    await socketClosed;
    rmSync(workDir, { recursive: true, force: true });
  }

  return { core, send, waitForResponse, request, waitForFetch, respond, close };
}

function withPrototypeAccessors(descriptors, fn) {
  for (const [key, descriptor] of Object.entries(descriptors)) {
    Object.defineProperty(Object.prototype, key, descriptor);
  }
  try {
    return fn();
  } finally {
    for (const key of Object.keys(descriptors)) {
      delete Object.prototype[key];
    }
  }
}

function makeSetterDescriptors(addon, core, observed, reenter) {
  const make = (key) => ({
    configurable: true,
    set(value) {
      observed.push({ key, value });
      if (reenter) {
        addon.coreExited(core);
        addon.takeCoreFetch(core);
      }
    },
  });
  return { request: make("request"), body: make("body") };
}

function assertOwnDataDescriptors(taken) {
  assert.equal(typeof taken, "object");
  assert.notEqual(taken, null);
  for (const key of ["request", "body"]) {
    const desc = Object.getOwnPropertyDescriptor(taken, key);
    assert.ok(desc, `missing own descriptor for ${key}`);
    assert.equal(desc.writable, true, `${key} must be writable`);
    assert.equal(desc.enumerable, true, `${key} must be enumerable`);
    assert.equal(desc.configurable, true, `${key} must be configurable`);
    assert.ok(Buffer.isBuffer(desc.value), `${key} must be a Buffer`);
  }
}

async function runSingleProbe(addon, probeMode) {
  const client = createClient(addon);
  const { core } = client;
  const observed = [];
  const descriptors = probeMode === "readonly"
    ? {
        request: { value: "inherited-request", writable: false, configurable: true },
        body: { value: "inherited-body", writable: false, configurable: true },
      }
    : makeSetterDescriptors(addon, core, observed, probeMode === "reenter");
  const takeGuarded = () => withPrototypeAccessors(descriptors, () => addon.takeCoreFetch(core));

  try {
    assert.equal(takeGuarded(), null, "idle core must return null");
    assert.ok((await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    const sessionId = (await client.request("session/new")).result.sessionId;
    const promptText = `probe-${probeMode}`;
    const promptId = client.send("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: promptText }],
    });

    let postMetadata = null;
    let postBody = null;
    let sawCatalog = false;
    while (!postMetadata) {
      const taken = await client.waitForFetch("pending fetch", takeGuarded);
      assert.equal(observed.length, 0, `inherited setter ran: ${observed.map((entry) => entry.key).join(", ")}`);
      assertOwnDataDescriptors(taken);
      assert.equal(takeGuarded(), null, "second takeCoreFetch while in flight must return null");
      const metadata = JSON.parse(taken.request.toString("utf8"));
      assert.ok(Number.isInteger(metadata.handle) && metadata.handle > 0);
      if (metadata.method === "GET") {
        sawCatalog = true;
        assert.equal(taken.body.length, 0);
        client.respond(metadata.handle, catalogBody);
      } else {
        postMetadata = metadata;
        postBody = taken.body;
      }
    }

    assert.equal(sawCatalog, true);
    assert.equal(postMetadata.method, "POST");
    assert.equal(postMetadata.url, "http://127.0.0.1:31337/chat");
    const parsed = JSON.parse(postBody.toString("utf8"));
    assert.ok(Array.isArray(parsed.prompt));
    assert.ok(JSON.stringify(parsed.prompt).includes(promptText));

    client.respond(postMetadata.handle, finishBody("ok"));
    assert.equal((await client.waitForResponse(promptId, "prompt response")).result?.stopReason, "end_turn");
    assert.equal(takeGuarded(), null, "core must return null after fetch completes");
    assert.equal(observed.length, 0);
  } finally {
    await client.close();
  }
}

async function runRepeatedAndFuzz(addon) {
  const client = createClient(addon);
  const { core } = client;
  const observed = [];
  const descriptors = makeSetterDescriptors(addon, core, observed, true);
  const takeGuarded = () => withPrototypeAccessors(descriptors, () => addon.takeCoreFetch(core));

  let seed = 0x13579bdf;
  const nextRand = () => {
    seed ^= seed << 13;
    seed ^= seed >>> 17;
    seed ^= seed << 5;
    return seed >>> 0;
  };
  const sizes = [0, 1, 128 * 1024, 0, 1, 4096];
  for (let i = 0; i < 18; i++) sizes.push(nextRand() % (128 * 1024 + 1));

  try {
    assert.ok((await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    let prevHandle = 0;
    let prevMarker = null;
    for (let i = 0; i < sizes.length; i++) {
      const size = sizes[i];
      const sessionId = (await client.request("session/new")).result.sessionId;
      const marker = `fuzz-iter-${i}-len-${size}:`;
      const payload = String.fromCharCode(65 + (i % 26)).repeat(size);
      const promptId = client.send("session/prompt", {
        sessionId,
        prompt: [{ type: "text", text: marker + payload }],
      });

      let post = null;
      let postBody = null;
      while (!post) {
        const taken = await client.waitForFetch(`fetch-${i}`, takeGuarded);
        assert.equal(observed.length, 0);
        assertOwnDataDescriptors(taken);
        const metadata = JSON.parse(taken.request.toString("utf8"));
        assert.ok(metadata.handle > prevHandle);
        prevHandle = metadata.handle;
        if (metadata.method === "GET") {
          assert.equal(taken.body.length, 0);
          client.respond(metadata.handle, catalogBody);
        } else {
          post = metadata;
          postBody = taken.body.toString("utf8");
        }
      }

      assert.equal(post.method, "POST");
      assert.ok(postBody.includes(marker), `missing marker for iteration ${i}`);
      assert.ok(postBody.includes(payload), `missing payload of length ${size} for iteration ${i}`);
      if (prevMarker !== null) {
        assert.equal(postBody.includes(prevMarker), false, `stale bytes from previous fetch in iteration ${i}`);
      }
      prevMarker = marker;

      client.respond(post.handle, finishBody("ok"));
      assert.equal((await client.waitForResponse(promptId, `reply-${i}`)).result?.stopReason, "end_turn");
    }
    assert.equal(takeGuarded(), null);
    assert.equal(observed.length, 0);
  } finally {
    await client.close();
  }
}

if (!mode) {
  for (const childMode of ["reenter", "record", "readonly"]) {
    const result = spawnSync(process.execPath, [scriptPath, addonPath], {
      cwd: process.cwd(),
      encoding: "utf8",
      timeout: 5000,
      killSignal: "SIGKILL",
      env: { ...process.env, LIBFX_TAKE_FETCH_PROPS_MODE: childMode },
    });
    if (result.error?.code === "ETIMEDOUT") {
      assert.fail(`takeCoreFetch stalled in child mode "${childMode}"`);
    }
    if (result.error) throw result.error;
    assert.equal(
      result.status,
      0,
      `child mode "${childMode}" failed (status=${result.status}, signal=${result.signal}):\n${result.stderr || result.stdout}`,
    );
  }
  await runRepeatedAndFuzz(require(addonPath));
  console.log("native core takeCoreFetch property checks passed");
} else {
  await runSingleProbe(require(addonPath), mode);
}
