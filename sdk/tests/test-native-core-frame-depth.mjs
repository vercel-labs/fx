#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = require(addonPath);

const home = await mkdtemp(join(tmpdir(), "fx-native-frame-depth-"));
const core = addon.createCore({
  apiKey: "frame-depth-test-key",
  home,
  workspaceRoot: home,
});
const reader = addon.takeCoreReadyFd(core);
const socket = new Socket({ fd: reader, readable: true, writable: false });

let wake;
let pendingReady = false;
function notify() {
  pendingReady = true;
  wake?.();
}
socket.on("data", notify);
socket.on("end", notify);
if (socket.pending) socket.connect({ fd: reader });
const socketClosed = once(socket, "close");

async function waitReady() {
  if (pendingReady) { pendingReady = false; return; }
  let timer;
  try {
    await new Promise((resolveReady, reject) => {
      wake = resolveReady;
      timer = setTimeout(() => reject(new Error("native core timed out waiting for response")), 10_000);
    });
    pendingReady = false;
  } finally {
    wake = null;
    clearTimeout(timer);
  }
}

let buffered = "";
async function nextResponse() {
  for (;;) {
    for (;;) {
      const end = buffered.indexOf("\n");
      if (end < 0) break;
      const line = buffered.slice(0, end);
      buffered = buffered.slice(end + 1);
      if (line.length > 0) return JSON.parse(line);
    }
    await waitReady();
    for (;;) {
      const chunk = addon.drainCore(core);
      if (!chunk.length) break;
      buffered += chunk.toString("utf8");
    }
  }
}

function makeNestedFrame(prefix, suffix, depth) {
  return Buffer.from(`${prefix}${"[".repeat(depth)}${"]".repeat(depth)}${suffix}\n`);
}

try {
  addon.writeCore(core, Buffer.from(`${JSON.stringify({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: 1, clientCapabilities: {} },
  })}\n`));
  const init = await nextResponse();
  assert.equal(init.id, 1);
  assert.ok(init.result);

  const depth = 524_256;
  const deepRequest = makeNestedFrame(
    '{"jsonrpc":"2.0","id":"deep-1","method":"session/prompt","params":',
    "}",
    depth,
  );
  const deepAfter = makeNestedFrame(
    '{"jsonrpc":"2.0","params":',
    ',"method":"session/prompt","id":42}',
    1_000,
  );
  const deepNotification = makeNestedFrame(
    '{"jsonrpc":"2.0","method":"session/cancel","params":',
    "}",
    1_000,
  );
  const deepArray = makeNestedFrame("", "", 1_000);
  const deepUnclosed = Buffer.from(
    `{"jsonrpc":"2.0","id":9,"method":"session/prompt","params":${"[".repeat(1_000)}\n`,
  );
  assert.ok(deepRequest.length >= 1024 * 1024);

  const beforeMaxRssKiB = process.resourceUsage().maxRSS;
  const beforeRssBytes = process.memoryUsage.rss();

  addon.writeCore(core, deepRequest);
  const deepReply = await nextResponse();
  assert.equal(deepReply.id, "deep-1");
  assert.equal(deepReply.error?.code, -32600);
  assert.equal(deepReply.error?.message, "Frame nests too deeply");

  const afterMaxRssKiB = process.resourceUsage().maxRSS;
  const afterRssBytes = process.memoryUsage.rss();
  const maxRssDeltaMiB = (afterMaxRssKiB - beforeMaxRssKiB) / 1024;
  const rssDeltaMiB = (afterRssBytes - beforeRssBytes) / (1024 * 1024);
  assert.ok(
    maxRssDeltaMiB < 25,
    `expected maxRSS delta < 25 MiB for 1 MiB deeply nested frame, got +${maxRssDeltaMiB.toFixed(2)} MiB (rss delta +${rssDeltaMiB.toFixed(2)} MiB)`,
  );

  addon.writeCore(core, deepAfter);
  const afterReply = await nextResponse();
  assert.equal(afterReply.id, 42);
  assert.equal(afterReply.error?.code, -32600);
  assert.equal(afterReply.error?.message, "Frame nests too deeply");

  // A notification gets no reply; the next request arrives directly.
  addon.writeCore(core, deepNotification);
  addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id: 99, method: "unknown-frame-depth-check" })}\n`));
  const probe = await nextResponse();
  assert.equal(probe.id, 99);
  assert.equal(probe.error?.code, -32601);

  addon.writeCore(core, deepArray);
  const arrayReply = await nextResponse();
  assert.equal(arrayReply.id, null);
  assert.equal(arrayReply.error?.code, -32600);

  addon.writeCore(core, deepUnclosed);
  const unclosedReply = await nextResponse();
  assert.equal(unclosedReply.id, null);
  assert.equal(unclosedReply.error?.code, -32700);

  addon.closeCore(core);
  while (!addon.coreExited(core)) await waitReady();
  assert.equal(addon.coreExitCode(core), 0);
  console.log(
    `native core frame depth passed: maxRSS +${maxRssDeltaMiB.toFixed(2)} MiB, rss +${rssDeltaMiB.toFixed(2)} MiB`,
  );
} finally {
  addon.closeCore(core);
  addon.destroyCore(core);
  socket.destroy();
  await socketClosed;
  await rm(home, { recursive: true, force: true });
}
