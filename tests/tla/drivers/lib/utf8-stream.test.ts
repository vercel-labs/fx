// Checks the UTF-8 stream helper that the drivers and e2e tests share: a
// character split between two chunks comes out whole, and a stream that ends
// inside a character ends with U+FFFD.
//
//   bun test ./tests/tla/drivers/lib/utf8-stream.test.ts

import { expect, test } from "bun:test";
import { Utf8Stream } from "../../../e2e/utf8-stream";

const encoder = new TextEncoder();

function decodeChunks(chunks: Uint8Array[]): string {
  const utf8 = new Utf8Stream();
  let text = "";
  for (const chunk of chunks) text += utf8.push(chunk);
  return text + utf8.end();
}

test("a character split across two chunks comes out whole", () => {
  const bytes = encoder.encode("é!");
  expect(decodeChunks([bytes.slice(0, 1), bytes.slice(1)])).toBe("é!");
});

test("a character split across three chunks comes out whole", () => {
  const bytes = encoder.encode("€");
  expect(decodeChunks([bytes.slice(0, 1), bytes.slice(1, 2), bytes.slice(2)])).toBe("€");
});

test("a stream that ends inside a character ends with U+FFFD", () => {
  expect(decodeChunks([encoder.encode("ok"), new Uint8Array([0xc3])])).toBe("ok\uFFFD");
});
