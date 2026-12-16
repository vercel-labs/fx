#!/usr/bin/env node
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
const i32 = (value) => [0x41, ...sleb(value)];
const storeI32 = (address, value) => [...i32(address), ...i32(value), 0x36, 0x02, 0x00];

// fd_write(2, the one iovec at 0..7, nwritten at 8), then drops its errno.
const writeToStderr = [...i32(2), ...i32(0), ...i32(1), ...i32(8), 0x10, 0x00, 0x1a];

// Calls proc_exit(exitCode), which names the failed check, unless the i32 at `address` is `value`.
const expectI32 = (address, value, exitCode) => [
  ...i32(address), 0x28, 0x02, 0x00, ...i32(value), 0x47, 0x04, 0x40, ...i32(exitCode), 0x10, 0x01, 0x0b,
];

// How `_start` ends after its writes: it returns, calls proc_exit(0), or waits
// on an empty stdin (fd_read), so the host can abort it while it runs.
const endings = {
  return: [],
  proc_exit: [...i32(0), 0x10, 0x01],
  hold: [...i32(0), ...i32(0), ...i32(0), ...i32(8), 0x10, 0x02, 0x1a],
};

// A module that writes each chunk to fd 2 in order, as fx's WASI host receives them.
function stderrModule(chunks, ending = "return") {
  const data = [];
  const code = [];
  let address = 64;
  for (const chunk of chunks) {
    code.push(
      ...storeI32(0, address),
      ...storeI32(4, chunk.length),
      ...writeToStderr,
      ...expectI32(8, chunk.length, 101),
      ...expectI32(0, address, 102),
      ...expectI32(4, chunk.length, 102),
    );
    data.push(...chunk);
    address += chunk.length;
  }
  const body = [0x00, ...code, ...endings[ending], 0x0b];
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([[0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f], [0x60, 0, 0], [0x60, 1, 0x7f, 0]])),
    ...section(2, vector([
      [...name("wasi_snapshot_preview1"), ...name("fd_write"), 0x00, 0x00],
      [...name("wasi_snapshot_preview1"), ...name("proc_exit"), 0x00, 0x02],
      [...name("wasi_snapshot_preview1"), ...name("fd_read"), 0x00, 0x00],
    ])),
    ...section(3, vector([[1]])),
    ...section(5, vector([[0x00, 1]])),
    ...section(7, vector([[...name("memory"), 0x02, 0x00], [...name("_start"), 0x00, 3]])),
    ...section(10, vector([[...uleb(body.length), ...body]])),
    ...section(11, vector([[0x00, ...i32(64), 0x0b, ...uleb(data.length), ...data]])),
  ]);
}

// Runs `run`, which may call console.warn, and returns its value with the text
// warned. `throws` makes console.warn throw on every call, as a host's may, and
// `onText` runs on each text, as a host's may call back into the runtime.
async function warnings(run, { throws = false, onText = () => {} } = {}) {
  const warned = [];
  const warn = console.warn;
  console.warn = (text) => {
    warned.push(text);
    onText(text);
    if (throws) throw new Error("console.warn threw");
  };
  try {
    const value = await run();
    assert.ok(warned.every((text) => text.length > 0), "console.warn is never called with an empty string");
    return { value, text: warned.join("") };
  } finally {
    console.warn = warn;
  }
}

async function runModule(chunks, ending = "return", options = {}) {
  return warnings(async () => {
    const runtime = await instantiate({ wasm: stderrModule(chunks, ending), env: {} });
    return runtime.exited;
  }, options);
}

async function abortModule(chunks) {
  return warnings(async () => {
    const runtime = await instantiate({ wasm: stderrModule(chunks, "hold"), env: {} });
    runtime.abort();
    return runtime.exited;
  });
}

const stderrText = async (chunks) => (await runModule(chunks)).text;

assert.equal(await stderrText([[0x6f, 0x6b, 0x0a]]), "ok\n", "whole text is written as it arrives");
assert.equal(await stderrText([[0xc3], [0xa9]]), "\u00e9", "a character cut between two chunks arrives whole");
assert.equal(
  await stderrText([[0xe2], [0x82], [0xac]]),
  "\u20ac",
  "a three-byte character cut into three chunks arrives whole",
);
assert.equal(await stderrText([[0xe2, 0x82]]), "\ufffd", "a character still cut at the end of the stream shows as one replacement");

const exitedCut = await runModule([[0x61], [0xe2, 0x82]], "proc_exit");
assert.equal(exitedCut.value, 0, "proc_exit(0) settles exited with 0");
assert.equal(exitedCut.text, "a\ufffd", "a character cut when proc_exit ends the module is flushed once");

const abortedCut = await abortModule([[0x61], [0xe2, 0x82]]);
assert.equal(abortedCut.value, 130, "abort() settles exited with 130");
assert.equal(abortedCut.text, "a\ufffd", "a character cut when abort() ends the module is flushed once");

// Two runtimes at once: the first holds a cut character while the second writes
// its own text, which must not take the first's bytes; each flushes its own tail once.
const pair = await warnings(async () => {
  const first = await instantiate({ wasm: stderrModule([[0x61], [0xe2, 0x82]], "hold"), env: {} });
  const second = await instantiate({ wasm: stderrModule([[0x62, 0x0a], [0xf0, 0x9f, 0x98]]), env: {} });
  const secondCode = await second.exited;
  first.abort();
  return { secondCode, firstCode: await first.exited };
});
assert.deepEqual([pair.value.secondCode, pair.value.firstCode], [0, 130], "each runtime settles with its own code");
assert.equal(pair.text, "ab\n\ufffd\ufffd", "two runtimes flush their own cut characters, each once, without mixing");

// A console.warn that throws while the tail is flushed must not keep `exited` from settling.
const thrownAtEnd = await runModule([[0xe2, 0x82]], "return", { throws: true });
assert.equal(thrownAtEnd.value, 0, "a console.warn that throws at a normal end still settles exited with 0");
assert.equal(thrownAtEnd.text, "\ufffd", "the tail was attempted once");

const thrownAtAbort = await warnings(async () => {
  const runtime = await instantiate({ wasm: stderrModule([[0xe2, 0x82]], "hold"), env: {} });
  assert.doesNotThrow(() => runtime.abort(), "abort() does not throw when console.warn throws");
  return runtime.exited;
}, { throws: true });
assert.equal(thrownAtAbort.value, 130, "a console.warn that throws at abort() still settles exited with 130");

// The module reads nwritten back after each fd_write, and the iovec at 0..7;
// a mismatch exits 101 (nwritten) or 102 (the iovec).
const readBack = await runModule([[0x61], [0xc3, 0xa9], [0xf0, 0x9f, 0x98, 0x80]]);
assert.equal(readBack.value, 0, "after each fd_write, nwritten holds the bytes written and the iovec at 0..7 is unchanged (101 nwritten, 102 iovec)");
assert.equal(readBack.text, "a\u00e9\u{1f600}", "every chunk is written once");

// A console.warn that calls markExited(0) while abort() flushes the tail: the
// first exit settles `exited`, and exitCode agrees with it.
{
  let runtime;
  const reentered = await warnings(async () => {
    runtime = await instantiate({ wasm: stderrModule([[0xe2, 0x82]], "hold"), env: {} });
    runtime.abort();
    return runtime.exited;
  }, { onText: (text) => { if (text.includes("\ufffd")) runtime.markExited(0); } });
  assert.equal(reentered.value, 130, "a markExited(0) from console.warn during abort's tail flush does not change the first exit's code");
  assert.equal(runtime.exitCode, 130, "exitCode agrees with the code exited settled with");
  assert.equal(reentered.text, "\ufffd", "the tail is flushed once");
}

console.log("wasm stderr passed: whole text, cut characters at a normal end, proc_exit, abort, two runtimes, a console.warn that throws, a re-entrant markExited, and nwritten read back after each write");
