#!/usr/bin/env node
// A cancel ends a model request on WebAssembly as it does on the native host
// (`src/napi_fetch_state.zig` `decide`, cancel after a failure or a finished
// response): once the engine's cancel aborts the host effects, the stream's
// status and every read give the cancel (-2), so the core ends the turn
// cancelled. Bytes the core did not read yet, a read that landed after the
// core stopped waiting, and a failure the host recorded are all dropped. Each
// case also runs without the cancel, where the core reads them as before.
// Once the core closes a stream, the host cancels its response body, as the
// native host does (`sdk/node.js` `pumpFetch`): a body the core stopped
// reading, and a response that a fetch which ignores the signal gives after
// the close.
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import { instantiate } from "../wasm-runtime.js";

const sleb = (value) => {
  const out = [];
  for (;;) {
    const byte = value & 0x7f;
    value >>= 7;
    if ((value === 0 && (byte & 0x40) === 0) || (value === -1 && (byte & 0x40) !== 0)) {
      out.push(byte);
      return out;
    }
    out.push(byte | 0x80);
  }
};
const uleb = (value) => {
  const out = [];
  do {
    let byte = value & 0x7f;
    value >>>= 7;
    if (value !== 0) byte |= 0x80;
    out.push(byte);
  } while (value !== 0);
  return out;
};
const name = (text) => {
  const bytes = [...new TextEncoder().encode(text)];
  return [...uleb(bytes.length), ...bytes];
};
const section = (id, body) => [id, ...uleb(body.length), ...body];
const vector = (items) => [...uleb(items.length), ...items.flat()];
const i32Type = 0x7f;
const i32Params = (count) => Array(count).fill(i32Type);
const i32 = (value) => [0x41, ...sleb(value)];
const storeI32 = (address, value) => [...i32(address), ...i32(value), 0x36, 0x02, 0x00];
const loadI32 = (address) => [...i32(address), 0x28, 0x02, 0x00];
const funcType = ([params, results]) => [0x60, ...vector(params), ...vector(results)];

const text = {
  method: { at: 16, value: "GET" },
  url: { at: 32, value: "https://example.invalid/stream" },
};
const span = (key) => [...i32(text[key].at), ...i32(new TextEncoder().encode(text[key].value).length)];
const statusOut = 256;
const readBuffer = 512;
const readCap = 2;
const results = 2048;
const handleSlot = 2200;
const stdinIovec = 2300;
const stdinByte = 2400;
const firstIovec = 2310;
const secondIovec = 2330;
const written = 2320;

// The imports, in function index order, with their parameter types and,
// when it is not one i32, their result types.
const imports = [
  ["wasi_snapshot_preview1", "fd_read", i32Params(4)],
  ["wasi_snapshot_preview1", "fd_write", i32Params(4)],
  ["fx", "fx_http_stream_open", i32Params(8)],
  ["fx", "fx_http_stream_status", i32Params(2)],
  ["fx", "fx_http_stream_next", i32Params(3)],
  ["fx", "fx_http_stream_close", i32Params(1), []],
];
const typeOf = ([, , params, results = [i32Type]]) => JSON.stringify([params, results]);
const call = (importName) => [0x10, imports.findIndex(([, entry]) => entry === importName)];
const resultAt = (index, code) => [...i32(results + index * 4), ...code, 0x36, 0x02, 0x00];
const waitForHost = [...i32(0), ...i32(stdinIovec), ...i32(1), ...i32(written), ...call("fd_read"), 0x1a];
const status = [...loadI32(handleSlot), ...i32(statusOut), ...call("fx_http_stream_status")];
const next = [...loadI32(handleSlot), ...i32(readBuffer), ...i32(readCap), ...call("fx_http_stream_next")];
const report = (iovec) => [...i32(1), ...i32(iovec), ...i32(1), ...i32(written), ...call("fd_write"), 0x1a];

// `_start` opens one stream, waits for the host, reads its status and up to
// two bytes, and reports both. Then it waits for the host again, reads the
// status and two bytes once more, reports all four results as
// little-endian i32s, and closes the stream.
function streamModule() {
  const body = [
    0x00,
    ...storeI32(stdinIovec, stdinByte), ...storeI32(stdinIovec + 4, 1),
    ...storeI32(firstIovec, results), ...storeI32(firstIovec + 4, 8),
    ...storeI32(secondIovec, results), ...storeI32(secondIovec + 4, 16),
    ...i32(handleSlot), ...span("method"), ...span("url"), ...i32(0), ...i32(0), ...i32(0), ...i32(0), ...call("fx_http_stream_open"), 0x36, 0x02, 0x00,
    ...waitForHost,
    ...resultAt(0, status),
    ...resultAt(1, next),
    ...report(firstIovec),
    ...waitForHost,
    ...resultAt(2, status),
    ...resultAt(3, next),
    ...report(secondIovec),
    ...loadI32(handleSlot), ...call("fx_http_stream_close"),
    0x0b,
  ];
  const types = [...new Set(imports.map(typeOf))];
  const startType = types.length;
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([...types.map((key) => funcType(JSON.parse(key))), funcType([[], []])])),
    ...section(2, vector(imports.map((entry) => [...name(entry[0]), ...name(entry[1]), 0x00, types.indexOf(typeOf(entry))]))),
    ...section(3, vector([[startType]])),
    ...section(5, vector([[0x00, 1]])),
    ...section(7, vector([[...name("memory"), 0x02, 0x00], [...name("_start"), 0x00, imports.length]])),
    ...section(10, vector([[...uleb(body.length), ...body]])),
    ...section(11, vector(Object.values(text).map(({ at, value }) => {
      const bytes = [...new TextEncoder().encode(value)];
      return [0x00, ...i32(at), 0x0b, ...uleb(bytes.length), ...bytes];
    }))),
  ]);
}

const encoder = new TextEncoder();
const streamResponse = (start) => new Response(new ReadableStream({ start }), { status: 200 });

// A response whose one read answers only when the host calls
// `stream.deliver()`. The runtime keeps a read's result in the callback it
// passes to `then`, so `stream.landed` settles right after the runtime holds
// the result and before the core asks for it.
function lateReadResponse(stream) {
  let deliver;
  const result = new Promise((resolve) => { deliver = resolve; });
  let landed;
  stream.landed = new Promise((resolve) => { landed = resolve; });
  stream.deliver = () => deliver({ done: false, value: encoder.encode("LATE") });
  const reader = {
    read: () => ({
      then: (onResult, onError) => result.then((value) => {
        onResult(value);
        landed();
      }, onError),
    }),
    cancel: async () => {},
    releaseLock() {},
  };
  return { status: 200, headers: new Headers(), body: { getReader: () => reader } };
}

// A response whose body settles `stream.released` when the host cancels it.
function releasedResponse(stream, start) {
  stream.released = new Promise((resolve) => { stream.release = resolve; });
  return new Response(new ReadableStream({ start, cancel: () => stream.release() }), { status: 200 });
}

// Each case gives the host's answer and, between the module's two rounds,
// what the host does before the cancel. `first` is the first round's status
// and read, and `uncancelled` the second round's without the cancel.
// `afterExit` is what the host must do once the module closed the stream.
const cases = [
  {
    name: "bytes the core did not read",
    respond: () => streamResponse((controller) => controller.enqueue(encoder.encode("PART"))),
    first: [1, 2],
    uncancelled: [1, 2],
  },
  {
    name: "a read that landed after the core stopped waiting",
    respond: (stream) => lateReadResponse(stream),
    first: [1, -3],
    beforeCancel: async (stream) => {
      stream.deliver();
      await stream.landed;
    },
    uncancelled: [1, 2],
  },
  {
    name: "a response that failed before any status",
    respond: () => Promise.reject(new TypeError("network down")),
    first: [-1, 0],
    uncancelled: [-1, 0],
  },
  {
    name: "a read that failed after the status",
    respond: () => streamResponse((controller) => controller.error(new TypeError("connection reset"))),
    first: [1, -1],
    uncancelled: [1, -1],
  },
  {
    name: "a body the core stopped reading",
    respond: (stream) => releasedResponse(stream, (controller) => controller.enqueue(encoder.encode("PART"))),
    first: [1, 2],
    uncancelled: [1, 2],
    afterExit: (stream) => stream.released,
  },
  {
    name: "a response that arrived after the core closed the stream",
    respond: (stream) => new Promise((resolve) => {
      stream.arrive = () => resolve(releasedResponse(stream, (controller) => controller.enqueue(encoder.encode("LATE"))));
    }),
    first: [0, 0],
    uncancelled: [0, 0],
    afterExit: (stream) => {
      stream.arrive();
      return stream.released;
    },
  },
];

async function within(promise, label) {
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`timed out: ${label}`)), 5000);
  });
  try {
    return await Promise.race([promise, deadline]);
  } finally {
    clearTimeout(timer);
  }
}

async function run(testCase, cancel) {
  const stream = {};
  let resolveFirst;
  let resolveSecond;
  const first = new Promise((resolve) => { resolveFirst = resolve; });
  const second = new Promise((resolve) => { resolveSecond = resolve; });
  const runtime = await instantiate({
    wasm: streamModule(),
    env: {},
    fetch: () => testCase.respond(stream),
    stdout(chunk) {
      const view = new DataView(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      const values = Array.from({ length: chunk.byteLength / 4 }, (_, index) => view.getInt32(index * 4, true));
      if (values.length === 2) {
        resolveFirst(values);
        Promise.resolve(testCase.beforeCancel?.(stream)).then(() => {
          if (cancel) runtime.abortHostEffects();
          runtime.write("x");
        });
      } else {
        resolveSecond(values.slice(2));
      }
    },
  });
  runtime.write("x");
  const rounds = await within(Promise.all([first, second]), `${testCase.name}: the module reports both rounds`);
  assert.equal(await within(runtime.exited, `${testCase.name}: the module exits`), 0, `${testCase.name}: the module exits 0`);
  if (testCase.afterExit) {
    await within(testCase.afterExit(stream), `${testCase.name}: the host cancels the body once the core closed the stream`);
  }
  return rounds;
}

for (const testCase of cases) {
  const [first, uncancelled] = await run(testCase, false);
  assert.deepEqual(first, testCase.first, `${testCase.name}: the first round's status and read`);
  assert.deepEqual(uncancelled, testCase.uncancelled, `${testCase.name}: without a cancel the core still reads it`);

  const [firstAgain, cancelled] = await run(testCase, true);
  assert.deepEqual(firstAgain, testCase.first, `${testCase.name}: the first round's status and read`);
  assert.deepEqual(cancelled, [-2, -2], `${testCase.name}: after the cancel the status and the read give the cancel`);
}

console.log(`wasm stream cancel passed: after a cancel the status and every read give the cancel, and a closed stream's body is cancelled, for ${cases.map(({ name }) => name).join(", ")}`);

const runtimeUrl = pathToFileURL(new URL("../wasm-runtime.js", import.meta.url).pathname).href;
const storeI64 = (address, value) => [
  ...storeI32(address, Number(value & 0xffffffffn)),
  ...storeI32(address + 4, Number((value >> 32n) & 0xffffffffn)),
];
const localGet = (index) => [0x20, ...uleb(index)];
const localSet = (index) => [0x21, ...uleb(index)];

function buildModule({ moduleImports, locals = [], body, data = [] }) {
  const types = [...new Set(moduleImports.map(typeOf))];
  const startType = types.length;
  const encodedBody = [
    ...uleb(locals.length ? 1 : 0),
    ...(locals.length ? [...uleb(locals.length), i32Type] : []),
    ...body,
    0x0b,
  ];
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([...types.map((key) => funcType(JSON.parse(key))), funcType([[], []])])),
    ...section(2, vector(moduleImports.map((entry) => [...name(entry[0]), ...name(entry[1]), 0x00, types.indexOf(typeOf(entry))]))),
    ...section(3, vector([[startType]])),
    ...section(5, vector([[0x00, 1]])),
    ...section(7, vector([[...name("memory"), 0x02, 0x00], [...name("_start"), 0x00, moduleImports.length]])),
    ...section(10, vector([[...uleb(encodedBody.length), ...encodedBody]])),
    ...section(11, vector(data.map(({ at, value }) => {
      const encoded = [...encoder.encode(value)];
      return [0x00, ...i32(at), 0x0b, ...uleb(encoded.length), ...encoded];
    }))),
  ]);
}

function pollModule({ subs, repeat = 1, waitStdin = false, reportTicks = false }) {
  const moduleImports = [
    ["wasi_snapshot_preview1", "fd_read", i32Params(4)],
    ["wasi_snapshot_preview1", "fd_write", i32Params(4)],
    ["wasi_snapshot_preview1", "poll_oneoff", i32Params(4)],
  ];
  const emit = (index) => [0x10, index];
  const subBase = 512;
  const eventBase = 1024;
  const neventsPtr = 1088;
  const outPtr = 1152;
  const iovecPtr = 1200;
  const scratch = 1216;
  const inIovec = 1232;
  const inByte = 1240;
  const writeBytes = (ptr, len) => [
    ...storeI32(iovecPtr, ptr), ...storeI32(iovecPtr + 4, len),
    ...i32(1), ...i32(iovecPtr), ...i32(1), ...i32(scratch), ...emit(1), 0x1a,
  ];
  const setupSubs = subs.flatMap((sub, index) => {
    const base = subBase + index * 48;
    return [
      ...storeI32(base, sub.userdata ?? index + 1),
      ...storeI32(base + 8, sub.type),
      ...(sub.type === 0 ? storeI64(base + 24, sub.timeoutNs ?? 0n) : []),
    ];
  });
  const body = [
    ...storeI32(inIovec, inByte), ...storeI32(inIovec + 4, 1),
    ...setupSubs,
    ...(waitStdin ? [...i32(0), ...i32(inIovec), ...i32(1), ...i32(scratch), ...emit(0), 0x1a] : []),
    ...(reportTicks ? [...storeI32(outPtr, 0x52), ...writeBytes(outPtr, 1)] : []),
    ...i32(repeat), ...localSet(0),
    0x03, 0x40, // loop
    ...i32(subBase), ...i32(eventBase), ...i32(subs.length), ...i32(neventsPtr), ...emit(2),
    ...localSet(1),
    ...(reportTicks ? [...storeI32(outPtr, 0x54), ...writeBytes(outPtr, 1)] : []),
    ...localGet(0), ...i32(1), 0x6b, ...localSet(0),
    ...localGet(0), 0x0d, 0x00, // br_if 0
    0x0b, // end loop
    ...i32(outPtr), ...localGet(1), 0x36, 0x02, 0x00,
    ...i32(outPtr + 4), ...loadI32(neventsPtr), 0x36, 0x02, 0x00,
    ...i32(outPtr + 8), ...i32(eventBase + 10), 0x2d, 0x00, 0x00, 0x36, 0x02, 0x00,
    ...i32(outPtr + 12), ...loadI32(eventBase), 0x36, 0x02, 0x00,
    ...writeBytes(outPtr, 16),
  ];
  return buildModule({ moduleImports, locals: [i32Type, i32Type], body });
}

function httpModule(cap) {
  const moduleImports = [
    ["wasi_snapshot_preview1", "fd_write", i32Params(4)],
    ["fx", "fx_http_request", i32Params(11)],
  ];
  const method = { at: 16, value: "GET" };
  const url = { at: 32, value: "https://example.invalid/item" };
  const statusPtr = 128;
  const outPtr = 256;
  const bodyPtr = 264;
  const iovecPtr = 160;
  const scratch = 176;
  const body = [
    ...i32(method.at), ...i32(method.value.length),
    ...i32(url.at), ...i32(url.value.length),
    ...i32(0), ...i32(0), ...i32(0), ...i32(0),
    ...i32(statusPtr), ...i32(bodyPtr), ...i32(cap),
    0x10, 1,
    ...localSet(0),
    ...i32(outPtr), ...localGet(0), 0x36, 0x02, 0x00,
    ...i32(outPtr + 4), ...i32(statusPtr), 0x2f, 0x01, 0x00, 0x36, 0x02, 0x00,
    ...storeI32(iovecPtr, outPtr),
    ...i32(iovecPtr + 4),
    ...localGet(0), ...i32(0), ...localGet(0), ...i32(0), 0x4a, 0x1b,
    ...i32(8), 0x6a, 0x36, 0x02, 0x00,
    ...i32(1), ...i32(iovecPtr), ...i32(1), ...i32(scratch), 0x10, 0, 0x1a,
  ];
  return buildModule({ moduleImports, locals: [i32Type], body, data: [method, url] });
}

function runChild(wasm, body, timeout = 3000) {
  const script = `
    import { instantiate } from ${JSON.stringify(runtimeUrl)};
    const wasm = Buffer.from(process.argv[1], "base64");
    ${body}
  `;
  const start = performance.now();
  const result = spawnSync(
    process.execPath,
    ["--experimental-wasm-jspi", "--input-type=module", "-e", script, Buffer.from(wasm).toString("base64")],
    { encoding: "utf8", timeout },
  );
  return { ...result, elapsed: performance.now() - start };
}

function concat(chunks) {
  const total = chunks.reduce((sum, chunk) => sum + chunk.length, 0);
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.length;
  }
  return merged;
}

async function runPoll(wasm, onStart) {
  const chunks = [];
  const runtime = await instantiate({
    wasm,
    env: {},
    fetch: () => new Response(),
    stdout(chunk) { chunks.push(chunk.slice()); },
  });
  const start = performance.now();
  onStart?.(runtime);
  const code = await within(runtime.exited, "poll module exits");
  const elapsed = performance.now() - start;
  const output = concat(chunks);
  const view = new DataView(output.buffer, output.byteOffset, output.byteLength);
  return {
    code,
    elapsed,
    output,
    errno: view.getInt32(0, true),
    nevents: view.getInt32(4, true),
    type: view.getInt32(8, true),
    userdata: view.getInt32(12, true),
  };
}

// 1. poll_oneoff clock-only after closeStdin(): actually sleeps (does not spin)
// and a spawned Node process awaiting rt.exited exits 0 (not 13).
{
  const wasm = pollModule({ subs: [{ type: 0, userdata: 7, timeoutNs: 25_000_000n }], repeat: 4, waitStdin: true });
  const res = await runPoll(wasm, (rt) => rt.closeStdin());
  assert.equal(res.code, 0);
  assert.equal(res.errno, 0);
  assert.ok(res.elapsed >= 70, `clock-only poll after closeStdin should sleep, elapsed=${res.elapsed.toFixed(1)}ms`);

  const child = runChild(wasm, `
    const rt = await instantiate({ wasm, env: {}, fetch: () => new Response() });
    rt.closeStdin();
    process.exitCode = await rt.exited;
  `);
  assert.equal(child.signal, null, `child killed by signal: ${child.signal} stderr=${child.stderr}`);
  assert.equal(child.status, 0, `child awaiting rt.exited after closeStdin must exit 0, got ${child.status}: ${child.stderr}`);
  assert.ok(child.elapsed >= 70, `child clock-only poll should sleep, elapsed=${child.elapsed.toFixed(1)}ms`);
}

// 2. poll_oneoff clock-only after abort(): does not spin microtasks, and unrefs
// timers both when started after abort() and when started between closeStdin() and abort().
{
  const spinWasm = pollModule({ subs: [{ type: 0, timeoutNs: 200_000_000n }], repeat: 50, waitStdin: true, reportTicks: true });
  let ticks = 0;
  const rt = await instantiate({
    wasm: spinWasm,
    env: {},
    fetch: () => new Response(),
    stdout(chunk) {
      for (const byte of chunk) if (byte === 0x54) ticks += 1;
    },
  });
  rt.abort();
  await rt.exited;
  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.equal(ticks, 0, `clock-only poll after abort must not spin microtasks, got ${ticks} ticks`);

  const longWasm = pollModule({ subs: [{ type: 0, timeoutNs: 60_000_000_000n }], repeat: 10, waitStdin: true, reportTicks: true });
  const afterAbort = runChild(longWasm, `
    let ready;
    const seen = new Promise((r) => { ready = r; });
    const rt = await instantiate({
      wasm,
      env: {},
      fetch: () => new Response(),
      stdout(chunk) {
        if (chunk.includes(0x52)) ready();
        if (chunk.includes(0x54)) process.stdout.write("TICK");
      },
    });
    rt.abort();
    await seen;
    await new Promise((r) => setTimeout(r, 20));
    await rt.exited;
  `, 2000);
  assert.equal(afterAbort.signal, null, `after-abort child hung: ${afterAbort.stderr}`);
  assert.equal(afterAbort.status, 0, `after-abort child exit=${afterAbort.status}: ${afterAbort.stderr}`);
  assert.equal(afterAbort.stdout, "", `after-abort child should not spin: ${afterAbort.stdout}`);

  const betweenCloseAndAbort = runChild(longWasm, `
    let ready;
    const seen = new Promise((r) => { ready = r; });
    const rt = await instantiate({
      wasm,
      env: {},
      fetch: () => new Response(),
      stdout(chunk) { if (chunk.includes(0x52)) ready(); },
    });
    rt.closeStdin();
    await seen;
    await new Promise((r) => setTimeout(r, 20));
    rt.abort();
    await rt.exited;
  `, 2000);
  assert.equal(betweenCloseAndAbort.signal, null, `timer started before abort kept Node alive: ${betweenCloseAndAbort.stderr}`);
  assert.equal(betweenCloseAndAbort.status, 0, `between-close-and-abort child exit=${betweenCloseAndAbort.status}: ${betweenCloseAndAbort.stderr}`);
}

// 3. poll_oneoff [fd_read, clock(300ms)] after closeStdin(): returns immediately (EOF).
{
  const wasm = pollModule({
    subs: [
      { type: 1, userdata: 11 },
      { type: 0, userdata: 22, timeoutNs: 300_000_000n },
    ],
    waitStdin: true,
  });
  const res = await runPoll(wasm, (rt) => rt.closeStdin());
  assert.equal(res.code, 0);
  assert.equal(res.errno, 0);
  assert.equal(res.nevents, 1);
  assert.equal(res.type, 1);
  assert.equal(res.userdata, 11);
  assert.ok(res.elapsed < 150, `fd_read + clock after closeStdin must return immediately, elapsed=${res.elapsed.toFixed(1)}ms`);
}

// 4. poll_oneoff clock-only with open stdin: still wakes early when stdin arrives.
{
  const wasm = pollModule({ subs: [{ type: 0, userdata: 33, timeoutNs: 500_000_000n }], reportTicks: true });
  let ready;
  const seen = new Promise((resolve) => { ready = resolve; });
  const rt = await instantiate({
    wasm,
    env: {},
    fetch: () => new Response(),
    stdout(chunk) { if (chunk.includes(0x52)) ready(); },
  });
  await seen;
  const start = performance.now();
  setTimeout(() => rt.write("x"), 20);
  assert.equal(await within(rt.exited, "open-stdin clock wakes early"), 0);
  const elapsed = performance.now() - start;
  assert.ok(elapsed < 200, `clock-only poll with open stdin should wake on stdin, elapsed=${elapsed.toFixed(1)}ms`);
}

// 5. poll_oneoff fd_read-only (timeout === null) after closeStdin(): returns immediately (EOF).
{
  const wasm = pollModule({ subs: [{ type: 1, userdata: 44 }], waitStdin: true });
  const res = await runPoll(wasm, (rt) => rt.closeStdin());
  assert.equal(res.code, 0);
  assert.equal(res.errno, 0);
  assert.equal(res.nevents, 1);
  assert.equal(res.type, 1);
  assert.equal(res.userdata, 44);
  assert.ok(res.elapsed < 150, `fd_read-only after closeStdin must return immediately, elapsed=${res.elapsed.toFixed(1)}ms`);
}

async function runHttp(cap, fetchFn) {
  const chunks = [];
  const runtime = await instantiate({
    wasm: httpModule(cap),
    env: {},
    fetch: (url, init) => fetchFn(url, init),
    stdout(chunk) { chunks.push(chunk.slice()); },
  });
  const code = await within(runtime.exited, "http module exits");
  assert.equal(code, 0);
  const output = concat(chunks);
  const view = new DataView(output.buffer, output.byteOffset, output.byteLength);
  return {
    result: view.getInt32(0, true),
    status: view.getInt32(4, true),
    body: output.slice(8),
  };
}

function scriptedResponse(status, chunks) {
  const state = { reads: 0, cancelled: false };
  let index = 0;
  const reader = {
    async read() {
      state.reads += 1;
      if (index >= chunks.length) return { done: true, value: undefined };
      return { done: false, value: chunks[index++] };
    },
    async cancel() {
      state.cancelled = true;
    },
  };
  return {
    response: {
      status,
      headers: new Headers(),
      body: { getReader: () => reader },
      async arrayBuffer() {
        const parts = [];
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          if (value?.length) parts.push(value);
        }
        return concat(parts).buffer;
      },
    },
    state,
  };
}

// 6. fx_http_request oversized 200 and 307 streams cancel reader immediately.
for (const status of [200, 307]) {
  const many = Array.from({ length: 50 }, () => encoder.encode("ABCD"));
  const { response, state } = scriptedResponse(status, many);
  const res = await runHttp(6, () => response);
  assert.equal(res.result, -2, `oversized ${status} should return -2`);
  assert.equal(res.status, status, `oversized ${status} should write statusOut`);
  assert.equal(state.cancelled, true, `oversized ${status} should cancel reader`);
  assert.equal(state.reads, 2, `oversized ${status} should stop pulling after exceeding cap, reads=${state.reads}`);
}

// 7. fx_http_request small explicit 302/307 <= responseCap forwards status and bytes.
for (const [status, payload] of [[302, "moved"], [307, "temp redirect"]]) {
  const res = await runHttp(64, () => new Response(payload, { status }));
  assert.equal(res.status, status);
  assert.equal(res.result, payload.length);
  assert.equal(new TextDecoder().decode(res.body), payload);
}

// 8. fx_http_request mock response without body.getReader uses arrayBuffer() fallback.
{
  const data = encoder.encode("fallback");
  const ok = await runHttp(16, () => ({
    status: 200,
    headers: new Headers(),
    async arrayBuffer() { return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength); },
  }));
  assert.deepEqual({ result: ok.result, status: ok.status, body: new TextDecoder().decode(ok.body) }, { result: 8, status: 200, body: "fallback" });

  const over = await runHttp(4, () => ({
    status: 201,
    headers: new Headers(),
    async arrayBuffer() { return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength); },
  }));
  assert.equal(over.result, -2);
  assert.equal(over.status, 201);
}

// 9. fx_http_request abort during pending reader.read() on stream ignoring signal.
{
  let cancelled = false;
  let readStarted;
  const reading = new Promise((resolve) => { readStarted = resolve; });
  const reader = {
    read() {
      readStarted();
      return new Promise(() => {});
    },
    async cancel() {
      cancelled = true;
    },
  };
  let resolveOutput;
  const outputPromise = new Promise((resolve) => { resolveOutput = resolve; });
  const runtime = await instantiate({
    wasm: httpModule(32),
    env: {},
    fetch: () => ({ status: 200, headers: new Headers(), body: { getReader: () => reader } }),
    stdout(chunk) {
      const view = new DataView(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      resolveOutput(view.getInt32(0, true));
    },
  });
  await within(reading, "reader.read started");
  runtime.abort();
  assert.equal(cancelled, true, "abort during pending reader.read must cancel reader");
  assert.equal(await within(outputPromise, "http_request returns -1 on abort"), -1);
}

// 10. fx_http_request responseCap === 0, empty chunks, and 20 fixed-seed random trials.
{
  const empty = await runHttp(0, () => scriptedResponse(204, []).response);
  assert.equal(empty.result, 0);
  assert.equal(empty.status, 204);

  const zeros = await runHttp(0, () => scriptedResponse(200, [new Uint8Array(0), new Uint8Array(0)]).response);
  assert.equal(zeros.result, 0);
  assert.equal(zeros.status, 200);

  const zeroOver = scriptedResponse(200, [new Uint8Array(0), new Uint8Array([99])]);
  const zeroOverRes = await runHttp(0, () => zeroOver.response);
  assert.equal(zeroOverRes.result, -2);
  assert.equal(zeroOverRes.status, 200);
  assert.equal(zeroOver.state.cancelled, true);

  let seed = 0x5f3759df;
  const nextRand = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  for (let trial = 0; trial < 20; trial++) {
    const cap = nextRand() % 40;
    const chunkCount = nextRand() % 12;
    const chunks = [];
    let expected = [];
    for (let i = 0; i < chunkCount; i++) {
      const len = nextRand() % 3 === 0 ? 0 : (nextRand() % 10);
      const chunk = new Uint8Array(len);
      for (let j = 0; j < len; j++) {
        const value = nextRand() & 0xff;
        chunk[j] = value;
        expected.push(value);
      }
      chunks.push(chunk);
    }
    const status = [200, 201, 302, 307][trial % 4];
    const { response, state } = scriptedResponse(status, chunks);
    const res = await runHttp(cap, () => response);
    assert.equal(res.status, status, `trial ${trial}: status`);
    if (expected.length > cap) {
      assert.equal(res.result, -2, `trial ${trial}: expected -2 (len=${expected.length}, cap=${cap})`);
      assert.equal(state.cancelled, true, `trial ${trial}: expected cancel`);
      let seen = 0;
      let expectedReads = 0;
      for (const chunk of chunks) {
        expectedReads += 1;
        seen += chunk.length;
        if (seen > cap) break;
      }
      assert.equal(state.reads, expectedReads, `trial ${trial}: expected ${expectedReads} reads, got ${state.reads}`);
    } else {
      assert.equal(res.result, expected.length, `trial ${trial}: expected len=${expected.length}`);
      assert.deepEqual([...res.body], expected, `trial ${trial}: exact body`);
      assert.equal(state.cancelled, false, `trial ${trial}: should not cancel`);
    }
  }
}

console.log("wasm poll_oneoff and fx_http_request cap passed");
