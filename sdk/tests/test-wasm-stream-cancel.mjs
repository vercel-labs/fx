#!/usr/bin/env node
// A cancel ends a model request on WebAssembly as it does on the native host
// (`src/napi_fetch_state.zig` `decide`, cancel after a failure or a finished
// response): once the engine's cancel aborts the host effects, the stream's
// status and every read give the cancel (-2), so the core ends the turn
// cancelled. Bytes the core did not read yet, a read that landed after the
// core stopped waiting, and a failure the host recorded are all dropped. Each
// case also runs without the cancel, where the core reads them as before.
import { strict as assert } from "node:assert";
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
const funcType = (params) => [0x60, ...uleb(params.length), ...params, 1, i32Type];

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

// The imports, in function index order, with their parameter types.
const imports = [
  ["wasi_snapshot_preview1", "fd_read", i32Params(4)],
  ["wasi_snapshot_preview1", "fd_write", i32Params(4)],
  ["fx", "fx_http_stream_open", i32Params(8)],
  ["fx", "fx_http_stream_status", i32Params(2)],
  ["fx", "fx_http_stream_next", i32Params(3)],
];
const call = (importName) => [0x10, imports.findIndex(([, entry]) => entry === importName)];
const resultAt = (index, code) => [...i32(results + index * 4), ...code, 0x36, 0x02, 0x00];
const waitForHost = [...i32(0), ...i32(stdinIovec), ...i32(1), ...i32(written), ...call("fd_read"), 0x1a];
const status = [...loadI32(handleSlot), ...i32(statusOut), ...call("fx_http_stream_status")];
const next = [...loadI32(handleSlot), ...i32(readBuffer), ...i32(readCap), ...call("fx_http_stream_next")];
const report = (iovec) => [...i32(1), ...i32(iovec), ...i32(1), ...i32(written), ...call("fd_write"), 0x1a];

// `_start` opens one stream, waits for the host, reads its status and up to
// two bytes, and reports both. Then it waits for the host again, reads the
// status and two bytes once more, and reports all four results as
// little-endian i32s.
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
    0x0b,
  ];
  const signature = (params) => params.join(",");
  const types = [...new Set(imports.map(([, , params]) => signature(params)))];
  const startType = types.length;
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([...types.map((key) => funcType(key.split(",").map(Number))), [0x60, 0, 0]])),
    ...section(2, vector(imports.map(([module, entry, params]) => [...name(module), ...name(entry), 0x00, types.indexOf(signature(params))]))),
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

// Each case gives the host's answer and, between the module's two rounds,
// what the host does before the cancel. `first` is the first round's status
// and read, and `uncancelled` the second round's without the cancel.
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
];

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
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${testCase.name}: the module never reported`)), 5000);
  });
  try {
    const rounds = await Promise.race([Promise.all([first, second]), deadline]);
    assert.equal(await runtime.exited, 0, `${testCase.name}: the module exits 0`);
    return rounds;
  } finally {
    clearTimeout(timer);
  }
}

for (const testCase of cases) {
  const [first, uncancelled] = await run(testCase, false);
  assert.deepEqual(first, testCase.first, `${testCase.name}: the first round's status and read`);
  assert.deepEqual(uncancelled, testCase.uncancelled, `${testCase.name}: without a cancel the core still reads it`);

  const [firstAgain, cancelled] = await run(testCase, true);
  assert.deepEqual(firstAgain, testCase.first, `${testCase.name}: the first round's status and read`);
  assert.deepEqual(cancelled, [-2, -2], `${testCase.name}: after the cancel the status and the read give the cancel`);
}

console.log(`wasm stream cancel passed: after a cancel the status and every read give the cancel, for ${cases.map(({ name }) => name).join(", ")}`);
