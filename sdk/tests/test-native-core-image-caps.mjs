#!/usr/bin/env node
// Verifies native core bounds when resolving repeated named images and when
// staging images for `libfx/journal_open`.
//
//   node sdk/tests/test-native-core-image-caps.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = createRequire(import.meta.url)(addonPath);

const MODEL = "native/test-model";
const STEP_MS = 10_000;
const MAX_STAGED_IMAGES = 4096 + 8;
const MAX_OPEN_STAGED_IMAGES = MAX_STAGED_IMAGES * 2;
const PNG_1X1 = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=",
  "base64",
);
const EMPTY_EXECUTION = { schema_version: 3, tool_steps: [], files: [] };

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const hexName = (index, prefix) => `${prefix}${index.toString(16)}`.padStart(64, "0");

function makePng(size, tag) {
  const buf = Buffer.alloc(size, tag & 0xff);
  PNG_1X1.copy(buf);
  return buf;
}

function namedImage(id, digest, size) {
  return {
    id,
    path: `inline://image-${id}`,
    media_type: "image/png",
    snapshot_path: null,
    snapshot_sha256: digest,
    inline_ref: digest,
    inline_size: size,
  };
}

function committedTurn(seq, images) {
  return {
    v: 3,
    seq,
    turn: seq,
    type: "turn_committed",
    data: {
      kind: "assistant",
      user: { text: `turn ${seq}`, images },
      assistant: "ok",
      execution: EMPTY_EXECUTION,
    },
  };
}

function openCore(home, workspace) {
  const core = addon.createCore({
    apiKey: "image-caps-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const waiters = new Set();
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const message = JSON.parse(line);
      if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const request = (method, params) => new Promise((resolveAnswer, rejectAnswer) => {
    const id = nextId++;
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (!answers.has(id)) return;
      settle();
      resolveAnswer(answers.get(id));
    };
    const expire = () => {
      settle();
      rejectAnswer(new Error(`timed out waiting for ${method}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    send({ id, method, params });
    pump();
  });
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const stageBatch = async (sessionId, items) => {
    addon.discardCoreAttachments(core);
    const images = items.map(({ name, bytes }, index) => {
      const attachment = index + 1;
      addon.writeCoreAttachment(core, attachment, bytes);
      return { name, attachment };
    });
    return request("libfx/journal_images", { sessionId, images });
  };
  const openJournal = async (sessionId, events, extra = {}) => {
    addon.discardCoreAttachments(core);
    addon.writeCoreAttachment(core, 1, Buffer.from(JSON.stringify(events)));
    return request("libfx/journal_open", { sessionId, journalAttachment: 1, ...extra });
  };
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return { core, request, result, stageBatch, openJournal, close };
}

async function withSession(home, workspace, sessionId, fn) {
  const fx = openCore(home, workspace);
  try {
    await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
    await fx.result("libfx/new", { sessionId });
    await fn(fx);
  } finally {
    await fx.close();
  }
}

const home = mkdtempSync(join(tmpdir(), "fx-image-caps-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-image-caps-workspace-"));
const failures = [];
const check = async (name, fn) => {
  try {
    await fn();
  } catch (error) {
    failures.push(`${name}: ${error.message}`);
  }
};

try {
  // 1. A normal journal with distinct images and a few repeated images opens cleanly.
  await check("normal journal opens", () => withSession(home, workspace, "normal-images", async (fx) => {
    const first = makePng(1024, 1);
    const second = makePng(2048, 2);
    const firstName = sha256(first);
    const secondName = sha256(second);
    const events = [
      committedTurn(1, [namedImage(1, firstName, first.length)]),
      committedTurn(2, [namedImage(2, secondName, second.length), namedImage(3, firstName, first.length)]),
    ];
    const staged = await fx.stageBatch("normal-images", [
      { name: firstName, bytes: first },
      { name: secondName, bytes: second },
    ]);
    assert.equal(staged.error, undefined, JSON.stringify(staged.error));
    const opened = await fx.openJournal("normal-images", events, { imageStore: true });
    assert.equal(opened.error, undefined, JSON.stringify(opened.error));
    assert.equal(opened.result.turns, 2);
  }));

  // 2a. Reusing the same 3 MiB PNG across 9 normal turns (27 MiB, within the 518 MiB cap) reopens cleanly.
  await check("repeated inline_ref within window reopens", () => withSession(home, workspace, "repeat-ok", async (fx) => {
    const blob = makePng(3 * 1024 * 1024, 9);
    const digest = sha256(blob);
    const events = Array.from({ length: 9 }, (_, turnIndex) =>
      committedTurn(turnIndex + 1, [namedImage(turnIndex + 1, digest, blob.length)]),
    );
    const staged = await fx.stageBatch("repeat-ok", [{ name: digest, bytes: blob }]);
    assert.equal(staged.error, undefined, JSON.stringify(staged.error));
    const opened = await fx.openJournal("repeat-ok", events, { imageStore: true });
    assert.equal(opened.error, undefined, JSON.stringify(opened.error));
    assert.equal(opened.result.turns, 9);
  }));

  // 2b. One 4 MiB staged image referenced 130 times (520 MiB > 518 MiB cap) is rejected cleanly.
  await check("repeated inline_ref total cap", () => withSession(home, workspace, "repeat-images", async (fx) => {
    const blob = makePng(4 * 1024 * 1024, 7);
    const digest = sha256(blob);
    const events = Array.from({ length: 130 }, (_, turnIndex) =>
      committedTurn(turnIndex + 1, [namedImage(turnIndex + 1, digest, blob.length)]),
    );
    const staged = await fx.stageBatch("repeat-images", [{ name: digest, bytes: blob }]);
    assert.equal(staged.error, undefined, JSON.stringify(staged.error));
    const opened = await fx.openJournal("repeat-images", events, { imageStore: true });
    assert.equal(
      opened.error?.message,
      "Invalid libfx journal",
      `expected rejection past 518 MiB, got ${JSON.stringify(opened)}`,
    );
  }));

  // 3. 4,200 un-staged distinct inline_refs do not let 4,160 unrelated blobs stage past 4,104.
  await check("unrelated blobs past max_staged_images", () => withSession(home, workspace, "staging-unrelated", async (fx) => {
    const missing = Array.from({ length: 4200 }, (_, i) => namedImage(i + 1, hexName(i, "a"), 71));
    const firstOpen = await fx.openJournal("staging-unrelated", [committedTurn(1, missing)], { imageStore: false });
    assert.equal(firstOpen.error, undefined, JSON.stringify(firstOpen.error));
    assert.equal(firstOpen.result.imagesNeeded.length, 4200);

    let stagedCount = 0;
    let rejected = null;
    for (let base = 0; base < 4160; base += 8) {
      const batch = [];
      for (let j = 0; j < 8 && base + j < 4160; j++) {
        const bytes = Buffer.alloc(8);
        bytes.writeUInt32LE(base + j, 0);
        bytes.writeUInt32LE(0x55555555, 4);
        batch.push({ name: sha256(bytes), bytes });
      }
      const answer = await fx.stageBatch("staging-unrelated", batch);
      if (answer.error) {
        rejected = answer.error;
        break;
      }
      stagedCount = answer.result.staged;
    }
    assert.equal(
      rejected?.message,
      "libfx journal images are too large",
      `expected rejection past ${MAX_STAGED_IMAGES}, staged=${stagedCount}, err=${JSON.stringify(rejected)}`,
    );
    assert.equal(stagedCount, MAX_STAGED_IMAGES, `expected to stop at ${MAX_STAGED_IMAGES}, staged=${stagedCount}`);
  }));

  // 4. Missing-image totals past the byte or open-turn image ceilings are refused immediately.
  await check("missing-image byte and count ceilings", () => withSession(home, workspace, "staging-ceilings", async (fx) => {
    const hugeBytes = Array.from({ length: 30 }, (_, i) => namedImage(i + 1, hexName(i, "b"), 20 * 1024 * 1024));
    const byteResp = await fx.openJournal("staging-ceilings", [committedTurn(1, hugeBytes)], { imageStore: false });
    assert.equal(
      byteResp.error?.message,
      "libfx journal is too large",
      `expected byte-ceiling rejection, got ${JSON.stringify(byteResp.error ?? { needed: byteResp.result?.imagesNeeded?.length })}`,
    );

    const tooMany = Array.from({ length: MAX_OPEN_STAGED_IMAGES + 1 }, (_, i) => namedImage(i + 1, hexName(i, "c"), 71));
    const countResp = await fx.openJournal("staging-ceilings", [committedTurn(1, tooMany)], { imageStore: false });
    assert.equal(
      countResp.error?.message,
      "libfx journal is too large",
      `expected count-ceiling rejection, got ${JSON.stringify(countResp.error ?? { needed: countResp.result?.imagesNeeded?.length })}`,
    );
  }));

  // 5. 4,112 matching images reported missing still stage past 4,104 and reopen cleanly.
  await check("matching open-turn images past base limit", () => withSession(home, workspace, "staging-matching", async (fx) => {
    const count = 4112;
    const entries = Array.from({ length: count }, (_, i) => {
      const bytes = makePng(72, 0);
      bytes.writeUInt32LE(i, 68);
      return { name: sha256(bytes), bytes };
    });
    const refs = entries.map(({ name, bytes }, i) => namedImage(i + 1, name, bytes.length));
    const firstOpen = await fx.openJournal("staging-matching", [committedTurn(1, refs)], { imageStore: false });
    assert.equal(firstOpen.error, undefined, JSON.stringify(firstOpen.error));
    assert.equal(firstOpen.result.imagesNeeded.length, count);
    let stagedCount = 0;
    for (let base = 0; base < count; base += 8) {
      const answer = await fx.stageBatch("staging-matching", entries.slice(base, base + 8));
      assert.equal(answer.error, undefined, `batch ${base} failed: ${JSON.stringify(answer.error)}`);
      stagedCount = answer.result.staged;
    }
    assert.equal(stagedCount, count);
    const secondOpen = await fx.openJournal("staging-matching", [committedTurn(1, refs)], { imageStore: false });
    assert.equal(secondOpen.error, undefined, JSON.stringify(secondOpen.error));
    assert.equal(secondOpen.result.turns, 1);
  }));
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}

if (failures.length > 0) {
  for (const failure of failures) console.error(`FAIL ${failure}`);
  process.exit(1);
}
console.log("native core image caps passed");
