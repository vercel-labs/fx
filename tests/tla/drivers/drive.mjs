#!/usr/bin/env bun
// Drives real libfx, with its Zig kernel loaded through the native addon or
// WebAssembly, along paths of the TLC state graph of DurableSession.tla, and
// checks after every step that the code is in a state the model allows.
//
//   bun tests/tla/drivers/drive.mjs [send|lookup|write|cutoff|leased|queue|handoff] [--walks N] [--seed S] [--backend native|wasm]
//     [--durability local|world|vercel] [--hooks] [--lease-lag MS] [--release-lag MS] [--record-lag MS]
//
// The lookup and cutoff graphs run a lookup, which starts before its intent
// is stored: the driver holds that intent's record, so the call runs while
// its intent is on its way, until the model's Intent step lets it land. The
// write graph runs an idempotent tool that writes, and the send graph a tool
// with effects; both wait for their intent. Each model response names a new
// call id, as a model's does, and the driver counts the execution ids the
// tool ran under.
//
// The leased graph is the send graph with Heartbeat: its agents keep the
// session in a World that cannot tell whether a holder runs, so each renews
// a 1 s lease. A freeze holds the worker's renewals until its lease runs
// out, and a wake lets them land. With --lease-lag each lease write lands MS
// ms after it goes out, as on a slow World.
//
// With --durability world each agent is given its own app-built World on the
// directory through world(), as servers with their own instances would (see
// sdk/tests/app-world.mjs).
//
// The queue graph is the send graph with QueueHeld: each agent's World has a
// queue that delivers as Vercel Queues does and no other sign of whether a
// worker lives (see sdk/tests/queue-world.mjs), so a worker holds the
// session for as long as its delivery holds its message. A freeze is the
// queue giving up on that delivery, and the Start that finds the frozen
// holder is that holder's message, delivered to the other agent. With --durability vercel the agents keep the
// session in Vercel's World (see sdk/tests/vercel-storage.mjs for what it
// needs) instead of files.
//
// `tests/tla/sdk/check.sh` model-checks the spec and writes its
// graphs/<graph>.dot; the cutoff
// graph runs lookup with more claims and no freezes, so a step can be cut off
// at the deadline until the bound stops running it.
//
// The handoff graph, from DurableHandOff.tla, is the cutoff graph with a host
// that hands one worker's process off (agent.handOff()): the asked worker
// takes no new work, its turn yields at the save before its next model
// request, or the bound cuts it off as the deadline does, and the other
// worker continues the turn. A walk reaches Yield only when the host asks the
// worker that runs the tool before the tool ends, so in this graph every other
// step goes toward the nearest Yield (stepsToYield below).
//
// Each walk starts two agents, A and B, on one World directory, each in a
// server of its own: a worker thread, session-process.mjs, with its own
// registry of agents, as another server has, so the two are copies of one
// agent. Every model request and tool call waits until the driver releases
// it, and so does each worker's claim on the session, so the driver decides
// the interleaving: it performs the step the walk chose, waits for the code
// to settle, reads back each worker's position, the tool runs, and the epoch
// of every UI line, and moves to the successor state that matches. A step
// the model has no matching successor for is a conformance failure.
import { strict as assert } from "node:assert";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";
import { loadGraph } from "./graph.mjs";
import { sharedSet, sharedSetBuffer } from "./shared-set.mjs";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? args[index + 1] : fallback;
};
const graphName = args.find((arg) => ["send", "lookup", "write", "cutoff", "leased", "queue", "handoff"].includes(arg)) ?? "send";
const tool = graphName === "cutoff" || graphName === "handoff" ? "lookup" : graphName === "leased" || graphName === "queue" ? "send" : graphName;
// The tool as the host declares it, and whether its calls run ahead.
const toolFlags = { lookup: { idempotent: true }, write: { idempotent: true, writes: true }, send: { idempotent: false } }[tool];
const runsAhead = tool === "lookup";
const walks = Number(option("walks", 40));
const backend = option("backend", "native");
const leased = graphName === "leased";
const durabilityKind = option("durability", leased ? "leased" : graphName === "queue" ? "queue" : "local");
if (!["local", "world", "vercel", "leased", "queue"].includes(durabilityKind)) throw new Error("--durability is local, world or vercel");
// Only the leased graph has the heartbeat's steps, and only its World renews
// leases; only the queue graph has a queue that shows whether a worker lives.
if (leased !== (durabilityKind === "leased")) throw new Error("the leased graph runs on its own World, and only it does");
if ((graphName === "queue") !== (durabilityKind === "queue")) throw new Error("the queue graph runs on its own World, and only it does");
// How long a leased worker's lease lasts after its last renewal.
const leaseMs = 1000;
const leaseLagMs = Number(option("lease-lag", 0));
if (!Number.isFinite(leaseLagMs) || leaseLagMs < 0) throw new Error("--lease-lag is a number of milliseconds");
const releaseLagMs = Number(option("release-lag", 0));
if (!Number.isFinite(releaseLagMs) || releaseLagMs < 0) throw new Error("--release-lag is a number of milliseconds");
const rawRecordLag = option("record-lag", "0") ?? "";
const recordLagMs = rawRecordLag.trim() === "" ? Number.NaN : Number(rawRecordLag);
if (!Number.isFinite(recordLagMs) || recordLagMs < 0) throw new Error("--record-lag is a number of milliseconds");
if (recordLagMs > 0 && !runsAhead) throw new Error("--record-lag applies only to runs-ahead graphs (lookup, cutoff, handoff)");
// Vercel's World is a round trip away: settle, wait for streams, and give up
// on a step later.
const remote = durabilityKind === "vercel";
const settleMs = remote ? 1500 : 60;
const streamQuietMs = remote ? 2500 : 120;
const stepTimeoutMs = remote ? 30_000 : 5000;
// A woken leased worker settles once the renewals it queued while frozen
// drain, which takes seconds on a World whose writes take near a third of
// a lease.
const wakeTimeoutMs = 3 * stepTimeoutMs;
// A deadline hand-off tears down one native runtime, writes its release,
// redelivers the message, claims the session again, and opens a fresh runtime,
// which can exceed stepTimeoutMs on a loaded runner (and can wait on up to two
// lagged non-intent records when --record-lag is set).
const deadlineTimeoutMs = 3 * stepTimeoutMs + 2 * recordLagMs;
const queued = durabilityKind === "queue";
const hooks = args.includes("--hooks") || process.env.LIBFX_TEST_HOOKS === "1";
const verbose = args.includes("--verbose");
let seed = Number(option("seed", 1));
const here = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(here, "../../../zig-out/lib/libfx.node");
const wasm = backend === "wasm" ? await readFile(resolve(here, "../../../zig-out/bin/fx-core.wasm")) : undefined;
const Workers = ["A", "B"];

// The epochs of the lines every reader shows, by the spec's ShownAt: each
// line no earlier line outranks.
const shownEpochs = (lines) => {
  let high = 0;
  const shown = [];
  for (const line of lines) {
    if (line.e < high) continue;
    high = line.e;
    shown.push(line.e);
  }
  return shown;
};
// What the driver compares: everything the code shows from outside. On the
// leased World, whether a lease stands too: a woken worker's renewal may or
// may not have landed, and only the lease tells those states apart.
const view = (state) => JSON.stringify({
  pc: state.pc, frozen: state.frozen, runs: state.runs, ids: state.ids, ui: shownEpochs(state.ui), ...(leased ? { live: state.live ?? state.lease.live } : {}),
});
const sameAct = (a, b) => a.name === b.name && a.w === b.w;

// ---------------------------------------------------------------------------
// The code under test: two agents, each in a server of its own, on one World,
// with every model request and tool call held until the driver lets it go.

const usage = { inputTokens: { total: 1 }, outputTokens: { total: 1 } };
const finish = (reason) => ({ type: "finish", finishReason: { unified: reason, raw: reason }, usage });
const modeledLines = new Set(["turn_start", "turn_resume", "tool_start", "tool_end", "text_delta", "turn_yield", "turn_end"]);
const until = async (check, ms = stepTimeoutMs) => {
  const started = Date.now();
  while (!(await check())) {
    if (Date.now() - started > ms) return false;
    await new Promise((resolveWait) => setTimeout(resolveWait, 5));
  }
  return true;
};
const sleep = (ms) => new Promise((resolveWait) => setTimeout(resolveWait, ms));
// How a reconnect from `cursor` compares with `lines`, a settled read:
// "same" when it shows exactly the lines after the cursor, "grown" when it
// shows them and then lines appended after the read's last one, and null for
// any other difference. The stream is append-only, and a worker that waits on
// nothing the driver holds can still write a line, such as the `idle` a resume
// with nothing to continue answers with, so an append is not a loss. `now`, a
// full read taken after the reconnect, must show the appended lines at the
// same cursors.
const reconnected = (lines, cursor, again, now) => {
  const expected = lines.filter((line) => line.cursor > cursor);
  if (JSON.stringify(again.slice(0, expected.length)) !== JSON.stringify(expected)) return null;
  const added = again.slice(expected.length);
  if (added.length === 0) return "same";
  let last = lines.at(-1).cursor;
  for (const line of added) {
    if (!(line.cursor > last)) return null;
    last = line.cursor;
  }
  if (JSON.stringify(now.slice(0, lines.length)) !== JSON.stringify(lines)) return null;
  const after = now.filter((line) => line.cursor > cursor);
  return JSON.stringify(after.slice(0, again.length)) === JSON.stringify(again) ? "grown" : null;
};

// The lease holders that run, one set for every server, as the agents of one
// process share libfx's: the driver, as the platform, takes a frozen
// worker's holders out of it. And the call ids whose first intent was seen,
// by either server.
const liveBuffer = sharedSetBuffer();
const announcedBuffer = sharedSetBuffer();
const liveHolders = sharedSet(liveBuffer);
const announced = sharedSet(announcedBuffer);

// The servers, kept across walks. A call to one resolves with its method's
// result; what its agent reports between calls goes to the walk now open.
let walkId = 0;
let report = null;
let callCount = 0;
const pending = new Map();
const servers = {};
for (const w of Workers) {
  const server = new Worker(new URL("./session-process.mjs", import.meta.url), {
    workerData: { w, liveBuffer, announcedBuffer, tool, toolFlags, runsAhead, durabilityKind, leaseMs, leaseLagMs, releaseLagMs, recordLagMs, streamQuietMs, backend, addon, wasm, hooks },
    // The hooks fixture turns on with the flag in its own process's argv.
    ...(hooks ? { argv: ["--hooks"] } : {}),
  });
  server.on("message", (message) => {
    if (message.type !== "result") {
      if (message.walk === walkId) report?.(w, message);
      return;
    }
    const call = pending.get(message.id);
    pending.delete(message.id);
    if (message.error) call?.reject(Object.assign(new Error(message.error.message), { code: message.error.code }));
    else call?.resolve(message.value);
  });
  server.on("error", (error) => {
    console.error(`FAIL server ${w}: ${error?.stack ?? error}`);
    process.exit(1);
  });
  servers[w] = server;
}
const call = (w, method, args = {}) => new Promise((resolveCall, rejectCall) => {
  callCount += 1;
  pending.set(callCount, { resolve: resolveCall, reject: rejectCall });
  servers[w].postMessage({ id: callCount, method, args });
});
// A call whose result the driver does not wait for.
const tell = (w, method, args) => {
  call(w, method, args).catch((error) => console.error(`server ${w}: ${error.message}`));
};

async function harness() {
  const dir = await mkdtemp(join(tmpdir(), "libfx-model-"));
  walkId += 1;
  // The last walk's agents have closed: no holder runs, and no call was seen.
  liveHolders.clear();
  announced.clear();
  // What each server's agent waits on, as the servers report it.
  const requests = [];
  const calls = [];
  const fenced = { A: 0, B: 0 };
  const holders = { A: [], B: [] };
  const claimed = { A: null, B: null };
  const frozen = { A: false, B: false };
  // Whether the host asked each worker's process to hand off.
  const asked = { A: false, B: false };
  // Each worker's held writes: its claims on the session, a call's first
  // intent, and a frozen leased worker's renewals.
  const held = { A: [], B: [] };
  // On the queue's World, the message a frozen holder's delivery held, which
  // the queue delivers again.
  const lapsed = { A: null, B: null };
  let runs = 0;
  // The execution ids the tool ran under.
  const executions = new Set();
  let modelCalls = 0;
  // Each agent's events, for a failure.
  const events = [];
  let sessionId = null;
  const remove = (list, entry) => {
    const index = list.indexOf(entry);
    if (index >= 0) list.splice(index, 1);
  };
  report = (w, message) => {
    if (message.type === "held") held[w] = message.held;
    else if (message.type === "request") requests.push({ w, id: message.id, kind: message.kind });
    else if (message.type === "request-gone") remove(requests, requests.find((entry) => entry.w === w && entry.id === message.id));
    else if (message.type === "call") {
      runs += 1;
      executions.add(message.executionId);
      calls.push({ w, id: message.id });
    } else if (message.type === "call-gone") remove(calls, calls.find((entry) => entry.w === w && entry.id === message.id));
    else if (message.type === "event") {
      if (message.event === "session.fenced") fenced[w] += 1;
      if (!/^(acp|transport)\./.test(message.event)) events.push(`${w}:${message.event}${message.error ? `:${message.error}` : ""}`);
    }
  };
  for (const w of Workers) await call(w, "open", { id: walkId, dir });
  const answer = (entry, frames) => {
    remove(requests, entry);
    tell(entry.w, "answer", { id: entry.id, frames });
  };
  const end = (entry) => {
    remove(calls, entry);
    tell(entry.w, "end", { id: entry.id });
  };
  const leaseHolder = (w) => call(w, "leaseHolder", { sessionId });
  const liveWorkers = (w) => call(w, "liveWorkers");

  const streamLines = (cursor = 0) => (sessionId ? call("A", "stream", { sessionId, cursor }) : []);

  // Where each worker is, by what it waits on. A worker whose claim is held
  // may already wait on its first model request; one whose call's intent is
  // held runs that call ahead of it.
  const position = (w, lines) => {
    if (held[w].some((entry) => entry.k === "lease" && !entry.renewal)) return "early";
    if (claimed[w] === null) return "none";
    if (fenced[w] > claimed[w].fenced) return "stopped";
    if (lines.some((line) => line.type === "turn_end" && line.epoch === claimed[w].epoch)) return "done";
    const request = requests.find((entry) => entry.w === w);
    if (request) return request.kind;
    if (calls.some((entry) => entry.w === w)) return held[w].some((entry) => entry.k === "record") ? "ahead" : "tool";
    return "busy";
  };
  const waiting = (w) => requests.some((entry) => entry.w === w) || calls.some((entry) => entry.w === w);
  const newHolders = (before) => [...liveHolders].filter((holder) => !before.has(holder));

  async function observe() {
    // Every worker now waits on the driver, but a line it wrote can still be
    // landing: read until two reads agree. A worker can also write a line
    // the driver holds nothing for, so two reads can agree just before it
    // lands; a reconnect that shows it means the stream had not settled, and
    // the stream is read until it does again, so the state comes from the
    // newer read.
    let lines = await streamLines();
    const brief = (items) => items.map((line) => `${line.type}:e${line.epoch ?? 0}@${line.cursor}`).join(" ");
    let shown = "same";
    for (let settles = 0; settles < 5; settles += 1) {
      for (let reads = 0; reads < 5; reads += 1) {
        const again = await streamLines();
        if (JSON.stringify(again) === JSON.stringify(lines)) break;
        lines = again;
      }
      if (lines.length === 0) break;
      // A reader that reconnects from any cursor sees the same lines after
      // it, and at most lines appended since.
      const cursor = lines[Math.floor(random() * lines.length)].cursor;
      const again = await streamLines(cursor);
      const grew = again.length > lines.filter((line) => line.cursor > cursor).length;
      const now = grew ? await streamLines() : lines;
      shown = reconnected(lines, cursor, again, now);
      if (shown === "grown") {
        lines = now;
        continue;
      }
      if (shown === null) {
        // Which worker wrote what, and what each still waits on, tells a
        // line written late from one a read missed.
        const latest = await streamLines();
        assert.fail([
          `reconnecting from cursor ${cursor} shows different lines`,
          `  first read: ${brief(lines)}`,
          `  reconnect:  ${brief(again)}`,
          `  read again: ${brief(latest)}`,
          `  waiting: requests ${JSON.stringify(requests.map((entry) => `${entry.w}:${entry.kind}`))}, calls ${JSON.stringify(calls.map((entry) => entry.w))}, runs ${runs}, fenced ${JSON.stringify(fenced)}`,
        ].join("\n"));
      }
      break;
    }
    // A stream that grew at every settle never gave a state to compare with
    // the model, so the walk fails rather than go on with an old read.
    if (shown === "grown") {
      assert.fail(`the UI stream grew after each of 5 settles; last read: ${brief(lines)}`);
    }
    return {
      pc: Object.fromEntries(Workers.map((w) => [w, position(w, lines)])),
      frozen: { ...frozen },
      runs,
      ids: executions.size,
      ui: lines.filter((line) => modeledLines.has(line.type)).map((line) => line.epoch ?? 0),
      ...(leased ? { live: sessionId ? await call("A", "leaseStands", { sessionId }) : false } : {}),
    };
  }

  // One step of the model, done to the code.
  async function perform({ name, w }, expectedEpoch) {
    const stopped = () => claimed[w] !== null && fenced[w] > claimed[w].fenced;
    if (name === "Start") {
      // w receives work for the session; its claim waits for the driver.
      const before = new Set(liveHolders);
      // The queue hands on the message of a worker it gave up on, frozen or
      // woken since, while that worker still holds the session.
      const head = sessionId ? await leaseHolder(w) : null;
      const handedOn = Workers.find((v) => v !== w && lapsed[v] && holders[v].includes(head));
      if (!sessionId) {
        sessionId = await call(w, "prompt", { text: `use ${tool}`, messageId: "turn-1" });
      } else if (handedOn) {
        // The queue hands the frozen holder's message to w.
        await call(w, "adopt", { message: lapsed[handedOn] });
        lapsed[handedOn] = null;
      } else {
        await call(w, "resume", { sessionId });
      }
      await until(() => held[w].length > 0);
      holders[w] = newHolders(before);
    } else if (name === "Claim") {
      // w's claim lands, and the log says whether it counted. One that did
      // goes on with the turn; a refused one leaves w to read the log again,
      // and to claim again or let the message go.
      const landed = await call(w, "claim");
      assert.ok(landed.holder, `${w} has a claim to land`);
      const before = new Set(landed.before);
      // A lease the World's in-band fence refused only because a count was
      // still settling goes out again, so the claim has settled once w holds
      // the session, holds a new write, or has let the session go.
      const holds = async () => (await leaseHolder(w)) === landed.holder;
      await until(async () => (await holds()) || held[w].length > 0 || (await liveWorkers(w)) === 0);
      if (await holds()) {
        claimed[w] = { fenced: fenced[w], epoch: expectedEpoch };
        await until(() => waiting(w) || stopped());
      } else {
        await until(async () => held[w].length > 0 || (await liveWorkers(w)) === 0);
        holders[w] = newHolders(before);
        claimed[w] = null;
      }
    } else if (name === "Model1" || name === "Model2") {
      const request = requests.find((entry) => entry.w === w);
      assert.ok(request, `${w} has a model request to answer`);
      // A response that calls the tool names a new call id, as a model's does.
      answer(request, name === "Model1"
        ? [{ type: "tool-call", toolCallId: `call-${(modelCalls += 1)}`, toolName: tool, input: { key: "alpha" } }, finish("tool-calls")]
        : [{ type: "text-delta", id: "answer", delta: "done" }, finish("stop")]);
      if (name === "Model1") {
        // For a runs-ahead tool, the model expects `ahead`, which holds only
        // once the tool's intent write reaches `holdWrites` (after any earlier
        // `earlyStart` progress write settles).
        const timeoutMs = runsAhead ? deadlineTimeoutMs : stepTimeoutMs;
        const settled = await until(
          () => (calls.some((entry) => entry.w === w) && (!runsAhead || held[w].some((entry) => entry.k === "record"))) || stopped(),
          timeoutMs,
        );
        assert.ok(
          settled,
          runsAhead
            ? `${w} did not start ${tool} with a held intent after Model1 within ${timeoutMs} ms`
            : `${w} did not start ${tool} after Model1 within ${timeoutMs} ms`,
        );
      } else {
        const settled = await until(
          async () => stopped() || (await streamLines()).some((line) => line.type === "turn_end" && line.epoch === claimed[w].epoch),
          deadlineTimeoutMs,
        );
        assert.ok(settled, `${w} did not end its turn after Model2 within ${deadlineTimeoutMs} ms`);
      }
    } else if (name === "Intent") {
      // The intent of w's call that ran ahead lands. Where w still heads the
      // chain its call goes on; where it was replaced the write is refused,
      // and w stops.
      await call(w, "releaseHeld");
      const head = await leaseHolder(w);
      if (!holders[w].includes(head)) await until(() => stopped());
    } else if (name === "ToolEnd") {
      const entry = calls.find((item) => item.w === w);
      assert.ok(entry, `${w} has a tool call to end`);
      end(entry);
      await until(() => requests.some((item) => item.w === w && item.kind === "model2") || stopped());
    } else if (name === "Freeze") {
      // The platform gives up on w: its lease no longer counts as alive. A
      // leased worker's renewals are held until its lease runs out.
      frozen[w] = true;
      await call(w, "freeze");
      for (const holder of holders[w]) liveHolders.delete(holder);
      if (leased) await sleep(leaseMs + 400);
      // On the queue's World, the queue gives up on w's delivery; once w
      // holds the lease, the message comes back for the next Start.
      if (queued && holders[w].includes(await leaseHolder(w))) {
        lapsed[w] = await call(w, "lapsed", { sessionId });
      }
    } else if (name === "Wake") {
      frozen[w] = false;
      // On the leased World its held renewals land: they keep its lease, or
      // fence it out, and a worker fenced out stops its turn. Every renewal
      // w queued while frozen was stamped then, so on a slow World each
      // lands with little time left or none, and the lease can stand and
      // lapse again until they have all landed. The next renewal lands at
      // most one write later, a write takes well under half a lease, and
      // renewals are stamped a third of a lease apart, so once the lease
      // stands with half its time left, each renewal lands before the last
      // one runs out, and the code has settled.
      if (await call(w, "wake", { leased })) {
        const head = await leaseHolder(w);
        if (claimed[w] && !holders[w].includes(head)) await until(() => stopped());
        else if (claimed[w] && !stopped()) {
          const settled = await until(async () => (await call(w, "leaseLeftMs", { sessionId })) >= leaseMs / 2, wakeTimeoutMs);
          assert.ok(settled, `${w}'s lease stood with ${leaseMs / 2} ms left within ${wakeTimeoutMs} ms of its wake`);
        }
      }
    } else if (name === "AskHandOff") {
      // The host asks w's process to stop; once w's turn has the request, it
      // stops at its next safe point.
      asked[w] = true;
      await call(w, "handOff", { sessionId });
    } else if (name === "Yield") {
      // w's tool returns, and the turn stops at the save before its next model
      // request: turn_yield, then a release that names no cut-off.
      const entry = calls.find((item) => item.w === w);
      assert.ok(entry, `${w} has a tool call to end`);
      end(entry);
      const settled = await until(async () => !(await call(w, "leaseStands", { sessionId })) &&
        (await streamLines()).some((line) => line.type === "turn_yield" && line.epoch === claimed[w].epoch), deadlineTimeoutMs);
      assert.ok(settled, `${w} did not yield and release the session within ${deadlineTimeoutMs} ms`);
      claimed[w] = null;
    } else if (name === "Deadline" && asked[w]) {
      // The hand-off's bound cuts w's turn off. An asked worker never takes
      // the session back: it lets the session go, or, replaced, stops.
      const fencedBefore = fenced[w];
      await call(w, "stopAtDeadline", { sessionId });
      const settled = await until(async () => fenced[w] > fencedBefore || !(await call(w, "leaseStands", { sessionId })), deadlineTimeoutMs);
      assert.ok(settled, `${w} did not release the session after hand-off Deadline within ${deadlineTimeoutMs} ms`);
      if (fenced[w] === fencedBefore) claimed[w] = null;
    } else if (name === "Deadline") {
      // w's timer fires: it stops, and the same message comes back to it.
      const before = new Set(liveHolders);
      const fencedBefore = fenced[w];
      await call(w, "stopAtDeadline", { sessionId });
      const reclaimed = () => [...liveHolders].some((holder) => !before.has(holder));
      // The same message comes back to w, and its claim lands at once. Past
      // the bound, the step is not run again: a model request ends the turn.
      // A turn that ends lets the session go at once, so its claim is noted
      // when seen, and its end at the new epoch shows it too.
      const ended = async () => (await streamLines()).some((line) => line.type === "turn_end" && line.epoch === expectedEpoch);
      let took = false;
      let releasedLease = false;
      const settled = await until(async () => {
        if (held[w].length > 0) {
          if (held[w].some((entry) => entry.k === "lease" && !entry.renewal)) releasedLease = true;
          await call(w, "releaseHeld", { settle: false });
        }
        if (reclaimed()) took = true;
        if (held[w].length > 0) return false;
        if (took && waiting(w)) return true;
        if (fenced[w] > fencedBefore) return true;
        if ((took || releasedLease) && (await ended())) return (took = true);
        return false;
      }, deadlineTimeoutMs);
      assert.ok(settled, `${w} did not settle after Deadline within ${deadlineTimeoutMs} ms`);
      if (took) {
        claimed[w] = { fenced: fenced[w], epoch: expectedEpoch };
        holders[w] = [...liveHolders].filter((holder) => !before.has(holder));
      }
    }
    // Let background writes land before the code is read back.
    await sleep(settleMs);
  }

  async function close() {
    await Promise.all(Workers.map((w) => call(w, "close").catch(() => {})));
    report = null;
    await rm(dir, { recursive: true, force: true });
  }

  // What the stream holds and what each worker waits on, for a failure.
  async function describe() {
    const lines = await streamLines();
    return [
      `  stream: ${lines.map((line) => `${line.type}:e${line.epoch ?? 0}${line.toolCallId ? `:${line.toolCallId}` : ""}`).join(" ")}`,
      ...lines.filter((line) => line.type === "turn_end").map((line) => `  ${JSON.stringify(line).slice(0, 400)}`),
      `  waiting: requests ${JSON.stringify(requests.map((entry) => `${entry.w}:${entry.kind}`))}, calls ${JSON.stringify(calls.map((entry) => entry.w))}, held ${JSON.stringify(Object.fromEntries(Workers.map((w) => [w, held[w].map((entry) => entry.k)])))}, fenced ${JSON.stringify(fenced)}`,
      `  events: ${events.slice(-30).join(" ")}`,
    ].join("\n");
  }

  return { perform, observe, close, describe };
}

// ---------------------------------------------------------------------------
// Walks.

const random = () => {
  seed = (seed * 1103515245 + 12345) % 2147483648;
  return seed / 2147483648;
};

const graph = await loadGraph(resolve(here, "../sdk/graphs", `${graphName}.dot`));
const covered = new Set();
const totalEdges = [...graph.next.values()].reduce((sum, targets) => sum + targets.size, 0);
let steps = 0;

const successors = (id) => [...(graph.next.get(id) ?? [])].filter((to) => to !== id);
const actOf = (id) => graph.states.get(id).act;

// How many steps each state of the handoff graph is from a Yield, counted
// back from every state a Yield reaches.
const stepsToYield = new Map();
if (graphName === "handoff") {
  const before = new Map();
  for (const [from, targets] of graph.next) {
    for (const to of targets) {
      if (to === from) continue;
      if (!before.has(to)) before.set(to, []);
      before.get(to).push(from);
    }
  }
  let ring = [...graph.states.keys()].filter((id) => graph.states.get(id).act?.name === "Yield");
  for (const id of ring) stepsToYield.set(id, 0);
  while (ring.length > 0) {
    const next = [];
    for (const id of ring) {
      for (const from of before.get(id) ?? []) {
        if (stepsToYield.has(from)) continue;
        stepsToYield.set(from, stepsToYield.get(id) + 1);
        next.push(from);
      }
    }
    ring = next;
  }
}
let yields = 0;

for (let walk = 1; walk <= walks; walk += 1) {
  const code = await harness();
  const path = [];
  // Every model state the code could be in, given all it has shown so far.
  let current = new Set([graph.init]);
  try {
    for (;;) {
      // The steps the driver can take. Announce follows at once in the code
      // whenever a worker claims, so the two are one step here.
      const options = [];
      for (const from of current) {
        for (const to of successors(from)) {
          const act = actOf(to);
          if (act.name === "Announce") continue;
          // local() hands a message that comes back at the deadline to the
          // same worker, so a Deadline that only releases the session is a
          // path the code cannot take. An asked worker is the exception: it
          // sends the message back and lets the session go.
          if (act.name === "Deadline" && graph.states.get(to).pc[act.w] === "none" && !graph.states.get(to).asked?.[act.w]) continue;
          let option = options.find((item) => sameAct(item.act, act));
          if (!option) options.push(option = { act, fresh: false, toYield: Infinity });
          if (!covered.has(`${from}>${to}`)) option.fresh = true;
          option.toYield = Math.min(option.toYield, stepsToYield.get(to) ?? Infinity);
        }
      }
      if (options.length === 0) break;
      const fresh = options.filter((option) => option.fresh);
      let pool = fresh.length > 0 ? fresh : options;
      if (stepsToYield.size > 0 && random() < 0.5) {
        const nearest = Math.min(...options.map((option) => option.toYield));
        if (nearest < Infinity) pool = options.filter((option) => option.toYield === nearest);
      }
      const { act } = pool[Math.floor(random() * pool.length)];
      const expectedEpoch = act.name === "Claim" || act.name === "Deadline"
        ? Math.max(...[...current].flatMap((from) => successors(from).filter((to) => sameAct(actOf(to), act)).map((to) => graph.states.get(to).epoch[act.w])))
        : undefined;
      if (verbose) console.log(`walk ${walk}: ${act.name}(${act.w})`);
      await code.perform(act, expectedEpoch);
      path.push(`${act.name}(${act.w})`);
      steps += 1;
      if (act.name === "Yield") yields += 1;
      // The states the step can reach, and the edges to each.
      const allowed = new Set();
      const reached = new Map();
      for (const from of current) {
        for (const to of successors(from).filter((id) => sameAct(actOf(id), act))) {
          const ends = graph.states.get(to).pc[act.w] === "announce"
            ? successors(to).filter((id) => sameAct(actOf(id), { name: "Announce", w: act.w })).map((id) => [to, id])
            : [[null, to]];
          for (const [middle, end] of ends) {
            const shown = view(graph.states.get(end));
            allowed.add(shown);
            if (!reached.has(shown)) reached.set(shown, []);
            reached.get(shown).push({ from, middle, end });
          }
        }
      }
      // A step's UI line is written after the step's other effects, and lines
      // are only ever appended: a view that matches no state yet is looked at
      // again for a while, and one that never does fails.
      let seen = JSON.stringify(await code.observe());
      for (let look = 0; !reached.has(seen) && look < 10; look += 1) {
        await sleep(100);
        seen = JSON.stringify(await code.observe());
      }
      if (verbose) console.log(`  shows ${seen}`);
      const next = new Set();
      for (const { from, middle, end } of reached.get(seen) ?? []) {
        next.add(end);
        covered.add(`${from}>${middle ?? end}`);
        if (middle) covered.add(`${middle}>${end}`);
      }
      if (next.size === 0) {
        console.error(`FAIL walk ${walk} after ${path.join(" ")}`);
        console.error(`  the code shows   ${seen}`);
        for (const view of allowed) console.error(`  the model allows ${view}`);
        console.error(await code.describe());
        process.exitCode = 1;
        break;
      }
      current = next;
    }
  } catch (error) {
    console.error(`FAIL walk ${walk} after ${path.join(" ")}: ${error.message}`);
    const details = await code.describe().catch(() => "");
    if (details) console.error(details);
    process.exitCode = 1;
  } finally {
    await code.close();
  }
  if (process.exitCode) break;
  if (walk % 25 === 0 || walk === walks) console.log(`${walk} walks, ${steps} steps, ${covered.size} of ${totalEdges} edges`);
}
// With --hooks, every server's observer must have seen events and no error,
// as sdk/tests/hooks-fixture.mjs checks at the exit of one process.
if (hooks && !process.exitCode) {
  const seen = await Promise.all(Workers.map((w) => call(w, "hooksSeen")));
  const errors = seen.flatMap((counts) => counts.errors);
  if (errors.length > 0 || seen.every((counts) => counts.events === 0)) {
    console.error(`FAIL hooks: ${errors.length > 0 ? errors.join("\n") : "hooks-enabled conformance run observed no events"}`);
    process.exitCode = 1;
  }
}
if (!process.exitCode) console.log(`ok ${graphName}: ${walks} walks, ${steps} steps matched the model; ${covered.size} of ${totalEdges} edges covered (${backend})${stepsToYield.size > 0 ? `; ${yields} yields` : ""}`);
// An agent a failed walk left mid-turn keeps timers alive; nothing more runs.
process.exit(process.exitCode ?? 0);
