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
const fdWriteToStderr = (length) => [...i32(2), ...i32(0), ...i32(1), ...i32(length), 0x10, 0x00, 0x1a];

// A module that writes each chunk to fd 2 in order, as fx's WASI host receives them.
function stderrModule(chunks) {
  const data = [];
  const code = [];
  let address = 64;
  for (const chunk of chunks) {
    code.push(...storeI32(0, address), ...storeI32(4, chunk.length), ...fdWriteToStderr(chunk.length));
    data.push(...chunk);
    address += chunk.length;
  }
  const body = [0x00, ...code, 0x0b];
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([[0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f], [0x60, 0, 0]])),
    ...section(2, vector([[...name("wasi_snapshot_preview1"), ...name("fd_write"), 0x00, 0x00]])),
    ...section(3, vector([[1]])),
    ...section(5, vector([[0x00, 1]])),
    ...section(7, vector([[...name("memory"), 0x02, 0x00], [...name("_start"), 0x00, 1]])),
    ...section(10, vector([[...uleb(body.length), ...body]])),
    ...section(11, vector([[0x00, ...i32(64), 0x0b, ...uleb(data.length), ...data]])),
  ]);
}

async function stderrText(chunks) {
  const warned = [];
  const warn = console.warn;
  console.warn = (text) => warned.push(text);
  try {
    const runtime = await instantiate({ wasm: stderrModule(chunks), env: {} });
    await runtime.exited;
  } finally {
    console.warn = warn;
  }
  return warned.join("");
}

assert.equal(await stderrText([[0x6f, 0x6b, 0x0a]]), "ok\n", "whole text is written as it arrives");
assert.equal(await stderrText([[0xc3], [0xa9]]), "\u00e9", "a character cut between two chunks arrives whole");
assert.equal(
  await stderrText([[0xe2], [0x82], [0xac]]),
  "\u20ac",
  "a three-byte character cut into three chunks arrives whole",
);
assert.equal(await stderrText([[0xe2, 0x82]]), "\ufffd", "a character still cut at the end of the stream shows as one replacement");

console.log("wasm stderr passed: whole text, a character cut across chunks, and a cut left at the end");
