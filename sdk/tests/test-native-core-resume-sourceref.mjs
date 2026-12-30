#!/usr/bin/env node
// Resuming an open journaled turn whose prompt carries a sourceRef-only image
// (no inline bytes, snapshot path, or digest) must succeed without failing on
// MissingImageSnapshot or clearing the open turn with turn_progress_cleared.
// Missing snapshots without a sourceRef, or with a snapshot path or digest,
// must still fail verification.
//
//   node sdk/tests/test-native-core-resume-sourceref.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = createRequire(import.meta.url)(addonPath);
const MODEL = "native/vision-test-model";
const SESSION_ID = "resume-sourceref";
const STEP_MS = 10_000;
const PNG_1X1 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";

function openCore(home, workspace, { onPost } = {}) {
  const core = addon.createCore({
    apiKey: "resume-sourceref-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const journalEvents = [];
  const postBodies = [];
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const replySse = (handle, text) => {
    addon.startCoreFetchResponse(core, handle, 200);
    const body = `data: ${JSON.stringify({ type: "text-delta", delta: text })}\n\n`
      + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
    addon.pushCoreFetchResponse(core, handle, Buffer.from(body));
    addon.finishCoreFetch(core, handle);
  };
  const answerFetch = (taken) => {
    const request = JSON.parse(taken.request.toString("utf8"));
    if (request.method === "GET") {
      addon.startCoreFetchResponse(core, request.handle, 200);
      addon.pushCoreFetchResponse(core, request.handle, Buffer.from(JSON.stringify({
        object: "list",
        data: [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] }],
      })));
      addon.finishCoreFetch(core, request.handle);
      return;
    }
    const body = JSON.parse(taken.body.toString("utf8"));
    postBodies.push(body);
    if (onPost) {
      onPost({ request, body, reply: (text) => replySse(request.handle, text) });
    } else {
      replySse(request.handle, "resumed ok");
    }
  };
  const handle = (message) => {
    if (message.method === "libfx/journal_append") journalEvents.push(...message.params.events);
    else if (message.method === "libfx/journal_flush") send({ id: message.id, result: {} });
    else if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
  };
  const waiters = new Set();
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) if (line) handle(JSON.parse(line));
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      answerFetch(taken);
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const waitFor = (predicate, label) => new Promise((resolveWait, rejectWait) => {
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      const value = predicate();
      if (!value) return;
      settle();
      resolveWait(value);
    };
    const expire = () => {
      settle();
      rejectWait(new Error(`timed out waiting for ${label}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    pump();
  });
  const request = (method, params) => {
    const id = nextId++;
    send({ id, method, params });
    return waitFor(() => answers.get(id), method);
  };
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return { core, request, result, waitFor, journalEvents, postBodies, close };
}

async function startJournaledSession(fx, sessionId, journalEvents) {
  await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await fx.result("libfx/new", { sessionId });
  const params = { sessionId };
  if (journalEvents) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(journalEvents)));
    params.journalAttachment = 1;
  }
  return fx.result("libfx/journal_open", params);
}

function fileParts(body) {
  return (body.prompt || []).flatMap((message) => Array.isArray(message.content) ? message.content.filter((part) => part.type === "file") : []);
}

function promptText(body) {
  return (body.prompt || []).flatMap((message) => Array.isArray(message.content) ? message.content.filter((part) => part.type === "text").map((part) => part.text) : (typeof message.content === "string" ? [message.content] : [])).join("\n");
}

async function captureOpenTurnJournal(home, workspace, sourceRef) {
  let heldPost = null;
  const fx = openCore(home, workspace, {
    onPost(post) {
      heldPost = post;
    },
  });
  try {
    await startJournaledSession(fx, SESSION_ID, null);
    const promptPromise = fx.result("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [
        { type: "text", text: "inspect this" },
        { type: "image", mimeType: "image/png", sourceRef },
      ],
    });
    await fx.waitFor(() => heldPost && fx.journalEvents.some((event) => event.type === "turn_progress"), "open turn_progress checkpoint");
    const openEvents = structuredClone(fx.journalEvents);
    heldPost.reply("initial done");
    assert.equal((await promptPromise).stopReason, "end_turn");
    return openEvents;
  } finally {
    await fx.close();
  }
}

function checkpointImages(events) {
  const progress = events.findLast((event) => event.type === "turn_progress");
  assert.ok(progress, "expected turn_progress event in journal");
  return progress.data.user.images;
}

function mutateAllCheckpointImages(events, fn) {
  for (const event of events) {
    if (event.type === "turn_progress") fn(event.data.user.images[0]);
  }
}

async function resumeJournal(home, workspace, events, sessionId = SESSION_ID) {
  const fx = openCore(home, workspace);
  try {
    const openAnswer = await (async () => {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      await fx.result("libfx/new", { sessionId });
      addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(events)));
      return fx.request("libfx/journal_open", { sessionId, journalAttachment: 1 });
    })();
    if (openAnswer.error) {
      return { opened: openAnswer, resume: null, journalEvents: [...fx.journalEvents], postBodies: [...fx.postBodies] };
    }
    assert.equal(openAnswer.result.resumable, true, `expected resumable open turn, got ${JSON.stringify(openAnswer.result)}`);
    const resume = await fx.request("session/prompt", {
      sessionId,
      prompt: [],
      _meta: { fx: { continueRecovery: true, freshOutput: true } },
    });
    return { opened: openAnswer, resume, journalEvents: [...fx.journalEvents], postBodies: [...fx.postBodies] };
  } finally {
    await fx.close();
  }
}

function mulberry32(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randomValidSourceRef(next, maxBytes) {
  const alphabet = [
    "a", "z", "A", "Z", "0", "9", ":", "/", "-", "_", ".", " ", "\"", "\\", "[", "]", "{", "}", "?", "=", "&", "é", "中",
  ];
  const target = 1 + Math.floor(next() * maxBytes);
  let out = "";
  let bytes = 0;
  while (bytes < target) {
    const ch = alphabet[Math.floor(next() * alphabet.length)];
    const len = Buffer.byteLength(ch, "utf8");
    if (bytes + len > maxBytes) break;
    out += ch;
    bytes += len;
  }
  return out || "x";
}

const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-resume-sourceref-home-")));
const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-resume-sourceref-ws-")));
try {
  // 1. Source-ref-only prompt image in a real open journal resumes cleanly.
  const openEvents = await captureOpenTurnJournal(home, workspace, "host:img1");
  const images = checkpointImages(openEvents);
  assert.equal(images.length, 1);
  assert.equal(images[0].snapshot_path, null);
  assert.equal(images[0].snapshot_sha256, null);
  assert.equal(images[0].inline_data, undefined);
  assert.equal(images[0].source_ref, "host:img1");

  const resumed = await resumeJournal(home, workspace, openEvents);
  assert.equal(resumed.resume.error, undefined, `resume failed: ${JSON.stringify(resumed.resume.error)}`);
  assert.equal(resumed.resume.result.stopReason, "end_turn");
  assert.equal(
    resumed.journalEvents.some((event) => event.type === "turn_progress_cleared"),
    false,
    `resume must not emit turn_progress_cleared: ${JSON.stringify(resumed.journalEvents)}`,
  );
  assert.equal(resumed.journalEvents.some((event) => event.type === "turn_committed"), true);
  assert.equal(resumed.postBodies.length, 1);
  assert.deepEqual(fileParts(resumed.postBodies[0]), []);
  const resumedText = promptText(resumed.postBodies[0]);
  assert.match(resumedText, /only a host source reference was supplied/);
  assert.ok(resumedText.includes(JSON.stringify("host:img1")), "resumed request lost host:img1 recovery notice");
  assert.match(resumedText, /host-provided tool/);

  // 2. Missing snapshot without source_ref still fails with MissingImageSnapshot.
  {
    const noRef = structuredClone(openEvents);
    mutateAllCheckpointImages(noRef, (image) => { delete image.source_ref; });
    const outcome = await resumeJournal(home, workspace, noRef, "missing-no-ref");
    assert.equal(outcome.opened.error, undefined, `unexpected open error: ${JSON.stringify(outcome.opened.error)}`);
    assert.ok(outcome.resume.error, "missing image without source_ref must fail resume");
    assert.match(JSON.stringify(outcome.resume.error), /MissingImageSnapshot/);
    assert.equal(outcome.postBodies.length, 0);
  }

  // 3. source_ref paired with a missing snapshot_path still fails verification.
  {
    const withPath = structuredClone(openEvents);
    const missingFile = join(workspace, "missing-snapshot.bin");
    mutateAllCheckpointImages(withPath, (image) => {
      image.snapshot_path = missingFile;
      image.snapshot_sha256 = "0".repeat(64);
    });
    const outcome = await resumeJournal(home, workspace, withPath, "missing-with-path");
    assert.ok(outcome.opened.error || outcome.resume.error, "missing snapshot_path with source_ref must fail");
    if (outcome.resume) {
      assert.match(JSON.stringify(outcome.resume.error), /MissingImageSnapshot/);
    }
    assert.equal(outcome.postBodies.length, 0);
  }

  // 4. source_ref paired with snapshot_sha256 (dropped open-turn image) still fails verification.
  {
    const dropped = structuredClone(openEvents);
    mutateAllCheckpointImages(dropped, (image) => {
      image.snapshot_sha256 = "a".repeat(64);
      image.dropped = true;
    });
    const outcome = await resumeJournal(home, workspace, dropped, "missing-with-digest");
    assert.equal(outcome.opened.error, undefined, `unexpected open error: ${JSON.stringify(outcome.opened.error)}`);
    assert.ok(outcome.resume.error, "missing bytes with snapshot_sha256 must fail");
    assert.match(JSON.stringify(outcome.resume.error), /MissingImageSnapshot/);
    assert.equal(outcome.postBodies.length, 0);
  }

  // 5. source_ref paired with inline_data and a wrong digest still fails verification.
  {
    const corrupt = structuredClone(openEvents);
    mutateAllCheckpointImages(corrupt, (image) => {
      image.inline_data = { encoding: "base64", data: PNG_1X1 };
      image.snapshot_sha256 = "f".repeat(64);
    });
    const outcome = await resumeJournal(home, workspace, corrupt, "corrupt-inline");
    assert.equal(outcome.opened.error, undefined, `unexpected open error: ${JSON.stringify(outcome.opened.error)}`);
    assert.ok(outcome.resume.error, "corrupt inline_data with source_ref must fail");
    assert.match(JSON.stringify(outcome.resume.error), /ImageSnapshotCorrupt/);
    assert.equal(outcome.postBodies.length, 0);
  }

  // 6. Fixed-seed fuzz loop over valid source_ref strings.
  const next = mulberry32(0x5eed1234);
  const refs = [
    "a",
    "x".repeat(512),
    "host:\"quoted\"\\slash/[bracket]",
    "uploads:café/画像.png",
  ];
  for (let i = 0; i < 8; i++) {
    refs.push(randomValidSourceRef(next, 256));
  }
  for (let i = 0; i < refs.length; i++) {
    const ref = refs[i];
    const events = structuredClone(openEvents);
    mutateAllCheckpointImages(events, (image) => { image.source_ref = ref; });
    const outcome = await resumeJournal(home, workspace, events, `fuzz-ref-${i}`);
    assert.equal(outcome.resume.error, undefined, `fuzz source_ref ${i} failed: ${JSON.stringify(outcome.resume.error)}`);
    assert.equal(outcome.resume.result.stopReason, "end_turn");
    assert.equal(outcome.journalEvents.some((event) => event.type === "turn_progress_cleared"), false);
    assert.equal(outcome.postBodies.length, 1);
    assert.deepEqual(fileParts(outcome.postBodies[0]), []);
    assert.ok(
      promptText(outcome.postBodies[0]).includes(JSON.stringify(ref)),
      `fuzz source_ref ${i} missing from recovery notice`,
    );
  }
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
console.log("native sourceRef-only image resume passed");
